defmodule AB.HTTPC.Retry do
  @moduledoc """
  Idempotency-aware retry policy and `Retry-After` header parser.

  ## Billable POST safety

  Under the default `:idempotent` mode, automatic retries run only for
  idempotent requests (`GET`, `HEAD`, `OPTIONS`, `PUT`, `DELETE`). Non-idempotent
  requests (`POST`, `PATCH`), such as billable model API calls, are never
  retried automatically, even if `:max_retries` is set. A caller must opt in
  explicitly with `allow_non_idempotent_retry: true`, `idempotent: true`, or
  `retry: :always`.

  ## `Retry-After`

  Honors both RFC 9110 formats: non-negative delta-seconds (`"5"`) and
  IMF-fixdate HTTP-dates (`"Wed, 21 Oct 2026 07:28:00 GMT"`). Delays exceeding
  `:max_retry_after_ms` are not slept automatically; the response is returned so
  the caller can pause or reschedule.
  """

  alias AB.HTTPC.{Error, Request, Response}
  alias AB.Observe.Clock

  @default_retry_statuses [408, 429, 500, 502, 503, 504]
  @default_max_retries 2
  @default_base_delay_ms 200
  @default_max_delay_ms 10_000
  @default_max_retry_after_ms 60_000

  @unix_epoch_gregorian_seconds 62_167_219_200

  @months %{
    "Jan" => 1,
    "Feb" => 2,
    "Mar" => 3,
    "Apr" => 4,
    "May" => 5,
    "Jun" => 6,
    "Jul" => 7,
    "Aug" => 8,
    "Sep" => 9,
    "Oct" => 10,
    "Nov" => 11,
    "Dec" => 12
  }

  @days_of_week MapSet.new(["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"])
  @long_days_of_week MapSet.new([
                       "Monday",
                       "Tuesday",
                       "Wednesday",
                       "Thursday",
                       "Friday",
                       "Saturday",
                       "Sunday"
                     ])

  @type mode :: :idempotent | :never | :always
  @type jitter_fun :: (non_neg_integer() -> non_neg_integer())
  @type decision :: {:retry, non_neg_integer(), term()} | :halt

  @type t :: %__MODULE__{
          mode: mode(),
          max_retries: non_neg_integer(),
          base_delay_ms: pos_integer(),
          max_delay_ms: pos_integer(),
          max_retry_after_ms: pos_integer(),
          retry_statuses: [pos_integer()],
          jitter: jitter_fun()
        }

  defstruct mode: :idempotent,
            max_retries: @default_max_retries,
            base_delay_ms: @default_base_delay_ms,
            max_delay_ms: @default_max_delay_ms,
            max_retry_after_ms: @default_max_retry_after_ms,
            retry_statuses: @default_retry_statuses,
            jitter: &__MODULE__.equal_jitter/1

  @doc "Builds a validated `%AB.HTTPC.Retry{}` policy struct."
  @spec new(keyword() | t()) :: t()
  def new(opts \\ [])

  def new(%__MODULE__{} = policy), do: policy

  def new(opts) when is_list(opts) do
    opts =
      Keyword.validate!(opts,
        mode: :idempotent,
        max_retries: @default_max_retries,
        base_delay_ms: @default_base_delay_ms,
        max_delay_ms: @default_max_delay_ms,
        max_retry_after_ms: @default_max_retry_after_ms,
        retry_statuses: @default_retry_statuses,
        jitter: &__MODULE__.equal_jitter/1
      )

    mode = normalize_mode!(opts[:mode])
    max_retries = opts[:max_retries]
    base_delay_ms = opts[:base_delay_ms]
    max_delay_ms = opts[:max_delay_ms]
    max_retry_after_ms = opts[:max_retry_after_ms]
    retry_statuses = opts[:retry_statuses]
    jitter = opts[:jitter]

    unless is_integer(max_retries) and max_retries >= 0 do
      raise ArgumentError, "invalid :max_retries: #{inspect(max_retries)}"
    end

    unless is_integer(base_delay_ms) and base_delay_ms > 0 do
      raise ArgumentError, "invalid :base_delay_ms: #{inspect(base_delay_ms)}"
    end

    unless is_integer(max_delay_ms) and max_delay_ms >= base_delay_ms do
      raise ArgumentError, "invalid :max_delay_ms: #{inspect(max_delay_ms)}"
    end

    unless is_integer(max_retry_after_ms) and max_retry_after_ms > 0 do
      raise ArgumentError, "invalid :max_retry_after_ms: #{inspect(max_retry_after_ms)}"
    end

    valid_statuses? =
      is_list(retry_statuses) and
        Enum.all?(retry_statuses, &(is_integer(&1) and &1 in 100..599))

    unless valid_statuses? do
      raise ArgumentError, "invalid :retry_statuses: #{inspect(retry_statuses)}"
    end

    unless is_function(jitter, 1) do
      raise ArgumentError, "invalid :jitter function"
    end

    %__MODULE__{
      mode: mode,
      max_retries: max_retries,
      base_delay_ms: base_delay_ms,
      max_delay_ms: max_delay_ms,
      max_retry_after_ms: max_retry_after_ms,
      retry_statuses: retry_statuses,
      jitter: jitter
    }
  end

  @doc "Returns `true` if `status` is retryable under default HTTP rules."
  @spec retryable_status?(pos_integer()) :: boolean()
  def retryable_status?(status) when status in @default_retry_statuses, do: true
  def retryable_status?(_status), do: false

  @doc """
  Returns `true` when automatic retries are allowed for `request` under `policy`.
  """
  @spec allowed_for_request?(t(), Request.t()) :: boolean()
  def allowed_for_request?(%__MODULE__{} = policy, %Request{} = request) do
    max_retries = effective_max_retries(policy, request)
    mode = effective_mode(policy, request)

    cond do
      max_retries == 0 -> false
      mode == :never -> false
      mode == :always -> true
      mode == :idempotent -> request.idempotent or request.allow_non_idempotent_retry
    end
  end

  @doc """
  Decides whether attempt `attempt` (1-indexed) should be retried after `outcome`.

  Returns `{:retry, delay_ms, reason}` or `:halt`.
  """
  @spec decide(
          t(),
          Request.t(),
          {:ok, Response.t()} | {:error, Error.t()},
          pos_integer(),
          Clock.t()
        ) :: decision()
  def decide(%__MODULE__{} = policy, %Request{} = request, outcome, attempt, clock)
      when is_integer(attempt) and attempt >= 1 do
    max_retries = effective_max_retries(policy, request)

    if allowed_for_request?(policy, request) and attempt <= max_retries do
      decide_outcome(policy, outcome, attempt, clock)
    else
      :halt
    end
  end

  @doc """
  Computes exponential backoff in milliseconds for `attempt` (1-indexed),
  bounded by `policy.max_delay_ms` and passed through `policy.jitter`.
  """
  @spec backoff_ms(t(), pos_integer()) :: non_neg_integer()
  def backoff_ms(%__MODULE__{} = policy, attempt) when is_integer(attempt) and attempt >= 1 do
    exponent = min(attempt - 1, 20)
    raw = min(policy.max_delay_ms, policy.base_delay_ms * Integer.pow(2, exponent))
    jittered = policy.jitter.(raw)
    min(max(jittered, 0), policy.max_delay_ms)
  end

  @doc "Equal jitter returning a value in `[div(delay, 2), delay]`."
  @spec equal_jitter(non_neg_integer()) :: non_neg_integer()
  def equal_jitter(0), do: 0

  def equal_jitter(delay) when is_integer(delay) and delay > 0 do
    half = div(delay, 2)
    span = delay - half + 1
    half + :rand.uniform(span) - 1
  end

  @doc """
  Parses a `Retry-After` header from a response headers map or raw header value
  into milliseconds using `clock` for HTTP-date values. Returns `nil` if missing
  or invalid.
  """
  @spec parse_retry_after(map() | [{String.t(), String.t()}] | String.t() | nil, Clock.t()) ::
          non_neg_integer() | nil
  def parse_retry_after(source, clock \\ Clock.system())

  def parse_retry_after(nil, _clock), do: nil

  def parse_retry_after(headers, clock) when is_map(headers) do
    value =
      case Map.get(headers, "retry-after") do
        [first | _] -> first
        first when is_binary(first) -> first
        _ -> find_retry_after_in_map(headers)
      end

    parse_retry_after_value(value, clock)
  end

  def parse_retry_after(headers, clock) when is_list(headers) do
    value =
      Enum.find_value(headers, fn
        {name, val} when is_binary(name) and is_binary(val) ->
          if String.downcase(name) == "retry-after", do: val

        _ ->
          nil
      end)

    parse_retry_after_value(value, clock)
  end

  def parse_retry_after(value, clock) when is_binary(value) do
    parse_retry_after_value(value, clock)
  end

  def parse_retry_after(_other, _clock), do: nil

  defp decide_outcome(policy, {:ok, %Response{status: status, headers: headers}}, attempt, clock) do
    if status in policy.retry_statuses do
      case parse_retry_after(headers, clock) do
        nil ->
          {:retry, backoff_ms(policy, attempt), {:http_status, status}}

        ms when ms <= policy.max_retry_after_ms ->
          {:retry, ms, {:http_status, status}}

        _too_long ->
          :halt
      end
    else
      :halt
    end
  end

  defp decide_outcome(
         policy,
         {:error, %Error{retryable?: true, reason: reason, retry_after_ms: retry_after_ms}},
         attempt,
         _clock
       ) do
    cond do
      is_integer(retry_after_ms) and retry_after_ms > policy.max_retry_after_ms ->
        :halt

      is_integer(retry_after_ms) ->
        {:retry, retry_after_ms, reason}

      true ->
        {:retry, backoff_ms(policy, attempt), reason}
    end
  end

  defp decide_outcome(_policy, {:error, %Error{}}, _attempt, _clock), do: :halt

  defp effective_max_retries(policy, %Request{max_retries: nil}), do: policy.max_retries
  defp effective_max_retries(_policy, %Request{max_retries: n}), do: n

  defp effective_mode(policy, %Request{retry: nil}), do: policy.mode
  defp effective_mode(_policy, %Request{retry: false}), do: :never
  defp effective_mode(_policy, %Request{retry: mode}), do: mode

  defp normalize_mode!(false), do: :never
  defp normalize_mode!(mode) when mode in [:idempotent, :never, :always], do: mode

  defp normalize_mode!(other) do
    raise ArgumentError, "invalid retry :mode: #{inspect(other)}"
  end

  defp find_retry_after_in_map(headers) do
    Enum.find_value(headers, fn
      {name, [first | _]} when is_binary(name) and is_binary(first) ->
        if String.downcase(name) == "retry-after", do: first

      {name, val} when is_binary(name) and is_binary(val) ->
        if String.downcase(name) == "retry-after", do: val

      _ ->
        nil
    end)
  end

  defp parse_retry_after_value(nil, _clock), do: nil

  defp parse_retry_after_value(raw, clock) when is_binary(raw) do
    trimmed = String.trim(raw)

    if trimmed == "" do
      nil
    else
      case parse_delta_seconds(trimmed) do
        {:ok, ms} -> ms
        :error -> parse_http_date(trimmed, clock)
      end
    end
  end

  defp parse_delta_seconds(trimmed) do
    case Integer.parse(trimmed) do
      {seconds, ""} when seconds >= 0 -> {:ok, seconds * 1_000}
      _ -> :error
    end
  end

  # RFC 9110 §5.6.7: IMF-fixdate, obsolete RFC 850, and ANSI C asctime().
  defp parse_http_date(
         <<dow::binary-size(3), ", ", dd::binary-size(2), " ", mon::binary-size(3), " ",
           yyyy::binary-size(4), " ", hh::binary-size(2), ":", mm::binary-size(2), ":",
           ss::binary-size(2), " GMT">>,
         clock
       ) do
    with true <- MapSet.member?(@days_of_week, dow),
         {:ok, month} <- Map.fetch(@months, mon),
         {:ok, day} <- parse_exact_int(dd),
         {:ok, year} <- parse_exact_int(yyyy),
         {:ok, hour} <- parse_exact_int(hh),
         {:ok, minute} <- parse_exact_int(mm),
         {:ok, second} <- parse_exact_int(ss) do
      compute_http_date_delta(year, month, day, hour, minute, second, clock)
    else
      _ -> nil
    end
  end

  defp parse_http_date(raw, clock) do
    parse_rfc850_date(raw, clock) || parse_asctime_date(raw, clock)
  end

  # Obsolete RFC 850 format: "Sunday, 06-Nov-94 08:49:37 GMT"
  defp parse_rfc850_date(raw, clock) do
    case Regex.run(
           ~r/\A([A-Za-z]+), (\d{2})-([A-Za-z]{3})-(\d{2}) (\d{2}):(\d{2}):(\d{2}) GMT\z/,
           raw
         ) do
      [_, dow, dd, mon, yy, hh, mm, ss] ->
        with true <- MapSet.member?(@long_days_of_week, dow),
             {:ok, month} <- Map.fetch(@months, mon),
             {:ok, day} <- parse_exact_int(dd),
             {:ok, two_digit_year} <- parse_exact_int(yy),
             {:ok, hour} <- parse_exact_int(hh),
             {:ok, minute} <- parse_exact_int(mm),
             {:ok, second} <- parse_exact_int(ss) do
          year = resolve_rfc850_year(two_digit_year, clock)
          compute_http_date_delta(year, month, day, hour, minute, second, clock)
        else
          _ -> nil
        end

      _ ->
        nil
    end
  end

  # ANSI C asctime() format: "Sun Nov  6 08:49:37 1994"
  defp parse_asctime_date(raw, clock) do
    case Regex.run(
           ~r/\A([A-Za-z]{3}) ([A-Za-z]{3}) ( \d|\d{2}) (\d{2}):(\d{2}):(\d{2}) (\d{4})\z/,
           raw
         ) do
      [_, dow, mon, dd, hh, mm, ss, yyyy] ->
        with true <- MapSet.member?(@days_of_week, dow),
             {:ok, month} <- Map.fetch(@months, mon),
             {:ok, day} <- parse_exact_int(String.trim(dd)),
             {:ok, year} <- parse_exact_int(yyyy),
             {:ok, hour} <- parse_exact_int(hh),
             {:ok, minute} <- parse_exact_int(mm),
             {:ok, second} <- parse_exact_int(ss) do
          compute_http_date_delta(year, month, day, hour, minute, second, clock)
        else
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp resolve_rfc850_year(yy, clock) do
    now_sec = div(Clock.system_time(clock, :millisecond), 1_000)

    {{current_year, _, _}, _} =
      :calendar.gregorian_seconds_to_datetime(@unix_epoch_gregorian_seconds + now_sec)

    century = div(current_year, 100) * 100
    candidate = century + yy

    cond do
      candidate > current_year + 50 -> candidate - 100
      candidate < current_year - 50 -> candidate + 100
      true -> candidate
    end
  end

  defp compute_http_date_delta(year, month, day, hour, minute, second, clock) do
    if :calendar.valid_date({year, month, day}) and hour in 0..23 and minute in 0..59 and
         second in 0..59 do
      datetime = {{year, month, day}, {hour, minute, second}}
      gregorian = :calendar.datetime_to_gregorian_seconds(datetime)
      target_ms = (gregorian - @unix_epoch_gregorian_seconds) * 1_000
      now_ms = Clock.system_time(clock, :millisecond)
      max(target_ms - now_ms, 0)
    else
      nil
    end
  end

  defp parse_exact_int(str) do
    case Integer.parse(str) do
      {n, ""} when n >= 0 -> {:ok, n}
      _ -> :error
    end
  end
end
