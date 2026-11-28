defmodule AB.HTTP.SessionStore do
  @moduledoc """
  Supervised per-session access token store backed by ETS.

  Plaintext tokens are never sent to this GenServer, never kept in process
  state, and never stored in ETS. Callers generate tokens and hash them with
  SHA-256 before registering or verifying, so crash reports and state dumps
  cannot disclose secrets.

  Hot-path verification through a `AB.HTTP.SessionStore.Handle` reads ETS
  directly with `read_concurrency: true` and never blocks on the GenServer
  mailbox. Session expiration uses monotonic time from `AB.Observe.Clock`, so
  system clock jumps (weather W7) never expire or extend tokens.

  When started with a supervisor-owned `:table` (as `AB.HTTP.Server` does),
  active sessions survive a `SessionStore` crash and restart (weather W1).

  ## Telemetry

    * `[:ab, :http, :session, :issued]` with `%{count: 1}` and metadata
      `:session_id` and `rung: 14`.
    * `[:ab, :http, :session, :revoked]` with `%{count: n}` and `rung: 14`.
    * `[:ab, :http, :session, :swept]` with `%{count: n}` and `rung: 14`.
  """

  use GenServer

  alias AB.HTTP.Session
  alias AB.HTTP.Token
  alias AB.Observe.Clock
  alias AB.Observe.Fault
  alias AB.Observe.Label
  alias AB.Observe.Telemetry

  @call_timeout 5_000
  @default_max_sessions 256
  @default_sweep_interval_ms 60_000
  @default_max_heap_words 8 * 1024 * 1024

  defmodule Handle do
    @moduledoc """
    Lock-free read handle for verifying tokens directly against the store's ETS
    table without calling the `AB.HTTP.SessionStore` GenServer.

    When the store is addressed by a registered name or `:via` tuple, `:store`
    allows transparent fallback to the restarted store if a standalone store's
    ETS table is replaced after a crash.
    """

    @enforce_keys [:table, :clock]
    defstruct [:table, :clock, :store, :namespace]

    @type t :: %__MODULE__{
            table: :ets.table(),
            clock: AB.Observe.Clock.t(),
            store: GenServer.server() | nil,
            namespace: term()
          }
  end

  @type server :: GenServer.server()
  @type store_or_handle :: server() | Handle.t()
  @type ttl :: pos_integer() | :infinity
  @type start_option ::
          {:name, GenServer.name() | nil}
          | {:id, Label.id()}
          | {:table, :ets.table() | nil}
          | {:namespace, term()}
          | {:clock, Clock.t()}
          | {:max_sessions, pos_integer()}
          | {:default_ttl_ms, ttl()}
          | {:sweep_interval_ms, pos_integer() | nil}
          | {:max_heap_words, pos_integer() | nil}
  @type issue_option ::
          {:ttl_ms, ttl()}
          | {:metadata, map()}
          | {:byte_length, 16..128}
  @type verify_error :: :invalid_token | :expired_token | :store_unavailable

  @doc """
  Starts a supervised session store.

  Options:

    * `:name` - optional GenServer name (default `nil`).
    * `:id` - process label identifier (default `"default"`).
    * `:table` - optional existing ETS table to use so sessions survive
      restarts of this process.
    * `:clock` - `AB.Observe.Clock.t()` (default `AB.Observe.Clock.system/0`).
    * `:max_sessions` - maximum concurrent sessions (default `256`).
    * `:default_ttl_ms` - default session TTL in monotonic milliseconds or
      `:infinity` (default `:infinity`).
    * `:sweep_interval_ms` - periodic expiry sweep interval in milliseconds, or
      `nil` to disable background sweeps (default `60_000`).
    * `:max_heap_words` - process heap cap in words (default `8 * 1024 * 1024`).
  """
  @spec start_link([start_option()]) :: GenServer.on_start()
  def start_link(opts \\ []) do
    case validate_start_options(opts) do
      {:ok, config} ->
        gen_opts = if config.name, do: [name: config.name], else: []
        GenServer.start_link(__MODULE__, config, gen_opts)

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Returns a lock-free read handle for direct ETS verification."
  @spec handle(server()) :: {:ok, Handle.t()} | {:error, :store_unavailable}
  def handle(store) do
    {:ok, GenServer.call(store, {:handle, store}, @call_timeout)}
  catch
    :exit, _reason -> {:error, :store_unavailable}
  end

  @doc """
  Issues a new session token and stores only its SHA-256 digest.

  Returns `{:ok, token, session}` or `{:error, reason}`. The returned `token`
  is the only plaintext copy; it is never stored or logged by the store.
  """
  @spec issue(server(), [issue_option()]) ::
          {:ok, String.t(), Session.t()}
          | {:error, :max_sessions_reached | :invalid_options | :store_unavailable}
  def issue(store, opts \\ []) do
    with {:ok, validated} <- validate_issue_options(opts) do
      token = Token.generate(validated.byte_length)
      digest = Token.digest(token)
      call_ref = make_ref()
      deadline_ms = System.monotonic_time(:millisecond) + @call_timeout

      try do
        case GenServer.call(
               store,
               {:register, digest, validated.ttl_ms, validated.metadata, deadline_ms, call_ref},
               @call_timeout
             ) do
          {:ok, %Session{} = session} ->
            flush_rollback_hint(call_ref)
            {:ok, token, session}

          {:error, reason} ->
            flush_rollback_hint(call_ref)
            {:error, reason}
        end
      catch
        :exit, _reason ->
          # Roll back any unacknowledged ETS insertion even if the store PID
          # died after :ets.insert and before sending its reply.
          rollback_unacknowledged_register(store, call_ref, digest)
          {:error, :store_unavailable}
      end
    end
  end

  @doc """
  Verifies a candidate access token against a `Handle` (direct ETS read) or a
  running `SessionStore` process.
  """
  @spec verify(store_or_handle(), term()) :: {:ok, Session.t()} | {:error, verify_error()}
  def verify(%Handle{} = handle, token) when is_binary(token) and byte_size(token) > 0 do
    digest = Token.digest(token)

    case verify_digest_in_ets(handle.table, handle.clock, handle.namespace, digest) do
      {:error, :store_unavailable} when not is_nil(handle.store) ->
        call_store(handle.store, {:verify_digest, digest})

      result ->
        result
    end
  end

  def verify(%Handle{}, _token), do: {:error, :invalid_token}

  def verify(store, token) when is_binary(token) and byte_size(token) > 0 do
    digest = Token.digest(token)
    call_store(store, {:verify_digest, digest})
  end

  def verify(_store, _token), do: {:error, :invalid_token}

  @doc """
  Revokes a session by raw token or `{:id, session_id}`. Idempotent.
  """
  @spec revoke(server(), String.t() | {:id, String.t()}) :: :ok | {:error, :store_unavailable}
  def revoke(store, {:id, session_id}) when is_binary(session_id) do
    case call_store(store, {:revoke_id, session_id}) do
      :ok -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  def revoke(store, token) when is_binary(token) do
    digest = Token.digest(token)

    case call_store(store, {:revoke_digest, digest}) do
      :ok -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Revokes every active session in the store."
  @spec revoke_all(server()) :: :ok | {:error, :store_unavailable}
  def revoke_all(store) do
    case call_store(store, :revoke_all) do
      :ok -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Removes expired sessions immediately and returns how many were removed."
  @spec sweep(server()) :: {:ok, non_neg_integer()} | {:error, :store_unavailable}
  def sweep(store), do: call_store(store, :sweep)

  @doc "Returns all non-expired sessions (metadata and IDs only, never tokens)."
  @spec list(server()) :: {:ok, [Session.t()]} | {:error, :store_unavailable}
  def list(store), do: call_store(store, :list)

  @doc "Returns the count of non-expired sessions."
  @spec count(server()) :: {:ok, non_neg_integer()} | {:error, :store_unavailable}
  def count(store), do: call_store(store, :count)

  @impl GenServer
  def init(config) do
    Label.set(:http_session_store, config.id)
    Process.flag(:message_queue_data, :off_heap)

    if config.max_heap_words do
      Process.flag(:max_heap_size, %{
        size: config.max_heap_words,
        kill: true,
        error_logger: true
      })
    end

    {table, owns_table?} =
      case config.table do
        nil -> {:ets.new(:ab_http_sessions, [:set, :protected, read_concurrency: true]), true}
        tid -> {tid, false}
      end

    timer_ref = schedule_sweep(config.clock, config.sweep_interval_ms)

    {:ok,
     %{
       id: config.id,
       store_name: config.name,
       table: table,
       namespace: config.namespace,
       owns_table?: owns_table?,
       clock: config.clock,
       max_sessions: config.max_sessions,
       default_ttl_ms: config.default_ttl_ms,
       sweep_interval_ms: config.sweep_interval_ms,
       timer_ref: timer_ref
     }}
  end

  @impl GenServer
  def handle_call({:handle, store_ref}, _from, state) do
    persistent_store = state.store_name || resolve_persistent_store(store_ref)

    {:reply,
     %Handle{
       table: state.table,
       clock: state.clock,
       store: persistent_store,
       namespace: state.namespace
     }, state}
  end

  def handle_call(:handle, _from, state) do
    persistent_store = state.store_name || resolve_persistent_store(self())

    {:reply,
     %Handle{
       table: state.table,
       clock: state.clock,
       store: persistent_store,
       namespace: state.namespace
     }, state}
  end

  def handle_call({:register, digest, ttl_opt, metadata, deadline_ms, call_ref}, from, state) do
    if System.monotonic_time(:millisecond) > deadline_ms do
      {:reply, {:error, :store_unavailable}, state}
    else
      register_digest(digest, ttl_opt, metadata, from, call_ref, state)
    end
  end

  def handle_call({:register, digest, ttl_opt, metadata, deadline_ms}, from, state) do
    if System.monotonic_time(:millisecond) > deadline_ms do
      {:reply, {:error, :store_unavailable}, state}
    else
      register_digest(digest, ttl_opt, metadata, from, nil, state)
    end
  end

  def handle_call({:register, digest, ttl_opt, metadata}, from, state) do
    register_digest(digest, ttl_opt, metadata, from, nil, state)
  end

  def handle_call({:verify_digest, digest}, _from, state) do
    {:reply, verify_digest_in_ets(state.table, state.clock, state.namespace, digest), state}
  end

  def handle_call({:revoke_digest, digest}, _from, state) do
    removed =
      case :ets.take(state.table, storage_key(state.namespace, digest)) do
        [] -> 0
        [_entry] -> 1
      end

    emit_revoked(removed)
    {:reply, :ok, state}
  end

  def handle_call({:revoke_id, session_id}, _from, state) do
    keys =
      fold_namespace(state.table, state.namespace, [], fn key, %Session{id: id}, acc ->
        if id == session_id, do: [key | acc], else: acc
      end)

    Enum.each(keys, &:ets.delete(state.table, &1))
    emit_revoked(length(keys))
    {:reply, :ok, state}
  end

  def handle_call(:revoke_all, _from, state) do
    removed = clear_namespace(state.table, state.namespace)
    emit_revoked(removed)
    {:reply, :ok, state}
  end

  def handle_call(:sweep, _from, state) do
    now_ms = Clock.monotonic_time(state.clock, :millisecond)
    swept = sweep_expired(state.table, state.namespace, now_ms)
    {:reply, {:ok, swept}, state}
  end

  def handle_call(:list, _from, state) do
    now_ms = Clock.monotonic_time(state.clock, :millisecond)

    sessions =
      fold_namespace(state.table, state.namespace, [], fn _key, %Session{} = session, acc ->
        if Session.expired?(session, now_ms), do: acc, else: [session | acc]
      end)

    {:reply, {:ok, sessions}, state}
  end

  def handle_call(:count, _from, state) do
    now_ms = Clock.monotonic_time(state.clock, :millisecond)

    active =
      fold_namespace(state.table, state.namespace, 0, fn _key, %Session{} = session, acc ->
        if Session.expired?(session, now_ms), do: acc, else: acc + 1
      end)

    {:reply, {:ok, active}, state}
  end

  @impl GenServer
  def handle_cast({:cancel_register, digest}, state) do
    removed =
      case :ets.take(state.table, storage_key(state.namespace, digest)) do
        [] -> 0
        [_entry] -> 1
      end

    emit_revoked(removed)
    {:noreply, state}
  end

  def handle_cast(_message, state), do: {:noreply, state}

  @impl GenServer
  def handle_info(:sweep, state) do
    now_ms = Clock.monotonic_time(state.clock, :millisecond)
    _ = sweep_expired(state.table, state.namespace, now_ms)
    timer_ref = schedule_sweep(state.clock, state.sweep_interval_ms)
    {:noreply, %{state | timer_ref: timer_ref}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, state) do
    if state.timer_ref do
      _ = Clock.cancel_timer(state.clock, state.timer_ref)
    end

    :ok
  end

  defp register_digest(digest, ttl_opt, metadata, from, call_ref, state) do
    now_ms = Clock.monotonic_time(state.clock, :millisecond)
    ttl_ms = if ttl_opt == :default, do: state.default_ttl_ms, else: ttl_opt

    if namespace_size(state.table, state.namespace) >= state.max_sessions do
      _ = sweep_expired(state.table, state.namespace, now_ms)
    end

    if namespace_size(state.table, state.namespace) >= state.max_sessions do
      {:reply, {:error, :max_sessions_reached}, state}
    else
      session = %Session{
        id: generate_session_id(),
        issued_at_ms: now_ms,
        expires_at_ms: compute_expiry(now_ms, ttl_ms),
        metadata: metadata
      }

      key = storage_key(state.namespace, digest)

      # Deliver the rollback target before writing to ETS so a hard kill
      # between :ets.insert and the reply still lets the caller delete the
      # unacknowledged entry from a supervisor-owned table.
      case {call_ref, from} do
        {ref, {caller_pid, _tag}} when is_reference(ref) and is_pid(caller_pid) ->
          send(caller_pid, {:ab_http_session_target, ref, state.table, key, state.store_name})

        _ ->
          :ok
      end

      :ets.insert(state.table, {key, session})
      _ = Fault.point([:http, :session_store, :after_insert], %{store_id: state.id})

      Telemetry.execute([:ab, :http, :session, :issued], %{count: 1}, %{
        rung: 14,
        session_id: session.id
      })

      {:reply, {:ok, session}, state}
    end
  end

  defp flush_rollback_hint(call_ref) do
    receive do
      {:ab_http_session_target, ^call_ref, _table, _key, _store_name} -> :ok
    after
      0 -> :ok
    end
  end

  defp rollback_unacknowledged_register(store, call_ref, digest) do
    receive do
      {:ab_http_session_target, ^call_ref, table, key, persistent_name} ->
        case safe_ets_take(table, key) do
          {:ok, [_entry]} ->
            emit_revoked(1)

          _not_removed ->
            safe_cast(persistent_name || store, {:cancel_register, digest})
        end
    after
      0 ->
        safe_cast(store, {:cancel_register, digest})
    end
  end

  defp safe_ets_take(table, key) do
    {:ok, :ets.take(table, key)}
  rescue
    ArgumentError -> :error
  end

  defp resolve_persistent_store(store) when is_pid(store) do
    case Process.info(self(), :registered_name) do
      {:registered_name, name} when is_atom(name) -> name
      _ -> nil
    end
  end

  defp resolve_persistent_store(store), do: store

  defp verify_digest_in_ets(table, clock, namespace, digest) do
    key = storage_key(namespace, digest)

    case :ets.lookup(table, key) do
      [{stored_key, %Session{} = session}] ->
        stored_digest = extract_digest(namespace, stored_key)

        if is_binary(stored_digest) and :crypto.hash_equals(stored_digest, digest) do
          now_ms = Clock.monotonic_time(clock, :millisecond)

          if Session.expired?(session, now_ms) do
            {:error, :expired_token}
          else
            {:ok, session}
          end
        else
          {:error, :invalid_token}
        end

      [] ->
        {:error, :invalid_token}
    end
  rescue
    ArgumentError -> {:error, :store_unavailable}
  end

  defp sweep_expired(table, namespace, now_ms) do
    expired_keys =
      fold_namespace(table, namespace, [], fn key, %Session{} = session, acc ->
        if Session.expired?(session, now_ms), do: [key | acc], else: acc
      end)

    Enum.each(expired_keys, &:ets.delete(table, &1))
    count = length(expired_keys)

    if count > 0 do
      Telemetry.execute([:ab, :http, :session, :swept], %{count: count}, %{rung: 14})
    end

    count
  end

  defp storage_key(nil, digest), do: digest
  defp storage_key(namespace, digest), do: {namespace, digest}

  defp extract_digest(nil, digest), do: digest
  defp extract_digest(namespace, {namespace, digest}), do: digest
  defp extract_digest(_namespace, _other), do: nil

  defp namespace_size(table, nil), do: :ets.info(table, :size)

  defp namespace_size(table, namespace) do
    :ets.select_count(table, namespace_match_spec(namespace))
  end

  defp clear_namespace(table, nil) do
    removed = :ets.info(table, :size)
    :ets.delete_all_objects(table)
    removed
  end

  defp clear_namespace(table, namespace) do
    :ets.select_delete(table, namespace_match_spec(namespace))
  end

  defp namespace_match_spec(namespace) do
    [{{{:"$1", :_}, :_}, [{:"=:=", :"$1", {:const, namespace}}], [true]}]
  end

  defp fold_namespace(table, nil, acc, fun) do
    :ets.foldl(
      fn {key, %Session{} = session}, current -> fun.(key, session, current) end,
      acc,
      table
    )
  end

  defp fold_namespace(table, namespace, acc, fun) do
    :ets.foldl(
      fn
        {{^namespace, _digest} = key, %Session{} = session}, current ->
          fun.(key, session, current)

        _other, current ->
          current
      end,
      acc,
      table
    )
  end

  defp safe_cast(store, msg) do
    GenServer.cast(store, msg)
  rescue
    ArgumentError -> :ok
  end

  defp emit_revoked(0), do: :ok

  defp emit_revoked(count) do
    Telemetry.execute([:ab, :http, :session, :revoked], %{count: count}, %{rung: 14})
  end

  defp schedule_sweep(_clock, nil), do: nil

  defp schedule_sweep(clock, interval_ms) do
    Clock.send_after(clock, self(), :sweep, interval_ms)
  end

  defp compute_expiry(_now_ms, :infinity), do: nil
  defp compute_expiry(now_ms, ttl_ms), do: now_ms + ttl_ms

  defp generate_session_id do
    "sess_" <> (12 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower))
  end

  defp call_store(store, request) do
    GenServer.call(store, request, @call_timeout)
  catch
    :exit, _reason -> {:error, :store_unavailable}
  end

  defp validate_start_options(opts) do
    with true <- Keyword.keyword?(opts),
         {:ok, opts} <-
           Keyword.validate(opts,
             name: nil,
             id: "default",
             table: nil,
             namespace: nil,
             clock: Clock.system(),
             max_sessions: @default_max_sessions,
             default_ttl_ms: :infinity,
             sweep_interval_ms: @default_sweep_interval_ms,
             max_heap_words: @default_max_heap_words
           ),
         :ok <- validate_label_id(opts[:id]),
         true <- valid_clock?(opts[:clock]),
         true <- valid_pos_int?(opts[:max_sessions]),
         true <- valid_ttl?(opts[:default_ttl_ms]),
         true <- is_nil(opts[:sweep_interval_ms]) or valid_pos_int?(opts[:sweep_interval_ms]),
         true <- is_nil(opts[:max_heap_words]) or valid_pos_int?(opts[:max_heap_words]),
         true <- valid_ets_table_opt?(opts[:table]) do
      {:ok, Map.new(opts)}
    else
      _ -> {:error, :invalid_options}
    end
  end

  defp validate_issue_options(opts) do
    with true <- Keyword.keyword?(opts),
         {:ok, opts} <-
           Keyword.validate(opts, ttl_ms: :default, metadata: %{}, byte_length: 32),
         true <- opts[:ttl_ms] == :default or valid_ttl?(opts[:ttl_ms]),
         true <- is_map(opts[:metadata]) and not is_struct(opts[:metadata]),
         true <- is_integer(opts[:byte_length]) and opts[:byte_length] in 16..128 do
      {:ok, Map.new(opts)}
    else
      _ -> {:error, :invalid_options}
    end
  end

  defp validate_label_id(id) do
    _ = Label.build(:http_session_store, id)
    :ok
  rescue
    ArgumentError -> :error
  end

  defp valid_clock?({mod, _state}) when is_atom(mod) and not is_nil(mod), do: true
  defp valid_clock?(_other), do: false

  defp valid_ttl?(:infinity), do: true
  defp valid_ttl?(ms), do: valid_pos_int?(ms)

  defp valid_pos_int?(value), do: is_integer(value) and value > 0

  defp valid_ets_table_opt?(nil), do: true
  defp valid_ets_table_opt?(ref) when is_reference(ref), do: :ets.info(ref) != :undefined
  defp valid_ets_table_opt?(name) when is_atom(name), do: :ets.whereis(name) != :undefined
  defp valid_ets_table_opt?(_other), do: false
end
