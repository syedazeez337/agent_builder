defmodule AB.MCP.Protocol do
  @moduledoc """
  Model Context Protocol (MCP) JSON-RPC 2.0 framing and version negotiation.

  Pins protocol revision `2026-07-28` as the default revision while supporting
  standard MCP initialization version negotiation with clients on prior
  revisions. Uses Elixir's stdlib `JSON` through `AB.Data.JSON` with strict
  size bounds and no untrusted atom creation.
  """

  alias AB.Data.JSON

  @pinned_version "2026-07-28"
  @supported_versions [
    "2026-07-28",
    "2025-11-25",
    "2025-06-18",
    "2025-03-26",
    "2024-11-05"
  ]

  @jsonrpc_version "2.0"
  @default_max_bytes 2 * 1024 * 1024

  # Standard JSON-RPC 2.0 error codes
  @parse_error -32_700
  @invalid_request -32_600
  @method_not_found -32_601
  @invalid_params -32_602
  @internal_error -32_603

  @type request_id :: integer() | String.t()

  @doc "Returns the pinned MCP protocol revision."
  @spec protocol_version() :: String.t()
  def protocol_version, do: @pinned_version

  @doc "Returns all MCP protocol revisions accepted during negotiation."
  @spec supported_versions() :: [String.t()]
  def supported_versions, do: @supported_versions

  @doc "Returns true when `version` is a supported MCP protocol revision."
  @spec supported_version?(term()) :: boolean()
  def supported_version?(version) when is_binary(version), do: version in @supported_versions
  def supported_version?(_), do: false

  @doc """
  Negotiates an MCP protocol revision per the specification.

  If the client proposes a revision supported by this server, that revision is
  selected. Otherwise the server responds with its pinned revision (`2026-07-28`).
  """
  @spec negotiate_version(term()) :: String.t()
  def negotiate_version(requested) when is_binary(requested) do
    if requested in @supported_versions, do: requested, else: @pinned_version
  end

  def negotiate_version(_), do: @pinned_version

  @doc "JSON-RPC 2.0 standard error code helpers."
  @spec parse_error_code() :: integer()
  def parse_error_code, do: @parse_error

  @spec invalid_request_code() :: integer()
  def invalid_request_code, do: @invalid_request

  @spec method_not_found_code() :: integer()
  def method_not_found_code, do: @method_not_found

  @spec invalid_params_code() :: integer()
  def invalid_params_code, do: @invalid_params

  @spec internal_error_code() :: integer()
  def internal_error_code, do: @internal_error

  @doc "Builds a JSON-RPC 2.0 request map."
  @spec request(request_id(), String.t(), map() | nil) :: map()
  def request(id, method, params \\ nil)
      when (is_integer(id) or is_binary(id)) and is_binary(method) do
    base = %{"jsonrpc" => @jsonrpc_version, "id" => id, "method" => method}
    if is_map(params), do: Map.put(base, "params", params), else: base
  end

  @doc "Builds a JSON-RPC 2.0 notification map (no `id`)."
  @spec notification(String.t(), map() | nil) :: map()
  def notification(method, params \\ nil) when is_binary(method) do
    base = %{"jsonrpc" => @jsonrpc_version, "method" => method}
    if is_map(params), do: Map.put(base, "params", params), else: base
  end

  @doc "Builds a JSON-RPC 2.0 success response map."
  @spec result(request_id(), term()) :: map()
  def result(id, payload) when is_integer(id) or is_binary(id) do
    %{"jsonrpc" => @jsonrpc_version, "id" => id, "result" => payload}
  end

  @doc "Builds a JSON-RPC 2.0 error response map."
  @spec error(request_id() | nil, integer(), String.t(), term()) :: map()
  def error(id, code, message, data \\ nil) when is_integer(code) and is_binary(message) do
    err = %{"code" => code, "message" => message}
    err = if is_nil(data), do: err, else: Map.put(err, "data", data)
    %{"jsonrpc" => @jsonrpc_version, "id" => id, "error" => err}
  end

  @doc "Encodes a JSON-RPC message to compact JSON without embedded newlines."
  @spec encode(map()) :: {:ok, binary()} | {:error, term()}
  def encode(message) when is_map(message) do
    JSON.encode(message)
  end

  @doc "Encodes a JSON-RPC message as a single newline-delimited frame for stdio."
  @spec encode_line(map()) :: {:ok, binary()} | {:error, term()}
  def encode_line(message) when is_map(message) do
    with {:ok, json} <- encode(message) do
      {:ok, json <> "\n"}
    end
  end

  @doc "Decodes a JSON-RPC 2.0 message from a binary payload."
  @spec decode(binary(), keyword()) :: {:ok, map()} | {:error, atom() | tuple()}
  def decode(binary, opts \\ []) when is_binary(binary) do
    max_bytes = Keyword.get(opts, :max_bytes, @default_max_bytes)

    case JSON.decode_object(binary, max_bytes: max_bytes) do
      {:ok, map} -> validate_message(map)
      {:error, reason} -> {:error, {:parse_error, reason}}
    end
  end

  @doc "Validates a decoded map against the JSON-RPC 2.0 envelope."
  @spec validate_message(map()) :: {:ok, map()} | {:error, :invalid_request}
  def validate_message(%{"jsonrpc" => @jsonrpc_version} = msg) do
    cond do
      is_binary(Map.get(msg, "method")) and valid_id_if_present?(msg) ->
        {:ok, msg}

      Map.has_key?(msg, "id") and (Map.has_key?(msg, "result") or Map.has_key?(msg, "error")) ->
        {:ok, msg}

      true ->
        {:error, :invalid_request}
    end
  end

  def validate_message(_), do: {:error, :invalid_request}

  @doc "Classifies a validated JSON-RPC 2.0 message."
  @spec classify(map()) :: :request | :notification | :response | :error_response | :invalid
  def classify(%{"method" => method, "id" => id})
      when is_binary(method) and (is_integer(id) or is_binary(id)),
      do: :request

  def classify(%{"method" => method} = msg)
      when is_binary(method) and not is_map_key(msg, "id"),
      do: :notification

  def classify(%{"id" => _id, "result" => _result}), do: :response
  def classify(%{"id" => _id, "error" => %{"code" => _, "message" => _}}), do: :error_response
  def classify(_), do: :invalid

  defp valid_id_if_present?(%{"id" => id}) when is_integer(id) or is_binary(id), do: true
  defp valid_id_if_present?(msg) when not is_map_key(msg, "id"), do: true
  defp valid_id_if_present?(_), do: false
end
