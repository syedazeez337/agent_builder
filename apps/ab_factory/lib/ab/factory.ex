defmodule AB.Factory do
  @moduledoc "Local issue ledger and single-issue dispatcher for the native factory."

  alias AB.Factory.{Config, Delivery, Gate, Issue, Ledger}
  alias AB.Tools.Redact

  @type fields :: %{
          required(String.t()) => String.t()
        }

  @doc "Adds a queued issue and returns its durable ID."
  @spec add(String.t(), fields()) :: {:ok, String.t()} | {:error, term()}
  def add(root, fields) do
    with {:ok, root} <- Config.normalize(root),
         {:ok, fields} <- validate(fields) do
      Ledger.create(root, fields)
    end
  end

  @doc "Returns the reserved remote delivery branch for an issue ID."
  @spec branch(String.t()) :: String.t()
  defdelegate branch(id), to: Delivery

  @doc "Reads one issue or lists issues in creation order."
  @spec status(String.t(), String.t() | nil) :: {:ok, map() | [map()]} | {:error, term()}
  def status(root, id \\ nil) do
    with {:ok, root} <- Config.normalize(root) do
      if is_nil(id) do
        with {:ok, ids} <- Ledger.ids(root) do
          each(ids, fn id ->
            case status(root, id) do
              {:error, :issue_not_found} -> :skip
              result -> result
            end
          end)
        end
      else
        Ledger.exclusive(Ledger.key(root, id), fn ->
          with {:ok, issue} <- Ledger.open(root, id, false, &Ledger.read/1),
               do: {:ok, summarize(issue)}
        end)
      end
    end
  end

  @doc "Records the owner's explicit decision for a held tier C candidate."
  @spec decide(String.t(), String.t(), :approve | :reject) :: {:ok, map()} | {:error, term()}
  def decide(root, id, decision) when decision in [:approve, :reject] do
    with {:ok, root} <- Config.normalize(root) do
      Ledger.exclusive(Ledger.key(root, id), fn ->
        Ledger.open(root, id, false, fn journal ->
          with {:ok, %{phase: :held_for_owner, fields: %{"tier" => "C"}} = issue} <-
                 Ledger.read(journal),
               {:ok, next} <- decide_issue(journal, issue, decision) do
            {:ok, summarize(next)}
          else
            {:ok, _} -> {:error, :not_held_for_owner}
            {:error, _} = error -> error
          end
        end)
      end)
    end
  end

  @doc """
  Processes the eligible queue for an owner-configured repository.
  Pass repo, checkout, remote, check argv, a forge writer token source and review_model.
  Configure the Forge client's `:httpc` adapter as `AB.Factory.ForgeHTTP`
  to recover the PR number after an interrupted creation.
  """
  @spec run(String.t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def run(root, opts) do
    with {:ok, root} <- Config.normalize(root),
         {:ok, ctx} <- Config.prepare(root, opts) do
      Ledger.exclusive(:dispatcher, fn ->
        with {:ok, issues} <- status(root) do
          eligible =
            Enum.filter(issues, fn issue ->
              String.downcase(issue.repo) == ctx.repo and
                issue.phase not in [:merged, :failed, :held_for_owner]
            end)

          if ctx.concurrency == 1 do
            each(eligible, fn issue ->
              {:ok, run_one_issue(ctx, issue)}
            end)
          else
            results =
              Task.Supervisor.async_stream_nolink(
                AB.Factory.DispatchTasks,
                eligible,
                fn issue -> run_one_issue(ctx, issue) end,
                max_concurrency: ctx.concurrency,
                ordered: true,
                timeout: :infinity
              )
              |> Enum.map(fn
                {:ok, item} -> item
                {:exit, reason} -> %{error: dispatch_error(reason)}
              end)

            {:ok, results}
          end
        end
      end)
    end
  end

  defp run_one_issue(ctx, issue) do
    case Issue.run(ctx, issue.id) do
      {:ok, next} -> summarize(next)
      {:error, reason} -> Map.put(issue, :error, dispatch_error(reason))
    end
  end

  defp dispatch_error({:effect_not_dispatched, step, reason}),
    do: %{step: step, reason: reason}

  defp dispatch_error(reason) when is_atom(reason), do: %{reason: reason}
  defp dispatch_error({:storage, reason}) when is_atom(reason), do: %{reason: reason}
  defp dispatch_error(_), do: %{reason: :operation_failed}

  defp decide_issue(journal, issue, :approve) do
    f = issue.fields

    if f["review"]["policy"] == Gate.version() do
      Ledger.transition(journal, issue, :approved, %{"owner_head" => f["head"]})
    else
      {:error, :policy_changed}
    end
  end

  defp decide_issue(journal, issue, :reject),
    do:
      Ledger.transition(journal, issue, :failed, %{
        "reason" => "owner_rejected",
        "owner_head" => nil
      })

  defp validate(
         %{"title" => title, "body" => body, "repo" => repo, "base" => base, "tier" => tier} =
           fields
       )
       when map_size(fields) == 5 and tier in ["A", "B", "C"] do
    with true <- Config.text?(title, 200) and Config.text?(body, 2_500),
         {:ok, _} <- AB.Forge.Types.parse_repo(repo),
         true <- valid_branch?(base),
         ^fields <- Redact.redact(fields, Config.secrets()) do
      {:ok, fields}
    else
      _ -> {:error, :invalid_issue}
    end
  end

  defp validate(_), do: {:error, :invalid_issue}

  defp valid_branch?(base) do
    Config.text?(base, 160) and Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9._\/-]*\z/, base) and
      not String.contains?(base, ["..", "//", "/."]) and
      not String.ends_with?(base, ["/", ".", ".lock"])
  end

  defp summarize(%{id: id, phase: phase, fields: fields}) do
    %{
      id: id,
      phase: phase,
      title: fields["title"],
      repo: fields["repo"],
      base: fields["base"],
      tier: fields["tier"],
      branch: branch(id),
      head: fields["head"],
      pr: fields["pr"],
      reason: fields["reason"],
      held_effect: fields["held_effect"],
      held_step: fields["held_step"],
      findings: get_in(fields, ["review", "findings"]),
      round: fields["round"]
    }
  end

  defp each(items, fun) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, results} ->
      case fun.(item) do
        {:ok, result} -> {:cont, {:ok, [result | results]}}
        :skip -> {:cont, {:ok, results}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, results} -> {:ok, Enum.reverse(results)}
      error -> error
    end
  end
end
