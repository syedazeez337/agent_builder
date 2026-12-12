# 3-Way Real-Repo Benchmark on 3 Hard microsoft/markitdown Issues (#3000, #2817, #2569)
#
# Compares our three selectable FreehandExec backends end-to-end on real git worktrees:
#   1. :elish      (first-class in-process, default across Windows/macOS/Linux)
#   2. :elish_mcp  (pure-Elixir elish over stdio MCP via AB.Agent.MCPBridge)
#   3. :fastsh     (optional external Rust fastsh 1.4.3 over stdio MCP)
#
# Run with:
#   mix run --no-compile scripts/bakeoff_3way_hard_issues.exs

alias AB.Agent.MCPBridge
alias AB.Agent.Tools.FreehandExec
alias AB.Data.ID
alias AB.Observe.Clock
alias AB.Tools.{Context, Policy}
alias AB.Tools.Policy.Actor

base_dir = Path.expand("tmp/e2e_heavy_3")
repo_dir = Path.join(base_dir, "markitdown")
venv_python = Path.join(repo_dir, ".venv/Scripts/python.exe")
fastsh_exe = Path.expand("tmp/bakeoff/bin/fastsh.exe")

unless File.dir?(repo_dir), do: raise("markitdown repo not found at #{repo_dir}")
unless File.exists?(fastsh_exe), do: raise("fastsh.exe not found at #{fastsh_exe}")

python_bin = if File.exists?(venv_python), do: venv_python, else: "python"

# Start one MCPBridge hosting BOTH elish_mcp and optional external fastsh 1.4.3
{:ok, elish_spec} = MCPBridge.elish_spec(root: repo_dir, allow: [File.cwd!()], cwd: File.cwd!())
{:ok, fastsh_spec} = MCPBridge.fastsh_spec(command: fastsh_exe, cwd: repo_dir)
{:ok, bridge} = MCPBridge.start_link(servers: [elish_spec, fastsh_spec])

make_ctx = fn backend, actor_id ->
  {:ok, role} =
    Policy.new_role(
      name: :worker,
      allowed_tools: :all,
      allowed_effects: [:read, :write, :shell],
      path_scopes: [repo_dir],
      allowed_credentials: [:model_api]
    )

  {:ok, run_id} = ID.new("run")

  {:ok, ctx} =
    Context.new(
      run_id: run_id,
      actor: %Actor{id: actor_id, role: role},
      worktree: repo_dir,
      clock: Clock.system(),
      credentials: %{model_api: "sk-fake-redaction-guard-99999"},
      metadata: %{shell_backend: backend, mcp_bridge: bridge}
    )

  ctx
end

issues = [
  %{
    id: "3000",
    title: "DOCX math: underbars/overbars & arrow groupchr",
    symbol: "do_groupchr",
    target: "packages/markitdown/src/markitdown/converter_utils/docx/math/omml.py",
    other: "packages/markitdown/src/markitdown/converter_utils/docx/math/latex_dict.py",
    test_file: "packages/markitdown/tests/test_files.py",
    py_verify:
      "#{python_bin} -c \"import ast; ast.parse(open('packages/markitdown/src/markitdown/converter_utils/docx/math/omml.py', encoding='utf-8').read()); print('issue-3000-ok')\""
  },
  %{
    id: "2817",
    title: "PPTX: mark hidden slides <!-- Hidden slide -->",
    symbol: "Slide number",
    target: "packages/markitdown/src/markitdown/converters/_pptx_converter.py",
    other: "packages/markitdown/src/markitdown/converters/_docx_converter.py",
    test_file: "packages/markitdown/tests/test_files.py",
    py_verify:
      "#{python_bin} -c \"import ast; ast.parse(open('packages/markitdown/src/markitdown/converters/_pptx_converter.py', encoding='utf-8').read()); print('issue-2817-ok')\""
  },
  %{
    id: "2569",
    title: "PPTX: unrecognized shape_type NotImplementedError",
    symbol: "shape_type",
    target: "packages/markitdown/src/markitdown/converters/_pptx_converter.py",
    other: "packages/markitdown/src/markitdown/converters/_xlsx_converter.py",
    test_file: "packages/markitdown/tests/test_files.py",
    py_verify:
      "#{python_bin} -c \"import ast; ast.parse(open('packages/markitdown/src/markitdown/converters/_pptx_converter.py', encoding='utf-8').read()); print('issue-2569-ok')\""
  }
]

steps_for_issue = fn issue ->
  [
    {:builtin, "fd -e py --max-results 100 ."},
    {:builtin, "rg -c #{issue.symbol} ."},
    {:builtin, "rg #{issue.symbol} #{issue.target}"},
    {:builtin, "outline #{issue.target}"},
    {:builtin, "slice #{issue.target}:1-60 #{issue.other}:1-40"},
    {:builtin, "cat #{issue.target} | wc -l"},
    {:builtin, "diff #{issue.target} #{issue.other}"},
    {:builtin, "cat #{issue.target} | grep def | sort | head -n 10"},
    {:builtin, "fd -e py --max-results 25 . | xargs wc -l"},
    {:external, "git status --short"},
    {:external, "git log -n 3 --oneline"},
    {:external, issue.py_verify}
  ]
end

backends = [:elish, :elish_mcp, :fastsh]

# Warm up all 3 backends once
for b <- backends do
  ctx = make_ctx.(b, "warmup-#{b}")
  dl = System.monotonic_time(:millisecond) + 30_000
  {:ok, _} = FreehandExec.call(%{"command" => "echo warm"}, ctx, dl)
  {:ok, _} = FreehandExec.call(%{"command" => "fd -e py --max-results 20 ."}, ctx, dl)
end

IO.puts("\n=== 3-Way Hard-Issue Shootout on microsoft/markitdown (Issues #3000, #2817, #2569) ===\n")

summary =
  for issue <- issues do
    IO.puts("Issue ##{issue.id}: #{issue.title}")
    steps = steps_for_issue.(issue)

    backend_stats =
      for b <- backends, into: %{} do
        ctx = make_ctx.(b, "issue-#{issue.id}-#{b}")
        dl = System.monotonic_time(:millisecond) + 120_000

        {builtin_us, ext_us, errors} =
          Enum.reduce(steps, {0, 0, 0}, fn {kind, cmd}, {b_acc, e_acc, err_acc} ->
            t0 = System.monotonic_time(:microsecond)
            res = FreehandExec.call(%{"command" => cmd}, ctx, dl)
            dt = System.monotonic_time(:microsecond) - t0

            err_inc =
              case res do
                {:ok, %{"exit_code" => c}} when c in [0, 1] -> 0
                _ -> 1
              end

            if kind == :builtin do
              {b_acc + dt, e_acc, err_acc + err_inc}
            else
              {b_acc, e_acc + dt, err_acc + err_inc}
            end
          end)

        b_ms = builtin_us / 1000.0
        e_ms = ext_us / 1000.0
        tot_ms = b_ms + e_ms

        IO.puts(
          "  #{String.pad_trailing(Atom.to_string(b), 10)} | " <>
            "tools(9): #{:io_lib.format("~6.2f", [b_ms])} ms | " <>
            "ext(git+py,3): #{:io_lib.format("~6.2f", [e_ms])} ms | " <>
            "TOTAL: #{:io_lib.format("~6.2f", [tot_ms])} ms | errors: #{errors}"
        )

        {b, %{builtin_ms: b_ms, ext_ms: e_ms, total_ms: tot_ms, errors: errors}}
      end

    f_b = backend_stats[:fastsh].builtin_ms
    e_b = backend_stats[:elish].builtin_ms
    em_b = backend_stats[:elish_mcp].builtin_ms
    f_t = backend_stats[:fastsh].total_ms
    e_t = backend_stats[:elish].total_ms
    em_t = backend_stats[:elish_mcp].total_ms

    IO.puts(
      "  -> elish vs fastsh:     tools #{:io_lib.format("~5.2f", [f_b / max(e_b, 0.01)])}x faster | " <>
        "total #{:io_lib.format("~5.2f", [f_t / max(e_t, 0.01)])}x faster"
    )

    IO.puts(
      "  -> elish_mcp vs fastsh: tools #{:io_lib.format("~5.2f", [f_b / max(em_b, 0.01)])}x faster | " <>
        "total #{:io_lib.format("~5.2f", [f_t / max(em_t, 0.01)])}x faster\n"
    )

    {issue.id, backend_stats}
  end

IO.puts("=== 3-Issue Combined Totals (36 real commands per backend) ===")

totals =
  for b <- backends, into: %{} do
    b_ms = Enum.sum(Enum.map(summary, fn {_, st} -> st[b].builtin_ms end))
    e_ms = Enum.sum(Enum.map(summary, fn {_, st} -> st[b].ext_ms end))
    tot_ms = b_ms + e_ms
    errs = Enum.sum(Enum.map(summary, fn {_, st} -> st[b].errors end))

    IO.puts(
      "  #{String.pad_trailing(Atom.to_string(b), 10)} | " <>
        "tools(27): #{:io_lib.format("~7.2f", [b_ms])} ms | " <>
        "ext(9): #{:io_lib.format("~7.2f", [e_ms])} ms | " <>
        "TOTAL: #{:io_lib.format("~7.2f", [tot_ms])} ms | errors: #{errs}"
    )

    {b, %{builtin_ms: b_ms, ext_ms: e_ms, total_ms: tot_ms, errors: errs}}
  end

IO.puts(
  "\nOverall elish (first-class) vs fastsh 1.4.3: " <>
    "tools #{:io_lib.format("~.2f", [totals[:fastsh].builtin_ms / max(totals[:elish].builtin_ms, 0.01)])}x faster, " <>
    "end-to-end #{:io_lib.format("~.2f", [totals[:fastsh].total_ms / max(totals[:elish].total_ms, 0.01)])}x faster"
)

IO.puts(
  "Overall elish_mcp vs fastsh 1.4.3:           " <>
    "tools #{:io_lib.format("~.2f", [totals[:fastsh].builtin_ms / max(totals[:elish_mcp].builtin_ms, 0.01)])}x faster, " <>
    "end-to-end #{:io_lib.format("~.2f", [totals[:fastsh].total_ms / max(totals[:elish_mcp].total_ms, 0.01)])}x faster"
)

MCPBridge.stop(bridge)
