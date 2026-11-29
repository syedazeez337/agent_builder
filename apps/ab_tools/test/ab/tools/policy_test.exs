defmodule AB.Tools.PolicyTest do
  use ExUnit.Case, async: true

  alias AB.Data.ID
  alias AB.Platform.Path, as: ABPath
  alias AB.Tools.{Context, Policy, Registry}
  alias AB.Tools.Testing.ScriptedTool

  defmodule ScopedReadTool do
    use ScriptedTool,
      name: "scoped.read",
      effect_class: :read,
      path_fields: ["path"]
  end

  defmodule ShellTool do
    use ScriptedTool,
      name: "cmd.run",
      effect_class: :shell
  end

  defmodule NetworkTool do
    use ScriptedTool,
      name: "net.fetch",
      effect_class: :network
  end

  setup do
    reg = start_supervised!({Registry, max_tools: 16})
    :ok = Registry.register(reg, ScopedReadTool)
    :ok = Registry.register(reg, ShellTool)
    :ok = Registry.register(reg, NetworkTool)
    {:ok, read_entry} = Registry.fetch(reg, "scoped.read")
    {:ok, shell_entry} = Registry.fetch(reg, "cmd.run")
    {:ok, net_entry} = Registry.fetch(reg, "net.fetch")

    base = Path.join(System.tmp_dir!(), "ab_tools_policy_#{System.unique_integer([:positive])}")
    {:ok, scope_root} = ABPath.normalize(base)

    {:ok,
     read_entry: read_entry,
     shell_entry: shell_entry,
     net_entry: net_entry,
     scope_root: scope_root}
  end

  test "roles and contexts refuse forge_write and forge_merge credentials" do
    assert {:error, {:invalid_role, :privileged_credentials_forbidden}} =
             Policy.role(:worker, allowed_credentials: [:model_api, :forge_write])

    assert {:error, {:invalid_role, :privileged_credentials_forbidden}} =
             Policy.new_role(
               name: :build_worker,
               allowed_tools: :all,
               allowed_effects: [:read, :write],
               allowed_credentials: [:model_api, :forge_merge]
             )

    assert {:error, {:unknown_role, :dispatcher}} = Policy.role(:dispatcher)

    {:ok, worker_role} = Policy.role(:worker)
    {:ok, worker} = Policy.new_actor("worker-1", worker_role)
    run_id = ID.new!("run")

    assert {:error, {:invalid_context, :privileged_credentials_forbidden}} =
             Context.new(
               run_id: run_id,
               actor: worker,
               credentials: %{
                 model_api: "sk-test-model-secret-value-123456",
                 forge_write: "ghp_writetoken1234567890abcdef"
               }
             )

    assert {:error, {:invalid_context, :privileged_credentials_forbidden}} =
             Context.new(
               run_id: run_id,
               actor: worker,
               credentials: %{forge_merge: "ghp_mergetoken1234567890abcdef"}
             )

    {:ok, context} =
      Context.new(
        run_id: run_id,
        actor: worker,
        credentials: %{
          model_api: "sk-test-model-secret-value-123456",
          forge_read: "ghp_readtoken1234567890abcdef"
        }
      )

    assert Map.has_key?(context.credentials, :model_api)
    assert Map.has_key?(context.credentials, :forge_read)
    refute Map.has_key?(context.credentials, :forge_write)
    refute Map.has_key?(context.credentials, :forge_merge)

    # Inspecting context never reveals credential values.
    inspected = inspect(context)
    refute String.contains?(inspected, "sk-test-model-secret-value-123456")
    refute String.contains?(inspected, "ghp_readtoken1234567890abcdef")
    assert String.contains?(inspected, "[REDACTED]")
  end

  test "default worker preset does not grant shell; shell requires explicit opt-in", %{
    shell_entry: shell_entry
  } do
    {:ok, default_worker_role} = Policy.role(:worker)
    {:ok, worker} = Policy.new_actor("worker-1", default_worker_role)

    assert {:error, {:forbidden, {:effect_class, :shell}}} =
             Policy.authorize(worker, shell_entry, %{})

    {:ok, shell_worker_role} = Policy.role(:worker, allowed_effects: [:read, :write, :shell])
    {:ok, shell_worker} = Policy.new_actor("worker-2", shell_worker_role)
    assert :ok = Policy.authorize(shell_worker, shell_entry, %{})
  end

  test "denies disallowed effect classes and tool names", %{
    read_entry: read_entry,
    net_entry: net_entry,
    scope_root: scope_root
  } do
    {:ok, worker_role} =
      Policy.role(:worker, allowed_tools: ["scoped.read"], path_scopes: [scope_root])

    {:ok, worker} = Policy.new_actor("worker-1", worker_role)

    assert {:error, {:forbidden, {:effect_class, :network}}} =
             Policy.authorize(worker, net_entry, %{}, scope_root)

    {:ok, restricted_role} =
      Policy.role(:worker, allowed_tools: ["other.tool"], path_scopes: [scope_root])

    {:ok, restricted} = Policy.new_actor("worker-2", restricted_role)

    assert {:error, {:forbidden, {:tool, "scoped.read"}}} =
             Policy.authorize(restricted, read_entry, %{"path" => "lib/app.ex"}, scope_root)
  end

  test "resolves paths in scope and rejects missing, nil, or relative without worktree", %{
    read_entry: read_entry,
    scope_root: scope_root
  } do
    {:ok, worker_role} = Policy.role(:worker, path_scopes: [scope_root])
    {:ok, worker} = Policy.new_actor("worker-1", worker_role)

    {:ok, expected_rel} = ABPath.resolve_within(scope_root, "lib/app.ex")

    assert {:ok, %{"path" => ^expected_rel}} =
             Policy.authorize_input(worker, read_entry, %{"path" => "lib/app.ex"}, scope_root)

    inside_abs = Path.join(scope_root, "src/main.ex")
    {:ok, expected_abs} = ABPath.normalize(inside_abs)

    assert {:ok, %{"path" => ^expected_abs}} =
             Policy.authorize_input(worker, read_entry, %{"path" => inside_abs}, scope_root)

    assert {:error, {:forbidden, {:missing_path, "path"}}} =
             Policy.authorize_input(worker, read_entry, %{}, scope_root)

    assert {:error, {:forbidden, {:missing_path, "path"}}} =
             Policy.authorize_input(worker, read_entry, %{"path" => nil}, scope_root)

    assert {:error, {:forbidden, {:path_outside_scope, "path"}}} =
             Policy.authorize_input(worker, read_entry, %{"path" => "lib/app.ex"}, nil)

    assert {:error, {:forbidden, {:path_outside_scope, "path"}}} =
             Policy.authorize_input(worker, read_entry, %{"path" => "../escape.txt"}, scope_root)

    outside_abs = Path.join(Path.dirname(scope_root), "other_repo/secret.txt")

    assert {:error, {:forbidden, {:path_outside_scope, "path"}}} =
             Policy.authorize_input(worker, read_entry, %{"path" => outside_abs}, scope_root)

    {:ok, no_scope_role} = Policy.role(:worker, path_scopes: [])
    {:ok, no_scope_worker} = Policy.new_actor("worker-3", no_scope_role)

    assert {:error, {:forbidden, {:path_outside_scope, "path"}}} =
             Policy.authorize_input(
               no_scope_worker,
               read_entry,
               %{"path" => "lib/app.ex"},
               scope_root
             )
  end
end
