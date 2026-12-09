defmodule AB.Harness do
  @moduledoc """
  Worker-engine plugin harness for `agent_builder`.

  Provides a single contract for running work briefs through the built-in native
  agent engine (`AB.Harness.Plugins.Native`) or optional external CLI harnesses
  (`ClaudeCode`, `Codex`, `Agy`). The core works with zero external harnesses
  installed (Decision D5).

  Every run executes inside its own temporary supervised `:gen_statem` process
  (`AB.Harness.Runner`) with bounded heap, monotonic deadlines, and schema-valid
  results validated against `AB.Data.Contracts` (`:plugin_result`).
  """

  alias AB.Harness.{Brief, Plugin, Result, Runner}
  alias AB.Harness.Plugins.{Agy, ClaudeCode, Codex, FreeHand, Native, OpenCode, Pi}

  @builtin_plugins [Native, ClaudeCode, Codex, Agy, OpenCode, Pi, FreeHand]

  @doc "Returns the built-in plugin modules."
  @spec plugins() :: [module()]
  def plugins, do: @builtin_plugins

  @doc "Resolves a plugin ID string, atom, or module to its plugin module."
  @spec resolve_plugin(String.t() | atom() | module()) ::
          {:ok, module()} | {:error, :unknown_plugin}
  def resolve_plugin("native"), do: {:ok, Native}
  def resolve_plugin(:native), do: {:ok, Native}
  def resolve_plugin("claude_code"), do: {:ok, ClaudeCode}
  def resolve_plugin(:claude_code), do: {:ok, ClaudeCode}
  def resolve_plugin("codex"), do: {:ok, Codex}
  def resolve_plugin(:codex), do: {:ok, Codex}
  def resolve_plugin("agy"), do: {:ok, Agy}
  def resolve_plugin(:agy), do: {:ok, Agy}
  def resolve_plugin("opencode"), do: {:ok, OpenCode}
  def resolve_plugin(:opencode), do: {:ok, OpenCode}
  def resolve_plugin("pi"), do: {:ok, Pi}
  def resolve_plugin(:pi), do: {:ok, Pi}
  def resolve_plugin("ms_freehand"), do: {:ok, FreeHand}
  def resolve_plugin(:ms_freehand), do: {:ok, FreeHand}

  def resolve_plugin(mod) when is_atom(mod) do
    if Code.ensure_loaded?(mod) and function_exported?(mod, :id, 0) and
         function_exported?(mod, :execute, 2) do
      {:ok, mod}
    else
      {:error, :unknown_plugin}
    end
  end

  def resolve_plugin(_other), do: {:error, :unknown_plugin}

  @doc "Discovers one plugin and checks its version/capabilities."
  @spec discover(String.t() | atom() | module(), keyword()) ::
          {:ok, Plugin.Info.t()} | {:error, term()}
  def discover(plugin_ref, opts \\ []) when is_list(opts) do
    with {:ok, mod} <- resolve_plugin(plugin_ref) do
      mod.discover(opts)
    end
  end

  @doc "Discovers all built-in plugins and returns their info structs."
  @spec discover_all(keyword()) :: [Plugin.Info.t()]
  def discover_all(opts \\ []) when is_list(opts) do
    per_plugin = Keyword.get(opts, :plugins, %{})

    Enum.map(@builtin_plugins, fn mod ->
      plugin_opts = Map.get(per_plugin, mod.id(), Keyword.drop(opts, [:plugins]))
      {:ok, info} = mod.discover(plugin_opts)
      info
    end)
  end

  @doc """
  Starts a supervised harness run asynchronously and returns `{:ok, run_id, pid}`.
  """
  @spec start(String.t() | atom() | module(), Brief.t() | keyword() | map(), keyword()) ::
          {:ok, String.t(), pid()} | {:error, term()}
  def start(plugin_ref, brief_or_attrs, opts \\ []) when is_list(opts) do
    with {:ok, mod} <- resolve_plugin(plugin_ref),
         {:ok, brief} <- coerce_brief(brief_or_attrs),
         {:ok, pid} <-
           DynamicSupervisor.start_child(AB.Harness.Runs, {Runner, {mod, brief, opts}}) do
      {:ok, brief.id, pid}
    else
      {:error, :max_children} -> {:error, :overloaded}
      {:error, {:already_started, _}} -> {:error, :duplicate_run_id}
      {:error, _} = err -> err
    end
  end

  @doc "Starts a supervised harness run and awaits its schema-valid terminal result."
  @spec run(String.t() | atom() | module(), Brief.t() | keyword() | map(), keyword()) ::
          {:ok, Result.t()} | {:error, term()}
  def run(plugin_ref, brief_or_attrs, opts \\ []) when is_list(opts) do
    with {:ok, brief} <- coerce_brief(brief_or_attrs),
         {:ok, run_id, pid} <- start(plugin_ref, brief, Keyword.put(opts, :notify, self())) do
      mon = Process.monitor(pid)
      timeout_ms = brief.timeout_ms + 5_000

      receive do
        {:ab_harness_result, ^run_id, outcome} ->
          Process.demonitor(mon, [:flush])
          outcome

        {:DOWN, ^mon, :process, ^pid, reason} ->
          receive do
            {:ab_harness_result, ^run_id, outcome} -> outcome
          after
            50 -> {:error, {:runner_exited, reason}}
          end
      after
        timeout_ms ->
          Process.demonitor(mon, [:flush])
          _ = cancel(run_id)
          {:error, :timeout}
      end
    end
  end

  @doc "Returns live status for a running harness process."
  @spec status(String.t()) :: {:ok, map()} | {:error, :not_running | :busy}
  def status(run_id) when is_binary(run_id) do
    call_runner(run_id, :status, 1_000)
  end

  @doc "Cancels a running harness process."
  @spec cancel(String.t()) :: :ok | {:error, :not_running | :busy}
  def cancel(run_id) when is_binary(run_id) do
    call_runner(run_id, :cancel, 2_000)
  end

  @doc "Awaits the terminal `AB.Harness.Result.t()` of a running harness process."
  @spec await(String.t(), pos_integer()) :: {:ok, Result.t()} | {:error, term()}
  def await(run_id, timeout_ms \\ 30_000)
      when is_binary(run_id) and is_integer(timeout_ms) and timeout_ms > 0 do
    call_runner(run_id, :await, timeout_ms)
  end

  defp coerce_brief(%Brief{} = brief), do: {:ok, brief}
  defp coerce_brief(attrs), do: Brief.new(attrs)

  defp call_runner(run_id, msg, timeout_ms) do
    :gen_statem.call(Runner.via(run_id), msg, timeout_ms)
  catch
    :exit, {:timeout, _} -> {:error, :busy}
    :exit, _reason -> {:error, :not_running}
  end
end
