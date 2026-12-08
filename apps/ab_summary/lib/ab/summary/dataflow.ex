defmodule AB.Summary.Dataflow do
  @moduledoc """
  Dataflow summarizer for Rung 25.

  Summarizes each callable component as soon as all of its callees have been
  summarized. Strongly connected components (mutual recursion) are collapsed
  via `AB.Index.sccs/1` and scheduled in bounded parallel waves under
  `AB.Summary.TaskSupervisor`.
  """

  alias AB.Index
  alias AB.Index.Component

  @default_concurrency 4
  @default_timeout_ms 15_000

  @type summarizer ::
          (Component.t(), %{String.t() => String.t()} -> {:ok, String.t()} | {:error, term()})

  @type result :: %{
          summaries: %{String.t() => String.t()},
          order: [[String.t()]],
          errors: %{String.t() => term()}
        }

  @doc """
  Runs bottom-up dataflow summarization over all callable components in `index`.

  ## Options
  * `:summarizer` - 2-arity callback `(component, callee_summaries) -> {:ok, summary} | {:error, reason}`.
    Defaults to a deterministic local extractor (uses `@doc` / signature / callee summaries).
  * `:max_concurrency` - bounded parallel tasks per ready wave (default `4`).
  * `:timeout_ms` - explicit per-component timeout (default `15_000`).
  """
  @spec summarize(Index.t(), keyword()) :: {:ok, result()}
  def summarize(%Index{} = index, opts \\ []) when is_list(opts) do
    started = System.monotonic_time()
    summarizer = Keyword.get(opts, :summarizer, &default_summarizer/2)
    max_concurrency = Keyword.get(opts, :max_concurrency, @default_concurrency)
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)

    # Index.sccs/1 is already in callees-first topological order.
    sccs = Index.sccs(index)
    waves = partition_ready_waves(sccs, index)

    {summaries, errors} =
      Enum.reduce(waves, {%{}, %{}}, fn wave_sccs, {sum_acc, err_acc} ->
        items = Enum.flat_map(wave_sccs, & &1)

        AB.Summary.TaskSupervisor
        |> Task.Supervisor.async_stream_nolink(
          items,
          fn id ->
            case Index.get_component(index, id) do
              {:ok, comp} ->
                callee_ids = Index.callees(index, id)
                callee_map = Map.take(sum_acc, callee_ids)
                {id, safe_summarize(summarizer, comp, callee_map)}

              :error ->
                {id, {:error, :not_found}}
            end
          end,
          max_concurrency: max_concurrency,
          timeout: timeout_ms,
          on_timeout: :kill_task,
          ordered: false
        )
        |> Enum.reduce({sum_acc, err_acc}, fn
          {:ok, {id, {:ok, text}}}, {s, e} when is_binary(text) ->
            {Map.put(s, id, text), e}

          {:ok, {id, {:error, reason}}}, {s, e} ->
            {s, Map.put(e, id, reason)}

          {:exit, reason}, {s, e} ->
            {s, Map.put(e, "__task_exit__", reason)}
        end)
      end)

    :telemetry.execute(
      [:ab, :summary, :dataflow],
      %{
        duration: System.monotonic_time() - started,
        summarized: map_size(summaries),
        errors: map_size(errors)
      },
      %{rung: 25}
    )

    {:ok, %{summaries: summaries, order: sccs, errors: errors}}
  end

  @doc "Default deterministic summarizer used when no external model provider is configured."
  @spec default_summarizer(Component.t(), %{String.t() => String.t()}) :: {:ok, String.t()}
  def default_summarizer(%Component{} = comp, callee_summaries) do
    base =
      cond do
        is_binary(comp.doc) and String.trim(comp.doc) != "" ->
          comp.doc |> String.split(["\r\n", "\n"]) |> List.first() |> String.trim()

        is_binary(comp.signature) and comp.signature != "" ->
          comp.signature

        true ->
          comp.id
      end

    callees = Map.keys(callee_summaries) |> Enum.sort()

    summary =
      if callees == [] do
        base
      else
        "#{base} (calls: #{Enum.join(callees, ", ")})"
      end

    {:ok, summary}
  end

  defp safe_summarize(fun, comp, callee_map) do
    fun.(comp, callee_map)
  rescue
    e -> {:error, {:exception, Exception.message(e)}}
  end

  # Groups SCCs into dependency levels so every SCC in wave k only depends on waves < k.
  defp partition_ready_waves([], _index), do: []

  defp partition_ready_waves(sccs, index) do
    scc_index =
      sccs
      |> Enum.with_index()
      |> Enum.flat_map(fn {members, idx} -> Enum.map(members, &{&1, idx}) end)
      |> Map.new()

    levels =
      sccs
      |> Enum.with_index()
      |> Enum.reduce(%{}, fn {members, idx}, acc ->
        dep_level =
          members
          |> Enum.flat_map(&Index.callees(index, &1))
          |> Enum.map(&Map.get(scc_index, &1))
          |> Enum.reject(&(&1 == nil or &1 == idx))
          |> Enum.map(&Map.get(acc, &1, 0))
          |> Enum.max(fn -> -1 end)

        Map.put(acc, idx, dep_level + 1)
      end)

    sccs
    |> Enum.with_index()
    |> Enum.group_by(fn {_members, idx} -> Map.fetch!(levels, idx) end, &elem(&1, 0))
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end
end
