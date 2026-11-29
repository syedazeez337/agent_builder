defmodule AB.Forge do
  @moduledoc """
  Behaviour and facade for source-code forge adapters.

  Read operations use the read-only client (`AB.Forge.Supervisor`). Write
  operations require a dispatcher-owned `AB.Forge.Writer` process, a journal
  (`:journal`), and a stable operation ID (`:intent_id`).
  """

  alias AB.Forge.{
    CheckRun,
    CombinedStatus,
    Comment,
    Error,
    MergeResult,
    Page,
    PullRequest,
    Supervisor,
    Types,
    Writer
  }

  alias AB.Journal.EffectIntent

  @type client :: atom()
  @type reconciliation_result :: :succeeded | :failed | :unknown
  @type reconciliation_checker :: (EffectIntent.t() -> reconciliation_result())

  @doc "Fetches a pull request by number."
  @callback get_pull_request(client(), Types.repo(), pos_integer(), keyword()) ::
              {:ok, PullRequest.t()} | {:error, Error.t()}

  @doc "Lists check runs for a commit SHA or git ref with truncation metadata."
  @callback list_check_runs(client(), Types.repo(), String.t(), keyword()) ::
              {:ok, Page.t(CheckRun.t())} | {:error, Error.t()}

  @doc "Fetches the combined commit status for a commit SHA or git ref."
  @callback get_combined_status(client(), Types.repo(), String.t(), keyword()) ::
              {:ok, CombinedStatus.t()} | {:error, Error.t()}

  @doc "Lists conversation comments on a pull request or issue with truncation metadata."
  @callback list_comments(client(), Types.repo(), pos_integer(), keyword()) ::
              {:ok, Page.t(Comment.t())} | {:error, Error.t()}

  @doc "Creates a comment through a dispatcher-owned `AB.Forge.Writer`."
  @callback create_comment(Writer.writer(), Types.repo(), pos_integer(), String.t(), keyword()) ::
              {:ok, Comment.t()} | {:error, Error.t()}

  @doc "Creates a pull request through a dispatcher-owned `AB.Forge.Writer`."
  @callback create_pull_request(Writer.writer(), Types.repo(), map() | keyword(), keyword()) ::
              {:ok, PullRequest.t()} | {:error, Error.t()}

  @doc """
  Merges a pull request only if its head matches `expected_head_sha`, through a
  dispatcher-owned `AB.Forge.Writer`.
  """
  @callback merge_pull_request(
              Writer.writer(),
              Types.repo(),
              pos_integer(),
              String.t(),
              keyword()
            ) :: {:ok, MergeResult.t()} | {:error, Error.t()}

  @doc """
  Returns a read-only reconciliation checker function suitable for
  `AB.Journal.reconcile/3`.
  """
  @callback reconciliation_checker(client(), keyword()) :: reconciliation_checker()

  @doc "Fetches a pull request using the configured adapter for `client`."
  @spec get_pull_request(Types.repo(), pos_integer(), keyword()) ::
          {:ok, PullRequest.t()} | {:error, Error.t()}
  def get_pull_request(repo, number, opts \\ []) when is_list(opts) do
    dispatch_read(:get_pull_request, [repo, number], opts)
  end

  @doc "Lists check runs for a commit ref using the configured adapter for `client`."
  @spec list_check_runs(Types.repo(), String.t(), keyword()) ::
          {:ok, Page.t(CheckRun.t())} | {:error, Error.t()}
  def list_check_runs(repo, ref, opts \\ []) when is_list(opts) do
    dispatch_read(:list_check_runs, [repo, ref], opts)
  end

  @doc "Fetches the combined status for a commit ref using the configured adapter for `client`."
  @spec get_combined_status(Types.repo(), String.t(), keyword()) ::
          {:ok, CombinedStatus.t()} | {:error, Error.t()}
  def get_combined_status(repo, ref, opts \\ []) when is_list(opts) do
    dispatch_read(:get_combined_status, [repo, ref], opts)
  end

  @doc "Lists comments on a pull request or issue using the configured adapter for `client`."
  @spec list_comments(Types.repo(), pos_integer(), keyword()) ::
          {:ok, Page.t(Comment.t())} | {:error, Error.t()}
  def list_comments(repo, number, opts \\ []) when is_list(opts) do
    dispatch_read(:list_comments, [repo, number], opts)
  end

  @doc """
  Creates a comment through a dispatcher-owned `AB.Forge.Writer`.

  Requires `:journal` and `:intent_id` in `opts`.
  """
  @spec create_comment(Writer.writer(), Types.repo(), pos_integer(), String.t(), keyword()) ::
          {:ok, Comment.t()} | {:error, Error.t()}
  def create_comment(writer, repo, number, body, opts \\ []) when is_list(opts) do
    Writer.create_comment(writer, repo, number, body, opts)
  end

  @doc """
  Creates a pull request through a dispatcher-owned `AB.Forge.Writer`.

  Requires `:journal` and `:intent_id` in `opts`.
  """
  @spec create_pull_request(Writer.writer(), Types.repo(), map() | keyword(), keyword()) ::
          {:ok, PullRequest.t()} | {:error, Error.t()}
  def create_pull_request(writer, repo, params, opts \\ []) when is_list(opts) do
    Writer.create_pull_request(writer, repo, params, opts)
  end

  @doc """
  Merges a pull request guarded by `expected_head_sha` through a
  dispatcher-owned `AB.Forge.Writer`.

  Requires `:journal` and `:intent_id` in `opts`.
  """
  @spec merge_pull_request(Writer.writer(), Types.repo(), pos_integer(), String.t(), keyword()) ::
          {:ok, MergeResult.t()} | {:error, Error.t()}
  def merge_pull_request(writer, repo, number, expected_head_sha, opts \\ [])
      when is_list(opts) do
    Writer.merge_pull_request(writer, repo, number, expected_head_sha, opts)
  end

  @doc "Returns a reconciliation checker for the configured adapter."
  @spec reconciliation_checker(keyword()) :: reconciliation_checker()
  def reconciliation_checker(opts \\ []) when is_list(opts) do
    {client, rest} = Keyword.pop(opts, :client, __MODULE__)

    case Supervisor.fetch_config(client) do
      {:ok, %{adapter: adapter}} ->
        adapter.reconciliation_checker(client, rest)

      {:error, _error} ->
        fn _intent -> :unknown end
    end
  end

  defp dispatch_read(fun, args, opts) do
    {client, rest} = Keyword.pop(opts, :client, __MODULE__)

    with {:ok, %{adapter: adapter}} <- Supervisor.fetch_config(client) do
      apply(adapter, fun, [client | args] ++ [rest])
    end
  end
end
