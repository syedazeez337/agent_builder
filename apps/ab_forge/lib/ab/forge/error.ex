defmodule AB.Forge.Error do
  @moduledoc """
  Structured, secret-free error returned by `AB.Forge` operations.

  Tokens, request headers, and raw response payloads are never stored in this
  struct.
  """

  @type error_type ::
          :invalid_input
          | :missing_credentials
          | :unauthorized
          | :forbidden
          | :not_found
          | :head_mismatch
          | :not_mergeable
          | :validation_failed
          | :rate_limited
          | :http_status
          | :transport
          | :timeout
          | :unknown_outcome
          | :reconciliation_required
          | :already_executed
          | :malformed_response
          | :journal_error
          | :client_not_started
          | :writer_unavailable
          | :overloaded

  @type t :: %__MODULE__{
          type: error_type(),
          reason: term(),
          message: String.t(),
          status: pos_integer() | nil,
          retry_after_ms: non_neg_integer() | nil,
          retryable?: boolean(),
          intent_id: String.t() | nil,
          operation: atom() | nil
        }

  @enforce_keys [:type, :reason, :message]
  defexception [
    :type,
    :reason,
    :message,
    :status,
    :retry_after_ms,
    :intent_id,
    :operation,
    retryable?: false
  ]

  @doc "Builds a structured `%AB.Forge.Error{}`."
  @spec new(error_type(), term(), keyword()) :: t()
  def new(type, reason, opts \\ []) when is_atom(type) and is_list(opts) do
    message = Keyword.get_lazy(opts, :message, fn -> format_message(type, reason, opts) end)

    %__MODULE__{
      type: type,
      reason: reason,
      message: message,
      status: Keyword.get(opts, :status),
      retry_after_ms: Keyword.get(opts, :retry_after_ms),
      retryable?: Keyword.get(opts, :retryable?, false),
      intent_id: Keyword.get(opts, :intent_id),
      operation: Keyword.get(opts, :operation)
    }
  end

  defp format_message(:head_mismatch, _reason, opts) do
    status = Keyword.get(opts, :status)
    "Merge refused: pull request head moved (HTTP #{status || 409})"
  end

  defp format_message(:not_mergeable, _reason, opts) do
    status = Keyword.get(opts, :status)
    "Pull request is not mergeable (HTTP #{status || 405})"
  end

  defp format_message(:rate_limited, _reason, opts) do
    case Keyword.get(opts, :retry_after_ms) do
      ms when is_integer(ms) -> "Forge rate limit exceeded (retry after #{ms}ms)"
      _ -> "Forge rate limit exceeded"
    end
  end

  defp format_message(:reconciliation_required, reason, _opts) do
    "Forge write refused until prior intent is reconciled: #{inspect(reason)}"
  end

  defp format_message(:already_executed, reason, _opts) do
    "Forge write refused: intent already completed: #{inspect(reason)}"
  end

  defp format_message(:unknown_outcome, reason, opts) do
    op = Keyword.get(opts, :operation) || :write
    "Forge #{op} outcome is unknown and requires reconciliation: #{inspect(reason)}"
  end

  defp format_message(type, reason, opts) do
    case Keyword.get(opts, :status) do
      status when is_integer(status) ->
        "Forge #{type} error (HTTP #{status}): #{inspect(reason)}"

      _ ->
        "Forge #{type} error: #{inspect(reason)}"
    end
  end
end
