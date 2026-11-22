defmodule AB.Platform.PathPropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.Platform
  alias AB.Platform.Path, as: PlatformPath

  property "normalization removes dot segments, preserves names and is idempotent" do
    root = File.cwd!()
    separators = if Platform.os_family() == :windows, do: ["/", "\\"], else: ["/"]

    check all(
            segments <- list_of(segment(), min_length: 1, max_length: 5),
            alternate <- member_of(separators)
          ) do
      expected = Path.join([root | segments])
      relative = Enum.map_join(segments, "/", &".#{alternate}discard/..#{alternate}#{&1}")
      assert {:ok, ^expected} = PlatformPath.normalize(relative, root)
      assert {:ok, ^expected} = PlatformPath.normalize(expected)
    end
  end

  property "arbitrary path bytes normalize idempotently or return a tagged error" do
    root = File.cwd!()

    check all(bytes <- binary(max_length: 64)) do
      case PlatformPath.normalize(bytes, root) do
        {:ok, normalized} ->
          assert Path.type(normalized) == :absolute
          assert {:ok, ^normalized} = PlatformPath.normalize(normalized)

        {:error, :invalid_path} ->
          :ok
      end
    end
  end

  property "invalid UTF-8 and embedded NUL are rejected within otherwise valid names" do
    root = File.cwd!()

    check all(
            left <- segment(),
            right <- segment(),
            invalid <- member_of([<<0>>, <<255>>, <<0xC0, 0xAF>>, <<0xED, 0xA0, 0x80>>])
          ) do
      malformed = left <> invalid <> right
      assert {:error, :invalid_path} = PlatformPath.normalize(malformed, root)
      assert {:error, :invalid_path} = PlatformPath.resolve_within(root, malformed)
    end
  end

  property "Windows reserved names reject varied case and extensions" do
    names =
      one_of([
        member_of(["CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$"]),
        map({member_of(["COM", "LPT"]), member_of(String.graphemes("0123456789¹²³"))}, fn
          {name, digit} -> name <> digit
        end)
      ])

    check all(name <- names, extension <- member_of(["", ".log", " .txt"])) do
      for variant <- [name, String.downcase(name)] do
        path = variant <> extension
        assert {:error, :invalid_path} = PlatformPath.validate_segment(path, :windows)

        if Platform.os_family() == :windows do
          assert {:error, :invalid_path} = PlatformPath.normalize(path)
        end
      end
    end
  end

  property "containment honors component boundaries and catches traversal that reenters" do
    base = File.cwd!()

    check all(
            parent <- segment(),
            children <- list_of(segment(), min_length: 1, max_length: 5)
          ) do
      root = Path.join(base, parent)
      child = Path.join([root | children])
      sibling = Path.join([root <> "-sibling" | children])
      relative = Enum.join(children, "/")

      assert {:ok, ^child} = PlatformPath.resolve_within(root, relative)
      assert {:ok, true} = PlatformPath.within?(root, child)
      assert {:ok, false} = PlatformPath.within?(root, sibling)

      assert {:error, :outside_root} =
               PlatformPath.resolve_within(root, "../#{parent}/#{relative}")
    end
  end

  property "case-insensitive comparison accepts case variants and respects an exact override" do
    root = File.cwd!()
    default_match? = not Platform.case_sensitive_paths?()

    check all(name <- segment()) do
      lower = Path.join(root, "a-" <> String.downcase(name))
      upper = Path.join(root, "A-" <> String.upcase(name))

      assert {:ok, ^default_match?} = PlatformPath.equal?(lower, upper)
      assert {:ok, true} = PlatformPath.equal?(upper, lower, case_sensitive: false)
      assert {:ok, false} = PlatformPath.equal?(upper, lower, case_sensitive: true)

      assert {:ok, true} =
               PlatformPath.within?(upper, Path.join(lower, "leaf"), case_sensitive: false)
    end
  end

  property "containment allows returning to the root and rejects an additional parent step" do
    root = File.cwd!()

    check all(
            segments <- list_of(segment(), max_length: 20),
            leaf <- segment()
          ) do
      walk = segments ++ List.duplicate("..", length(segments))
      expected = Path.join(root, leaf)

      assert {:ok, ^expected} =
               PlatformPath.resolve_within(root, Enum.join(walk ++ [leaf], "/"))

      assert {:error, :outside_root} =
               PlatformPath.resolve_within(root, Enum.join(walk ++ ["..", leaf], "/"))
    end
  end

  property "case-insensitive equality and containment are transitive" do
    root = File.cwd!()
    options = [case_sensitive: false]

    check all(
            name <- segment(),
            child <- segment(),
            leaf <- segment()
          ) do
      lower = Path.join(root, "a-" <> String.downcase(name))
      mixed = Path.join(root, "A-" <> name)
      upper = Path.join(root, "A-" <> String.upcase(name))

      assert {:ok, true} = PlatformPath.equal?(lower, lower, options)
      assert {:ok, true} = PlatformPath.equal?(lower, mixed, options)
      assert {:ok, true} = PlatformPath.equal?(mixed, lower, options)
      assert {:ok, true} = PlatformPath.equal?(mixed, upper, options)
      assert {:ok, true} = PlatformPath.equal?(lower, upper, options)

      assert {:ok, true} = PlatformPath.within?(lower, upper, options)
      assert {:ok, true} = PlatformPath.within?(upper, lower, options)

      parent = Path.join(mixed, String.upcase(child))
      nested = Path.join([upper, String.downcase(child), leaf])

      assert {:ok, true} = PlatformPath.within?(lower, parent, options)
      assert {:ok, true} = PlatformPath.within?(parent, nested, options)
      assert {:ok, true} = PlatformPath.within?(lower, nested, options)
      assert {:ok, false} = PlatformPath.within?(nested, lower, options)
    end
  end

  defp segment do
    ["a", "B", "9", "-", "_", "é", "中", "&", "(", ")", "%", "!", "$"]
    |> member_of()
    |> list_of(min_length: 1, max_length: 12)
    |> map(&("item-" <> Enum.join(&1) <> " end"))
  end
end
