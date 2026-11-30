defmodule AB.Factory.Ledger do
  @moduledoc false

  alias AB.Data.ID
  alias AB.Journal
  alias AB.Journal.{Disk, EffectIntent, EffectOutcome, Record, Run}
  alias AB.Observe.Clock
  alias AB.Platform.Retry

  @timeout 5_000
  @max_issues 1_024
  @phases ~w(queued working verifying in_review approved changes_requested ready_to_merge merged held_for_owner failed)a
  @active @phases -- [:failed, :merged]
  @phase_names Map.new(@phases, &{Atom.to_string(&1), &1})

  @type projection :: %{
          id: ID.t(),
          phase: atom(),
          fields: map(),
          effect: map() | nil
        }

  @spec logs(String.t()) :: String.t()
  def logs(root), do: Path.join(root, "issues")

  @spec key(String.t(), ID.t()) :: tuple()
  def key(root, id), do: {:issue, root_key(root), id}

  @spec exclusive(term(), (-> term())) :: term()
  def exclusive(key, fun) do
    case register(key) do
      {:ok, _} ->
        try do
          fun.()
        after
          unregister(key)
        end

      {:error, {:already_registered, _}} ->
        {:error, :busy}

      {:error, _} = error ->
        error
    end
  end

  defp register(key) do
    Registry.register(AB.Factory.Registry, key, nil)
  rescue
    ArgumentError -> {:error, :factory_unavailable}
  end

  defp unregister(key) do
    Registry.unregister(AB.Factory.Registry, key)
  rescue
    ArgumentError -> :ok
  end

  defp root_key(root) do
    case AB.Platform.os_family() do
      :windows -> :string.casefold(root)
      :macos -> root |> String.normalize(:nfd) |> :string.casefold() |> String.normalize(:nfc)
      _ -> root
    end
  end

  @spec ids(String.t()) :: {:ok, [ID.t()]} | {:error, term()}
  def ids(root) do
    case File.ls(logs(root)) do
      {:ok, files} when length(files) <= @max_issues ->
        ids =
          for name <- files,
              String.ends_with?(name, ".log"),
              id = Path.rootname(name),
              ID.valid?(id),
              do: id

        {:ok, Enum.sort(ids)}

      {:ok, _} ->
        {:error, :ledger_capacity}

      {:error, :enoent} ->
        {:ok, []}

      {:error, reason} ->
        {:error, {:ledger, reason}}
    end
  end

  @spec create(String.t(), map()) :: {:ok, ID.t()} | {:error, term()}
  def create(root, fields) do
    exclusive({:create, root_key(root)}, fn ->
      with {:ok, ids} <- ids(root),
           true <- length(ids) < @max_issues || {:error, :ledger_capacity},
           :ok <- File.mkdir_p(logs(root)),
           id = ID.new!("iss") do
        open(root, id, true, fn journal ->
          with :ok <- append(journal, "factory.created", Map.put(fields, "version", 1)),
               do: {:ok, id}
        end)
      end
    end)
  end

  @spec open(String.t(), ID.t(), boolean(), (Journal.t() -> term())) :: term()
  def open(root, id, create?, fun) do
    with true <- ID.valid?(id) || {:error, :invalid_id},
         true <-
           (create? or File.regular?(Path.join(logs(root), id <> ".log"))) ||
             {:error, :issue_not_found},
         run = %Run{id: id, created_at_ms: System.system_time(:millisecond)},
         {:ok, {%Journal{handle: {pid, _}} = journal, _}} <-
           open_disk(root, run) do
      # The disk writer does not keep its opening caller's monitor.
      # A linked writer must close when an effect task is killed.
      Process.link(pid)

      try do
        fun.(journal)
      after
        Journal.close(journal, @timeout)
      end
    end
  end

  defp open_disk(root, run) do
    Retry.run(
      fn -> Journal.open(Disk, [root: logs(root)], run, @timeout) end,
      [:already_open],
      4,
      20,
      &Clock.sleep(Clock.system(), &1),
      fn _, _, _ -> :ok end
    )
  end

  @spec read(Journal.t()) :: {:ok, projection()} | {:error, term()}
  def read(journal), do: read_page(journal, 1, nil)

  @spec append(Journal.t(), String.t(), map()) :: :ok | {:error, term()}
  def append(journal, name, values) do
    with {:ok, _} <- Journal.append(journal, name, values, @timeout),
         {:ok, _} <- Journal.sync(journal, @timeout),
         do: :ok
  end

  @spec transition(Journal.t(), projection(), atom(), map()) ::
          {:ok, projection()} | {:error, term()}
  def transition(journal, issue, phase, data \\ %{}) do
    values = Map.put(data, "phase", Atom.to_string(phase))

    kind =
      if issue.phase == :queued and phase == :working,
        do: "factory.claimed",
        else: "factory.transition"

    with {:ok, next} <- project(kind, values, issue, issue.id),
         :ok <- append(journal, kind, values) do
      metadata = %{rung: 13, issue_id: issue.id, from: issue.phase, to: phase}
      :telemetry.execute([:ab, :factory, :transition], %{count: 1}, metadata)
      {:ok, next}
    end
  end

  @spec plan(Journal.t(), projection(), String.t()) :: {:ok, projection()} | {:error, term()}
  def plan(_journal, %{effect: %{operation: name}} = issue, name), do: {:ok, issue}

  def plan(journal, %{effect: nil} = issue, name) do
    payload = %{"id" => ID.new!("eff"), "operation" => name}

    with :ok <- append(journal, "factory.planned", payload),
         do: project("factory.planned", payload, issue, issue.id)
  end

  @spec complete(Journal.t(), projection(), map()) :: {:ok, projection()} | {:error, term()}
  def complete(journal, issue, fields) do
    with :ok <- append(journal, "factory.completed", fields),
         do: project("factory.completed", fields, issue, issue.id)
  end

  defp read_page(journal, cursor, projection) do
    with {:ok, rows} <- Journal.read(journal, cursor, 64, @timeout),
         {:ok, issue} <-
           Enum.reduce_while(rows, {:ok, projection}, fn %Record{} = row, {:ok, acc} ->
             case project(row.kind, row.payload, acc, row.run_id) do
               {:ok, next} -> {:cont, {:ok, next}}
               {:error, _} = error -> {:halt, error}
             end
           end) do
      case rows do
        [] when is_nil(issue) -> {:error, :issue_not_found}
        [] -> {:ok, issue}
        _ -> read_page(journal, List.last(rows).sequence + 1, issue)
      end
    end
  end

  @spec allowed?(atom(), atom()) :: boolean()
  def allowed?(from, to) do
    case {from, to} do
      {:queued, :working} -> true
      {:working, :verifying} -> true
      {:verifying, :in_review} -> true
      {:in_review, :approved} -> true
      {:in_review, :changes_requested} -> true
      {:changes_requested, :working} -> true
      {:approved, :held_for_owner} -> true
      {:approved, :ready_to_merge} -> true
      {:held_for_owner, :approved} -> true
      {:ready_to_merge, :merged} -> true
      {phase, :failed} when phase in @active -> true
      _ -> false
    end
  end

  defp project("factory.created", %{"version" => 1} = fields, nil, id),
    do: {:ok, %{id: id, phase: :queued, fields: fields, effect: nil}}

  defp project(
         "factory.claimed",
         %{"phase" => "working"} = fields,
         %{phase: :queued} = issue,
         id
       ),
       do: project("factory.transition", fields, issue, id)

  defp project("factory.transition", %{"phase" => name} = payload, issue, _) when is_map(issue) do
    with {:ok, phase} <- Map.fetch(@phase_names, name),
         true <- allowed?(issue.phase, phase) do
      {:ok,
       %{
         issue
         | phase: phase,
           fields: Map.merge(issue.fields, Map.delete(payload, "phase")),
           effect: nil
       }}
    else
      _ -> {:error, :invalid_transition}
    end
  end

  defp project("factory.planned", %{"id" => id, "operation" => name}, %{effect: nil} = issue, _),
    do: {:ok, %{issue | effect: %{id: id, operation: name, intent: nil, outcome: nil, run: nil}}}

  defp project(
         "factory.completed",
         fields,
         %{effect: %{outcome: %{status: :succeeded}}} = issue,
         _
       ),
       do: {:ok, %{issue | fields: Map.merge(issue.fields, fields), effect: nil}}

  defp project(
         "factory.agent",
         %{"effect" => id, "run" => run},
         %{effect: %{id: id} = effect} = issue,
         _
       ),
       do: {:ok, %{issue | effect: %{effect | run: run}}}

  defp project(
         "effect_intent",
         %EffectIntent{id: id} = intent,
         %{effect: %{id: id} = effect} = issue,
         _
       ),
       do: {:ok, %{issue | effect: %{effect | intent: intent}}}

  defp project(
         "effect_outcome",
         %EffectOutcome{intent_id: id} = outcome,
         %{effect: %{id: id} = effect} = issue,
         _
       ),
       do: {:ok, %{issue | effect: %{effect | outcome: outcome}}}

  defp project(_, _, _, _), do: {:error, :unsupported_factory_record}
end
