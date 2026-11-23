defmodule AB.Process.Framer do
  @moduledoc false

  @bom <<0xEF, 0xBB, 0xBF>>
  @empty_line {[], 0}

  def feed(data, :bytes, _limit, _tail), do: {[{:data, data}], ""}

  def feed(data, format, limit, {:start, prefix}) do
    case prefix <> data do
      <<@bom, rest::binary>> -> split(rest, format, limit, @empty_line, [])
      partial when partial in ["", <<0xEF>>, <<0xEF, 0xBB>>] -> {[], {:start, partial}}
      rest -> split(rest, format, limit, @empty_line, [])
    end
  end

  def feed(data, format, limit, ""), do: split(data, format, limit, @empty_line, [])
  def feed(data, format, limit, tail), do: split(data, format, limit, tail, [])

  def finish("", _format, _limit), do: []
  def finish({:start, ""}, _format, _limit), do: []
  def finish({:start, prefix}, format, limit), do: [line(prefix, format, limit, false)]
  def finish({parts, _size}, format, limit), do: [line(materialize(parts), format, limit, false)]
  def finish(binary, format, limit), do: [line(binary, format, limit, false)]

  defp split(data, format, limit, tail, acc) do
    case :binary.split(data, "\n") do
      [fragment] ->
        case append(tail, fragment, limit) do
          {:ok, @empty_line} -> {Enum.reverse(acc), ""}
          {:ok, tail} -> {Enum.reverse(acc), tail}
          :error -> {Enum.reverse(acc, [{:error, :line_limit}]), ""}
        end

      [fragment, rest] ->
        with {:ok, {parts, _size}} <- append(tail, fragment, limit),
             event when elem(event, 0) != :error <- line(materialize(parts), format, limit, true) do
          split(rest, format, limit, @empty_line, [event | acc])
        else
          :error -> {Enum.reverse(acc, [{:error, :line_limit}]), ""}
          {:error, _} = error -> {Enum.reverse(acc, [error]), ""}
        end
    end
  end

  defp append(tail, "", _limit), do: {:ok, tail}

  defp append({parts, size}, data, limit) do
    total = size + byte_size(data)

    if total <= limit or (total == limit + 1 and :binary.last(data) == 13) do
      # Copy only this fragment so a partial line does not pin entire TCP chunks.
      {:ok, {[:binary.copy(data) | parts], total}}
    else
      :error
    end
  end

  defp materialize(parts), do: parts |> Enum.reverse() |> IO.iodata_to_binary()

  defp line(data, format, limit, terminated?) do
    size = byte_size(data)

    data =
      if terminated? and size > 0 and :binary.last(data) == 13,
        do: binary_part(data, 0, size - 1),
        else: data

    cond do
      byte_size(data) > limit -> {:error, :line_limit}
      format == :lines -> {:line, data}
      true -> decode(data)
    end
  end

  defp decode(data) do
    case JSON.decode(data) do
      {:ok, value} -> {:json, value}
      {:error, _} -> {:error, :invalid_json}
    end
  end
end
