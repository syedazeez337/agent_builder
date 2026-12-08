defmodule AB.Index.Parser.Elixir do
  @moduledoc """
  Compiler-based Elixir AST parser (`Code.string_to_quoted/2`) for Rung 20.

  Extracts modules, protocols, behaviours, callbacks, structs, GenServers,
  supervisors, LiveViews, routes, schemas, functions, macros, docs, specs,
  direct/macro calls, and unresolved dynamic calls without creating atoms
  from external input.
  """

  alias AB.Index.{Component, Edge}

  @type raw_call :: %{
          caller: String.t(),
          caller_module: String.t(),
          kind: :local | :remote_elixir | :remote_erlang | :dynamic,
          module: String.t() | nil,
          name: String.t() | nil,
          arity: non_neg_integer() | nil,
          imports: [String.t()],
          line: pos_integer() | nil,
          path: String.t()
        }

  @type parse_result :: %{
          path: String.t(),
          components: [Component.t()],
          raw_calls: [raw_call()],
          edges: [Edge.t()],
          imports_by_module: %{String.t() => [String.t()]}
        }

  @route_macros [:get, :post, :put, :patch, :delete, :live, :options, :head]
  @def_macros [:def, :defp, :defmacro, :defmacrop, :defguard, :defguardp, :defdelegate]

  @doc "Parses an Elixir source string at `rel_path` into components and raw call sites."
  @spec parse(String.t(), binary()) :: {:ok, parse_result()} | {:error, term()}
  def parse(rel_path, source) when is_binary(rel_path) and is_binary(source) do
    case Code.string_to_quoted(source, file: rel_path, columns: true, token_metadata: true) do
      {:ok, ast} ->
        lines = String.split(source, ["\r\n", "\n"])
        app = Component.app_from_path(rel_path)

        ctx = %{
          path: rel_path,
          app: app,
          lines: lines,
          total_lines: length(lines),
          module_stack: [],
          aliases: %{},
          imports: [],
          behaviours: [],
          uses: [],
          pending_doc: nil,
          pending_moduledoc: nil,
          pending_spec: nil,
          components: [],
          callables: %{},
          raw_calls: [],
          edges: [],
          imports_by_module: %{}
        }

        final_ctx = walk_top(ast, ctx)
        callables = Map.values(final_ctx.callables)

        {:ok,
         %{
           path: rel_path,
           components: Enum.reverse(final_ctx.components) ++ callables,
           raw_calls: Enum.reverse(final_ctx.raw_calls),
           edges: Enum.reverse(final_ctx.edges),
           imports_by_module: final_ctx.imports_by_module
         }}

      {:error, reason} ->
        {:error, {:elixir_parse_error, rel_path, reason}}
    end
  end

  defp walk_top({:__block__, _meta, forms}, ctx) when is_list(forms) do
    Enum.reduce(forms, ctx, &walk_top/2)
  end

  defp walk_top({:defmodule, meta, [alias_ast, [do: body]]}, ctx) do
    enter_module(alias_ast, :module, meta, body, ctx)
  end

  defp walk_top({:defprotocol, meta, [alias_ast, [do: body]]}, ctx) do
    enter_module(alias_ast, :protocol, meta, body, ctx)
  end

  defp walk_top({:defimpl, meta, [proto_ast, opts]}, ctx) when is_list(opts) do
    for_ast = Keyword.get(opts, :for)
    body = Keyword.get(opts, :do)
    proto_name = format_alias(proto_ast, ctx.aliases)
    for_name = if for_ast, do: format_alias(for_ast, ctx.aliases), else: "Any"
    mod_name = "#{proto_name}.#{for_name}"
    enter_named_module(mod_name, :protocol, meta, body, ctx)
  end

  defp walk_top(_other, ctx), do: ctx

  defp enter_module(alias_ast, base_kind, meta, body, ctx) do
    segment = format_alias(alias_ast, %{})

    full_name =
      case ctx.module_stack do
        [] -> segment
        [parent | _] -> "#{parent}.#{segment}"
      end

    enter_named_module(full_name, base_kind, meta, body, ctx)
  end

  defp enter_named_module(full_name, base_kind, meta, body, ctx) do
    start_line = line_from_meta(meta)
    end_line = end_line_from_meta(meta, start_line, ctx.total_lines)

    inner_ctx = %{
      ctx
      | module_stack: [full_name | ctx.module_stack],
        aliases: %{},
        imports: [],
        behaviours: [],
        uses: [],
        pending_doc: nil,
        pending_moduledoc: nil,
        pending_spec: nil
    }

    after_body = walk_module_body(body, inner_ctx)

    kind = classify_module_kind(base_kind, after_body.uses, after_body.behaviours)
    source_text = slice_lines(ctx.lines, start_line, end_line)

    mod_component = %Component{
      id: full_name,
      name: full_name,
      module: full_name,
      arity: nil,
      kind: kind,
      callable?: false,
      visibility: :public,
      language: :elixir,
      path: ctx.path,
      app: ctx.app,
      start_line: start_line,
      end_line: end_line,
      signature: "defmodule #{full_name}",
      doc: after_body.pending_moduledoc,
      spec: nil,
      source_text: source_text,
      behaviours: Enum.uniq(Enum.reverse(after_body.behaviours)),
      uses: Enum.uniq(Enum.reverse(after_body.uses)),
      source: :ast
    }

    behaviour_edges =
      Enum.map(mod_component.behaviours, fn beh ->
        %Edge{
          from: full_name,
          to: beh,
          kind: :behaviour,
          confidence: :high,
          source: :ast,
          line: start_line,
          path: ctx.path
        }
      end)

    import_edges =
      Enum.map(Enum.uniq(after_body.imports), fn imp ->
        %Edge{
          from: full_name,
          to: imp,
          kind: :import,
          confidence: :high,
          source: :ast,
          line: start_line,
          path: ctx.path
        }
      end)

    %{
      ctx
      | components: [mod_component | after_body.components],
        callables: after_body.callables,
        raw_calls: after_body.raw_calls,
        edges: behaviour_edges ++ import_edges ++ after_body.edges,
        imports_by_module:
          Map.put(after_body.imports_by_module, full_name, Enum.uniq(after_body.imports))
    }
  end

  defp walk_module_body(nil, ctx), do: ctx

  defp walk_module_body({:__block__, _meta, forms}, ctx) when is_list(forms) do
    Enum.reduce(forms, ctx, &walk_module_form/2)
  end

  defp walk_module_body(form, ctx), do: walk_module_form(form, ctx)

  defp walk_module_form({:defmodule, meta, [alias_ast, [do: body]]}, ctx) do
    enter_module(alias_ast, :module, meta, body, ctx)
  end

  defp walk_module_form({:defprotocol, meta, [alias_ast, [do: body]]}, ctx) do
    enter_module(alias_ast, :protocol, meta, body, ctx)
  end

  defp walk_module_form({:@, _meta, [{:moduledoc, _, [doc]}]}, ctx) when is_binary(doc) do
    %{ctx | pending_moduledoc: doc}
  end

  defp walk_module_form({:@, _meta, [{:doc, _, [doc]}]}, ctx) when is_binary(doc) do
    %{ctx | pending_doc: doc}
  end

  defp walk_module_form({:@, _meta, [{:doc, _, [false]}]}, ctx) do
    %{ctx | pending_doc: nil}
  end

  defp walk_module_form({:@, _meta, [{:spec, _, [spec_ast]}]}, ctx) do
    %{ctx | pending_spec: Macro.to_string(spec_ast)}
  end

  defp walk_module_form({:@, _meta, [{:behaviour, _, [beh_ast]}]}, ctx) do
    beh = format_alias(beh_ast, ctx.aliases)
    %{ctx | behaviours: [beh | ctx.behaviours]}
  end

  defp walk_module_form({:@, meta, [{cb_type, _, [cb_ast]}]}, ctx)
       when cb_type in [:callback, :macrocallback] do
    mod = current_module(ctx)
    line = line_from_meta(meta)
    {name, arity} = callback_name_arity(cb_ast)

    if name do
      id = "#{mod}.@#{cb_type}:#{name}/#{arity}"

      comp = %Component{
        id: id,
        name: name,
        module: mod,
        arity: arity,
        kind: :callback,
        callable?: false,
        visibility: :public,
        language: :elixir,
        path: ctx.path,
        app: ctx.app,
        start_line: line,
        end_line: line,
        signature: "@#{cb_type} #{Macro.to_string(cb_ast)}",
        doc: ctx.pending_doc,
        source_text: slice_lines(ctx.lines, line, line),
        source: :ast
      }

      %{ctx | components: [comp | ctx.components], pending_doc: nil}
    else
      ctx
    end
  end

  defp walk_module_form({:alias, _meta, args}, ctx) do
    new_aliases = extract_aliases(args, ctx.aliases)
    %{ctx | aliases: Map.merge(ctx.aliases, new_aliases)}
  end

  defp walk_module_form({:import, _meta, [mod_ast | _rest]}, ctx) do
    imp = format_alias(mod_ast, ctx.aliases)
    %{ctx | imports: [imp | ctx.imports]}
  end

  defp walk_module_form({:use, _meta, [mod_ast | _rest]}, ctx) do
    used = format_alias(mod_ast, ctx.aliases)
    %{ctx | uses: [used | ctx.uses]}
  end

  defp walk_module_form({:defstruct, meta, _args} = ast, ctx) do
    mod = current_module(ctx)
    line = line_from_meta(meta)

    comp = %Component{
      id: "%#{mod}{}",
      name: "%#{mod}{}",
      module: mod,
      arity: nil,
      kind: :struct,
      callable?: false,
      visibility: :public,
      language: :elixir,
      path: ctx.path,
      app: ctx.app,
      start_line: line,
      end_line: end_line_from_meta(meta, line, ctx.total_lines),
      signature: Macro.to_string(ast),
      source_text: slice_lines(ctx.lines, line, line),
      source: :ast
    }

    %{ctx | components: [comp | ctx.components]}
  end

  defp walk_module_form({:schema, meta, [table | _rest]}, ctx) when is_binary(table) do
    mod = current_module(ctx)
    line = line_from_meta(meta)
    end_line = end_line_from_meta(meta, line, ctx.total_lines)

    comp = %Component{
      id: "#{mod}.schema:#{table}",
      name: table,
      module: mod,
      arity: nil,
      kind: :schema,
      callable?: false,
      visibility: :public,
      language: :elixir,
      path: ctx.path,
      app: ctx.app,
      start_line: line,
      end_line: end_line,
      signature: "schema \"#{table}\"",
      source_text: slice_lines(ctx.lines, line, end_line),
      source: :ast
    }

    %{ctx | components: [comp | ctx.components]}
  end

  defp walk_module_form({route_verb, meta, [route_path | _rest]}, ctx)
       when route_verb in @route_macros and is_binary(route_path) do
    mod = current_module(ctx)
    line = line_from_meta(meta)

    comp = %Component{
      id: "#{mod}.route:#{route_verb}:#{route_path}",
      name: "#{route_verb} #{route_path}",
      module: mod,
      arity: nil,
      kind: :route,
      callable?: false,
      visibility: :public,
      language: :elixir,
      path: ctx.path,
      app: ctx.app,
      start_line: line,
      end_line: line,
      signature: "#{route_verb} \"#{route_path}\"",
      source_text: slice_lines(ctx.lines, line, line),
      source: :ast
    }

    %{ctx | components: [comp | ctx.components]}
  end

  defp walk_module_form({:scope, _meta, args}, ctx) when is_list(args) do
    case List.last(args) do
      kw when is_list(kw) ->
        walk_module_body(Keyword.get(kw, :do), ctx)

      _ ->
        ctx
    end
  end

  defp walk_module_form({def_kind, meta, [head | rest]}, ctx) when def_kind in @def_macros do
    record_callable(def_kind, meta, head, rest, ctx)
  end

  defp walk_module_form(_other, ctx), do: ctx

  defp record_callable(def_kind, meta, head, rest, ctx) do
    mod = current_module(ctx)
    {name_atom, raw_args} = unwrap_def_head(head)

    if is_atom(name_atom) and not is_nil(name_atom) do
      name = Atom.to_string(name_atom)
      {min_arity, max_arity} = arity_range(raw_args)
      start_line = line_from_meta(meta)
      end_line = end_line_from_meta(meta, start_line, ctx.total_lines)
      clause_source = slice_lines(ctx.lines, start_line, end_line)

      kind =
        if def_kind in [:defmacro, :defmacrop, :defguard, :defguardp], do: :macro, else: :function

      visibility = if def_kind in [:defp, :defmacrop, :defguardp], do: :private, else: :public
      sig = "#{def_kind} #{Macro.to_string(head)}"

      body_ast =
        case rest do
          [[do: body]] -> body
          [kw] when is_list(kw) -> Keyword.get(kw, :do)
          _ -> nil
        end

      delegate_target =
        if def_kind == :defdelegate do
          case rest do
            [kw] when is_list(kw) -> Keyword.get(kw, :to)
            _ -> nil
          end
        else
          nil
        end

      arities = Enum.to_list(min_arity..max_arity)

      ctx =
        Enum.reduce(arities, ctx, fn arity, acc ->
          id = Component.callable_id(:elixir, mod, name, arity)

          updated =
            case Map.get(acc.callables, id) do
              nil ->
                %Component{
                  id: id,
                  name: name,
                  module: mod,
                  arity: arity,
                  kind: kind,
                  callable?: true,
                  visibility: visibility,
                  language: :elixir,
                  path: acc.path,
                  app: acc.app,
                  start_line: start_line,
                  end_line: end_line,
                  signature: sig,
                  doc: acc.pending_doc,
                  spec: acc.pending_spec,
                  source_text: clause_source,
                  source: :ast
                }

              existing ->
                %{
                  existing
                  | start_line: min(existing.start_line, start_line),
                    end_line: max(existing.end_line, end_line),
                    doc: existing.doc || acc.pending_doc,
                    spec: existing.spec || acc.pending_spec,
                    source_text: existing.source_text <> "\n" <> clause_source
                }
            end

          calls =
            extract_calls(body_ast, id, mod, acc) ++
              if delegate_target do
                target_mod = format_alias(delegate_target, acc.aliases)

                [
                  %{
                    caller: id,
                    caller_module: mod,
                    kind: :remote_elixir,
                    module: target_mod,
                    name: name,
                    arity: arity,
                    imports: acc.imports,
                    line: start_line,
                    path: acc.path
                  }
                ]
              else
                []
              end

          %{
            acc
            | callables: Map.put(acc.callables, id, updated),
              raw_calls: calls ++ acc.raw_calls
          }
        end)

      %{ctx | pending_doc: nil, pending_spec: nil}
    else
      %{ctx | pending_doc: nil, pending_spec: nil}
    end
  end

  defp extract_calls(nil, _caller, _mod, _ctx), do: []

  defp extract_calls(ast, caller, mod, ctx) do
    {_, calls} =
      Macro.prewalk(ast, [], fn node, acc ->
        case node do
          # Pipe operator: lhs |> rhs(a, b) calls rhs with arity + 1
          {:|>, meta, [lhs, rhs]} ->
            pipe_call = extract_piped_call(rhs, caller, mod, ctx, line_from_meta(meta))
            # Walk lhs and rhs args, skipping double-counting rhs itself
            lhs_calls = extract_calls(lhs, caller, mod, ctx)
            rhs_arg_calls = extract_rhs_arg_calls(rhs, caller, mod, ctx)
            {:ok, pipe_call ++ lhs_calls ++ rhs_arg_calls ++ acc}

          # apply/2 or apply/3 (local or Kernel.apply)
          {:apply, meta, args} when is_list(args) and length(args) in [2, 3] ->
            {node, [dynamic_call(caller, mod, line_from_meta(meta), ctx.path) | acc]}

          {{:., meta, [{:__aliases__, _, [:Kernel]}, :apply]}, _, args}
          when is_list(args) and length(args) in [2, 3] ->
            {node, [dynamic_call(caller, mod, line_from_meta(meta), ctx.path) | acc]}

          # Anonymous / variable function call: fun.(args)
          {{:., meta, [_target]}, _, args} when is_list(args) ->
            {node, [dynamic_call(caller, mod, line_from_meta(meta), ctx.path) | acc]}

          # Function capture: &Mod.fun/arity or &fun/arity
          {:&, meta, [{:/, _, [{{:., _, [target, fun]}, _, []}, arity]}]}
          when is_atom(fun) and is_integer(arity) ->
            call = build_remote_call(target, fun, arity, caller, mod, ctx, line_from_meta(meta))
            {:ok, call ++ acc}

          {:&, meta, [{:/, _, [{fun, _, nil}, arity]}]}
          when is_atom(fun) and is_integer(arity) ->
            call = %{
              caller: caller,
              caller_module: mod,
              kind: :local,
              module: nil,
              name: Atom.to_string(fun),
              arity: arity,
              imports: ctx.imports,
              line: line_from_meta(meta),
              path: ctx.path
            }

            {:ok, [call | acc]}

          # Remote call: Mod.fun(args) or :erl_mod.fun(args)
          {{:., meta, [target, fun]}, _, args} when is_atom(fun) and is_list(args) ->
            call =
              build_remote_call(
                target,
                fun,
                length(args),
                caller,
                mod,
                ctx,
                line_from_meta(meta)
              )

            {node, call ++ acc}

          # Local function or macro call: fun(args)
          {fun, meta, args}
          when is_atom(fun) and is_list(args) and
                 fun not in [
                   :__block__,
                   :__aliases__,
                   :.,
                   :&,
                   :=,
                   :->,
                   :fn,
                   :case,
                   :cond,
                   :with,
                   :for,
                   :try,
                   :receive,
                   :if,
                   :unless,
                   :quote,
                   :unquote,
                   :unquote_splicing,
                   :%{},
                   :%,
                   :{},
                   :<<>>,
                   :+,
                   :-,
                   :*,
                   :/,
                   :++,
                   :--,
                   :<>,
                   :==,
                   :!=,
                   :===,
                   :!==,
                   :<,
                   :>,
                   :<=,
                   :>=,
                   :and,
                   :or,
                   :not,
                   :&&,
                   :||,
                   :!,
                   :in,
                   :|,
                   :"::",
                   :@,
                   :^,
                   :|>,
                   :when,
                   :alias,
                   :import,
                   :require,
                   :use
                 ] ->
            call = %{
              caller: caller,
              caller_module: mod,
              kind: :local,
              module: nil,
              name: Atom.to_string(fun),
              arity: length(args),
              imports: ctx.imports,
              line: line_from_meta(meta),
              path: ctx.path
            }

            {node, [call | acc]}

          _ ->
            {node, acc}
        end
      end)

    calls
  end

  defp extract_piped_call({{:., _, [target, fun]}, _, args}, caller, mod, ctx, line)
       when is_atom(fun) and is_list(args) do
    build_remote_call(target, fun, length(args) + 1, caller, mod, ctx, line)
  end

  defp extract_piped_call({fun, _, args}, caller, mod, ctx, line)
       when is_atom(fun) and is_list(args) do
    [
      %{
        caller: caller,
        caller_module: mod,
        kind: :local,
        module: nil,
        name: Atom.to_string(fun),
        arity: length(args) + 1,
        imports: ctx.imports,
        line: line,
        path: ctx.path
      }
    ]
  end

  defp extract_piped_call(_rhs, _caller, _mod, _ctx, _line), do: []

  defp extract_rhs_arg_calls({{:., _, [_target, _fun]}, _, args}, caller, mod, ctx)
       when is_list(args) do
    Enum.flat_map(args, &extract_calls(&1, caller, mod, ctx))
  end

  defp extract_rhs_arg_calls({_fun, _, args}, caller, mod, ctx) when is_list(args) do
    Enum.flat_map(args, &extract_calls(&1, caller, mod, ctx))
  end

  defp extract_rhs_arg_calls(_, _caller, _mod, _ctx), do: []

  defp build_remote_call({:__aliases__, _, _} = alias_ast, fun, arity, caller, mod, ctx, line) do
    target_mod = format_alias(alias_ast, ctx.aliases)

    [
      %{
        caller: caller,
        caller_module: mod,
        kind: :remote_elixir,
        module: target_mod,
        name: Atom.to_string(fun),
        arity: arity,
        imports: ctx.imports,
        line: line,
        path: ctx.path
      }
    ]
  end

  defp build_remote_call(erl_mod, fun, arity, caller, mod, ctx, line) when is_atom(erl_mod) do
    mod_str = Atom.to_string(erl_mod)

    if String.starts_with?(mod_str, "Elixir.") do
      [
        %{
          caller: caller,
          caller_module: mod,
          kind: :remote_elixir,
          module: String.replace_prefix(mod_str, "Elixir.", ""),
          name: Atom.to_string(fun),
          arity: arity,
          imports: ctx.imports,
          line: line,
          path: ctx.path
        }
      ]
    else
      [
        %{
          caller: caller,
          caller_module: mod,
          kind: :remote_erlang,
          module: mod_str,
          name: Atom.to_string(fun),
          arity: arity,
          imports: ctx.imports,
          line: line,
          path: ctx.path
        }
      ]
    end
  end

  defp build_remote_call({:__MODULE__, _, _}, fun, arity, caller, mod, ctx, line) do
    [
      %{
        caller: caller,
        caller_module: mod,
        kind: :remote_elixir,
        module: mod,
        name: Atom.to_string(fun),
        arity: arity,
        imports: ctx.imports,
        line: line,
        path: ctx.path
      }
    ]
  end

  defp build_remote_call({_var, _, nil}, _fun, _arity, caller, mod, ctx, line) do
    [dynamic_call(caller, mod, line, ctx.path)]
  end

  defp build_remote_call(_other, _fun, _arity, _caller, _mod, _ctx, _line), do: []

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

  defp unwrap_def_head({:when, _, [inner | _]}), do: unwrap_def_head(inner)
  defp unwrap_def_head({name, _, args}) when is_atom(name) and is_list(args), do: {name, args}
  defp unwrap_def_head({name, _, nil}) when is_atom(name), do: {name, []}
  defp unwrap_def_head(_), do: {nil, []}

  defp arity_range(args) when is_list(args) do
    max_arity = length(args)

    defaults =
      Enum.count(args, fn
        {:\\, _, _} -> true
        _ -> false
      end)

    {max_arity - defaults, max_arity}
  end

  defp callback_name_arity({:"::", _, [{name, _, args} | _]})
       when is_atom(name) and is_list(args) do
    {Atom.to_string(name), length(args)}
  end

  defp callback_name_arity({:"::", _, [{name, _, nil} | _]}) when is_atom(name) do
    {Atom.to_string(name), 0}
  end

  defp callback_name_arity(_), do: {nil, 0}

  defp extract_aliases([{{:., _, [prefix_ast, :{}]}, _, children}], existing)
       when is_list(children) do
    prefix = format_alias(prefix_ast, existing)

    Enum.reduce(children, %{}, fn child, acc ->
      seg = format_alias(child, %{})
      full = "#{prefix}.#{seg}"
      short = seg |> String.split(".") |> List.last()
      Map.put(acc, short, full)
    end)
  end

  defp extract_aliases([alias_ast], existing) do
    full = format_alias(alias_ast, existing)
    short = full |> String.split(".") |> List.last()
    %{short => full}
  end

  defp extract_aliases([alias_ast, opts], existing) when is_list(opts) do
    full = format_alias(alias_ast, existing)

    as_name =
      case Keyword.get(opts, :as) do
        nil -> full |> String.split(".") |> List.last()
        as_ast -> format_alias(as_ast, %{})
      end

    %{as_name => full}
  end

  defp extract_aliases(_, _existing), do: %{}

  defp format_alias({:__aliases__, _, parts}, aliases) when is_list(parts) do
    names = Enum.map(parts, &part_to_string/1)

    case names do
      [first | rest] ->
        case Map.get(aliases, first) do
          nil -> Enum.join(names, ".")
          expanded -> Enum.join([expanded | rest], ".")
        end

      [] ->
        ""
    end
  end

  defp format_alias(atom, _aliases) when is_atom(atom) do
    atom |> Atom.to_string() |> String.replace_prefix("Elixir.", "")
  end

  defp format_alias(other, _aliases), do: Macro.to_string(other)

  defp part_to_string(a) when is_atom(a), do: Atom.to_string(a)
  defp part_to_string(other), do: Macro.to_string(other)

  defp classify_module_kind(:protocol, _uses, _behaviours), do: :protocol

  defp classify_module_kind(_base, uses, behaviours) do
    all = MapSet.new(uses ++ behaviours)

    cond do
      MapSet.member?(all, "Phoenix.LiveView") -> :live_view
      MapSet.member?(all, "Supervisor") or MapSet.member?(all, "DynamicSupervisor") -> :supervisor
      MapSet.member?(all, "GenServer") -> :gen_server
      true -> :module
    end
  end

  defp current_module(%{module_stack: [mod | _]}), do: mod
  defp current_module(_), do: "TopLevel"

  defp line_from_meta(meta) when is_list(meta), do: Keyword.get(meta, :line, 1)
  defp line_from_meta(_), do: 1

  defp end_line_from_meta(meta, fallback, total_lines) when is_list(meta) do
    end_meta = Keyword.get(meta, :end) || Keyword.get(meta, :end_of_expression) || []
    line = Keyword.get(end_meta, :line, fallback)
    min(max(line, fallback), max(total_lines, 1))
  end

  defp end_line_from_meta(_meta, fallback, _total_lines), do: fallback

  defp slice_lines(lines, start_line, end_line) do
    lines
    |> Enum.slice((max(start_line, 1) - 1)..(max(end_line, start_line) - 1))
    |> Enum.join("\n")
  end
end
