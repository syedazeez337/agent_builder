defmodule AB.Observe.Telemetry.Collector do
  @moduledoc """
  Test helper that forwards telemetry events to the attaching process.

      ref = Collector.attach([[:ab, :platform, :files, :publish]])
      on_exit(fn -> Collector.detach(ref) end)
      ...
      assert [{[:ab, :platform, :files, :publish], %{duration: _}, %{outcome: :ok}}] =
               Collector.flush(ref)

  Events arrive as messages `{AB.Observe.Telemetry.Collector, ref, event,
  measurements, metadata}`, so concurrent tests that attach their own
  collectors never see each other's messages. Events emitted by any process
  are forwarded; use `:filter` to keep only those you want.
  """

  @type event :: {[atom()], map(), map()}
  @type options :: [filter: (event() -> boolean())]

  @doc """
  Attaches a handler for `events` that sends each one to the caller.

  Pass `filter: fun` to forward only events for which `fun.({name,
  measurements, metadata})` returns true. Returns a reference that
  identifies both the handler and the messages.
  """
  @spec attach([[atom()]], options()) :: reference()
  def attach(events, opts \\ []) when is_list(events) do
    ref = make_ref()
    opts = Keyword.validate!(opts, filter: fn _event -> true end)
    filter = opts[:filter]

    if not is_function(filter, 1),
      do: raise(ArgumentError, "filter must be a one-argument function")

    config = %{pid: self(), ref: ref, filter: filter}

    :ok = :telemetry.attach_many(handler_id(ref), events, &__MODULE__.handle_event/4, config)
    ref
  end

  @doc "Detaches the handler. Safe to call more than once."
  @spec detach(reference()) :: :ok
  def detach(ref) when is_reference(ref) do
    _ = :telemetry.detach(handler_id(ref))
    :ok
  end

  @doc """
  Returns every event already received for `ref`, oldest first, and removes
  them from the mailbox. Never waits.
  """
  @spec flush(reference()) :: [event()]
  def flush(ref) when is_reference(ref) do
    receive do
      {__MODULE__, ^ref, name, measurements, metadata} ->
        [{name, measurements, metadata} | flush(ref)]
    after
      0 -> []
    end
  end

  @doc """
  Waits up to `timeout` ms for the next event for `ref`.

  Returns `{:ok, event}` or `{:error, :timeout}`.
  """
  @spec next(reference(), non_neg_integer()) :: {:ok, event()} | {:error, :timeout}
  def next(ref, timeout \\ 1_000)
      when is_reference(ref) and is_integer(timeout) and timeout >= 0 do
    receive do
      {__MODULE__, ^ref, name, measurements, metadata} -> {:ok, {name, measurements, metadata}}
    after
      timeout -> {:error, :timeout}
    end
  end

  @doc """
  The telemetry handler installed by `attach/2`. Public only so telemetry
  can call it as an external function, which is faster than a closure.
  """
  @spec handle_event([atom()], map(), map(), map()) :: :ok
  def handle_event(name, measurements, metadata, %{pid: pid, ref: ref, filter: filter}) do
    if filter.({name, measurements, metadata}) do
      send(pid, {__MODULE__, ref, name, measurements, metadata})
    end

    :ok
  end

  defp handler_id(ref), do: {__MODULE__, ref}
end
