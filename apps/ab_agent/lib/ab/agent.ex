defmodule AB.Agent do
  @moduledoc "Starts, resumes, inspects and cancels native agent runs."

  alias AB.Agent.{Engine, Options, Result, Server, Store}
  alias AB.Data.ID

  @type status ::
          Result.t() | %{status: :running, turns: non_neg_integer(), target: String.t() | nil}
  @type option :: {atom(), term()}

  @doc """
  Starts a run and returns its ID and process. The worktree and task are required.
  The journal root defaults to AB_AGENT_HOME or the agent directory in the user's
  home. Options and repository context are validated before the journal opens.
  """
  @spec start([option()]) :: {:ok, ID.t(), pid()} | {:error, term()}
  def start(opts) do
    with {:ok, session} <- Options.prepare(opts),
         {:ok, root} <- Options.root(opts),
         {:ok, session} <- Options.with_initial(session, opts, root),
         id = ID.new!(),
         {:ok, pid} <- start_child(root, id, session) do
      {:ok, id, pid}
    end
  end

  @doc "Reopens an existing run. Held and terminal runs retain their result."
  @spec resume(ID.t(), [option()]) :: {:ok, pid()} | {:error, term()}
  def resume(id, opts \\ []) do
    with :ok <- valid_id(id),
         {:ok, session} <- Options.prepare(opts),
         {:ok, root} <- Options.root(opts),
         true <- File.regular?(Path.join([root, "runs", id <> ".log"])) do
      start_child(root, id, session)
    else
      false -> {:error, :run_not_found}
      error -> error
    end
  end

  @doc "Returns live progress or the latest durable status from the journal."
  @spec status(ID.t(), [option()]) :: {:ok, status()} | {:error, term()}
  def status(id, opts \\ []) do
    with :ok <- valid_id(id) do
      case call(id, :status) do
        {:error, :not_running} ->
          with {:ok, root} <- Options.root(opts) do
            Store.exclusive(id, fn -> offline_status(root, id) end)
          end

        result ->
          result
      end
    end
  end

  @doc "Requests cancellation of a live run. Check status for the durable result."
  @spec cancel(ID.t()) :: :ok | {:error, term()}
  def cancel(id), do: call(id, :cancel)

  defp offline_status(root, id) do
    with {:ok, store} <- Store.open(root, id, false) do
      try do
        with {:ok, projection} <- Store.projection(store),
             {:ok, snapshot} when not is_nil(snapshot) <- Store.snapshot(store, projection) do
          {:ok, Engine.status(snapshot)}
        else
          {:ok, nil} -> {:error, :run_not_initialized}
          error -> error
        end
      after
        Store.close(store)
      end
    end
  end

  defp start_child(root, id, session) do
    args = {root, id, session}

    case DynamicSupervisor.start_child(AB.Agent.Runs, {Server, args}) do
      {:error, {:already_started, pid}} when is_nil(session.initial) -> {:ok, pid}
      result -> result
    end
  end

  defp call(id, message) do
    try do
      GenServer.call(Server.via(id), message, 1_000)
    catch
      :exit, {:timeout, _} -> {:error, :busy}
      :exit, _ -> {:error, :not_running}
    end
  end

  defp valid_id(id), do: if(ID.valid?(id), do: :ok, else: {:error, :invalid_run_id})
end
