defmodule AB.Tools.Testing.Script do
  @moduledoc """
  Scripted response server for `AB.Tools.Testing.ScriptedTool`.

  Allows tests and dependent rungs (such as rung 10) to enqueue deterministic
  tool behaviors (`{:ok, value}`, `{:error, reason}`, `{:crash, reason}`,
  `{:raise, message}`, `:exhaust_heap`, `{:sleep, ms}`, or a 3-arity function)
  and inspect every recorded invocation.
  """

  use GenServer

  alias AB.Observe.{Clock, Label}
  alias AB.Tools.Context

  @call_timeout 5_000

  @typedoc "A single scripted behavior for a tool invocation."
  @type step ::
          {:ok, term()}
          | {:error, term()}
          | {:crash, term()}
          | {:raise, String.t()}
          | :exhaust_heap
          | {:sleep, non_neg_integer()}
          | (map(), Context.t(), integer() -> term())

  @typedoc "Recorded invocation details."
  @type call_record :: %{
          tool: String.t(),
          input: map(),
          actor_id: String.t(),
          deadline: integer()
        }

  @doc "Starts a scripted response server with an initial list of `steps`."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) when is_list(opts) do
    {name, opts} = Keyword.pop(opts, :name)
    steps = Keyword.get(opts, :steps, [])
    gen_opts = if name, do: [name: name], else: []
    GenServer.start_link(__MODULE__, steps, gen_opts)
  end

  @doc "Appends a scripted step to the end of the queue."
  @spec enqueue(GenServer.server(), step()) :: :ok
  def enqueue(server, step) do
    GenServer.call(server, {:enqueue, step}, @call_timeout)
  end

  @doc "Returns all recorded invocations in chronological order."
  @spec calls(GenServer.server()) :: [call_record()]
  def calls(server) do
    GenServer.call(server, :calls, @call_timeout)
  end

  @doc "Records an invocation and executes the next scripted step."
  @spec run_next(GenServer.server(), String.t(), map(), Context.t(), integer()) :: term()
  def run_next(server, tool_name, input, %Context{} = context, deadline) do
    record = %{
      tool: tool_name,
      input: input,
      actor_id: context.actor.id,
      deadline: deadline
    }

    case GenServer.call(server, {:pop, record}, @call_timeout) do
      {:ok, step} -> execute_step(step, input, context, deadline)
      :empty -> {:error, :no_scripted_step}
    end
  end

  @impl GenServer
  def init(steps) do
    Label.set(:tools_script)
    {:ok, %{steps: :queue.from_list(steps), calls: []}}
  end

  @impl GenServer
  def handle_call({:enqueue, step}, _from, state) do
    {:reply, :ok, %{state | steps: :queue.in(step, state.steps)}}
  end

  def handle_call(:calls, _from, state) do
    {:reply, Enum.reverse(state.calls), state}
  end

  def handle_call({:pop, record}, _from, state) do
    calls = [record | state.calls]

    case :queue.out(state.steps) do
      {{:value, step}, rest} ->
        {:reply, {:ok, step}, %{state | steps: rest, calls: calls}}

      {:empty, _q} ->
        {:reply, :empty, %{state | calls: calls}}
    end
  end

  defp execute_step({:ok, _val} = ok, _input, _context, _deadline), do: ok
  defp execute_step({:error, _reason} = err, _input, _context, _deadline), do: err
  defp execute_step({:crash, reason}, _input, _context, _deadline), do: exit(reason)
  defp execute_step({:raise, msg}, _input, _context, _deadline), do: raise(msg)

  defp execute_step(:exhaust_heap, _input, _context, _deadline) do
    # Allocate a large list to trigger max_heap_size kill.
    Enum.to_list(1..10_000_000)
  end

  defp execute_step({:sleep, ms}, _input, %Context{clock: clock}, _deadline) do
    Clock.sleep(clock, ms)
    {:ok, "slept"}
  end

  defp execute_step(fun, input, context, deadline) when is_function(fun, 3) do
    fun.(input, context, deadline)
  end
end

defmodule AB.Tools.Testing.ScriptedTool do
  @moduledoc """
  Scripted mock implementation of `AB.Tools.Tool` for tests and downstream
  rungs.

  Can be used directly as a registered tool (named `"scripted"`, effect class
  `:write`) or customized via `use AB.Tools.Testing.ScriptedTool, ...` to define
  tools with custom names, effect classes, schemas, and `path_fields`.

  Execution delegates to `context.metadata[:script]`, which may be either an
  `AB.Tools.Testing.Script` server or a 3-arity function
  `(input, context, deadline) -> result`.
  """

  @behaviour AB.Tools.Tool

  alias AB.Tools.Context
  alias AB.Tools.Testing.Script

  @default_schema %{
    "type" => "object",
    "properties" => %{
      "path" => %{"type" => "string"},
      "payload" => %{"type" => "string"},
      "data" => %{"type" => "object"}
    },
    "additionalProperties" => true
  }

  defmacro __using__(opts) do
    quote bind_quoted: [opts: opts] do
      @behaviour AB.Tools.Tool

      @tool_name Keyword.fetch!(opts, :name)
      @tool_description Keyword.get(opts, :description, "Scripted test tool")
      @tool_effect_class Keyword.get(opts, :effect_class, :read)
      @tool_input_schema Keyword.get(
                           opts,
                           :input_schema,
                           AB.Tools.Testing.ScriptedTool.default_schema()
                         )
      @tool_output_shape Keyword.get(opts, :output_shape, nil)
      @tool_path_fields Keyword.get(opts, :path_fields, [])
      @tool_untrusted Keyword.get(opts, :untrusted_output?, true)

      @impl AB.Tools.Tool
      def name, do: @tool_name

      @impl AB.Tools.Tool
      def description, do: @tool_description

      @impl AB.Tools.Tool
      def input_schema, do: @tool_input_schema

      @impl AB.Tools.Tool
      def output_shape, do: @tool_output_shape

      @impl AB.Tools.Tool
      def effect_class, do: @tool_effect_class

      @impl AB.Tools.Tool
      def path_fields, do: @tool_path_fields

      @impl AB.Tools.Tool
      def untrusted_output?, do: @tool_untrusted

      @impl AB.Tools.Tool
      def call(input, context, deadline) do
        AB.Tools.Testing.ScriptedTool.invoke(@tool_name, input, context, deadline)
      end
    end
  end

  @doc "Returns the default permissive object schema used by `ScriptedTool`."
  @spec default_schema() :: map()
  def default_schema, do: @default_schema

  @impl AB.Tools.Tool
  def name, do: "scripted"

  @impl AB.Tools.Tool
  def description, do: "Scripted test tool"

  @impl AB.Tools.Tool
  def input_schema, do: @default_schema

  @impl AB.Tools.Tool
  def output_shape, do: nil

  @impl AB.Tools.Tool
  def effect_class, do: :write

  @impl AB.Tools.Tool
  def path_fields, do: ["path"]

  @impl AB.Tools.Tool
  def untrusted_output?, do: true

  @impl AB.Tools.Tool
  def call(input, context, deadline) do
    invoke(name(), input, context, deadline)
  end

  @doc false
  @spec invoke(String.t(), map(), Context.t(), integer()) :: term()
  def invoke(tool_name, input, %Context{metadata: metadata} = context, deadline) do
    case Map.get(metadata, :script) do
      fun when is_function(fun, 3) ->
        fun.(input, context, deadline)

      nil ->
        {:ok, %{"tool" => tool_name, "input" => input}}

      server ->
        Script.run_next(server, tool_name, input, context, deadline)
    end
  end
end
