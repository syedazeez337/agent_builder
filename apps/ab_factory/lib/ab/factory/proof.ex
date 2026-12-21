defmodule AB.Factory.Proof do
  @moduledoc """
  Showboat-style mechanically captured proof-of-work reports (#123).

  Records `note`, `exec` (literal command, exit status, and redacted stdout/stderr
  executed through `AB.Process`), and `image` entries bound to a candidate commit
  SHA so PR descriptions and factory reports contain verified execution evidence
  rather than LLM-paraphrased claims.
  """

  alias AB.Factory.Config
  alias AB.Platform.{Executable, Files}
  alias AB.Tools.Redact

  @default_timeout_ms 30_000
  @max_output_bytes 65_536

  @type entry ::
          %{kind: :note, text: String.t()}
          | %{
              kind: :exec,
              command: [String.t()],
              exit_status: non_neg_integer() | :timeout | :error,
              output: String.t(),
              duration_ms: non_neg_integer()
            }
          | %{kind: :image, alt: String.t(), path: String.t()}

  @type t :: %__MODULE__{
          issue_id: String.t(),
          head: String.t(),
          entries: [entry()],
          created_at: String.t()
        }

  @enforce_keys [:issue_id, :head]
  defstruct [:issue_id, :head, entries: [], created_at: ""]

  @doc "Starts a new proof-of-work document bound to `issue_id` and candidate `head`."
  @spec new(String.t(), String.t()) :: t()
  def new(issue_id, head) when is_binary(issue_id) and is_binary(head) do
    %__MODULE__{
      issue_id: issue_id,
      head: head,
      entries: [],
      created_at: DateTime.utc_now() |> DateTime.to_iso8601()
    }
  end

  @doc "Appends a Markdown commentary note."
  @spec note(t(), String.t()) :: t()
  def note(%__MODULE__{entries: entries} = proof, text) when is_binary(text) do
    redacted = Redact.redact_string(text, Config.secrets())
    %{proof | entries: entries ++ [%{kind: :note, text: redacted}]}
  end

  @doc "Appends an image or screenshot reference."
  @spec image(t(), String.t(), String.t()) :: t()
  def image(%__MODULE__{entries: entries} = proof, alt, path)
      when is_binary(alt) and is_binary(path) do
    %{proof | entries: entries ++ [%{kind: :image, alt: alt, path: path}]}
  end

  @doc """
  Executes `program` with `args` via `AB.Process`, redacts secrets, and appends
  the literal command, exit status, and output to `proof`.
  """
  @spec exec(t(), String.t(), [String.t()], keyword()) :: t()
  def exec(%__MODULE__{entries: entries} = proof, program, args, opts \\ [])
      when is_binary(program) and is_list(args) do
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)
    cwd = Keyword.get(opts, :cwd)
    extra_secrets = Keyword.get(opts, :secrets, [])
    secrets = Config.secrets() ++ extra_secrets
    started = System.monotonic_time(:millisecond)

    {status, raw_output} =
      with {:ok, exe} <- Executable.resolve(program),
           {:ok, launch} <- Executable.prepare(exe, args, ""),
           {:ok, job} <-
             AB.Process.start(launch,
               timeout: timeout_ms,
               max_output_bytes: @max_output_bytes,
               format: :lines,
               cwd: cwd
             ) do
        collect_output(job, System.monotonic_time(:millisecond) + timeout_ms, [])
      else
        {:error, reason} -> {:error, "launch failed: #{inspect(reason)}"}
      end

    duration_ms = max(System.monotonic_time(:millisecond) - started, 0)
    redacted = Redact.redact_string(raw_output, secrets)

    entry = %{
      kind: :exec,
      command: [program | args],
      exit_status: status,
      output: redacted,
      duration_ms: duration_ms
    }

    %{proof | entries: entries ++ [entry]}
  end

  @doc "Records an already-executed sanitized verification command and its redacted output."
  @spec record_exec(
          t(),
          [String.t()],
          non_neg_integer() | :timeout | :error,
          binary(),
          non_neg_integer(),
          keyword()
        ) :: t()
  def record_exec(
        %__MODULE__{entries: entries} = proof,
        command,
        status,
        raw_output,
        duration_ms,
        opts \\ []
      )
      when is_list(command) and command != [] and is_binary(raw_output) and
             is_integer(duration_ms) do
    extra_secrets = Keyword.get(opts, :secrets, [])
    secrets = Config.secrets() ++ extra_secrets

    safe_output =
      if String.valid?(raw_output), do: raw_output, else: inspect(raw_output, limit: 512)

    redacted = Redact.redact_string(safe_output, secrets)

    entry = %{
      kind: :exec,
      command: command,
      exit_status: status,
      output: redacted,
      duration_ms: max(duration_ms, 0)
    }

    %{proof | entries: entries ++ [entry]}
  end

  @doc "Returns `true` if at least one `:exec` entry was recorded and every `:exec` entry exited with status `0`."
  @spec all_passed?(t()) :: boolean()
  def all_passed?(%__MODULE__{entries: entries}) do
    execs = Enum.filter(entries, &(&1.kind == :exec))
    execs != [] and Enum.all?(execs, &(&1.exit_status == 0))
  end

  @doc """
  Converts a passing `AB.Factory.Proof` into a candidate-bound `AB.Workspace.Receipt`
  carrying non-empty execution evidence and a SHA-256 proof digest.
  """
  @spec to_receipt(t(), AB.Observe.Clock.t()) ::
          {:ok, AB.Workspace.Receipt.t()} | {:error, term()}
  def to_receipt(%__MODULE__{} = proof, clock \\ AB.Observe.Clock.system()) do
    execs = Enum.filter(proof.entries, &(&1.kind == :exec))

    cond do
      execs == [] ->
        {:error, :empty_proof}

      not all_passed?(proof) ->
        {:error, :verification_failed}

      true ->
        checks =
          execs
          |> Enum.map(fn %{command: cmd} ->
            cmd |> Enum.join(" ") |> String.slice(0, 250)
          end)
          |> Enum.take(64)

        proof_entries =
          Enum.map(execs, fn %{
                               command: cmd,
                               exit_status: status,
                               duration_ms: ms,
                               output: output
                             } ->
            %{
              "command" => Enum.map(cmd, &String.slice(&1, 0, 250)),
              "exit_status" => status,
              "duration_ms" => ms,
              "output" => String.slice(output, 0, 4_096)
            }
          end)

        digest =
          :crypto.hash(:sha256, JSON.encode!([proof.head, proof_entries]))
          |> Base.encode16(case: :lower)

        proof_payload = %{
          "digest" => digest,
          "entries" => proof_entries
        }

        with {:ok, receipt} <- AB.Workspace.Receipt.new(proof.head, checks, :passed, clock) do
          AB.Workspace.Receipt.with_proof(receipt, proof_payload)
        end
    end
  end

  @doc "Renders the proof-of-work document as Markdown."
  @spec to_markdown(t()) :: String.t()
  def to_markdown(%__MODULE__{} = proof) do
    header = """
    # Proof of Work: #{proof.issue_id}

    - Candidate head: `#{proof.head}`
    - Recorded at: `#{proof.created_at}`
    - All checks passed: `#{all_passed?(proof)}`
    """

    body =
      Enum.map(proof.entries, fn
        %{kind: :note, text: text} ->
          text

        %{kind: :image, alt: alt, path: path} ->
          "![#{alt}](#{path})"

        %{kind: :exec, command: cmd, exit_status: status, output: output, duration_ms: ms} ->
          cmd_str = Enum.join(cmd, " ")

          """
          ### Command: `#{cmd_str}`

          Exit status: `#{inspect(status)}` (#{ms} ms)

          ```text
          #{String.trim_trailing(output)}
          ```
          """
      end)

    Enum.join([header | body], "\n\n")
  end

  @doc "Persists the rendered Markdown proof-of-work atomically via `AB.Platform.Files`."
  @spec save(t(), Path.t()) :: {:ok, String.t()} | {:error, term()}
  def save(%__MODULE__{} = proof, path) when is_binary(path) do
    with :ok <- File.mkdir_p(Path.dirname(path)) do
      Files.write(path, to_markdown(proof))
    end
  end

  defp collect_output(job, deadline_ms, acc) do
    remaining = max(deadline_ms - System.monotonic_time(:millisecond), 0)

    if remaining == 0 do
      _ = AB.Process.cancel(job)
      {:timeout, acc |> Enum.reverse() |> Enum.join("\n")}
    else
      case AB.Process.next(job, min(remaining, 60_000)) do
        {:ok, {:line, line}} ->
          collect_output(job, deadline_ms, [line | acc])

        {:ok, {:exit, code}} ->
          {code, acc |> Enum.reverse() |> Enum.join("\n")}

        {:error, :receive_timeout} ->
          collect_output(job, deadline_ms, acc)

        {:error, :timeout} ->
          _ = AB.Process.cancel(job)
          {:timeout, acc |> Enum.reverse() |> Enum.join("\n")}

        {:error, reason} ->
          {:error,
           (acc |> Enum.reverse() |> Enum.join("\n")) <> "\n[stream error: #{inspect(reason)}]"}
      end
    end
  end
end
