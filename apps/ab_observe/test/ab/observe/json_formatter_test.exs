defmodule AB.Observe.Log.JSONFormatterTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.Observe.Log.JSONFormatter

  @time 1_767_225_600_123_456

  defp event(msg, meta \\ %{}),
    do: %{level: :info, msg: msg, meta: Map.put_new(meta, :time, @time)}

  defp format(event, opts \\ []) do
    {JSONFormatter, config} = JSONFormatter.new(opts)
    line = event |> JSONFormatter.format(config) |> IO.iodata_to_binary()
    assert String.ends_with?(line, "\n")
    refute line |> String.trim_trailing("\n") |> String.contains?("\n")
    JSON.decode!(line)
  end

  test "formats a string message with time, level and standard metadata" do
    decoded =
      format(event({:string, ["hello ", ~c"world"]}, %{rung: 5, run: "r", agent: "a", other: 1}))

    assert decoded == %{
             "time" => "2026-01-01T00:00:00.123456Z",
             "level" => "info",
             "msg" => "hello world",
             "rung" => 5,
             "run" => "r",
             "agent" => "a"
           }
  end

  test "renders pids, mfa tuples, references and nested terms as JSON-safe values" do
    meta = %{
      pid: self(),
      mfa: {__MODULE__, :test, 1},
      ref: make_ref(),
      nested: %{list: [1, :a, {2}]}
    }

    decoded = format(event({:string, "x"}, meta), metadata: :all)

    assert decoded["pid"] == inspect(self())
    assert decoded["mfa"] =~ "JSONFormatterTest"
    assert decoded["ref"] =~ "#Reference"
    assert decoded["nested"] == %{"list" => [1, "a", "{2}"]}
  end

  test "reserved keys in metadata do not overwrite the standard fields" do
    decoded = format(event({:string, "real"}, %{msg: "fake", level: "fake"}), metadata: :all)
    assert decoded["msg"] == "real"
    assert decoded["level"] == "info"
  end

  test "formats reports with and without callbacks, and format strings" do
    assert format(event({:report, %{a: 1}}))["msg"] =~ "a: 1"

    cb1 = fn report -> {~c"report ~p", [report.a]} end
    assert format(event({:report, %{a: 7}}, %{report_cb: cb1}))["msg"] == "report 7"

    cb2 = fn _report, _config -> ~c"two" end
    assert format(event({:report, %{}}, %{report_cb: cb2}))["msg"] == "two"

    assert format(event({~c"~p and ~s", [1, "x"]}))["msg"] == "1 and x"
  end

  test "never raises on broken callbacks, bad format arguments or invalid UTF-8" do
    raising = fn _report -> raise "bad callback" end
    assert format(event({:report, %{a: 1}}, %{report_cb: raising}))["msg"] =~ "a: 1"
    assert format(event({~c"~p ~p", [1]}))["msg"] =~ "~p ~p"
    assert format(event({:string, <<0xFF, 0xFE>>}))["msg"] =~ "<<255, 254>>"
    assert format(event({:string, "x"}, %{run: <<0xFF>>}))["run"] =~ "<<255>>"
  end

  test "truncates long messages on a character boundary" do
    msg = String.duplicate("é", 100)
    decoded = format(event({:string, msg}), max_message_bytes: 11)
    assert decoded["msg"] == String.duplicate("é", 5) <> "..."
  end

  test "bounds charlist metadata with a long printable prefix and an arbitrary tail" do
    prefix = List.duplicate(?a, 4096)

    for value <- [prefix ++ [:atom], prefix ++ :improper, List.duplicate(?a, 100_000)] do
      assert format(event({:string, "x"}, %{run: value}))["run"] ==
               String.duplicate("a", 4093) <> "..."
    end

    assert format(event({:string, "x"}, %{run: prefix}))["run"] == String.duplicate("a", 4096)
    assert format(event({:string, "x"}, %{run: ~c"short"}))["run"] == "short"
  end

  test "formats only the first 100 elements of a million-element metadata list" do
    large = event({:string, "x"}, %{list: Enum.to_list(1..1_000_000)})
    # Keep list construction and its garbage collection outside the measurement.
    :erlang.garbage_collect()
    {:reductions, before_format} = Process.info(self(), :reductions)
    decoded = format(large, metadata: :all)
    {:reductions, after_format} = Process.info(self(), :reductions)

    assert decoded["list"] == Enum.to_list(1..100)
    assert after_format - before_format < 100_000
  end

  test "renders an improper list found within the metadata prefix as a string" do
    value = [1, :atom | :tail]
    assert format(event({:string, "x"}, %{run: value}))["run"] == inspect(value)
  end

  test "accepts string metadata keys and preserves reserved fields" do
    meta = %{"custom" => 1, "msg" => "fake", {1} => 2}
    decoded = format(event({:string, "real"}, meta), metadata: :all)
    assert %{"custom" => 1, "{1}" => 2, "msg" => "real"} = decoded
  end

  test "passes configured limits to OTP report callbacks" do
    cb = fn _report, opts ->
      send(self(), {:report_opts, opts})
      ~c"bounded"
    end

    format(event({:report, %{}}, %{report_cb: cb}), max_depth: 4, max_message_bytes: 100)
    assert_received {:report_opts, %{depth: 4, chars_limit: 100, single_line: true}}
  end

  test "cuts off deep nesting" do
    deep = Enum.reduce(1..20, :leaf, fn _, acc -> %{n: acc} end)
    decoded = format(event({:string, "x"}, %{deep: deep}), metadata: [:deep], max_depth: 3)
    assert decoded["deep"] == %{"n" => %{"n" => %{"n" => "..."}}}
  end

  test "uses the current time when the event has none" do
    {JSONFormatter, config} = JSONFormatter.new()
    line = JSONFormatter.format(%{level: :error, msg: {:string, "x"}, meta: %{}}, config)

    assert {:ok, _, _} =
             line
             |> IO.iodata_to_binary()
             |> JSON.decode!()
             |> Map.fetch!("time")
             |> DateTime.from_iso8601()
  end

  test "validates its configuration" do
    assert_raise ArgumentError, fn -> JSONFormatter.new(unknown: 1) end
    assert_raise ArgumentError, fn -> JSONFormatter.new(max_message_bytes: 0) end
    assert_raise ArgumentError, fn -> JSONFormatter.new(metadata: ["run"]) end
    assert {:error, _} = JSONFormatter.check_config(%{})
    config = %{metadata: [:rung | :bad], max_message_bytes: 100, max_depth: 4}
    assert {:error, {:invalid_formatter_config, ^config}} = JSONFormatter.check_config(config)
    assert :ok = JSONFormatter.check_config(elem(JSONFormatter.new(), 1))
  end

  property "any message and metadata produce one valid JSON line" do
    check all(
            msg <- one_of([binary(), string(:printable), term()]),
            value <- term(),
            key <- atom(:alphanumeric),
            max_runs: 300
          ) do
      msg = if is_binary(msg), do: {:string, msg}, else: {:report, %{value: msg}}
      decoded = format(event(msg, %{key => value}), metadata: :all)
      assert is_binary(decoded["msg"])
      assert decoded["level"] == "info"
    end
  end
end
