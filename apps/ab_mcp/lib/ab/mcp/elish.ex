defmodule AB.MCP.Elish do
  @moduledoc """
  Three-tool Model Context Protocol (MCP) facade for `elish` (`run`, `run_batch`,
  `session`), schema-compatible with `fastsh` and backed 100% by pure Erlang/Elixir
  (`AB.Tools.Elish`, `AB.MCP.Elish.Fetch`, and `AB.MCP.Elish.SessionManager`).
  """

  alias AB.Data.ID
  alias AB.MCP.Elish.{Fetch, SessionManager}
  alias AB.Observe.Clock
  alias AB.Tools.{Context, Elish, Policy}
  alias AB.Tools.Policy.Actor

  @doc """
  Returns the 3 `elish` MCP tool definitions (`run`, `run_batch`, `session`)
  scoped to `root` (defaults to `File.cwd!()`).

  Options:
    * `:root` - authorized root directory (default `File.cwd!()`)
    * `:allowed_roots` - additional authorized roots (default `[root]`)
    * `:session_manager` - `SessionManager` server name (default `AB.MCP.Elish.SessionManager`)
    * `:fetch_opts` - options forwarded to `AB.MCP.Elish.Fetch.run/2`
  """
  @spec tools(keyword()) :: [map()]
  def tools(opts \\ []) when is_list(opts) do
    root = opts |> Keyword.get(:root, File.cwd!()) |> Path.expand()
    allowed_roots = Keyword.get(opts, :allowed_roots, [root]) |> Enum.map(&Path.expand/1)
    session_manager = Keyword.get(opts, :session_manager, SessionManager)
    fetch_opts = Keyword.get(opts, :fetch_opts, [])

    context = build_context(root, allowed_roots)
    fetch_fn = fn args, _run_opts -> Fetch.run(args, fetch_opts) end

    [
      %{
        name: "run",
        description:
          "Run a single POSIX/bash command in-process (rg, grep, fd, find, ls, cat, head, tail, wc, sort, uniq, sed, diff, cut, tr, jq, xargs, tee, nl, stat, outline, slice, fetch, mkdir, rm, cp, mv, compact, digest) or via supervised WinDaemon/PwshSession with zero orphan-pipe hangs.",
        input_schema: %{
          "type" => "object",
          "required" => ["cmd"],
          "properties" => %{
            "cmd" => %{"type" => "string", "minLength" => 1},
            "cwd" => %{"type" => ["string", "null"]},
            "timeout_ms" => %{"type" => ["integer", "null"], "minimum" => 1},
            "max_output_bytes" => %{"type" => ["integer", "null"], "minimum" => 0},
            "compact" => %{"type" => ["boolean", "null"]}
          }
        },
        handler: fn args ->
          cmd = Map.fetch!(args, "cmd")
          cwd = args["cwd"] || root

          run_opts =
            [fetch_fn: fetch_fn]
            |> maybe_put_opt(:timeout_ms, args["timeout_ms"])
            |> maybe_put_opt(:max_output_bytes, args["max_output_bytes"])
            |> maybe_put_opt(:compact, args["compact"])

          case Elish.run(cmd, cwd, context, run_opts) do
            {:ok, %{"exit_code" => 0, "output" => out}} ->
              {:ok, out}

            {:ok, %{"exit_code" => code, "output" => out}} ->
              {:ok, "#{out}\n[exit #{code}]"}

            {:error, _} = err ->
              err
          end
        end
      },
      %{
        name: "run_batch",
        description:
          "Run N commands in parallel (or DAG `after` / `after_any` order) using shorthand `cmds` + top-level `cwd` or `jobs` objects, enforcing a compact total response budget.",
        input_schema: %{
          "type" => "object",
          "properties" => %{
            "cmds" => %{
              "type" => ["array", "null"],
              "items" => %{"type" => "string"}
            },
            "jobs" => %{
              "type" => ["array", "null"],
              "items" => %{
                "type" => "object",
                "required" => ["cmd"],
                "properties" => %{
                  "id" => %{"type" => ["string", "null"]},
                  "cmd" => %{"type" => "string"},
                  "cwd" => %{"type" => ["string", "null"]},
                  "timeout_ms" => %{"type" => ["integer", "null"], "minimum" => 1},
                  "after" => %{"type" => ["array", "null"], "items" => %{"type" => "string"}},
                  "after_any" => %{"type" => ["array", "null"], "items" => %{"type" => "string"}}
                }
              }
            },
            "cwd" => %{"type" => ["string", "null"]},
            "timeout_ms" => %{"type" => ["integer", "null"], "minimum" => 1},
            "max_output_bytes" => %{"type" => ["integer", "null"], "minimum" => 0},
            "max_concurrency" => %{"type" => ["integer", "null"], "minimum" => 1},
            "fail_fast" => %{"type" => ["boolean", "null"]},
            "compact" => %{"type" => ["boolean", "null"]}
          }
        },
        handler: fn args ->
          raw_jobs = args["jobs"] || args["cmds"] || []
          cwd = args["cwd"] || root

          batch_opts =
            [fetch_fn: fetch_fn]
            |> maybe_put_opt(:timeout_ms, args["timeout_ms"])
            |> maybe_put_opt(:max_output_bytes, args["max_output_bytes"])
            |> maybe_put_opt(:max_concurrency, args["max_concurrency"])
            |> maybe_put_opt(:fail_fast, args["fail_fast"])
            |> maybe_put_opt(:compact, args["compact"])

          Elish.run_batch(raw_jobs, cwd, context, batch_opts)
        end
      },
      %{
        name: "session",
        description:
          "Manage long-running background processes or REPL sessions (start, read, write, kill, list) with optional `wait_for` regex or `port:<N>` readiness check.",
        input_schema: %{
          "type" => "object",
          "required" => ["action"],
          "properties" => %{
            "action" => %{
              "type" => "string",
              "enum" => ["start", "read", "write", "kill", "list"]
            },
            "cmd" => %{"type" => ["string", "null"]},
            "cwd" => %{"type" => ["string", "null"]},
            "id" => %{"type" => ["string", "null"]},
            "input" => %{"type" => ["string", "null"]},
            "timeout_ms" => %{"type" => ["integer", "null"], "minimum" => 1},
            "wait_for" => %{"type" => ["string", "null"]},
            "wait_ms" => %{"type" => ["integer", "null"], "minimum" => 0}
          }
        },
        handler: fn args ->
          SessionManager.call(args, root, session_manager)
        end
      }
    ]
  end

  defp build_context(root, allowed_roots) do
    {:ok, role} =
      Policy.new_role(
        name: :elish_mcp,
        allowed_tools: :all,
        allowed_effects: [:read, :write, :shell],
        path_scopes: allowed_roots,
        allowed_credentials: []
      )

    actor = %Actor{id: "elish-mcp", role: role}
    {:ok, run_id} = ID.new("elish")

    {:ok, ctx} =
      Context.new(
        run_id: run_id,
        actor: actor,
        worktree: root,
        clock: Clock.system(),
        credentials: %{}
      )

    ctx
  end

  defp maybe_put_opt(opts, _key, nil), do: opts
  defp maybe_put_opt(opts, key, val), do: Keyword.put(opts, key, val)
end
