defmodule AB.Graph.SVG do
  @moduledoc """
  Deterministic SVG 2 renderer for `AB.Graph.Layout.Result`.

  Targets modern browsers and embedded web views (`href` on `<a>` and
  `orient="auto-start-reverse"` on `<marker>`). Produces self-contained SVG with
  scoped styles and marker identifiers (so light and dark diagrams can coexist
  on the same page), stable element ordering, normalized decimal formatting,
  LF line endings, XML escaping, validated links and bounded byte output.

  Renderer styling options (`:font_family`, `:class`, `:id_prefix`) belong on
  the trusted side of the explorer API and are strictly validated.
  """

  alias AB.Graph.Budget
  alias AB.Graph.Geometry
  alias AB.Graph.Label
  alias AB.Graph.Layout.PositionedCluster
  alias AB.Graph.Layout.PositionedNode
  alias AB.Graph.Layout.Result
  alias AB.Graph.Layout.RoutedEdge

  @themes [:light, :dark]
  @default_font "ui-monospace, SFMono-Regular, Menlo, Consolas, monospace"

  @doc """
  Renders `result` into a deterministic SVG document string.

  The result is checked with `AB.Graph.Layout.Result.validate/2` first. Output
  is produced element by element and rendering stops as soon as the running
  size passes the byte ceiling, so an oversized diagram is rejected without
  building the full document.

  Options:

    * `:theme` - `:light` (default) or `:dark`
    * `:title` - optional accessible `<title>` element text
    * `:id_prefix` - root `<svg id>` and marker prefix. The default is
      `"ab-graph-"` followed by a hash of the result, theme and class, so
      different diagrams and themes never share identifiers. Pages that inline
      the same diagram more than once must pass a distinct prefix per instance.
    * `:class` - CSS class prefix on elements (default `"ab-graph"`)
    * `:font_family` - safe comma-separated font stack
    * `:font_size` - base label font size in user units (default `12`)
    * `:show_edge_labels` - boolean, default `true`
    * `:show_cluster_labels` - boolean, default `true`
    * `:show_arrows` - boolean, default `true`
    * `:heatmap` - boolean, default `true` for `:treemap` and `false` otherwise
    * `:budget` / `:max_svg_bytes` - output byte ceiling (default 16 MiB);
      `:budget` / `:max_label_bytes` also bounds labels, subtitles and the title
  """
  @spec render(Result.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def render(result, opts \\ [])

  def render(%Result{} = result, opts) when is_list(opts) do
    with {:ok, budget} <- Budget.from_opts(opts),
         {:ok, config} <- parse_opts(result, opts, budget),
         :ok <- Result.validate(result, budget) do
      result
      |> svg_chunks(config)
      |> collect_bounded(config.max_svg_bytes)
    end
  end

  def render(%Result{}, opts), do: {:error, {:invalid_options, opts}}
  def render(other, _opts), do: {:error, {:invalid_result, :result, other}}

  defp collect_bounded(chunks, max_bytes) do
    chunks
    |> Enum.reduce_while({[], 0}, fn chunk, {acc, size} ->
      next_size = size + IO.iodata_length(chunk)

      if next_size > max_bytes do
        {:halt, {:error, {:budget_exceeded, :max_svg_bytes, next_size, max_bytes}}}
      else
        {:cont, {[acc, chunk], next_size}}
      end
    end)
    |> case do
      {:error, _reason} = error -> error
      {iodata, _size} -> {:ok, IO.iodata_to_binary(iodata)}
    end
  end

  # A lazy stream of document chunks, at most one element each, so the byte
  # ceiling is enforced before later elements are rendered.
  defp svg_chunks(result, config) do
    w = fmt(max(result.width, 0.0))
    h = fmt(max(result.height, 0.0))
    theme_class = "#{config.class} #{config.class}--#{config.theme}"
    scope_id = config.id_prefix
    marker_id = "#{scope_id}-arrow"

    clusters = Enum.sort_by(result.clusters, fn c -> {c.depth, c.id} end)
    edges = Enum.sort_by(result.edges, fn e -> e.id end)
    nodes = Enum.sort_by(result.nodes, fn n -> n.id end)
    has_directed? = config.show_arrows and Enum.any?(edges, & &1.directed)
    layout_str = Atom.to_string(result.layout)
    layout = result.layout
    cls = config.class

    parts = [
      ~s(<svg id="#{scope_id}" xmlns="http://www.w3.org/2000/svg" class="#{theme_class}" ) <>
        ~s(viewBox="0 0 #{w} #{h}" width="#{w}" height="#{h}" ) <>
        ~s(data-layout="#{layout_str}" data-theme="#{config.theme}">),
      render_title(config.title),
      render_defs(marker_id, has_directed?, config),
      render_style(scope_id, config),
      render_background(w, h, config),
      {:group, "#{cls}-clusters", clusters, &render_cluster(&1, layout, config)},
      {:group, "#{cls}-edges", edges, &render_edge(&1, marker_id, config)},
      {:group, "#{cls}-nodes", nodes, &render_single_node(&1, layout, config, cls)},
      "</svg>\n"
    ]

    parts
    |> Enum.reject(fn part -> part == "" or match?({:group, _, [], _}, part) end)
    |> Stream.with_index()
    |> Stream.flat_map(fn {part, idx} ->
      separator = if idx > 0, do: ["\n"], else: []
      Stream.concat(separator, part_chunks(part))
    end)
  end

  defp part_chunks({:group, group_class, items, render_item}) do
    body =
      items
      |> Stream.with_index()
      |> Stream.map(fn
        {item, 0} -> render_item.(item)
        {item, _idx} -> ["\n", render_item.(item)]
      end)

    Stream.concat([[~s(  <g class="#{group_class}">\n)], body, ["\n  </g>"]])
  end

  defp part_chunks(text) when is_binary(text), do: [text]

  defp render_title(nil), do: ""
  defp render_title(title), do: "  <title>#{escape(title)}</title>"

  defp render_defs(_marker_id, false, _config), do: ""

  defp render_defs(marker_id, true, config) do
    p = palette(config.theme)

    [
      "  <defs>",
      ~s(    <marker id="#{marker_id}" viewBox="0 0 10 10" refX="9" refY="5" ) <>
        ~s(markerWidth="7" markerHeight="7" orient="auto-start-reverse">),
      ~s(      <path d="M 0 1 L 10 5 L 0 9 z" fill="#{p.edge}"/>),
      "    </marker>",
      "  </defs>"
    ]
    |> Enum.join("\n")
  end

  defp render_style(scope_id, config) do
    p = palette(config.theme)
    cls = config.class
    font = config.font_family
    fs = fmt(config.font_size)
    small_fs = fmt(max(config.font_size - 2.0, 9.0))
    sc = "##{scope_id}"

    base_rules = [
      "  <style>",
      "    #{sc} text { font-family: #{font}; font-size: #{fs}px; fill: #{p.text}; }",
      "    #{sc} .#{cls}-cluster-rect { fill: #{p.cluster_fill}; " <>
        "stroke: #{p.cluster_stroke}; stroke-width: 1; }",
      "    #{sc} .#{cls}-cluster-label { font-size: #{small_fs}px; " <>
        "font-weight: 600; fill: #{p.cluster_text}; }",
      "    #{sc} .#{cls}-edge-path { fill: none; stroke: #{p.edge}; stroke-width: 1.4; }",
      "    #{sc} .#{cls}-edge-path--reversed { stroke-dasharray: 4 3; }",
      "    #{sc} .#{cls}-edge-label { font-size: #{small_fs}px; " <>
        "fill: #{p.edge_text}; text-anchor: middle; }",
      "    #{sc} .#{cls}-node-rect { fill: #{p.node_fill}; " <>
        "stroke: #{p.node_stroke}; stroke-width: 1.2; }",
      "    #{sc} .#{cls}-node-rect--summary { fill: #{p.summary_fill}; " <>
        "stroke: #{p.summary_stroke}; stroke-dasharray: 3 2; }",
      "    #{sc} .#{cls}-node-label { text-anchor: middle; dominant-baseline: central; }",
      "    #{sc} .#{cls}-tile-label { font-size: #{small_fs}px; dominant-baseline: hanging; }"
    ]

    heat_rules =
      if config.heatmap do
        for bucket <- 0..4 do
          color = bucket_color(bucket, config.theme)
          "    #{sc} .#{cls}-node-rect.#{cls}-heat-#{bucket} { fill: #{color}; }"
        end
      else
        []
      end

    (base_rules ++ heat_rules ++ ["  </style>"])
    |> Enum.join("\n")
  end

  defp render_background(w, h, config) do
    p = palette(config.theme)
    cls = config.class

    ~s(  <rect class="#{cls}-bg" x="0" y="0" ) <>
      ~s(width="#{w}" height="#{h}" fill="#{p.bg}"/>)
  end

  defp render_cluster(%PositionedCluster{} = c, layout, config) do
    cls = config.class
    rx = if layout == :treemap, do: "2", else: "8"
    x = fmt(c.x)
    y = fmt(c.y)
    w = fmt(c.width)
    h = fmt(c.height)
    kind_attr = optional_attr("data-kind", c.kind)
    show_lbl? = config.show_cluster_labels and c.width >= 24.0 and c.height >= 16.0

    label_el =
      if show_lbl? do
        max_chars = max(trunc((c.width - 14.0) / max(config.font_size * 0.58, 1.0)), 3)
        text = Label.truncate(c.label, max_chars)
        lx = fmt(c.x + 8.0)
        ly = fmt(c.y + 15.0)

        ~s(      <text class="#{cls}-cluster-label" ) <>
          ~s(x="#{lx}" y="#{ly}">#{escape(text)}</text>)
      else
        nil
      end

    header =
      ~s(    <g class="#{cls}-cluster" data-cluster-id="#{escape_strict(c.id)}" ) <>
        ~s(data-depth="#{c.depth}"#{kind_attr}>)

    rect =
      ~s(      <rect class="#{cls}-cluster-rect" x="#{x}" y="#{y}" ) <>
        ~s(width="#{w}" height="#{h}" rx="#{rx}" ry="#{rx}"/>)

    [header, rect, label_el, "    </g>"]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp render_edge(%RoutedEdge{} = e, marker_id, config) do
    cls = config.class

    path_class =
      if e.reversed do
        "#{cls}-edge-path #{cls}-edge-path--reversed"
      else
        "#{cls}-edge-path"
      end

    marker_attr =
      if config.show_arrows and e.directed do
        ~s{ marker-end="url(##{marker_id})"}
      else
        ""
      end

    kind_attr = optional_attr("data-kind", e.kind)

    show_lbl? =
      config.show_edge_labels and is_binary(e.label) and e.label != "" and
        not is_nil(e.label_pos)

    label_el =
      if show_lbl? do
        {lx, ly} = e.label_pos
        text = Label.truncate(e.label, 40)

        ~s(      <text class="#{cls}-edge-label" ) <>
          ~s(x="#{fmt(lx)}" y="#{fmt(ly)}">#{escape(text)}</text>)
      else
        nil
      end

    header =
      ~s(    <g class="#{cls}-edge" data-edge-id="#{escape_strict(e.id)}" ) <>
        ~s(data-source="#{escape_strict(e.source)}" ) <>
        ~s(data-target="#{escape_strict(e.target)}"#{kind_attr}>)

    path =
      ~s(      <path class="#{path_class}" d="#{escape_strict(e.path_d)}"#{marker_attr}/>)

    [header, path, label_el, "    </g>"]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp render_single_node(%PositionedNode{} = n, layout, config, cls) do
    x = fmt(n.x)
    y = fmt(n.y)
    w = fmt(n.width)
    h = fmt(n.height)
    kind_attr = optional_attr("data-kind", n.kind)
    cluster_attr = optional_id_attr("data-cluster", n.cluster)
    heat_attr = if is_number(n.heat), do: ~s( data-heat="#{fmt(n.heat)}"), else: ""

    base_rect_class =
      if n.kind == :cluster_summary do
        "#{cls}-node-rect #{cls}-node-rect--summary"
      else
        "#{cls}-node-rect"
      end

    {rect_class, style_attr} =
      if config.heatmap and is_number(n.heat) do
        bucket = heat_bucket(n.heat)
        color = bucket_color(bucket, config.theme)
        {"#{base_rect_class} #{cls}-heat-#{bucket}", ~s( style="fill: #{color}")}
      else
        {base_rect_class, ""}
      end

    rx = if layout == :treemap, do: "2", else: "6"

    rect_el =
      ~s(      <rect class="#{rect_class}" x="#{x}" y="#{y}" width="#{w}" height="#{h}" ) <>
        ~s(rx="#{rx}" ry="#{rx}"#{style_attr}/>)

    label_el = render_node_label(n, layout, config, cls)

    inner = [rect_el, label_el] |> Enum.reject(&is_nil/1)

    wrapped_inner =
      case n.href do
        nil ->
          inner

        href ->
          # Validated href has no disallowed chars; escape only XML attribute delimiters.
          [~s(      <a href="#{escape_strict(href)}">)] ++
            Enum.map(inner, fn line -> "  " <> line end) ++
            ["      </a>"]
      end

    header =
      ~s(    <g class="#{cls}-node" data-node-id="#{escape_strict(n.id)}") <>
        "#{kind_attr}#{cluster_attr}#{heat_attr}>"

    ([header] ++ wrapped_inner ++ ["    </g>"])
    |> Enum.join("\n")
  end

  defp render_node_label(n, :treemap, config, cls) do
    if n.width < 28.0 or n.height < 16.0 do
      nil
    else
      char_w = max((config.font_size - 2.0) * 0.6, 5.0)
      max_chars = max(trunc((n.width - 10.0) / char_w), 2)
      text = Label.truncate(n.label, max_chars)
      lx = fmt(n.x + 5.0)
      ly = fmt(n.y + 5.0)
      ~s(      <text class="#{cls}-tile-label" x="#{lx}" y="#{ly}">#{escape(text)}</text>)
    end
  end

  defp render_node_label(n, _layout, config, cls) do
    label_lines =
      case Map.get(n.meta, :subtitle) do
        sub when is_binary(sub) and sub != "" ->
          Label.lines(n.label <> "\n" <> sub)

        _other ->
          Label.lines(n.label)
      end

    cx = fmt(n.x + n.width / 2.0)
    line_h = config.font_size * 1.35
    total_h = length(label_lines) * line_h
    start_y = n.y + (n.height - total_h) / 2.0 + line_h / 2.0
    max_chars = max(trunc((n.width - 12.0) / max(config.font_size * 0.56, 5.0)), 4)

    case label_lines do
      [single] ->
        text = Label.truncate(single, max_chars)

        ~s(      <text class="#{cls}-node-label" ) <>
          ~s(x="#{cx}" y="#{fmt(start_y)}">#{escape(text)}</text>)

      many ->
        tspans =
          many
          |> Enum.with_index()
          |> Enum.map(fn {line, idx} ->
            ty = fmt(start_y + idx * line_h)
            text = Label.truncate(line, max_chars)
            ~s(        <tspan x="#{cx}" y="#{ty}">#{escape(text)}</tspan>)
          end)

        open_tag = ~s(      <text class="#{cls}-node-label" x="#{cx}" y="#{fmt(start_y)}">)
        ([open_tag] ++ tspans ++ ["      </text>"]) |> Enum.join("\n")
    end
  end

  @doc "Maps a normalized heat value in `0.0..1.0` to a discrete bucket `0..4`."
  @spec heat_bucket(number()) :: 0 | 1 | 2 | 3 | 4 | {:error, term()}
  def heat_bucket(heat) when is_number(heat) do
    clamped = heat |> max(0.0) |> min(1.0)

    cond do
      clamped < 0.2 -> 0
      clamped < 0.4 -> 1
      clamped < 0.6 -> 2
      clamped < 0.8 -> 3
      true -> 4
    end
  end

  def heat_bucket(other), do: {:error, {:invalid_argument, :heat_bucket, other}}

  @doc "Maps a normalized heat value in `0.0..1.0` to a theme-aware hex color."
  @spec heat_color(number(), :light | :dark) :: String.t() | {:error, term()}
  def heat_color(heat, theme) when is_number(heat) and theme in @themes do
    bucket_color(heat_bucket(heat), theme)
  end

  def heat_color(heat, theme), do: {:error, {:invalid_argument, :heat_color, {heat, theme}}}

  defp bucket_color(0, :light), do: "#dbeafe"
  defp bucket_color(1, :light), do: "#bae6fd"
  defp bucket_color(2, :light), do: "#fde68a"
  defp bucket_color(3, :light), do: "#fdba74"
  defp bucket_color(4, :light), do: "#fca5a5"
  defp bucket_color(0, :dark), do: "#1e3a5f"
  defp bucket_color(1, :dark), do: "#164e63"
  defp bucket_color(2, :dark), do: "#713f12"
  defp bucket_color(3, :dark), do: "#9a3412"
  defp bucket_color(4, :dark), do: "#991b1b"

  defp palette(:light) do
    %{
      bg: "#ffffff",
      text: "#111827",
      cluster_fill: "#f8fafc",
      cluster_stroke: "#94a3b8",
      cluster_text: "#334155",
      edge: "#64748b",
      edge_text: "#475569",
      node_fill: "#f1f5f9",
      node_stroke: "#475569",
      summary_fill: "#e0f2fe",
      summary_stroke: "#0284c7"
    }
  end

  defp palette(:dark) do
    %{
      bg: "#0f172a",
      text: "#f1f5f9",
      cluster_fill: "#1e293b",
      cluster_stroke: "#475569",
      cluster_text: "#cbd5e1",
      edge: "#94a3b8",
      edge_text: "#cbd5e1",
      node_fill: "#1e293b",
      node_stroke: "#94a3b8",
      summary_fill: "#0c4a6e",
      summary_stroke: "#38bdf8"
    }
  end

  defp optional_attr(_name, nil), do: ""

  defp optional_attr(name, val) when is_atom(val) do
    ~s( #{name}="#{escape_strict(Atom.to_string(val))}")
  end

  defp optional_attr(name, val) when is_binary(val) do
    ~s( #{name}="#{escape_strict(val)}")
  end

  defp optional_id_attr(_name, nil), do: ""
  defp optional_id_attr(name, val) when is_binary(val), do: ~s( #{name}="#{escape_strict(val)}")

  defp parse_opts(result, opts, budget) do
    default_heatmap = result.layout == :treemap

    with {:ok, theme} <- validate_theme(Keyword.get(opts, :theme, :light)),
         {:ok, title} <-
           validate_opt_string(:title, Keyword.get(opts, :title), budget.max_label_bytes),
         {:ok, class} <- validate_identifier(:class, Keyword.get(opts, :class, "ab-graph")),
         {:ok, id_prefix} <-
           resolve_id_prefix(Keyword.get(opts, :id_prefix), result, theme, class),
         {:ok, font_family} <-
           validate_font_family(Keyword.get(opts, :font_family, @default_font)),
         {:ok, font_size} <-
           Budget.positive_float(
             Keyword.get(opts, :font_size, 12.0),
             256.0,
             {:invalid_option, :font_size, Keyword.get(opts, :font_size, 12.0)}
           ),
         {:ok, show_edge_labels} <-
           validate_bool(:show_edge_labels, Keyword.get(opts, :show_edge_labels, true)),
         {:ok, show_cluster_labels} <-
           validate_bool(:show_cluster_labels, Keyword.get(opts, :show_cluster_labels, true)),
         {:ok, show_arrows} <-
           validate_bool(:show_arrows, Keyword.get(opts, :show_arrows, true)),
         {:ok, heatmap} <-
           validate_bool(:heatmap, Keyword.get(opts, :heatmap, default_heatmap)) do
      {:ok,
       %{
         theme: theme,
         title: title,
         id_prefix: id_prefix,
         class: class,
         font_family: font_family,
         font_size: font_size,
         show_edge_labels: show_edge_labels,
         show_cluster_labels: show_cluster_labels,
         show_arrows: show_arrows,
         heatmap: heatmap,
         max_svg_bytes: budget.max_svg_bytes
       }}
    end
  end

  # phash2 is portable across architectures and ERTS versions and hashes the
  # term in place, so the default prefix is deterministic on every OS without
  # serializing the whole result.
  defp resolve_id_prefix(nil, result, theme, class) do
    hash = :erlang.phash2({result, theme, class}, 4_294_967_296)
    {:ok, "ab-graph-" <> String.pad_leading(Integer.to_string(hash, 16), 8, "0")}
  end

  defp resolve_id_prefix(prefix, _result, _theme, _class) do
    validate_identifier(:id_prefix, prefix)
  end

  defp validate_theme(theme) when theme in @themes, do: {:ok, theme}
  defp validate_theme(other), do: {:error, {:invalid_option, :theme, other}}

  defp validate_opt_string(_key, nil, _max_bytes), do: {:ok, nil}

  defp validate_opt_string(key, val, max_bytes) when is_binary(val) do
    cond do
      not String.valid?(val) ->
        {:error, {:invalid_option, key, val}}

      byte_size(val) > max_bytes ->
        {:error, {:budget_exceeded, :max_label_bytes, byte_size(val), max_bytes}}

      true ->
        {:ok, val}
    end
  end

  defp validate_opt_string(key, other, _max_bytes), do: {:error, {:invalid_option, key, other}}

  # Restricts CSS font-family to plain family names, commas, single-line spaces and hyphens.
  defp validate_font_family(val) when is_binary(val) and byte_size(val) > 0 do
    valid? =
      String.valid?(val) and Regex.match?(~r/\A[A-Za-z0-9_, -]+\z/, val) and
        String.trim(val) != ""

    if valid? do
      {:ok, val}
    else
      {:error, {:invalid_option, :font_family, val}}
    end
  end

  defp validate_font_family(other), do: {:error, {:invalid_option, :font_family, other}}

  # \A and \z (not ^ and $) so a trailing newline can never pass.
  defp validate_identifier(key, val) when is_binary(val) and byte_size(val) <= 64 do
    if Regex.match?(~r/\A[A-Za-z][A-Za-z0-9_-]*\z/, val) do
      {:ok, val}
    else
      {:error, {:invalid_option, key, val}}
    end
  end

  defp validate_identifier(key, other), do: {:error, {:invalid_option, key, other}}

  defp validate_bool(_key, val) when is_boolean(val), do: {:ok, val}
  defp validate_bool(key, val), do: {:error, {:invalid_option, key, val}}

  defp escape(text), do: Label.escape_xml(text)

  # Escapes XML delimiters without stripping characters (inputs are already validated).
  defp escape_strict(text) when is_binary(text) do
    text
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
    |> String.replace("'", "&#39;")
  end

  defp fmt(num), do: Geometry.format_number(num)
end
