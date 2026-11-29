defmodule AB.Forge.Page do
  @moduledoc """
  Paginated list result returned by `AB.Forge` list operations.

  Exposes `:truncated?` so callers can detect when `:max_pages` was reached
  before exhausting all remote pages.
  """

  @type t(item) :: %__MODULE__{
          items: [item],
          pages_fetched: pos_integer(),
          truncated?: boolean()
        }

  @type t :: t(term())

  @enforce_keys [:items, :pages_fetched, :truncated?]
  defstruct [:items, :pages_fetched, :truncated?]
end

defmodule AB.Forge.PullRequest do
  @moduledoc """
  Pull request representation returned by `AB.Forge` adapters.
  """

  @type state :: :open | :closed | :merged

  @type t :: %__MODULE__{
          number: pos_integer(),
          state: state(),
          merged: boolean(),
          head_sha: String.t(),
          head_ref: String.t() | nil,
          base_ref: String.t() | nil,
          mergeable: boolean() | nil,
          mergeable_state: String.t() | nil,
          title: String.t() | nil,
          body: String.t() | nil,
          html_url: String.t() | nil,
          draft: boolean()
        }

  @enforce_keys [:number, :state, :merged, :head_sha]
  defstruct [
    :number,
    :state,
    :merged,
    :head_sha,
    :head_ref,
    :base_ref,
    :mergeable,
    :mergeable_state,
    :title,
    :body,
    :html_url,
    draft: false
  ]
end

defmodule AB.Forge.CheckRun do
  @moduledoc """
  Commit check run representation returned by `AB.Forge` adapters.
  """

  @type t :: %__MODULE__{
          id: integer(),
          name: String.t(),
          status: String.t(),
          conclusion: String.t() | nil,
          head_sha: String.t() | nil,
          html_url: String.t() | nil,
          started_at: String.t() | nil,
          completed_at: String.t() | nil
        }

  @enforce_keys [:id, :name, :status]
  defstruct [
    :id,
    :name,
    :status,
    :conclusion,
    :head_sha,
    :html_url,
    :started_at,
    :completed_at
  ]
end

defmodule AB.Forge.CommitStatus do
  @moduledoc """
  Individual commit status entry inside `AB.Forge.CombinedStatus`.
  """

  @type t :: %__MODULE__{
          id: integer() | nil,
          context: String.t(),
          state: String.t(),
          description: String.t() | nil,
          target_url: String.t() | nil
        }

  @enforce_keys [:context, :state]
  defstruct [
    :id,
    :context,
    :state,
    :description,
    :target_url
  ]
end

defmodule AB.Forge.CombinedStatus do
  @moduledoc """
  Combined commit status representation returned by `AB.Forge` adapters.

  Includes `:truncated?` and `:pages_fetched` so callers know whether all
  status pages were retrieved.
  """

  alias AB.Forge.CommitStatus

  @type t :: %__MODULE__{
          state: String.t(),
          sha: String.t(),
          total_count: non_neg_integer(),
          statuses: [CommitStatus.t()],
          pages_fetched: pos_integer(),
          truncated?: boolean()
        }

  @enforce_keys [:state, :sha]
  defstruct [
    :state,
    :sha,
    total_count: 0,
    statuses: [],
    pages_fetched: 1,
    truncated?: false
  ]
end

defmodule AB.Forge.Comment do
  @moduledoc """
  Issue or pull request comment representation returned by `AB.Forge` adapters.
  """

  @type t :: %__MODULE__{
          id: integer(),
          body: String.t(),
          author: String.t() | nil,
          created_at: String.t() | nil,
          updated_at: String.t() | nil,
          html_url: String.t() | nil
        }

  @enforce_keys [:id, :body]
  defstruct [
    :id,
    :body,
    :author,
    :created_at,
    :updated_at,
    :html_url
  ]
end

defmodule AB.Forge.MergeResult do
  @moduledoc """
  Outcome returned when a pull request merge succeeds.
  """

  @type t :: %__MODULE__{
          merged: boolean(),
          sha: String.t() | nil,
          message: String.t() | nil
        }

  @enforce_keys [:merged]
  defstruct [
    :merged,
    :sha,
    :message
  ]
end

defmodule AB.Forge.Types do
  @moduledoc """
  Shared type definitions and boundary validators for `AB.Forge`.
  """

  @type repo :: {String.t(), String.t()} | String.t()
  @type parsed_repo :: {String.t(), String.t()}

  @doc """
  Parses and validates a repository identifier as `{owner, name}` or `"owner/name"`.
  """
  @spec parse_repo(term()) :: {:ok, parsed_repo()} | {:error, {:invalid_repo, atom()}}
  def parse_repo({owner, repo}) when is_binary(owner) and is_binary(repo) do
    if valid_segment?(owner) and valid_segment?(repo) do
      {:ok, {owner, repo}}
    else
      {:error, {:invalid_repo, :invalid_segment}}
    end
  end

  def parse_repo(slug) when is_binary(slug) do
    case String.split(slug, "/") do
      [owner, repo] -> parse_repo({owner, repo})
      _other -> {:error, {:invalid_repo, :expected_owner_slash_repo}}
    end
  end

  def parse_repo(_other), do: {:error, {:invalid_repo, :invalid_type}}

  @doc """
  Validates a git ref or commit SHA path segment.
  """
  @spec validate_ref(term()) :: {:ok, String.t()} | {:error, {:invalid_ref, atom()}}
  def validate_ref(ref) when is_binary(ref) do
    cond do
      ref == "" or byte_size(ref) > 256 ->
        {:error, {:invalid_ref, :invalid_length}}

      not String.valid?(ref) ->
        {:error, {:invalid_ref, :invalid_utf8}}

      String.contains?(ref, ["\r", "\n", <<0>>, " ", "?", "#", "\\"]) ->
        {:error, {:invalid_ref, :invalid_characters}}

      true ->
        {:ok, ref}
    end
  end

  def validate_ref(_other), do: {:error, {:invalid_ref, :expected_binary}}

  @doc """
  Validates a pull request or issue number.
  """
  @spec validate_number(term()) :: {:ok, pos_integer()} | {:error, {:invalid_number, atom()}}
  def validate_number(number) when is_integer(number) and number > 0, do: {:ok, number}
  def validate_number(_other), do: {:error, {:invalid_number, :expected_positive_integer}}

  defp valid_segment?(segment) do
    byte_size(segment) in 1..100 and
      String.valid?(segment) and
      segment not in [".", ".."] and
      segment =~ ~r/\A[A-Za-z0-9_.-]+\z/
  end
end
