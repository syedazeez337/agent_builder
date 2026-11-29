defmodule AB.Forge.Supervisor do
  @moduledoc """
  Supervision tree for an `AB.Forge` read client instance.

  `AB.Forge.Application` starts the default instance named `AB.Forge`. Tests
  and isolated subsystems may start additional instances with
  `start_supervised!({AB.Forge.Supervisor, name: ..., ...})`.

  Write credentials are never stored in this supervisor or its ETS tables. The
  dispatcher starts a separate `AB.Forge.Writer` process for forge writes.

  ## Supervision layout (`:rest_for_one`)

  This supervisor creates and owns the ETS tables holding client configuration
  and rate-limit windows so both survive worker crashes (B3, B6):

    1. `Registry` (`:unique`) - names dynamic forge helpers without creating
       atoms from external input (B5).
    2. `DynamicSupervisor` - supervises bounded write tasks started by
       `AB.Forge.Writer` (B1, B7).
    3. `AB.Forge.RateLimiter` - rate-limit aware process managing bounded
       `Retry-After`, `x-ratelimit-*`, and secondary rate-limit windows.
  """

  use Supervisor

  alias AB.Forge.{Credentials, Error, Pagination, RateLimiter}
  alias AB.Observe.{Clock, Label}

  @default_base_url "https://api.github.com"
  @default_api_version "2022-11-28"
  @default_user_agent "agent-builder-forge/0.1"
  @default_request_timeout 30_000
  @default_max_rate_limit_wait_ms 30_000
  @default_max_rate_limit_retries 2
  @default_max_write_tasks 64
  @default_max_restarts 20
  @default_max_seconds 5

  @type option ::
          {:name, atom()}
          | {:adapter, module()}
          | {:base_url, String.t()}
          | {:httpc, module()}
          | {:httpc_client, atom()}
          | {:clock, Clock.t()}
          | {:read_token_source, Credentials.token_source()}
          | {:api_version, String.t()}
          | {:user_agent, String.t()}
          | {:request_timeout, pos_integer()}
          | {:max_pages, pos_integer()}
          | {:max_rate_limit_wait_ms, non_neg_integer()}
          | {:max_rate_limit_retries, non_neg_integer()}
          | {:secondary_default_wait_ms, pos_integer()}
          | {:max_rate_limit_entries, pos_integer()}
          | {:max_write_tasks, pos_integer()}
          | {:max_restarts, non_neg_integer()}
          | {:max_seconds, pos_integer()}

  @doc """
  Validates `opts` and returns a child specification uniquely identified by
  `:name`. Raises `ArgumentError` before building the spec if options contain
  raw tokens, closures, or invalid settings.
  """
  @spec child_spec([option()]) :: Supervisor.child_spec()
  def child_spec(opts) when is_list(opts) do
    name = Keyword.get(opts, :name, AB.Forge)
    validate_name!(name)
    _parsed = validate_opts!(name, opts)

    %{
      id: {__MODULE__, name},
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor
    }
  end

  @doc "Starts an `AB.Forge.Supervisor` instance."
  @spec start_link([option()]) :: Supervisor.on_start()
  def start_link(opts \\ []) when is_list(opts) do
    name = Keyword.get(opts, :name, AB.Forge)
    validate_name!(name)
    parsed = validate_opts!(name, opts)
    Supervisor.start_link(__MODULE__, {name, parsed}, name: supervisor_name(name))
  end

  @doc "Returns the supervisor registered name for `client_name`."
  @spec supervisor_name(atom()) :: atom()
  def supervisor_name(client_name) when is_atom(client_name) do
    Module.concat(client_name, Supervisor)
  end

  @doc "Fetches the runtime configuration map for `client_name` from ETS."
  @spec fetch_config(atom()) :: {:ok, map()} | {:error, Error.t()}
  def fetch_config(client_name) when is_atom(client_name) do
    table = config_table_name(client_name)

    case :ets.lookup(table, :config) do
      [{:config, config}] ->
        {:ok, config}

      [] ->
        {:error, Error.new(:client_not_started, {:client_not_started, client_name})}
    end
  rescue
    ArgumentError ->
      {:error, Error.new(:client_not_started, {:client_not_started, client_name})}
  end

  @impl Supervisor
  def init({name, parsed}) do
    Label.set(:forge_supervisor, String.byte_slice(inspect(name), 0, 128))
    Logger.metadata(rung: 12)

    read_token =
      case Credentials.resolve_source(:read_token, parsed.read_token_source) do
        {:ok, token} -> token
        {:error, %Error{message: msg}} -> raise ArgumentError, msg
      end

    config_table =
      :ets.new(config_table_name(name), [
        :named_table,
        :set,
        :protected,
        read_concurrency: true
      ])

    rate_limit_table =
      :ets.new(:ab_forge_rate_limits, [
        :set,
        :public,
        read_concurrency: true
      ])

    config =
      parsed.config
      |> Map.put(:read_token, read_token)
      |> Map.put(:rate_limit_table, rate_limit_table)

    :ets.insert(config_table, {:config, config})

    children = [
      {Registry, keys: :unique, name: config.registry},
      {DynamicSupervisor,
       name: config.task_sup,
       strategy: :one_for_one,
       max_children: parsed.max_write_tasks,
       max_restarts: parsed.max_restarts,
       max_seconds: parsed.max_seconds},
      {RateLimiter,
       name: config.rate_limiter,
       table: rate_limit_table,
       max_entries: parsed.max_rate_limit_entries}
    ]

    Supervisor.init(
      children,
      strategy: :rest_for_one,
      max_restarts: parsed.max_restarts,
      max_seconds: parsed.max_seconds
    )
  end

  defp config_table_name(client_name), do: Module.concat(client_name, Config)

  defp validate_name!(name) do
    unless is_atom(name) and not is_nil(name) do
      raise ArgumentError, "invalid forge client :name: #{inspect(name)}"
    end
  end

  defp validate_opts!(name, opts) do
    min_secondary = RateLimiter.default_secondary_wait_ms()

    opts =
      Keyword.validate!(opts,
        name: name,
        adapter: AB.Forge.GitHub,
        base_url: @default_base_url,
        httpc: AB.HTTPC,
        httpc_client: AB.HTTPC,
        clock: Clock.system(),
        read_token_source: nil,
        api_version: @default_api_version,
        user_agent: @default_user_agent,
        request_timeout: @default_request_timeout,
        max_pages: Pagination.default_max_pages(),
        max_rate_limit_wait_ms: @default_max_rate_limit_wait_ms,
        max_rate_limit_retries: @default_max_rate_limit_retries,
        secondary_default_wait_ms: min_secondary,
        max_rate_limit_entries: 256,
        max_write_tasks: @default_max_write_tasks,
        max_restarts: @default_max_restarts,
        max_seconds: @default_max_seconds
      )

    base_url = validate_base_url!(opts[:base_url])
    validate_clock!(opts[:clock])
    validate_module!(:adapter, opts[:adapter])
    validate_module!(:httpc, opts[:httpc])
    validate_module!(:httpc_client, opts[:httpc_client])

    read_token_source = validate_token_source!(:read_token_source, opts[:read_token_source])

    case Pagination.validate_max_pages(opts[:max_pages]) do
      {:ok, _} -> :ok
      {:error, _} -> raise ArgumentError, "invalid :max_pages: #{inspect(opts[:max_pages])}"
    end

    for key <- [:request_timeout, :max_rate_limit_entries, :max_write_tasks, :max_seconds] do
      val = opts[key]

      unless is_integer(val) and val > 0 do
        raise ArgumentError, "invalid option #{inspect(key)}: #{inspect(val)}"
      end
    end

    for key <- [:max_rate_limit_wait_ms, :max_rate_limit_retries, :max_restarts] do
      val = opts[key]

      unless is_integer(val) and val >= 0 do
        raise ArgumentError, "invalid option #{inspect(key)}: #{inspect(val)}"
      end
    end

    secondary_wait = opts[:secondary_default_wait_ms]

    unless is_integer(secondary_wait) and secondary_wait >= min_secondary do
      raise ArgumentError,
            "invalid :secondary_default_wait_ms: must be at least #{min_secondary} ms"
    end

    config = %{
      name: name,
      adapter: opts[:adapter],
      registry: Module.concat(name, Registry),
      task_sup: Module.concat(name, TaskSupervisor),
      rate_limiter: Module.concat(name, RateLimiter),
      base_url: base_url,
      host_key: extract_host_key!(base_url),
      httpc: opts[:httpc],
      httpc_client: opts[:httpc_client],
      clock: opts[:clock],
      api_version: opts[:api_version],
      user_agent: opts[:user_agent],
      request_timeout: opts[:request_timeout],
      max_pages: opts[:max_pages],
      max_rate_limit_wait_ms: opts[:max_rate_limit_wait_ms],
      max_rate_limit_retries: opts[:max_rate_limit_retries],
      secondary_default_wait_ms: secondary_wait
    }

    %{
      config: config,
      read_token_source: read_token_source,
      max_rate_limit_entries: opts[:max_rate_limit_entries],
      max_write_tasks: opts[:max_write_tasks],
      max_restarts: opts[:max_restarts],
      max_seconds: opts[:max_seconds]
    }
  end

  defp validate_base_url!(url) when is_binary(url) do
    trimmed = String.trim_trailing(url, "/")

    case AB.HTTPC.host_key(trimmed) do
      {:ok, _host_key} -> trimmed
      {:error, _err} -> raise ArgumentError, "invalid :base_url: #{inspect(url)}"
    end
  end

  defp validate_base_url!(other) do
    raise ArgumentError, "invalid :base_url: #{inspect(other)}"
  end

  defp extract_host_key!(url) do
    {:ok, host_key} = AB.HTTPC.host_key(url)
    host_key
  end

  defp validate_clock!({module, _state}) when is_atom(module), do: :ok
  defp validate_clock!(other), do: raise(ArgumentError, "invalid :clock: #{inspect(other)}")

  defp validate_module!(_key, mod) when is_atom(mod) and not is_nil(mod), do: :ok
  defp validate_module!(key, other), do: raise(ArgumentError, "invalid #{key}: #{inspect(other)}")

  defp validate_token_source!(key, value) do
    case Credentials.validate_source(key, value) do
      {:ok, source} -> source
      {:error, %Error{message: msg}} -> raise ArgumentError, msg
    end
  end
end
