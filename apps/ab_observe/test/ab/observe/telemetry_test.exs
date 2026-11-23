defmodule AB.Observe.TelemetryTest do
  use ExUnit.Case, async: true

  alias AB.Observe.{Log, Telemetry}
  alias AB.Observe.Telemetry.Collector

  @prefix [:ab, :observe_test, :span]

  setup do
    test = self()

    ref =
      Collector.attach(
        [
          @prefix ++ [:start],
          @prefix ++ [:stop],
          @prefix ++ [:exception],
          [:ab, :observe_test, :ping]
        ],
        filter: fn {_name, _measurements, metadata} -> metadata[:test] == test end
      )

    on_exit(fn -> Collector.detach(ref) end)
    %{ref: ref}
  end

  test "span reports start and stop with the standard context and an ok outcome", %{ref: ref} do
    result =
      Log.with_context([rung: 5, run: "run-1", agent: "agent-1"], fn ->
        Telemetry.span(@prefix, %{test: self(), step: :one}, fn -> {:ok, 42} end)
      end)

    assert result == {:ok, 42}

    assert [
             {[:ab, :observe_test, :span, :start], %{monotonic_time: _}, start},
             {[:ab, :observe_test, :span, :stop], %{duration: duration}, stop}
           ] = Collector.flush(ref)

    assert duration >= 0
    assert %{rung: 5, run: "run-1", agent: "agent-1", step: :one} = start
    assert %{rung: 5, outcome: :ok, step: :one} = stop
  end

  test "span marks error results and keeps the reason", %{ref: ref} do
    assert {:error, :enospc} =
             Telemetry.span(@prefix, %{test: self()}, fn -> {:error, :enospc} end)

    assert :error = Telemetry.span(@prefix, %{test: self()}, fn -> :error end)

    assert [_, {_, _, %{outcome: :error, reason: :enospc}}, _, {_, _, stop}] =
             Collector.flush(ref)

    assert stop.outcome == :error
    refute Map.has_key?(stop, :reason)
  end

  test "span emits an exception event and re-raises", %{ref: ref} do
    assert_raise RuntimeError, "boom", fn ->
      Telemetry.span(@prefix, [test: self()], fn -> raise "boom" end)
    end

    assert [_, {[:ab, :observe_test, :span, :exception], _, %{kind: :error}}] =
             Collector.flush(ref)
  end

  test "caller metadata wins over the standard context", %{ref: ref} do
    Log.with_context([rung: 5], fn ->
      Telemetry.execute([:ab, :observe_test, :ping], %{count: 1}, %{test: self(), rung: 7})
    end)

    assert {:ok, {[:ab, :observe_test, :ping], %{count: 1}, %{rung: 7}}} = Collector.next(ref, 0)
  end

  test "invalid event names raise" do
    for name <- [[], [:other, :thing], [:ab], [:ab, "x"], [:ab, :x | :bad], :ab, nil] do
      refute Telemetry.valid_name?(name)
      assert_raise ArgumentError, fn -> Telemetry.execute(name, %{}) end
      assert_raise ArgumentError, fn -> Telemetry.span(name, %{}, fn -> :ok end) end
    end

    assert Telemetry.valid_name?([:ab, :x])
  end

  test "collector rejects invalid options before attaching" do
    events = [[:ab, :observe_test, :ping]]
    assert_raise ArgumentError, fn -> Collector.attach(events, fliter: fn _ -> true end) end
    assert_raise ArgumentError, fn -> Collector.attach(events, filter: :bad) end
    assert_raise FunctionClauseError, fn -> Collector.next(make_ref(), -1) end
  end

  test "collector filters, times out and stops after detach", %{ref: ref} do
    Telemetry.execute([:ab, :observe_test, :ping], %{count: 1}, %{test: :someone_else})
    assert Collector.flush(ref) == []
    assert {:error, :timeout} = Collector.next(ref, 0)

    Collector.detach(ref)
    Collector.detach(ref)
    Telemetry.execute([:ab, :observe_test, :ping], %{count: 1}, %{test: self()})
    assert Collector.flush(ref) == []
  end

  test "events from other processes reach the collector", %{ref: ref} do
    test = self()

    Task.async(fn ->
      Telemetry.execute([:ab, :observe_test, :ping], %{count: 1}, %{test: test})
    end)
    |> Task.await()

    assert {:ok, {_, %{count: 1}, _}} = Collector.next(ref, 1_000)
  end
end
