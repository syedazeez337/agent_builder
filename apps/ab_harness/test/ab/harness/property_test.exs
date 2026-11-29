defmodule AB.Harness.PropertyTest do
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias AB.Data.Contracts
  alias AB.Harness.{Brief, External}
  alias AB.Harness.Plugins.{Agy, ClaudeCode, Codex}

  @moduletag :tmp_dir

  defp hostile_line_gen do
    one_of([
      string(:printable, max_length: 120),
      binary(max_length: 64),
      constant(~s({"type":"unknown_type_xyz","a":1})),
      constant(~s({"type":"result","status":"weird","is_error":true})),
      constant(~s({"type":"assistant","message":{"content":"not_a_list"}})),
      constant(~s({"type":"error","message":""})),
      constant("{broken json")
    ])
  end

  property "external plugin parsers never raise and always yield schema-valid results",
           %{tmp_dir: wt} do
    {:ok, brief} = Brief.new(task: "Property test", worktree: wt)

    check all(
            plugin <- member_of([ClaudeCode, Codex, Agy]),
            lines <- list_of(hostile_line_gen(), max_length: 12),
            exit_code <- member_of([0, 1, 2, 137, nil]),
            max_runs: 60
          ) do
      assert {:ok, res} =
               External.replay(plugin.id(), brief, lines, &plugin.parse_line/2,
                 exit_code: exit_code
               )

      assert {:ok, _validated} = Contracts.validate_plugin_result(res.contract)
    end
  end

  test "external plugin parsers never create atoms from arbitrary JSON keys or values", %{
    tmp_dir: wt
  } do
    {:ok, brief} = Brief.new(task: "Atom check", worktree: wt)

    for mod <- [ClaudeCode, Codex, Agy] do
      {:ok, _} = External.replay(mod.id(), brief, ["{}"], &mod.parse_line/2, exit_code: 0)
    end

    lines =
      for i <- 1..20 do
        u = "unseen_#{i}_#{System.unique_integer([:positive])}_#{:erlang.phash2(make_ref())}"
        ~s({"type":"#{u}","#{u}":"#{u}"})
      end

    before_atoms = :erlang.system_info(:atom_count)

    for mod <- [ClaudeCode, Codex, Agy] do
      assert {:ok, res} =
               External.replay(mod.id(), brief, lines, &mod.parse_line/2, exit_code: 0)

      assert {:ok, _} = Contracts.validate_plugin_result(res.contract)
    end

    assert :erlang.system_info(:atom_count) == before_atoms
  end

  property "External.parse_version/1 extracts any embedded semver triple accurately" do
    check all(
            maj <- integer(0..99),
            min <- integer(0..99),
            pat <- integer(0..99),
            prefix <- string(:alphanumeric, max_length: 10),
            suffix <- string(:alphanumeric, max_length: 10)
          ) do
      text = "#{prefix} #{maj}.#{min}.#{pat} #{suffix}"
      expected_str = "#{maj}.#{min}.#{pat}"
      assert {:ok, {^maj, ^min, ^pat}, ^expected_str} = External.parse_version(text)
    end
  end
end
