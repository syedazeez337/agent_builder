defmodule AB.Forge.RateLimiter do
  @moduledoc """
  Rate-limit aware process for `ab_forge`.

  Tracks primary (`429`, `x-ratelimit-remaining: 0` + `x-ratelimit-reset`) and
  secondary (`403` with `Retry-After` or secondary rate-limit message) rate
  limits per host key in a supervisor-owned ETS table so active backoff windows
  survive worker crashes (B3, B6).

  Callers read wait windows directly from ETS and sleep in their own process
  using the configured `AB.Observe.Clock`, never blocking this `GenServer` (B7).
  """

  use GenServer

  alias AB.HTTPC.Retry
  alias AB.Observe.{Clock, Label}

  @default_max_entries 256
  @default_secondary_wait_ms 60_000
  @max_secondary_backoff_exponent 4
  @call_timeout 5_000
  @heap_limit 2_000_000

  @type rate_limit_kind :: :primary | :secondary
  @type entry :: %{
          blocked_until_mono_ms: integer() | nil,
          remaining: non_neg_integer() | nil,
          limit: pos_integer() | nil,
          reset_at_unix_s: non_neg_integer() | nil,
          kind: rate_limit_kind() | :proactive,
          secondary_streak: non_neg_integer(),
          updated_mono_ms: integer()
        }

  @doc "Returns the default secondary rate-limit wait in milliseconds (60 seconds)."
  @spec default_secondary_wait_ms() :: pos_integer()
  def default_secondary_wait_ms, do: @default_secondary_wait_ms

  @doc "Starts the rate-limiter `GenServer`."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    name = Keyword.fetch!(opts, :name)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Checks whether `key` is currently inside a rate-limit wait window.

  Reads directly from the supervisor-owned ETS table without going through the
  `GenServer`. Works correctly when monotonic time is negative.
  """
  @spec check_wait(:ets.tid(), String.t(), Clock.t()) ::
          :ok | {:wait, pos_integer(), rate_limit_kind() | :proactive}
  def check_wait(table, key, clock) when is_binary(key) do
    now_mono = Clock.monotonic_time(clock, :millisecond)

    case :ets.lookup(table, key) do
      [{^key, %{blocked_until_mono_ms: until, kind: kind}}]
      when is_integer(until) and until > now_mono ->
        {:wait, until - now_mono, kind}

      _other ->
        :ok
    end
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Returns the current rate-limit snapshot for `key`, or `nil` if none exists.
  """
  @spec snapshot(:ets.tid(), String.t()) :: entry() | nil
  def snapshot(table, key) when is_binary(key) do
    case :ets.lookup(table, key) do
      [{^key, entry}] -> entry
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc """
  Inspects an HTTP response status, headers, and optional error message to
  update the rate-limit window for `key`.

  Returns `{:rate_limited, kind, wait_ms}` when the response itself was
  rejected due to a primary (`429` or `403` with remaining 0) or secondary
  (`403` with retry hint or secondary rate-limit message) rate limit, or `:ok`
  otherwise.

  A remaining count above zero never produces a proactive wait. Secondary rate
  limits without `Retry-After` wait at least `:secondary_default_wait_ms`
  (default 60 seconds) with exponential backoff on consecutive refusals, and
  never use the primary `x-ratelimit-reset` header.
  """
  @spec record_response(
          GenServer.server(),
          String.t(),
          pos_integer(),
          map(),
          String.t() | nil,
          keyword()
        ) :: :ok | {:rate_limited, rate_limit_kind(), non_neg_integer()}
  def record_response(server, key, status, headers, body_message \\ nil, opts \\ [])
      when is_binary(key) and is_integer(status) and is_map(headers) and is_list(opts) do
    clock = Keyword.get(opts, :clock, Clock.system())

    secondary_default_ms =
      max(
        Keyword.get(opts, :secondary_default_wait_ms, @default_secondary_wait_ms),
        @default_secondary_wait_ms
      )

    parsed = parse_headers(headers, clock)

    case classify(status, parsed, body_message) do
      {:rate_limited, :secondary, :backoff} ->
        wait_ms = record_secondary_backoff(server, key, parsed, secondary_default_ms, clock)
        {:rate_limited, :secondary, wait_ms}

      {:rate_limited, kind, wait_ms} ->
        persist_update(server, key, parsed, kind, wait_ms, false, clock)
        {:rate_limited, kind, wait_ms}

      {:proactive, wait_ms} ->
        persist_update(server, key, parsed, :proactive, wait_ms, true, clock)
        :ok

      :normal ->
        if parsed.remaining != nil or parsed.limit != nil or parsed.reset_at_unix_s != nil or
             status in 200..299 do
          persist_update(server, key, parsed, :proactive, nil, true, clock)
        end

        :ok
    end
  end

  @doc "Clears any stored rate-limit window for `key`."
  @spec clear(GenServer.server(), String.t()) :: :ok
  def clear(server, key) when is_binary(key) do
    GenServer.call(server, {:clear, key}, @call_timeout)
  catch
    :exit, _reason -> :ok
  end

  @doc """
  Parses `Retry-After`, `x-ratelimit-remaining`, `x-ratelimit-reset`, and
  `x-ratelimit-limit` from a lowercased response headers map.
  """
  @spec parse_headers(map(), Clock.t()) :: %{
          retry_after_ms: non_neg_integer() | nil,
          remaining: non_neg_integer() | nil,
          limit: pos_integer() | nil,
          reset_at_unix_s: non_neg_integer() | nil,
          reset_wait_ms: non_neg_integer() | nil
        }
  def parse_headers(headers, clock \\ Clock.system()) when is_map(headers) do
    retry_after_ms = Retry.parse_retry_after(headers, clock)
    remaining = parse_non_neg_int_header(headers, "x-ratelimit-remaining")
    limit = parse_pos_int_header(headers, "x-ratelimit-limit")
    reset_at_unix_s = parse_non_neg_int_header(headers, "x-ratelimit-reset")

    reset_wait_ms =
      if is_integer(reset_at_unix_s) do
        now_ms = Clock.system_time(clock, :millisecond)
        max(reset_at_unix_s * 1_000 - now_ms, 0)
      else
        nil
      end

    %{
      retry_after_ms: retry_after_ms,
      remaining: remaining,
      limit: limit,
      reset_at_unix_s: reset_at_unix_s,
      reset_wait_ms: reset_wait_ms
    }
  end

  # --- GenServer callbacks ---

  @impl GenServer
  def init(opts) do
    name = Keyword.fetch!(opts, :name)
    table = Keyword.fetch!(opts, :table)
    max_entries = Keyword.get(opts, :max_entries, @default_max_entries)

    Label.set(:forge_rate_limiter, String.byte_slice(inspect(name), 0, 128))
    Logger.metadata(rung: 12)
    Process.flag(:max_heap_size, %{size: @heap_limit, kill: true, error_logger: false})
    Process.flag(:message_queue_data, :off_heap)

    {:ok, %{table: table, max_entries: max_entries}}
  end

  @impl GenServer
  def handle_call({:update, key, entry, reset_streak?}, _from, state) do
    maybe_evict_oldest(state.table, key, state.max_entries)

    merged =
      case :ets.lookup(state.table, key) do
        [{^key, prev}] ->
          next_until =
            merge_blocked_until(
              prev.blocked_until_mono_ms,
              entry.blocked_until_mono_ms,
              entry.updated_mono_ms
            )

          streak = if reset_streak?, do: 0, else: prev.secondary_streak
          %{entry | blocked_until_mono_ms: next_until, secondary_streak: streak}

        [] ->
          entry
      end

    :ets.insert(state.table, {key, merged})
    {:reply, :ok, state}
  end

  def handle_call({:secondary_backoff, key, parsed, base_ms, now_mono}, _from, state) do
    maybe_evict_oldest(state.table, key, state.max_entries)

    {prev_until, prev_streak} =
      case :ets.lookup(state.table, key) do
        [{^key, prev}] -> {prev.blocked_until_mono_ms, prev.secondary_streak}
        [] -> {nil, 0}
      end

    exponent = min(prev_streak, @max_secondary_backoff_exponent)
    wait_ms = base_ms * Integer.pow(2, exponent)
    candidate_until = if wait_ms > 0, do: now_mono + wait_ms, else: nil
    next_until = merge_blocked_until(prev_until, candidate_until, now_mono)

    entry = %{
      blocked_until_mono_ms: next_until,
      remaining: parsed.remaining,
      limit: parsed.limit,
      reset_at_unix_s: parsed.reset_at_unix_s,
      kind: :secondary,
      secondary_streak: prev_streak + 1,
      updated_mono_ms: now_mono
    }

    :ets.insert(state.table, {key, entry})
    {:reply, wait_ms, state}
  end

  def handle_call({:clear, key}, _from, state) do
    :ets.delete(state.table, key)
    {:reply, :ok, state}
  end

  @impl GenServer
  def handle_info(_msg, state), do: {:noreply, state}

  # --- Helpers ---

  defp persist_update(server, key, parsed, kind, wait_ms, reset_streak?, clock) do
    now_mono = Clock.monotonic_time(clock, :millisecond)

    blocked_until =
      if is_integer(wait_ms) and wait_ms > 0 do
        now_mono + wait_ms
      else
        nil
      end

    entry = %{
      blocked_until_mono_ms: blocked_until,
      remaining: parsed.remaining,
      limit: parsed.limit,
      reset_at_unix_s: parsed.reset_at_unix_s,
      kind: kind,
      secondary_streak: 0,
      updated_mono_ms: now_mono
    }

    GenServer.call(server, {:update, key, entry, reset_streak?}, @call_timeout)
  catch
    :exit, _reason -> :ok
  end

  defp record_secondary_backoff(server, key, parsed, base_ms, clock) do
    now_mono = Clock.monotonic_time(clock, :millisecond)
    GenServer.call(server, {:secondary_backoff, key, parsed, base_ms, now_mono}, @call_timeout)
  catch
    :exit, _reason -> base_ms
  end

  defp merge_blocked_until(nil, b, _now_mono), do: b

  defp merge_blocked_until(a, nil, now_mono) when is_integer(a) do
    if a > now_mono, do: a, else: nil
  end

  defp merge_blocked_until(a, b, _now_mono) when is_integer(a) and is_integer(b) do
    max(a, b)
  end

  defp classify(429, parsed, _body_message) do
    cond do
      is_integer(parsed.retry_after_ms) ->
        {:rate_limited, :primary, parsed.retry_after_ms}

      parsed.remaining == 0 and is_integer(parsed.reset_wait_ms) ->
        {:rate_limited, :primary, parsed.reset_wait_ms}

      true ->
        {:rate_limited, :secondary, :backoff}
    end
  end

  defp classify(403, parsed, body_message) do
    cond do
      is_integer(parsed.retry_after_ms) ->
        {:rate_limited, :secondary, parsed.retry_after_ms}

      parsed.remaining == 0 ->
        wait_ms = parsed.reset_wait_ms || @default_secondary_wait_ms
        {:rate_limited, :primary, wait_ms}

      secondary_rate_limit_message?(body_message) ->
        {:rate_limited, :secondary, :backoff}

      true ->
        :normal
    end
  end

  defp classify(_status, %{remaining: 0, reset_wait_ms: wait_ms}, _body_message)
       when is_integer(wait_ms) and wait_ms > 0 do
    {:proactive, wait_ms}
  end

  defp classify(_status, _parsed, _body_message), do: :normal

  defp secondary_rate_limit_message?(msg) when is_binary(msg) do
    down = String.downcase(msg)

    String.contains?(down, "secondary rate limit") or
      String.contains?(down, "abuse detection") or
      String.contains?(down, "api rate limit exceeded")
  end

  defp secondary_rate_limit_message?(_other), do: false

  defp parse_non_neg_int_header(headers, name) do
    case fetch_header_first(headers, name) do
      nil ->
        nil

      raw ->
        case Integer.parse(String.trim(raw)) do
          {n, ""} when n >= 0 -> n
          _ -> nil
        end
    end
  end

  defp parse_pos_int_header(headers, name) do
    case parse_non_neg_int_header(headers, name) do
      n when is_integer(n) and n > 0 -> n
      _ -> nil
    end
  end

  defp fetch_header_first(headers, name) do
    case Map.get(headers, name) do
      [first | _] when is_binary(first) -> first
      val when is_binary(val) -> val
      _ -> nil
    end
  end

  defp maybe_evict_oldest(table, key, max_entries) do
    if :ets.info(table, :size) >= max_entries and not :ets.member(table, key) do
      case :ets.tab2list(table) do
        [] ->
          :ok

        entries ->
          {oldest_key, _} = Enum.min_by(entries, fn {_k, v} -> v.updated_mono_ms end)
          :ets.delete(table, oldest_key)
      end
    end
  end
end
