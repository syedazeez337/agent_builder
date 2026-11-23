defmodule AB.Observe.LogTest do
  # Logger handlers are VM-wide, so a file handler here would capture log events from
  # concurrent async tests (for example crash reports from the diagnostics tests).
  # ExUnit runs async modules first, so running this module synchronously isolates it.
  use ExUnit.Case, async: false

  @moduletag capture_log: true

  require Logger

  alias AB.Observe.Log

  describe "context" do
    test "put_context sets, reads and removes the standard keys" do
      assert Log.keys() == [:rung, :run, :agent]
      assert Log.context() == %{}

      Log.put_context(rung: 5, run: "r1", agent: "a1")
      assert Log.context() == %{rung: 5, run: "r1", agent: "a1"}
      assert Logger.metadata()[:run] == "r1"

      Log.put_context(%{agent: nil})
      assert Log.context() == %{rung: 5, run: "r1"}
    end

    test "with_context restores the previous metadata even when the block raises" do
      Logger.metadata(other: :kept, run: "outer")

      assert_raise RuntimeError, fn ->
        Log.with_context([run: "inner"], fn ->
          assert Log.context() == %{run: "inner"}
          raise "boom"
        end)
      end

      assert Logger.metadata()[:run] == "outer"
      assert Logger.metadata()[:other] == :kept
      assert Log.with_context([rung: 1], fn -> :value end) == :value
    end

    test "malformed context raises before changing metadata" do
      bad = [
        [unknown: 1],
        [rung: -1],
        [rung: "5"],
        [run: :atom],
        [run: String.duplicate("x", 129)],
        [agent: <<0xFF>>],
        [:not_a_pair],
        [{:rung, 5} | :bad],
        "string"
      ]

      for context <- bad do
        assert_raise ArgumentError, fn -> Log.put_context(context) end
      end

      assert Log.context() == %{}
    end
  end

  describe "file handler" do
    @describetag :tmp_dir

    test "writes JSON lines and rotates by size", %{tmp_dir: dir} do
      id = handler_id()
      path = Path.join(dir, "observe.log")
      marker = make_ref()

      assert :ok = Log.add_file_handler(id, path, level: :info, max_bytes: 600, max_files: 2)
      on_exit(fn -> Log.remove_handler(id) end)
      only_marked(id, marker)

      for n <- 1..40 do
        Log.with_context([rung: 5, run: "run-#{n}"], fn ->
          Logger.warning("line #{n} with \"quotes\"\nand a newline", marker: marker)
        end)
      end

      assert :ok = Log.sync(id)

      files = dir |> File.ls!() |> Enum.sort()
      assert "observe.log" in files
      assert "observe.log.0" in files
      assert "observe.log.1" in files
      refute "observe.log.2" in files

      lines =
        Enum.flat_map(["observe.log.1", "observe.log.0", "observe.log"], fn name ->
          dir |> Path.join(name) |> File.read!() |> String.split("\n", trim: true)
        end)

      decoded = Enum.map(lines, &JSON.decode!/1)
      assert Enum.all?(decoded, &(&1["level"] == "warning" and &1["rung"] == 5))
      assert List.last(decoded)["msg"] == "line 40 with \"quotes\"\nand a newline"
      assert List.last(decoded)["run"] == "run-40"
      refute File.read!(path) =~ "\r\n"
    end

    test "filters by level", %{tmp_dir: dir} do
      id = handler_id()
      path = Path.join(dir, "levels.log")
      marker = make_ref()
      assert :ok = Log.add_file_handler(id, path, level: :error)
      on_exit(fn -> Log.remove_handler(id) end)
      only_marked(id, marker)

      Logger.warning("dropped", marker: marker)
      Logger.error("kept", marker: marker)
      assert :ok = Log.sync(id)

      assert [line] = path |> File.read!() |> String.split("\n", trim: true)
      assert %{"msg" => "kept", "level" => "error"} = JSON.decode!(line)
    end

    test "rejects invalid paths and options", %{tmp_dir: dir} do
      path = Path.join(dir, "x.log")
      assert {:error, :invalid_path} = Log.add_file_handler(handler_id(), "bad\0path")
      assert {:error, :invalid_options} = Log.add_file_handler(handler_id(), path, max_bytes: 0)
      assert {:error, :invalid_options} = Log.add_file_handler(handler_id(), path, level: :loud)
      assert {:error, :invalid_options} = Log.add_file_handler(handler_id(), path, nope: 1)
      assert {:error, :invalid_options} = Log.add_file_handler(handler_id(), path, max_files: -1)

      assert {:error, :invalid_options} =
               Log.add_file_handler(handler_id(), path, formatter: [max_depth: 0])

      assert {:error, :invalid_options} =
               Log.add_file_handler(handler_id(), path, formatter: :nope)
    end

    test "sync reports an unknown handler" do
      assert {:error, _} = Log.sync(handler_id())
    end
  end

  defp handler_id, do: :"ab_observe_log_test_#{System.unique_integer([:positive])}"

  # Other async tests log too; keep only this test's events in its file.
  defp only_marked(id, marker) do
    filter = fn %{meta: meta} = event, marker ->
      if meta[:marker] == marker, do: event, else: :stop
    end

    :ok = :logger.add_handler_filter(id, :marker, {filter, marker})
  end
end
