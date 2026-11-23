defmodule AB.Graph.TelemetryDispatcher do
  @moduledoc false

  use Task, restart: :permanent

  alias AB.Graph.QueueSlots
  alias AB.Graph.Telemetry

  @capacity 256
  @idle_timeout 1_000
  @max_heap_words 8_388_608

  def start_link(_opts), do: Task.start_link(&init/0)

  def enqueue(event, measurements, metadata, hook \\ nil) do
    QueueSlots.enqueue(__MODULE__, :telemetry, @capacity, {event, measurements, metadata, hook})
    :ok
  end

  defp init do
    Process.set_label(__MODULE__)
    Process.flag(:message_queue_data, :off_heap)

    Process.flag(:max_heap_size, %{
      size: @max_heap_words,
      kill: true,
      include_shared_binaries: true
    })

    table = :ets.new(__MODULE__, [:named_table, :public, write_concurrency: true])
    dispatch(table)
  end

  defp dispatch(table) do
    receive do
      {:slot_ready, key, ticket} ->
        case :ets.lookup(table, key) do
          [{^key, ^ticket, {:waiting, event}}] -> emit(table, key, event)
          _ -> :ok
        end
    after
      @idle_timeout ->
        Enum.each(QueueSlots.waiting(table), fn {key, _ticket, {:waiting, event}} ->
          emit(table, key, event)
        end)
    end

    dispatch(table)
  end

  defp emit(table, key, {event, measurements, metadata, hook}) do
    Telemetry.emit(event, measurements, metadata, hook)
    :ets.delete(table, key)
  end
end
