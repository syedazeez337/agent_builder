defmodule AB.Observe.Clock.System do
  @moduledoc """
  The real clock. Use it through `AB.Observe.Clock.system/0`.
  """

  @behaviour AB.Observe.Clock

  @impl AB.Observe.Clock
  @doc "Returns `System.monotonic_time/1`."
  @spec monotonic_time(nil, System.time_unit()) :: integer()
  def monotonic_time(_state, unit), do: System.monotonic_time(unit)

  @impl AB.Observe.Clock
  @doc "Returns `System.system_time/1`."
  @spec system_time(nil, System.time_unit()) :: integer()
  def system_time(_state, unit), do: System.system_time(unit)

  @impl AB.Observe.Clock
  @doc "Calls `Process.sleep/1`."
  @spec sleep(nil, non_neg_integer()) :: :ok
  def sleep(_state, ms), do: Process.sleep(ms)

  @impl AB.Observe.Clock
  @doc "Calls `Process.send_after/3`."
  @spec send_after(nil, AB.Observe.Clock.dest(), term(), non_neg_integer()) :: reference()
  def send_after(_state, dest, message, ms), do: Process.send_after(dest, message, ms)

  @impl AB.Observe.Clock
  @doc "Calls `Process.cancel_timer/1`."
  @spec cancel_timer(nil, reference()) :: non_neg_integer() | false
  def cancel_timer(_state, ref), do: Process.cancel_timer(ref)
end
