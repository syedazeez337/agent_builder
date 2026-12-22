defmodule AB.Agent.Files do
  @moduledoc false

  alias AB.Platform.Files
  alias AB.Platform.Path, as: ScopedPath
  alias AB.Tools.{Redact, Untrusted}

  def effect(%{metadata: %{agent_owner: owner}, run_id: id}, fun) do
    # Per-invocation unique ref so parallel read-only tools (e.g. concurrent list_files)
    # do not collide in the unique AB.Agent.Registry.
    key = {:file_effect, id, make_ref()}

    with {:ok, _} <- Registry.register(AB.Agent.Registry, key, nil) do
      try do
        if Process.alive?(owner) do
          case fun.() do
            {:ok, text} ->
              secrets = AB.Agent.Options.secrets()
              {:ok, Redact.redact_string(text, secrets)}

            error ->
              error
          end
        else
          {:error, :agent_stopped}
        end
      after
        Registry.unregister(AB.Agent.Registry, key)
      end
    end
  end

  def resolve(root, relative) do
    with {:ok, absolute} <- ScopedPath.resolve_within(root, relative) do
      check(root, absolute, :any)
    end
  end

  def check(root, absolute, expected) do
    with {:ok, root} <- ScopedPath.normalize(root),
         {:ok, absolute} <- ScopedPath.normalize(absolute),
         {:ok, true} <- ScopedPath.within?(root, absolute),
         :ok <- check_kind(root, [:directory], false),
         rest = Enum.drop(Path.split(absolute), length(Path.split(root))),
         true <- Enum.all?(rest, &visible?/1),
         :ok <- descend(root, rest, expected) do
      # Use the configured root's spelling for the filesystem operation too.
      {:ok, Path.join([root | rest])}
    else
      {:error, _} = error -> error
      _ -> {:error, :unsafe_path}
    end
  end

  defp descend(path, [], :any), do: check_kind(path, [:directory, :regular], true)
  defp descend(path, [], :write), do: check_kind(path, [:regular], true)
  defp descend(path, [], expected), do: check_kind(path, [expected], false)

  defp descend(path, [part | rest], expected) do
    with :ok <- check_kind(path, [:directory], false) do
      descend(Path.join(path, part), rest, expected)
    end
  end

  defp check_kind(path, kinds, allow_missing) do
    case File.lstat(path) do
      {:ok, %{type: type}} -> if type in kinds, do: :ok, else: {:error, :unsafe_path}
      {:error, :enoent} when allow_missing -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  def visible?(part) do
    String.valid?(part) and String.downcase(part) != ".git" and
      not Regex.match?(~r/~[0-9]+(?:\.|\z)/, part)
  end

  def read(path, limit) do
    Files.read(path, adapter: %Files.Adapter{read: &read_bytes(&1, limit)})
  end

  defp read_bytes(path, limit) do
    case File.open(path, [:read, :binary], &IO.binread(&1, limit + 1)) do
      {:ok, :eof} ->
        {:ok, ""}

      {:ok, bytes} when is_binary(bytes) and byte_size(bytes) <= limit ->
        if String.valid?(bytes), do: {:ok, bytes}, else: {:error, :invalid_utf8}

      {:ok, bytes} when is_binary(bytes) ->
        {:error, :file_too_large}

      {:ok, {:error, reason}} ->
        {:error, reason}

      {:error, _} = error ->
        error
    end
  end

  def instructions(root, instruction_files, skill_files, secrets) do
    files =
      [{"AGENTS.md", "instruction", true}] ++
        Enum.map(instruction_files, &{&1, "instruction", false}) ++
        Enum.map(skill_files, &{&1, "skill", false})

    Enum.reduce_while(files, {:ok, []}, fn {relative, kind, optional}, {:ok, messages} ->
      case read_instruction(root, relative) do
        {:ok, data} ->
          text =
            data
            |> Redact.redact_string(secrets)
            |> Untrusted.wrap(Redact.redact_string(kind <> ":" <> relative, secrets))
            |> Untrusted.to_prompt_text()

          {:cont, {:ok, [["system", text] | messages]}}

        {:error, :enoent} when optional ->
          {:cont, {:ok, messages}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, messages} -> {:ok, Enum.reverse(messages)}
      error -> error
    end
  end

  defp read_instruction(root, relative) do
    with {:ok, path} <- resolve(root, relative),
         {:ok, path} <- check(root, path, :regular) do
      read(path, 16_384)
    end
  end
end
