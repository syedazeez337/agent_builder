defmodule AB.Web.Explorer.Walkthrough do
  @moduledoc """
  Deterministic linear walkthrough generator and interactive step-through
  call-trace builder for the Code Explorer (#127).

  Every code snippet is mechanically sliced from disk via `AB.Source` using
  the component's exact `start_line..end_line` range so snippets cannot drift
  or be hallucinated.
  """

  alias AB.Index
  alias AB.Index.Component
  alias AB.Source
  alias AB.Web.Explorer.Workspace

  @type step :: %{
          index: pos_integer(),
          component: Component.t(),
          summary: String.t(),
          callees: [String.t()],
          callers: [String.t()],
          rendered_lines: [%{number: pos_integer(), tag: String.t(), html: String.t()}],
          raw_snippet: String.t()
        }

  @type t :: %{
          title: String.t(),
          steps: [step()],
          trace: [%{step: pos_integer(), from: String.t(), to: String.t(), path: String.t()}]
        }

  @doc """
  Generates a deterministic linear walkthrough for `repo` (optionally scoped
  by `:path` or `:focus` entrypoint).
  """
  @spec generate(Workspace.repo_entry(), keyword()) :: t()
  def generate(%{index: index} = repo, opts \\ []) do
    focus = Keyword.get(opts, :focus)
    limit = Keyword.get(opts, :limit, 25)

    ordered_ids = order_components(index, focus, limit)
    doc_cache = %{}

    {steps, _cache} =
      ordered_ids
      |> Enum.with_index(1)
      |> Enum.map_reduce(doc_cache, fn {id, idx}, cache ->
        {:ok, comp} = Index.get_component(index, id)
        {rendered, raw, next_cache} = slice_component_source(repo, comp, cache)
        callees = Index.callees(index, id)
        callers = Index.callers(index, id)

        step = %{
          index: idx,
          component: comp,
          summary: build_summary(comp, callees),
          callees: callees,
          callers: callers,
          rendered_lines: rendered,
          raw_snippet: raw
        }

        {step, next_cache}
      end)

    entry_id = focus || List.first(ordered_ids)
    trace = build_trace(index, entry_id, 30)

    %{
      title:
        if(focus, do: "Linear Walkthrough: #{focus}", else: "Linear Walkthrough: #{repo.name}"),
      steps: steps,
      trace: trace
    }
  end

  @doc "Exports a generated walkthrough to Markdown with fenced code blocks."
  @spec to_markdown(t()) :: String.t()
  def to_markdown(%{title: title, steps: steps}) do
    sections =
      Enum.map(steps, fn step ->
        lang = Atom.to_string(step.component.language)

        """
        ## #{step.index}. #{step.component.id}

        File: `#{step.component.path}:#{step.component.start_line}-#{step.component.end_line}`

        #{step.summary}

        ```#{lang}
        #{step.raw_snippet}
        ```
        """
      end)

    Enum.join(["# #{title}\n" | sections], "\n")
  end

  defp order_components(index, focus, limit) when is_binary(focus) and focus != "" do
    reachable = bfs_callees(index, [focus], MapSet.new([focus]), [focus], limit)
    Enum.filter(reachable, &match?({:ok, _}, Index.get_component(index, &1)))
  end

  defp order_components(index, _focus, limit) do
    # Reverse of callees-first SCCs gives top-down reading order (entrypoints first).
    index
    |> Index.sccs()
    |> Enum.reverse()
    |> List.flatten()
    |> Enum.filter(&match?({:ok, _}, Index.get_component(index, &1)))
    |> Enum.take(limit)
  end

  defp bfs_callees(_index, [], _visited, order, _limit), do: Enum.reverse(order)

  defp bfs_callees(_index, _queue, _visited, order, limit) when length(order) >= limit,
    do: Enum.reverse(order)

  defp bfs_callees(index, [curr | rest], visited, order, limit) do
    next_callees =
      index
      |> Index.callees(curr)
      |> Enum.reject(&MapSet.member?(visited, &1))

    {next_visited, next_order, added} =
      Enum.reduce(next_callees, {visited, order, []}, fn id, {v, o, a} ->
        if length(o) < limit do
          {MapSet.put(v, id), [id | o], a ++ [id]}
        else
          {v, o, a}
        end
      end)

    bfs_callees(index, rest ++ added, next_visited, next_order, limit)
  end

  defp build_trace(_index, nil, _limit), do: []

  defp build_trace(index, entry_id, limit) do
    do_trace([entry_id], MapSet.new([entry_id]), index, [], limit)
    |> Enum.reverse()
    |> Enum.with_index(1)
    |> Enum.map(fn {{from, to, path}, step} ->
      %{step: step, from: from, to: to, path: path}
    end)
  end

  defp do_trace([], _visited, _index, acc, _limit), do: acc
  defp do_trace(_queue, _visited, _index, acc, limit) when length(acc) >= limit, do: acc

  defp do_trace([curr | rest], visited, index, acc, limit) do
    callees = Index.callees(index, curr)

    {next_v, next_acc, next_q} =
      Enum.reduce(callees, {visited, acc, []}, fn callee, {v, a, q} ->
        if length(a) >= limit do
          {v, a, q}
        else
          path =
            case Index.get_component(index, callee) do
              {:ok, c} -> "#{c.path}:#{c.start_line}"
              :error -> ""
            end

          edge = {curr, callee, path}

          if MapSet.member?(v, callee) do
            {v, [edge | a], q}
          else
            {MapSet.put(v, callee), [edge | a], q ++ [callee]}
          end
        end
      end)

    do_trace(rest ++ next_q, next_v, index, next_acc, limit)
  end

  defp slice_component_source(repo, %Component{} = comp, cache) do
    {doc, next_cache} =
      case Map.fetch(cache, comp.path) do
        {:ok, cached} ->
          {cached, cache}

        :error ->
          case Workspace.open_document(repo, comp.path, viewport: :all, compute_folds: false) do
            {:ok, d} -> {d, Map.put(cache, comp.path, d)}
            {:error, _} -> {nil, Map.put(cache, comp.path, nil)}
          end
      end

    case doc do
      nil ->
        {[], comp.source_text || "", next_cache}

      d ->
        rendered = Source.render_range(d, comp.start_line, comp.end_line)

        raw =
          d.lines
          |> Enum.slice((max(comp.start_line, 1) - 1)..(max(comp.end_line, comp.start_line) - 1))
          |> Enum.map(& &1.text)
          |> Enum.join("\n")

        {rendered, raw, next_cache}
    end
  end

  defp build_summary(%Component{} = comp, callees) do
    lead =
      cond do
        is_binary(comp.doc) and String.trim(comp.doc) != "" ->
          comp.doc |> String.split(["\r\n", "\n"]) |> List.first() |> String.trim()

        is_binary(comp.signature) and comp.signature != "" ->
          comp.signature

        true ->
          comp.id
      end

    if callees == [] do
      lead
    else
      "#{lead} Calls: #{Enum.join(callees, ", ")}."
    end
  end
end
