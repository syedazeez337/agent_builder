defmodule AB.Policy.NativeAuditTest do
  use ExUnit.Case, async: true

  alias AB.Policy.NativeAudit

  @moduletag :tmp_dir

  @elf <<0x7F, "ELF", 2, 1, 1, 0>>
  @macho <<0xCF, 0xFA, 0xED, 0xFE, 7, 0, 0, 1>>
  # A minimal PE: DOS header with e_lfanew = 64 at 0x3C, then "PE\0\0" at 64.
  @pe <<"MZ", 0::size(58)-unit(8), 64::little-32, "PE", 0, 0, 0x64, 0x86>>
  @fat_macho_64 <<0xCA, 0xFE, 0xBA, 0xBF, 0, 0, 0, 2>>
  @fat_macho <<0xCA, 0xFE, 0xBA, 0xBE, 0, 0, 0, 2>>
  @java_class <<0xCA, 0xFE, 0xBA, 0xBE, 0, 0, 0, 52>>

  defp package(root, name, files) do
    path = Path.join(root, Atom.to_string(name))
    File.mkdir_p!(path)

    for {relative, content} <- files do
      file = Path.join(path, relative)
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, content)
    end

    {name, path}
  end

  defp reasons_for(root, files) do
    {name, path} = package(root, :pkg, files)
    %{name => path} |> NativeAudit.scan() |> Enum.map(& &1.reason)
  end

  describe "scan/2" do
    test "a pure Elixir package passes", %{tmp_dir: root} do
      assert reasons_for(root, %{
               "mix.exs" => "defmodule Pure.MixProject do\n  use Mix.Project\nend\n",
               "lib/pure.ex" => "defmodule Pure do\nend\n",
               "priv/static/app.js" => "console.log(1)",
               "priv/static/logo.png" => <<0x89, "PNG">>,
               "priv/data.java.class" => @java_class
             }) == []
    end

    test "flags native source directories and always-native build files", %{tmp_dir: root} do
      reasons =
        reasons_for(root, %{
          "c_src/nif.c" => "int x;",
          "native/x/src/lib.rs" => "",
          "Cargo.toml" => "[package]",
          "CMakeLists.txt" => "project(x)"
        })

      assert "has a c_src/ directory" in reasons
      assert "has a native/ directory" in reasons
      assert "has a Cargo.toml at its root" in reasons
      assert "has a CMakeLists.txt at its root" in reasons
    end

    test "Makefile comments do not count, direct compiler recipes do", %{tmp_dir: root} do
      assert reasons_for(Path.join(root, "comment"), %{
               "Makefile" =>
                 "# Docs are built with gcc-style flags\ndocs:\n\tmix docs # not gcc\n"
             }) == []

      assert reasons_for(Path.join(root, "direct"), %{"Makefile" => "all:\n\tcc -o x x.c\n"}) ==
               ["has a Makefile that invokes a native compiler"]
    end

    test "plain text starting with MZ is not a PE binary", %{tmp_dir: root} do
      assert reasons_for(root, %{"priv/notes.txt" => "MZ notes about the project"}) == []
    end

    test "64-bit fat Mach-O is detected", %{tmp_dir: root} do
      assert reasons_for(root, %{"priv/universal64" => @fat_macho_64}) ==
               ["ships a native binary: priv/universal64"]
    end

    test "symlinks are reported, not followed", %{tmp_dir: root} do
      {_name, path} = package(root, :linked, %{"priv/real.txt" => "x"})

      case File.ln_s(Path.join(path, "priv/real.txt"), Path.join(path, "priv/link")) do
        :ok ->
          assert [%{reason: "could not inspect priv/link (symbolic link, not followed)"}] =
                   NativeAudit.scan(%{linked: path})

        {:error, _} ->
          # The BEAM cannot create symlinks on Windows without the privilege.
          :ok
      end
    end

    test "a Makefile counts only when it invokes a native compiler", %{tmp_dir: root} do
      assert reasons_for(Path.join(root, "docs"), %{"Makefile" => "docs:\n\tmix docs\n"}) == []

      assert reasons_for(Path.join(root, "nif"), %{"Makefile" => "all:\n\t$(CC) -o x x.c\n"}) ==
               ["has a Makefile that invokes a native compiler"]
    end

    test "Mix declarations are found, comments are ignored", %{tmp_dir: root} do
      declared =
        reasons_for(Path.join(root, "declared"), %{
          "mix.exs" => """
          def project, do: [compilers: [:elixir_make] ++ Mix.compilers()]
          defp deps, do: [{:rustler, "~> 0.38"}, {:cc_precompiler, "~> 0.1"}]
          """
        })

      assert "declares the :elixir_make compiler" in declared
      assert "depends on Rustler" in declared
      assert "depends on a C precompiler" in declared

      commented =
        reasons_for(Path.join(root, "commented"), %{
          "mix.exs" =>
            "# We do not use Rustler or {:elixir_make, ...} here.\ndefmodule X do\nend\n"
        })

      assert commented == []
    end

    test "rebar port specs and the pc plugin are found", %{tmp_dir: root} do
      reasons =
        reasons_for(root, %{
          "rebar.config" => "{port_specs, [{\"priv/x.so\", [\"c_src/x.c\"]}]}.\n{plugins, [pc]}."
        })

      assert "declares rebar port_specs" in reasons
      assert "uses the rebar pc plugin" in reasons
    end

    test "binaries are detected by header anywhere in the tree", %{tmp_dir: root} do
      reasons =
        reasons_for(root, %{
          "priv/watcher" => @elf,
          "priv/darwin/listener" => @macho,
          "bin/tool" => @pe,
          "priv/universal" => @fat_macho
        })

      assert "ships a native binary: bin/tool" in reasons
      assert "ships a native binary: priv/darwin/listener" in reasons
      assert "ships a native binary: priv/universal" in reasons
      assert "ships a native binary: priv/watcher" in reasons
    end

    test "binaries are detected by extension, including versioned libraries", %{tmp_dir: root} do
      reasons =
        reasons_for(root, %{
          "priv/libfoo.so.1" => "x",
          "priv/nif.DLL" => "x",
          "priv/addon.node" => "x"
        })

      assert "ships a native binary: priv/addon.node" in reasons
      assert "ships a native binary: priv/libfoo.so.1" in reasons
      assert "ships a native binary: priv/nif.DLL" in reasons
    end

    test "tmp, _build and deps at a package root are skipped", %{tmp_dir: root} do
      assert reasons_for(root, %{
               "tmp/fixture/priv/x.so" => @elf,
               "_build/test/lib/x.so" => @elf,
               "deps/other/priv/x.so" => @elf
             }) == []
    end

    test "a missing package directory is a finding, not clean", %{tmp_dir: root} do
      assert [%{package: :ghost, reason: "source directory could not be read" <> _}] =
               NativeAudit.scan(%{ghost: Path.join(root, "does-not-exist")})
    end

    test "allowlisted packages are skipped", %{tmp_dir: root} do
      packages = Map.new([package(root, :approved, %{"c_src/x.c" => "int x;"})])

      assert NativeAudit.scan(packages, [:approved]) == []
      assert [%{package: :approved}] = NativeAudit.scan(packages, [])
    end
  end

  describe "audit_project/1" do
    setup %{tmp_dir: root} do
      deps = Path.join(root, "deps")
      apps = Path.join(root, "apps")
      File.mkdir_p!(deps)
      File.mkdir_p!(apps)
      %{deps: deps, apps: apps, lock: Path.join(root, "mix.lock")}
    end

    test "covers every fetched dep and every umbrella app", ctx do
      package(ctx.deps, :prod_only, %{"c_src/x.c" => ""})

      package(ctx.apps, :ab_thing, %{
        "mix.exs" => "defmodule AbThing.MixProject do\nend\n",
        "priv/helper" => @elf
      })

      File.write!(ctx.lock, ~s(%{"prod_only": {:hex, :prod_only, "1.0.0"}}\n))

      findings =
        NativeAudit.audit_project(deps_path: ctx.deps, lockfile: ctx.lock, apps_path: ctx.apps)

      assert %{package: :prod_only, reason: "has a c_src/ directory"} in findings
      assert %{package: :ab_thing, reason: "ships a native binary: priv/helper"} in findings
    end

    test "an app with the same name cannot hide a fetched dependency", ctx do
      package(ctx.deps, :clash, %{"c_src/x.c" => ""})
      package(ctx.apps, :clash, %{"mix.exs" => "defmodule Clash.MixProject do\nend\n"})

      findings =
        NativeAudit.audit_project(deps_path: ctx.deps, lockfile: ctx.lock, apps_path: ctx.apps)

      assert %{package: :clash, reason: "has a c_src/ directory"} in findings
    end

    test "directories under apps without a mix.exs are not packages", ctx do
      package(ctx.apps, :not_an_app, %{"priv/x.so" => @elf})

      assert NativeAudit.audit_project(
               deps_path: ctx.deps,
               lockfile: ctx.lock,
               apps_path: ctx.apps
             ) ==
               []
    end

    test "resolved path dependencies outside deps are scanned", ctx do
      {_, outside} =
        package(Path.join(ctx.tmp_dir, "elsewhere"), :local_dep, %{"c_src/x.c" => ""})

      findings =
        NativeAudit.audit_project(
          deps_path: ctx.deps,
          lockfile: ctx.lock,
          resolved: %{local_dep: outside}
        )

      assert findings == [%{package: :local_dep, reason: "has a c_src/ directory"}]
    end

    test "a resolved dependency with a missing source is a finding", ctx do
      gone = Path.join(ctx.tmp_dir, "gone")

      assert [%{package: :gone, reason: "is resolved by Mix but its source is missing: " <> _}] =
               NativeAudit.audit_project(
                 deps_path: ctx.deps,
                 lockfile: ctx.lock,
                 resolved: %{gone: gone}
               )
    end

    test "a locked but unfetched dependency is a finding", ctx do
      File.write!(ctx.lock, ~s(%{"missing": {:hex, :missing, "1.0.0"}}\n))

      assert [
               %{
                 package: :missing,
                 reason: "is in the lockfile but not fetched; run mix deps.get"
               }
             ] =
               NativeAudit.audit_project(deps_path: ctx.deps, lockfile: ctx.lock)
    end

    test "an unparseable lockfile is a finding", ctx do
      File.write!(ctx.lock, "%{oops")

      assert [%{package: :"mix.lock", reason: "lockfile could not be parsed"}] =
               NativeAudit.audit_project(deps_path: ctx.deps, lockfile: ctx.lock)
    end

    test "no lockfile and no deps passes", ctx do
      assert NativeAudit.audit_project(deps_path: ctx.deps, lockfile: ctx.lock) == []
    end
  end
end
