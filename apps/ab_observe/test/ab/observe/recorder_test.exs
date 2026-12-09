defmodule AB.Observe.RecorderTest do
  use ExUnit.Case, async: true

  alias AB.Observe.{Recorder, Telemetry}

  test "aggregates harness steps, tools, tokens, cache hit ratio, cost, and writes JSONL trace" do
    tmp = Path.join(System.tmp_dir!(), "ab_recorder_#{System.unique_integer([:positive])}")
    trace_path = Path.join(tmp, "trace.jsonl")
    on_exit(fn -> File.rm_rf(tmp) end)

    pid = start_supervised!({Recorder, run_id: "run-1", trace_path: trace_path})

    Telemetry.execute([:ab, :harness, :event], %{count: 1}, %{
      plugin: "opencode",
      run_id: "run-1",
      type: :status,
      payload: %{"type" => "step_start"}
    })

    Telemetry.execute([:ab, :harness, :event], %{count: 1}, %{
      plugin: "opencode",
      run_id: "run-1",
      type: :tool_call,
      payload: %{"tool" => "bash", "status" => "completed", "duration_ms" => 120}
    })

    Telemetry.execute([:ab, :harness, :event], %{count: 1}, %{
      plugin: "opencode",
      run_id: "run-1",
      type: :tool_call,
      payload: %{"tool" => "bash", "status" => "error", "duration_ms" => 50}
    })

    Telemetry.execute([:ab, :harness, :event], %{count: 1}, %{
      plugin: "opencode",
      run_id: "run-1",
      type: :usage,
      payload: %{
        "input_tokens" => 2_000,
        "output_tokens" => 250,
        "reasoning_tokens" => 50,
        "cache_read_tokens" => 8_000,
        "cache_write_tokens" => 100,
        "cost_usd" => 0.00125
      }
    })

    # Events for another run_id must be ignored
    Telemetry.execute([:ab, :harness, :event], %{count: 1}, %{
      plugin: "opencode",
      run_id: "other-run",
      type: :tool_call,
      payload: %{"tool" => "read", "status" => "completed"}
    })

    {:ok, summary} = Recorder.stop(pid)

    assert summary.steps == 1
    assert summary.tool_calls_total == 2
    assert summary.tool_calls_by_name == %{"bash" => 2}
    assert summary.tool_errors == 1
    assert summary.tool_duration_ms_total == 170
    assert summary.input_tokens == 2_000
    assert summary.output_tokens == 250
    assert summary.reasoning_tokens == 50
    assert summary.cache_read_tokens == 8_000
    assert summary.cache_write_tokens == 100
    assert summary.cache_hit_ratio == 0.8
    assert_in_delta summary.cost_usd, 0.00125, 0.000001

    assert File.exists?(trace_path)
    lines = trace_path |> File.read!() |> String.split("\n", trim: true)
    assert length(lines) == 4
    assert {:ok, first} = JSON.decode(hd(lines))
    assert first["event"] == "ab.harness.event"
  end

  test "caps trace entries at max_trace_events and counts drops" do
    tmp = Path.join(System.tmp_dir!(), "ab_recorder_cap_#{System.unique_integer([:positive])}")
    trace_path = Path.join(tmp, "trace.jsonl")
    on_exit(fn -> File.rm_rf(tmp) end)

    pid =
      start_supervised!(
        {Recorder, run_id: "run-cap", trace_path: trace_path, max_trace_events: 2}
      )

    for _ <- 1..5 do
      Telemetry.execute([:ab, :harness, :event], %{count: 1}, %{
        plugin: "opencode",
        run_id: "run-cap",
        type: :status,
        payload: %{"type" => "step_start"}
      })
    end

    {:ok, summary} = Recorder.stop(pid)
    assert summary.steps == 5
    assert summary.dropped_trace_events == 3
    lines = trace_path |> File.read!() |> String.split("\n", trim: true)
    assert length(lines) == 2
  end
end
