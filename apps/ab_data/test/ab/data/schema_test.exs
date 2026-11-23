defmodule AB.Data.SchemaTest do
  use ExUnit.Case, async: true

  alias AB.Data.JSON
  alias AB.Data.Schema
  alias AB.Data.Schema.Compiled
  alias AB.Data.Schema.Error

  defmodule TrapSchema do
    def json_schema do
      send(self(), :trap_schema_called)
      %{"type" => "string"}
    end
  end

  defmodule TrapCast do
    def __jsv__(_action, builder) do
      send(self(), :trap_cast_called)
      {:nocast, builder}
    end
  end

  describe "compile/2, dialect, meta-schema, and data-only security policy" do
    test "accepts Draft 2020-12 dialect URIs and rejects unsupported dialects including nested" do
      assert Schema.dialect() == "https://json-schema.org/draft/2020-12/schema"

      assert {:ok, %Compiled{dialect: "https://json-schema.org/draft/2020-12/schema"}} =
               Schema.compile(%{"$schema" => "https://json-schema.org/draft/2020-12/schema"})

      assert {:ok, %Compiled{}} =
               Schema.compile(%{"$schema" => "http://json-schema.org/draft/2020-12/schema"})

      assert {:error, {:unsupported_dialect, "http://json-schema.org/draft-04/schema#"}} =
               Schema.compile(%{"$schema" => "http://json-schema.org/draft-04/schema#"})

      nested_draft7 = %{
        "$defs" => %{
          "old" => %{
            "$id" => "https://schemas.local/old.json",
            "$schema" => "http://json-schema.org/draft-07/schema",
            "type" => "string"
          }
        }
      }

      assert {:error, {:unsupported_dialect, "http://json-schema.org/draft-07/schema"}} =
               Schema.compile(nested_draft7)
    end

    test "rejects invalid Draft 2020-12 meta-schema documents and unused broken $defs" do
      assert {:error, {:invalid_schema, _}} = Schema.compile(%{"maxLength" => -1})
      assert {:error, {:invalid_schema, _}} = Schema.compile(%{"required" => ["a", "a"]})
      assert {:error, {:invalid_schema, _}} = Schema.compile(%{"multipleOf" => 0})
      assert {:error, {:invalid_schema, _}} = Schema.compile(%{"pattern" => "[unclosed"})
      assert {:error, {:invalid_schema, _}} = Schema.compile(%{"$ref" => "#/$defs/missing"})

      unused_broken_def = %{
        "$defs" => %{
          "unused" => %{"$ref" => "#/$defs/does_not_exist"}
        },
        "type" => "object"
      }

      assert {:error, {:invalid_schema, _}} = Schema.compile(unused_broken_def)

      nested_unused_broken = %{
        "properties" => %{"a" => %{"$defs" => %{"x" => %{"$ref" => "#/nope"}}}}
      }

      assert {:error, {:invalid_schema, _}} = Schema.compile(nested_unused_broken)

      embedded_resource = fn def_x ->
        %{
          "$defs" => %{
            "r" => %{
              "$id" => "https://schemas.local/r.json",
              "$defs" => %{"x" => def_x, "y" => %{"$ref" => "#/$defs/x"}}
            }
          }
        }
      end

      assert {:ok, %Compiled{}} = Schema.compile(embedded_resource.(%{"type" => "string"}))

      assert {:error, {:invalid_schema, _}} =
               Schema.compile(embedded_resource.(%{"$ref" => "#/$defs/missing"}))

      # Legacy `definitions` entries are also eagerly compiled and meta-checked.
      assert {:error, {:invalid_schema, _}} =
               Schema.compile(%{"definitions" => %{"unused" => %{"$ref" => "#/missing"}}})

      assert {:error, {:invalid_schema, _}} =
               Schema.compile(%{"definitions" => %{"unused" => %{"minLength" => -1}}})

      # Pointer-targeted extension objects must also pass Draft 2020-12 meta-schema.
      assert {:error, {:invalid_schema, _}} =
               Schema.compile(%{"extension" => %{"minLength" => -1}, "$ref" => "#/extension"})

      ext_registry = %{
        "https://schemas.local/ext.json" => %{"extension" => %{"minLength" => -1}}
      }

      assert {:error, {:invalid_schema, _}} =
               Schema.compile(
                 %{"$ref" => "https://schemas.local/ext.json#/extension"},
                 registry: ext_registry
               )
    end

    test "eagerly checks definitions and pointer targets with URI escape characters" do
      assert {:ok, %Compiled{}} =
               Schema.compile(%{"$defs" => %{"percent%name" => %{"type" => "string"}}})

      assert {:error, {:invalid_schema, diagnostic}} =
               Schema.compile(%{
                 "$ref" => "#/%7E1",
                 "~1" => %{"minLength" => -1},
                 "/" => %{"minLength" => 1}
               })

      assert diagnostic =~ "violates Draft 2020-12"
    end

    test "checks extension schemas reached by pointer aliases, anchors, and embedded IDs" do
      root_uri = "https://schemas.local/root.json"
      resource_uri = "https://schemas.local/hidden.json"

      references = [
        {%{"extension" => [%{"type" => "string"}]}, "#/extension/00"},
        {%{"extension" => [%{"type" => "string"}]}, "#/extension/+0"},
        {%{"extension" => %{"nested" => [%{"$anchor" => "target", "type" => "string"}]}},
         "#target"},
        {%{"default" => %{"$dynamicAnchor" => "target", "type" => "string"}}, "#target"},
        {%{"extension" => %{"$id" => "hidden.json", "type" => "string"}}, resource_uri}
      ]

      for {document, ref} <- references do
        root = Map.merge(document, %{"$id" => root_uri, "$ref" => ref})
        assert {:ok, compiled} = Schema.compile(root)
        assert :ok = Schema.validate(compiled, "valid")
        assert {:error, [_ | _]} = Schema.validate(compiled, 1)
      end

      for ref <- ["#/extension/00", "#/extension/+0", "#target", resource_uri] do
        schema = %{"$anchor" => "target", "minLength" => -1}

        extension =
          case ref do
            "#/extension/" <> _ -> [schema]
            "#target" -> schema
            ^resource_uri -> Map.put(schema, "$id", "hidden.json")
          end

        root = %{"$id" => root_uri, "extension" => extension, "$ref" => ref}
        assert {:error, {:invalid_schema, diagnostic}} = Schema.compile(root)
        assert diagnostic =~ "violates Draft 2020-12"

        add_vocabulary = &Map.put(&1, "$vocabulary", %{"https://example.com/v" => true})

        restricted =
          if is_list(extension),
            do: Enum.map(extension, add_vocabulary),
            else: add_vocabulary.(extension)

        assert {:error, {:disallowed_keyword, "$vocabulary"}} =
                 Schema.compile(%{root | "extension" => restricted})
      end

      assert {:error, {:invalid_schema, _}} =
               Schema.compile(%{"const" => %{"$anchor" => "ignored"}, "$ref" => "#ignored"})

      assert {:error, {:invalid_schema, diagnostic}} =
               Schema.compile(%{
                 "$dynamicRef" => "#target",
                 "extension" => %{"$dynamicAnchor" => "target", "minLength" => -1}
               })

      assert diagnostic =~ "violates Draft 2020-12"
    end

    test "meta-checks legacy schema dependencies and eagerly builds nested registry definitions" do
      assert {:error, {:invalid_schema, diagnostic}} =
               Schema.compile(%{"dependencies" => %{"a" => %{"minLength" => -1}}})

      assert diagnostic =~ "violates Draft 2020-12"

      assert {:ok, %Compiled{}} =
               Schema.compile(%{"dependencies" => %{"a" => %{"required" => ["b"]}, "c" => ["d"]}})

      bundle = "https://schemas.local/bundle.json"

      registry = %{
        bundle => %{
          "$id" => bundle,
          "properties" => %{
            "sub" => %{
              "$id" => "https://schemas.local/sub.json",
              "$defs" => %{"item" => %{"type" => "string"}}
            }
          }
        }
      }

      root = %{"type" => "string"}
      assert {:ok, %Compiled{}} = Schema.compile(root, registry: registry)

      broken =
        put_in(registry, [bundle, "properties", "sub", "$defs", "item"], %{"$ref" => "#/missing"})

      assert {:error, {:invalid_schema, _}} = Schema.compile(root, registry: broken)
    end

    test "counts extension references and follows aliases to the same graph node" do
      schema = %{
        "$id" => "https://schemas.local/root.json",
        "$ref" => "#a",
        "extension" => [
          %{"$anchor" => "a", "$ref" => "#/extension/+01"},
          %{
            "$id" => "embedded.json",
            "$ref" => "#c",
            "nested" => %{"$anchor" => "c", "type" => "string"}
          }
        ]
      }

      assert {:error, {:max_refs_exceeded, 2}} = Schema.compile(schema, max_refs: 2)
      assert {:error, {:max_ref_depth_exceeded, 2}} = Schema.compile(schema, max_ref_depth: 2)
      assert {:ok, compiled} = Schema.compile(schema, max_ref_depth: 3, max_refs: 3)
      assert :ok = Schema.validate(compiled, "valid")
      assert {:error, [_ | _]} = Schema.validate(compiled, 1)
    end

    test "compiles a 30-level reference diamond within the isolated deadline" do
      defs =
        for level <- 0..30, name <- ["a", "b"], into: %{} do
          definition =
            if level == 30 do
              %{"type" => "integer"}
            else
              %{
                "anyOf" => for(next <- ["a", "b"], do: %{"$ref" => "#/$defs/#{next}#{level + 1}"})
              }
            end

          {"#{name}#{level}", definition}
        end

      schema = %{"$defs" => defs, "$ref" => "#/$defs/a0"}
      assert {:ok, %Compiled{}} = Schema.compile_isolated(schema, timeout: 500, max_ref_depth: 31)

      assert {:error, {:max_ref_depth_exceeded, 30}} =
               Schema.compile_isolated(schema, timeout: 500, max_ref_depth: 30)
    end

    test "bounds recursive reference groups while allowing recursive schemas" do
      schema = %{
        "$ref" => "#/$defs/a",
        "$defs" => %{
          "a" => %{
            "properties" => %{"next" => %{"$ref" => "#/$defs/b"}},
            "$ref" => "#/$defs/leaf"
          },
          "b" => %{"properties" => %{"next" => %{"$ref" => "#/$defs/a"}}},
          "leaf" => %{"type" => "object"}
        }
      }

      assert {:error, {:max_ref_depth_exceeded, 3}} = Schema.compile(schema, max_ref_depth: 3)
      assert {:ok, compiled} = Schema.compile(schema, max_ref_depth: 4)
      assert :ok = Schema.validate(compiled, %{"next" => %{"next" => %{}}})
    end

    test "rejects cast specs a $ref can reach outside schema keywords" do
      cast_mod = Atom.to_string(TrapCast)

      via_unknown = %{"foo" => %{"x-jsv-cast" => [[cast_mod, "boom"]]}, "$ref" => "#/foo"}
      assert {:error, {:disallowed_keyword, "x-jsv-cast"}} = Schema.compile(via_unknown)

      via_const = %{"const" => %{"jsv-cast" => [cast_mod, "boom"]}, "$ref" => "#/const"}
      assert {:error, {:disallowed_keyword, "jsv-cast"}} = Schema.compile(via_const)

      via_registry = %{
        "$ref" => "https://schemas.local/c.json#/examples/0",
        "type" => "string"
      }

      registry = %{
        "https://schemas.local/c.json" => %{"examples" => [%{"x-jsv-cast" => cast_mod}]}
      }

      assert {:error, {:disallowed_keyword, "x-jsv-cast"}} =
               Schema.compile(via_registry, registry: registry)

      refute_received :trap_cast_called
    end

    test "blocks BEAM module refs, cast keywords, custom vocabularies, and remote URLs" do
      mod_uri = "jsv:module:#{Atom.to_string(TrapSchema)}"
      assert {:error, {:disallowed_uri, ^mod_uri}} = Schema.compile(%{"$ref" => mod_uri})
      refute_received :trap_schema_called

      cast_mod = Atom.to_string(TrapCast)

      assert {:error, {:disallowed_keyword, "x-jsv-cast"}} =
               Schema.compile(%{"type" => "string", "x-jsv-cast" => [[cast_mod, "boom"]]})

      assert {:error, {:disallowed_keyword, "jsv-cast"}} =
               Schema.compile(%{"type" => "string", "jsv-cast" => [cast_mod, "boom"]})

      nested_cast = %{
        "type" => "object",
        "properties" => %{
          "field" => %{"type" => "string", "x-jsv-cast" => [[cast_mod, "boom"]]}
        }
      }

      assert {:error, {:disallowed_keyword, "x-jsv-cast"}} = Schema.compile(nested_cast)
      refute_received :trap_cast_called

      assert {:error, {:disallowed_keyword, "$vocabulary"}} =
               Schema.compile(%{"$vocabulary" => %{"https://example.com/v" => true}})

      assert {:error, {:invalid_schema, msg}} =
               Schema.compile(%{"$ref" => "https://remote.example/unregistered.json"})

      assert msg =~ "unresolved"
      refute_received :trap_schema_called

      # A user data property literally named "x-jsv-cast" is still valid JSON data.
      assert {:ok, compiled} =
               Schema.compile(%{
                 "type" => "object",
                 "properties" => %{"x-jsv-cast" => %{"type" => "string"}}
               })

      assert :ok = Schema.validate(compiled, %{"x-jsv-cast" => "literal value"})
    end

    test "rejects malformed inputs, bad options, and bounds build diagnostics" do
      assert {:error, {:invalid_schema, _}} = Schema.compile("not-a-schema")
      assert {:error, {:invalid_schema, _}} = Schema.compile(%{type: "string"})
      assert {:error, {:invalid_schema, _}} = Schema.compile(~D[2026-11-22])
      assert {:error, {:invalid_option, :formats}} = Schema.compile(%{}, formats: :nope)
      assert {:error, {:invalid_option, :registry}} = Schema.compile(%{}, registry: :nope)

      secret_marker = "SECRET_REGISTRY_MARKER_99999"

      registry = %{
        "https://schemas.local/secret.json" => %{
          "description" => secret_marker,
          "type" => "string"
        }
      }

      assert {:error, {:invalid_schema, diag}} =
               Schema.compile(%{"$ref" => "#/$defs/missing"}, registry: registry)

      assert byte_size(diag) <= 256
      refute diag =~ secret_marker

      # Multi-byte UTF-8 URIs stay within the 256-byte cap and remain valid UTF-8.
      long_utf8_ref = "https://remote.example/" <> String.duplicate("é", 200)

      assert {:error, {:invalid_schema, utf8_diag}} =
               Schema.compile(%{"$ref" => long_utf8_ref})

      assert byte_size(utf8_diag) <= 256
      assert String.valid?(utf8_diag)

      # Query tokens and userinfo in unresolved URIs are stripped from diagnostics.
      secret_uri = "https://alice:TOPSECRET_PASS@remote.example/s.json?token=TOPSECRET_TOKEN#frag"

      assert {:error, {:invalid_schema, uri_diag}} =
               Schema.compile(%{"$ref" => secret_uri})

      assert byte_size(uri_diag) <= 256
      refute uri_diag =~ "TOPSECRET_TOKEN"
      refute uri_diag =~ "TOPSECRET_PASS"

      assert_raise ArgumentError, ~r/invalid JSON Schema/, fn ->
        Schema.compile!(%{type: "string"})
      end
    end
  end

  describe "Draft 2020-12 contract semantics, exact numbers, and strict patterns" do
    test "handles boolean schemas and distinguishes missing keys from explicit null" do
      assert :ok = Schema.validate(Schema.compile!(true), %{"any" => nil})
      assert {:error, [%Error{} | _]} = Schema.validate(Schema.compile!(false), "anything")

      schema =
        Schema.compile!(%{
          "type" => "object",
          "required" => ["name", "note"],
          "properties" => %{
            "name" => %{"type" => "string"},
            "note" => %{"type" => ["string", "null"]}
          }
        })

      assert :ok = Schema.validate(schema, %{"name" => "a", "note" => nil})
      assert Schema.valid?(schema, %{"name" => "a", "note" => nil})
      refute Schema.valid?(schema, %{"name" => "a"})

      assert {:error, missing_errors} = Schema.validate(schema, %{"name" => "a"})
      assert Enum.any?(missing_errors, &(&1.instance_path == ""))

      assert {:error, null_errors} = Schema.validate(schema, %{"name" => nil, "note" => nil})
      assert Enum.any?(null_errors, &(&1.instance_path == "/name"))
    end

    test "uses exact decimal and integer arithmetic for multipleOf" do
      tenth = Schema.compile!(%{"type" => "number", "multipleOf" => 0.1})
      assert :ok = Schema.validate(tenth, 0.3)
      assert :ok = Schema.validate(tenth, -0.3)
      assert :ok = Schema.validate(tenth, 0.0)
      assert {:error, [_ | _]} = Schema.validate(tenth, 0.35)

      big_int = Schema.compile!(%{"type" => "integer", "multipleOf" => 3})
      assert :ok = Schema.validate(big_int, 9_007_199_254_740_993)
      assert {:error, [_ | _]} = Schema.validate(big_int, 9_007_199_254_740_994)

      huge_step = Schema.compile!(%{"type" => "number", "multipleOf" => 1.0e-308})
      assert :ok = Schema.validate(huge_step, 1.0e308)
    end

    test "enforces Draft 2020-12 mathematical equality for uniqueItems" do
      unique = Schema.compile!(%{"uniqueItems" => true})

      assert {:error, [%Error{keyword: "uniqueItems"}]} = Schema.validate(unique, [1, 1.0])
      assert {:error, [%Error{keyword: "uniqueItems"}]} = Schema.validate(unique, [0, -0.0])

      assert {:error, [%Error{keyword: "uniqueItems"}]} =
               Schema.validate(unique, [%{"n" => 1}, %{"n" => 1.0}])

      assert {:error, [%Error{keyword: "uniqueItems"}]} =
               Schema.validate(unique, [[1, 2.0], [1.0, 2]])

      assert {:error, [%Error{keyword: "uniqueItems"}]} =
               Schema.validate(unique, [1_000_000_000_000_000_000_000, 1.0e21])

      assert :ok = Schema.validate(unique, [1, true, "1", nil, false, 0])
      assert :ok = Schema.validate(unique, [%{"n" => 1}, %{"n" => 2}])
      assert :ok = Schema.validate(unique, [9_007_199_254_740_992, 9_007_199_254_740_993])
    end

    test "enforces max_ref_depth across named $anchor chains" do
      anchor_chain = %{
        "$ref" => "#a",
        "$defs" => %{
          "a" => %{"$anchor" => "a", "$ref" => "#b"},
          "b" => %{"$anchor" => "b", "$ref" => "#c"},
          "c" => %{"$anchor" => "c", "type" => "string"}
        }
      }

      assert {:error, {:max_ref_depth_exceeded, 1}} =
               Schema.compile(anchor_chain, max_ref_depth: 1)

      assert {:ok, compiled} = Schema.compile(anchor_chain, max_ref_depth: 3)
      assert :ok = Schema.validate(compiled, "hello")
    end

    test "enforces ECMA-262 strict end-of-input $ matching without trailing newline bypass" do
      pat = Schema.compile!(%{"type" => "string", "pattern" => "^[a-z]+$"})
      assert :ok = Schema.validate(pat, "abc")
      assert {:error, [_ | _]} = Schema.validate(pat, "abc\n")

      pat_props =
        Schema.compile!(%{
          "type" => "object",
          "patternProperties" => %{"^key$" => %{"type" => "integer"}},
          "additionalProperties" => false
        })

      assert :ok = Schema.validate(pat_props, %{"key" => 1})
      assert {:error, [_ | _]} = Schema.validate(pat_props, %{"key\n" => 1})
    end

    test "enforces unevaluatedProperties across $ref, allOf, and not" do
      schema =
        Schema.compile!(%{
          "$defs" => %{
            "base" => %{"properties" => %{"id" => %{"type" => "string"}}}
          },
          "$ref" => "#/$defs/base",
          "allOf" => [
            %{"properties" => %{"kind" => %{"type" => "string"}}}
          ],
          "not" => %{
            "required" => ["secret"],
            "properties" => %{"secret" => %{"const" => "trap"}}
          },
          "unevaluatedProperties" => false
        })

      assert :ok = Schema.validate(schema, %{"id" => "1", "kind" => "job"})

      assert {:error, errors} =
               Schema.validate(schema, %{"id" => "1", "kind" => "job", "secret" => "ok"})

      assert errors != []
    end

    test "supports prefixItems, unevaluatedItems, minContains, and bound format policy" do
      tuple_schema =
        Schema.compile!(%{
          "type" => "array",
          "prefixItems" => [%{"type" => "string"}, %{"type" => "integer"}],
          "unevaluatedItems" => false
        })

      assert :ok = Schema.validate(tuple_schema, ["ok", 1])
      assert {:error, [_ | _]} = Schema.validate(tuple_schema, ["ok", 1, "extra"])

      contains_schema =
        Schema.compile!(%{
          "type" => "array",
          "contains" => %{"type" => "integer"},
          "minContains" => 2,
          "maxContains" => 2
        })

      assert :ok = Schema.validate(contains_schema, ["a", 1, 2])
      assert {:error, [_ | _]} = Schema.validate(contains_schema, ["a", 1])
      assert {:error, [_ | _]} = Schema.validate(contains_schema, [1, 2, 3])

      fmt_strict = Schema.compile!(%{"type" => "string", "format" => "date"}, formats: true)
      fmt_relaxed = Schema.compile!(%{"type" => "string", "format" => "date"}, formats: false)

      assert :ok = Schema.validate(fmt_strict, "2026-11-22")
      assert {:error, [_ | _]} = Schema.validate(fmt_strict, "not-a-date")
      assert :ok = Schema.validate(fmt_relaxed, "not-a-date")

      # Validation-time :formats override does not recompile the handle.
      assert {:error, [%Error{keyword: "schema"}]} =
               Schema.validate(fmt_strict, "not-a-date", formats: false)
    end

    test "resolves offline :registry $ref, $anchor, and $dynamicRef and retains resource URI" do
      external = %{
        "$id" => "https://schemas.local/common.json",
        "$defs" => %{
          "non_empty" => %{
            "$anchor" => "nonEmpty",
            "type" => "string",
            "minLength" => 1
          }
        }
      }

      root = %{
        "$ref" => "https://schemas.local/common.json#nonEmpty",
        "maxLength" => 5
      }

      registry = %{"https://schemas.local/common.json" => external}
      compiled = Schema.compile!(root, registry: registry)

      assert :ok = Schema.validate(compiled, "hello")
      assert {:error, empty_errors} = Schema.validate(compiled, "")

      assert Enum.any?(empty_errors, fn err ->
               String.starts_with?(err.schema_path, "https://schemas.local/common.json")
             end)

      assert {:error, [_ | _]} = Schema.validate(compiled, "toolong")

      # $dynamicRef / $dynamicAnchor overriding in outer schema resource.
      tree_base = %{
        "$id" => "https://schemas.local/tree.json",
        "$dynamicAnchor" => "node",
        "type" => "object",
        "properties" => %{
          "data" => true,
          "children" => %{
            "type" => "array",
            "items" => %{"$dynamicRef" => "#node"}
          }
        }
      }

      strict_tree = %{
        "$id" => "https://schemas.local/strict-tree.json",
        "$dynamicAnchor" => "node",
        "$ref" => "https://schemas.local/tree.json",
        "unevaluatedProperties" => false
      }

      tree_compiled =
        Schema.compile!(strict_tree, registry: %{"https://schemas.local/tree.json" => tree_base})

      assert :ok = Schema.validate(tree_compiled, %{"data" => 1, "children" => [%{"data" => 2}]})

      assert {:error, [_ | _]} =
               Schema.validate(tree_compiled, %{
                 "data" => 1,
                 "children" => [%{"data" => 2, "extra" => true}]
               })
    end

    test "reports resolved schemaLocation in schema_path and evaluation_path in details" do
      schema =
        Schema.compile!(%{
          "$defs" => %{
            "base" => %{
              "type" => "object",
              "properties" => %{"count" => %{"type" => "integer"}}
            }
          },
          "$ref" => "#/$defs/base"
        })

      assert {:error, errors} = Schema.validate(schema, %{"count" => "not-int"})
      assert Enum.any?(errors, &(&1.schema_path =~ "/$defs/base"))
      assert Enum.any?(errors, &(&1.instance_path == "/count"))
      assert Enum.any?(errors, &is_binary(&1.details["evaluation_path"]))
    end

    test "rejects invalid UTF-8 and non-JSON terms passed directly to validate/3" do
      pat = Schema.compile!(%{"type" => "string", "pattern" => "^[a-z]+$"})

      assert {:error, [%Error{keyword: "json", instance_path: ""}]} =
               Schema.validate(pat, <<0xFF, 0xFE>>)

      obj = Schema.compile!(%{"type" => "object"})

      assert {:error, [%Error{keyword: "json", instance_path: "/pid"}]} =
               Schema.validate(obj, %{"pid" => self()})
    end

    test "maps JSV errors into JSON-encodable %AB.Data.Schema.Error{} structs" do
      schema = %{
        "type" => "object",
        "properties" => %{
          "items" => %{
            "type" => "array",
            "items" => %{"type" => "integer"}
          }
        }
      }

      assert {:error, errors} = Schema.validate(Schema.compile!(schema), %{"items" => [1, "bad"]})
      assert [%Error{} | _] = errors
      assert Enum.any?(errors, &(&1.instance_path == "/items/1"))

      for err <- errors do
        assert is_binary(err.instance_path)
        assert is_binary(err.schema_path)
        assert is_binary(err.keyword) and byte_size(err.keyword) > 0
        assert is_binary(err.message) and byte_size(err.message) > 0
        assert is_map(err.details)
      end

      formatted = Schema.format_errors(errors)
      assert Enum.all?(formatted, &is_map/1)
      assert {:ok, encoded} = JSON.encode(errors)
      assert {:ok, decoded} = JSON.decode(encoded)
      assert length(decoded) == length(errors)
    end

    test "supports compile_isolated/2 and validate_isolated/3 under AB.Data.TaskSupervisor" do
      assert {:ok, compiled} = Schema.compile_isolated(%{"type" => "integer", "minimum" => 1})
      assert :ok = Schema.validate_isolated(compiled, 42)
      assert {:error, [%Error{} | _]} = Schema.validate_isolated(compiled, 0)
    end
  end
end
