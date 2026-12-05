defmodule AB.HTTP.Plug.Pipeline do
  @moduledoc """
  Composed security pipeline for loopback HTTP requests.

  Executes each guard in strict order before invoking the downstream plug:

    1. `AB.HTTP.Plug.SecurityHeaders`
    2. `AB.HTTP.Plug.HeaderLimits`
    3. `AB.HTTP.Plug.HostCheck`
    4. `AB.HTTP.Plug.RequireToken`
    5. Downstream `:plug`

  Every request runs with `AB.Observe.Log` context `rung: 14`, an optional
  per-request `max_heap_size` bound (restored after the request), and an
  `AB.Observe.Telemetry` span `[:ab, :http, :request]` carrying only safe
  bounded metadata (never headers, paths, payloads or tokens).
  """

  @behaviour Plug

  alias AB.HTTP.Plug.BodyLimit
  alias AB.HTTP.Plug.HeaderLimits
  alias AB.HTTP.Plug.HostCheck
  alias AB.HTTP.Plug.RequireToken
  alias AB.HTTP.Plug.SecurityHeaders
  alias AB.Observe.Log
  alias AB.Observe.Telemetry

  @default_max_heap_words 16 * 1024 * 1024
  @max_method_bytes 16

  @type downstream :: module() | {module(), term()} | (Plug.Conn.t() -> Plug.Conn.t())
  @type options :: [
          plug: downstream(),
          security_headers: SecurityHeaders.options(),
          header_limits: HeaderLimits.options(),
          host_check: HostCheck.options(),
          require_token: RequireToken.options(),
          body_limit: BodyLimit.options(),
          header_timeout: pos_integer() | nil,
          max_heap_words: pos_integer() | nil
        ]

  @type compiled_downstream ::
          {:module, module(), term()} | {:fun, (Plug.Conn.t() -> Plug.Conn.t())}

  @type config :: %{
          downstream: compiled_downstream(),
          security_headers: [{String.t(), String.t()}],
          header_limits: HeaderLimits.config(),
          host_check: HostCheck.config(),
          require_token: RequireToken.config(),
          body_limit: BodyLimit.config(),
          header_timeout: pos_integer() | nil,
          max_heap_words: pos_integer() | nil
        }

  @impl Plug
  @doc "Validates and compiles all pipeline stage options."
  @spec init(options()) :: config()
  def init(opts) do
    opts =
      Keyword.validate!(opts, [
        :plug,
        :require_token,
        security_headers: [],
        header_limits: [],
        host_check: [],
        body_limit: [],
        header_timeout: nil,
        max_heap_words: @default_max_heap_words
      ])

    downstream = compile_downstream!(Keyword.get(opts, :plug))
    require_token_opts = Keyword.get(opts, :require_token)

    unless is_list(require_token_opts) do
      raise ArgumentError, "Pipeline requires :require_token options"
    end

    max_heap_words = opts[:max_heap_words]

    unless is_nil(max_heap_words) or (is_integer(max_heap_words) and max_heap_words > 0) do
      raise ArgumentError, "invalid :max_heap_words option"
    end

    header_timeout = opts[:header_timeout]

    unless is_nil(header_timeout) or (is_integer(header_timeout) and header_timeout > 0) do
      raise ArgumentError, "invalid :header_timeout option"
    end

    %{
      downstream: downstream,
      security_headers: SecurityHeaders.init(opts[:security_headers]),
      header_limits: HeaderLimits.init(opts[:header_limits]),
      host_check: HostCheck.init(opts[:host_check]),
      require_token: RequireToken.init(require_token_opts),
      body_limit: BodyLimit.init(opts[:body_limit]),
      header_timeout: header_timeout,
      max_heap_words: max_heap_words
    }
  end

  @impl Plug
  @doc "Runs the request through all security guards and the downstream plug."
  @spec call(Plug.Conn.t(), config()) :: Plug.Conn.t()
  def call(%Plug.Conn{} = conn, config) do
    Log.with_context([rung: 14], fn ->
      with_heap_bound(config.max_heap_words, fn ->
        run_request_span(conn, config)
      end)
    end)
  end

  @doc false
  @spec compile_downstream!(term()) :: compiled_downstream()
  def compile_downstream!({:compiled, compiled}), do: compiled
  def compile_downstream!(fun) when is_function(fun, 1), do: {:fun, fun}

  def compile_downstream!({mod, arg}) when is_atom(mod) and not is_nil(mod) do
    ensure_plug_module!(mod)
    {:module, mod, mod.init(arg)}
  end

  def compile_downstream!(mod) when is_atom(mod) and not is_nil(mod) do
    ensure_plug_module!(mod)
    {:module, mod, mod.init([])}
  end

  def compile_downstream!(other) do
    raise ArgumentError, "invalid :plug option: #{inspect(other)}"
  end

  defp run_request_span(conn, config) do
    start_time = System.monotonic_time()
    ctx = make_ref()
    start_meta = %{method: safe_method(conn.method), telemetry_span_context: ctx}

    Telemetry.execute(
      [:ab, :http, :request, :start],
      %{monotonic_time: start_time, system_time: System.system_time()},
      start_meta
    )

    try do
      result =
        conn
        |> run_stage(SecurityHeaders, config.security_headers)
        |> run_stage(HeaderLimits, config.header_limits)
        |> run_stage(HostCheck, config.host_check)
        |> run_stage(RequireToken, config.require_token)
        |> run_stage(BodyLimit, config.body_limit)
        |> run_downstream_if_open(config.downstream)

      stop_time = System.monotonic_time()

      Telemetry.execute(
        [:ab, :http, :request, :stop],
        %{duration: stop_time - start_time, monotonic_time: stop_time},
        Map.put(start_meta, :outcome, :ok)
      )

      result
    catch
      kind, reason ->
        stacktrace = __STACKTRACE__
        stop_time = System.monotonic_time()
        {eff_kind, eff_reason, eff_stack} = unwrap_error(kind, reason, stacktrace)

        # Emit only the exception class and argument-stripped stacktrace so
        # MatchError.term, FunctionClauseError stacktrace args, or custom
        # messages can never leak %Plug.Conn{} or Authorization/Cookie headers.
        Telemetry.execute(
          [:ab, :http, :request, :exception],
          %{duration: stop_time - start_time, monotonic_time: stop_time},
          Map.merge(start_meta, %{
            kind: eff_kind,
            reason: sanitize_reason(eff_kind, eff_reason),
            stacktrace: sanitize_stacktrace(eff_stack)
          })
        )

        :erlang.raise(kind, reason, stacktrace)
    end
  end

  defp run_stage(%Plug.Conn{halted: true} = conn, _mod, _opts), do: conn
  defp run_stage(%Plug.Conn{} = conn, mod, opts), do: mod.call(conn, opts)

  defp run_downstream_if_open(%Plug.Conn{halted: true} = conn, _downstream), do: conn

  defp run_downstream_if_open(%Plug.Conn{} = conn, downstream) do
    run_downstream(conn, downstream)
  end

  defp run_downstream(%Plug.Conn{} = conn, {:module, mod, opts}), do: mod.call(conn, opts)
  defp run_downstream(%Plug.Conn{} = conn, {:fun, fun}), do: fun.(conn)

  defp unwrap_error(:error, %Plug.Conn.WrapperError{} = error, _stack) do
    {error.kind, error.reason, error.stack}
  end

  defp unwrap_error(kind, reason, stack), do: {kind, reason, stack}

  defp sanitize_reason(:error, reason) do
    case Exception.normalize(:error, reason, []) do
      %{__struct__: mod} -> mod
      _other -> :error
    end
  end

  defp sanitize_reason(:exit, reason)
       when reason in [:normal, :shutdown, :killed, :noproc, :timeout] do
    reason
  end

  defp sanitize_reason(:exit, _reason), do: :exit
  defp sanitize_reason(:throw, _reason), do: :throw

  defp sanitize_stacktrace(stacktrace) when is_list(stacktrace) do
    Enum.map(stacktrace, fn
      {mod, fun, args, location} when is_list(args) ->
        {mod, fun, length(args), sanitize_location(location)}

      {mod, fun, arity, location} ->
        {mod, fun, arity, sanitize_location(location)}

      {_fun, args, location} when is_list(args) ->
        {:anonymous_function, length(args), sanitize_location(location)}

      {_fun, arity, location} ->
        {:anonymous_function, arity, sanitize_location(location)}

      _other ->
        :redacted
    end)
  end

  defp sanitize_stacktrace(_other), do: []

  defp sanitize_location(location) when is_list(location) do
    Keyword.take(location, [:file, :line])
  end

  defp sanitize_location(_other), do: []

  defp with_heap_bound(nil, fun), do: fun.()

  defp with_heap_bound(words, fun) do
    previous = Process.flag(:max_heap_size, %{size: words, kill: true, error_logger: true})

    try do
      fun.()
    after
      Process.flag(:max_heap_size, previous)
    end
  end

  defp ensure_plug_module!(mod) do
    unless Code.ensure_loaded?(mod) and function_exported?(mod, :init, 1) and
             function_exported?(mod, :call, 2) do
      raise ArgumentError, "#{inspect(mod)} does not implement Plug"
    end
  end

  defp safe_method(method) when is_binary(method) and byte_size(method) <= @max_method_bytes do
    if String.valid?(method), do: method, else: "INVALID"
  end

  defp safe_method(_other), do: "INVALID"
end
