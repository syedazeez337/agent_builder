defmodule AB.LSP.IndexBridge do
  @moduledoc """
  Converts LSP `DocumentSymbol` and `CallHierarchy` payloads into `AB.Index.Component`
  and `AB.Index.Edge` entries tagged with `source: {:lsp, server_name}` and confidence.
  """

  alias AB.Index.{Component, Edge}

  @doc "Converts LSP DocumentSymbol items for `rel_path` into `AB.Index.Component` structs."
  @spec symbols_to_components(String.t(), String.t(), [map()]) :: [Component.t()]
  def symbols_to_components(server_name, rel_path, symbols)
      when is_binary(server_name) and is_binary(rel_path) and is_list(symbols) do
    mod = rel_path |> Path.rootname() |> String.replace("/", ".")
    app = Component.app_from_path(rel_path)
    flatten_symbols(symbols, server_name, rel_path, mod, app, [])
  end

  @doc "Converts LSP `callHierarchy/outgoingCalls` items into `AB.Index.Edge` structs."
  @spec outgoing_to_edges(String.t(), String.t(), [map()]) :: [Edge.t()]
  def outgoing_to_edges(server_name, from_id, outgoing)
      when is_binary(server_name) and is_binary(from_id) and is_list(outgoing) do
    Enum.flat_map(outgoing, fn
      %{"to" => %{"name" => to_name, "uri" => uri}} ->
        to_mod = uri_to_module(uri)
        to_id = "#{server_name}:#{to_mod}.#{to_name}"

        [
          %Edge{
            from: from_id,
            to: to_id,
            kind: :call,
            confidence: :high,
            source: {:lsp, server_name}
          }
        ]

      _ ->
        []
    end)
  end

  defp flatten_symbols([], _server, _path, _mod, _app, acc), do: Enum.reverse(acc)

  defp flatten_symbols([sym | rest], server, path, mod, app, acc) when is_map(sym) do
    name = Map.get(sym, "name", "unknown")
    kind = map_symbol_kind(Map.get(sym, "kind", 12))
    range = Map.get(sym, "range") || get_in(sym, ["location", "range"]) || %{}
    start_line = get_in(range, ["start", "line"]) |> to_1_based()
    end_line = get_in(range, ["end", "line"]) |> to_1_based(start_line)
    callable? = kind in [:function, :macro]

    comp = %Component{
      id: "#{server}:#{mod}.#{name}",
      name: name,
      module: mod,
      arity: if(callable?, do: 0, else: nil),
      kind: kind,
      callable?: callable?,
      language: :other,
      path: path,
      app: app,
      start_line: start_line,
      end_line: end_line,
      signature: Map.get(sym, "detail", name),
      source: {:lsp, server}
    }

    children = Map.get(sym, "children", [])
    acc_with_children = flatten_symbols(children, server, path, mod, app, [comp | acc])
    flatten_symbols(rest, server, path, mod, app, acc_with_children)
  end

  defp flatten_symbols([_ | rest], server, path, mod, app, acc) do
    flatten_symbols(rest, server, path, mod, app, acc)
  end

  # LSP SymbolKind numbers: 2=Module, 5=Class, 6=Method, 11=Interface, 12=Function, 23=Struct
  defp map_symbol_kind(2), do: :module
  defp map_symbol_kind(5), do: :module
  defp map_symbol_kind(6), do: :function
  defp map_symbol_kind(11), do: :behaviour
  defp map_symbol_kind(12), do: :function
  defp map_symbol_kind(23), do: :struct
  defp map_symbol_kind(_), do: :function

  defp to_1_based(line, fallback \\ 1)
  defp to_1_based(line, _fallback) when is_integer(line) and line >= 0, do: line + 1
  defp to_1_based(_other, fallback), do: fallback

  defp uri_to_module(uri) when is_binary(uri) do
    uri
    |> String.replace_prefix("file:///", "")
    |> String.replace_prefix("file://", "")
    |> Path.basename()
    |> Path.rootname()
  end
end
