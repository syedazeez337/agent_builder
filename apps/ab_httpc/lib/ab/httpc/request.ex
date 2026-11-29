defmodule AB.HTTPC.Request do
  @moduledoc """
  Validated HTTP request representation for `AB.HTTPC`.

  Requests enforce an allowlist of HTTP methods, valid `http` or `https` URLs,
  header validation against CR/LF smuggling, and JSON body encoding through
  `AB.Data.JSON`.

  ## Idempotency and retries

  Methods `:get`, `:head`, `:options`, `:put`, and `:delete` default to
  `idempotent: true`. Methods `:post` and `:patch` default to
  `idempotent: false` and are never retried automatically unless the caller
  explicitly opts in (`allow_non_idempotent_retry: true`, `idempotent: true`,
  or `retry: :always`).
  """

  alias AB.Data.JSON
  alias AB.HTTPC.Error

  @methods [:get, :head, :options, :post, :put, :patch, :delete]
  @idempotent_methods [:get, :head, :options, :put, :delete]
  @retry_modes [:idempotent, :never, :always, false]

  @type method :: :get | :head | :options | :post | :put | :patch | :delete
  @type retry_mode :: :idempotent | :never | :always | false
  @type header :: {String.t(), String.t()}

  @type t :: %__MODULE__{
          method: method(),
          url: String.t(),
          host_key: String.t(),
          headers: [header()],
          body: iodata() | nil,
          idempotent: boolean(),
          retry: retry_mode() | nil,
          allow_non_idempotent_retry: boolean(),
          max_retries: non_neg_integer() | nil,
          receive_timeout: pos_integer() | nil,
          chunk_timeout: pos_integer() | nil,
          request_timeout: pos_integer() | nil,
          pool_timeout: pos_integer() | nil,
          concurrency_wait_timeout: non_neg_integer() | nil,
          max_response_bytes: pos_integer() | nil,
          compressed: boolean(),
          redirect: boolean()
        }

  @enforce_keys [:method, :url, :host_key]
  defstruct [
    :method,
    :url,
    :host_key,
    headers: [],
    body: nil,
    idempotent: false,
    retry: nil,
    allow_non_idempotent_retry: false,
    max_retries: nil,
    receive_timeout: nil,
    chunk_timeout: nil,
    request_timeout: nil,
    pool_timeout: nil,
    concurrency_wait_timeout: nil,
    max_response_bytes: nil,
    compressed: false,
    redirect: false
  ]

  @allowed_opts [
    :method,
    :url,
    :headers,
    :body,
    :json,
    :idempotent,
    :retry,
    :allow_non_idempotent_retry,
    :max_retries,
    :receive_timeout,
    :chunk_timeout,
    :request_timeout,
    :pool_timeout,
    :concurrency_wait_timeout,
    :max_response_bytes,
    :compressed,
    :redirect
  ]

  @doc "Returns `true` if `method` is idempotent by RFC 9110 defaults."
  @spec idempotent_method?(method()) :: boolean()
  def idempotent_method?(method) when method in @idempotent_methods, do: true
  def idempotent_method?(_method), do: false

  @doc "Extracts and normalizes the `\"host:port\"` key from an HTTP(S) URL."
  @spec host_key(String.t()) :: {:ok, String.t()} | {:error, Error.t()}
  def host_key(url) when is_binary(url) do
    case parse_url(url) do
      {:ok, _normalized_url, host_key} -> {:ok, host_key}
      {:error, reason} -> {:error, invalid_error(reason)}
    end
  end

  def host_key(_other), do: {:error, invalid_error({:invalid_url, :expected_binary})}

  @doc """
  Builds and validates `%AB.HTTPC.Request{}` from a keyword list or existing
  request struct with overrides.
  """
  @spec new(t() | keyword()) :: {:ok, t()} | {:error, Error.t()}
  def new(%__MODULE__{} = request), do: {:ok, request}

  def new(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      do_new(opts)
    else
      {:error, invalid_error({:invalid_options, :expected_keyword_list})}
    end
  end

  def new(_other), do: {:error, invalid_error({:invalid_options, :expected_request_or_keyword})}

  @doc "Builds `%AB.HTTPC.Request{}` or raises `AB.HTTPC.Error`."
  @spec new!(t() | keyword()) :: t()
  def new!(input) do
    case new(input) do
      {:ok, request} -> request
      {:error, error} -> raise error
    end
  end

  @doc """
  Merges option overrides into an existing `%AB.HTTPC.Request{}` or builds a
  new one from keyword options.
  """
  @spec build(t() | keyword(), keyword()) :: {:ok, t()} | {:error, Error.t()}
  def build(%__MODULE__{} = request, []) do
    {:ok, request}
  end

  def build(%__MODULE__{} = request, overrides) when is_list(overrides) do
    if Keyword.keyword?(overrides) do
      base = [
        method: request.method,
        url: request.url,
        headers: request.headers,
        body: request.body,
        idempotent: request.idempotent,
        retry: request.retry,
        allow_non_idempotent_retry: request.allow_non_idempotent_retry,
        max_retries: request.max_retries,
        receive_timeout: request.receive_timeout,
        chunk_timeout: request.chunk_timeout,
        request_timeout: request.request_timeout,
        pool_timeout: request.pool_timeout,
        concurrency_wait_timeout: request.concurrency_wait_timeout,
        max_response_bytes: request.max_response_bytes,
        compressed: request.compressed,
        redirect: request.redirect
      ]

      # Recompute default idempotency when :method changes unless caller opted in explicitly.
      base =
        if Keyword.has_key?(overrides, :method) and not Keyword.has_key?(overrides, :idempotent) do
          Keyword.delete(base, :idempotent)
        else
          base
        end

      merged =
        if Keyword.has_key?(overrides, :json) do
          base |> Keyword.delete(:body) |> Keyword.merge(overrides)
        else
          Keyword.merge(base, overrides)
        end

      do_new(merged)
    else
      {:error, invalid_error({:invalid_options, :expected_keyword_list})}
    end
  end

  def build(opts, overrides) when is_list(opts) and is_list(overrides) do
    if Keyword.keyword?(opts) and Keyword.keyword?(overrides) do
      do_new(Keyword.merge(opts, overrides))
    else
      {:error, invalid_error({:invalid_options, :expected_keyword_list})}
    end
  end

  def build(_other, _overrides) do
    {:error, invalid_error({:invalid_options, :expected_request_or_keyword})}
  end

  defp do_new(opts) do
    with :ok <- check_unknown_keys(opts),
         {:ok, method} <- validate_method(Keyword.get(opts, :method, :get)),
         {:ok, url, host_key} <- validate_url(Keyword.get(opts, :url)),
         {:ok, headers} <- validate_headers(Keyword.get(opts, :headers, [])),
         {:ok, body, headers} <- resolve_body(opts, headers),
         {:ok, idempotent} <-
           validate_boolean(
             :idempotent,
             Keyword.get(opts, :idempotent, idempotent_method?(method))
           ),
         {:ok, retry} <- validate_retry(Keyword.get(opts, :retry)),
         {:ok, allow_non_idempotent} <-
           validate_boolean(
             :allow_non_idempotent_retry,
             Keyword.get(opts, :allow_non_idempotent_retry, false)
           ),
         {:ok, max_retries} <-
           validate_optional_non_neg_int(:max_retries, Keyword.get(opts, :max_retries)),
         {:ok, receive_timeout} <-
           validate_optional_pos_int(:receive_timeout, Keyword.get(opts, :receive_timeout)),
         {:ok, chunk_timeout} <-
           validate_optional_pos_int(:chunk_timeout, Keyword.get(opts, :chunk_timeout)),
         {:ok, request_timeout} <-
           validate_optional_pos_int(:request_timeout, Keyword.get(opts, :request_timeout)),
         {:ok, pool_timeout} <-
           validate_optional_pos_int(:pool_timeout, Keyword.get(opts, :pool_timeout)),
         {:ok, wait_timeout} <-
           validate_optional_non_neg_int(
             :concurrency_wait_timeout,
             Keyword.get(opts, :concurrency_wait_timeout)
           ),
         {:ok, max_response_bytes} <-
           validate_optional_pos_int(
             :max_response_bytes,
             Keyword.get(opts, :max_response_bytes)
           ),
         {:ok, compressed} <-
           validate_boolean(:compressed, Keyword.get(opts, :compressed, false)),
         {:ok, redirect} <-
           validate_boolean(:redirect, Keyword.get(opts, :redirect, false)) do
      {:ok,
       %__MODULE__{
         method: method,
         url: url,
         host_key: host_key,
         headers: headers,
         body: body,
         idempotent: idempotent,
         retry: retry,
         allow_non_idempotent_retry: allow_non_idempotent,
         max_retries: max_retries,
         receive_timeout: receive_timeout,
         chunk_timeout: chunk_timeout,
         request_timeout: request_timeout,
         pool_timeout: pool_timeout,
         concurrency_wait_timeout: wait_timeout,
         max_response_bytes: max_response_bytes,
         compressed: compressed,
         redirect: redirect
       }}
    else
      {:error, %Error{} = error} -> {:error, error}
      {:error, reason} -> {:error, invalid_error(reason)}
    end
  end

  defp check_unknown_keys(opts) do
    case Enum.find(Keyword.keys(opts), &(&1 not in @allowed_opts)) do
      nil -> :ok
      key -> {:error, {:unknown_option, key}}
    end
  end

  defp validate_method(method) when method in @methods, do: {:ok, method}
  defp validate_method(other) when is_atom(other), do: {:error, {:invalid_method, other}}
  defp validate_method(_other), do: {:error, {:invalid_method, :invalid_type}}

  defp validate_url(url) when is_binary(url) do
    parse_url(url)
  end

  defp validate_url(_other), do: {:error, {:invalid_url, :expected_binary}}

  defp parse_url(url) do
    cond do
      url == "" ->
        {:error, {:invalid_url, :empty}}

      not String.valid?(url) or String.contains?(url, ["\r", "\n", <<0>>]) ->
        {:error, {:invalid_url, :invalid_characters}}

      true ->
        case validate_raw_authority_port(url) do
          :ok ->
            case URI.new(url) do
              {:ok, uri} -> validate_parsed_uri(url, uri)
              {:error, _part} -> {:error, {:invalid_url, :invalid_port}}
            end

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  @doc false
  @spec validate_raw_authority_port(String.t()) :: :ok | {:error, {:invalid_url, :invalid_port}}
  def validate_raw_authority_port(url) when is_binary(url) do
    case String.split(url, "://", parts: 2) do
      [scheme, rest] ->
        if String.downcase(scheme) in ["http", "https"] do
          authority = rest |> String.split(["/", "?", "#"], parts: 2) |> hd()
          host_port = authority |> String.split("@") |> List.last()

          case split_host_port(host_port) do
            {:ok, nil} ->
              :ok

            {:ok, port_str} ->
              if valid_port_string?(port_str) do
                :ok
              else
                {:error, {:invalid_url, :invalid_port}}
              end

            :error ->
              {:error, {:invalid_url, :invalid_port}}
          end
        else
          :ok
        end

      _ ->
        :ok
    end
  end

  defp split_host_port("[" <> rest) do
    case String.split(rest, "]", parts: 2) do
      [_ipv6, ""] -> {:ok, nil}
      [_ipv6, ":" <> port_str] -> {:ok, port_str}
      _ -> :error
    end
  end

  defp split_host_port(host_port) do
    case String.split(host_port, ":", parts: 2) do
      [_host] -> {:ok, nil}
      [_host, port_str] -> {:ok, port_str}
    end
  end

  defp valid_port_string?(<<>>), do: false

  defp valid_port_string?(port_str) do
    if ascii_digits?(port_str) do
      String.to_integer(port_str) in 1..65_535
    else
      false
    end
  end

  defp ascii_digits?(<<>>), do: true
  defp ascii_digits?(<<c, rest::binary>>) when c in ?0..?9, do: ascii_digits?(rest)
  defp ascii_digits?(_other), do: false

  defp validate_parsed_uri(url, %URI{scheme: scheme, host: host, port: port} = uri)
       when is_binary(scheme) and is_binary(host) and host != "" do
    down_scheme = String.downcase(scheme)

    if down_scheme in ["http", "https"] do
      resolved_port = port || if(down_scheme == "https", do: 443, else: 80)

      if is_integer(resolved_port) and resolved_port in 1..65_535 do
        normalized_host = String.downcase(host)

        host_part =
          if String.contains?(normalized_host, ":"),
            do: "[#{normalized_host}]",
            else: normalized_host

        normalized_url =
          if scheme == down_scheme and host == normalized_host do
            url
          else
            URI.to_string(%{uri | scheme: down_scheme, host: normalized_host})
          end

        {:ok, normalized_url, "#{host_part}:#{resolved_port}"}
      else
        {:error, {:invalid_url, :invalid_port}}
      end
    else
      {:error, {:invalid_url, :unsupported_scheme}}
    end
  end

  defp validate_parsed_uri(_url, %URI{scheme: scheme})
       when is_binary(scheme) and scheme not in ["http", "https"] do
    if String.downcase(scheme) in ["http", "https"] do
      {:error, {:invalid_url, :missing_host}}
    else
      {:error, {:invalid_url, :unsupported_scheme}}
    end
  end

  defp validate_parsed_uri(_url, %URI{scheme: nil}) do
    {:error, {:invalid_url, :unsupported_scheme}}
  end

  defp validate_parsed_uri(_url, _uri), do: {:error, {:invalid_url, :missing_host}}

  defp validate_headers(headers) when is_map(headers) do
    headers |> Map.to_list() |> validate_headers()
  end

  defp validate_headers(headers) when is_list(headers) do
    Enum.reduce_while(headers, {:ok, []}, fn
      {name, value}, {:ok, acc} when is_binary(name) and is_binary(value) ->
        cond do
          not valid_header_name?(name) ->
            {:halt, {:error, {:invalid_header, :invalid_name}}}

          not valid_header_value?(value) ->
            {:halt, {:error, {:invalid_header_value, String.downcase(name)}}}

          true ->
            {:cont, {:ok, [{String.downcase(name), value} | acc]}}
        end

      {name, _value}, _acc when is_binary(name) ->
        if valid_header_name?(name) do
          {:halt, {:error, {:invalid_header_value, String.downcase(name)}}}
        else
          {:halt, {:error, {:invalid_header, :invalid_name}}}
        end

      _other, _acc ->
        {:halt, {:error, {:invalid_header, :malformed_entry}}}
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      error -> error
    end
  end

  defp validate_headers(_other), do: {:error, {:invalid_headers, :expected_list_or_map}}

  defp valid_header_name?(name) do
    byte_size(name) > 0 and valid_tchars?(name)
  end

  defp valid_tchars?(<<>>), do: true

  defp valid_tchars?(<<c, rest::binary>>)
       when c in ?0..?9 or c in ?A..?Z or c in ?a..?z or
              c in [?!, ?#, ?$, ?%, ?&, ?', ?*, ?+, ?-, ?., ?^, ?_, ?`, ?|, ?~] do
    valid_tchars?(rest)
  end

  defp valid_tchars?(_other), do: false

  # RFC 9110 field-value: printable ASCII (0x21..0x7E), SP (0x20), HTAB (0x09),
  # and obs-text (0x80..0xFF); rejects all CTLs including VT (0x0B), FF (0x0C),
  # NUL, CR, LF, and DEL (0x7F).
  defp valid_header_value?(value) do
    String.valid?(value) and no_header_ctls?(value)
  end

  defp no_header_ctls?(<<>>), do: true
  defp no_header_ctls?(<<0x09, rest::binary>>), do: no_header_ctls?(rest)

  defp no_header_ctls?(<<c, rest::binary>>) when c >= 0x20 and c != 0x7F,
    do: no_header_ctls?(rest)

  defp no_header_ctls?(_other), do: false

  defp resolve_body(opts, headers) do
    has_body? = Keyword.has_key?(opts, :body) and Keyword.get(opts, :body) != nil
    has_json? = Keyword.has_key?(opts, :json)

    cond do
      has_body? and has_json? ->
        {:error, {:conflicting_options, [:body, :json]}}

      has_json? ->
        case JSON.encode(Keyword.fetch!(opts, :json)) do
          {:ok, encoded} ->
            {:ok, encoded, put_default_header(headers, "content-type", "application/json")}

          {:error, _reason} ->
            {:error, {:json_encode_error, :encode_failed}}
        end

      has_body? ->
        body = Keyword.fetch!(opts, :body)

        if is_binary(body) or is_list(body) do
          {:ok, body, headers}
        else
          {:error, {:invalid_body, :expected_iodata}}
        end

      true ->
        {:ok, nil, headers}
    end
  end

  defp put_default_header(headers, name, value) do
    if Enum.any?(headers, fn {k, _v} -> k == name end) do
      headers
    else
      headers ++ [{name, value}]
    end
  end

  defp validate_boolean(_key, value) when is_boolean(value), do: {:ok, value}
  defp validate_boolean(key, _other), do: {:error, {:invalid_option, key}}

  defp validate_retry(nil), do: {:ok, nil}
  defp validate_retry(mode) when mode in @retry_modes, do: {:ok, mode}
  defp validate_retry(_other), do: {:error, {:invalid_option, :retry}}

  defp validate_optional_pos_int(_key, nil), do: {:ok, nil}
  defp validate_optional_pos_int(_key, n) when is_integer(n) and n > 0, do: {:ok, n}
  defp validate_optional_pos_int(key, _other), do: {:error, {:invalid_option, key}}

  defp validate_optional_non_neg_int(_key, nil), do: {:ok, nil}
  defp validate_optional_non_neg_int(_key, n) when is_integer(n) and n >= 0, do: {:ok, n}
  defp validate_optional_non_neg_int(key, _other), do: {:error, {:invalid_option, key}}

  defp invalid_error(reason) do
    Error.new(:invalid_request, reason,
      retryable?: false,
      message: "Invalid HTTP request: #{inspect(reason)}"
    )
  end
end
