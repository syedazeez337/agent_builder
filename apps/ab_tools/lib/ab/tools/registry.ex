defmodule AB.Tools.Registry do
  @moduledoc """
  Bounded registry of tools validated and compiled through `ab_data`.

  Stores registered `AB.Tools.Tool.Entry` structs in an ETS table with
  `read_concurrency: true` so concurrent lookups and model schema listings do
  not serialize through the GenServer. Duplicate tool names and registrations
  past `:max_tools` are rejected with tagged errors.
  """

  use GenServer

  alias AB.Data.Contracts
  alias AB.Observe.{Label, Telemetry}
  alias AB.Tools.Policy
  alias AB.Tools.Policy.Actor
  alias AB.Tools.Tool
  alias AB.Tools.Tool.Entry

  @default_max_tools 128
  @call_timeout 5_000
  @max_heap_words 4_000_000

  @typedoc "Registry server reference (registered name or pid)."
  @type server :: GenServer.server()

  @typedoc "Start options for `start_link/1`."
  @type option :: {:name, GenServer.name()} | {:max_tools, pos_integer()}

  @typedoc "Errors returned by `register/2`."
  @type register_error ::
          :duplicate_tool
          | :registry_full
          | :timeout
          | :unavailable
          | {:invalid_tool, term()}
          | {:invalid_schema, term()}

  @doc "Starts a tool registry."
  @spec start_link([option()]) :: GenServer.on_start()
  def start_link(opts \\ []) when is_list(opts) do
    {name, opts} = Keyword.pop(opts, :name)
    max_tools = Keyword.get(opts, :max_tools, @default_max_tools)

    if not is_integer(max_tools) or max_tools < 1 do
      raise ArgumentError, "invalid :max_tools option: #{inspect(max_tools)}"
    end

    gen_opts =
      [spawn_opt: [max_heap_size: %{size: @max_heap_words, kill: true, error_logger: false}]] ++
        if(name, do: [name: name], else: [])

    GenServer.start_link(__MODULE__, {name, max_tools}, gen_opts)
  end

  @doc """
  Validates, compiles, and registers a module implementing `AB.Tools.Tool`.

  Schema validation and compilation run in the caller so the registry GenServer
  never blocks on compilation work.
  """
  @spec register(server(), module()) :: :ok | {:error, register_error()}
  def register(registry \\ __MODULE__, module) do
    result =
      with {:ok, entry} <- build_entry(module) do
        call(registry, {:register, entry})
      end

    tool_name =
      case result do
        :ok -> module.name()
        {:error, _reason} -> nil
      end

    Telemetry.execute(
      [:ab, :tools, :registry, :register],
      %{count: 1},
      %{tool: tool_name, outcome: if(result == :ok, do: :ok, else: :error)}
    )

    result
  end

  @doc "Removes a tool by name from the registry."
  @spec unregister(server(), String.t()) :: :ok | {:error, :not_found | :timeout | :unavailable}
  def unregister(registry \\ __MODULE__, name) when is_binary(name) do
    call(registry, {:unregister, name})
  end

  @doc "Looks up a registered tool entry by name."
  @spec fetch(server(), String.t()) ::
          {:ok, Entry.t()} | {:error, :not_found | :timeout | :unavailable}
  def fetch(registry \\ __MODULE__, name) when is_binary(name) do
    if is_atom(registry) do
      try do
        case :ets.lookup(registry, name) do
          [{^name, entry}] -> {:ok, entry}
          [] -> {:error, :not_found}
        end
      rescue
        ArgumentError -> {:error, :unavailable}
      end
    else
      call(registry, {:fetch, name})
    end
  end

  @doc "Returns all registered tool entries sorted by name."
  @spec list(server()) :: [Entry.t()]
  def list(registry \\ __MODULE__) do
    entries =
      if is_atom(registry) do
        try do
          registry
          |> :ets.tab2list()
          |> Enum.map(&elem(&1, 1))
        rescue
          ArgumentError -> []
        end
      else
        case call(registry, :list) do
          {:ok, list} -> list
          {:error, _reason} -> []
        end
      end

    Enum.sort_by(entries, & &1.name)
  end

  @doc """
  Lists registered tools formatted as JSON-ready schema definitions for a model.

  When an `AB.Tools.Policy.Actor` is provided, only tools permitted by that
  actor's role are returned.
  """
  @spec list_for_model(server(), Actor.t() | nil) :: [%{String.t() => term()}]
  def list_for_model(registry \\ __MODULE__, actor \\ nil) do
    registry
    |> list()
    |> maybe_filter_actor(actor)
    |> Enum.map(&entry_to_model_spec/1)
  end

  @doc "Returns the number of currently registered tools."
  @spec count(server()) :: non_neg_integer()
  def count(registry \\ __MODULE__) do
    if is_atom(registry) do
      try do
        case :ets.info(registry, :size) do
          size when is_integer(size) -> size
          _other -> 0
        end
      rescue
        ArgumentError -> 0
      end
    else
      case call(registry, :count) do
        {:ok, n} -> n
        {:error, _reason} -> 0
      end
    end
  end

  @impl GenServer
  def init({name, max_tools}) do
    label_id = if is_atom(name), do: name, else: nil
    Label.set(:tools_registry, label_id)

    table =
      if is_atom(name) and not is_nil(name) do
        :ets.new(name, [:set, :protected, :named_table, read_concurrency: true])
      else
        :ets.new(__MODULE__, [:set, :protected, read_concurrency: true])
      end

    {:ok, %{table: table, max_tools: max_tools}}
  end

  @impl GenServer
  def handle_call({:register, %Entry{name: name} = entry}, _from, state) do
    cond do
      :ets.member(state.table, name) ->
        {:reply, {:error, :duplicate_tool}, state}

      :ets.info(state.table, :size) >= state.max_tools ->
        {:reply, {:error, :registry_full}, state}

      true ->
        :ets.insert(state.table, {name, entry})
        {:reply, :ok, state}
    end
  end

  def handle_call({:unregister, name}, _from, state) do
    if :ets.member(state.table, name) do
      :ets.delete(state.table, name)
      {:reply, :ok, state}
    else
      {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call({:fetch, name}, _from, state) do
    reply =
      case :ets.lookup(state.table, name) do
        [{^name, entry}] -> {:ok, entry}
        [] -> {:error, :not_found}
      end

    {:reply, reply, state}
  end

  def handle_call(:list, _from, state) do
    entries = state.table |> :ets.tab2list() |> Enum.map(&elem(&1, 1))
    {:reply, {:ok, entries}, state}
  end

  def handle_call(:count, _from, state) do
    {:reply, {:ok, :ets.info(state.table, :size)}, state}
  end

  defp build_entry(module) do
    with {:ok, def_map} <- Tool.definition(module),
         {:ok, compiled} <- compile_definition(def_map) do
      {:ok,
       %Entry{
         name: def_map["name"],
         description: def_map["description"],
         module: module,
         effect_class: module.effect_class(),
         input_schema: compiled.input_schema,
         raw_input_schema: def_map["input_schema"],
         output_schema: compiled.output_schema,
         raw_output_shape: Map.get(def_map, "output_schema"),
         path_fields: Tool.path_fields(module),
         untrusted_output?: Tool.untrusted_output?(module)
       }}
    end
  end

  defp compile_definition(def_map) do
    case Contracts.compile_tool_definition(def_map) do
      {:ok, compiled} -> {:ok, compiled}
      {:error, reason} -> {:error, {:invalid_schema, reason}}
    end
  end

  defp maybe_filter_actor(entries, nil), do: entries

  defp maybe_filter_actor(entries, %Actor{} = actor) do
    Enum.filter(entries, &Policy.tool_allowed?(actor, &1))
  end

  defp entry_to_model_spec(%Entry{} = entry) do
    base = %{
      "name" => entry.name,
      "description" => entry.description,
      "input_schema" => entry.raw_input_schema,
      "effect_class" => Atom.to_string(entry.effect_class)
    }

    if is_nil(entry.raw_output_shape) do
      base
    else
      Map.put(base, "output_schema", entry.raw_output_shape)
    end
  end

  defp call(server, message) do
    GenServer.call(server, message, @call_timeout)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _reason -> {:error, :unavailable}
  end
end
