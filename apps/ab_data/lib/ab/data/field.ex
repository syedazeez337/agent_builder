defmodule AB.Data.Field do
  @moduledoc """
  Explicit handling of missing keys versus `null` (`nil`) values in JSON objects.

  Elixir's `JSON.decode/1` maps JSON `null` to `nil`, which collides with
  `Map.get/2` returning `nil` when a key is absent. This module represents every
  object lookup as one of three explicit states:

    * `:missing` - the key is not present in the map
    * `:null` - the key is present and its value is `nil` (JSON `null`)
    * `{:value, term}` - the key is present and its value is non-nil
  """

  @typedoc "Explicit presence state of a field."
  @type state(t) :: :missing | :null | {:value, t}

  @typedoc "Explicit presence state with any non-nil value."
  @type state :: state(term())

  @typedoc "Presence classification without the value payload."
  @type presence :: :missing | :null | :value

  @typedoc "Error returned when a required or non-null field check fails."
  @type field_error :: {:missing_field, term()} | {:null_field, term()}

  @typedoc "Options for `optional/4`."
  @type optional_option :: {:allow_null, boolean()}

  @doc "Fetches `key` from `map`, distinguishing `:missing`, `:null`, and `{:value, v}`."
  @spec fetch(map(), term()) :: state()
  def fetch(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      :error -> :missing
      {:ok, nil} -> :null
      {:ok, value} -> {:value, value}
    end
  end

  @doc """
  Fetches a nested key path from `map`, distinguishing missing keys from `null`.

  Returns `{:error, {:not_a_map, traversed}}` if an intermediate key resolves to
  a present non-map value (including `nil`).
  """
  @spec fetch_in(map(), [term()]) :: state() | {:error, {:not_a_map, [term()]}}
  def fetch_in(map, keys) when is_map(map) and is_list(keys) do
    do_fetch_in(map, keys, [])
  end

  defp do_fetch_in(current, [], _traversed) do
    {:value, current}
  end

  defp do_fetch_in(current, [key], _traversed) when is_map(current) do
    fetch(current, key)
  end

  defp do_fetch_in(current, [key | rest], traversed) when is_map(current) do
    case Map.fetch(current, key) do
      :error ->
        :missing

      {:ok, next} when is_map(next) ->
        do_fetch_in(next, rest, [key | traversed])

      {:ok, _non_map} ->
        {:error, {:not_a_map, Enum.reverse([key | traversed])}}
    end
  end

  @doc "Classifies `key` in `map` as `:missing`, `:null`, or `:value`."
  @spec presence(map(), term()) :: presence()
  def presence(map, key) when is_map(map) do
    case fetch(map, key) do
      :missing -> :missing
      :null -> :null
      {:value, _value} -> :value
    end
  end

  @doc "Returns `true` when `key` is absent from `map`."
  @spec missing?(map(), term()) :: boolean()
  def missing?(map, key) when is_map(map), do: not Map.has_key?(map, key)

  @doc "Returns `true` when `key` is present in `map` with value `nil`."
  @spec null?(map(), term()) :: boolean()
  def null?(map, key) when is_map(map), do: Map.fetch(map, key) == {:ok, nil}

  @doc "Returns `true` when `key` is present in `map`, including when its value is `nil`."
  @spec present?(map(), term()) :: boolean()
  def present?(map, key) when is_map(map), do: Map.has_key?(map, key)

  @doc "Returns `true` when `key` is present in `map` with a non-nil value."
  @spec has_value?(map(), term()) :: boolean()
  def has_value?(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, value} when not is_nil(value) -> true
      _other -> false
    end
  end

  @doc """
  Writes an explicit field state into `map`.

  `:missing` deletes `key`, `:null` writes `nil`, and `{:value, v}` writes `v`.
  Passing `{:value, nil}` raises `ArgumentError` because `null` must be tagged
  as `:null`.
  """
  @spec put(map(), term(), state()) :: map()
  def put(map, key, :missing) when is_map(map), do: Map.delete(map, key)
  def put(map, key, :null) when is_map(map), do: Map.put(map, key, nil)

  def put(map, _key, {:value, nil}) when is_map(map) do
    raise ArgumentError, "use :null instead of {:value, nil}"
  end

  def put(map, key, {:value, value}) when is_map(map), do: Map.put(map, key, value)

  @doc """
  Requires `key` to be present in `map`, allowing explicit `null` (`nil`).
  """
  @spec require_present(map(), term()) :: {:ok, term()} | {:error, {:missing_field, term()}}
  def require_present(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, value} -> {:ok, value}
      :error -> {:error, {:missing_field, key}}
    end
  end

  @doc """
  Requires `key` to be present in `map` with a non-nil value.

  Distinguishes `{:error, {:missing_field, key}}` from `{:error, {:null_field, key}}`.
  """
  @spec require_non_null(map(), term()) :: {:ok, term()} | {:error, field_error()}
  def require_non_null(map, key) when is_map(map) do
    case fetch(map, key) do
      :missing -> {:error, {:missing_field, key}}
      :null -> {:error, {:null_field, key}}
      {:value, value} -> {:ok, value}
    end
  end

  @doc """
  Reads an optional field with an explicit default when the key is missing.

  By default (`allow_null: false`), an explicit `null` is rejected with
  `{:error, {:null_field, key}}` rather than silently falling back to `default`.
  Pass `allow_null: true` to return `{:ok, nil}` for explicit `null`.
  """
  @spec optional(map(), term(), term(), [optional_option()]) ::
          {:ok, term()} | {:error, {:null_field, term()}}
  def optional(map, key, default, opts \\ []) when is_map(map) and is_list(opts) do
    allow_null? = Keyword.get(opts, :allow_null, false)

    case fetch(map, key) do
      :missing -> {:ok, default}
      :null when allow_null? -> {:ok, nil}
      :null -> {:error, {:null_field, key}}
      {:value, value} -> {:ok, value}
    end
  end

  @doc "Extracts explicit field states for the listed `keys` from `map`."
  @spec from_map(map(), [term()]) :: %{optional(term()) => state()}
  def from_map(map, keys) when is_map(map) and is_list(keys) do
    Map.new(keys, fn key -> {key, fetch(map, key)} end)
  end

  @doc """
  Converts a map of `%{key => state()}` into a JSON-ready map.

  `:missing` entries are omitted, `:null` entries become `nil`, and `{:value, v}`
  entries become `v`.
  """
  @spec to_map(%{optional(term()) => state()}) :: map()
  def to_map(states) when is_map(states) do
    Enum.reduce(states, %{}, fn {key, state}, acc ->
      put(acc, key, state)
    end)
  end

  @doc """
  Applies an RFC 7396 JSON Merge Patch to `target`.

  In `patch`, missing keys leave `target` untouched, keys set to `nil` (`null`)
  delete the key from `target`, and nested plain maps merge recursively.
  """
  @spec merge_patch(term(), term()) :: term()
  def merge_patch(target, patch) when is_map(patch) and not is_struct(patch) do
    base = if is_map(target) and not is_struct(target), do: target, else: %{}

    Enum.reduce(patch, base, fn
      {key, nil}, acc ->
        Map.delete(acc, key)

      {key, value}, acc ->
        existing = Map.get(acc, key)
        Map.put(acc, key, merge_patch(existing, value))
    end)
  end

  def merge_patch(_target, patch), do: patch
end
