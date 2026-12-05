defmodule AB.HTTP.Plug.RequireToken do
  @moduledoc """
  Plug that enforces per-session access token authentication using
  constant-time verification.

  By default, only `Authorization: Bearer <token>` is accepted. Static tokens
  passed via `:token` or `:tokens` are hashed with SHA-256 in `init/1` so
  plaintext secrets are never retained in Plug state or crash reports.

  Responses on failure always return `401 Unauthorized` with
  `WWW-Authenticate: Bearer realm="..."` and a uniform JSON body
  `{"error":"unauthorized"}`, without disclosing whether a token was missing,
  truncated, wrong or expired.

  ## Telemetry

    * `[:ab, :http, :auth, :accepted]` with `%{count: 1}` and metadata `rung: 14`
      (and `:session_id` when available).
    * `[:ab, :http, :auth, :rejected]` with `%{count: 1}` and metadata `:reason`
      and `rung: 14`. Token values are never logged or included in metadata.
  """

  @behaviour Plug

  import Plug.Conn

  alias AB.HTTP.Session
  alias AB.HTTP.SessionStore
  alias AB.HTTP.Token
  alias AB.Observe.Telemetry

  @default_max_token_bytes 512
  @default_max_cookie_header_bytes 4_096
  @default_realm "agent_builder"

  @type source :: :bearer | {:header, String.t()} | {:cookie, String.t()}
  @type verifier :: (String.t() -> {:ok, term()} | {:error, atom()})
  @type options :: [
          session_store: SessionStore.store_or_handle(),
          token: String.t(),
          tokens: [String.t()],
          token_digests: [Token.digest()],
          verify: verifier(),
          sources: [source(), ...],
          max_token_bytes: pos_integer(),
          realm: String.t(),
          exempt_paths: [String.t()]
        ]

  @type backend ::
          {:digests, [Token.digest()]}
          | {:session_store, SessionStore.store_or_handle()}
          | {:verify, verifier()}

  @type config :: %{
          backend: backend(),
          sources: [source(), ...],
          max_token_bytes: pos_integer(),
          realm: String.t(),
          exempt_paths: MapSet.t(String.t())
        }

  @impl Plug
  @doc """
  Compiles token authentication options.

  Exactly one of `:session_store`, `:token`, `:tokens`, `:token_digests` or
  `:verify` must be provided. Plaintext tokens in `:token` / `:tokens` are
  hashed immediately and discarded. Raises `ArgumentError` for invalid or
  missing configuration.
  """
  @spec init(options()) :: config()
  def init(opts) do
    opts =
      Keyword.validate!(opts, [
        :session_store,
        :token,
        :tokens,
        :token_digests,
        :verify,
        sources: [:bearer],
        max_token_bytes: @default_max_token_bytes,
        realm: @default_realm,
        exempt_paths: []
      ])

    max_token_bytes = validate_pos_int!(:max_token_bytes, opts[:max_token_bytes])
    backend = build_backend!(opts, max_token_bytes)
    sources = validate_sources!(opts[:sources])
    realm = validate_realm!(opts[:realm])
    exempt_paths = validate_exempt_paths!(opts[:exempt_paths])

    %{
      backend: backend,
      sources: sources,
      max_token_bytes: max_token_bytes,
      realm: realm,
      exempt_paths: exempt_paths
    }
  end

  @impl Plug
  @doc "Authenticates the request and assigns `:ab_http_session` on success."
  @spec call(Plug.Conn.t(), config()) :: Plug.Conn.t()
  def call(%Plug.Conn{} = conn, config) do
    if MapSet.member?(config.exempt_paths, conn.request_path) do
      conn
    else
      with {:ok, token} <- extract_token(conn, config.sources, config.max_token_bytes),
           {:ok, session} <- verify_token(config.backend, token) do
        emit_accepted(session)
        assign(conn, :ab_http_session, session)
      else
        {:error, reason} ->
          reject(conn, config.realm, reason)
      end
    end
  end

  defp extract_token(conn, sources, max_token_bytes) do
    Enum.reduce_while(sources, {:error, :missing_token}, fn source, _acc ->
      case extract_from_source(conn, source, max_token_bytes) do
        {:error, :missing_token} -> {:cont, {:error, :missing_token}}
        result -> {:halt, result}
      end
    end)
  end

  defp extract_from_source(conn, :bearer, max_token_bytes) do
    conn
    |> get_req_header("authorization")
    |> Token.extract_bearer(max_token_bytes)
  end

  defp extract_from_source(conn, {:header, name}, max_token_bytes) do
    conn
    |> get_req_header(name)
    |> Token.extract_header(max_token_bytes)
  end

  defp extract_from_source(conn, {:cookie, name}, max_token_bytes) do
    case get_req_header(conn, "cookie") do
      [] ->
        {:error, :missing_token}

      headers ->
        extract_cookie_token(headers, name, max_token_bytes)
    end
  end

  defp extract_cookie_token(headers, name, max_token_bytes) do
    total_bytes = Enum.reduce(headers, 0, fn h, acc -> acc + byte_size(h) end)

    if total_bytes > @default_max_cookie_header_bytes do
      {:error, :token_too_long}
    else
      matches =
        headers
        |> Enum.flat_map(fn header ->
          case Plug.Conn.Cookies.decode(header) do
            %{^name => value} -> [value]
            _ -> []
          end
        end)

      case matches do
        [] -> {:error, :missing_token}
        [_, _ | _] -> {:error, :multiple_auth_headers}
        [value] -> Token.validate_token_syntax(value, max_token_bytes)
      end
    end
  end

  defp verify_token({:digests, digests}, token) do
    if Token.match_any_digest?(token, digests) do
      {:ok, :static}
    else
      {:error, :invalid_token}
    end
  end

  defp verify_token({:session_store, store}, token) do
    SessionStore.verify(store, token)
  end

  defp verify_token({:verify, fun}, token) do
    case fun.(token) do
      {:ok, session} -> {:ok, session}
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _ -> {:error, :invalid_token}
    end
  end

  defp emit_accepted(%Session{id: id}) do
    Telemetry.execute([:ab, :http, :auth, :accepted], %{count: 1}, %{
      rung: 14,
      session_id: id
    })
  end

  defp emit_accepted(_session) do
    Telemetry.execute([:ab, :http, :auth, :accepted], %{count: 1}, %{rung: 14})
  end

  defp reject(conn, realm, reason) do
    Telemetry.execute([:ab, :http, :auth, :rejected], %{count: 1}, %{
      rung: 14,
      reason: reason
    })

    conn
    |> put_resp_header("www-authenticate", ~s(Bearer realm="#{realm}"))
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_content_type("application/json")
    |> send_resp(401, JSON.encode!(%{"error" => "unauthorized"}))
    |> halt()
  end

  defp build_backend!(opts, max_token_bytes) do
    keys = [:session_store, :token, :tokens, :token_digests, :verify]
    provided = Enum.filter(keys, &Keyword.has_key?(opts, &1))

    case provided do
      [:session_store] ->
        store = Keyword.fetch!(opts, :session_store)

        if is_nil(store) do
          raise ArgumentError, ":session_store cannot be nil"
        end

        {:session_store, store}

      [:token] ->
        token = Keyword.fetch!(opts, :token)
        {:digests, [hash_configured_token!(token, max_token_bytes)]}

      [:tokens] ->
        tokens = Keyword.fetch!(opts, :tokens)

        if not is_list(tokens) or tokens == [] do
          raise ArgumentError, ":tokens must be a non-empty list of non-empty binaries"
        end

        {:digests, Enum.map(tokens, &hash_configured_token!(&1, max_token_bytes))}

      [:token_digests] ->
        digests = Keyword.fetch!(opts, :token_digests)

        if not is_list(digests) or digests == [] or
             not Enum.all?(digests, &(is_binary(&1) and byte_size(&1) == 32)) do
          raise ArgumentError, ":token_digests must be a non-empty list of 32-byte digests"
        end

        {:digests, digests}

      [:verify] ->
        fun = Keyword.fetch!(opts, :verify)

        unless is_function(fun, 1) do
          raise ArgumentError, ":verify must be a 1-arity function"
        end

        {:verify, fun}

      [] ->
        raise ArgumentError,
              "RequireToken requires :session_store, :token, :tokens, :token_digests or :verify"

      _multiple ->
        raise ArgumentError, "RequireToken accepts only one token backend option"
    end
  end

  defp hash_configured_token!(token, max_token_bytes) do
    case Token.validate_token_syntax(token, max_token_bytes) do
      {:ok, valid} ->
        Token.digest(valid)

      {:error, :token_too_long} ->
        raise ArgumentError, "configured token exceeds :max_token_bytes (#{max_token_bytes})"

      {:error, _reason} ->
        raise ArgumentError, "configured token must be a non-empty visible-ASCII binary"
    end
  end

  defp validate_sources!([_ | _] = sources) do
    Enum.map(sources, fn
      :bearer ->
        :bearer

      {:header, name} when is_binary(name) and byte_size(name) > 0 ->
        {:header, String.downcase(name, :ascii)}

      {:cookie, name} when is_binary(name) and byte_size(name) > 0 ->
        {:cookie, name}

      other ->
        raise ArgumentError, "invalid token source: #{inspect(other)}"
    end)
  end

  defp validate_sources!(other) do
    raise ArgumentError, ":sources must be a non-empty list, got: #{inspect(other)}"
  end

  defp validate_pos_int!(_key, value) when is_integer(value) and value > 0, do: value

  defp validate_pos_int!(key, _other) do
    raise ArgumentError, "#{inspect(key)} must be a positive integer"
  end

  defp validate_realm!(realm) when is_binary(realm) and byte_size(realm) > 0 do
    if String.contains?(realm, ["\"", "\\", "\r", "\n", <<0>>]) do
      raise ArgumentError, "invalid characters in :realm"
    else
      realm
    end
  end

  defp validate_realm!(_other), do: raise(ArgumentError, ":realm must be a non-empty string")

  defp validate_exempt_paths!(paths) when is_list(paths) do
    if Enum.all?(paths, &is_binary/1) do
      MapSet.new(paths)
    else
      raise ArgumentError, ":exempt_paths must be a list of path strings"
    end
  end

  defp validate_exempt_paths!(_other) do
    raise ArgumentError, ":exempt_paths must be a list of path strings"
  end
end
