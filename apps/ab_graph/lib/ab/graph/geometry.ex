defmodule AB.Graph.Geometry do
  @moduledoc """
  Pure 2D geometry helpers and deterministic number formatting for graph layouts.
  """

  @typedoc "A 2D coordinate in SVG user units."
  @type point :: {float(), float()}

  @typedoc "An axis-aligned bounding rectangle."
  @type rect :: %{x: float(), y: float(), width: float(), height: float()}

  @epsilon 1.0e-9
  # Inputs beyond this magnitude could overflow when squared or summed.
  @max_abs 1.0e150

  defguardp is_coord(v) when is_number(v) and v < @max_abs and v > -@max_abs

  defguardp is_rect(r)
            when is_map(r) and is_coord(:erlang.map_get(:x, r)) and
                   is_coord(:erlang.map_get(:y, r)) and is_coord(:erlang.map_get(:width, r)) and
                   is_coord(:erlang.map_get(:height, r))

  @doc "Returns the center point of `rect`."
  @spec center(rect()) :: point() | {:error, term()}
  def center(rect) when is_rect(rect) do
    {rect.x + rect.width / 2.0, rect.y + rect.height / 2.0}
  end

  def center(other), do: {:error, {:invalid_argument, :center, other}}

  @doc "Returns the Euclidean distance between two points."
  @spec distance(point(), point()) :: float() | {:error, term()}
  def distance({x1, y1}, {x2, y2})
      when is_coord(x1) and is_coord(y1) and is_coord(x2) and is_coord(y2) do
    dx = x2 - x1
    dy = y2 - y1
    :math.sqrt(max(dx * dx + dy * dy, 0.0))
  end

  def distance(a, b), do: {:error, {:invalid_argument, :distance, {a, b}}}

  @doc "Returns the smallest bounding rectangle enclosing all `rects`."
  @spec bounds_of_rects([rect()]) :: rect() | {:error, term()}
  def bounds_of_rects([]), do: %{x: 0.0, y: 0.0, width: 0.0, height: 0.0}

  def bounds_of_rects([first | rest] = rects) do
    if Enum.all?(rects, &rect?/1) do
      do_bounds(first, rest)
    else
      {:error, {:invalid_argument, :bounds_of_rects, rects}}
    end
  end

  def bounds_of_rects(other), do: {:error, {:invalid_argument, :bounds_of_rects, other}}

  defp rect?(r) when is_rect(r), do: true
  defp rect?(_other), do: false

  defp point?({x, y}) when is_coord(x) and is_coord(y), do: true
  defp point?(_other), do: false

  defp points?(list), do: is_list(list) and Enum.all?(list, &point?/1)

  defp do_bounds(first, rest) do
    init = {first.x, first.y, first.x + first.width, first.y + first.height}

    {min_x, min_y, max_x, max_y} =
      Enum.reduce(rest, init, fn rect, {ax, ay, bx, by} ->
        {
          min(ax, rect.x),
          min(ay, rect.y),
          max(bx, rect.x + rect.width),
          max(by, rect.y + rect.height)
        }
      end)

    %{
      x: min_x * 1.0,
      y: min_y * 1.0,
      width: max(max_x - min_x, 0.0) * 1.0,
      height: max(max_y - min_y, 0.0) * 1.0
    }
  end

  @doc "Expands `rect` equally on all four sides by `padding`."
  @spec pad_rect(rect(), number()) :: rect() | {:error, term()}
  def pad_rect(rect, padding), do: pad_rect(rect, padding, padding, padding, padding)

  @doc "Expands `rect` by explicit top, right, bottom and left padding."
  @spec pad_rect(rect(), number(), number(), number(), number()) :: rect() | {:error, term()}
  def pad_rect(rect, top, right, bottom, left)
      when is_rect(rect) and is_coord(top) and is_coord(right) and is_coord(bottom) and
             is_coord(left) do
    %{x: x, y: y, width: w, height: h} = rect

    %{
      x: (x - left) * 1.0,
      y: (y - top) * 1.0,
      width: max(w + left + right, 0.0) * 1.0,
      height: max(h + top + bottom, 0.0) * 1.0
    }
  end

  def pad_rect(rect, top, right, bottom, left),
    do: {:error, {:invalid_argument, :pad_rect, {rect, top, right, bottom, left}}}

  @doc """
  Clips the ray from the center of `rect` toward `target` to the rectangle border.

  If `target` is inside `rect` or coincides with the center, returns the clipped
  point without dividing by zero.
  """
  @spec clip_to_rect(rect(), point()) :: point() | {:error, term()}
  def clip_to_rect(rect, {tx, ty}) when is_rect(rect) and is_coord(tx) and is_coord(ty) do
    %{x: x, y: y, width: width, height: height} = rect
    cx = x + width / 2.0
    cy = y + height / 2.0
    hw = width / 2.0
    hh = height / 2.0
    dx = tx - cx
    dy = ty - cy

    cond do
      hw <= @epsilon or hh <= @epsilon ->
        {cx, cy}

      abs(dx) <= @epsilon and abs(dy) <= @epsilon ->
        {cx, cy}

      true ->
        scale =
          cond do
            abs(dx) <= @epsilon -> hh / abs(dy)
            abs(dy) <= @epsilon -> hw / abs(dx)
            true -> min(hw / abs(dx), hh / abs(dy))
          end

        clamped = min(scale, 1.0)
        {cx + dx * clamped, cy + dy * clamped}
    end
  end

  def clip_to_rect(rect, target), do: {:error, {:invalid_argument, :clip_to_rect, {rect, target}}}

  @doc """
  Removes consecutive near-duplicate points and collinear intermediate waypoints.
  """
  @spec simplify_polyline([point()]) :: [point()] | {:error, term()}
  def simplify_polyline(points) do
    cond do
      not points?(points) -> {:error, {:invalid_argument, :simplify_polyline, points}}
      length(points) <= 2 -> points
      true -> points |> dedupe_points() |> drop_collinear()
    end
  end

  @doc """
  Returns `{midpoint, unit_normal}` at half the total arc length of `points`.
  """
  @spec polyline_midpoint([point()]) :: {point(), point()} | {:error, term()}
  def polyline_midpoint(points) do
    if points?(points) do
      do_midpoint(points)
    else
      {:error, {:invalid_argument, :polyline_midpoint, points}}
    end
  end

  defp do_midpoint([]), do: {{0.0, 0.0}, {0.0, -1.0}}
  defp do_midpoint([pt]), do: {pt, {0.0, -1.0}}

  defp do_midpoint(points) do
    segments =
      points
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.map(fn [p1, p2] -> {p1, p2, distance(p1, p2)} end)

    total = Enum.reduce(segments, 0.0, fn {_p1, _p2, len}, acc -> acc + len end)

    if total <= @epsilon do
      {hd(points), {0.0, -1.0}}
    else
      find_midpoint(segments, total / 2.0)
    end
  end

  @doc """
  Formats a number deterministically with up to two decimal places.

  Negative zero is normalized to `"0"` and trailing fractional zeros are dropped
  so SVG output is compact and identical across platforms.
  """
  @spec format_number(number()) :: String.t() | {:error, term()}
  def format_number(value) when is_coord(value) do
    rounded = Float.round(value * 1.0, 2)
    clean = if rounded == 0.0, do: 0.0, else: rounded

    clean
    |> :erlang.float_to_binary(decimals: 2)
    |> trim_fraction()
  end

  def format_number(other), do: {:error, {:invalid_argument, :format_number, other}}

  defp trim_fraction(binary) do
    len = byte_size(binary)

    cond do
      len >= 3 and binary_part(binary, len - 3, 3) == ".00" ->
        binary_part(binary, 0, len - 3)

      len >= 2 and :binary.at(binary, len - 1) == ?0 ->
        binary_part(binary, 0, len - 1)

      true ->
        binary
    end
  end

  defp dedupe_points([first | rest]) do
    Enum.reduce(rest, [first], fn pt, [prev | _] = acc ->
      if distance(prev, pt) < 0.01, do: acc, else: [pt | acc]
    end)
    |> Enum.reverse()
  end

  defp drop_collinear(points) when length(points) <= 2, do: points

  defp drop_collinear([first | rest]) do
    do_drop_collinear(first, rest, [first])
  end

  defp do_drop_collinear(_prev, [last], acc), do: Enum.reverse([last | acc])

  defp do_drop_collinear(prev, [curr, next | tail], acc) do
    if collinear?(prev, curr, next) do
      do_drop_collinear(prev, [next | tail], acc)
    else
      do_drop_collinear(curr, [next | tail], [curr | acc])
    end
  end

  defp collinear?({x1, y1}, {x2, y2}, {x3, y3}) do
    cross = abs((x2 - x1) * (y3 - y1) - (y2 - y1) * (x3 - x1))
    cross < 0.05
  end

  defp find_midpoint([{p1, p2, len}], remaining) do
    distance = min(max(remaining, 0.0), len)
    t = if len > 0.0, do: distance / len, else: 0.0
    interpolate_segment(p1, p2, t, len)
  end

  defp find_midpoint([{p1, p2, len} | rest], remaining) do
    if remaining <= len and len > 0.0 do
      interpolate_segment(p1, p2, remaining / len, len)
    else
      find_midpoint(rest, remaining - len)
    end
  end

  defp interpolate_segment({x1, y1}, {x2, y2}, t, len) do
    mid = {x1 + (x2 - x1) * t, y1 + (y2 - y1) * t}

    normal =
      if len <= @epsilon do
        {0.0, -1.0}
      else
        {-(y2 - y1) / len, (x2 - x1) / len}
      end

    {mid, normal}
  end
end
