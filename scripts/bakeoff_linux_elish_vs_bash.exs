# Linux Cross-OS Benchmark: elish (first-class) vs elish_mcp vs stock Linux bash -lc
#
# Run inside Ubuntu 24.04 (abtest on box-c40b62) or any Linux/macOS host:
#   mix run --no-compile scripts/bakeoff_linux_elish_vs_bash.exs

alias AB.Agent.MCPBridge
alias AB.Agent.Tools.FreehandExec
alias AB.Data.ID
alias AB.Observe.Clock
alias AB.Tools.{Context, Elish, Policy}
alias AB.Tools.Native.Shell
alias AB.Tools.Policy.Actor

base_dir = Path.expand("tmp/linux_bakeoff")
repo_dir = Path.join(base_dir, "bigrepo")
logs_dir = Path.join(base_dir, "logs")
File.mkdir_p!(repo_dir)
File.mkdir_p!(logs_dir)

# Seed 2,500-file repo + 60,000-line log + sample files
marker = Path.join(repo_dir, ".seeded_2500")

unless File.exists?(marker) do
  File.write!(Path.join(repo_dir, ".gitignore"), "__pycache__/\n*.pyc\n")

  for pkg <- 1..10 do
    pkg_dir = Path.join(repo_dir, "pkg_#{String.pad_leading(Integer.to_string(pkg), 2, "0")}")
    File.mkdir_p!(pkg_dir)

    for i <- 1..250 do
      hit = if rem(i, 25) == 0, do: "\n    return target_symbol_needle(#{pkg}, #{i})\n", else: ""

      content = """
      \"\"\"Module #{pkg}_#{i}.\"\"\"

      class Worker#{pkg}_#{i}:
          def process(self, value: int) -> int:
              total = value * #{i} + #{pkg}#{hit}
              return total
      """

      File.write!(
        Path.join(pkg_dir, "mod_#{String.pad_leading(Integer.to_string(i), 3, "0")}.py"),
        content
      )
    end
  end

  File.write!(marker, "ok\n")
end

file_a = Path.join(base_dir, "file_a.py")
file_b = Path.join(base_dir, "file_b.py")
data_json = Path.join(base_dir, "data.json")
log_file = Path.join(logs_dir, "app.log")

lines_a =
  Enum.map_join(1..200, "\n", fn i ->
    if rem(i, 20) == 0, do: "def handler_#{i}(x): return x + #{i}", else: "# line #{i} payload"
  end) <> "\n"

File.write!(file_a, lines_a)
File.write!(file_b, String.replace(lines_a, "handler_40(x): return x + 40", "handler_40(x): return x * 40"))

items = Enum.map(1..50, fn i -> %{"id" => i, "name" => "item_#{i}"} end)
File.write!(data_json, JSON.encode!(%{"project" => "elish", "items" => items}))

unless File.exists?(log_file) and File.stat!(log_file).size > 2_000_000 do
  services = ["auth", "billing", "search", "worker", "gateway"]

  iodata =
    for i <- 1..60_000 do
      svc = Enum.at(services, rem(i, 5))
      lvl = cond do rem(i, 200) == 0 -> "ERROR"; rem(i, 50) == 0 -> "WARN"; true -> "INFO" end
      "2026-12-11T10:00:00Z #{lvl} #{svc} req=#{i}\n"
    end

  File.write!(log_file, iodata)
end

{:ok, elish_spec} = MCPBridge.elish_spec(root: base_dir, allow: [repo_dir, File.cwd!()], cwd: File.cwd!())
{:ok, bridge} = MCPBridge.start_link(servers: [elish_spec])

make_ctx = fn dir, backend ->
  {:ok, role} =
    Policy.new_role(
      name: :worker,
      allowed_tools: :all,
      allowed_effects: [:read, :write, :shell],
      path_scopes: [base_dir, repo_dir],
      allowed_credentials: [:model_api]
    )

  {:ok, run_id} = ID.new("run")

  {:ok, ctx} =
    Context.new(
      run_id: run_id,
      actor: %Actor{id: "linux-bench-#{backend}", role: role},
      worktree: dir,
      clock: Clock.system(),
      credentials: %{model_api: "sk-linux-test-secret-12345"},
      metadata: %{shell_backend: backend, mcp_bridge: bridge}
    )

  ctx
end

run_stock_bash = fn cmd, ctx, dl ->
  Shell.call(
    %{
      "command" => "bash",
      "args" => ["-lc", cmd],
      "cwd" => ctx.worktree,
      "timeout_ms" => 30_000,
      "max_output_bytes" => 65_536,
      "output_mode" => "head_tail"
    },
    ctx,
    dl
  )
end

percentile = fn list, p ->
  s = Enum.sort(list)
  Enum.at(s, min(max(round(p * length(s)) - 1, 0), length(s) - 1))
end

fmt = fn v -> :io_lib.format("~6.2f", [v]) |> IO.iodata_to_binary() end

# Cases that work identically on stock Linux bash AND elish
cases = [
  {"1. echo_builtin", base_dir, "echo hello-linux", "echo hello-linux"},
  {"2. cat_file", base_dir, "cat file_a.py", "cat file_a.py"},
  {"3. diff_files", base_dir, "diff file_a.py file_b.py", "diff -u file_a.py file_b.py"},
  {"4. find_2500_files", repo_dir, "fd -e py --max-results 100 .", "find . -type f -name '*.py' | head -n 100"},
  {"5. grep_2500_files", repo_dir, "rg -c target_symbol_needle .", "grep -rn target_symbol_needle . | head -n 100"},
  {"6. log_60k_pipeline", base_dir, "cat logs/app.log | grep ERROR | cut -d' ' -f3 | sort | uniq -c | sort -rn",
   "cat logs/app.log | grep ERROR | cut -d' ' -f3 | sort | uniq -c | sort -rn"},
  {"7. xargs_wc_50", repo_dir, "fd -e py --max-results 50 . | xargs wc -l",
   "find . -type f -name '*.py' | head -n 50 | xargs wc -l"},
  {"8. external_git_ver", base_dir, "git --version", "git --version"}
]

n = 15
dl = fn -> System.monotonic_time(:millisecond) + 60_000 end

IO.puts("\n=== Linux Cross-OS Benchmark: elish (first-class) vs elish_mcp vs stock bash -lc (N=#{n}) ===\n")

totals =
  Enum.reduce(cases, %{elish: 0.0, elish_mcp: 0.0, bash: 0.0}, fn {label, dir, elish_cmd, bash_cmd}, acc ->
    ctx_e = make_ctx.(dir, :elish)
    ctx_m = make_ctx.(dir, :elish_mcp)
    ctx_b = make_ctx.(dir, :elish)

    # Warmup
    {:ok, _} = FreehandExec.call(%{"command" => elish_cmd}, ctx_e, dl.())
    {:ok, _} = FreehandExec.call(%{"command" => elish_cmd}, ctx_m, dl.())
    {:ok, _} = run_stock_bash.(bash_cmd, ctx_b, dl.())

    e_times =
      for _ <- 1..n do
        t0 = System.monotonic_time(:microsecond)
        {:ok, _} = FreehandExec.call(%{"command" => elish_cmd}, ctx_e, dl.())
        (System.monotonic_time(:microsecond) - t0) / 1000.0
      end

    m_times =
      for _ <- 1..n do
        t0 = System.monotonic_time(:microsecond)
        {:ok, _} = FreehandExec.call(%{"command" => elish_cmd}, ctx_m, dl.())
        (System.monotonic_time(:microsecond) - t0) / 1000.0
      end

    b_times =
      for _ <- 1..n do
        t0 = System.monotonic_time(:microsecond)
        {:ok, _} = run_stock_bash.(bash_cmd, ctx_b, dl.())
        (System.monotonic_time(:microsecond) - t0) / 1000.0
      end

    ep = percentile.(e_times, 0.50)
    mp = percentile.(m_times, 0.50)
    bp = percentile.(b_times, 0.50)

    IO.puts(
      String.pad_trailing(label, 22) <>
        " | bash -lc: #{fmt.(bp)} ms" <>
        " | elish_mcp: #{fmt.(mp)} ms (#{fmt.(bp / max(mp, 0.01))}x)" <>
        " | elish: #{fmt.(ep)} ms (#{fmt.(bp / max(ep, 0.01))}x)"
    )

    %{elish: acc.elish + ep, elish_mcp: acc.elish_mcp + mp, bash: acc.bash + bp}
  end)

# Also benchmark 12-op run_batch vs 12 sequential bash -lc calls
ctx_batch = make_ctx.(base_dir, :elish)
batch_cmds = [
  "echo b1",
  "cat file_a.py | head -n 5",
  "wc -l file_a.py",
  "diff file_a.py file_b.py",
  "outline file_a.py",
  "slice file_a.py:1-10",
  "jq -r '.project' data.json",
  "ls .",
  "rg handler_40 file_a.py",
  "cat file_b.py | tail -n 5",
  "echo 'x:y:z' | cut -d: -f2",
  "git --version"
]

{:ok, _} = Elish.run_batch(batch_cmds, base_dir, ctx_batch)
t0 = System.monotonic_time(:microsecond)
{:ok, _} = Elish.run_batch(batch_cmds, base_dir, ctx_batch)
batch_ms = (System.monotonic_time(:microsecond) - t0) / 1000.0

IO.puts("\nSum of p50s (8 cases):")
IO.puts("  stock bash -lc: #{fmt.(totals.bash)} ms")
IO.puts("  elish_mcp:      #{fmt.(totals.elish_mcp)} ms (#{fmt.(totals.bash / max(totals.elish_mcp, 0.01))}x faster than bash)")
IO.puts("  elish (native): #{fmt.(totals.elish)} ms (#{fmt.(totals.bash / max(totals.elish, 0.01))}x faster than bash)")
IO.puts("  elish run_batch (12 mixed ops incl. git): #{fmt.(batch_ms)} ms")

MCPBridge.stop(bridge)
