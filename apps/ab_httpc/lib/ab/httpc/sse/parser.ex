defmodule AB.HTTPC.SSE.Parser do
  @moduledoc """
  Pure incremental Server-Sent Events (SSE) parser.

  Implements the WHATWG HTML Living Standard event-stream grammar:

    * Handles arbitrary chunk boundaries, including CRLF (`\\r\\n`) and multi-byte
      UTF-8 sequences split across chunks.
    * Supports `\\r\\n`, `\\n`, and bare `\\r` line endings.
    * Strips an optional leading UTF-8 BOM (`0xEF 0xBB 0xBF`), even when split
      across chunks.
    * Ignores comment lines beginning with `":"`.
    * Joins multiple `data:` lines within one event with `"\\n"`.
    * Preserves `id:` across subsequent events (ignoring values containing NUL).
    * Parses non-negative ASCII-digit `retry:` values.
    * Enforces `:max_line_bytes` and `:max_event_bytes` bounds so hostile or
      runaway streams cannot exhaust memory (weather W9).
  """

  alias AB.HTTPC.SSE.Event

  @default_max_line_bytes 1_048_576
  @default_max_event_bytes 4_194_304

  @type option ::
          {:max_line_bytes, pos_integer()}
          | {:max_event_bytes, pos_integer()}
          | {:validate_utf8, boolean()}

  @type parse_error ::
          {:line_too_long, pos_integer(), pos_integer()}
          | {:event_too_large, pos_integer(), pos_integer()}
          | :invalid_utf8

  @type t :: %__MODULE__{
          bom_state: :pending | :done,
          bom_buf: binary(),
          line_buf: binary(),
          pending_cr?: boolean(),
          event_type: String.t() | nil,
          data_lines: [String.t()],
          last_event_id: String.t() | nil,
          event_retry: non_neg_integer() | nil,
          last_retry: non_neg_integer() | nil,
          event_bytes: non_neg_integer(),
          comment_count: non_neg_integer(),
          max_line_bytes: pos_integer(),
          max_event_bytes: pos_integer(),
          validate_utf8: boolean()
        }

  defstruct bom_state: :pending,
            bom_buf: "",
            line_buf: "",
            pending_cr?: false,
            event_type: nil,
            data_lines: [],
            last_event_id: nil,
            event_retry: nil,
            last_retry: nil,
            event_bytes: 0,
            comment_count: 0,
            max_line_bytes: @default_max_line_bytes,
            max_event_bytes: @default_max_event_bytes,
            validate_utf8: true

  @doc "Returns the default maximum length for a single SSE line (1 MiB)."
  @spec default_max_line_bytes() :: pos_integer()
  def default_max_line_bytes, do: @default_max_line_bytes

  @doc "Returns the default maximum accumulated payload size for one SSE event (4 MiB)."
  @spec default_max_event_bytes() :: pos_integer()
  def default_max_event_bytes, do: @default_max_event_bytes

  @doc """
  Creates a new SSE parser state.

  Options:

    * `:max_line_bytes` - maximum bytes per line before returning an error
      (default `1_048_576`).
    * `:max_event_bytes` - maximum bytes per event payload before returning an
      error (default `4_194_304`).
    * `:validate_utf8` - when `true` (default), rejects complete lines that are
      not valid UTF-8.
  """
  @spec new([option()]) :: t()
  def new(opts \\ []) when is_list(opts) do
    opts =
      Keyword.validate!(opts,
        max_line_bytes: @default_max_line_bytes,
        max_event_bytes: @default_max_event_bytes,
        validate_utf8: true
      )

    max_line = opts[:max_line_bytes]
    max_event = opts[:max_event_bytes]
    validate_utf8 = opts[:validate_utf8]

    unless is_integer(max_line) and max_line > 0 do
      raise ArgumentError, "invalid :max_line_bytes: #{inspect(max_line)}"
    end

    unless is_integer(max_event) and max_event > 0 do
      raise ArgumentError, "invalid :max_event_bytes: #{inspect(max_event)}"
    end

    unless is_boolean(validate_utf8) do
      raise ArgumentError, "invalid :validate_utf8: #{inspect(validate_utf8)}"
    end

    %__MODULE__{
      max_line_bytes: max_line,
      max_event_bytes: max_event,
      validate_utf8: validate_utf8
    }
  end

  @doc """
  Feeds a binary chunk into the parser and returns `{:ok, events, next_parser}`
  or `{:error, reason}`.
  """
  @spec feed(t(), binary()) :: {:ok, [Event.t()], t()} | {:error, parse_error()}
  def feed(%__MODULE__{} = parser, chunk) when is_binary(chunk) do
    case feed_partial(parser, chunk) do
      {:ok, events, next_parser} -> {:ok, events, next_parser}
      {:error, reason, _partial_events} -> {:error, reason}
    end
  end

  @doc """
  Feeds a binary chunk and preserves any valid events parsed before a malformed
  line in the same chunk: returns `{:ok, events, next_parser}` or
  `{:error, reason, partial_events}`.
  """
  @spec feed_partial(t(), binary()) ::
          {:ok, [Event.t()], t()} | {:error, parse_error(), [Event.t()]}
  def feed_partial(%__MODULE__{} = parser, <<>>), do: {:ok, [], parser}

  def feed_partial(%__MODULE__{} = parser, chunk) when is_binary(chunk) do
    case consume_bom(parser, chunk) do
      {:pending, next_parser} ->
        {:ok, [], next_parser}

      {:ready, data, next_parser} ->
        feed_ready(next_parser, data)
    end
  end

  @doc """
  Finalizes parsing on clean end-of-stream.

  Per the WHATWG SSE specification, an incomplete trailing event without a
  terminating blank line is discarded.
  """
  @spec finish(t()) :: {:ok, [Event.t()], t()}
  def finish(%__MODULE__{} = parser) do
    next_parser = %{
      parser
      | bom_state: :done,
        bom_buf: "",
        line_buf: "",
        pending_cr?: false,
        event_type: nil,
        data_lines: [],
        event_retry: nil,
        event_bytes: 0
    }

    {:ok, [], next_parser}
  end

  @doc "Returns `true` if the parser holds un-dispatched bytes or fields."
  @spec has_pending?(t()) :: boolean()
  def has_pending?(%__MODULE__{} = parser) do
    parser.bom_buf != "" or
      parser.line_buf != "" or
      parser.data_lines != [] or
      parser.event_type != nil
  end

  defp consume_bom(%__MODULE__{bom_state: :done} = parser, chunk) do
    {:ready, chunk, parser}
  end

  defp consume_bom(%__MODULE__{bom_state: :pending, bom_buf: bom_buf} = parser, chunk) do
    combined = if bom_buf == "", do: chunk, else: bom_buf <> chunk

    case combined do
      <<0xEF, 0xBB, 0xBF, rest::binary>> ->
        {:ready, rest, %{parser | bom_state: :done, bom_buf: ""}}

      <<0xEF>> ->
        {:pending, %{parser | bom_buf: combined}}

      <<0xEF, 0xBB>> ->
        {:pending, %{parser | bom_buf: combined}}

      other ->
        {:ready, other, %{parser | bom_state: :done, bom_buf: ""}}
    end
  end

  defp feed_ready(parser, <<>>), do: {:ok, [], parser}

  defp feed_ready(%__MODULE__{pending_cr?: true} = parser, <<?\n, rest::binary>>) do
    feed_ready(%{parser | pending_cr?: false}, rest)
  end

  defp feed_ready(%__MODULE__{pending_cr?: true} = parser, data) do
    feed_ready(%{parser | pending_cr?: false}, data)
  end

  defp feed_ready(parser, data) do
    scan_lines(data, 0, 0, byte_size(data), parser, [])
  end

  defp scan_lines(data, start, offset, len, parser, rev_events) when offset >= len do
    tail_len = len - start
    total_len = byte_size(parser.line_buf) + tail_len

    if total_len > parser.max_line_bytes do
      {:error, {:line_too_long, total_len, parser.max_line_bytes}, Enum.reverse(rev_events)}
    else
      line_buf = append_slice(parser.line_buf, data, start, tail_len)
      {:ok, Enum.reverse(rev_events), %{parser | line_buf: line_buf}}
    end
  end

  defp scan_lines(data, start, offset, len, parser, rev_events) do
    case :binary.at(data, offset) do
      ?\n ->
        with {:ok, next_parser, rev_events} <-
               complete_line(data, start, offset - start, parser, rev_events) do
          scan_lines(data, offset + 1, offset + 1, len, next_parser, rev_events)
        end

      ?\r ->
        with {:ok, next_parser, rev_events} <-
               complete_line(data, start, offset - start, parser, rev_events) do
          cond do
            offset + 1 < len and :binary.at(data, offset + 1) == ?\n ->
              scan_lines(data, offset + 2, offset + 2, len, next_parser, rev_events)

            offset + 1 == len ->
              {:ok, Enum.reverse(rev_events), %{next_parser | pending_cr?: true}}

            true ->
              scan_lines(data, offset + 1, offset + 1, len, next_parser, rev_events)
          end
        end

      _byte ->
        scan_lines(data, start, offset + 1, len, parser, rev_events)
    end
  end

  defp complete_line(data, start, piece_len, parser, rev_events) do
    total_len = byte_size(parser.line_buf) + piece_len

    if total_len > parser.max_line_bytes do
      {:error, {:line_too_long, total_len, parser.max_line_bytes}, Enum.reverse(rev_events)}
    else
      line = append_slice(parser.line_buf, data, start, piece_len)
      cleared = %{parser | line_buf: ""}

      case process_line(line, cleared) do
        {:ok, next_parser} -> {:ok, next_parser, rev_events}
        {:event, event, next_parser} -> {:ok, next_parser, [event | rev_events]}
        {:error, reason} -> {:error, reason, Enum.reverse(rev_events)}
      end
    end
  end

  defp append_slice(buf, _data, _start, 0), do: buf
  defp append_slice("", data, start, len), do: binary_part(data, start, len)
  defp append_slice(buf, data, start, len), do: buf <> binary_part(data, start, len)

  defp process_line("", %__MODULE__{data_lines: []} = parser) do
    {:ok, %{parser | event_type: nil, event_retry: nil, event_bytes: 0}}
  end

  defp process_line("", parser) do
    data = parser.data_lines |> Enum.reverse() |> Enum.join("\n")
    event_name = if parser.event_type in [nil, ""], do: "message", else: parser.event_type

    event = %Event{
      event: event_name,
      data: data,
      id: parser.last_event_id,
      retry: parser.event_retry
    }

    next_parser = %{
      parser
      | event_type: nil,
        data_lines: [],
        event_retry: nil,
        event_bytes: 0
    }

    {:event, event, next_parser}
  end

  defp process_line(line, parser) do
    if parser.validate_utf8 and not String.valid?(line) do
      {:error, :invalid_utf8}
    else
      parse_non_empty_line(line, parser)
    end
  end

  defp parse_non_empty_line(<<?:, _comment::binary>>, parser) do
    {:ok, %{parser | comment_count: parser.comment_count + 1}}
  end

  defp parse_non_empty_line(line, parser) do
    {field, value} = split_field(line)
    apply_field(field, value, parser)
  end

  defp split_field(line) do
    case :binary.split(line, ":") do
      [name, <<" ", rest::binary>>] -> {name, rest}
      [name, rest] -> {name, rest}
      [name] -> {name, ""}
    end
  end

  defp apply_field("data", value, parser) do
    newline_byte = if parser.data_lines == [], do: 0, else: 1
    next_data_bytes = parser.event_bytes + byte_size(value) + newline_byte

    total_bytes =
      next_data_bytes + field_bytes(parser.event_type) + field_bytes(parser.last_event_id)

    if total_bytes > parser.max_event_bytes do
      {:error, {:event_too_large, total_bytes, parser.max_event_bytes}}
    else
      {:ok, %{parser | data_lines: [value | parser.data_lines], event_bytes: next_data_bytes}}
    end
  end

  defp apply_field("event", value, parser) do
    total_bytes = parser.event_bytes + byte_size(value) + field_bytes(parser.last_event_id)

    if total_bytes > parser.max_event_bytes do
      {:error, {:event_too_large, total_bytes, parser.max_event_bytes}}
    else
      {:ok, %{parser | event_type: value}}
    end
  end

  defp apply_field("id", value, parser) do
    total_bytes = parser.event_bytes + field_bytes(parser.event_type) + byte_size(value)

    cond do
      String.contains?(value, <<0>>) ->
        {:ok, parser}

      total_bytes > parser.max_event_bytes ->
        {:error, {:event_too_large, total_bytes, parser.max_event_bytes}}

      true ->
        {:ok, %{parser | last_event_id: value}}
    end
  end

  defp apply_field("retry", value, parser) do
    case parse_ascii_digits(value) do
      {:ok, ms} -> {:ok, %{parser | event_retry: ms, last_retry: ms}}
      :error -> {:ok, parser}
    end
  end

  defp apply_field(_unknown, _value, parser), do: {:ok, parser}

  defp parse_ascii_digits(<<>>), do: :error

  defp parse_ascii_digits(value) do
    if all_ascii_digits?(value) do
      {:ok, String.to_integer(value)}
    else
      :error
    end
  end

  defp all_ascii_digits?(<<c, rest::binary>>) when c in ?0..?9, do: all_ascii_digits?(rest)
  defp all_ascii_digits?(<<>>), do: true
  defp all_ascii_digits?(_other), do: false

  defp field_bytes(nil), do: 0
  defp field_bytes(bin) when is_binary(bin), do: byte_size(bin)
end
