defmodule AB.Platform.Retry do
  @moduledoc """
  Bounded exponential backoff for platform operations.

  Callers choose the errors that are safe to retry and supply the sleep and
  notification functions. The first operation runs immediately.
  """

  @max_delay_ms 250

  @doc """
  Runs an operation with up to eight retries and a 250 ms cap per delay.

  The notification receives the error, one-based retry number and delay in
  milliseconds before the sleep function is called.
  """
  @spec run(
          (-> result),
          [atom()],
          0..8,
          0..250,
          (non_neg_integer() -> term()),
          (atom(), pos_integer(), non_neg_integer() -> term())
        ) :: result
        when result: var
  def run(action, reasons, retries, delay_ms, sleep, notify)
      when retries in 0..8 and delay_ms in 0..@max_delay_ms do
    attempt(action, reasons, retries, delay_ms, {sleep, notify}, 1)
  end

  @doc """
  Runs a filesystem action with bounded retries on Windows transient lock
  errors (`:eacces`, `:ebusy`) and executes it once on Unix hosts.
  """
  @spec windows_fs((-> result), keyword()) :: result when result: var
  def windows_fs(action, opts \\ []) when is_function(action, 0) and is_list(opts) do
    os = Keyword.get(opts, :os, AB.Platform.os_family())

    if os == :windows do
      reasons = Keyword.get(opts, :reasons, [:eacces, :ebusy])
      retries = Keyword.get(opts, :retries, 4)
      delay_ms = Keyword.get(opts, :delay_ms, 10)
      sleep = Keyword.get(opts, :sleep, &:timer.sleep/1)
      notify = Keyword.get(opts, :notify, fn _reason, _attempt, _delay -> :ok end)
      run(action, reasons, retries, delay_ms, sleep, notify)
    else
      action.()
    end
  end

  defp attempt(action, reasons, retries, delay_ms, {sleep, notify} = callbacks, number) do
    case action.() do
      {:error, reason} = result when number <= retries ->
        if reason in reasons do
          notify.(reason, number, delay_ms)
          sleep.(delay_ms)
          next_delay = min(delay_ms * 2, @max_delay_ms)
          attempt(action, reasons, retries, next_delay, callbacks, number + 1)
        else
          result
        end

      result ->
        result
    end
  end
end
