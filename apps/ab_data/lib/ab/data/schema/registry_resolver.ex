defmodule AB.Data.Schema.RegistryResolver do
  @moduledoc false

  @behaviour JSV.Resolver

  @allowed_meta_uris [
    "https://json-schema.org/draft/2020-12/schema",
    "https://json-schema.org/draft/2020-12/meta/core",
    "https://json-schema.org/draft/2020-12/meta/validation",
    "https://json-schema.org/draft/2020-12/meta/applicator",
    "https://json-schema.org/draft/2020-12/meta/unevaluated",
    "https://json-schema.org/draft/2020-12/meta/meta-data",
    "https://json-schema.org/draft/2020-12/meta/format-annotation",
    "https://json-schema.org/draft/2020-12/meta/format-assertion",
    "https://json-schema.org/draft/2020-12/meta/content"
  ]

  @impl JSV.Resolver
  def resolve(uri, opts) when is_binary(uri) and is_list(opts) do
    cond do
      uri in @allowed_meta_uris ->
        JSV.Resolver.Embedded.resolve(uri, [])

      true ->
        resolve_from_registry(uri, Keyword.get(opts, :schemas, %{}))
    end
  end

  def resolve(uri, _opts) do
    throw({:ab_schema_unresolved_ref, uri})
  end

  defp resolve_from_registry(uri, schemas) when is_map(schemas) do
    base_uri = strip_fragment(uri)

    case Map.fetch(schemas, uri) do
      {:ok, schema} when is_map(schema) ->
        {:normal, schema}

      _miss ->
        case Map.fetch(schemas, base_uri) do
          {:ok, schema} when is_map(schema) -> {:normal, schema}
          # Abort JSV's resolver chain immediately so JSV.Resolver.Internal
          # and non-Draft-2020-12 embedded schemas are never reachable.
          _other -> throw({:ab_schema_unresolved_ref, uri})
        end
    end
  end

  defp resolve_from_registry(uri, _schemas) do
    throw({:ab_schema_unresolved_ref, uri})
  end

  defp strip_fragment(uri) do
    case String.split(uri, "#", parts: 2) do
      [base, _fragment] -> base
      [base] -> base
    end
  end
end
