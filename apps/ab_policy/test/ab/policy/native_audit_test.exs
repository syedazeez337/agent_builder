defmodule AB.Policy.NativeAuditTest do
  use ExUnit.Case, async: true

  alias AB.Policy.NativeAudit

  @moduletag :tmp_dir

  defp dep(root, name, files) do
    path = Path.join(root, Atom.to_string(name))

    for {relative, content} <- files do
      file = Path.join(path, relative)
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, content)
    end

    File.mkdir_p!(path)
    {name, path}
  end

  test "a pure Elixir dependency passes", %{tmp_dir: root} do
    deps =
      Map.new([
        dep(root, :pure, %{
          "mix.exs" => "defmodule Pure.MixProject do\n  use Mix.Project\nend\n",
          "lib/pure.ex" => "defmodule Pure do\nend\n",
          "priv/static/app.js" => "console.log(1)",
          "priv/static/app.min.js" => "x"
        })
      ])

    assert NativeAudit.scan(deps) == []
  end

  test "flags native source directories, build files and compilers", %{tmp_dir: root} do
    deps =
      Map.new([
        dep(root, :cnif, %{
          "c_src/nif.c" => "int x;",
          "Makefile" => "all:",
          "mix.exs" => "compilers: [:elixir_make] ++ Mix.compilers()"
        }),
        dep(root, :rusty, %{
          "native/rusty/Cargo.toml" => "[package]",
          "mix.exs" => "use Rustler, otp_app: :rusty"
        })
      ])

    reasons = NativeAudit.scan(deps) |> Enum.group_by(& &1.dep, & &1.reason)

    assert "has a c_src/ directory" in reasons[:cnif]
    assert "has a Makefile at its root" in reasons[:cnif]
    assert "uses the :elixir_make compiler" in reasons[:cnif]
    assert "has a native/ directory" in reasons[:rusty]
    assert "uses Rustler" in reasons[:rusty]
  end

  test "flags native binaries in priv regardless of extension case", %{tmp_dir: root} do
    deps =
      Map.new([
        dep(root, :bins, %{
          "priv/watcher.EXE" => "MZ",
          "priv/lib/nif.so" => "ELF",
          "priv/arm64/nif.dylib" => "x"
        })
      ])

    reasons = deps |> NativeAudit.scan() |> Enum.map(& &1.reason)

    assert "ships a native binary: priv/arm64/nif.dylib" in reasons
    assert "ships a native binary: priv/lib/nif.so" in reasons
    assert "ships a native binary: priv/watcher.EXE" in reasons
  end

  test "flags rebar port specs and the pc plugin", %{tmp_dir: root} do
    deps =
      Map.new([
        dep(root, :rebar_port, %{
          "rebar.config" => "{port_specs, [{\"priv/x.so\", [\"c_src/x.c\"]}]}.\n{plugins, [pc]}."
        })
      ])

    reasons = deps |> NativeAudit.scan() |> Enum.map(& &1.reason)

    assert "declares rebar port_specs" in reasons
    assert "uses the rebar pc plugin" in reasons
  end

  test "allowlisted dependencies are skipped", %{tmp_dir: root} do
    deps = Map.new([dep(root, :approved, %{"c_src/x.c" => "int x;"})])

    assert NativeAudit.scan(deps, [:approved]) == []
    assert [%{dep: :approved}] = NativeAudit.scan(deps, [])
  end

  test "a missing dependency directory yields no findings", %{tmp_dir: root} do
    assert NativeAudit.scan(%{ghost: Path.join(root, "does-not-exist")}) == []
  end
end
