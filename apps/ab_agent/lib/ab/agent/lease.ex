defmodule AB.Agent.Lease do
  @moduledoc false

  alias AB.Agent.Store

  @registry AB.Agent.Registry
  @call_timeout 12_000
  @idle_ms 90_000

  def open(root, id, create?) do
    key = {:journal, id}

    with {:ok, pid} <- locate(key, root, id, create?) do
      call(pid, :store)
    end
  end

  def close(%{lease: lease} = store) do
    if Process.alive?(lease), do: call(lease, :close), else: Store.close_disk(store)
  end

  defp locate(key, root, id, create?) do
    case Registry.lookup(@registry, key) do
      [{pid, _}] ->
        {:ok, pid}

      [] ->
        Task.Supervisor.start_child(
          AB.Agent.Leases,
          # The writer handle survives individual agent crashes through this lease.
          fn ->
            Process.set_label({:ab_agent_journal, id})
            Process.flag(:trap_exit, true)

            case Registry.register(@registry, key, nil) do
              {:ok, _} ->
                case Store.open_disk(root, id, create?) do
                  {:ok, store} ->
                    serve(Map.put(store, :lease, self()), key)

                  {:error, _} = error ->
                    reply_open_error(error, key)
                end

              {:error, {:already_registered, pid}} ->
                reply_open_error(call(pid, :store), key)
            end
          end,
          shutdown: 6_000
        )
    end
  end

  defp serve(store, key) do
    from =
      try do
        loop(store)
      rescue
        ArgumentError -> nil
      end

    result = Store.close_disk(store)

    if from do
      Registry.unregister(@registry, key)
      GenServer.reply(from, result)
    end
  end

  defp loop(store) do
    receive do
      {:"$gen_call", from, :store} ->
        GenServer.reply(from, {:ok, store})
        loop(store)

      {:"$gen_call", from, :close} ->
        from

      {:EXIT, _, _} ->
        nil
    after
      @idle_ms ->
        if Registry.lookup(@registry, store.run.id) != [] or
             Registry.lookup(@registry, {:work, store.run.id}) != [] do
          loop(store)
        end
    end
  end

  defp reply_open_error(error, key) do
    receive do
      {:"$gen_call", from, :store} ->
        Registry.unregister(@registry, key)
        GenServer.reply(from, error)
    after
      @call_timeout -> :ok
    end
  end

  defp call(pid, message) do
    GenServer.call(pid, message, @call_timeout)
  catch
    :exit, _ -> {:error, :journal_unavailable}
  end
end
