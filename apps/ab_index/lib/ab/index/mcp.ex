defmodule AB.Index.MCP do
  @moduledoc """
  Exposes `AB.Index` (Rung 20) as MCP tool specs compatible with
  `AB.MCP.Server.Handler` (Rung 17), so agents use the exact same code index
  as the Native Code Explorer.

  Provides tools:
  * `explorer_search` - BM25 full-text and symbol search with app/kind/path filters
  * `explorer_component` - full component metadata (signature, docs, specs, callers, callees)
  * `explorer_callees` - direct callees of a canonical symbol
  * `explorer_callers` - direct callers of a canonical symbol
  * `explorer_impact` - transitive callers impacted by a symbol change
  * `explorer_files` - list indexed repository files
  """

  alias AB.Index
  alias AB.Index.Hoard

  @doc """
  Returns a list of MCP tool specification maps bound to `index_or_fun`.

  `index_or_fun` may be an `AB.Index.t()` struct or a 0-arity function returning
  `{:ok, AB.Index.t()} | {:error, term()}` (for example `fn -> AB.Index.Store.get(repo_id) end`).
  """
  @spec tools(Index.t() | (-> {:ok, Index.t()} | {:error, term()})) :: [map()]
  def tools(index_or_fun) do
    [
      %{
        name: "explorer_search",
        description: "Search indexed code components by text or symbol name using BM25.",
        input_schema: %{
          "type" => "object",
          "required" => ["query"],
          "properties" => %{
            "query" => %{"type" => "string", "minLength" => 1},
            "app" => %{"type" => "string"},
            "kind" => %{"type" => "string"},
            "path" => %{"type" => "string"},
            "limit" => %{"type" => "integer", "minimum" => 1, "maximum" => 100}
          }
        },
        handler: fn args ->
          with {:ok, idx} <- resolve_index(index_or_fun) do
            opts =
              [limit: Map.get(args, "limit", 20)]
              |> maybe_put(:app, args["app"])
              |> maybe_put(:path, args["path"])
              |> maybe_put_kind(args["kind"])

            hits =
              idx
              |> Index.search(args["query"], opts)
              |> Enum.map(fn %{component: c, score: s} ->
                %{
                  "id" => c.id,
                  "kind" => Atom.to_string(c.kind),
                  "path" => c.path,
                  "start_line" => c.start_line,
                  "score" => Float.round(s, 4)
                }
              end)

            {:ok, %{"results" => hits}}
          end
        end
      },
      %{
        name: "explorer_component",
        description: "Inspect a component's signature, docs, specs, callers, and callees.",
        input_schema: %{
          "type" => "object",
          "required" => ["id"],
          "properties" => %{"id" => %{"type" => "string", "minLength" => 1}}
        },
        handler: fn %{"id" => id} ->
          with {:ok, idx} <- resolve_index(index_or_fun) do
            case Index.get_component(idx, id) do
              {:ok, c} ->
                {:ok,
                 %{
                   "id" => c.id,
                   "kind" => Atom.to_string(c.kind),
                   "path" => c.path,
                   "start_line" => c.start_line,
                   "end_line" => c.end_line,
                   "signature" => c.signature,
                   "doc" => c.doc,
                   "spec" => c.spec,
                   "behaviours" => c.behaviours,
                   "callees" => Index.callees(idx, c.id),
                   "callers" => Index.callers(idx, c.id)
                 }}

              :error ->
                {:error, "component not found: #{id}"}
            end
          end
        end
      },
      %{
        name: "explorer_callees",
        description: "List direct callees of a canonical symbol.",
        input_schema: %{
          "type" => "object",
          "required" => ["symbol"],
          "properties" => %{"symbol" => %{"type" => "string", "minLength" => 1}}
        },
        handler: fn %{"symbol" => sym} ->
          with {:ok, idx} <- resolve_index(index_or_fun) do
            {:ok, %{"symbol" => sym, "callees" => Index.callees(idx, sym)}}
          end
        end
      },
      %{
        name: "explorer_callers",
        description: "List direct callers of a canonical symbol.",
        input_schema: %{
          "type" => "object",
          "required" => ["symbol"],
          "properties" => %{"symbol" => %{"type" => "string", "minLength" => 1}}
        },
        handler: fn %{"symbol" => sym} ->
          with {:ok, idx} <- resolve_index(index_or_fun) do
            {:ok, %{"symbol" => sym, "callers" => Index.callers(idx, sym)}}
          end
        end
      },
      %{
        name: "explorer_impact",
        description: "Compute transitive callers impacted by changing a canonical symbol.",
        input_schema: %{
          "type" => "object",
          "required" => ["symbol"],
          "properties" => %{
            "symbol" => %{"type" => "string", "minLength" => 1},
            "max_depth" => %{"type" => "integer", "minimum" => 1, "maximum" => 20}
          }
        },
        handler: fn args ->
          with {:ok, idx} <- resolve_index(index_or_fun) do
            depth = Map.get(args, "max_depth", 8)

            {:ok,
             %{"symbol" => args["symbol"], "impact" => Index.impact(idx, args["symbol"], depth)}}
          end
        end
      },
      %{
        name: "explorer_files",
        description: "List indexed repository files.",
        input_schema: %{"type" => "object", "properties" => %{}},
        handler: fn _args ->
          with {:ok, idx} <- resolve_index(index_or_fun) do
            {:ok, %{"files" => Index.list_files(idx)}}
          end
        end
      },
      %{
        name: "explorer_examples",
        description:
          "Search the working-example hoard of registered reference repositories to recombine proven patterns.",
        input_schema: %{
          "type" => "object",
          "required" => ["query"],
          "properties" => %{
            "query" => %{"type" => "string", "minLength" => 1},
            "repo" => %{"type" => "string"},
            "tag" => %{"type" => "string"},
            "kind" => %{"type" => "string"},
            "limit" => %{"type" => "integer", "minimum" => 1, "maximum" => 50}
          }
        },
        handler: fn args ->
          opts =
            [limit: Map.get(args, "limit", 10)]
            |> maybe_put(:repo, args["repo"])
            |> maybe_put(:tag, args["tag"])
            |> maybe_put_kind(args["kind"])

          hits =
            Hoard.search(args["query"], opts)
            |> Enum.map(fn %{repo_id: r, tags: tags, component: c, score: s} ->
              %{
                "repo" => r,
                "tags" => tags,
                "id" => c.id,
                "kind" => Atom.to_string(c.kind),
                "path" => c.path,
                "start_line" => c.start_line,
                "signature" => c.signature,
                "source_text" => c.source_text,
                "score" => Float.round(s, 4)
              }
            end)

          {:ok, %{"examples" => hits}}
        end
      }
    ]
  end

  defp resolve_index(%Index{} = idx), do: {:ok, idx}
  defp resolve_index(fun) when is_function(fun, 0), do: fun.()

  defp maybe_put(opts, _k, nil), do: opts
  defp maybe_put(opts, _k, ""), do: opts
  defp maybe_put(opts, k, v), do: Keyword.put(opts, k, v)

  @kinds %{
    "module" => :module,
    "function" => :function,
    "macro" => :macro,
    "struct" => :struct,
    "behaviour" => :behaviour,
    "callback" => :callback,
    "protocol" => :protocol,
    "gen_server" => :gen_server,
    "supervisor" => :supervisor,
    "live_view" => :live_view,
    "route" => :route,
    "schema" => :schema
  }

  defp maybe_put_kind(opts, nil), do: opts

  defp maybe_put_kind(opts, kind) when is_binary(kind) do
    case Map.get(@kinds, String.downcase(kind)) do
      nil -> opts
      atom -> Keyword.put(opts, :kind, atom)
    end
  end
end
