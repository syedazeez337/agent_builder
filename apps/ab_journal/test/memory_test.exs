defmodule AB.Journal.MemoryTest do
  use AB.Journal.StoreCase, async: true

  alias AB.Journal.{Memory, Run}

  setup do
    start_supervised!({Registry, keys: :unique, name: AB.Journal.MemoryTest.Registry})
    name = {AB.Journal.MemoryTest.Registry, make_ref()}
    writer = start_supervised!({Memory, name})
    run = %Run{id: ID.new!("run"), created_at_ms: System.system_time(:millisecond)}
    {:ok, {journal, ^run}} = Journal.open(Memory, name, run, @journal_timeout)

    %{journal: journal, run: run, backend: Memory, config: name, writer: writer}
  end

  test "one writer serializes concurrent appends", %{journal: journal} do
    sequences =
      1..20
      |> Task.async_stream(
        fn index ->
          {:ok, record} = Journal.append(journal, "step", %{"index" => index}, @journal_timeout)
          record.sequence
        end,
        timeout: @journal_timeout
      )
      |> Enum.map(fn {:ok, sequence} -> sequence end)
      |> Enum.sort()

    assert sequences == Enum.to_list(1..20)
    assert {:ok, 20} = Journal.sync(journal, @journal_timeout)
  end

  test "a writer rejects a different run ID", %{journal: journal, run: run, config: config} do
    assert {:ok, :closed} = Journal.close(journal, @journal_timeout)
    candidate = %{run | id: ID.new!("run")}
    assert {:error, :run_conflict} = Journal.open(Memory, config, candidate, @journal_timeout)
  end

  test "operation telemetry exposes native duration and status only", %{journal: journal} do
    event = [:ab, :journal, :operation]
    handler = {__MODULE__, self()}
    assert :ok = :telemetry.attach(handler, event, &__MODULE__.forward_operation/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)

    for {kind, result} <- [{"step", :ok}, {"effect_outcome", :error}] do
      started = System.monotonic_time()

      assert {^result, _value} =
               Journal.append(journal, kind, %{"marker" => "journal payload"}, @journal_timeout)

      elapsed = System.monotonic_time() - started

      assert_receive {^event, measurements, metadata}, @journal_timeout
      assert %{duration: duration} = measurements
      assert measurements == %{duration: duration}
      assert is_integer(duration) and duration in 0..elapsed
      assert metadata == %{operation: :append, result: result}
    end
  end

  test "reconciliation emits its own operation result", %{journal: journal} do
    event = [:ab, :journal, :operation]
    handler = {__MODULE__, self()}
    assert :ok = :telemetry.attach(handler, event, &__MODULE__.forward_operation/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:ok, 0} = Journal.reconcile(journal, nil, @journal_timeout)
    assert {:error, :timeout} = Journal.reconcile(journal, nil, 0)

    for result <- [:ok, :error] do
      assert_receive {^event, %{duration: duration}, %{operation: :reconcile, result: ^result}},
                     @journal_timeout

      assert is_integer(duration) and duration >= 0
    end
  end

  @doc false
  @spec forward_operation([atom()], map(), map(), pid()) :: :ok
  def forward_operation(event, measurements, metadata, owner) do
    if self() == owner, do: send(owner, {event, measurements, metadata})
    :ok
  end

  test "a crashed writer returns a tagged error on the old handle", %{
    journal: journal,
    writer: writer
  } do
    monitor = Process.monitor(writer)
    Process.exit(writer, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^writer, :killed}, @journal_timeout
    assert {:error, :unavailable} = Journal.sync(journal, @journal_timeout)
  end

  test "a suspended writer returns a tagged timeout", %{journal: journal, writer: writer} do
    assert :ok = :sys.suspend(writer, @journal_timeout)
    assert {:error, :timeout} = Journal.sync(journal, 1)
    assert :ok = :sys.resume(writer, @journal_timeout)
    assert {:ok, 0} = Journal.sync(journal, @journal_timeout)
  end

  test "a full writer sheds writes without advancing the sequence", %{journal: journal} do
    for sequence <- 1..1_024 do
      assert {:ok, %Record{sequence: ^sequence}} =
               Journal.append(journal, "step", %{}, @journal_timeout)
    end

    assert {:error, :overloaded} = Journal.append(journal, "step", %{}, @journal_timeout)
    assert {:ok, 1_024} = Journal.sync(journal, @journal_timeout)
  end
end
