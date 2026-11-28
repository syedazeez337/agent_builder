defmodule AB.Journal.Children do
  @moduledoc false

  alias AB.Observe.Clock

  @max_pending 64

  @spec start(atom(), {module(), atom(), [term()]}, integer()) ::
          {:ok, pid()} | {:error, AB.Journal.Store.error()}
  def start(supervisor, {module, _function, _args} = start, deadline) do
    with pid when is_pid(pid) <- Process.whereis(supervisor),
         {:message_queue_len, pending} <- Process.info(pid, :message_queue_len),
         true <- pending < @max_pending,
         timeout when timeout > 0 <- Clock.remaining(Clock.system(), deadline) do
      # The pinned Elixir DynamicSupervisor public start uses an infinite
      # call. Use its request shape with the remaining caller deadline.
      mfa = {__MODULE__, :launch, [self(), deadline, start]}
      child = {mfa, :temporary, 5_000, :worker, [module]}
      result(GenServer.call(pid, {:start_child, child}, timeout))
    else
      nil -> {:error, :unavailable}
      false -> {:error, :overloaded}
      0 -> {:error, :timeout}
    end
  catch
    :exit, {:timeout, _call} -> {:error, :timeout}
    :exit, _reason -> {:error, :unavailable}
  end

  @spec launch(pid(), integer(), {module(), atom(), [term()]}) :: term()
  def launch(owner, deadline, {module, function, args}) do
    if Process.alive?(owner) and Clock.remaining(Clock.system(), deadline) > 0 do
      apply(module, function, args)
    else
      :ignore
    end
  end

  defp result({:ok, _pid} = result), do: result
  defp result(:ignore), do: {:error, :timeout}
  defp result({:error, :timeout}), do: {:error, :timeout}
  defp result({:error, :max_children}), do: {:error, :overloaded}
  defp result({:error, {:already_started, _pid}}), do: {:error, :already_open}
  defp result({:error, _reason}), do: {:error, :unavailable}
end
