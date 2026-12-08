defmodule AB.Index.Parser.Beam do
  @moduledoc """
  Introspects compiled `.beam` files using `:beam_lib.chunks/2` to extract
  exports, behaviours, and remote call imports for enrichment.
  """

  alias AB.Index.Edge

  @doc "Inspects a compiled `.beam` file and returns module metadata and call edges."
  @spec inspect_beam(Path.t()) ::
          {:ok, %{module: String.t(), exports: [String.t()], edges: [Edge.t()]}}
          | {:error, term()}
  def inspect_beam(beam_path) when is_binary(beam_path) do
    case :beam_lib.chunks(String.to_charlist(beam_path), [:exports, :imports, :attributes]) do
      {:ok, {mod_atom, chunks}} ->
        mod_name = format_module(mod_atom)
        exports_raw = Keyword.get(chunks, :exports, [])
        imports_raw = Keyword.get(chunks, :imports, [])
        attrs = Keyword.get(chunks, :attributes, [])

        exports =
          for {fun, arity} <- exports_raw,
              fun not in [:module_info, :__info__] do
            format_callable(mod_atom, fun, arity)
          end

        import_edges =
          for {target_mod, target_fun, arity} <- imports_raw,
              target_mod != :erlang do
            %Edge{
              from: mod_name,
              to: format_callable(target_mod, target_fun, arity),
              kind: :call,
              confidence: :high,
              source: :beam
            }
          end

        behaviour_edges =
          attrs
          |> Keyword.get_values(:behaviour)
          |> List.flatten()
          |> Enum.map(fn beh ->
            %Edge{
              from: mod_name,
              to: format_module(beh),
              kind: :behaviour,
              confidence: :high,
              source: :beam
            }
          end)

        {:ok,
         %{
           module: mod_name,
           exports: Enum.uniq(exports),
           edges: Enum.uniq(import_edges ++ behaviour_edges)
         }}

      {:error, :beam_lib, reason} ->
        {:error, {:beam_read_error, reason}}
    end
  end

  defp format_module(atom) when is_atom(atom) do
    str = Atom.to_string(atom)

    if String.starts_with?(str, "Elixir.") do
      String.replace_prefix(str, "Elixir.", "")
    else
      str
    end
  end

  defp format_callable(mod_atom, fun_atom, arity) do
    str = Atom.to_string(mod_atom)

    if String.starts_with?(str, "Elixir.") do
      "#{String.replace_prefix(str, "Elixir.", "")}.#{fun_atom}/#{arity}"
    else
      "#{str}:#{fun_atom}/#{arity}"
    end
  end
end
