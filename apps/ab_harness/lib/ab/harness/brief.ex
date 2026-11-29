defmodule AB.Harness.Brief do
  @moduledoc """
  Validated work brief passed to any `AB.Harness.Plugin`.

  Ensures the worktree is a normalized existing directory, the task is a
  non-empty UTF-8 string, timeouts are bounded, and optional callbacks/configs
  have valid shapes before starting any plugin process.
  """

  alias AB.Data.ID
  alias AB.Observe.Clock
  alias AB.Platform.Path, as: PlatformPath

  @default_timeout_ms 300_000
  @max_timeout_ms 3_600_000
  @max_task_bytes 256 * 1024

  @enforce_keys [:id, :task, :worktree]
  defstruct [
    :id,
    :task,
    :worktree,
    :issue_id,
    :on_event,
    mode: :build,
    timeout_ms: @default_timeout_ms,
    config: %{},
    clock: nil
  ]

  @type mode :: :build | :review | :plan
  @type t :: %__MODULE__{
          id: ID.t(),
          task: String.t(),
          worktree: String.t(),
          issue_id: String.t() | nil,
          on_event: (AB.Harness.Event.t() -> term()) | nil,
          mode: mode(),
          timeout_ms: pos_integer(),
          config: map(),
          clock: Clock.t()
        }

  @doc "Builds and validates a brief from a keyword list or map."
  @spec new(keyword() | map()) :: {:ok, t()} | {:error, term()}
  def new(attrs) when is_list(attrs) do
    if Keyword.keyword?(attrs),
      do: new(Map.new(attrs)),
      else: {:error, {:invalid_brief, :options}}
  end

  def new(attrs) when is_map(attrs) do
    with {:ok, id} <- resolve_id(Map.get(attrs, :id)),
         {:ok, task} <- validate_task(Map.get(attrs, :task)),
         {:ok, worktree} <- validate_worktree(Map.get(attrs, :worktree)),
         {:ok, issue_id} <- validate_optional_string(Map.get(attrs, :issue_id), :issue_id),
         {:ok, mode} <- validate_mode(Map.get(attrs, :mode, :build)),
         {:ok, timeout_ms} <- validate_timeout(Map.get(attrs, :timeout_ms, @default_timeout_ms)),
         {:ok, config} <- validate_config(Map.get(attrs, :config, %{})),
         {:ok, on_event} <- validate_callback(Map.get(attrs, :on_event)),
         clock = Map.get(attrs, :clock) || Clock.system() do
      {:ok,
       %__MODULE__{
         id: id,
         task: task,
         worktree: worktree,
         issue_id: issue_id,
         mode: mode,
         timeout_ms: timeout_ms,
         config: config,
         on_event: on_event,
         clock: clock
       }}
    end
  end

  def new(_other), do: {:error, {:invalid_brief, :expected_map_or_keyword}}

  defp resolve_id(nil), do: {:ok, ID.new!()}

  defp resolve_id(id) when is_binary(id) do
    if ID.valid?(id), do: {:ok, id}, else: {:error, {:invalid_brief, :id}}
  end

  defp resolve_id(_other), do: {:error, {:invalid_brief, :id}}

  defp validate_task(task)
       when is_binary(task) and byte_size(task) > 0 and byte_size(task) <= @max_task_bytes do
    if String.valid?(task) and String.trim(task) != "" do
      {:ok, task}
    else
      {:error, {:invalid_brief, :task}}
    end
  end

  defp validate_task(_other), do: {:error, {:invalid_brief, :task}}

  defp validate_worktree(path) when is_binary(path) and byte_size(path) > 0 do
    with {:ok, normalized} <- PlatformPath.normalize(path),
         true <- File.dir?(normalized) do
      {:ok, normalized}
    else
      false -> {:error, {:invalid_brief, :worktree_not_found}}
      {:error, reason} -> {:error, {:invalid_brief, {:worktree, reason}}}
    end
  end

  defp validate_worktree(_other), do: {:error, {:invalid_brief, :worktree}}

  defp validate_optional_string(nil, _field), do: {:ok, nil}

  defp validate_optional_string(val, field) when is_binary(val) and byte_size(val) > 0 do
    if String.valid?(val), do: {:ok, val}, else: {:error, {:invalid_brief, field}}
  end

  defp validate_optional_string(_other, field), do: {:error, {:invalid_brief, field}}

  defp validate_mode(mode) when mode in [:build, :review, :plan], do: {:ok, mode}
  defp validate_mode(_other), do: {:error, {:invalid_brief, :mode}}

  defp validate_timeout(ms) when is_integer(ms) and ms > 0 and ms <= @max_timeout_ms,
    do: {:ok, ms}

  defp validate_timeout(_other), do: {:error, {:invalid_brief, :timeout_ms}}

  defp validate_config(cfg) when is_map(cfg), do: {:ok, cfg}
  defp validate_config(_other), do: {:error, {:invalid_brief, :config}}

  defp validate_callback(nil), do: {:ok, nil}
  defp validate_callback(fun) when is_function(fun, 1), do: {:ok, fun}
  defp validate_callback(_other), do: {:error, {:invalid_brief, :on_event}}
end
