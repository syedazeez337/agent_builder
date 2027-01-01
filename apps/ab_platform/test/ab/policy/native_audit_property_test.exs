defmodule AB.Policy.NativeAuditPropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.Policy.NativeAudit

  @moduletag :tmp_dir

  defp safe_string_fragment do
    gen all(
          prefix <- string(:alphanumeric, max_length: 12),
          suffix <- string(:alphanumeric, max_length: 12)
        ) do
      prefix <> "#" <> suffix
    end
  end

  property "mix.exs native markers after a # inside a string literal are never hidden", %{
    tmp_dir: root
  } do
    check all(
            note <- safe_string_fragment(),
            marker <-
              member_of([
                "{:elixir_make, \"~> 0.8\"}",
                "{:rustler, \"~> 0.38\"}",
                "{:cc_precompiler, \"~> 0.1\"}"
              ]),
            max_runs: 40
          ) do
      pkg = Path.join(root, "mix_#{System.unique_integer([:positive])}")
      File.mkdir_p!(pkg)

      File.write!(
        Path.join(pkg, "mix.exs"),
        "def deps, do: [{:foo, note: \"#{note}\"}, #{marker}]\n"
      )

      assert NativeAudit.reasons(pkg) != []
    end
  end

  property "Makefile compiler invocations after a # inside quotes are never hidden", %{
    tmp_dir: root
  } do
    check all(
            note <- safe_string_fragment(),
            compiler <- member_of(["gcc", "clang", "cc", "$(CC)", "cargo"]),
            max_runs: 40
          ) do
      pkg = Path.join(root, "mk_#{System.unique_integer([:positive])}")
      File.mkdir_p!(pkg)

      File.write!(
        Path.join(pkg, "Makefile"),
        "all:\n\techo \"#{note}\" && #{compiler} -o a a.c\n"
      )

      assert NativeAudit.reasons(pkg) == ["has a Makefile that invokes a native compiler"]
    end
  end

  property "rebar.config markers after a % inside a string literal are never hidden", %{
    tmp_dir: root
  } do
    check all(
            prefix <- string(:alphanumeric, max_length: 10),
            suffix <- string(:alphanumeric, max_length: 10),
            max_runs: 30
          ) do
      pkg = Path.join(root, "rebar_#{System.unique_integer([:positive])}")
      File.mkdir_p!(pkg)

      File.write!(
        Path.join(pkg, "rebar.config"),
        "{note, \"#{prefix}%#{suffix}\"}. {port_specs, [{\"priv/x.so\", [\"c_src/x.c\"]}]}.\n"
      )

      assert "declares rebar port_specs" in NativeAudit.reasons(pkg)
    end
  end

  property "0xCAFEBABE classifies count < 45 as fat Mach-O and >= 45 as Java class", %{
    tmp_dir: root
  } do
    check all(count <- integer(0..100), tail <- binary(max_length: 32), max_runs: 60) do
      file = Path.join(root, "hdr_#{System.unique_integer([:positive])}.bin")
      File.write!(file, <<0xCA, 0xFE, 0xBA, 0xBE, count::32, tail::binary>>)
      expected = if count < 45, do: :native, else: :not_native
      assert NativeAudit.native_binary(file) == expected
    end
  end

  test "audit_project does not create new atoms for unknown dependency directory names", %{
    tmp_dir: root
  } do
    deps = Path.join(root, "deps")
    lock = Path.join(root, "mix.lock")
    File.mkdir_p!(deps)

    unique = "unseen_dep_#{System.unique_integer([:positive])}_#{:erlang.phash2(make_ref())}"
    File.mkdir_p!(Path.join(deps, unique))
    File.write!(lock, "%{\"#{unique}\" => {:hex, :ignored, \"1.0.0\"}}\n")

    assert_raise ArgumentError, fn -> String.to_existing_atom(unique) end
    assert NativeAudit.audit_project(deps_path: deps, lockfile: lock) == []
    assert_raise ArgumentError, fn -> String.to_existing_atom(unique) end
  end

  test "unreadable deps_path returns a finding instead of raising File.Error", %{tmp_dir: root} do
    not_a_dir = Path.join(root, "not_a_dir")
    File.write!(not_a_dir, "plain file")
    lock = Path.join(root, "mix.lock")

    assert [%{reason: "directory " <> _}] =
             NativeAudit.audit_project(deps_path: not_a_dir, lockfile: lock)
  end
end
