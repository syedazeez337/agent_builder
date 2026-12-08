defmodule AB.Index.Parser.Erlang do
  @moduledoc """
  Compiler-based Erlang parser using `:epp` (with `:erl_scan`/`:erl_parse`
  fallback) for Rung 20.

  Expands preprocessor macros (`-define`), extracts modules, functions,
  exports, behaviours, specs, direct/remote calls (including Elixir module
  calls like `'Elixir.Mod':fun/1`), and unresolved dynamic calls (`Fun(X)`,
  `apply/2,3`).
  """

  alias AB.Index.{Component, Edge}

  @doc "Parses an Erlang source file at `abs_path` (relative path `rel_path`)."
  @spec parse_file(String.t(), Path.t(), binary()) ::
          {:ok, AB.Index.Parser.Elixir.parse_result()} | {:error, term()}
  def parse_file(rel_path, abs_path, source)
      when is_binary(rel_path) and is_binary(abs_path) and is_binary(source) do
    forms =
      if needs_epp?(source) do
        includes = [String.to_charlist(Path.dirname(abs_path))]

        case :epp.parse_file(String.to_charlist(abs_path), [{:includes, includes}]) do
          {:ok, parsed} -> parsed
          {:error, _} -> fallback_parse(source)
        end
      else
        fallback_parse(source)
      end

    extract_forms(rel_path, source, forms)
  end

  defp needs_epp?(source) do
    :binary.match(source, ["-define", "-include", "-ifdef", "-ifndef", "-if(", "?"]) != :nomatch
  end

  @doc "Parses Erlang source from a binary without touching disk."
  @spec parse_source(String.t(), binary()) ::
          {:ok, AB.Index.Parser.Elixir.parse_result()} | {:error, term()}
  def parse_source(rel_path, source) when is_binary(rel_path) and is_binary(source) do
    extract_forms(rel_path, source, fallback_parse(source))
  end

  defp extract_forms(rel_path, source, forms) do
    lines = String.split(source, ["\r\n", "\n"])
    total_lines = max(length(lines), 1)
    app = Component.app_from_path(rel_path)

    mod_name =
      Enum.find_value(forms, Path.rootname(Path.basename(rel_path)), fn
        {:attribute, _, :module, m} when is_atom(m) -> Atom.to_string(m)
        _ -> nil
      end)

    exports =
      forms
      |> Enum.flat_map(fn
        {:attribute, _, :export, list} when is_list(list) -> list
        _ -> []
      end)
      |> MapSet.new()

    behaviours =
      forms
      |> Enum.flat_map(fn
        {:attribute, _, b, m} when b in [:behaviour, :behavior] and is_atom(m) ->
          [Atom.to_string(m)]

        _ ->
          []
      end)
      |> Enum.uniq()

    specs =
      forms
      |> Enum.reduce(%{}, fn
        {:attribute, _, :spec, {{fun, arity}, _types}}, acc when is_atom(fun) ->
          Map.put(acc, {fun, arity}, "-spec #{fun}/#{arity}")

        _, acc ->
          acc
      end)

    function_forms =
      Enum.filter(forms, fn
        {:function, _, _, _, _} -> true
        _ -> false
      end)

    func_starts =
      function_forms
      |> Enum.map(fn {:function, anno, _, _, _} -> erl_line(anno) end)
      |> Enum.sort()

    {components, raw_calls} =
      Enum.reduce(function_forms, {[], []}, fn {:function, anno, name_atom, arity, clauses},
                                               {comp_acc, call_acc} ->
        start_line = erl_line(anno)
        end_line = next_boundary(start_line, func_starts, total_lines)
        name = Atom.to_string(name_atom)
        id = Component.callable_id(:erlang, mod_name, name, arity)
        visibility = if MapSet.member?(exports, {name_atom, arity}), do: :public, else: :private
        clause_source = slice_lines(lines, start_line, end_line)

        comp = %Component{
          id: id,
          name: name,
          module: mod_name,
          arity: arity,
          kind: :function,
          callable?: true,
          visibility: visibility,
          language: :erlang,
          path: rel_path,
          app: app,
          start_line: start_line,
          end_line: end_line,
          signature: "#{name}/#{arity}",
          spec: Map.get(specs, {name_atom, arity}),
          source_text: clause_source,
          source: :epp
        }

        calls = extract_clause_calls(clauses, id, mod_name, rel_path, [])
        {[comp | comp_acc], calls ++ call_acc}
      end)

    mod_kind =
      cond do
        "gen_server" in behaviours -> :gen_server
        "supervisor" in behaviours -> :supervisor
        true -> :module
      end

    mod_component = %Component{
      id: mod_name,
      name: mod_name,
      module: mod_name,
      arity: nil,
      kind: mod_kind,
      callable?: false,
      visibility: :public,
      language: :erlang,
      path: rel_path,
      app: app,
      start_line: 1,
      end_line: total_lines,
      signature: "-module(#{mod_name}).",
      source_text: source,
      behaviours: behaviours,
      source: :epp
    }

    behaviour_edges =
      Enum.map(behaviours, fn beh ->
        %Edge{
          from: mod_name,
          to: beh,
          kind: :behaviour,
          confidence: :high,
          source: :epp,
          line: 1,
          path: rel_path
        }
      end)

    {:ok,
     %{
       path: rel_path,
       components: [mod_component | Enum.reverse(components)],
       raw_calls: Enum.reverse(raw_calls),
       edges: behaviour_edges,
       imports_by_module: %{}
     }}
  end

  defp extract_clause_calls(node, caller, mod, path, acc) when is_list(node) do
    Enum.reduce(node, acc, &extract_clause_calls(&1, caller, mod, path, &2))
  end

  defp extract_clause_calls({:call, anno, {:atom, _, :apply}, args}, caller, mod, path, acc)
       when is_list(args) and length(args) in [2, 3] do
    acc = [dynamic_call(caller, mod, erl_line(anno), path) | acc]
    extract_clause_calls(args, caller, mod, path, acc)
  end

  defp extract_clause_calls(
         {:call, anno, {:remote, _, {:atom, _, :erlang}, {:atom, _, :apply}}, args},
         caller,
         mod,
         path,
         acc
       )
       when is_list(args) and length(args) in [2, 3] do
    acc = [dynamic_call(caller, mod, erl_line(anno), path) | acc]
    extract_clause_calls(args, caller, mod, path, acc)
  end

  defp extract_clause_calls(
         {:call, anno, {:remote, _, {:atom, _, target_mod}, {:atom, _, target_fun}}, args},
         caller,
         mod,
         path,
         acc
       )
       when is_atom(target_mod) and is_atom(target_fun) and is_list(args) do
    mod_str = Atom.to_string(target_mod)
    fun_str = Atom.to_string(target_fun)
    arity = length(args)

    call =
      if String.starts_with?(mod_str, "Elixir.") do
        %{
          caller: caller,
          caller_module: mod,
          kind: :remote_elixir,
          module: String.replace_prefix(mod_str, "Elixir.", ""),
          name: fun_str,
          arity: arity,
          imports: [],
          line: erl_line(anno),
          path: path
        }
      else
        %{
          caller: caller,
          caller_module: mod,
          kind: :remote_erlang,
          module: mod_str,
          name: fun_str,
          arity: arity,
          imports: [],
          line: erl_line(anno),
          path: path
        }
      end

    extract_clause_calls(args, caller, mod, path, [call | acc])
  end

  defp extract_clause_calls({:call, anno, {:remote, _, _, _}, args}, caller, mod, path, acc)
       when is_list(args) do
    acc = [dynamic_call(caller, mod, erl_line(anno), path) | acc]
    extract_clause_calls(args, caller, mod, path, acc)
  end

  defp extract_clause_calls({:call, anno, {:atom, _, fun_atom}, args}, caller, mod, path, acc)
       when is_atom(fun_atom) and is_list(args) do
    call = %{
      caller: caller,
      caller_module: mod,
      kind: :remote_erlang,
      module: mod,
      name: Atom.to_string(fun_atom),
      arity: length(args),
      imports: [],
      line: erl_line(anno),
      path: path
    }

    extract_clause_calls(args, caller, mod, path, [call | acc])
  end

  defp extract_clause_calls({:call, anno, _dynamic_target, args}, caller, mod, path, acc)
       when is_list(args) do
    acc = [dynamic_call(caller, mod, erl_line(anno), path) | acc]
    extract_clause_calls(args, caller, mod, path, acc)
  end

  defp extract_clause_calls(tuple, caller, mod, path, acc) when is_tuple(tuple) do
    tuple
    |> Tuple.to_list()
    |> extract_clause_calls(caller, mod, path, acc)
  end

  defp extract_clause_calls(_other, _caller, _mod, _path, acc), do: acc

  defp dynamic_call(caller, mod, line, path) do
    %{
      caller: caller,
      caller_module: mod,
      kind: :dynamic,
      module: nil,
      name: nil,
      arity: nil,
      imports: [],
      line: line,
      path: path
    }
  end

  defp fallback_parse(source) do
    case :erl_scan.string(String.to_charlist(source)) do
      {:ok, tokens, _} ->
        tokens
        |> split_forms([])
        |> Enum.flat_map(fn form_tokens ->
          case :erl_parse.parse_form(form_tokens) do
            {:ok, form} -> [form]
            {:error, _} -> []
          end
        end)

      _ ->
        []
    end
  end

  defp split_forms([], acc), do: Enum.reverse(acc)

  defp split_forms(tokens, acc) do
    {form, rest} = take_until_dot(tokens, [])

    case form do
      [] -> split_forms(rest, acc)
      _ -> split_forms(rest, [form | acc])
    end
  end

  defp take_until_dot([], acc), do: {Enum.reverse(acc), []}
  defp take_until_dot([{:dot, _} = dot | rest], acc), do: {Enum.reverse([dot | acc]), rest}
  defp take_until_dot([tok | rest], acc), do: take_until_dot(rest, [tok | acc])

  defp erl_line(anno) do
    case :erl_anno.line(anno) do
      line when is_integer(line) and line > 0 -> line
      _ -> 1
    end
  end

  defp next_boundary(start_line, sorted_starts, total_lines) do
    case Enum.find(sorted_starts, &(&1 > start_line)) do
      nil -> total_lines
      next_line -> max(start_line, next_line - 1)
    end
  end

  defp slice_lines(lines, start_line, end_line) do
    lines
    |> Enum.slice((max(start_line, 1) - 1)..(max(end_line, start_line) - 1))
    |> Enum.join("\n")
  end
end
