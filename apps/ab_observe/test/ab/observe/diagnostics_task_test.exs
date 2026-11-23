defmodule AB.Observe.DiagnosticsTaskTest do
  use ExUnit.Case, async: false

  setup do
    shell = Mix.shell()
    path = System.get_env("PATH")
    Mix.shell(Mix.Shell.Process)

    on_exit(fn ->
      Mix.shell(shell)
      if path, do: System.put_env("PATH", path), else: System.delete_env("PATH")
    end)
  end

  @tag :tmp_dir
  test "prints a text report by default and JSON with --json", %{tmp_dir: dir} do
    guardian = if AB.Platform.os_family() == :windows, do: "pwsh.exe", else: "sh"
    executable = Path.join(dir, guardian)
    File.write!(executable, "")
    if AB.Platform.os_family() != :windows, do: File.chmod!(executable, 0o755)
    System.put_env("PATH", dir)

    run([])
    assert_received {:mix_shell, :info, [text]}
    assert text =~ "[ok] system:"
    assert String.ends_with?(text, "overall: ok")

    run(["--json"])
    assert_received {:mix_shell, :info, [json]}
    assert %{"status" => "ok", "checks" => [%{"name" => "system"}]} = JSON.decode!(json)
  end

  @tag :tmp_dir
  test "prints an error report and signals a nonzero Mix exit", %{tmp_dir: dir} do
    System.put_env("PATH", dir)

    for args <- [[], ["--json"]] do
      error = assert_raise Mix.Error, fn -> run(args) end
      assert error.mix != 0
      assert_received {:mix_shell, :info, [output]}

      case args do
        [] -> assert String.ends_with?(output, "overall: error")
        _ -> assert %{"status" => "error"} = JSON.decode!(output)
      end
    end
  end

  defp run(args) do
    Mix.Task.reenable("ab.diagnostics")
    Mix.Task.run("ab.diagnostics", args)
  end
end
