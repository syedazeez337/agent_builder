defmodule AB.Data.ContractsTest do
  use ExUnit.Case, async: true

  alias AB.Data.Contracts
  alias AB.Data.Hash
  alias AB.Data.ID
  alias AB.Data.JSON
  alias AB.Data.Schema
  alias AB.Data.Schema.Compiled
  alias AB.Data.Schema.Error

  @valid_sha256 Hash.sha256("sample artifact")
  @valid_git_sha String.duplicate("a", 40)

  describe "tool definitions, tool calls, and tool arguments" do
    test "compile_tool_definition/1 retains reusable compiled input and output schemas" do
      def_payload = %{
        "name" => "file.read",
        "description" => "Reads a file range.",
        "read_only" => true,
        "input_schema" => %{
          "type" => "object",
          "required" => ["path"],
          "additionalProperties" => false,
          "properties" => %{
            "path" => %{"type" => "string", "minLength" => 1},
            "max_lines" => %{"type" => ["integer", "null"], "minimum" => 1}
          }
        },
        "output_schema" => %{"type" => "object", "required" => ["content"]}
      }

      assert {:ok,
              %{
                definition: ^def_payload,
                input_schema: %Compiled{} = in_schema,
                output_schema: %Compiled{}
              }} = Contracts.compile_tool_definition(def_payload)

      assert {:ok, %{"path" => "lib/app.ex"}} =
               Contracts.validate_tool_arguments(in_schema, %{"path" => "lib/app.ex"})

      bad_embedded =
        put_in(def_payload, ["input_schema", "properties", "path", "pattern"], "[bad")

      assert {:error, {:invalid_tool_schema, "input_schema", {:invalid_schema, _}}} =
               Contracts.compile_tool_definition(bad_embedded)

      # Rejects trailing newline in tool name.
      assert {:error, [_ | _]} =
               Contracts.compile_tool_definition(Map.put(def_payload, "name", "file.read\n"))
    end

    test "validates tool call envelope and tool arguments from JSON and maps" do
      call = %{
        "id" => ID.new!("tool"),
        "tool" => "file.read",
        "arguments" => %{"path" => "lib/app.ex", "max_lines" => nil},
        "actor_id" => "worker-1",
        "intent_id" => nil
      }

      assert {:ok, ^call} = Contracts.validate_tool_call(call)
      assert {:ok, ^call} = Contracts.validate_tool_call(JSON.encode!(call))

      assert {:error, [_ | _]} =
               Contracts.validate_tool_call(Map.put(call, "tool", "file.read\n"))

      arg_schema =
        Schema.compile!(%{
          "type" => "object",
          "required" => ["path"],
          "additionalProperties" => false,
          "properties" => %{
            "path" => %{"type" => "string", "minLength" => 1},
            "max_lines" => %{"type" => ["integer", "null"], "minimum" => 1}
          }
        })

      assert {:ok, %{"path" => "lib/app.ex", "max_lines" => nil}} =
               Contracts.validate_tool_arguments(arg_schema, call["arguments"])

      assert {:error, [%Error{} | _]} = Contracts.validate_tool_arguments(arg_schema, %{})

      assert {:error, null_errors} =
               Contracts.validate_tool_arguments(arg_schema, ~s({"path":null}))

      assert Enum.any?(null_errors, &(&1.instance_path == "/path"))

      assert {:error, {:duplicate_key, "path"}} =
               Contracts.validate_tool_arguments(arg_schema, ~s({"path":"a","path":"b"}))
    end

    test "honors raised depth and node limits for JSON and map tool arguments" do
      schema = Schema.compile!(%{"type" => "object"})
      deep = Enum.reduce(1..70, %{}, fn _index, nested -> %{"next" => nested} end)
      wide = %{"items" => List.duplicate(0, JSON.default_max_nodes())}

      for {payload, opts} <- [{deep, [max_depth: 100]}, {wide, [max_nodes: 110_000]}],
          input <- [payload, JSON.encode!(payload)] do
        assert {:error, _reason} = Contracts.validate_tool_arguments(schema, input)
        assert {:ok, ^payload} = Contracts.validate_tool_arguments(schema, input, opts)
      end
    end
  end

  describe "map-form JSON boundary enforcement" do
    test "rejects PIDs, refs, tuples, functions, structs, and invalid UTF-8 in map inputs" do
      bad_plugin_pid = %{
        "schema_version" => 1,
        "plugin" => "native",
        "status" => "unknown",
        "metadata" => %{"owner" => self()}
      }

      assert {:error, {:invalid_input, {:unsupported_type, "/metadata/owner", :pid}}} =
               Contracts.validate_plugin_result(bad_plugin_pid)

      bad_plugin_utf8 = %{
        "schema_version" => 1,
        "plugin" => <<0xFF, 0xFE>>,
        "status" => "unknown"
      }

      assert {:error, {:invalid_input, {:invalid_utf8, "/plugin"}}} =
               Contracts.validate_plugin_result(bad_plugin_utf8)

      bad_report = Map.put(valid_report(), "metadata", %{"ref" => make_ref()})

      assert {:error, {:invalid_input, {:unsupported_type, "/metadata/ref", :reference}}} =
               Contracts.validate_report(bad_report)

      bad_tool_def = %{
        "name" => "file.read",
        "description" => "Reads.",
        "input_schema" => %{"type" => "object"},
        "metadata" => %{"fn" => fn -> :ok end}
      }

      assert {:error, {:invalid_input, {:unsupported_type, "/metadata/fn", :function}}} =
               Contracts.compile_tool_definition(bad_tool_def)

      bad_args = %{"path" => "ok", "bad" => {:tuple, 1}}
      arg_schema = Schema.compile!(%{"type" => "object"})

      assert {:error, {:invalid_input, {:unsupported_type, "/bad", :tuple}}} =
               Contracts.validate_tool_arguments(arg_schema, bad_args)

      deep_json = ~s({"a":) <> String.duplicate("[", 70) <> String.duplicate("]", 70) <> "}"

      assert {:error, {:max_depth_exceeded, 64}} =
               Contracts.validate_tool_arguments(arg_schema, deep_json)

      assert {:error, {:max_depth_exceeded, 64}} = Contracts.validate_report(deep_json)
    end
  end

  describe "worker report contract" do
    test "validates a complete report with artifacts, checks, and findings" do
      report = valid_report()
      assert {:ok, ^report} = Contracts.validate_report(report)
      assert {:ok, ^report} = Contracts.validate_report(JSON.encode!(report))
    end

    test "rejects unknown keys, bad timestamps, bad digests, newlines, and missing keys" do
      assert {:error, extra_errors} =
               Contracts.validate_report(Map.put(valid_report(), "extra", true))

      assert Enum.any?(extra_errors, &(&1.instance_path in ["", "/extra"]))

      assert {:error, ts_errors} =
               Contracts.validate_report(Map.put(valid_report(), "created_at", "yesterday"))

      assert Enum.any?(ts_errors, &(&1.instance_path == "/created_at"))

      bad_artifact = put_in(valid_report(), ["artifacts", Access.at(0), "digest"], "not-sha")
      assert {:error, digest_errors} = Contracts.validate_report(bad_artifact)
      assert Enum.any?(digest_errors, &(&1.instance_path == "/artifacts/0/digest"))

      nl_sha = Map.put(valid_report(), "head_sha", @valid_git_sha <> "\n")
      assert {:error, [_ | _]} = Contracts.validate_report(nl_sha)

      nl_digest =
        put_in(
          valid_report(),
          ["artifacts", Access.at(0), "digest"],
          "sha256:" <> @valid_sha256 <> "\n"
        )

      assert {:error, [_ | _]} = Contracts.validate_report(nl_digest)

      assert {:error, [%Error{} | _]} =
               Contracts.validate_report(Map.delete(valid_report(), "summary"))

      assert {:error, {:invalid_input, :expected_object_or_json}} =
               Contracts.validate_report(123)
    end
  end

  describe "plugin result contract" do
    test "validates all five plugin statuses and enforces conditional report/error rules" do
      completed = %{
        "schema_version" => 1,
        "plugin" => "native",
        "plugin_version" => "0.1.0",
        "status" => "completed",
        "session_id" => nil,
        "exit_code" => 0,
        "report" => valid_report(),
        "usage" => %{"input_tokens" => 1200, "output_tokens" => 350, "duration_ms" => 4100},
        "events_blob" => "sha256:" <> @valid_sha256
      }

      assert {:ok, ^completed} = Contracts.validate_plugin_result(completed)

      failed = %{
        "schema_version" => 1,
        "plugin" => "codex",
        "status" => "failed",
        "exit_code" => 1,
        "report" => nil,
        "error" => %{"code" => "timeout", "message" => "worker timed out", "retryable" => true}
      }

      assert {:ok, ^failed} = Contracts.validate_plugin_result(failed)

      for status <- ["blocked", "cancelled", "unknown"] do
        result = %{"schema_version" => 1, "plugin" => "claude", "status" => status}
        assert {:ok, ^result} = Contracts.validate_plugin_result(result)
      end

      assert {:error, [%Error{} | _]} =
               Contracts.validate_plugin_result(%{
                 "schema_version" => 1,
                 "plugin" => "native",
                 "status" => "completed"
               })

      assert {:error, null_report_errors} =
               Contracts.validate_plugin_result(%{
                 "schema_version" => 1,
                 "plugin" => "native",
                 "status" => "completed",
                 "report" => nil
               })

      assert Enum.any?(null_report_errors, &(&1.instance_path == "/report"))

      assert {:error, [%Error{} | _]} =
               Contracts.validate_plugin_result(%{
                 "schema_version" => 1,
                 "plugin" => "native",
                 "status" => "failed"
               })

      # Missing status must not trigger the completed/failed conditional branches.
      assert {:error, missing_status_errors} =
               Contracts.validate_plugin_result(%{"schema_version" => 1, "plugin" => "native"})

      assert Enum.all?(missing_status_errors, &(&1.instance_path == ""))

      refute Enum.any?(missing_status_errors, fn err ->
               err.message =~ "report" or err.message =~ "error"
             end)
    end

    test "returns :unknown_contract for unrecognized contract names" do
      assert {:error, :unknown_contract} = Contracts.schema(:nope)
      assert {:error, :unknown_contract} = Contracts.compiled(:nope)
    end
  end

  defp valid_report do
    %{
      "schema_version" => 1,
      "id" => ID.new!("rep"),
      "status" => "completed",
      "summary" => "Implemented rung 3 data layer.",
      "created_at" => "2026-11-22T22:07:00Z",
      "issue_id" => "4",
      "run_id" => nil,
      "head_sha" => @valid_git_sha,
      "artifacts" => [
        %{
          "name" => "test-output.log",
          "digest" => "sha256:" <> @valid_sha256,
          "size" => 15,
          "media_type" => "text/plain"
        }
      ],
      "checks" => [
        %{
          "command" => ["mix", "check"],
          "exit_code" => 0,
          "passed" => true,
          "output_blob" => nil
        }
      ],
      "findings" => [
        %{
          "severity" => "info",
          "message" => "All checks passed.",
          "must_fix" => false,
          "path" => "apps/ab_data/lib/ab/data.ex",
          "line" => 1
        }
      ],
      "error" => nil
    }
  end
end
