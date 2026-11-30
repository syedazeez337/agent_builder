defmodule AB.Harness.Result do
  @moduledoc """
  Typed worker-engine plugin result validated against `AB.Data.Contracts`
  (`:plugin_result` and `:report`).
  """

  alias AB.Data.{Contracts, ID}

  @statuses [:completed, :failed, :blocked, :cancelled, :unknown]

  @enforce_keys [:plugin, :status, :contract]
  defstruct [
    :plugin,
    :plugin_version,
    :status,
    :session_id,
    :exit_code,
    :report,
    :usage,
    :error,
    :contract,
    metadata: %{}
  ]

  @type status :: :completed | :failed | :blocked | :cancelled | :unknown

  @type t :: %__MODULE__{
          plugin: String.t(),
          plugin_version: String.t() | nil,
          status: status(),
          session_id: String.t() | nil,
          exit_code: integer() | nil,
          report: map() | nil,
          usage: map() | nil,
          error: map() | nil,
          metadata: map(),
          contract: map()
        }

  @doc "Returns the allowed terminal result statuses."
  @spec statuses() :: [status()]
  def statuses, do: @statuses

  @doc """
  Builds a typed `AB.Harness.Result` and validates its JSON contract against
  `AB.Data.Contracts.validate(:plugin_result, map)`.
  """
  @spec build(map()) :: {:ok, t()} | {:error, term()}
  def build(attrs) when is_map(attrs) do
    plugin = Map.fetch!(attrs, :plugin)
    status = Map.fetch!(attrs, :status)
    status_str = Atom.to_string(status)
    plugin_version = Map.get(attrs, :plugin_version)
    session_id = Map.get(attrs, :session_id)
    exit_code = Map.get(attrs, :exit_code)
    usage = normalize_usage(Map.get(attrs, :usage))
    metadata = normalize_metadata(Map.get(attrs, :metadata, %{}))
    error = build_error(status, Map.get(attrs, :error))
    report = build_report(status, attrs, error)

    contract =
      %{
        "schema_version" => 1,
        "plugin" => plugin,
        "plugin_version" => plugin_version,
        "status" => status_str,
        "session_id" => session_id,
        "exit_code" => exit_code,
        "report" => report,
        "usage" => usage,
        "error" => error,
        "metadata" => metadata
      }

    case Contracts.validate_plugin_result(contract) do
      {:ok, validated} ->
        {:ok,
         %__MODULE__{
           plugin: plugin,
           plugin_version: plugin_version,
           status: status,
           session_id: session_id,
           exit_code: exit_code,
           report: report,
           usage: usage,
           error: error,
           metadata: metadata,
           contract: validated
         }}

      {:error, reason} ->
        {:error, {:invalid_plugin_result, reason}}
    end
  end

  defp build_report(status, attrs, error) do
    summary = normalize_summary(Map.get(attrs, :summary), status)

    cond do
      is_map(Map.get(attrs, :report)) ->
        Map.get(attrs, :report)

      status == :completed or is_binary(summary) ->
        %{
          "schema_version" => 1,
          "id" => ID.new!(),
          "status" => Atom.to_string(status),
          "summary" => summary || default_summary(status),
          "created_at" =>
            DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
          "issue_id" => Map.get(attrs, :issue_id),
          "run_id" => Map.get(attrs, :run_id),
          "error" => error
        }

      true ->
        nil
    end
  end

  defp build_error(:failed, nil) do
    %{"code" => "plugin_failed", "message" => "plugin execution failed", "retryable" => false}
  end

  defp build_error(_status, nil), do: nil

  defp build_error(_status, %{"code" => code, "message" => message} = map)
       when is_binary(code) and byte_size(code) > 0 and is_binary(message) and
              byte_size(message) > 0 do
    base = %{"code" => code, "message" => message}

    base =
      case Map.get(map, "retryable") do
        val when is_boolean(val) -> Map.put(base, "retryable", val)
        _ -> base
      end

    case Map.get(map, "details") do
      val when is_map(val) -> Map.put(base, "details", val)
      _ -> base
    end
  end

  defp build_error(_status, %{code: code, message: message} = map) do
    build_error(:failed, %{
      "code" => to_non_empty_string(code, "plugin_error"),
      "message" => to_non_empty_string(message, "plugin execution error"),
      "retryable" => Map.get(map, :retryable, false)
    })
  end

  defp build_error(_status, reason) do
    %{
      "code" => to_non_empty_string(reason, "plugin_error"),
      "message" => "plugin error: #{inspect(reason, limit: 10, printable_limit: 200)}",
      "retryable" => false
    }
  end

  defp normalize_usage(nil), do: nil

  defp normalize_usage(map) when is_map(map) do
    allowed = [
      {"input_tokens", :input_tokens},
      {"output_tokens", :output_tokens},
      {"cache_read_tokens", :cache_read_tokens},
      {"cache_write_tokens", :cache_write_tokens},
      {"duration_ms", :duration_ms}
    ]

    usage =
      Enum.reduce(allowed, %{}, fn {str_k, atom_k}, acc ->
        val = Map.get(map, str_k, Map.get(map, atom_k))

        if is_integer(val) and val >= 0 do
          Map.put(acc, str_k, val)
        else
          acc
        end
      end)

    if map_size(usage) == 0, do: nil, else: usage
  end

  defp normalize_usage(_other), do: nil

  defp normalize_metadata(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {to_string(k), sanitize_meta_value(v)} end)
  end

  defp normalize_metadata(_other), do: %{}

  defp sanitize_meta_value(v) when is_binary(v) do
    if String.valid?(v), do: v, else: "[invalid_utf8]"
  end

  defp sanitize_meta_value(v) when is_integer(v) or is_float(v) or is_boolean(v) or is_nil(v),
    do: v

  defp sanitize_meta_value(v) when is_atom(v), do: Atom.to_string(v)
  defp sanitize_meta_value(v), do: inspect(v, limit: 10, printable_limit: 120)

  defp normalize_summary(val, _status) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed != "" and String.valid?(trimmed), do: String.slice(trimmed, 0, 4_000), else: nil
  end

  defp normalize_summary(_other, :completed), do: "completed"
  defp normalize_summary(_other, _status), do: nil

  defp default_summary(:completed), do: "completed"
  defp default_summary(:failed), do: "failed"
  defp default_summary(:blocked), do: "blocked"
  defp default_summary(:cancelled), do: "cancelled"
  defp default_summary(:unknown), do: "unknown"

  defp to_non_empty_string(val, _fallback) when is_atom(val), do: Atom.to_string(val)

  defp to_non_empty_string(val, fallback) when is_binary(val) do
    if String.valid?(val) and byte_size(val) > 0, do: val, else: fallback
  end

  defp to_non_empty_string(_other, fallback), do: fallback
end
