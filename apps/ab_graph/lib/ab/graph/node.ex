defmodule AB.Graph.Node do
  @moduledoc """
  A node in an `AB.Graph`.

  Nodes carry a lossless XML-safe string identifier, a bounded display label,
  optional layout sizing, treemap weight and churn metrics, an optional cluster
  assignment, an optional validated link, and arbitrary metadata.
  """

  alias AB.Graph.Budget
  alias AB.Graph.Label

  @enforce_keys [:id]
  defstruct [
    :id,
    label: "",
    kind: nil,
    cluster: nil,
    width: nil,
    height: nil,
    weight: 1.0,
    churn: nil,
    href: nil,
    meta: %{}
  ]

  @typedoc "A validated graph node."
  @type t :: %__MODULE__{
          id: String.t(),
          label: String.t(),
          kind: atom() | String.t() | nil,
          cluster: String.t() | nil,
          width: float() | nil,
          height: float() | nil,
          weight: float(),
          churn: float() | nil,
          href: String.t() | nil,
          meta: map()
        }

  @typedoc "Node validation failure reasons."
  @type validation_error ::
          {:invalid_node_id, term()}
          | {:invalid_label, term()}
          | {:budget_exceeded, :max_label_bytes, non_neg_integer(), pos_integer()}
          | {:invalid_kind, term()}
          | {:invalid_cluster_id, term()}
          | {:invalid_dimension, :width | :height, term()}
          | {:invalid_weight, term()}
          | {:invalid_churn, term()}
          | {:unsafe_href, term()}
          | {:invalid_meta, term()}
          | {:invalid_attrs, term()}

  @doc """
  Builds and validates a node from an identifier and optional attributes.

  Attributes may be passed as a keyword list or a map with atom keys. Numeric
  values are validated against safe bounds before float conversion, so error
  tuples preserve the caller's original value.
  """
  @spec new(String.t(), keyword() | map()) :: {:ok, t()} | {:error, validation_error()}
  def new(id, attrs \\ []) do
    with {:ok, map} <- normalize_attrs(attrs),
         :ok <- validate_id(id),
         {:ok, label} <- resolve_label(id, Map.get(map, :label)),
         :ok <- validate_kind(Map.get(map, :kind)),
         :ok <- validate_cluster(Map.get(map, :cluster)),
         {:ok, width} <- validate_opt_dimension(:width, Map.get(map, :width)),
         {:ok, height} <- validate_opt_dimension(:height, Map.get(map, :height)),
         {:ok, weight} <- validate_weight(Map.get(map, :weight, 1.0)),
         {:ok, churn} <- validate_opt_churn(Map.get(map, :churn)),
         {:ok, href} <- validate_opt_href(Map.get(map, :href)),
         :ok <- validate_meta(Map.get(map, :meta, %{}), Budget.max_label_bytes()) do
      {:ok,
       %__MODULE__{
         id: id,
         label: label,
         kind: Map.get(map, :kind),
         cluster: Map.get(map, :cluster),
         width: width,
         height: height,
         weight: weight,
         churn: churn,
         href: href,
         meta: Map.get(map, :meta, %{})
       }}
    end
  end

  @doc "Validates a node struct against default or custom budgets."
  @spec validate(t(), Budget.t()) :: :ok | {:error, validation_error()}
  def validate(node, budget \\ Budget.default())

  def validate(%__MODULE__{} = node, %Budget{} = budget) do
    with :ok <- validate_id(node.id, budget.max_id_bytes),
         :ok <- validate_label(node.label, budget.max_label_bytes),
         :ok <- validate_kind(node.kind),
         :ok <- validate_cluster(node.cluster, budget.max_id_bytes),
         {:ok, _w} <- validate_opt_dimension(:width, node.width),
         {:ok, _h} <- validate_opt_dimension(:height, node.height),
         {:ok, _wt} <- validate_weight(node.weight),
         {:ok, _ch} <- validate_opt_churn(node.churn),
         {:ok, _href} <- validate_opt_href(node.href) do
      validate_meta(node.meta, budget.max_label_bytes)
    end
  end

  def validate(%__MODULE__{}, other), do: {:error, {:invalid_option, :budget, other}}
  def validate(other, _budget), do: {:error, {:invalid_node, other}}

  @doc """
  Derives a safe explorer link from a trusted route prefix and a component ID.

  Encodes the component ID as a single path segment so slashes, query delimiters
  and reserved characters cannot alter the target URL. The IDs `"."` and `".."`
  are rejected because URL resolution treats them as dot segments that would leave
  the route. `base_path` must be an absolute path of unreserved-character
  segments without dot segments, query or fragment.
  """
  @spec component_href(String.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def component_href(component_id, base_path \\ "/components") do
    valid_component? =
      is_binary(component_id) and byte_size(component_id) > 0 and String.valid?(component_id) and
        component_id not in [".", ".."]

    if valid_component? and valid_base_path?(base_path) do
      trimmed_base = String.trim_trailing(base_path, "/")
      encoded = URI.encode(component_id, &URI.char_unreserved?/1)
      href = trimmed_base <> "/" <> encoded
      validate_href(href)
    else
      {:error, {:unsafe_href, {base_path, component_id}}}
    end
  end

  defp valid_base_path?(path) when is_binary(path) do
    String.starts_with?(path, "/") and Regex.match?(~r/\A(\/[A-Za-z0-9_~.-]+)*\/?\z/, path) and
      path |> String.split("/", trim: true) |> Enum.all?(&(&1 not in [".", ".."]))
  end

  defp valid_base_path?(_other), do: false

  @doc """
  Validates `href` and returns `{:ok, canonical}` when it is safe to emit in SVG.

  Rejects backslashes, ASCII whitespace, control characters, Unicode noncharacters
  stripped by XML serialization, protocol-relative URLs (`//...`), and schemes
  other than `http` and `https`. Guarantees the emitted SVG attribute matches the
  validated URL with no character stripping after validation.
  """
  @spec validate_href(term()) :: {:ok, String.t()} | {:error, {:unsafe_href, term()}}
  def validate_href(href) when is_binary(href) do
    cond do
      byte_size(href) == 0 or byte_size(href) > 2_048 ->
        {:error, {:unsafe_href, href}}

      not String.valid?(href) ->
        {:error, {:unsafe_href, href}}

      String.contains?(href, "\\") ->
        {:error, {:unsafe_href, href}}

      has_disallowed_url_chars?(href) ->
        {:error, {:unsafe_href, href}}

      Label.normalize(href) != href ->
        {:error, {:unsafe_href, href}}

      allowed_url_form?(href) ->
        {:ok, href}

      true ->
        {:error, {:unsafe_href, href}}
    end
  end

  def validate_href(other), do: {:error, {:unsafe_href, other}}

  @doc "Returns true when `href` passes `validate_href/1`."
  @spec safe_href?(term()) :: boolean()
  def safe_href?(href) do
    match?({:ok, _}, validate_href(href))
  end

  defp allowed_url_form?(href) do
    cond do
      String.starts_with?(href, "#") ->
        byte_size(href) > 1

      String.starts_with?(href, "/") ->
        not String.starts_with?(href, "//")

      true ->
        case String.split(href, ":", parts: 2) do
          [scheme, rest] ->
            lower = String.downcase(scheme)
            lower in ["http", "https"] and valid_http_authority?(rest)

          [_relative_path] ->
            true
        end
    end
  end

  defp valid_http_authority?(<<"//", rest::binary>>) when byte_size(rest) > 0 do
    case String.split(rest, "/", parts: 2) do
      [host | _] -> byte_size(host) > 0
      _ -> false
    end
  end

  defp valid_http_authority?(_other), do: false

  defp has_disallowed_url_chars?(<<>>), do: false

  defp has_disallowed_url_chars?(<<cp::utf8, rest::binary>>) do
    disallowed? =
      cp <= 0x20 or cp == 0x7F or (cp >= 0x80 and cp <= 0x9F) or
        (cp >= 0xFDD0 and cp <= 0xFDEF) or rem(cp, 0x10000) >= 0xFFFE

    if disallowed?, do: true, else: has_disallowed_url_chars?(rest)
  end

  defp has_disallowed_url_chars?(_invalid), do: true

  defp normalize_attrs(attrs) when is_map(attrs), do: {:ok, attrs}

  defp normalize_attrs(attrs) when is_list(attrs) do
    if Keyword.keyword?(attrs) do
      {:ok, Map.new(attrs)}
    else
      {:error, {:invalid_attrs, attrs}}
    end
  end

  defp normalize_attrs(other), do: {:error, {:invalid_attrs, other}}

  defp resolve_label(id, nil), do: {:ok, id}

  defp resolve_label(_id, label) do
    with :ok <- validate_label(label, Budget.max_label_bytes()) do
      {:ok, label}
    end
  end

  defp validate_id(id, max_bytes \\ Budget.max_id_bytes()) do
    if Budget.valid_id?(id, max_bytes), do: :ok, else: {:error, {:invalid_node_id, id}}
  end

  defp validate_label(label, max_bytes) when is_binary(label) do
    cond do
      not String.valid?(label) ->
        {:error, {:invalid_label, label}}

      byte_size(label) > max_bytes ->
        {:error, {:budget_exceeded, :max_label_bytes, byte_size(label), max_bytes}}

      true ->
        :ok
    end
  end

  defp validate_label(other, _max_bytes), do: {:error, {:invalid_label, other}}

  defp validate_kind(nil), do: :ok

  defp validate_kind(kind) when is_atom(kind) do
    if Budget.valid_id?(Atom.to_string(kind), 128) do
      :ok
    else
      {:error, {:invalid_kind, kind}}
    end
  end

  defp validate_kind(kind) do
    if Budget.valid_id?(kind, 128), do: :ok, else: {:error, {:invalid_kind, kind}}
  end

  defp validate_cluster(cluster, max_bytes \\ Budget.max_id_bytes())
  defp validate_cluster(nil, _max_bytes), do: :ok

  defp validate_cluster(cluster, max_bytes) do
    if Budget.valid_id?(cluster, max_bytes) do
      :ok
    else
      {:error, {:invalid_cluster_id, cluster}}
    end
  end

  defp validate_opt_dimension(_field, nil), do: {:ok, nil}

  defp validate_opt_dimension(field, value) do
    Budget.positive_float(value, Budget.max_dimension(), {:invalid_dimension, field, value})
  end

  defp validate_weight(value) do
    Budget.bounded_float(value, 0, Budget.max_weight(), {:invalid_weight, value})
  end

  defp validate_opt_churn(nil), do: {:ok, nil}

  defp validate_opt_churn(value) do
    Budget.bounded_float(value, 0, Budget.max_churn(), {:invalid_churn, value})
  end

  defp validate_opt_href(nil), do: {:ok, nil}
  defp validate_opt_href(href), do: validate_href(href)

  # `meta.subtitle` is rendered under the label, so it shares the label budget.
  defp validate_meta(%{subtitle: subtitle}, max_bytes) when not is_nil(subtitle) do
    validate_label(subtitle, max_bytes)
  end

  defp validate_meta(meta, _max_bytes) when is_map(meta), do: :ok
  defp validate_meta(other, _max_bytes), do: {:error, {:invalid_meta, other}}
end
