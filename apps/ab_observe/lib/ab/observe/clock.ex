defmodule AB.Observe.Clock do
  @moduledoc """
  Injectable clock.

  A clock is a `{module, state}` pair where `module` implements this
  behaviour. Code that measures durations, schedules timers or waits takes a
  clock (usually from its start options) and calls the functions here, so
  tests can pass `AB.Observe.Clock.Test` and advance time by hand instead of
  sleeping.

  * `monotonic_time/2` is for durations and deadlines. It never jumps.
  * `system_time/2` is for timestamps. It can jump (NTP, suspend, a user
    changing the clock), so never subtract two system times to get a
    duration.

  `system/0` returns the real clock.
  """

  @type t :: {module(), term()}
  @type dest :: pid() | atom()

  @doc "Returns monotonic time in `unit`."
  @callback monotonic_time(state :: term(), System.time_unit()) :: integer()

  @doc "Returns system (wall clock) time since the Unix epoch in `unit`."
  @callback system_time(state :: term(), System.time_unit()) :: integer()

  @doc "Blocks the caller for `ms` milliseconds of clock time."
  @callback sleep(state :: term(), ms :: non_neg_integer()) :: :ok

  @doc "Sends `message` to `dest` after `ms` milliseconds of clock time."
  @callback send_after(state :: term(), dest(), message :: term(), ms :: non_neg_integer()) ::
              reference()

  @doc """
  Cancels a timer. Returns the milliseconds that were left, or `false` if
  the timer already fired or does not exist.
  """
  @callback cancel_timer(state :: term(), reference()) :: non_neg_integer() | false

  @doc "Returns the real clock, backed by the BEAM's time functions."
  @spec system() :: t()
  def system, do: {AB.Observe.Clock.System, nil}

  @doc "Returns monotonic time from `clock` in `unit` (default `:millisecond`)."
  @spec monotonic_time(t(), System.time_unit()) :: integer()
  def monotonic_time({module, state}, unit \\ :millisecond),
    do: module.monotonic_time(state, unit)

  @doc "Returns system time from `clock` in `unit` (default `:millisecond`)."
  @spec system_time(t(), System.time_unit()) :: integer()
  def system_time({module, state}, unit \\ :millisecond), do: module.system_time(state, unit)

  @doc "Blocks the caller for `ms` milliseconds of `clock` time."
  @spec sleep(t(), non_neg_integer()) :: :ok
  def sleep({module, state}, ms) when is_integer(ms) and ms >= 0, do: module.sleep(state, ms)

  @doc "Sends `message` to `dest` after `ms` milliseconds of `clock` time."
  @spec send_after(t(), dest(), term(), non_neg_integer()) :: reference()
  def send_after({module, state}, dest, message, ms)
      when (is_pid(dest) or is_atom(dest)) and is_integer(ms) and ms >= 0,
      do: module.send_after(state, dest, message, ms)

  @doc "Cancels a timer started with `send_after/4` on the same clock."
  @spec cancel_timer(t(), reference()) :: non_neg_integer() | false
  def cancel_timer({module, state}, ref) when is_reference(ref),
    do: module.cancel_timer(state, ref)

  @doc """
  Returns the milliseconds left until `deadline`, a monotonic time in
  milliseconds, never below zero. Use it for receive timeouts.
  """
  @spec remaining(t(), integer()) :: non_neg_integer()
  def remaining(clock, deadline) when is_integer(deadline),
    do: max(deadline - monotonic_time(clock, :millisecond), 0)
end
