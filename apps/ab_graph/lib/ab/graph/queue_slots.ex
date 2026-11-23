defmodule AB.Graph.QueueSlots do
  @moduledoc false

  # A slot holds the request itself, so a producer killed before notifying the
  # consumer cannot leak a credit. Owners periodically pick up missed notices.
  def enqueue(table_name, group, limit, value) do
    with table when is_reference(table) <- :ets.whereis(table_name),
         owner when is_pid(owner) <- :ets.info(table, :owner) do
      ticket = make_ref()
      slot = :erlang.phash2(ticket, limit)

      case reserve(table, group, slot, limit, limit, ticket, value) do
        {:ok, key} ->
          send(owner, {:slot_ready, key, ticket})
          :ok

        :full ->
          {:error, :overloaded}
      end
    else
      _ -> {:error, :runner_unavailable}
    end
  rescue
    ArgumentError -> {:error, :runner_unavailable}
  end

  def waiting(table) do
    :ets.match_object(table, {:_, :_, {:waiting, :_}})
  end

  defp reserve(_table, _group, _slot, _limit, 0, _ticket, _value), do: :full

  defp reserve(table, group, slot, limit, attempts, ticket, value) do
    key = {group, slot}

    if :ets.insert_new(table, {key, ticket, {:waiting, value}}) do
      {:ok, key}
    else
      reserve(table, group, rem(slot + 1, limit), limit, attempts - 1, ticket, value)
    end
  end
end
