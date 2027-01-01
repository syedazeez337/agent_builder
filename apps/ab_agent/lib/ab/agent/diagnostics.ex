defmodule AB.Agent.Diagnostics do
  @moduledoc """
  Release-level runtime and process-execution preflight diagnostics.

  Exercises OTP boot, `:crypto`, and `AB.Tools.Elish` across Tier 1 (in-VM
  builtins), external process execution (`AB.Process`), shell pipelines, and
  nonzero exit code preservation. Never logs or returns credentials or raw
  environment variables.
  """

  alias AB.Data.ID
  alias AB.Observe.Clock
  alias AB.Tools.{Context, Elish, Policy}

  @probe_timeout_ms 15_000

  @type probe_result :: %{required(String.t()) => term()}
  @type report :: %{required(String.t()) => term()}

  @doc """
  Runs all runtime and execution preflight probes inside `cwd` (defaults to
  `File.cwd!()`). Returns `{:ok, report}` when every probe succeeds, or
  `{:error, report}` with stage-specific failure details.
  """
  @spec preflight(keyword()) :: {:ok, report()} | {:error, report()}
  def preflight(opts \\ []) do
    cwd = Keyword.get_lazy(opts, :cwd, &File.cwd!/0)
    timeout_ms = Keyword.get(opts, :timeout_ms, @probe_timeout_ms)

    context = build_context(cwd)

    probes = %{
      "runtime" => probe_runtime(),
      "crypto" => probe_crypto(),
      "elish_tier1" => probe_elish_tier1(cwd, context, timeout_ms),
      "external_exec" => probe_external_exec(cwd, context, timeout_ms),
      "shell_pipeline" => probe_shell_pipeline(cwd, context, timeout_ms),
      "nonzero_exit" => probe_nonzero_exit(cwd, context, timeout_ms)
    }

    failed =
      probes
      |> Enum.filter(fn {_k, v} -> v["status"] != "ok" end)
      |> Enum.map(fn {k, _v} -> k end)
      |> Enum.sort()

    report = %{
      "ok" => failed == [],
      "failed_probes" => failed,
      "probes" => probes
    }

    if failed == [], do: {:ok, report}, else: {:error, report}
  end

  @doc """
  CLI entrypoint for container/Harbor installation smoke checks.

  Starts `:ab_agent`, runs `preflight/1`, prints a JSON summary to stdout,
  and halts with exit status `1` if any probe fails.
  """
  @spec preflight_cli(keyword()) :: :ok | no_return()
  def preflight_cli(opts \\ []) do
    {:ok, _} = Application.ensure_all_started(:ab_agent)

    case preflight(opts) do
      {:ok, report} ->
        IO.puts(JSON.encode!(report))
        :ok

      {:error, report} ->
        IO.puts(JSON.encode!(report))
        System.halt(1)
    end
  end

  defp build_context(cwd) do
    run_id = ID.new!()

    {:ok, role} =
      Policy.role(:worker,
        allowed_tools: ["bash"],
        allowed_effects: [:read, :write, :shell],
        path_scopes: [cwd]
      )

    {:ok, actor} = Policy.new_actor("preflight", role)

    {:ok, context} =
      Context.new(
        run_id: run_id,
        actor: actor,
        worktree: cwd,
        clock: Clock.system()
      )

    context
  end

  defp probe_runtime do
    %{
      "status" => "ok",
      "otp_release" => to_string(:erlang.system_info(:otp_release)),
      "elixir_version" => System.version(),
      "os" => inspect(:os.type())
    }
  end

  defp probe_crypto do
    digest = :crypto.hash(:sha256, "ab_preflight") |> Base.encode16(case: :lower)
    %{"status" => "ok", "sha256_prefix" => binary_part(digest, 0, 12)}
  rescue
    error ->
      %{"status" => "error", "reason" => Exception.message(error)}
  end

  defp probe_elish_tier1(cwd, context, timeout_ms) do
    case Elish.run("pwd", cwd, context, timeout_ms: timeout_ms) do
      {:ok, %{"exit_code" => 0, "output" => out} = res} when is_binary(out) ->
        %{"status" => "ok", "tier" => to_string(res["tier"] || "builtin")}

      {:ok, res} ->
        %{"status" => "error", "reason" => "unexpected_exit", "exit_code" => res["exit_code"]}

      {:error, reason} ->
        %{"status" => "error", "reason" => inspect(reason)}
    end
  end

  defp probe_external_exec(cwd, context, timeout_ms) do
    cmd =
      case :os.type() do
        {:win32, _} -> "cmd /c echo ab_preflight_ext"
        _ -> "/bin/sh -c 'echo ab_preflight_ext'"
      end

    case Elish.run(cmd, cwd, context, timeout_ms: timeout_ms) do
      {:ok, %{"exit_code" => 0, "output" => out} = res} ->
        if String.contains?(out || "", "ab_preflight_ext") do
          %{"status" => "ok", "tier" => to_string(res["tier"] || "external")}
        else
          %{"status" => "error", "reason" => "missing_expected_output"}
        end

      {:ok, res} ->
        %{"status" => "error", "reason" => "nonzero_exit", "exit_code" => res["exit_code"]}

      {:error, reason} ->
        %{"status" => "error", "reason" => format_reason(reason)}
    end
  end

  defp probe_shell_pipeline(cwd, context, timeout_ms) do
    cmd =
      case :os.type() do
        {:win32, _} -> "cmd /c \"echo line1 & echo line2\""
        _ -> "printf 'line1\\nline2\\n' | wc -l"
      end

    case Elish.run(cmd, cwd, context, timeout_ms: timeout_ms) do
      {:ok, %{"exit_code" => 0, "output" => out} = res} ->
        expected =
          case :os.type() do
            {:win32, _} -> "line2"
            _ -> "2"
          end

        if String.contains?(out || "", expected) do
          %{"status" => "ok", "tier" => to_string(res["tier"] || "shell")}
        else
          %{"status" => "error", "reason" => "unexpected_pipeline_output"}
        end

      {:ok, res} ->
        %{"status" => "error", "reason" => "nonzero_exit", "exit_code" => res["exit_code"]}

      {:error, reason} ->
        %{"status" => "error", "reason" => format_reason(reason)}
    end
  end

  defp probe_nonzero_exit(cwd, context, timeout_ms) do
    cmd =
      case :os.type() do
        {:win32, _} -> "cmd /c exit 7"
        _ -> "/bin/sh -c 'exit 7'"
      end

    case Elish.run(cmd, cwd, context, timeout_ms: timeout_ms) do
      {:ok, %{"exit_code" => 7}} ->
        %{"status" => "ok", "exit_code" => 7}

      {:ok, res} ->
        %{"status" => "error", "reason" => "wrong_exit_code", "exit_code" => res["exit_code"]}

      {:error, reason} ->
        %{"status" => "error", "reason" => format_reason(reason)}
    end
  end

  defp format_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_reason({tag, _detail}) when is_atom(tag), do: Atom.to_string(tag)
  defp format_reason(other), do: inspect(other, limit: 10, printable_limit: 120)
end
