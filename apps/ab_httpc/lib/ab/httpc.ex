defmodule AB.HTTPC do
  @moduledoc """
  All-weather HTTP client built on `Req` and `Finch`.

  `AB.HTTPC` defines a behaviour (`@callback request/2`, `@callback stream/2`,
  `@callback stream_sse/2`) so dependent rungs (model providers, forge adapters,
  MCP clients) can inject mock implementations in unit tests.

  ## Guarantees

    * **Strict TLS:** Every HTTPS pool uses `:verify_peer`, hostname matching via
      `:public_key.pkix_verify_hostname_match_fun(:https)`, and the OS CA trust
      store (`:public_key.cacerts_get/0`). `:verify_none` is never allowed.
    * **Idempotency-safe retries:** Retries run automatically only for idempotent
      requests (`GET`, `HEAD`, `OPTIONS`, `PUT`, `DELETE`). Non-idempotent
      requests (`POST`, `PATCH`) are never retried automatically unless the
      caller explicitly opts in (`allow_non_idempotent_retry: true`,
      `idempotent: true`, or `retry: :always`). `Retry-After` headers are honored.
    * **Per-host protection:** Each `"host:port"` has bounded concurrency with
      monitor-based lease reclamation, a lock-free ETS/`:atomics` token-bucket
      rate limiter, and a `:gen_statem` circuit breaker.
    * **Bounded redirects:** Redirects are handled manually (never inside `Req`),
      stripping sensitive credentials on cross-origin or scheme changes and
      re-running full per-destination admission checks on every hop.
    * **Bounded streaming and SSE:** `stream/2` and `stream_sse/2` run one
      supervised process per stream with `max_heap_size`, per-chunk idle
      timeouts, true upstream back-pressure, SSE error-event detection after
      HTTP 200, and mid-stream drop detection.
    * **One absolute deadline:** Each request fixes one monotonic deadline on
      the configured `AB.Observe.Clock`. The request deadline bounds host
      admission, Finch checkout (`pool_timeout`), and receiving the response
      (`receive_timeout` / `request_timeout`). Connection setup (TCP connect
      and TLS handshake) is bounded by the pool's `connect_timeout`
      (`conn_opts: [timeout: ...]`). The pool's `send_timeout` (with
      `send_timeout_close: true`) bounds writes that block on socket
      back-pressure. The driver can accept a single write into its queue
      immediately. The response wait then detects the stall, and TCP close
      discards queued output immediately. Connect and send timeouts may
      exceed a short request deadline. Because stock Finch has no deadline
      check between connect and send, a request admitted before its deadline
      can still be sent after expiry. `{:error, %AB.HTTPC.Error{reason: :timeout}}`
      always means the remote outcome is unknown; callers making billable or
      non-idempotent requests must treat it as unknown (for example, journal it
      as an unknown outcome), never as "not sent".
    * **JSON via `AB.Data.JSON`:** Request JSON encoding and response/SSE JSON
      decoding delegate to `AB.Data.JSON`.
  """

  alias AB.HTTPC.{
    CircuitBreaker,
    Compression,
    Error,
    HostLimits,
    Redirect,
    Request,
    Response,
    Retry,
    Stream,
    Supervisor,
    Telemetry
  }

  alias AB.Observe.{Clock, Fault}

  @stream_opt_keys [
    :fail_on_error_event,
    :max_line_bytes,
    :max_event_bytes,
    :validate_utf8,
    :max_buffered_items,
    :max_buffered_bytes,
    :max_error_body_bytes,
    :open_timeout
  ]

  @doc "Executes a buffered HTTP request."
  @callback request(Request.t() | keyword(), keyword()) ::
              {:ok, Response.t()} | {:error, Error.t()}

  @doc "Opens a supervised raw-chunk HTTP response stream."
  @callback stream(Request.t() | keyword(), keyword()) ::
              {:ok, Stream.t()} | {:error, Error.t()}

  @doc "Opens a supervised Server-Sent Events (SSE) response stream."
  @callback stream_sse(Request.t() | keyword(), keyword()) ::
              {:ok, Stream.t()} | {:error, Error.t()}

  @behaviour __MODULE__

  @doc """
  Executes a buffered HTTP request and returns `{:ok, %AB.HTTPC.Response{}}` or
  `{:error, %AB.HTTPC.Error{}}`.

  Non-2xx HTTP responses (such as `400`, `401`, `404`, `429`, or `500`) return
  `{:ok, response}` after any permitted retries are exhausted so callers can
  inspect the status, headers, and body.

  Pass `client: name` in `opts` to target a non-default `AB.HTTPC.Supervisor`
  instance.
  """
  @impl __MODULE__
  @spec request(Request.t() | keyword(), keyword()) ::
          {:ok, Response.t()} | {:error, Error.t()}
  def request(request_or_opts, opts \\ []) when is_list(opts) do
    {client_name, request_opts} = Keyword.pop(opts, :client, __MODULE__)

    with {:ok, config} <- fetch_client_config(client_name),
         {:ok, req} <- Request.build(request_or_opts, request_opts) do
      run_request(config, req)
    end
  end

  @doc "Sends an HTTP GET request."
  @spec get(String.t(), keyword()) :: {:ok, Response.t()} | {:error, Error.t()}
  def get(url, opts \\ []) when is_binary(url) and is_list(opts) do
    request([method: :get, url: url], opts)
  end

  @doc "Sends an HTTP HEAD request."
  @spec head(String.t(), keyword()) :: {:ok, Response.t()} | {:error, Error.t()}
  def head(url, opts \\ []) when is_binary(url) and is_list(opts) do
    request([method: :head, url: url], opts)
  end

  @doc "Sends an HTTP OPTIONS request."
  @spec options(String.t(), keyword()) :: {:ok, Response.t()} | {:error, Error.t()}
  def options(url, opts \\ []) when is_binary(url) and is_list(opts) do
    request([method: :options, url: url], opts)
  end

  @doc """
  Sends an HTTP POST request.

  POST is non-idempotent by default and is never retried automatically unless
  `allow_non_idempotent_retry: true`, `idempotent: true`, or `retry: :always`
  is explicitly passed.
  """
  @spec post(String.t(), keyword()) :: {:ok, Response.t()} | {:error, Error.t()}
  def post(url, opts \\ []) when is_binary(url) and is_list(opts) do
    request([method: :post, url: url], opts)
  end

  @doc "Sends an HTTP PUT request."
  @spec put(String.t(), keyword()) :: {:ok, Response.t()} | {:error, Error.t()}
  def put(url, opts \\ []) when is_binary(url) and is_list(opts) do
    request([method: :put, url: url], opts)
  end

  @doc "Sends an HTTP PATCH request (non-idempotent by default)."
  @spec patch(String.t(), keyword()) :: {:ok, Response.t()} | {:error, Error.t()}
  def patch(url, opts \\ []) when is_binary(url) and is_list(opts) do
    request([method: :patch, url: url], opts)
  end

  @doc "Sends an HTTP DELETE request."
  @spec delete(String.t(), keyword()) :: {:ok, Response.t()} | {:error, Error.t()}
  def delete(url, opts \\ []) when is_binary(url) and is_list(opts) do
    request([method: :delete, url: url], opts)
  end

  @doc """
  Opens a supervised raw-chunk stream.

  Non-2xx responses return `{:error, %AB.HTTPC.Error{type: :http_status}}` with
  a bounded error body.
  """
  @impl __MODULE__
  @spec stream(Request.t() | keyword(), keyword()) ::
          {:ok, Stream.t()} | {:error, Error.t()}
  def stream(request_or_opts, opts \\ []) when is_list(opts) do
    open_stream(request_or_opts, opts, :raw)
  end

  @doc """
  Opens a supervised Server-Sent Events (SSE) stream.

  Non-2xx responses return `{:error, %AB.HTTPC.Error{type: :http_status}}` with
  a bounded error body. By default (`fail_on_error_event: true`), an SSE
  `event: error` emitted after HTTP 200 surfaces as
  `{:error, %AB.HTTPC.Error{type: :sse_error}}` from `AB.HTTPC.Stream.next/2`.
  """
  @impl __MODULE__
  @spec stream_sse(Request.t() | keyword(), keyword()) ::
          {:ok, Stream.t()} | {:error, Error.t()}
  def stream_sse(request_or_opts, opts \\ []) when is_list(opts) do
    open_stream(request_or_opts, opts, :sse)
  end

  @doc "Normalizes a URL into its `\"host:port\"` key."
  @spec host_key(String.t()) :: {:ok, String.t()} | {:error, Error.t()}
  def host_key(url), do: Request.host_key(url)

  @doc """
  Returns the current circuit breaker state (`:closed`, `:open`, or `:half_open`)
  for a host key or HTTP(S) URL.
  """
  @spec circuit_state(String.t(), keyword()) ::
          {:ok, CircuitBreaker.state_name()} | {:error, Error.t()}
  def circuit_state(host_or_url, opts \\ []) when is_binary(host_or_url) and is_list(opts) do
    client_name = Keyword.get(opts, :client, __MODULE__)

    with {:ok, config} <- fetch_client_config(client_name),
         {:ok, host} <- resolve_host_key(host_or_url) do
      case Registry.lookup(config.registry, {:breaker, host}) do
        [{pid, _}] ->
          try do
            {:ok, CircuitBreaker.state(pid)}
          catch
            :exit, reason ->
              {:error,
               Error.new(:overload, {:breaker_unavailable, normalize_breaker_exit(reason)},
                 host: host,
                 retryable?: true
               )}
          end

        [] ->
          {:ok, :closed}
      end
    end
  end

  @doc "Resets the circuit breaker for a host key or HTTP(S) URL back to `:closed`."
  @spec reset_circuit(String.t(), keyword()) :: :ok | {:error, Error.t()}
  def reset_circuit(host_or_url, opts \\ []) when is_binary(host_or_url) and is_list(opts) do
    client_name = Keyword.get(opts, :client, __MODULE__)

    with {:ok, config} <- fetch_client_config(client_name),
         {:ok, host} <- resolve_host_key(host_or_url) do
      case Registry.lookup(config.registry, {:breaker, host}) do
        [{pid, _}] ->
          try do
            CircuitBreaker.reset(pid)
          catch
            :exit, reason ->
              {:error,
               Error.new(:overload, {:breaker_unavailable, normalize_breaker_exit(reason)},
                 host: host,
                 retryable?: true
               )}
          end

        [] ->
          :ets.delete(config.tables.breakers, host)
          :ok
      end
    end
  end

  @doc "Returns the current in-flight request count for a host key or HTTP(S) URL."
  @spec in_flight(String.t(), keyword()) :: {:ok, non_neg_integer()} | {:error, Error.t()}
  def in_flight(host_or_url, opts \\ []) when is_binary(host_or_url) and is_list(opts) do
    client_name = Keyword.get(opts, :client, __MODULE__)

    with {:ok, config} <- fetch_client_config(client_name),
         {:ok, host} <- resolve_host_key(host_or_url) do
      {:ok, HostLimits.in_flight(config.tables, host)}
    end
  end

  # --- Internal request execution ---

  defp open_stream(request_or_opts, opts, mode) do
    {client_name, rest} = Keyword.pop(opts, :client, __MODULE__)
    {stream_opts, request_opts} = Keyword.split(rest, @stream_opt_keys)

    with {:ok, config} <- fetch_client_config(client_name),
         {:ok, req} <- Request.build(request_or_opts, request_opts) do
      Stream.open(config, req, mode, stream_opts)
    end
  end

  defp run_request(config, %Request{} = req) do
    started_native = System.monotonic_time()
    clock = config.clock
    started_ms = Clock.monotonic_time(clock, :millisecond)
    request_timeout = req.request_timeout || config.request_timeout
    deadline_ms = started_ms + request_timeout

    Telemetry.emit(
      [:ab, :httpc, :request, :start],
      %{system_time: System.system_time(), monotonic_time: started_native},
      %{host: req.host_key, method: req.method, mode: :buffered}
    )

    {result, attempts} = attempt_loop(config, req, 1, deadline_ms)

    final_result =
      case result do
        {:ok, %Response{} = response} ->
          elapsed_ms = max(Clock.monotonic_time(clock, :millisecond) - started_ms, 0)
          {:ok, %{response | attempts: attempts, duration_ms: elapsed_ms}}

        {:error, %Error{} = error} ->
          {:error, %{error | attempts: max(error.attempts, attempts)}}
      end

    emit_request_stop(req, started_native, attempts, final_result)
    final_result
  end

  defp attempt_loop(config, req, attempt, deadline_ms) do
    clock = config.clock
    remaining_ms = Clock.remaining(clock, deadline_ms)

    if remaining_ms == 0 do
      {{:error, deadline_error(req, attempt)}, attempt}
    else
      outcome = follow_redirects(config, req, attempt, deadline_ms, Redirect.max_redirects())

      case Retry.decide(config.retry, req, outcome, attempt, clock) do
        {:retry, delay_ms, reason} ->
          if delay_ms > Clock.remaining(clock, deadline_ms) do
            {outcome, attempt}
          else
            Telemetry.emit(
              [:ab, :httpc, :request, :retry],
              %{attempt: attempt, delay_ms: delay_ms},
              %{host: req.host_key, method: req.method, reason: Telemetry.error_tag(reason)}
            )

            Clock.sleep(clock, delay_ms)
            attempt_loop(config, req, attempt + 1, deadline_ms)
          end

        :halt ->
          {outcome, attempt}
      end
    end
  end

  defp follow_redirects(config, req, attempt, deadline_ms, hops_left) do
    case execute_hop(config, req, attempt, deadline_ms) do
      {:ok, %Response{status: status, headers: headers} = resp} ->
        case Redirect.next_request(req, status, headers, hops_left) do
          {:redirect, next_req} ->
            follow_redirects(config, next_req, attempt, deadline_ms, hops_left - 1)

          {:error, %Error{} = error} ->
            {:error, %{error | attempts: attempt}}

          :no_redirect ->
            {:ok, resp}
        end

      {:error, _} = err ->
        err
    end
  end

  # Acquire concurrency BEFORE checking rate limit and circuit breaker so queued
  # requests re-check fresh penalties and breaker state after waking up.
  defp execute_hop(config, req, attempt, deadline_ms) do
    remaining_ms = Clock.remaining(config.clock, deadline_ms)

    if remaining_ms == 0 do
      {:error, deadline_error(req, attempt)}
    else
      with {:ok, lease_ref} <- acquire_request_concurrency(config, req, attempt, deadline_ms) do
        try do
          after_wait_ms = Clock.remaining(config.clock, deadline_ms)

          if after_wait_ms == 0 do
            {:error, deadline_error(req, attempt)}
          else
            with :ok <- check_request_rate_limit(config, req),
                 {:ok, breaker_pid, probe_token} <-
                   check_circuit_breaker(config, req, attempt, deadline_ms, 2) do
              run_single_http(config, req, attempt, deadline_ms, breaker_pid, probe_token)
            end
          end
        after
          release_timeout = bounded_cleanup_timeout(config.clock, deadline_ms)

          HostLimits.release_concurrency(
            config.host_limits_server,
            lease_ref,
            config.tables,
            release_timeout
          )
        end
      end
    end
  end

  defp acquire_request_concurrency(config, req, attempt, deadline_ms) do
    remaining_ms = Clock.remaining(config.clock, deadline_ms)

    if remaining_ms == 0 do
      {:error, deadline_error(req, attempt)}
    else
      configured_wait = req.concurrency_wait_timeout || config.concurrency_wait_timeout
      wait_ms = min(configured_wait, remaining_ms)
      server = config.host_limits_server

      case HostLimits.acquire_concurrency(server, req.host_key, self(), wait_ms,
             clock: config.clock,
             deadline_ms: deadline_ms
           ) do
        {:ok, lease_ref} ->
          {:ok, lease_ref}

        {:error, :timeout} ->
          {:error, deadline_error(req, attempt)}

        {:error, reason} ->
          if Clock.remaining(config.clock, deadline_ms) == 0 do
            {:error, deadline_error(req, attempt)}
          else
            {:error,
             Error.new(:overload, reason,
               host: req.host_key,
               retryable?: false
             )}
          end
      end
    end
  end

  defp check_request_rate_limit(config, req) do
    case HostLimits.take_token(config.tables, config, req.host_key) do
      :ok ->
        :ok

      {:error, {:rate_limited, wait_ms}} ->
        {:error,
         Error.new(:rate_limited, :rate_limited,
           host: req.host_key,
           retry_after_ms: wait_ms,
           retryable?: false
         )}
    end
  end

  defp check_circuit_breaker(config, req, attempt, deadline_ms, attempts_left) do
    remaining_ms = Clock.remaining(config.clock, deadline_ms)

    if remaining_ms == 0 do
      {:error, deadline_error(req, attempt)}
    else
      case CircuitBreaker.ensure_started(config, req.host_key) do
        {:ok, breaker_pid} ->
          call_timeout = bounded_call_timeout(config.clock, remaining_ms)

          case CircuitBreaker.allow(breaker_pid, self(), call_timeout) do
            {:ok, probe_token} ->
              {:ok, breaker_pid, probe_token}

            {:error, {:circuit_open, cb_remaining_ms}} ->
              {:error,
               Error.new(:circuit_open, :circuit_open,
                 host: req.host_key,
                 retry_after_ms: cb_remaining_ms,
                 retryable?: false
               )}

            {:error, {:circuit_half_open, 0}} ->
              {:error,
               Error.new(:circuit_open, :circuit_half_open,
                 host: req.host_key,
                 retry_after_ms: 0,
                 retryable?: false
               )}

            {:error, :breaker_unavailable} ->
              cond do
                Clock.remaining(config.clock, deadline_ms) == 0 ->
                  {:error, deadline_error(req, attempt)}

                attempts_left > 1 ->
                  check_circuit_breaker(config, req, attempt, deadline_ms, attempts_left - 1)

                true ->
                  {:error,
                   Error.new(:overload, {:breaker_unavailable, :noproc},
                     host: req.host_key,
                     retryable?: false
                   )}
              end
          end

        {:error, reason} ->
          {:error, Error.new(:overload, {:breaker_unavailable, reason}, host: req.host_key)}
      end
    end
  end

  defp run_single_http(config, req, attempt, deadline_ms, breaker_pid, probe_token) do
    fault_meta = %{host: req.host_key, method: req.method, attempt: attempt}

    case Fault.point([:ab_httpc, :request], fault_meta) do
      {:error, reason} ->
        error = Error.from_transport(reason, req.host_key, attempt)

        CircuitBreaker.record_failure(
          breaker_pid,
          probe_token,
          bounded_cleanup_timeout(config.clock, deadline_ms)
        )

        {:error, error}

      :ok ->
        do_req_request(config, req, attempt, deadline_ms, breaker_pid, probe_token)
    end
  end

  defp do_req_request(config, req, attempt, deadline_ms, breaker_pid, probe_token) do
    clock = config.clock
    remaining_ms = Clock.remaining(clock, deadline_ms)

    if remaining_ms == 0 do
      CircuitBreaker.cancel_probe(
        breaker_pid,
        probe_token,
        bounded_cleanup_timeout(clock, deadline_ms)
      )

      {:error, deadline_error(req, attempt)}
    else
      max_bytes = req.max_response_bytes || config.max_response_bytes
      base_receive_timeout = req.receive_timeout || config.receive_timeout
      base_pool_timeout = req.pool_timeout || config.pool_timeout

      receive_timeout =
        if clock == Clock.system() do
          max(min(base_receive_timeout, remaining_ms), 1)
        else
          max(base_receive_timeout, 1)
        end

      pool_timeout =
        if clock == Clock.system() do
          max(min(base_pool_timeout, remaining_ms), 1)
        else
          max(base_pool_timeout, 1)
        end

      finch_request_timeout =
        if clock == Clock.system() do
          max(remaining_ms, 1)
        else
          :infinity
        end

      collector = fn {:data, chunk}, {req_struct, resp_struct} ->
        private =
          if Map.get(resp_struct.private, :ab_httpc_penalized, false) do
            resp_struct.private
          else
            maybe_penalize_retry_after(config, req, resp_struct.status, resp_struct.headers)
            Map.put(resp_struct.private, :ab_httpc_penalized, true)
          end

        cond do
          Clock.remaining(clock, deadline_ms) == 0 ->
            private = Map.put(private, :ab_httpc_deadline_exceeded, true)
            {:halt, {req_struct, %{resp_struct | private: private}}}

          true ->
            prev_bytes = Map.get(private, :ab_httpc_bytes, 0)
            next_bytes = prev_bytes + byte_size(chunk)

            if next_bytes > max_bytes do
              private = Map.put(private, :ab_httpc_too_large, next_bytes)
              {:halt, {req_struct, %{resp_struct | private: private}}}
            else
              prev_chunks = Map.get(private, :ab_httpc_chunks, [])

              private =
                private
                |> Map.put(:ab_httpc_bytes, next_bytes)
                |> Map.put(:ab_httpc_chunks, [chunk | prev_chunks])

              {:cont, {req_struct, %{resp_struct | private: private}}}
            end
        end
      end

      req_headers = maybe_add_accept_encoding(req.headers, req.compressed)

      req_opts = [
        method: req.method,
        url: req.url,
        headers: req_headers,
        into: collector,
        retry: false,
        decode_body: false,
        compressed: false,
        redirect: false,
        finch: [
          name: config.finch,
          pool_timeout: pool_timeout,
          receive_timeout: receive_timeout,
          request_timeout: finch_request_timeout
        ]
      ]

      req_opts =
        if req.body != nil do
          Keyword.put(req_opts, :body, req.body)
        else
          req_opts
        end

      case execute_req_safely(req_opts) do
        {:ok, %Req.Response{} = req_resp} ->
          %{status: status, headers: headers, trailers: trailers, private: private} = req_resp
          cb_timeout = bounded_cleanup_timeout(clock, deadline_ms)

          unless Map.get(private, :ab_httpc_penalized, false) do
            maybe_penalize_retry_after(config, req, status, headers)
          end

          cond do
            Map.get(private, :ab_httpc_deadline_exceeded, false) or
                Clock.remaining(clock, deadline_ms) == 0 ->
              CircuitBreaker.record_failure(breaker_pid, probe_token, cb_timeout)
              {:error, deadline_error(req, attempt)}

            actual_bytes = Map.get(private, :ab_httpc_too_large) ->
              if status >= 500 do
                CircuitBreaker.record_failure(breaker_pid, probe_token, cb_timeout)
              else
                CircuitBreaker.record_success(breaker_pid, probe_token, cb_timeout)
              end

              {:error,
               Error.new(:response_too_large, {:response_too_large, actual_bytes, max_bytes},
                 host: req.host_key,
                 status: status,
                 retryable?: false,
                 attempts: attempt,
                 message: "Response body exceeded #{max_bytes} bytes limit from #{req.host_key}"
               )}

            true ->
              raw_body =
                private
                |> Map.get(:ab_httpc_chunks, [])
                |> Enum.reverse()
                |> IO.iodata_to_binary()

              finalize_buffered_response(
                req,
                status,
                headers,
                trailers,
                raw_body,
                max_bytes,
                attempt,
                breaker_pid,
                probe_token,
                cb_timeout
              )
          end

        {:error, {:local_pool_error, reason}} ->
          cb_timeout = bounded_cleanup_timeout(clock, deadline_ms)
          CircuitBreaker.cancel_probe(breaker_pid, probe_token, cb_timeout)

          if Clock.remaining(clock, deadline_ms) == 0 do
            {:error, deadline_error(req, attempt)}
          else
            {:error, Error.from_transport(reason, req.host_key, attempt)}
          end

        {:error, reason} ->
          cb_timeout = bounded_cleanup_timeout(clock, deadline_ms)
          CircuitBreaker.record_failure(breaker_pid, probe_token, cb_timeout)

          if Clock.remaining(clock, deadline_ms) == 0 do
            {:error, deadline_error(req, attempt)}
          else
            {:error, Error.from_transport(reason, req.host_key, attempt)}
          end
      end
    end
  end

  defp bounded_call_timeout(clock, remaining_ms) do
    if clock == Clock.system() do
      max(min(remaining_ms, 5_000), 1)
    else
      5_000
    end
  end

  defp bounded_cleanup_timeout(clock, deadline_ms) do
    if clock == Clock.system() do
      remaining_ms = Clock.remaining(clock, deadline_ms)
      max(min(remaining_ms, 5_000), 50)
    else
      5_000
    end
  end

  defp execute_req_safely(req_opts) do
    case req_opts |> Req.new() |> Req.Request.run_request() do
      {_req_out, %Req.Response{} = resp} ->
        {:ok, resp}

      {_req_out, %Req.HTTPError{reason: :pool_not_ready} = exception} ->
        {:error, {:local_pool_error, exception}}

      {_req_out, %Finch.Error{reason: :pool_not_ready} = exception} ->
        {:error, {:local_pool_error, exception}}

      {_req_out, exception} ->
        {:error, exception}
    end
  rescue
    e in RuntimeError ->
      if String.contains?(e.message, "Finch was unable to provide a connection") do
        {:error, %Mint.TransportError{reason: :checkout_timeout}}
      else
        {:error, {:local_pool_error, e}}
      end

    e ->
      {:error, {:local_pool_error, e}}
  catch
    :exit, {:timeout, _} ->
      {:error, %Mint.TransportError{reason: :checkout_timeout}}

    :exit, reason ->
      {:error, {:local_pool_error, {:pool_exit, reason}}}
  end

  defp maybe_add_accept_encoding(headers, false), do: headers

  defp maybe_add_accept_encoding(headers, true) do
    if Enum.any?(headers, fn {name, _val} -> name == "accept-encoding" end) do
      headers
    else
      headers ++ [{"accept-encoding", "gzip, deflate"}]
    end
  end

  defp finalize_buffered_response(
         req,
         status,
         headers,
         trailers,
         raw_body,
         max_bytes,
         attempt,
         breaker_pid,
         probe_token,
         cb_timeout
       ) do
    body_result =
      if req.compressed do
        case Compression.content_encoding(headers) do
          encoding when encoding in [:identity, :gzip, :deflate] ->
            Compression.decompress_bounded(raw_body, encoding, max_bytes)

          {:unsupported, _enc} ->
            {:ok, raw_body}
        end
      else
        {:ok, raw_body}
      end

    case body_result do
      {:ok, body} ->
        if status >= 500 do
          CircuitBreaker.record_failure(breaker_pid, probe_token, cb_timeout)
        else
          CircuitBreaker.record_success(breaker_pid, probe_token, cb_timeout)
        end

        {:ok,
         %Response{
           status: status,
           headers: headers,
           body: body,
           trailers: trailers
         }}

      {:error, {:response_too_large, actual_bytes, limit}} ->
        if status >= 500 do
          CircuitBreaker.record_failure(breaker_pid, probe_token, cb_timeout)
        else
          CircuitBreaker.record_success(breaker_pid, probe_token, cb_timeout)
        end

        {:error,
         Error.new(:response_too_large, {:response_too_large, actual_bytes, limit},
           host: req.host_key,
           status: status,
           retryable?: false,
           attempts: attempt,
           message: "Decompressed response exceeded #{limit} bytes limit from #{req.host_key}"
         )}

      {:error, :invalid_compressed_body} ->
        CircuitBreaker.record_failure(breaker_pid, probe_token, cb_timeout)

        {:error,
         Error.new(:transport, :invalid_compressed_body,
           host: req.host_key,
           status: status,
           retryable?: false,
           attempts: attempt,
           message: "Invalid compressed response body from #{req.host_key}"
         )}
    end
  end

  defp maybe_penalize_retry_after(config, req, status, headers) when status in [429, 503] do
    case Retry.parse_retry_after(headers, config.clock) do
      ms when is_integer(ms) and ms > 0 ->
        HostLimits.penalize(config.tables, config, req.host_key, ms)

      _ ->
        :ok
    end
  end

  defp maybe_penalize_retry_after(_config, _req, _status, _headers), do: :ok

  defp deadline_error(req, attempt) do
    Error.new(:timeout, :timeout,
      host: req.host_key,
      retryable?: false,
      attempts: attempt,
      message: "HTTP request deadline exceeded for #{req.host_key}"
    )
  end

  defp emit_request_stop(req, started_native, attempts, {:ok, %Response{} = response}) do
    Telemetry.emit(
      [:ab, :httpc, :request, :stop],
      %{
        duration: Telemetry.duration_since(started_native),
        bytes: byte_size(response.body),
        attempts: attempts
      },
      %{
        host: req.host_key,
        method: req.method,
        mode: :buffered,
        outcome: :ok,
        status: response.status,
        error_type: nil,
        reason: nil
      }
    )
  end

  defp emit_request_stop(req, started_native, attempts, {:error, %Error{} = error}) do
    Telemetry.emit(
      [:ab, :httpc, :request, :stop],
      %{
        duration: Telemetry.duration_since(started_native),
        bytes: 0,
        attempts: attempts
      },
      %{
        host: req.host_key,
        method: req.method,
        mode: :buffered,
        outcome: :error,
        status: error.status,
        error_type: error.type,
        reason: Telemetry.error_tag(error.reason)
      }
    )
  end

  defp fetch_client_config(client_name) when is_atom(client_name) do
    case Supervisor.fetch_config(client_name) do
      {:ok, config} ->
        {:ok, config}

      {:error, :client_not_started} ->
        {:error,
         Error.new(:invalid_request, {:client_not_started, client_name},
           retryable?: false,
           message: "AB.HTTPC client #{inspect(client_name)} is not started"
         )}
    end
  end

  defp fetch_client_config(_other) do
    {:error, Error.new(:invalid_request, {:invalid_client, :expected_atom}, retryable?: false)}
  end

  defp normalize_breaker_exit({tag, _}) when is_atom(tag), do: tag
  defp normalize_breaker_exit(tag) when is_atom(tag), do: tag
  defp normalize_breaker_exit(_other), do: :exit

  defp resolve_host_key(host_or_url) do
    if String.starts_with?(host_or_url, ["http://", "https://"]) do
      Request.host_key(host_or_url)
    else
      {:ok, String.downcase(host_or_url)}
    end
  end
end
