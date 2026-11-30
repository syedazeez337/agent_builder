defmodule AB.Tools.InvariantsPropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.Data.JSON
  alias AB.Tools.{Policy, Redact}

  @moduletag :tmp_dir

  property "Redact.redact/2 and journal_safe/3 never raise on improper lists or arbitrary terms" do
    check all(
            secret <- string(:alphanumeric, min_length: 8, max_length: 20),
            head <- string(:printable, max_length: 30),
            tail <- one_of([string(:printable, max_length: 30), integer(), atom(:alphanumeric)])
          ) do
      improper = [head <> secret | tail]
      redacted = Redact.redact(improper, [secret])
      assert is_list(redacted)
      refute inspect(redacted) |> String.contains?(secret)

      safe = Redact.journal_safe(%{"bad" => improper}, [secret])
      assert {:ok, encoded} = JSON.encode(safe)
      refute String.contains?(encoded, secret)
    end
  end

  property "Redact.journal_safe/3 handles large strings with secrets cleanly and stays bounded" do
    check all(
            prefix_len <- integer(0..400),
            secret <- string(:alphanumeric, min_length: 12, max_length: 24)
          ) do
      big = String.duplicate("a", prefix_len) <> secret <> String.duplicate("b", 50_000)
      safe = Redact.journal_safe(%{"out" => big}, [secret])
      assert {:ok, encoded} = JSON.encode(safe)
      refute String.contains?(encoded, secret)
      assert byte_size(encoded) <= 4_096
    end
  end

  property "Policy.new_role/1 rejects relative path_scopes and non-keyword option lists" do
    check all(rel <- string(:alphanumeric, min_length: 1, max_length: 16)) do
      assert {:error, {:invalid_role, {:invalid_path_scope, :not_absolute}}} =
               Policy.new_role(name: :worker, path_scopes: [rel])
    end

    check all(bad <- list_of(integer(), min_length: 1, max_length: 4)) do
      assert {:error, {:invalid_role, :expected_keyword_list}} = Policy.new_role(bad)
      assert {:error, {:invalid_role, :expected_keyword_list}} = Policy.role(:worker, bad)
    end
  end

  property "Policy.authorize_input/4 rejects absolute paths containing .. traversal", %{
    tmp_dir: root
  } do
    worktree = Path.join(root, "wt")
    File.mkdir_p!(worktree)
    {:ok, role} = Policy.role(:worker, path_scopes: [worktree])
    {:ok, actor} = Policy.new_actor("agent-1", role)

    entry = %AB.Tools.Tool.Entry{
      name: "read_file",
      module: __MODULE__,
      description: "test",
      effect_class: :read,
      path_fields: ["path"],
      input_schema: nil,
      raw_input_schema: %{},
      untrusted_output?: true
    }

    check all(leaf <- string(:alphanumeric, min_length: 1, max_length: 12)) do
      traversal = Path.join([worktree, "..", "wt", leaf])

      assert {:error, {:forbidden, {:path_outside_scope, "path"}}} =
               Policy.authorize_input(actor, entry, %{"path" => traversal}, worktree)
    end
  end
end
