defmodule AB.Observe.DiagnosticsTest do
  use ExUnit.Case, async: true

  @moduletag capture_log: true

  alias AB.Observe.Diagnostics
  alias AB.Observe.Diagnostics.{Report, Result}

  defmodule Good do
    @behaviour AB.Observe.Diagnostics.Check
    def name, do: "good"
    def run(opts), do: {:ok, "fine", %{"opts" => Keyword.keys(opts)}}
  end

  defmodule Warns do
    @behaviour AB.Observe.Diagnostics.Check
    def name, do: "warns"
    def run(_opts), do: {:warn, "low disk", %{}}
  end

  defmodule Crashes do
    @behaviour AB.Observe.Diagnostics.Check
    def name, do: "crashes"
    def run(_opts), do: raise("check exploded")
  end

  defmodule Hangs do
    @behaviour AB.Observe.Diagnostics.Check
    def name, do: "hangs"

    def run(_opts) do
      receive do
        :never_sent -> {:ok, "", %{}}
      after
        5_000 -> {:error, "past the diagnostic deadline", %{}}
      end
    end
  end

  defmodule Malformed do
    @behaviour AB.Observe.Diagnostics.Check
    def name, do: "malformed"
    def run(_opts), do: {:great, :not_a_string}
  end

  defmodule ExitingName do
    def name, do: exit(:boom)
    def run(_opts), do: {:ok, "unexpected", %{}}
  end

  defmodule ThrowingName do
    def name, do: throw(:oops)
    def run(_opts), do: {:ok, "unexpected", %{}}
  end

  defmodule BlockingName do
    def name do
      receive do
        :never_sent -> "unexpected"
      after
        5_000 -> "too late"
      end
    end

    def run(_opts), do: {:ok, "unexpected", %{}}
  end

  defmodule LongName do
    def name, do: String.duplicate("診", 43)

    def run(_opts) do
      {:ab, :diagnostic_check, id} = AB.Observe.Label.get(self())
      {:ok, "ran", %{"label" => id}}
    end
  end

  defmodule InvalidName do
    def name, do: <<0xFF>>
    def run(_opts), do: {:ok, "ran", %{}}
  end

  test "the default run reports the system check" do
    report = Diagnostics.run()
    assert %Report{results: [%Result{check: AB.Observe.Diagnostics.System} = result]} = report
    assert result.name == "system"
    assert report.status == result.status

    details = result.details
    assert details["os_family"] == Atom.to_string(AB.Platform.os_family())
    assert details["elixir_version"] == System.version()
    assert details["otp_release"] == List.to_string(:erlang.system_info(:otp_release))
    assert String.starts_with?(details["otp_version"], details["otp_release"])
    assert details["schedulers_online"] == System.schedulers_online()
    assert is_integer(details["dirty_io_schedulers"])

    expected = if AB.Platform.os_family() == :windows, do: "pwsh", else: "sh"
    assert details["guardian"]["program"] == expected
    assert result.summary =~ expected
  end

  @tag :tmp_dir
  test "a missing guardian prerequisite is an error", %{tmp_dir: empty} do
    for os <- [:windows, :linux, :macos] do
      report =
        Diagnostics.run([AB.Observe.Diagnostics.System], check_options: [os: os, path: empty])

      assert %Report{status: :error, results: [result]} = report
      assert result.details["guardian"]["found"] == false
      assert result.details["guardian"]["program"] == if(os == :windows, do: "pwsh", else: "sh")
      assert result.summary =~ "missing"
    end
  end

  test "crashing, malformed and unknown checks become error results" do
    # Default timeout: these checks finish at once, and a short timeout could
    # expire on a loaded machine before they are scheduled.
    report =
      Diagnostics.run([Good, Crashes, Malformed, NotAModule, Warns],
        check_options: [verbose: true]
      )

    assert report.status == :error

    assert [good, crashes, malformed, unknown, warns] = report.results
    assert %Result{status: :ok, summary: "fine", details: %{"opts" => [:verbose]}} = good
    assert %Result{status: :error, summary: "check crashed", name: "crashes"} = crashes
    assert crashes.details["reason"] =~ "check exploded"
    assert %Result{status: :error, summary: "check returned an invalid result"} = malformed
    assert %Result{status: :error, summary: "check is not a diagnostic check"} = unknown
    assert unknown.name == "NotAModule"
    assert %Result{status: :warn} = warns
  end

  test "a hanging check times out alone, so the outcome never depends on load" do
    report = Diagnostics.run([Hangs], timeout: 50)
    assert report.status == :error

    assert [%Result{status: :error, summary: "check timed out after 50 ms", duration_ms: 50}] =
             report.results
  end

  test "a fast failure measures its own time even alongside a timeout" do
    report = Diagnostics.run([Crashes, Hangs, NotAModule], timeout: 1_000)

    assert [
             %Result{status: :error, summary: "check crashed", duration_ms: crashed_ms},
             %Result{name: "hangs", duration_ms: 1_000},
             %Result{summary: "check is not a diagnostic check", duration_ms: invalid_ms}
           ] = report.results

    assert crashed_ms < 1_000
    assert invalid_ms < 1_000
  end

  test "check names that exit or throw fail once inside the check task" do
    assert %Report{status: :error, results: results} =
             Diagnostics.run([ExitingName, ThrowingName])

    for {result, check, reason} <-
          Enum.zip([results, [ExitingName, ThrowingName], ["boom", "oops"]]) do
      assert %Result{status: :error, summary: "check crashed", name: name} = result
      assert name == inspect(check)
      assert result.details["reason"] =~ reason
    end
  end

  test "a blocking name is subject to the check timeout" do
    assert %Report{status: :error, results: [%Result{summary: summary, name: name}]} =
             Diagnostics.run([BlockingName], timeout: 50)

    assert summary == "check timed out after 50 ms"
    assert name == inspect(BlockingName)
  end

  test "long Unicode names label the task and invalid UTF-8 falls back to the module name" do
    report = Diagnostics.run([LongName, InvalidName])

    assert %Report{status: :ok, results: [long, invalid]} = report
    assert long.name == LongName.name()
    assert String.starts_with?(long.name, long.details["label"])
    assert byte_size(long.details["label"]) <= 128
    assert invalid.name == inspect(InvalidName)
    assert JSON.decode!(JSON.encode!(Diagnostics.to_map(report)))["status"] == "ok"
  end

  @tag :tmp_dir
  test "the simulated Windows check resolves pwsh.exe using Windows PATH rules", %{tmp_dir: dir} do
    exe = Path.join(dir, "pwsh.exe")
    File.write!(exe, "")

    report =
      Diagnostics.run([AB.Observe.Diagnostics.System],
        check_options: [os: :windows, path: "missing;#{dir}"]
      )

    assert %Report{status: :ok, results: [%Result{details: details}]} = report
    assert %{"found" => true, "path" => path} = details["guardian"]
    assert {:ok, true} = AB.Platform.Path.equal?(path, exe)
  end

  @tag :tmp_dir
  test "a simulated Unix check resolves the extensionless sh in a native directory", %{
    tmp_dir: dir
  } do
    sh = Path.join(dir, "sh")
    File.write!(sh, "")
    if AB.Platform.os_family() != :windows, do: File.chmod!(sh, 0o755)

    for os <- [:linux, :macos] do
      report =
        Diagnostics.run([AB.Observe.Diagnostics.System], check_options: [os: os, path: dir])

      assert %Report{status: :ok, results: [%Result{details: details}]} = report
      assert %{"found" => true, "path" => path} = details["guardian"]
      assert {:ok, true} = AB.Platform.Path.equal?(path, sh)
    end
  end

  test "the overall status is the worst one" do
    assert Diagnostics.run([]).status == :ok
    assert Diagnostics.run([Good]).status == :ok
    assert Diagnostics.run([Good, Warns]).status == :warn
    assert Diagnostics.run([Warns, Crashes]).status == :error
  end

  test "reports encode to JSON and format as text" do
    report = Diagnostics.run([Good, Warns, Crashes])
    map = report |> Diagnostics.to_map() |> JSON.encode!() |> JSON.decode!()
    assert map["status"] == "error"
    assert Enum.map(map["checks"], & &1["name"]) == ["good", "warns", "crashes"]

    text = Diagnostics.format(report)
    assert text =~ "[ok] good: fine"
    assert text =~ "[warn] warns: low disk"
    assert String.ends_with?(text, "overall: error")
  end

  test "emits one telemetry event per check" do
    AB.Observe.Log.put_context(rung: 5, run: "diagnostics-run", agent: "diagnostics-agent")

    ref =
      AB.Observe.Telemetry.Collector.attach([[:ab, :observe, :diagnostics, :check]],
        filter: fn {_, _, meta} -> meta.name in ["good", "warns"] end
      )

    on_exit(fn -> AB.Observe.Telemetry.Collector.detach(ref) end)
    Diagnostics.run([Good, Warns])

    events = AB.Observe.Telemetry.Collector.flush(ref)

    assert Enum.any?(events, fn
             {_, %{duration: _},
              %{
                name: "good",
                status: :ok,
                rung: 5,
                run: "diagnostics-run",
                agent: "diagnostics-agent"
              }} ->
               true

             _ ->
               false
           end)

    assert Enum.any?(events, &match?({_, _, %{name: "warns", status: :warn}}, &1))
  end

  test "rejects invalid options" do
    assert_raise ArgumentError, fn -> Diagnostics.run([Good], timeout: 0) end
    assert_raise ArgumentError, fn -> Diagnostics.run([Good], check_options: :x) end
    assert_raise ArgumentError, fn -> Diagnostics.run([Good], other: 1) end
  end
end
