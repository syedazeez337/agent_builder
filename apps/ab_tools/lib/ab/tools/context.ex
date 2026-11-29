defmodule AB.Tools.Context do
  @moduledoc """
  Execution context passed to `AB.Tools.dispatch/4` and `AB.Tools.Tool.call/3`.

  Carries the run identifier, calling actor, optional worktree root,
  role-scoped non-privileged credentials, injectable clock, and non-secret
  metadata.

  `new/1` refuses any attempt to supply `:forge_write` or `:forge_merge`
  credentials with `{:error, {:invalid_context, :privileged_credentials_forbidden}}`,
  and filters remaining credentials through `AB.Tools.Policy.scope_credentials/2`.
  Privileged forge operations are performed by the dispatcher outside tool
  dispatch (rungs 12 and 13).

  The `Inspect` implementation redacts all credential values so secrets are
  never printed in logs or crash dumps.
  """

  alias AB.Data.ID
  alias AB.Observe.Clock
  alias AB.Platform.Path, as: ABPath
  alias AB.Tools.Policy
  alias AB.Tools.Policy.Actor

  @enforce_keys [:run_id, :actor]
  defstruct [
    :run_id,
    :actor,
    worktree: nil,
    credentials: %{},
    clock: nil,
    metadata: %{}
  ]

  @type t :: %__MODULE__{
          run_id: ID.t(),
          actor: Actor.t(),
          worktree: String.t() | nil,
          credentials: %{optional(Policy.credential_kind()) => String.t()},
          clock: Clock.t(),
          metadata: map()
        }

  @doc """
  Builds a validated non-privileged `AB.Tools.Context`.

  Refuses `:forge_write` or `:forge_merge` credentials with
  `{:error, {:invalid_context, :privileged_credentials_forbidden}}`. Required
  options: `:run_id`, `:actor`. Optional options: `:worktree`, `:credentials`,
  `:clock`, `:metadata`.
  """
  @spec new(keyword()) :: {:ok, t()} | {:error, term()}
  def new(opts) when is_list(opts) do
    run_id = Keyword.get(opts, :run_id)
    actor = Keyword.get(opts, :actor)
    worktree = Keyword.get(opts, :worktree)
    raw_credentials = Keyword.get(opts, :credentials, %{})
    clock = Keyword.get(opts, :clock, Clock.system())
    metadata = Keyword.get(opts, :metadata, %{})

    with :ok <- validate_run_id(run_id),
         :ok <- validate_actor(actor),
         {:ok, norm_worktree} <- validate_worktree(worktree),
         :ok <- validate_credentials(raw_credentials),
         :ok <- validate_clock(clock),
         :ok <- validate_metadata(metadata) do
      scoped = Policy.scope_credentials(actor.role, raw_credentials)

      {:ok,
       %__MODULE__{
         run_id: run_id,
         actor: actor,
         worktree: norm_worktree,
         credentials: scoped,
         clock: clock,
         metadata: metadata
       }}
    end
  end

  def new(_other), do: {:error, {:invalid_context, :expected_keyword_list}}

  @doc "Returns the secret values currently held in `context` for redaction."
  @spec credential_values(t()) :: [String.t()]
  def credential_values(%__MODULE__{credentials: credentials}) when is_map(credentials) do
    credentials
    |> Map.values()
    |> Enum.filter(&(is_binary(&1) and byte_size(&1) > 0))
  end

  defp validate_run_id(id) when is_binary(id) do
    if ID.valid?(id), do: :ok, else: {:error, {:invalid_context, :run_id}}
  end

  defp validate_run_id(_other), do: {:error, {:invalid_context, :run_id}}

  defp validate_actor(%Actor{}), do: :ok
  defp validate_actor(_other), do: {:error, {:invalid_context, :actor}}

  defp validate_worktree(nil), do: {:ok, nil}

  defp validate_worktree(path) when is_binary(path) do
    case ABPath.normalize(path) do
      {:ok, normalized} -> {:ok, normalized}
      {:error, _reason} -> {:error, {:invalid_context, :worktree}}
    end
  end

  defp validate_worktree(_other), do: {:error, {:invalid_context, :worktree}}

  defp validate_credentials(creds) when is_map(creds) and not is_struct(creds) do
    if Policy.contains_privileged_credentials?(creds) do
      {:error, {:invalid_context, :privileged_credentials_forbidden}}
    else
      :ok
    end
  end

  defp validate_credentials(_other), do: {:error, {:invalid_context, :credentials}}

  defp validate_clock({mod, _state}) when is_atom(mod), do: :ok
  defp validate_clock(_other), do: {:error, {:invalid_context, :clock}}

  defp validate_metadata(meta) when is_map(meta) and not is_struct(meta), do: :ok
  defp validate_metadata(_other), do: {:error, {:invalid_context, :metadata}}

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(context, opts) do
      redacted_creds = Map.new(context.credentials, fn {k, _v} -> {k, "[REDACTED]"} end)

      fields = [
        run_id: context.run_id,
        actor: context.actor,
        worktree: context.worktree,
        credentials: redacted_creds,
        clock: context.clock,
        metadata: context.metadata
      ]

      concat(["#AB.Tools.Context<", to_doc(fields, opts), ">"])
    end
  end
end
