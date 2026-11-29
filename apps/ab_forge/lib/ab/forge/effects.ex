defmodule AB.Forge.Effects do
  @moduledoc """
  Journal effect intent/outcome helpers and idempotency markers for forge writes.

  Every forge write (`create_pull_request`, `create_comment`,
  `merge_pull_request`) requires a `%AB.Journal{}` and a stable caller-supplied
  `intent_id` (`AB.Data.ID.t()`). Before dispatching any HTTP write, this module
  scans the journal for both:

    * any prior intent carrying the same `intent_id`, and
    * any unresolved or operator-held (`:ambiguous`) prior intent for the same
      operation target (merge PR+SHA, PR head/base, or comment PR+body digest).

  This prevents repeating an interrupted write even if a caller generates a new
  intent ID before reconciling the prior unknown outcome.
  """

  alias AB.Data.{Hash, ID}
  alias AB.Forge.{Error, Telemetry, Types}
  alias AB.Journal
  alias AB.Journal.{EffectIntent, EffectOutcome, Record}

  @default_journal_timeout 5_000
  @read_page_size 128
  @marker_prefix "<!-- ab-forge-intent: "
  @marker_suffix " -->"

  @doc "Formats the HTML idempotency marker embedded in comments and PR bodies."
  @spec marker(ID.t()) :: String.t()
  def marker(intent_id) when is_binary(intent_id) do
    @marker_prefix <> intent_id <> @marker_suffix
  end

  @doc "Appends the idempotency marker to `body` unless already present."
  @spec append_marker(String.t() | nil, ID.t()) :: String.t()
  def append_marker(body, intent_id) when is_binary(intent_id) do
    tag = marker(intent_id)

    cond do
      is_nil(body) or body == "" ->
        tag

      String.contains?(body, tag) ->
        body

      true ->
        body <> "\n\n" <> tag
    end
  end

  @doc "Returns `true` when `body` contains the given idempotency `marker`."
  @spec contains_marker?(String.t() | nil, String.t()) :: boolean()
  def contains_marker?(body, tag) when is_binary(body) and is_binary(tag) and tag != "" do
    String.contains?(body, tag)
  end

  def contains_marker?(_body, _tag), do: false

  @doc """
  Validates that `:journal` is present and is a `%AB.Journal{}`.
  """
  @spec require_journal(keyword()) :: {:ok, Journal.t()} | {:error, Error.t()}
  def require_journal(opts) when is_list(opts) do
    case Keyword.get(opts, :journal) do
      %Journal{} = journal -> {:ok, journal}
      nil -> {:error, Error.new(:invalid_input, :journal_required)}
      _other -> {:error, Error.new(:invalid_input, :invalid_journal)}
    end
  end

  @doc """
  Validates that `:intent_id` is present and is a valid `AB.Data.ID.t()`.
  """
  @spec require_intent_id(keyword()) :: {:ok, ID.t()} | {:error, Error.t()}
  def require_intent_id(opts) when is_list(opts) do
    case Keyword.get(opts, :intent_id) do
      nil ->
        {:error, Error.new(:invalid_input, :intent_id_required)}

      id when is_binary(id) ->
        if ID.valid?(id) do
          {:ok, id}
        else
          {:error, Error.new(:invalid_input, {:invalid_intent, :intent_id})}
        end

      _other ->
        {:error, Error.new(:invalid_input, {:invalid_intent, :intent_id})}
    end
  end

  @doc """
  Builds and validates an `%AB.Journal.EffectIntent{}` with a required
  caller-supplied UUIDv7 `intent_id`.
  """
  @spec build_intent(String.t(), map(), ID.t()) ::
          {:ok, EffectIntent.t()} | {:error, Error.t()}
  def build_intent(operation, arguments, intent_id)
      when is_binary(operation) and is_map(arguments) and is_binary(intent_id) do
    intent = %EffectIntent{id: intent_id, operation: operation, arguments: arguments}

    case EffectIntent.validate(intent) do
      :ok ->
        {:ok, intent}

      {:error, reason} ->
        {:error, Error.new(:invalid_input, {:invalid_intent, reason}, intent_id: intent_id)}
    end
  end

  @doc """
  Checks whether `intent` (by its `id` or by a matching unresolved/ambiguous
  operation target) already exists in `journal`.

  Returns `:ok` only when neither the `intent.id` nor an unresolved/held intent
  for the same operation target exists.
  """
  @spec ensure_not_started(Journal.t(), EffectIntent.t(), pos_integer()) ::
          :ok | {:error, Error.t()}
  def ensure_not_started(%Journal{} = journal, %EffectIntent{id: intent_id} = intent, timeout)
      when is_integer(timeout) and timeout > 0 do
    target = target_key(intent)

    case scan_journal(journal, 1, %{}, timeout) do
      {:ok, states} ->
        check_scanned_states(states, intent_id, target)

      {:error, reason} ->
        {:error,
         Error.new(:journal_error, {:read_intent_state_failed, reason}, intent_id: intent_id)}
    end
  end

  @doc """
  Records and syncs an `EffectIntent` in `journal`.
  """
  @spec record_intent(Journal.t(), EffectIntent.t(), pos_integer()) ::
          :ok | {:error, Error.t()}
  def record_intent(%Journal{} = journal, %EffectIntent{} = intent, timeout)
      when is_integer(timeout) and timeout > 0 do
    with {:ok, _record} <- Journal.record_intent(journal, intent, timeout),
         {:ok, _seq} <- Journal.sync(journal, timeout) do
      Telemetry.emit(
        [:ab, :forge, :effect, :intent],
        %{count: 1},
        %{operation: intent.operation, status: :recorded}
      )

      :ok
    else
      {:error, reason} ->
        Telemetry.emit(
          [:ab, :forge, :effect, :intent],
          %{count: 1},
          %{operation: intent.operation, status: :error}
        )

        {:error, Error.new(:journal_error, {:record_intent_failed, reason}, intent_id: intent.id)}
    end
  end

  @doc """
  Records and syncs an `EffectOutcome` in `journal`.
  """
  @spec record_outcome(
          Journal.t(),
          EffectIntent.t(),
          EffectOutcome.status(),
          map(),
          pos_integer()
        ) :: :ok | {:error, Error.t()}
  def record_outcome(%Journal{} = journal, %EffectIntent{} = intent, status, details, timeout)
      when status in [:succeeded, :failed, :ambiguous] and is_map(details) and
             is_integer(timeout) and timeout > 0 do
    outcome = %EffectOutcome{intent_id: intent.id, status: status, details: details}

    with {:ok, _record} <- Journal.record_outcome(journal, outcome, timeout),
         {:ok, _seq} <- Journal.sync(journal, timeout) do
      Telemetry.emit(
        [:ab, :forge, :effect, :outcome],
        %{count: 1},
        %{operation: intent.operation, status: status}
      )

      :ok
    else
      {:error, reason} ->
        Telemetry.emit(
          [:ab, :forge, :effect, :outcome],
          %{count: 1},
          %{operation: intent.operation, status: :error}
        )

        {:error,
         Error.new(:journal_error, {:record_outcome_failed, reason}, intent_id: intent.id)}
    end
  end

  @doc "Returns the default journal operation timeout in milliseconds."
  @spec default_timeout() :: pos_integer()
  def default_timeout, do: @default_journal_timeout

  @doc """
  Computes the normalized operation target key for a write request tuple so
  `AB.Forge.Writer` can serialize overlapping writes to the same target.
  """
  @spec request_target_key(tuple()) :: tuple() | nil
  def request_target_key({:merge_pull_request, repo, number, expected_head_sha, _opts})
      when is_integer(number) and number > 0 and is_binary(expected_head_sha) do
    case Types.parse_repo(repo) do
      {:ok, {owner, name}} ->
        {:merge, String.downcase(owner), String.downcase(name), number, expected_head_sha}

      {:error, _} ->
        nil
    end
  end

  def request_target_key({:create_comment, repo, number, body, _opts})
      when is_integer(number) and number > 0 and is_binary(body) do
    case Types.parse_repo(repo) do
      {:ok, {owner, name}} ->
        {:create_comment, String.downcase(owner), String.downcase(name), number,
         Hash.sha256(body)}

      {:error, _} ->
        nil
    end
  end

  def request_target_key({:create_pull_request, repo, params, _opts}) do
    with {:ok, {owner, name}} <- Types.parse_repo(repo),
         {:ok, head, base} <- extract_pr_head_base(params) do
      {:create_pr, String.downcase(owner), String.downcase(name), head, base}
    else
      _ -> nil
    end
  end

  def request_target_key(_other), do: nil

  defp extract_pr_head_base(params) when is_list(params) do
    if Keyword.keyword?(params), do: extract_pr_head_base(Map.new(params)), else: :error
  end

  defp extract_pr_head_base(params) when is_map(params) and not is_struct(params) do
    head = Map.get(params, :head) || Map.get(params, "head")
    base = Map.get(params, :base) || Map.get(params, "base")

    if is_binary(head) and is_binary(base), do: {:ok, head, base}, else: :error
  end

  defp extract_pr_head_base(_other), do: :error

  defp scan_journal(journal, from_seq, states, timeout) do
    case Journal.read(journal, from_seq, @read_page_size, timeout) do
      {:ok, []} ->
        {:ok, states}

      {:ok, records} ->
        next_states =
          Enum.reduce(records, states, fn
            %Record{kind: "effect_intent", payload: %EffectIntent{id: id} = rec_intent}, acc ->
              Map.put_new(acc, id, {:unresolved, target_key(rec_intent)})

            %Record{
              kind: "effect_outcome",
              payload: %EffectOutcome{intent_id: id, status: status}
            },
            acc ->
              case Map.get(acc, id) do
                {_prev, key} -> Map.put(acc, id, {status, key})
                nil -> Map.put(acc, id, {status, nil})
              end

            _other, acc ->
              acc
          end)

        if length(records) < @read_page_size do
          {:ok, next_states}
        else
          last_seq = List.last(records).sequence
          scan_journal(journal, last_seq + 1, next_states, timeout)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp check_scanned_states(states, intent_id, target) do
    case Map.get(states, intent_id) do
      {:unresolved, _} ->
        {:error,
         Error.new(:reconciliation_required, {:intent_unresolved, intent_id},
           intent_id: intent_id
         )}

      {:ambiguous, _} ->
        {:error,
         Error.new(:reconciliation_required, {:intent_on_hold, intent_id}, intent_id: intent_id)}

      {:succeeded, _} ->
        {:error,
         Error.new(:already_executed, {:intent_already_succeeded, intent_id},
           intent_id: intent_id
         )}

      {:failed, _} ->
        {:error,
         Error.new(:already_executed, {:intent_already_failed, intent_id}, intent_id: intent_id)}

      nil ->
        check_matching_target(states, target)
    end
  end

  defp check_matching_target(_states, nil), do: :ok

  defp check_matching_target(states, target) do
    blocking =
      Enum.find(states, fn {_id, {status, key}} ->
        key == target and status in [:unresolved, :ambiguous]
      end)

    case blocking do
      nil ->
        :ok

      {prior_id, {status, _key}} ->
        {:error,
         Error.new(:reconciliation_required, {:matching_operation_pending, status, prior_id},
           intent_id: prior_id
         )}
    end
  end

  defp target_key(%EffectIntent{
         operation: "forge.github.merge_pull_request",
         arguments: %{
           "owner" => owner,
           "repo" => repo,
           "pull_number" => num,
           "expected_head_sha" => sha
         }
       })
       when is_binary(owner) and is_binary(repo) do
    {:merge, String.downcase(owner), String.downcase(repo), num, sha}
  end

  defp target_key(%EffectIntent{
         operation: "forge.github.create_pull_request",
         arguments: %{"owner" => owner, "repo" => repo, "head" => head, "base" => base}
       })
       when is_binary(owner) and is_binary(repo) do
    {:create_pr, String.downcase(owner), String.downcase(repo), head, base}
  end

  defp target_key(%EffectIntent{
         operation: "forge.github.create_comment",
         arguments: %{
           "owner" => owner,
           "repo" => repo,
           "pull_number" => num,
           "body_sha256" => body_sha256
         }
       })
       when is_binary(owner) and is_binary(repo) do
    {:create_comment, String.downcase(owner), String.downcase(repo), num, body_sha256}
  end

  defp target_key(_intent), do: nil
end
