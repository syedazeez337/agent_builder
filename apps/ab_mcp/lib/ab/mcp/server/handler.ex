defmodule AB.MCP.Server.Handler do
  @moduledoc """
  Stateful MCP server method dispatcher (Rung 17, pinned revision `2026-07-28`).

  Validates every `tools/call` argument object against its compiled Draft 2020-12
  JSON Schema (`AB.Data.Schema`), runs tool callbacks inside exception guards,
  and redacts outputs via `AB.Tools.Redact` before returning MCP content items.
  """

  alias AB.Data.Schema
  alias AB.MCP.Protocol
  alias AB.Tools.Redact

  @type tool_spec :: %{
          required(:name) => String.t(),
          required(:description) => String.t(),
          required(:input_schema) => map(),
          required(:handler) => (map() -> {:ok, term()} | {:error, term()}),
          optional(:annotations) => map()
        }

  @type resource_spec :: %{
          required(:uri) => String.t(),
          required(:name) => String.t(),
          optional(:description) => String.t(),
          optional(:mime_type) => String.t(),
          required(:reader) => (-> {:ok, String.t()} | {:error, term()})
        }

  @type prompt_spec :: %{
          required(:name) => String.t(),
          optional(:description) => String.t(),
          optional(:arguments) => [map()],
          required(:renderer) => (map() -> {:ok, [map()]} | {:error, term()})
        }

  @type t :: %__MODULE__{
          server_info: map(),
          instructions: String.t() | nil,
          tools: %{String.t() => map()},
          tool_order: [String.t()],
          resources: %{String.t() => map()},
          prompts: %{String.t() => map()},
          initialized: boolean(),
          protocol_version: String.t(),
          client_info: map() | nil
        }

  defstruct server_info: %{"name" => "agent_builder", "version" => "0.1.0"},
            instructions: nil,
            tools: %{},
            tool_order: [],
            resources: %{},
            prompts: %{},
            initialized: false,
            protocol_version: Protocol.protocol_version(),
            client_info: nil

  @doc """
  Constructs a server handler state, compiling every registered tool's
  JSON Schema Draft 2020-12 contract up front via `AB.Data.Schema`.
  """
  @spec new(keyword()) :: {:ok, t()} | {:error, term()}
  def new(opts \\ []) when is_list(opts) do
    server_info =
      Keyword.get(opts, :server_info, %{"name" => "agent_builder", "version" => "0.1.0"})

    instructions = Keyword.get(opts, :instructions)
    raw_tools = Keyword.get(opts, :tools, [])
    raw_resources = Keyword.get(opts, :resources, [])
    raw_prompts = Keyword.get(opts, :prompts, [])

    with {:ok, tools, order} <- compile_tools(raw_tools) do
      resources = Map.new(raw_resources, &{&1.uri, &1})
      prompts = Map.new(raw_prompts, &{&1.name, &1})

      {:ok,
       %__MODULE__{
         server_info: server_info,
         instructions: instructions,
         tools: tools,
         tool_order: order,
         resources: resources,
         prompts: prompts
       }}
    end
  end

  @doc "Constructs a handler or raises on invalid tool schema."
  @spec new!(keyword()) :: t()
  def new!(opts \\ []) do
    case new(opts) do
      {:ok, handler} -> handler
      {:error, reason} -> raise ArgumentError, "invalid MCP handler config: #{inspect(reason)}"
    end
  end

  @doc """
  Handles one decoded JSON-RPC 2.0 message, returning `{response_or_nil, next_state}`.
  Notifications return `{nil, next_state}` per JSON-RPC 2.0.
  """
  @spec handle_message(t(), map()) :: {map() | nil, t()}
  def handle_message(%__MODULE__{} = state, message) when is_map(message) do
    case Protocol.classify(message) do
      :request ->
        handle_request(state, message["id"], message["method"], Map.get(message, "params", %{}))

      :notification ->
        handle_notification(state, message["method"], Map.get(message, "params", %{}))

      _ ->
        id = Map.get(message, "id")
        {Protocol.error(id, Protocol.invalid_request_code(), "Invalid JSON-RPC request"), state}
    end
  end

  defp handle_notification(state, "notifications/initialized", _params) do
    {nil, %{state | initialized: true}}
  end

  defp handle_notification(state, "notifications/cancelled", _params) do
    {nil, state}
  end

  defp handle_notification(state, _method, _params) do
    {nil, state}
  end

  defp handle_request(state, id, "initialize", params) when is_map(params) do
    requested = Map.get(params, "protocolVersion")
    negotiated = Protocol.negotiate_version(requested)
    client_info = Map.get(params, "clientInfo")

    capabilities =
      %{}
      |> maybe_put_cap("tools", map_size(state.tools) > 0, %{"listChanged" => false})
      |> maybe_put_cap("resources", map_size(state.resources) > 0, %{"listChanged" => false})
      |> maybe_put_cap("prompts", map_size(state.prompts) > 0, %{"listChanged" => false})

    result =
      %{
        "protocolVersion" => negotiated,
        "capabilities" => capabilities,
        "serverInfo" => state.server_info
      }
      |> then(fn map ->
        if is_binary(state.instructions),
          do: Map.put(map, "instructions", state.instructions),
          else: map
      end)

    next = %{state | initialized: true, protocol_version: negotiated, client_info: client_info}
    {Protocol.result(id, result), next}
  end

  defp handle_request(state, id, "initialize", _params) do
    {Protocol.error(id, Protocol.invalid_params_code(), "initialize params must be an object"),
     state}
  end

  defp handle_request(state, id, "ping", _params) do
    {Protocol.result(id, %{}), state}
  end

  defp handle_request(%__MODULE__{initialized: false} = state, id, method, _params) do
    {Protocol.error(
       id,
       Protocol.invalid_request_code(),
       "Server not initialized before #{method}"
     ), state}
  end

  defp handle_request(state, id, "tools/list", _params) do
    tools =
      Enum.map(state.tool_order, fn name ->
        tool = Map.fetch!(state.tools, name)

        base = %{
          "name" => tool.name,
          "description" => tool.description,
          "inputSchema" => tool.input_schema
        }

        if is_map(tool.annotations),
          do: Map.put(base, "annotations", tool.annotations),
          else: base
      end)

    {Protocol.result(id, %{"tools" => tools}), state}
  end

  defp handle_request(state, id, "tools/call", %{"name" => name} = params) when is_binary(name) do
    arguments = Map.get(params, "arguments", %{})

    cond do
      not is_map(arguments) ->
        {Protocol.error(id, Protocol.invalid_params_code(), "Tool arguments must be an object"),
         state}

      not Map.has_key?(state.tools, name) ->
        {Protocol.error(id, Protocol.invalid_params_code(), "Unknown tool: #{name}"), state}

      true ->
        tool = Map.fetch!(state.tools, name)

        case Schema.validate(tool.compiled_schema, arguments) do
          :ok ->
            {Protocol.result(id, execute_tool(tool, arguments)), state}

          {:error, errors} ->
            {Protocol.error(
               id,
               Protocol.invalid_params_code(),
               "Tool argument schema validation failed",
               %{"errors" => Enum.map(errors, &format_schema_error/1)}
             ), state}
        end
    end
  end

  defp handle_request(state, id, "tools/call", _params) do
    {Protocol.error(id, Protocol.invalid_params_code(), "tools/call requires string name"), state}
  end

  defp handle_request(state, id, "resources/list", _params) do
    resources =
      state.resources
      |> Map.values()
      |> Enum.sort_by(& &1.uri)
      |> Enum.map(fn r ->
        %{
          "uri" => r.uri,
          "name" => r.name,
          "description" => Map.get(r, :description, ""),
          "mimeType" => Map.get(r, :mime_type, "text/plain")
        }
      end)

    {Protocol.result(id, %{"resources" => resources}), state}
  end

  defp handle_request(state, id, "resources/read", %{"uri" => uri}) when is_binary(uri) do
    case Map.fetch(state.resources, uri) do
      :error ->
        {Protocol.error(id, Protocol.invalid_params_code(), "Unknown resource: #{uri}"), state}

      {:ok, resource} ->
        case safe_call(resource.reader) do
          {:ok, text} when is_binary(text) ->
            redacted = redact_text(text)

            {Protocol.result(id, %{
               "contents" => [
                 %{
                   "uri" => uri,
                   "mimeType" => Map.get(resource, :mime_type, "text/plain"),
                   "text" => redacted
                 }
               ]
             }), state}

          {:error, reason} ->
            {Protocol.error(
               id,
               Protocol.internal_error_code(),
               "Resource read failed: #{reason}"
             ), state}
        end
    end
  end

  defp handle_request(state, id, "resources/read", _params) do
    {Protocol.error(id, Protocol.invalid_params_code(), "resources/read requires string uri"),
     state}
  end

  defp handle_request(state, id, "prompts/list", _params) do
    prompts =
      state.prompts
      |> Map.values()
      |> Enum.sort_by(& &1.name)
      |> Enum.map(fn p ->
        %{
          "name" => p.name,
          "description" => Map.get(p, :description, ""),
          "arguments" => Map.get(p, :arguments, [])
        }
      end)

    {Protocol.result(id, %{"prompts" => prompts}), state}
  end

  defp handle_request(state, id, "prompts/get", %{"name" => name} = params)
       when is_binary(name) do
    args = Map.get(params, "arguments", %{})

    case Map.fetch(state.prompts, name) do
      :error ->
        {Protocol.error(id, Protocol.invalid_params_code(), "Unknown prompt: #{name}"), state}

      {:ok, prompt} ->
        case safe_call(fn -> prompt.renderer.(args) end) do
          {:ok, messages} when is_list(messages) ->
            {Protocol.result(id, %{
               "description" => Map.get(prompt, :description, ""),
               "messages" => messages
             }), state}

          {:error, reason} ->
            {Protocol.error(
               id,
               Protocol.internal_error_code(),
               "Prompt render failed: #{reason}"
             ), state}
        end
    end
  end

  defp handle_request(state, id, "prompts/get", _params) do
    {Protocol.error(id, Protocol.invalid_params_code(), "prompts/get requires string name"),
     state}
  end

  defp handle_request(state, id, method, _params) do
    {Protocol.error(id, Protocol.method_not_found_code(), "Method not found: #{method}"), state}
  end

  defp execute_tool(tool, arguments) do
    case safe_call(fn -> tool.handler.(arguments) end) do
      {:ok, %{"content" => content} = structured} when is_list(content) ->
        Map.put(structured, "content", Enum.map(content, &redact_content_item/1))

      {:ok, text} when is_binary(text) ->
        %{
          "content" => [%{"type" => "text", "text" => redact_text(text)}],
          "isError" => false
        }

      {:ok, term} ->
        encoded = JSON.encode!(term)

        %{
          "content" => [%{"type" => "text", "text" => redact_text(encoded)}],
          "isError" => false
        }

      {:error, reason} ->
        %{
          "content" => [%{"type" => "text", "text" => redact_text("Tool error: #{reason}")}],
          "isError" => true
        }
    end
  end

  defp safe_call(fun) do
    fun.()
  rescue
    e -> {:error, Exception.message(e)}
  catch
    kind, _reason -> {:error, "aborted (#{kind})"}
  end

  defp redact_content_item(%{"type" => "text", "text" => text} = item) when is_binary(text) do
    Map.put(item, "text", redact_text(text))
  end

  defp redact_content_item(item), do: item

  defp redact_text(text) when is_binary(text) do
    Redact.redact_string(text)
  end

  defp compile_tools(raw_tools) do
    Enum.reduce_while(raw_tools, {:ok, %{}, []}, fn tool, {:ok, acc, order} ->
      with %{name: name, description: desc, input_schema: schema, handler: handler} <- tool,
           true <- is_binary(name) and is_binary(desc) and is_map(schema),
           true <- is_function(handler, 1),
           {:ok, compiled} <- Schema.compile(schema) do
        entry = %{
          name: name,
          description: desc,
          input_schema: schema,
          compiled_schema: compiled,
          handler: handler,
          annotations: Map.get(tool, :annotations)
        }

        {:cont, {:ok, Map.put(acc, name, entry), order ++ [name]}}
      else
        {:error, reason} ->
          {:halt, {:error, {:invalid_tool_schema, Map.get(tool, :name), reason}}}

        _ ->
          {:halt, {:error, {:invalid_tool_spec, tool}}}
      end
    end)
  end

  defp maybe_put_cap(caps, key, true, value), do: Map.put(caps, key, value)
  defp maybe_put_cap(caps, _key, false, _value), do: caps

  defp format_schema_error(%{instance_path: path, keyword: kw, message: msg}) do
    %{"path" => path, "keyword" => kw, "message" => msg}
  end

  defp format_schema_error(other), do: %{"message" => inspect(other)}
end
