defmodule AB.Provider.Failover.Cooldowns do
  @moduledoc false

  use GenServer

  @capacity 1_024
  @write_timeout 1_000

  @type key :: {binary(), binary()}

  @spec start_link(term()) :: GenServer.on_start()
  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @spec remaining(key(), integer()) :: non_neg_integer()
  def remaining(key, now) do
    case :ets.lookup(__MODULE__, key) do
      [{^key, deadline}] -> max(0, deadline - now)
      [] -> 0
    end
  rescue
    ArgumentError -> 0
  end

  @spec put(key(), integer(), pos_integer()) :: :ok
  def put(key, now, delay) do
    GenServer.call(__MODULE__, {:put, key, now, delay}, @write_timeout)
  catch
    # An unavailable cache cannot declare that a request is safe to repeat.
    :exit, _ -> :ok
  end

  @impl true
  def init(nil) do
    Process.set_label(:provider_failover_cooldowns)
    Process.flag(:max_heap_size, %{size: 262_144, kill: true, error_logger: false})
    :ets.new(__MODULE__, [:named_table, :protected, :set, read_concurrency: true])
    {:ok, nil}
  end

  @impl true
  def handle_call({:put, {clock, _} = key, now, delay}, _from, state) do
    if :ets.info(__MODULE__, :size) >= @capacity and not :ets.member(__MODULE__, key) do
      :ets.select_delete(__MODULE__, [
        {{{:"$1", :_}, :"$2"}, [{:"=:=", :"$1", {:const, clock}}, {:"=<", :"$2", now}], [true]}
      ])

      if :ets.info(__MODULE__, :size) >= @capacity do
        :ets.delete(__MODULE__, :ets.first(__MODULE__))
      end
    end

    deadline = now + max(delay, remaining(key, now))
    :ets.insert(__MODULE__, {key, deadline})
    {:reply, :ok, state}
  end
end
