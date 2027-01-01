defmodule AB.Tools.Native.Inspect do
  @moduledoc """
  Native `inspect` tool backed by `AB.Index.Handle` ETS generation handles (#165).

  Provides fast (<5 ms, zero OS spawns) structural code navigation inside the
  authorized worktree:

    * `"definitions"` - symbol definitions by exact ID or short name
    * `"references"` - direct call-graph references, callers, and callees
    * `"outline"` - file symbol outline (with fallback to `AB.Tools.Native.Outline`
      for non-BEAM files)
    * `"search"` - BM25 full-text symbol search across the indexed repository
  """

  @behaviour AB.Tools.Tool

  alias AB.Index.{Handle, Store}
  alias AB.Tools.Context
  alias AB.Tools.Native.{Outline, PathGuard}

  @default_limit 20
  @max_limit 100

  @doc "Returns the registered tool name (`\"inspect\"`)."
  @spec name() :: String.t()
  @impl AB.Tools.Tool
  def name, do: "inspect"

  @doc "Returns the model-facing description of `inspect`."
  @spec description() :: String.t()
  @impl AB.Tools.Tool
  def description do
    "Inspect repository symbols, definitions, references, call-graph neighbors, file outlines, " <>
      "and BM25 code search directly from the in-memory ETS code index (zero OS spawns)."
  end

  @doc "Returns the Draft 2020-12 input JSON Schema for `inspect`."
  @spec input_schema() :: AB.Data.Schema.raw_schema()
  @impl AB.Tools.Tool
  def input_schema do
    %{
      "type" => "object",
      "required" => ["mode"],
      "additionalProperties" => false,
      "properties" => %{
        "mode" => %{
          "type" => "string",
          "enum" => ["definitions", "references", "outline", "search"]
        },
        "symbol" => %{"type" => "string", "minLength" => 1, "maxLength" => 256},
        "query" => %{"type" => "string", "minLength" => 1, "maxLength" => 512},
        "path" => %{"type" => "string", "minLength" => 1, "maxLength" => 512},
        "limit" => %{"type" => "integer", "minimum" => 1, "maximum" => @max_limit}
      }
    }
  end

  @doc "Returns `:read` effect class."
  @spec effect_class() :: :read
  @impl AB.Tools.Tool
  def effect_class, do: :read

  @doc "Declares `\"path\"` as a path field enforced by `AB.Tools.Policy`."
  @spec path_fields() :: [String.t()]
  @impl AB.Tools.Tool
  def path_fields, do: ["path"]

  @doc "Repository contents are untrusted external data."
  @spec untrusted_output?() :: true
  @impl AB.Tools.Tool
  def untrusted_output?, do: true

  @doc "Queries `AB.Index` via its ETS generation handle."
  @spec call(map(), Context.t(), AB.Tools.Tool.deadline_ms()) :: AB.Tools.Tool.call_result()
  @impl AB.Tools.Tool
  def call(%{"mode" => mode} = input, %Context{} = context, deadline) do
    limit = Map.get(input, "limit", @default_limit)

    with {:ok, handle} <- Store.ensure_handle(context.worktree) do
      case mode do
        "definitions" ->
          symbol = Map.get(input, "symbol") || Map.get(input, "query") || ""

          if symbol == "" do
            {:error, :missing_symbol}
          else
            defs =
              handle
              |> Handle.definitions(symbol)
              |> Enum.take(limit)
              |> Enum.map(&format_component/1)

            {:ok,
             %{
               "mode" => "definitions",
               "generation" => handle.generation,
               "symbol" => symbol,
               "count" => length(defs),
               "results" => defs
             }}
          end

        "references" ->
          symbol = Map.get(input, "symbol") || Map.get(input, "query") || ""

          if symbol == "" do
            {:error, :missing_symbol}
          else
            # Resolve short names to canonical IDs when possible.
            ids =
              case Handle.definitions(handle, symbol) do
                [] -> [symbol]
                comps -> Enum.map(comps, & &1.id)
              end

            refs =
              ids
              |> Enum.flat_map(&Handle.references(handle, &1))
              |> Enum.uniq()
              |> Enum.take(limit)
              |> Enum.map(fn r ->
                %{
                  "from" => r.from,
                  "path" => r.path,
                  "line" => r.line,
                  "kind" => to_string(r.kind)
                }
              end)

            callers = ids |> Enum.flat_map(&Handle.callers(handle, &1)) |> Enum.uniq()
            callees = ids |> Enum.flat_map(&Handle.callees(handle, &1)) |> Enum.uniq()

            {:ok,
             %{
               "mode" => "references",
               "generation" => handle.generation,
               "symbol" => symbol,
               "callers" => Enum.take(callers, limit),
               "callees" => Enum.take(callees, limit),
               "count" => length(refs),
               "results" => refs
             }}
          end

        "outline" ->
          raw_path = Map.get(input, "path")

          if not is_binary(raw_path) or raw_path == "" do
            {:error, :missing_path}
          else
            resolved_path =
              if Path.type(raw_path) == :absolute,
                do: raw_path,
                else: Path.join(context.worktree, raw_path)

            with {:ok, canonical, _stat} <- PathGuard.verify_existing_file(resolved_path, context) do
              rel = relative_path(handle.root, canonical)
              indexed = Handle.file_outline(handle, rel)

              if indexed != [] do
                {:ok,
                 %{
                   "mode" => "outline",
                   "generation" => handle.generation,
                   "path" => rel,
                   "count" => length(indexed),
                   "results" => Enum.map(indexed, &format_component/1)
                 }}
              else
                # Fallback to lightweight regex outline for non-BEAM languages.
                Outline.call(%{"path" => resolved_path}, context, deadline)
              end
            end
          end

        "search" ->
          query = Map.get(input, "query") || Map.get(input, "symbol") || ""

          if query == "" do
            {:error, :missing_query}
          else
            path_filter = Map.get(input, "path")

            hits =
              handle
              |> Handle.search(query, limit: limit, path: path_filter)
              |> Enum.map(fn %{component: comp, score: score} ->
                comp
                |> format_component()
                |> Map.put("score", Float.round(score * 1.0, 4))
              end)

            {:ok,
             %{
               "mode" => "search",
               "generation" => handle.generation,
               "query" => query,
               "count" => length(hits),
               "results" => hits
             }}
          end
      end
    end
  end

  defp format_component(comp) do
    %{
      "id" => comp.id,
      "name" => comp.name,
      "kind" => to_string(comp.kind),
      "path" => comp.path,
      "start_line" => comp.start_line,
      "end_line" => comp.end_line,
      "signature" => comp.signature
    }
  end

  defp relative_path(root, canonical) do
    norm_root = String.replace(root, "\\", "/") |> String.trim_trailing("/")
    norm_path = String.replace(canonical, "\\", "/")
    prefix = norm_root <> "/"

    if String.starts_with?(String.downcase(norm_path), String.downcase(prefix)) do
      binary_part(norm_path, byte_size(prefix), byte_size(norm_path) - byte_size(prefix))
    else
      norm_path
    end
  end
end
