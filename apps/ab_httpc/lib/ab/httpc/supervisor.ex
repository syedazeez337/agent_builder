defmodule AB.HTTPC.Supervisor do
  @moduledoc """
  Supervision tree for an `AB.HTTPC` client instance.

  `AB.HTTPC.Application` starts the default instance named `AB.HTTPC`. Tests
  and isolated subsystems may start additional instances via
  `start_supervised!({AB.HTTPC.Supervisor, name: ..., ...})`.

  ## Supervision layout (`:rest_for_one`)

  This supervisor creates and owns the ETS tables holding client configuration,
  active concurrency leases, atomic in-flight counters, token buckets, and
  circuit-breaker state snapshots, so ETS data survives worker crashes (B3,
  B6). Children start in dependency order and stop in reverse order (B14):

    1. `Registry` (`:unique`) - names per-host circuit breakers without
       creating atoms from hostnames (B5).
    2. `Finch` - stock `Finch` instance with bounded per-host HTTP/1.1 pools
       and strict TLS (`AB.HTTPC.TLS.transport_opts!/1`) for HTTPS origins.
    3. `AB.HTTPC.HostLimits` - sole admission owner; monitors concurrency
       leaseholders and reconciles ETS counters on restart (B3, B9).
    4. `BreakerSupervisor` (`DynamicSupervisor` with `max_children`) -
       supervises one `:gen_statem` circuit breaker per host (B2, B4).
    5. `StreamSupervisor` (`DynamicSupervisor` with `max_children`) -
       supervises one bounded process per active streaming request (B2, B11).
    6. `StreamReaderSupervisor` (`Task.Supervisor` with `max_children`) -
       supervises the upstream Finch reader task for each active stream (B1).
  """

  use Supervisor

  alias AB.HTTPC.{CircuitBreaker, HostLimits, Retry, TLS}
  alias AB.Observe.{Clock, Label}

  @default_pool_size 16
  @default_pool_count 1
  @default_connect_timeout 10_000
  @default_send_timeout 15_000
  @max_send_timeout 600_000
  @default_conn_max_idle_time 30_000
  @default_pool_max_idle_time 60_000
  @default_max_concurrency 16
  @default_max_waiters 64
  @default_receive_timeout 15_000
  @default_chunk_timeout 30_000
  @default_request_timeout 60_000
  @default_pool_timeout 5_000
  @default_concurrency_wait_timeout 0
  @default_max_response_bytes 10 * 1024 * 1024
  @default_max_breakers 1_024
  @default_max_streams 512
  @default_max_restarts 20
  @default_max_seconds 5

  @allowed_conn_opts [:timeout, :protocols, :proxy, :proxy_headers, :sndbuf]

  @type option ::
          {:name, atom()}
          | {:clock, Clock.t()}
          | {:tls, [TLS.option()]}
          | {:conn_opts, keyword()}
          | {:pool_size, pos_integer()}
          | {:pool_count, pos_integer()}
          | {:send_timeout, pos_integer()}
          | {:conn_max_idle_time, pos_integer()}
          | {:pool_max_idle_time, pos_integer()}
          | {:max_concurrency_per_host, pos_integer()}
          | {:max_waiters_per_host, non_neg_integer()}
          | {:default_rate_limit, HostLimits.rate_limit_config() | keyword() | nil}
          | {:host_limits, %{optional(String.t()) => keyword() | map()}}
          | {:circuit_breaker, keyword() | map()}
          | {:retry, keyword() | Retry.t()}
          | {:receive_timeout, pos_integer()}
          | {:chunk_timeout, pos_integer()}
          | {:request_timeout, pos_integer()}
          | {:pool_timeout, pos_integer()}
          | {:concurrency_wait_timeout, non_neg_integer()}
          | {:max_response_bytes, pos_integer()}
          | {:max_breakers, pos_integer()}
          | {:max_streams, pos_integer()}
          | {:max_restarts, non_neg_integer()}
          | {:max_seconds, pos_integer()}

  @doc "Returns a child specification uniquely identified by the client `:name`."
  @spec child_spec([option()]) :: Supervisor.child_spec()
  def child_spec(opts) when is_list(opts) do
    name = Keyword.get(opts, :name, AB.HTTPC)

    %{
      id: {__MODULE__, name},
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor
    }
  end

  @doc "Starts an `AB.HTTPC.Supervisor` instance."
  @spec start_link([option()]) :: Supervisor.on_start()
  def start_link(opts \\ []) when is_list(opts) do
    name = Keyword.get(opts, :name, AB.HTTPC)

    unless is_atom(name) and not is_nil(name) do
      raise ArgumentError, "invalid client :name: #{inspect(name)}"
    end

    parsed = validate_opts!(name, opts)
    sup_name = supervisor_name(name)
    Supervisor.start_link(__MODULE__, {name, parsed}, name: sup_name)
  end

  @doc "Returns the supervisor registered name for `client_name`."
  @spec supervisor_name(atom()) :: atom()
  def supervisor_name(client_name) when is_atom(client_name) do
    Module.concat(client_name, Supervisor)
  end

  @doc "Fetches the runtime configuration map for `client_name` from ETS."
  @spec fetch_config(atom()) :: {:ok, map()} | {:error, :client_not_started}
  def fetch_config(client_name) when is_atom(client_name) do
    table = config_table_name(client_name)

    case :ets.lookup(table, :config) do
      [{:config, config}] -> {:ok, config}
      [] -> {:error, :client_not_started}
    end
  rescue
    ArgumentError -> {:error, :client_not_started}
  end

  @doc false
  @spec start_finch(atom(), keyword()) :: Supervisor.on_start()
  def start_finch(finch_name, pool_opts) when is_atom(finch_name) do
    await_finch_names_free(finch_name, 2_000)
    Finch.start_link(name: finch_name, pools: %{default: pool_opts})
  end

  @impl Supervisor
  def init({name, parsed}) do
    Label.set(:httpc_supervisor, String.byte_slice(inspect(name), 0, 128))

    config_table =
      :ets.new(config_table_name(name), [
        :named_table,
        :set,
        :protected,
        read_concurrency: true
      ])

    tables = %{
      leases: :ets.new(:ab_httpc_leases, [:set, :public, read_concurrency: true]),
      counts:
        :ets.new(:ab_httpc_counts, [
          :set,
          :public,
          read_concurrency: true,
          write_concurrency: true
        ]),
      buckets:
        :ets.new(:ab_httpc_buckets, [
          :set,
          :public,
          read_concurrency: true,
          write_concurrency: true
        ]),
      breakers:
        :ets.new(:ab_httpc_breakers, [
          :set,
          :public,
          read_concurrency: true,
          write_concurrency: true
        ]),
      stream_outcomes:
        :ets.new(:ab_httpc_stream_outcomes, [
          :set,
          :public,
          read_concurrency: true
        ])
    }

    config = Map.put(parsed.config, :tables, tables)
    :ets.insert(config_table, {:config, config})

    children = [
      {Registry, keys: :unique, name: config.registry},
      %{
        id: config.finch,
        start: {__MODULE__, :start_finch, [config.finch, config.finch_pool_opts]},
        type: :supervisor,
        shutdown: :infinity
      },
      {HostLimits, name: config.host_limits_server, tables: tables, config: config},
      {DynamicSupervisor,
       name: config.breaker_sup,
       strategy: :one_for_one,
       max_children: parsed.max_breakers,
       max_restarts: parsed.max_restarts,
       max_seconds: parsed.max_seconds},
      {DynamicSupervisor,
       name: config.stream_sup,
       strategy: :one_for_one,
       max_children: parsed.max_streams,
       max_restarts: parsed.max_restarts,
       max_seconds: parsed.max_seconds},
      {Task.Supervisor,
       name: config.stream_reader_sup,
       max_children: parsed.max_streams,
       max_restarts: parsed.max_restarts,
       max_seconds: parsed.max_seconds}
    ]

    Supervisor.init(
      children,
      strategy: :rest_for_one,
      max_restarts: parsed.max_restarts,
      max_seconds: parsed.max_seconds
    )
  end

  defp config_table_name(client_name), do: Module.concat(client_name, Config)

  defp validate_opts!(name, opts) do
    opts =
      Keyword.validate!(opts,
        name: name,
        clock: Clock.system(),
        tls: [],
        conn_opts: [],
        pool_size: @default_pool_size,
        pool_count: @default_pool_count,
        send_timeout: @default_send_timeout,
        conn_max_idle_time: @default_conn_max_idle_time,
        pool_max_idle_time: @default_pool_max_idle_time,
        max_concurrency_per_host: @default_max_concurrency,
        max_waiters_per_host: @default_max_waiters,
        default_rate_limit: nil,
        host_limits: %{},
        circuit_breaker: [],
        retry: [],
        receive_timeout: @default_receive_timeout,
        chunk_timeout: @default_chunk_timeout,
        request_timeout: @default_request_timeout,
        pool_timeout: @default_pool_timeout,
        concurrency_wait_timeout: @default_concurrency_wait_timeout,
        max_response_bytes: @default_max_response_bytes,
        max_breakers: @default_max_breakers,
        max_streams: @default_max_streams,
        max_restarts: @default_max_restarts,
        max_seconds: @default_max_seconds
      )

    validate_clock!(opts[:clock])
    tls_transport_opts = TLS.transport_opts!(opts[:tls])
    conn_opts = build_conn_opts!(opts[:conn_opts])
    host_limits = validate_host_limits!(opts[:host_limits])
    default_rate_limit = HostLimits.validate_rate_limit!(opts[:default_rate_limit])
    circuit_breaker = CircuitBreaker.config(opts[:circuit_breaker])
    retry = Retry.new(opts[:retry])

    for key <- [
          :pool_size,
          :pool_count,
          :conn_max_idle_time,
          :pool_max_idle_time,
          :max_concurrency_per_host,
          :receive_timeout,
          :chunk_timeout,
          :request_timeout,
          :pool_timeout,
          :max_response_bytes,
          :max_breakers,
          :max_streams,
          :max_seconds
        ] do
      val = opts[key]

      unless is_integer(val) and val > 0 do
        raise ArgumentError, "invalid option #{inspect(key)}: #{inspect(val)}"
      end
    end

    send_timeout = opts[:send_timeout]

    unless is_integer(send_timeout) and send_timeout in 1..@max_send_timeout do
      raise ArgumentError, "invalid option :send_timeout: #{inspect(send_timeout)}"
    end

    for key <- [:max_waiters_per_host, :concurrency_wait_timeout, :max_restarts] do
      val = opts[key]

      unless is_integer(val) and val >= 0 do
        raise ArgumentError, "invalid option #{inspect(key)}: #{inspect(val)}"
      end
    end

    unless opts[:pool_count] == 1 do
      raise ArgumentError,
            "invalid option :pool_count: #{inspect(opts[:pool_count])}; only 1 is supported"
    end

    validate_pool_capacity!(opts[:max_concurrency_per_host], host_limits, opts[:pool_size])

    finch_pool_opts = build_finch_pool_opts(opts, conn_opts, tls_transport_opts)

    config = %{
      name: name,
      registry: Module.concat(name, Registry),
      finch: Module.concat(name, Finch),
      finch_pool_opts: finch_pool_opts,
      host_limits_server: Module.concat(name, HostLimits),
      breaker_sup: Module.concat(name, BreakerSupervisor),
      stream_sup: Module.concat(name, StreamSupervisor),
      stream_reader_sup: Module.concat(name, StreamReaderSupervisor),
      clock: opts[:clock],
      max_concurrency_per_host: opts[:max_concurrency_per_host],
      max_waiters_per_host: opts[:max_waiters_per_host],
      default_rate_limit: default_rate_limit,
      host_limits: host_limits,
      circuit_breaker: circuit_breaker,
      retry: retry,
      receive_timeout: opts[:receive_timeout],
      chunk_timeout: opts[:chunk_timeout],
      request_timeout: opts[:request_timeout],
      pool_timeout: opts[:pool_timeout],
      concurrency_wait_timeout: opts[:concurrency_wait_timeout],
      max_response_bytes: opts[:max_response_bytes]
    }

    %{
      config: config,
      max_breakers: opts[:max_breakers],
      max_streams: opts[:max_streams],
      max_restarts: opts[:max_restarts],
      max_seconds: opts[:max_seconds]
    }
  end

  defp build_finch_pool_opts(opts, conn_opts, tls_transport_opts) do
    {connect_timeout, rest_conn_opts} =
      Keyword.pop(conn_opts, :timeout, @default_connect_timeout)

    {protocols, mint_conn_opts} = Keyword.pop(rest_conn_opts, :protocols, [:http1])
    {sndbuf, mint_conn_opts} = Keyword.pop(mint_conn_opts, :sndbuf)

    # Finch strips TLS-only options for :http pools via @mint_tls_opts, but does
    # not list :customize_hostname_check; Mint.Core.Transport.SSL adds strict
    # HTTPS hostname verification automatically on every :https connection.
    transport_opts =
      tls_transport_opts
      |> Keyword.delete(:customize_hostname_check)
      |> Keyword.put(:timeout, connect_timeout)
      |> Keyword.put(:send_timeout, opts[:send_timeout])
      |> Keyword.put(:send_timeout_close, true)
      # Finch closes on receive timeout. The inet driver can otherwise wait
      # for queued upload bytes to drain before letting the caller return.
      |> Keyword.put(:linger, {true, 0})
      |> maybe_put_opt(:sndbuf, sndbuf)

    # Explicitly disable Finch's SSLKEYLOGFILE fallback so inherited env vars
    # never write TLS session secrets to disk.
    finch_conn_opts =
      mint_conn_opts
      |> Keyword.put(:ssl_key_log_file, "")
      |> Keyword.put(:transport_opts, transport_opts)

    [
      size: opts[:pool_size],
      count: 1,
      protocols: protocols,
      conn_max_idle_time: opts[:conn_max_idle_time],
      pool_max_idle_time: opts[:pool_max_idle_time],
      conn_opts: finch_conn_opts
    ]
  end

  defp validate_pool_capacity!(max_concurrency, host_limits, pool_capacity) do
    if max_concurrency > pool_capacity do
      raise ArgumentError,
            "max_concurrency_per_host (#{max_concurrency}) cannot exceed Finch pool capacity (#{pool_capacity})"
    end

    Enum.each(host_limits, fn {host, entry} ->
      case Map.get(entry, :max_concurrency) do
        n when is_integer(n) and n > pool_capacity ->
          raise ArgumentError,
                "host #{inspect(host)} max_concurrency (#{n}) cannot exceed Finch pool capacity (#{pool_capacity})"

        _ ->
          :ok
      end
    end)
  end

  defp await_finch_names_free(finch_name, timeout_ms) do
    names = [
      :"#{finch_name}.Supervisor",
      finch_name,
      Finch.Pool.Manager.supervisor_registry_name(finch_name),
      Finch.Pool.Manager.supervisor_name(finch_name),
      Finch.Pool.Manager.manager_name(finch_name)
    ]

    deadline = System.monotonic_time(:millisecond) + timeout_ms

    Enum.each(names, fn reg_name ->
      await_name_free(reg_name, deadline)
    end)
  end

  defp await_name_free(reg_name, deadline) do
    case Process.whereis(reg_name) do
      nil ->
        :ok

      pid when is_pid(pid) ->
        remaining = max(deadline - System.monotonic_time(:millisecond), 0)

        if remaining > 0 do
          mon = Process.monitor(pid)

          receive do
            {:DOWN, ^mon, :process, ^pid, _reason} ->
              await_name_free(reg_name, deadline)
          after
            remaining ->
              Process.demonitor(mon, [:flush])
              :ok
          end
        else
          :ok
        end
    end
  end

  defp validate_clock!({module, _state}) when is_atom(module), do: :ok
  defp validate_clock!(other), do: raise(ArgumentError, "invalid :clock: #{inspect(other)}")

  defp build_conn_opts!(conn_opts) when is_list(conn_opts) do
    unless Keyword.keyword?(conn_opts) do
      raise ArgumentError, "invalid :conn_opts: expected keyword list"
    end

    case Enum.find(Keyword.keys(conn_opts), &(&1 not in @allowed_conn_opts)) do
      nil ->
        validate_conn_protocols!(Keyword.get(conn_opts, :protocols, [:http1]))
        validate_conn_timeout!(Keyword.get(conn_opts, :timeout, @default_connect_timeout))
        validate_conn_sndbuf!(Keyword.get(conn_opts, :sndbuf))

        [timeout: @default_connect_timeout, protocols: [:http1]]
        |> Keyword.merge(conn_opts)

      :transport_opts ->
        raise ArgumentError,
              "pass TLS settings through :tls instead of :conn_opts[:transport_opts]"

      :hostname ->
        raise ArgumentError,
              "TLS hostname override via :conn_opts[:hostname] is forbidden; hostname verification must match the request URL host"

      :client_settings ->
        raise ArgumentError,
              "HTTP/2 :client_settings is not supported; streaming requires HTTP/1.1 passive-socket back-pressure"

      key ->
        raise ArgumentError, "invalid :conn_opts key: #{inspect(key)}"
    end
  end

  defp build_conn_opts!(other) do
    raise ArgumentError, "invalid :conn_opts: #{inspect(other)}"
  end

  defp validate_conn_protocols!([:http1]), do: :ok

  defp validate_conn_protocols!(other) do
    raise ArgumentError,
          "unsupported :conn_opts[:protocols] #{inspect(other)}; only [:http1] is supported to preserve per-chunk TCP back-pressure"
  end

  defp validate_conn_timeout!(timeout) when is_integer(timeout) and timeout > 0, do: :ok

  defp validate_conn_timeout!(other) do
    raise ArgumentError, "invalid :conn_opts[:timeout]: #{inspect(other)}"
  end

  defp validate_conn_sndbuf!(nil), do: :ok
  defp validate_conn_sndbuf!(size) when is_integer(size) and size > 0, do: :ok

  defp validate_conn_sndbuf!(other) do
    raise ArgumentError, "invalid :conn_opts[:sndbuf]: #{inspect(other)}"
  end

  defp maybe_put_opt(opts, _key, nil), do: opts
  defp maybe_put_opt(opts, key, value), do: Keyword.put(opts, key, value)

  defp validate_host_limits!(map) when is_map(map) and not is_struct(map) do
    Map.new(map, fn
      {host_key, entry} when is_binary(host_key) and (is_list(entry) or is_map(entry)) ->
        {String.downcase(host_key), validate_host_limit_entry!(entry)}

      other ->
        raise ArgumentError, "invalid :host_limits entry: #{inspect(other)}"
    end)
  end

  defp validate_host_limits!(other) do
    raise ArgumentError, "invalid :host_limits: #{inspect(other)}"
  end

  defp validate_host_limit_entry!(entry) when is_map(entry) do
    entry |> Map.to_list() |> validate_host_limit_entry!()
  end

  defp validate_host_limit_entry!(entry) when is_list(entry) do
    entry = Keyword.validate!(entry, [:max_concurrency, :max_waiters, :rate_limit])

    result = %{}

    result =
      case Keyword.fetch(entry, :max_concurrency) do
        {:ok, n} when is_integer(n) and n > 0 ->
          Map.put(result, :max_concurrency, n)

        {:ok, bad} ->
          raise ArgumentError, "invalid host :max_concurrency: #{inspect(bad)}"

        :error ->
          result
      end

    result =
      case Keyword.fetch(entry, :max_waiters) do
        {:ok, n} when is_integer(n) and n >= 0 ->
          Map.put(result, :max_waiters, n)

        {:ok, bad} ->
          raise ArgumentError, "invalid host :max_waiters: #{inspect(bad)}"

        :error ->
          result
      end

    case Keyword.fetch(entry, :rate_limit) do
      {:ok, rate_limit} ->
        Map.put(result, :rate_limit, HostLimits.validate_rate_limit!(rate_limit))

      :error ->
        result
    end
  end
end
