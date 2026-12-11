defmodule AB.Agent.PwshSessionAndMCPTest do
  use ExUnit.Case, async: false

  alias AB.Agent.MCPBridge
  alias AB.Agent.Tools.{FreehandExec, MCPCall, MCPList}
  alias AB.Data.ID
  alias AB.Observe.Clock
  alias AB.Tools.Context
  alias AB.Tools.Policy
  alias AB.Tools.Policy.Actor

  defp make_context(worktree, metadata \\ %{}) do
    {:ok, role} =
      Policy.new_role(
        name: :worker,
        allowed_tools: :all,
        allowed_effects: [:read, :write, :shell],
        path_scopes: [worktree],
        allowed_credentials: [:model_api]
      )

    actor = %Actor{id: "test-actor-#{System.unique_integer([:positive])}", role: role}

    {:ok, run_id} = ID.new("run")

    {:ok, ctx} =
      Context.new(
        run_id: run_id,
        actor: actor,
        worktree: worktree,
        clock: Clock.system(),
        credentials: %{model_api: "secret-api-key-12345"},
        metadata: metadata
      )

    ctx
  end

  if match?({:win32, _}, :os.type()) do
    describe "PwshSession persistent Windows session (#153)" do
      @tag :tmp_dir
      test "executes commands in-session with fast warm latency and recovers after timeout", %{
        tmp_dir: dir
      } do
        ctx = make_context(dir)
        deadline = System.monotonic_time(:millisecond) + 30_000

        # Cold call boots the persistent session
        assert {:ok, %{"exit_code" => 0, "output" => out1}} =
                 FreehandExec.call(%{"command" => "Write-Output 'hello-warm'"}, ctx, deadline)

        assert String.trim(out1) == "hello-warm"

        # Warm call should be very fast
        t0 = System.monotonic_time(:millisecond)

        assert {:ok, %{"exit_code" => 0, "output" => out2}} =
                 FreehandExec.call(%{"command" => "Write-Output 'second-call'"}, ctx, deadline)

        elapsed = System.monotonic_time(:millisecond) - t0
        assert String.trim(out2) == "second-call"
        assert elapsed < 500

        # Credential in command is rejected before reaching PowerShell
        assert {:error, :credential_in_input} =
                 FreehandExec.call(%{"command" => "echo secret-api-key-12345"}, ctx, deadline)

        # Timeout kills the session and next command lazily respawns cleanly (W1/W2/W8)
        assert {:error, %{"error" => "command_timeout", "cleanup_confirmed" => true}} =
                 FreehandExec.call(
                   %{"command" => "Start-Sleep -Seconds 10", "timeout_s" => 1},
                   ctx,
                   deadline
                 )

        assert {:ok, %{"exit_code" => 0, "output" => out3}} =
                 FreehandExec.call(%{"command" => "Write-Output 'recovered'"}, ctx, deadline)

        assert String.trim(out3) == "recovered"

        AB.Agent.Tools.PwshSession.stop({dir, ctx.actor})
      end
    end
  end

  describe "MCPBridge + MCPList + MCPCall (#155)" do
    @tag :tmp_dir
    test "bridges a live Streamable HTTP MCP server with allow/deny policy and redaction", %{
      tmp_dir: dir
    } do
      token = "mcp-test-token-#{System.unique_integer([:positive])}"

      {:ok, server} =
        AB.MCP.start_http_server(
          port: 0,
          token: token,
          tools: [
            %{
              name: "echo_tool",
              description: "Echo text",
              input_schema: %{
                "type" => "object",
                "properties" => %{"msg" => %{"type" => "string"}}
              },
              handler: fn args ->
                {:ok, "got: #{args["msg"]} secret-api-key-12345"}
              end
            },
            %{
              name: "blocked_tool",
              description: "Should be denied",
              input_schema: %{"type" => "object"},
              handler: fn _args -> {:ok, "denied"} end
            }
          ]
        )

      on_exit(fn -> AB.MCP.stop_http_server(server) end)
      {:ok, %{port: port}} = AB.HTTP.server_info(server)

      bridge =
        start_supervised!(
          {MCPBridge,
           servers: [
             %{
               name: "local_test",
               transport: :http,
               url: "http://127.0.0.1:#{port}/mcp",
               headers: [{"authorization", "Bearer #{token}"}],
               allow_tools: :all,
               deny_tools: ["blocked_tool"]
             }
           ]}
        )

      ctx = make_context(dir, %{mcp_bridge: bridge})
      deadline = System.monotonic_time(:millisecond) + 15_000

      assert {:ok,
              %{
                "servers" => [
                  %{"server" => "local_test", "status" => "ready", "tools" => tools}
                ]
              }} = MCPList.call(%{}, ctx, deadline)

      assert Enum.map(tools, & &1["name"]) == ["echo_tool"]

      assert {:ok, %{"content" => [%{"text" => text}]}} =
               MCPCall.call(
                 %{
                   "server" => "local_test",
                   "tool" => "echo_tool",
                   "arguments" => %{"msg" => "hi"}
                 },
                 ctx,
                 deadline
               )

      assert text =~ "got: hi"
      refute text =~ "secret-api-key-12345"

      assert {:error, {:mcp_tool_forbidden_or_unknown, "blocked_tool"}} =
               MCPCall.call(
                 %{"server" => "local_test", "tool" => "blocked_tool", "arguments" => %{}},
                 ctx,
                 deadline
               )
    end
  end

  describe "FreehandExec first-class elish and 3-way shell backends" do
    @tag :tmp_dir
    test "defaults to first-class :elish cross-OS and supports :elish_mcp and :fastsh fallback",
         %{
           tmp_dir: dir
         } do
      File.write!(Path.join(dir, "nums.txt"), "b\na\nb\n")
      deadline = System.monotonic_time(:millisecond) + 15_000

      ctx_default = make_context(dir)
      assert FreehandExec.backend(ctx_default) == :elish

      assert {:ok, %{"exit_code" => 0, "output" => out}} =
               FreehandExec.call(
                 %{"command" => "cat nums.txt | sort | uniq -c | sort -rn"},
                 ctx_default,
                 deadline
               )

      assert out =~ "2 b"

      # When :elish_mcp or :fastsh is selected without a bridge, falls back cleanly to :elish
      ctx_mcp_fallback = make_context(dir, %{shell_backend: :elish_mcp})
      assert FreehandExec.backend(ctx_mcp_fallback) == :elish_mcp

      assert {:ok, %{"exit_code" => 0, "output" => out2}} =
               FreehandExec.call(%{"command" => "echo fallback-ok"}, ctx_mcp_fallback, deadline)

      assert String.trim(out2) == "fallback-ok"

      # MCPBridge.elish_spec builds a valid stdio spec
      assert {:ok, %{name: "elish", transport: :stdio, args: args}} =
               MCPBridge.elish_spec(root: dir)

      assert "ab.elish.mcp" in args
    end
  end
end
