defmodule AB.Data.JSONTest do
  use ExUnit.Case, async: true

  alias AB.Data.Hash
  alias AB.Data.JSON

  describe "decode/2" do
    test "decodes valid JSON values and maps null to nil" do
      raw = ~s({"name":"alice","active":true,"score":42,"empty":null,"tags":["a",1.5]})

      assert {:ok, decoded} = JSON.decode(raw)

      assert decoded == %{
               "name" => "alice",
               "active" => true,
               "score" => 42,
               "empty" => nil,
               "tags" => ["a", 1.5]
             }
    end

    test "distinguishes missing keys from explicit null keys after decode" do
      assert {:ok, with_null} = JSON.decode(~s({"reason":null}))
      assert {:ok, without_key} = JSON.decode(~s({}))

      assert Map.has_key?(with_null, "reason")
      assert with_null["reason"] == nil
      refute Map.has_key?(without_key, "reason")
    end

    test "handles Unicode, escaped control characters, and CRLF whitespace" do
      raw = "{\r\n  \"text\": \"caf\\u00e9 \\u2603\",\r\n  \"lines\": \"a\\r\\nb\\nc\"\r\n}\r\n"

      assert {:ok, %{"text" => "café \u2603", "lines" => "a\r\nb\nc"}} = JSON.decode(raw)
    end

    test "rejects malformed JSON, truncated payloads, trailing bytes, and bad UTF-8" do
      assert {:error, {:unexpected_end, _}} = JSON.decode("")
      assert {:error, {:unexpected_end, _}} = JSON.decode(~s({"a":))
      assert {:error, {:invalid_byte, _, _}} = JSON.decode("{bad}")
      assert {:error, {:invalid_byte, _, _}} = JSON.decode(~s({"a":1}{"b":2}))
      assert {:error, {:invalid_byte, _, _}} = JSON.decode(<<0xFF, 0xFE>>)
      assert {:error, {:unexpected_end, _}} = JSON.decode(~s("\\uD800"))
      assert {:error, {:unexpected_sequence, _, _}} = JSON.decode(~s("\\uDC51"))
    end

    test "rejects float underflow, float overflow, and 311-digit integers" do
      # OTP's :json reports a fraction-less literal with ".0" inserted.
      assert {:error, {:number_underflow, "1.0e-400"}} = JSON.decode("1e-400")
      assert {:error, {:number_underflow, "-1.5e-400"}} = JSON.decode("-1.5e-400")
      assert {:error, {:number_overflow, "1.0e400"}} = JSON.decode("1e400")
      assert {:error, {:number_underflow, "1.0e-400"}} = JSON.decode(~s({"a":[1,1e-400]}))
      assert {:error, {:number_overflow, "2.5e400"}} = JSON.decode(~s({"a":2.5e400}))

      assert {:error, {:number_underflow, "1.0e-400"}} =
               JSON.decode(~s({"a":1e-400}), reject_duplicate_keys: false)

      assert {:ok, +0.0} = JSON.decode("0e-400")
      assert {:ok, -0.0} = JSON.decode("-0.0")
      assert {:ok, 5.0e-324} = JSON.decode("5e-324")
      assert {:error, {:integer_too_large, _}} = JSON.decode(String.duplicate("9", 311))
    end

    test "rejects non-binary input with tagged tuple" do
      assert {:error, {:invalid_input, :expected_binary}} = JSON.decode(nil)
      assert {:error, {:invalid_input, :expected_binary}} = JSON.decode(%{})
      assert {:error, {:invalid_input, :expected_binary}} = JSON.decode(123)
    end

    test "enforces default and explicit max_bytes limits" do
      assert JSON.default_max_bytes() == 10 * 1024 * 1024
      assert {:ok, %{"a" => 1}} = JSON.decode(~s({"a":1}), max_bytes: 7)
      assert {:error, {:payload_too_large, 7, 6}} = JSON.decode(~s({"a":1}), max_bytes: 6)
      assert {:ok, %{"a" => 1}} = JSON.decode(~s({"a":1}), max_bytes: :infinity)
      assert {:error, {:invalid_option, :max_bytes}} = JSON.decode("{}", max_bytes: 0)
    end

    test "enforces max_depth and max_nodes limits during parsing" do
      deep_70 = String.duplicate("[", 70) <> String.duplicate("]", 70)
      assert {:error, {:max_depth_exceeded, 64}} = JSON.decode(deep_70)
      assert {:ok, _decoded} = JSON.decode(deep_70, max_depth: 70)

      deep_64 = String.duplicate("[", 64) <> String.duplicate("]", 64)
      assert {:ok, _decoded} = JSON.decode(deep_64)

      deep_65 = String.duplicate("[", 65) <> String.duplicate("]", 65)
      assert {:error, {:max_depth_exceeded, 64}} = JSON.decode(deep_65)

      assert {:error, {:max_nodes_exceeded, 5}} = JSON.decode("[1,2,3,4,5]", max_nodes: 5)
      assert {:ok, [1, 2, 3, 4]} = JSON.decode("[1,2,3,4]", max_nodes: 5)

      # Large flat array well under 10 MiB fails during parsing at default max_nodes.
      many_zeros = "[" <> String.duplicate("0,", 100_005) <> "0]"
      assert byte_size(many_zeros) < JSON.default_max_bytes()
      assert {:error, {:max_nodes_exceeded, 100_000}} = JSON.decode(many_zeros)

      assert {:error, {:invalid_option, :max_depth}} = JSON.decode("{}", max_depth: 0)
      assert {:error, {:invalid_option, :max_nodes}} = JSON.decode("{}", max_nodes: 0)
    end

    test "rejects duplicate and escaped-equivalent object members by default" do
      assert {:error, {:duplicate_key, "a"}} = JSON.decode(~s({"a":1,"a":2}))
      assert {:error, {:duplicate_key, "a"}} = JSON.decode(~s({"a":1,"\\u0061":2}))
      assert {:error, {:duplicate_key, "k"}} = JSON.decode(~s({"outer":{"k":null,"k":1}}))

      assert {:ok, %{"a" => 1, "b" => %{"a" => 2}}} = JSON.decode(~s({"a":1,"b":{"a":2}}))

      assert {:ok, %{"a" => _}} =
               JSON.decode(~s({"a":1,"a":2}), reject_duplicate_keys: false)
    end

    test "rejects trailing garbage and malformed JSON under strict member checking" do
      assert {:error, {:invalid_byte, 7, ?{}} = JSON.decode(~s({"a":1}{"b":2}))
      assert {:error, {:invalid_byte, 7, 0xC2}} = JSON.decode("{\"a\":1}\u00A0")
      assert {:error, {:unexpected_end, _}} = JSON.decode(~s({"a":))
      assert {:ok, %{"a" => 1}} = JSON.decode(" {\"a\": 1} \r\n\t ")
    end
  end

  describe "decode!/2 and decode_object/2" do
    test "decode!/2 returns value or raises ArgumentError" do
      assert JSON.decode!(~s([1,2])) == [1, 2]

      assert_raise ArgumentError, ~r/JSON decode failed/, fn ->
        JSON.decode!("{invalid")
      end
    end

    test "decode_object/2 requires top-level object" do
      assert {:ok, %{"k" => "v"}} = JSON.decode_object(~s({"k":"v"}))
      assert {:error, {:expected_object, [1, 2]}} = JSON.decode_object("[1,2]")
      assert {:error, {:expected_object, nil}} = JSON.decode_object("null")
      assert {:error, {:invalid_byte, _, _}} = JSON.decode_object("{nope}")
    end
  end

  describe "encode/2, encode_to_iodata/2, and RFC 8785 canonical encoding" do
    test "round-trips standard JSON structures" do
      input = %{
        "str" => "hello\r\nworld",
        "int" => -42,
        "float" => 3.25,
        "bool" => false,
        "null" => nil,
        "list" => [1, nil, %{"nested" => true}]
      }

      assert {:ok, encoded} = JSON.encode(input)
      assert {:ok, ^input} = JSON.decode(encoded)
    end

    test "canonical encoding produces deterministic sorted keys across nested maps and lists" do
      map_a = %{"z" => 1, "a" => %{"d" => 4, "b" => 2}, "m" => [%{"y" => 9, "x" => 8}]}
      map_b = %{"m" => [%{"x" => 8, "y" => 9}], "a" => %{"b" => 2, "d" => 4}, "z" => 1}

      assert {:ok, canon_a} = JSON.encode_canonical(map_a)
      assert {:ok, canon_b} = JSON.encode_canonical(map_b)
      assert canon_a == canon_b
      assert canon_a == ~s({"a":{"b":2,"d":4},"m":[{"x":8,"y":9}],"z":1})
    end

    test "canonical encoding sorts keys by UTF-16 code units per RFC 8785" do
      # U+E000 (UTF-16 0xE000) sorts after U+1F600 (surrogate pair 0xD83D 0xDE00),
      # which is the reverse of raw UTF-8 byte order.
      input = %{"\uE000" => 1, "\u{1F600}" => 2}
      assert {:ok, encoded} = JSON.encode_canonical(input)
      assert encoded == ~s({"\u{1F600}":2,"\uE000":1})
    end

    test "canonical encoding matches RFC 8785 section 3.2.2.3 number vectors" do
      assert {:ok, "0"} = JSON.encode_canonical(0)
      assert {:ok, "0"} = JSON.encode_canonical(0.0)
      assert {:ok, "0"} = JSON.encode_canonical(-0.0)
      assert {:ok, "1"} = JSON.encode_canonical(1)
      assert {:ok, "1"} = JSON.encode_canonical(1.0)
      assert {:ok, "0.000001"} = JSON.encode_canonical(1.0e-6)
      assert {:ok, "1e-7"} = JSON.encode_canonical(1.0e-7)
      assert {:ok, "100000000000000000000"} = JSON.encode_canonical(1.0e20)
      assert {:ok, "1e+21"} = JSON.encode_canonical(1.0e21)
      assert {:ok, "1e+21"} = JSON.encode_canonical(1_000_000_000_000_000_000_000)
      assert {:ok, "1e+30"} = JSON.encode_canonical(1.0e30)
      assert {:ok, "333333333.3333333"} = JSON.encode_canonical(333_333_333.33333329)
      assert {:ok, "0.002"} = JSON.encode_canonical(2.0e-3)
      assert {:ok, "1e-27"} = JSON.encode_canonical(1.0e-27)
      assert {:ok, "9007199254740993"} = JSON.encode_canonical(9_007_199_254_740_993)

      assert Hash.sha256_json(%{"n" => 1}) == Hash.sha256_json(%{"n" => 1.0})
      assert Hash.sha256_json(%{"z" => 0}) == Hash.sha256_json(%{"z" => -0.0})

      assert Hash.sha256_json(%{"n" => 1_000_000_000_000_000_000_000}) ==
               Hash.sha256_json(%{"n" => 1.0e21})
    end

    test "rejects integers over 310 digits in standard and canonical encode" do
      too_large = Integer.pow(10, 310)
      assert {:error, {:encode_error, _}} = JSON.encode(too_large)
      assert {:error, {:encode_error, _}} = JSON.encode(-too_large)
      assert {:error, {:encode_error, _}} = JSON.encode_canonical(too_large)
      assert {:error, {:encode_error, _}} = JSON.encode_canonical(-too_large)

      max_ok = Integer.pow(10, 310) - 1
      assert {:ok, encoded} = JSON.encode(max_ok)
      assert {:ok, ^max_ok} = JSON.decode(encoded)
    end

    test "canonical encoding escapes strings per RFC 8785 section 3.2.2.2" do
      input = %{"k\u001f" => "/\u2028\u007f\u001f\"\\é\b\f\n\r\t\u0000"}

      assert {:ok, ~s({"k\\u001f":"/\u2028\u007f\\u001f\\"\\\\é\\b\\f\\n\\r\\t\\u0000"})} =
               JSON.encode_canonical(input)

      assert {:ok, ^input} = input |> JSON.encode_canonical!() |> JSON.decode()
    end

    test "canonical encoding handles empty maps and Date structs" do
      assert {:ok, "{}"} = JSON.encode_canonical(%{})
      assert {:ok, ~s({"d":"2026-11-22"})} = JSON.encode_canonical(%{"d" => ~D[2026-11-22]})
    end

    test "rejects colliding atom and string keys in both standard and canonical encode" do
      assert {:error, {:encode_error, msg1}} = JSON.encode(%{:a => 1, "a" => 2})
      assert msg1 =~ "duplicate JSON object key"

      assert {:error, {:encode_error, msg2}} = JSON.encode_canonical(%{:a => 1, "a" => 2})
      assert msg2 =~ "duplicate JSON object key"
    end

    test "returns tagged error tuple for unsupported types and invalid UTF-8" do
      assert {:error, {:encode_error, _}} = JSON.encode({:tuple, 1})
      assert {:error, {:encode_error, _}} = JSON.encode(self())
      assert {:error, {:encode_error, _}} = JSON.encode(<<0xFF, 0xFE>>)
      assert {:error, {:encode_error, _}} = JSON.encode_canonical(%{<<0xFF>> => 1})
    end

    test "encode!/2 and encode_canonical!/1 raise ArgumentError on invalid terms" do
      assert JSON.encode!(%{"a" => 1}) == ~s({"a":1})
      assert JSON.encode_canonical!(%{"b" => 2, "a" => 1}) == ~s({"a":1,"b":2})

      assert_raise ArgumentError, ~r/JSON encode failed/, fn ->
        JSON.encode!({:not, :json})
      end
    end
  end

  describe "validate_value/2" do
    test "accepts strict JSON terms and rejects non-JSON BEAM terms and depth/node bombs" do
      assert :ok = JSON.validate_value(%{"a" => [1, 2.5, true, false, nil, "ok"]})

      assert {:error, {:unsupported_type, "/pid", :pid}} =
               JSON.validate_value(%{"pid" => self()})

      assert {:error, {:unsupported_type, "/ref", :reference}} =
               JSON.validate_value(%{"ref" => make_ref()})

      assert {:error, {:unsupported_type, "/fun", :function}} =
               JSON.validate_value(%{"fun" => fn -> :ok end})

      assert {:error, {:unsupported_type, "/tup", :tuple}} =
               JSON.validate_value(%{"tup" => {1, 2}})

      assert {:error, {:unsupported_type, "/struct", :struct}} =
               JSON.validate_value(%{"struct" => ~D[2026-11-22]})

      assert {:error, {:unsupported_type, "/atom", :atom}} =
               JSON.validate_value(%{"atom" => :not_bool})

      assert {:error, {:invalid_key, ""}} = JSON.validate_value(%{atom_key: 1})
      assert {:error, {:invalid_utf8, "/bad"}} = JSON.validate_value(%{"bad" => <<0xFF, 0xFE>>})
      assert {:error, {:improper_list, "/list"}} = JSON.validate_value(%{"list" => [1 | 2]})

      deep = Enum.reduce(1..10, 0, fn _i, acc -> %{"n" => acc} end)
      assert {:error, {:max_depth_exceeded, _, 4}} = JSON.validate_value(deep, max_depth: 4)

      assert {:error, {:max_nodes_exceeded, 5}} =
               JSON.validate_value([1, 2, 3, 4, 5], max_nodes: 5)
    end
  end
end
