defmodule AB.HTTP.Server do
  @moduledoc """
  Supervised loopback HTTP server built on Bandit and Plug.

  ## Security guarantees

    * Binds strictly to `127.0.0.1` and/or `::1` (`ipv6_v6only: true`). Wildcard
      and non-loopback addresses return `{:error, :non_loopback_ip}` before any
      process or socket starts.
    * Enforces header limits at both the Bandit wire layer and the Plug layer.
    * Refuses missing, malformed, duplicate, foreign and DNS-rebinding `Host`
      headers and wrong ports against the server's actual bound port(s).
    * Requires a per-session access token verified in constant time via SHA-256
      digests. Plaintext tokens are never kept in supervisor specs, GenServer
      state, ETS tables, logs or telemetry.

  ## Supervision tree

      AB.HTTP.Server (Supervisor, :one_for_one, owns runtime & sessions ETS)
      |-- AB.HTTP.SessionStore (optional, embedded by default)
      `-- AB.HTTP.Server.ListenersSupervisor (Supervisor, :rest_for_one)
          |-- Bandit listener(s) (127.0.0.1 and/or ::1)
          `-- AB.HTTP.Server.Registrar

  Because the server supervisor owns the ETS tables, active sessions survive a
  crash of either `AB.HTTP.SessionStore` or any Bandit listener (weather W1).
  """

  use Supervisor

  alias AB.HTTP.Bind
  alias AB.HTTP.Server.ListenersSupervisor
  alias AB.HTTP.Server.Registrar
  alias AB.HTTP.Session
  alias AB.HTTP.SessionStore
  alias AB.HTTP.Token
  alias AB.Observe.Clock
  alias AB.Observe.Label

  @default_num_acceptors 4
  @default_num_connections 256
  @default_read_timeout 15_000
  @default_shutdown_timeout 5_000
  @default_init_timeout 5_000
  @default_max_requests 1_000
  @default_max_header_count 50
  @default_max_header_bytes 4_096
  @default_max_total_header_bytes 16_384
  @default_max_request_line_bytes 4_096
  @default_max_request_path_bytes 2_048
  @default_max_body_bytes 1_048_576
  @default_max_token_bytes 512
  @min_embedded_token_bytes 22
  @default_max_heap_words 16 * 1024 * 1024
  @default_max_sessions 256
  @default_sweep_interval_ms 60_000
  @default_max_restarts 5
  @default_max_seconds 5

  @type server_ref :: Supervisor.supervisor() | Label.id()
  @type server_info :: %{
          id: Label.id(),
          ip: Bind.ip(),
          port: 1..65_535,
          url: String.t(),
          ports: [1..65_535],
          listeners: [Registrar.listener_entry()]
        }
  @type validation_error ::
          Bind.error_reason()
          | :invalid_id
          | :invalid_options

  @doc "Returns a supervisor child specification for an `AB.HTTP.Server`."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    id = Keyword.get(opts, :id, __MODULE__)
    scrubbed_opts = scrub_plaintext_tokens(opts)

    %{
      id: {__MODULE__, id},
      start: {__MODULE__, :start_link, [scrubbed_opts]},
      type: :supervisor,
      restart: :permanent,
      shutdown: :infinity
    }
  end

  @doc """
  Starts a supervised loopback HTTP server.

  Returns `{:ok, pid}` or `{:error, reason}`. Non-loopback bind addresses
  return `{:error, :non_loopback_ip}` before any process starts.
  """
  @spec start_link(keyword()) :: Supervisor.on_start() | {:error, validation_error()}
  def start_link(opts) do
    case validate_options(opts) do
      {:ok, config} ->
        sup_opts =
          case config.name do
            nil -> []
            name -> [name: name]
          end

        Supervisor.start_link(__MODULE__, config, sup_opts)

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Validates server start options without starting any processes or sockets.

  Any plaintext `:token` or `:tokens` are hashed immediately into SHA-256
  digests and discarded so secrets never enter supervisor child specs.
  """
  @spec validate_options(term()) :: {:ok, map()} | {:error, validation_error()}
  def validate_options(opts) do
    with true <- Keyword.keyword?(opts),
         {:ok, opts} <- validate_known_keys(opts),
         {:ok, id} <- validate_id(opts),
         {:ok, name} <- validate_name(opts, id),
         {:ok, ips} <- validate_bind_ips(opts),
         {:ok, port} <- Bind.validate_port(opts[:port]),
         :ok <- validate_plug(opts[:plug]),
         :ok <- validate_limits(opts),
         {:ok, auth} <- validate_auth(opts),
         :ok <- validate_flags(opts) do
      {:ok,
       %{
         id: id,
         name: name,
         ips: ips,
         port: port,
         plug: opts[:plug],
         auth: auth,
         clock: opts[:clock],
         max_sessions: opts[:max_sessions],
         session_ttl_ms: opts[:session_ttl_ms],
         sweep_interval_ms: opts[:sweep_interval_ms],
         allow_localhost: opts[:allow_localhost],
         check_remote_ip: opts[:check_remote_ip],
         token_sources: opts[:token_sources],
         exempt_paths: opts[:exempt_paths],
         realm: opts[:realm],
         security_headers: opts[:security_headers],
         max_header_count: opts[:max_header_count],
         max_header_bytes: opts[:max_header_bytes],
         max_total_header_bytes: opts[:max_total_header_bytes],
         max_request_line_bytes: opts[:max_request_line_bytes],
         max_request_path_bytes: opts[:max_request_path_bytes],
         max_body_bytes: opts[:max_body_bytes],
         max_token_bytes: opts[:max_token_bytes],
         max_heap_words: opts[:max_heap_words],
         max_requests: opts[:max_requests],
         num_acceptors: opts[:num_acceptors],
         num_connections: opts[:num_connections],
         read_timeout: opts[:read_timeout],
         header_timeout: opts[:header_timeout] || opts[:read_timeout],
         shutdown_timeout: opts[:shutdown_timeout],
         init_timeout: opts[:init_timeout],
         runtime_table: opts[:runtime_table],
         runtime_key_prefix: opts[:runtime_key_prefix],
         sessions_table: opts[:sessions_table],
         sessions_namespace: opts[:sessions_namespace],
         startup_log: opts[:startup_log],
         max_restarts: opts[:max_restarts],
         max_seconds: opts[:max_seconds]
       }}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_options}
    end
  end

  @doc """
  Returns live listener addresses, ports and URLs for a running server.
  """
  @spec info(server_ref()) :: {:ok, server_info()} | {:error, :not_running | term()}
  def info(server) do
    with {:ok, meta} <- lookup_meta(server),
         {:ok, listeners} <- current_listeners(meta) do
      [primary | _] = listeners

      {:ok,
       %{
         id: meta.id,
         ip: primary.ip,
         port: primary.port,
         url: primary.url,
         ports: Enum.map(listeners, & &1.port),
         listeners: listeners
       }}
    end
  end

  @doc "Issues a new per-session access token on the server's session store."
  @spec issue_token(server_ref(), [SessionStore.issue_option()]) ::
          {:ok, String.t(), Session.t()}
          | {:error,
             :no_session_store
             | :not_running
             | :max_sessions_reached
             | :invalid_options
             | :store_unavailable}
  def issue_token(server, opts \\ []) do
    with {:ok, meta} <- lookup_meta(server),
         {:ok, store} <- extract_session_store(meta),
         {:ok, fitted_opts} <- fit_token_byte_length(opts, meta.max_token_bytes) do
      SessionStore.issue(store, fitted_opts)
    end
  end

  @doc "Revokes a session token (by raw token or `{:id, session_id}`)."
  @spec revoke_token(server_ref(), String.t() | {:id, String.t()}) ::
          :ok | {:error, :no_session_store | :not_running | :store_unavailable}
  def revoke_token(server, token_or_id) do
    with {:ok, store} <- session_store(server) do
      SessionStore.revoke(store, token_or_id)
    end
  end

  @doc "Revokes every active session token on the server's session store."
  @spec revoke_all_tokens(server_ref()) ::
          :ok | {:error, :no_session_store | :not_running | :store_unavailable}
  def revoke_all_tokens(server) do
    with {:ok, store} <- session_store(server) do
      SessionStore.revoke_all(store)
    end
  end

  @doc "Verifies a candidate token against the server's active authentication backend."
  @spec verify_token(server_ref(), term()) ::
          {:ok, Session.t() | :static}
          | {:error, SessionStore.verify_error() | :not_running}
  def verify_token(server, token) do
    with {:ok, meta} <- lookup_meta(server),
         {:ok, valid_token} <- validate_candidate_token(token, meta.max_token_bytes) do
      case meta.auth_verifier do
        {:handle, handle} ->
          SessionStore.verify(handle, valid_token)

        {:store, store} ->
          SessionStore.verify(store, valid_token)

        {:digests, digests} ->
          if Token.match_any_digest?(valid_token, digests),
            do: {:ok, :static},
            else: {:error, :invalid_token}
      end
    end
  end

  @doc "Returns the `AB.HTTP.SessionStore` server reference for a running server."
  @spec session_store(server_ref()) ::
          {:ok, SessionStore.server()} | {:error, :no_session_store | :not_running}
  def session_store(server) do
    with {:ok, meta} <- lookup_meta(server) do
      case meta.session_store do
        nil -> {:error, :no_session_store}
        store -> {:ok, store}
      end
    end
  end

  @impl Supervisor
  def init(config) do
    Label.set(:http_server, config.id)

    # Owned by StateKeeper (for managed servers) or this supervisor (for direct
    # child specs) so listener restarts and SessionStore crashes preserve both
    # runtime metadata and active session digests.
    runtime_table =
      config.runtime_table ||
        :ets.new(:ab_http_runtime, [:set, :public, read_concurrency: true])

    if config.port > 0 do
      :ets.insert(
        runtime_table,
        {runtime_key(config.runtime_key_prefix, :ports), MapSet.new([config.port])}
      )
    end

    {store_children, require_token_backend, store_ref, auth_verifier} = prepare_auth(config)

    require_token_opts =
      require_token_backend ++
        [
          sources: config.token_sources,
          max_token_bytes: config.max_token_bytes,
          realm: config.realm,
          exempt_paths: config.exempt_paths
        ]

    allowed_ports_ref =
      if config.runtime_key_prefix != nil do
        {:runtime_table, runtime_table, config.runtime_key_prefix}
      else
        {:runtime_table, runtime_table}
      end

    pipeline_opts = [
      plug: config.plug,
      security_headers: config.security_headers,
      header_limits: [
        max_header_count: config.max_header_count,
        max_header_bytes: config.max_header_bytes,
        max_total_header_bytes: config.max_total_header_bytes,
        max_request_path_bytes: config.max_request_path_bytes
      ],
      host_check: [
        allowed_ports: allowed_ports_ref,
        allow_localhost: config.allow_localhost,
        check_remote_ip: config.check_remote_ip
      ],
      require_token: require_token_opts,
      body_limit: [max_body_bytes: config.max_body_bytes, read_timeout: config.read_timeout],
      header_timeout: config.header_timeout,
      max_heap_words: config.max_heap_words
    ]

    meta = %{
      id: config.id,
      runtime_table: runtime_table,
      runtime_key_prefix: config.runtime_key_prefix,
      session_store: store_ref,
      auth_verifier: auth_verifier,
      max_token_bytes: config.max_token_bytes
    }

    # Always index the server by its logical ID so lookup and stop_server(id)
    # work even when a caller supplies a custom :name or name: nil.
    if config.name != {:via, Registry, {AB.HTTP.Registry, {:server, config.id}}} do
      _ = Registry.register(AB.HTTP.Registry, {:server, config.id}, nil)
    end

    {:ok, _owner} = Registry.register(AB.HTTP.Registry, {:server_meta, self()}, meta)

    listeners_config =
      config
      |> Map.put(:runtime_table, runtime_table)
      |> Map.put(:pipeline_opts, pipeline_opts)

    children = store_children ++ [{ListenersSupervisor, listeners_config}]

    Supervisor.init(children,
      strategy: :one_for_one,
      max_restarts: config.max_restarts,
      max_seconds: config.max_seconds
    )
  end

  defp prepare_auth(%{auth: :embedded_store} = config) do
    sessions_table =
      config.sessions_table ||
        :ets.new(:ab_http_sessions, [:set, :public, read_concurrency: true])

    store_name = {:via, Registry, {AB.HTTP.Registry, {:session_store, config.id}}}

    handle = %SessionStore.Handle{
      table: sessions_table,
      clock: config.clock,
      store: store_name,
      namespace: config.sessions_namespace
    }

    child =
      {SessionStore,
       name: store_name,
       id: config.id,
       table: sessions_table,
       namespace: config.sessions_namespace,
       clock: config.clock,
       max_sessions: config.max_sessions,
       default_ttl_ms: config.session_ttl_ms,
       sweep_interval_ms: config.sweep_interval_ms}

    {[child], [session_store: handle], store_name, {:handle, handle}}
  end

  defp prepare_auth(%{auth: {:external_store, %SessionStore.Handle{} = handle}}) do
    {[], [session_store: handle], nil, {:handle, handle}}
  end

  defp prepare_auth(%{auth: {:external_store, store}}) do
    {[], [session_store: store], store, {:store, store}}
  end

  defp prepare_auth(%{auth: {:static_digests, digests}}) do
    {[], [token_digests: digests], nil, {:digests, digests}}
  end

  defp lookup_meta(server) do
    with pid when is_pid(pid) <- resolve_server_pid(server),
         [{^pid, meta}] <- safe_registry_lookup({:server_meta, pid}) do
      {:ok, meta}
    else
      _ -> {:error, :not_running}
    end
  end

  defp resolve_server_pid(server) when is_pid(server), do: server

  defp resolve_server_pid(server) when is_tuple(server) do
    GenServer.whereis(server)
  rescue
    ArgumentError -> nil
  end

  defp resolve_server_pid(server) when is_atom(server) do
    case safe_registry_lookup({:server, server}) do
      [{pid, _value}] -> pid
      [] -> Process.whereis(server)
    end
  end

  defp resolve_server_pid(server) do
    case safe_registry_lookup({:server, server}) do
      [{pid, _value}] -> pid
      [] -> nil
    end
  end

  defp safe_registry_lookup(key) do
    Registry.lookup(AB.HTTP.Registry, key)
  rescue
    ArgumentError -> []
  end

  defp current_listeners(meta) do
    case Registrar.refresh(meta.id) do
      {:ok, [_ | _] = listeners} ->
        {:ok, listeners}

      {:error, _reason} ->
        key = runtime_key(meta.runtime_key_prefix, :listeners)

        case :ets.lookup(meta.runtime_table, key) do
          [{^key, [_ | _] = listeners}] -> {:ok, listeners}
          _ -> {:error, :not_running}
        end
    end
  rescue
    ArgumentError -> {:error, :not_running}
  end

  defp runtime_key(nil, key), do: key
  defp runtime_key(prefix, key), do: {prefix, key}

  defp validate_known_keys(opts) do
    Keyword.validate(opts, [
      :plug,
      :id,
      :name,
      :ip,
      :ips,
      :session_store,
      :token,
      :tokens,
      :token_digests,
      :runtime_table,
      :runtime_key_prefix,
      :sessions_table,
      :sessions_namespace,
      port: 0,
      clock: Clock.system(),
      max_sessions: @default_max_sessions,
      session_ttl_ms: :infinity,
      sweep_interval_ms: @default_sweep_interval_ms,
      allow_localhost: true,
      check_remote_ip: true,
      token_sources: [:bearer],
      exempt_paths: [],
      realm: "agent_builder",
      security_headers: [],
      max_header_count: @default_max_header_count,
      max_header_bytes: @default_max_header_bytes,
      max_total_header_bytes: @default_max_total_header_bytes,
      max_request_line_bytes: @default_max_request_line_bytes,
      max_request_path_bytes: @default_max_request_path_bytes,
      max_body_bytes: @default_max_body_bytes,
      max_token_bytes: @default_max_token_bytes,
      max_heap_words: @default_max_heap_words,
      max_requests: @default_max_requests,
      num_acceptors: @default_num_acceptors,
      num_connections: @default_num_connections,
      read_timeout: @default_read_timeout,
      header_timeout: nil,
      shutdown_timeout: @default_shutdown_timeout,
      init_timeout: @default_init_timeout,
      startup_log: false,
      max_restarts: @default_max_restarts,
      max_seconds: @default_max_seconds
    ])
  end

  defp validate_id(opts) do
    id = Keyword.get_lazy(opts, :id, fn -> "srv_#{System.unique_integer([:positive])}" end)

    _ = Label.build(:http_server, id)
    {:ok, id}
  rescue
    ArgumentError -> {:error, :invalid_id}
  end

  defp validate_name(opts, id) do
    case Keyword.fetch(opts, :name) do
      {:ok, nil} -> {:ok, nil}
      {:ok, name} -> {:ok, name}
      :error -> {:ok, {:via, Registry, {AB.HTTP.Registry, {:server, id}}}}
    end
  end

  defp validate_bind_ips(opts) do
    has_ip? = Keyword.has_key?(opts, :ip)
    has_ips? = Keyword.has_key?(opts, :ips)

    cond do
      has_ip? and has_ips? ->
        {:error, :invalid_options}

      has_ips? ->
        Bind.validate_ips(opts[:ips])

      has_ip? ->
        with {:ok, ip} <- Bind.validate_ip(opts[:ip]), do: {:ok, [ip]}

      true ->
        {:ok, [Bind.ipv4_loopback()]}
    end
  end

  defp validate_plug({:compiled, {:fun, fun}}) when is_function(fun, 1), do: :ok

  defp validate_plug({:compiled, {:module, mod, _opts}}) when is_atom(mod) and not is_nil(mod) do
    if plug_module?(mod), do: :ok, else: {:error, :invalid_options}
  end

  defp validate_plug(fun) when is_function(fun, 1), do: :ok

  defp validate_plug({mod, _arg}) when is_atom(mod) and not is_nil(mod) do
    if plug_module?(mod), do: :ok, else: {:error, :invalid_options}
  end

  defp validate_plug(mod) when is_atom(mod) and not is_nil(mod) do
    if plug_module?(mod), do: :ok, else: {:error, :invalid_options}
  end

  defp validate_plug(_other), do: {:error, :invalid_options}

  defp plug_module?(mod) do
    Code.ensure_loaded?(mod) and function_exported?(mod, :init, 1) and
      function_exported?(mod, :call, 2)
  end

  defp validate_auth(opts) do
    keys = [:session_store, :token, :tokens, :token_digests]
    provided = Enum.filter(keys, &Keyword.has_key?(opts, &1))
    max_token_bytes = opts[:max_token_bytes]

    case provided do
      [] ->
        {:ok, :embedded_store}

      [:session_store] ->
        if is_nil(opts[:session_store]),
          do: {:error, :invalid_options},
          else: {:ok, {:external_store, opts[:session_store]}}

      [:token] ->
        case Token.validate_token_syntax(opts[:token], max_token_bytes) do
          {:ok, token} -> {:ok, {:static_digests, [Token.digest(token)]}}
          {:error, _reason} -> {:error, :invalid_options}
        end

      [:tokens] ->
        case opts[:tokens] do
          [_ | _] = tokens ->
            if valid_token_list?(tokens, max_token_bytes) do
              {:ok, {:static_digests, Enum.map(tokens, &Token.digest/1)}}
            else
              {:error, :invalid_options}
            end

          _ ->
            {:error, :invalid_options}
        end

      [:token_digests] ->
        case opts[:token_digests] do
          [_ | _] = digests ->
            if Enum.all?(digests, &(is_binary(&1) and byte_size(&1) == 32)) do
              {:ok, {:static_digests, digests}}
            else
              {:error, :invalid_options}
            end

          _ ->
            {:error, :invalid_options}
        end

      _multiple ->
        {:error, :invalid_options}
    end
  end

  @doc false
  @spec scrub_for_storage(keyword(), map()) :: keyword()
  def scrub_for_storage(opts, _config), do: scrub_plaintext_tokens(opts)

  # Always strip plaintext :token / :tokens before options enter a supervisor
  # child spec or ETS table, even when auth options are invalid or conflicting.
  defp scrub_plaintext_tokens(opts) when is_list(opts) do
    if Keyword.keyword?(opts) and
         (Keyword.has_key?(opts, :token) or Keyword.has_key?(opts, :tokens)) do
      auth_keys = [:session_store, :token, :tokens, :token_digests]
      provided = Enum.filter(auth_keys, &Keyword.has_key?(opts, &1))
      stripped = Keyword.drop(opts, [:token, :tokens])
      max_token_bytes = Keyword.get(opts, :max_token_bytes, @default_max_token_bytes)

      case provided do
        [:token] ->
          if valid_token_value?(opts[:token], max_token_bytes) do
            Keyword.put(stripped, :token_digests, [Token.digest(opts[:token])])
          else
            Keyword.put(stripped, :token_digests, :invalid)
          end

        [:tokens] ->
          if valid_token_list?(opts[:tokens], max_token_bytes) do
            Keyword.put(stripped, :token_digests, Enum.map(opts[:tokens], &Token.digest/1))
          else
            Keyword.put(stripped, :token_digests, :invalid)
          end

        _conflicting ->
          Keyword.put(stripped, :token_digests, :invalid)
      end
    else
      opts
    end
  end

  defp scrub_plaintext_tokens(opts), do: opts

  defp validate_candidate_token(token, max_token_bytes) do
    case Token.validate_token_syntax(token, max_token_bytes) do
      {:ok, valid} -> {:ok, valid}
      {:error, _reason} -> {:error, :invalid_token}
    end
  end

  defp extract_session_store(%{session_store: nil}), do: {:error, :no_session_store}
  defp extract_session_store(%{session_store: store}), do: {:ok, store}

  defp fit_token_byte_length(opts, max_token_bytes) when is_list(opts) do
    if Keyword.keyword?(opts) do
      case Keyword.fetch(opts, :byte_length) do
        {:ok, byte_length} when is_integer(byte_length) ->
          if encoded_token_bytes(byte_length) <= max_token_bytes do
            {:ok, opts}
          else
            {:error, :invalid_options}
          end

        {:ok, _invalid} ->
          {:ok, opts}

        :error ->
          byte_length = min(32, div(max_token_bytes * 3, 4))

          if byte_length >= 16 do
            {:ok, Keyword.put(opts, :byte_length, byte_length)}
          else
            {:error, :invalid_options}
          end
      end
    else
      {:error, :invalid_options}
    end
  end

  defp fit_token_byte_length(_opts, _max_token_bytes), do: {:error, :invalid_options}

  defp encoded_token_bytes(byte_length), do: div(byte_length * 4 + 2, 3)

  defp valid_token_value?(token, max_token_bytes)
       when is_integer(max_token_bytes) and max_token_bytes > 0 do
    match?({:ok, _}, Token.validate_token_syntax(token, max_token_bytes))
  end

  defp valid_token_value?(_token, _max_token_bytes), do: false

  defp valid_token_list?([_ | _] = tokens, max_token_bytes) do
    Enum.all?(tokens, &valid_token_value?(&1, max_token_bytes))
  end

  defp valid_token_list?(_other, _max_token_bytes), do: false

  defp validate_limits(opts) do
    pos_keys = [
      :max_sessions,
      :max_header_count,
      :max_header_bytes,
      :max_total_header_bytes,
      :max_request_line_bytes,
      :max_request_path_bytes,
      :max_body_bytes,
      :max_token_bytes,
      :max_requests,
      :num_acceptors,
      :num_connections,
      :read_timeout,
      :shutdown_timeout,
      :init_timeout,
      :max_seconds
    ]

    valid_pos? = Enum.all?(pos_keys, &(is_integer(opts[&1]) and opts[&1] > 0))
    valid_restarts? = is_integer(opts[:max_restarts]) and opts[:max_restarts] >= 0

    valid_ttl? =
      opts[:session_ttl_ms] == :infinity or
        (is_integer(opts[:session_ttl_ms]) and opts[:session_ttl_ms] > 0)

    valid_sweep? =
      is_nil(opts[:sweep_interval_ms]) or
        (is_integer(opts[:sweep_interval_ms]) and opts[:sweep_interval_ms] > 0)

    valid_header_timeout? =
      is_nil(opts[:header_timeout]) or
        (is_integer(opts[:header_timeout]) and opts[:header_timeout] > 0)

    valid_heap? =
      is_nil(opts[:max_heap_words]) or
        (is_integer(opts[:max_heap_words]) and opts[:max_heap_words] > 0)

    valid_tables? =
      valid_ets_table_opt?(opts[:runtime_table]) and
        valid_ets_table_opt?(opts[:sessions_table])

    embedded_token_ok? =
      Keyword.has_key?(opts, :session_store) or Keyword.has_key?(opts, :token) or
        Keyword.has_key?(opts, :tokens) or Keyword.has_key?(opts, :token_digests) or
        (is_integer(opts[:max_token_bytes]) and
           opts[:max_token_bytes] >= @min_embedded_token_bytes)

    if valid_pos? and valid_restarts? and valid_ttl? and valid_sweep? and valid_header_timeout? and
         valid_heap? and valid_tables? and embedded_token_ok? do
      :ok
    else
      {:error, :invalid_options}
    end
  end

  defp validate_flags(opts) do
    valid_clock? = match?({mod, _} when is_atom(mod) and not is_nil(mod), opts[:clock])

    valid_log? = opts[:startup_log] == false or opts[:startup_log] in Logger.levels()

    if valid_clock? and valid_log? and is_boolean(opts[:allow_localhost]) and
         is_boolean(opts[:check_remote_ip]) and valid_token_sources?(opts[:token_sources]) and
         valid_exempt_paths?(opts[:exempt_paths]) and valid_realm?(opts[:realm]) and
         valid_security_headers?(opts[:security_headers]) do
      :ok
    else
      {:error, :invalid_options}
    end
  end

  defp valid_token_sources?([_ | _] = sources) do
    Enum.all?(sources, fn
      :bearer -> true
      {:header, name} when is_binary(name) and byte_size(name) > 0 -> true
      {:cookie, name} when is_binary(name) and byte_size(name) > 0 -> true
      _ -> false
    end)
  end

  defp valid_token_sources?(_other), do: false

  defp valid_exempt_paths?(paths) when is_list(paths), do: Enum.all?(paths, &is_binary/1)
  defp valid_exempt_paths?(_other), do: false

  defp valid_realm?(realm) when is_binary(realm) and byte_size(realm) > 0 do
    not String.contains?(realm, ["\"", "\\", "\r", "\n", <<0>>])
  end

  defp valid_realm?(_other), do: false

  defp valid_security_headers?(opts) when is_list(opts) do
    _ = AB.HTTP.Plug.SecurityHeaders.init(opts)
    true
  rescue
    ArgumentError -> false
  end

  defp valid_security_headers?(_other), do: false

  defp valid_ets_table_opt?(nil), do: true
  defp valid_ets_table_opt?(ref) when is_reference(ref), do: :ets.info(ref) != :undefined
  defp valid_ets_table_opt?(name) when is_atom(name), do: :ets.whereis(name) != :undefined
  defp valid_ets_table_opt?(_other), do: false
end
