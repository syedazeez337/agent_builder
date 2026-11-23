defmodule AB.Data.FieldTest do
  use ExUnit.Case, async: true

  alias AB.Data.Field

  describe "fetch/2 and presence predicates" do
    test "distinguishes missing, explicit null, false, empty string, and values" do
      map = %{"null_key" => nil, "false_key" => false, "empty_key" => "", "num_key" => 0}

      assert Field.fetch(map, "absent") == :missing
      assert Field.fetch(map, "null_key") == :null
      assert Field.fetch(map, "false_key") == {:value, false}
      assert Field.fetch(map, "empty_key") == {:value, ""}
      assert Field.fetch(map, "num_key") == {:value, 0}

      assert Field.presence(map, "absent") == :missing
      assert Field.presence(map, "null_key") == :null
      assert Field.presence(map, "false_key") == :value

      assert Field.missing?(map, "absent")
      refute Field.present?(map, "absent")
      refute Field.null?(map, "absent")
      refute Field.has_value?(map, "absent")

      refute Field.missing?(map, "null_key")
      assert Field.present?(map, "null_key")
      assert Field.null?(map, "null_key")
      refute Field.has_value?(map, "null_key")

      refute Field.missing?(map, "false_key")
      assert Field.present?(map, "false_key")
      refute Field.null?(map, "false_key")
      assert Field.has_value?(map, "false_key")
    end
  end

  describe "fetch_in/2" do
    test "navigates nested maps and distinguishes missing, null, and non-map parent" do
      doc = %{
        "a" => %{
          "b" => nil,
          "c" => "ok",
          "scalar" => 42
        }
      }

      assert Field.fetch_in(doc, []) == {:value, doc}
      assert Field.fetch_in(doc, ["a", "c"]) == {:value, "ok"}
      assert Field.fetch_in(doc, ["a", "b"]) == :null
      assert Field.fetch_in(doc, ["a", "missing"]) == :missing
      assert Field.fetch_in(doc, ["missing", "x"]) == :missing
      assert Field.fetch_in(doc, ["a", "b", "deep"]) == {:error, {:not_a_map, ["a", "b"]}}
      assert Field.fetch_in(doc, ["a", "scalar", "x"]) == {:error, {:not_a_map, ["a", "scalar"]}}
    end
  end

  describe "put/3, from_map/2, and to_map/1" do
    test "round-trips explicit states between maps and JSON boundaries" do
      original = %{"present" => "v", "explicit_null" => nil}
      states = Field.from_map(original, ["present", "explicit_null", "omitted"])

      assert states == %{
               "present" => {:value, "v"},
               "explicit_null" => :null,
               "omitted" => :missing
             }

      rebuilt = Field.to_map(states)
      assert rebuilt == original
      refute Map.has_key?(rebuilt, "omitted")
      assert Map.fetch(rebuilt, "explicit_null") == {:ok, nil}
    end

    test "put/3 deletes key on :missing, sets nil on :null, and rejects {:value, nil}" do
      base = %{"a" => 1, "b" => 2}

      assert Field.put(base, "a", :missing) == %{"b" => 2}
      assert Field.put(base, "a", :null) == %{"a" => nil, "b" => 2}
      assert Field.put(base, "c", {:value, 3}) == %{"a" => 1, "b" => 2, "c" => 3}

      assert_raise ArgumentError, ~r/use :null/, fn ->
        Field.put(base, "a", {:value, nil})
      end
    end
  end

  describe "require_present/2, require_non_null/2, and optional/4" do
    test "require_present allows explicit null but rejects missing" do
      assert Field.require_present(%{"k" => nil}, "k") == {:ok, nil}
      assert Field.require_present(%{"k" => 5}, "k") == {:ok, 5}
      assert Field.require_present(%{}, "k") == {:error, {:missing_field, "k"}}
    end

    test "require_non_null distinguishes missing from null" do
      assert Field.require_non_null(%{"k" => 5}, "k") == {:ok, 5}
      assert Field.require_non_null(%{}, "k") == {:error, {:missing_field, "k"}}
      assert Field.require_non_null(%{"k" => nil}, "k") == {:error, {:null_field, "k"}}
    end

    test "optional uses default only when missing, rejecting null unless allow_null is true" do
      assert Field.optional(%{}, "timeout", 30) == {:ok, 30}
      assert Field.optional(%{"timeout" => 10}, "timeout", 30) == {:ok, 10}

      assert Field.optional(%{"timeout" => nil}, "timeout", 30) ==
               {:error, {:null_field, "timeout"}}

      assert Field.optional(%{"timeout" => nil}, "timeout", 30, allow_null: true) == {:ok, nil}
    end
  end

  describe "merge_patch/2 (RFC 7396)" do
    test "omitted keys stay, null deletes keys, and nested objects merge" do
      target = %{
        "title" => "Hello",
        "author" => %{"given" => "Ada", "family" => "Lovelace"},
        "tags" => ["a", "b"],
        "obsolete" => true
      }

      patch = %{
        "author" => %{"family" => nil},
        "tags" => ["c"],
        "obsolete" => nil,
        "added" => 1
      }

      assert Field.merge_patch(target, patch) == %{
               "title" => "Hello",
               "author" => %{"given" => "Ada"},
               "tags" => ["c"],
               "added" => 1
             }
    end

    test "non-object patch replaces target directly" do
      assert Field.merge_patch(%{"a" => 1}, nil) == nil
      assert Field.merge_patch(%{"a" => 1}, [1, 2]) == [1, 2]
      assert Field.merge_patch("scalar", %{"a" => 1, "b" => nil}) == %{"a" => 1}
    end
  end
end
