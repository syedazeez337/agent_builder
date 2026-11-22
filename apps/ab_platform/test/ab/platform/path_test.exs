defmodule AB.Platform.PathTest do
  use ExUnit.Case, async: true

  alias AB.Platform
  alias AB.Platform.Path, as: PlatformPath

  test "reports the native OS and its default path comparison" do
    {family, sensitive?} =
      case :os.type() do
        {:win32, _} -> {:windows, false}
        {:unix, :darwin} -> {:macos, false}
        {:unix, :linux} -> {:linux, true}
        {:unix, _} -> {:other_unix, true}
      end

    assert Platform.os_family() == family
    assert Platform.case_sensitive_paths?() == sensitive?
  end

  @tag :tmp_dir
  test "normalization is idempotent and containment respects component boundaries", %{
    tmp_dir: root
  } do
    for directory <- ["plain", "with space", "é中", "x & (%NAME%!) ^ $ ' ;"],
        file <- ["note.txt", "résumé", "file & notes"] do
      ancestor = Path.join(root, directory)
      expected = Path.join(ancestor, file)
      assert {:ok, ^expected} = PlatformPath.normalize("./#{directory}/unused/../#{file}", root)
      assert {:ok, ^expected} = PlatformPath.normalize(expected)
      assert {:ok, true} = PlatformPath.within?(ancestor, expected)
      assert {:ok, true} = PlatformPath.within?(ancestor, ancestor)
      assert {:ok, false} = PlatformPath.within?(ancestor, ancestor <> "-other/" <> file)
      assert {:ok, false} = PlatformPath.within?(ancestor, ancestor <> "/../" <> file)
    end
  end

  @tag :tmp_dir
  test "comparison defaults to the host convention and supports case-sensitive volumes", %{
    tmp_dir: root
  } do
    parent = Path.join(root, "Éditions")
    other = Path.join(root, "éDITIONS")
    expected = not Platform.case_sensitive_paths?()

    assert {:ok, ^expected} = PlatformPath.equal?(parent, other)
    assert {:ok, ^expected} = PlatformPath.within?(parent, Path.join(other, "notes"))
    assert {:ok, false} = PlatformPath.equal?(parent, other, case_sensitive: true)
    assert {:ok, true} = PlatformPath.equal?(parent, other, case_sensitive: false)
  end

  test "case folding equates final and medial sigma" do
    root = File.cwd!()
    upper = Path.join(root, "ΟΣ")
    medial = Path.join(root, "οσ")
    final = Path.join(root, "ος")

    assert {:ok, true} = PlatformPath.equal?(upper, medial, case_sensitive: false)
    assert {:ok, true} = PlatformPath.equal?(upper, final, case_sensitive: false)
    assert {:ok, false} = PlatformPath.equal?(upper, medial, case_sensitive: true)

    assert {:ok, true} =
             PlatformPath.within?(upper, Path.join(medial, "file"), case_sensitive: false)
  end

  test "comparison rejects misspelled options" do
    assert {:error, :invalid_options} = PlatformPath.equal?("a", "a", case_senstive: true)
    assert {:error, :invalid_options} = PlatformPath.within?("a", "a/b", case_senstive: true)

    for opts <- [%{}, nil, [:case_sensitive], [{:case_sensitive, true} | :improper]] do
      assert {:error, :invalid_options} = PlatformPath.equal?("a", "a", opts)
    end

    assert {:error, :invalid_options} =
             PlatformPath.equal?("a", "a", case_sensitive: true, case_sensitive: false)
  end

  test "validates a single path name using the selected OS" do
    assert {:ok, "some space!.exe"} = PlatformPath.validate_segment("some space!.exe", :windows)
    assert {:error, :invalid_path} = PlatformPath.validate_segment("a\\b", :windows)
    assert {:error, :invalid_path} = PlatformPath.validate_segment("NUL.exe", :windows)
    assert {:ok, "NUL.exe"} = PlatformPath.validate_segment("NUL.exe", :linux)
    assert {:ok, "a\\b"} = PlatformPath.validate_segment("a\\b", :linux)

    for name <- ["a/b", ".", "..", "a\0b", <<255>>, nil] do
      assert {:error, :invalid_path} = PlatformPath.validate_segment(name, :linux)
    end
  end

  test "rejects malformed names and keeps a leading tilde literal" do
    for path <- ["", <<0>>, "bad\0name", <<255>>, nil] do
      assert {:error, :invalid_path} = PlatformPath.normalize(path)
    end

    assert {:ok, path} = PlatformPath.normalize("~/notes")
    assert String.ends_with?(path, "/~/notes")
  end

  if :os.type() == {:unix, :darwin} do
    test "macOS comparison treats decomposed and composed names as equivalent" do
      assert {:ok, true} = PlatformPath.equal?("/Résumé", "/re\u0301sume\u0301")

      assert {:ok, false} =
               PlatformPath.equal?("/Résumé", "/re\u0301sume\u0301", case_sensitive: true)
    end

    test "macOS normalizes Greek combining marks after folding" do
      assert {:ok, true} = PlatformPath.equal?("/\u0390", "/\u03AA\u0301")

      assert {:ok, true} =
               PlatformPath.within?("/\u0390", "/\u03AA\u0301/file", case_sensitive: false)

      assert {:ok, false} =
               PlatformPath.equal?("/\u0390", "/\u03AA\u0301", case_sensitive: true)
    end
  end

  @tag :tmp_dir
  test "relative resolution rejects absolute paths and traversal past the root", %{tmp_dir: root} do
    expected = Path.join(root, "result")
    assert {:ok, ^expected} = PlatformPath.resolve_within(root, "inside/../result")

    for path <- [
          "../child",
          "inside/../../child",
          "../#{Path.basename(root)}/child",
          Path.join(root, "child")
        ] do
      assert {:error, :outside_root} = PlatformPath.resolve_within(root, path)
    end

    nonexistent = Path.join(root, "absent")
    expected = Path.join(nonexistent, "child")
    assert {:ok, ^expected} = PlatformPath.resolve_within(nonexistent, "child")
  end

  if :os.type() |> elem(0) == :win32 do
    test "normalizes drive and UNC paths without leaving the share root" do
      assert {:ok, "c:/Folder/child"} = PlatformPath.normalize(~S(C:\Folder\unused/../child))
      assert {:ok, "//server/share/child"} = PlatformPath.normalize(~S(\\server\share\..\child))
      assert {:ok, false} = PlatformPath.within?("C:/work", "D:/work/file")
      assert {:ok, false} = PlatformPath.within?("//server/share", "//server/shared/file")
    end

    test "identifies drive and share roots without inspecting the filesystem" do
      assert PlatformPath.root?("c:/")
      assert PlatformPath.root?("//server/share")
      refute PlatformPath.root?("c:/file")
      refute PlatformPath.root?("//server/share/file")
    end

    test "UNC server and share names stay insensitive under a case-sensitive override" do
      options = [case_sensitive: true]
      assert {:ok, true} = PlatformPath.equal?("//SERVER/SHARE/a", "//server/share/a", options)
      assert {:ok, true} = PlatformPath.within?("//SERVER/SHARE/a", "//server/share/a/b", options)
      assert {:ok, false} = PlatformPath.equal?("//SERVER/SHARE/A", "//server/share/a", options)
      assert {:ok, false} = PlatformPath.equal?("//SERVER/SHARE/a", "//server/other/a", options)
    end

    test "rejects malformed UNC prefixes before splitting the path" do
      for prefix <- ["///", "\\\\\\", "/\\", "\\/"] do
        path = prefix <> "server/share/file"
        assert {:error, :invalid_path} = PlatformPath.normalize(path)
        assert {:error, :invalid_path} = PlatformPath.normalize("nested", path)
      end

      assert {:error, :invalid_path} = PlatformPath.normalize("/")
      assert {:ok, "//server/share/file"} = PlatformPath.normalize(~S(//server\share/file))
    end

    test "rejects Win32 aliases and ambiguous paths" do
      for path <- [
            "C:foo",
            "1:/foo",
            "?:/foo",
            "/foo",
            "//server",
            "//?/C:/foo",
            "//./C:/foo",
            "file:stream",
            "NUL.txt",
            "COM0",
            "lpt0.txt",
            "COM¹.log",
            "folder/.. /x",
            "folder./x",
            "folder /x",
            "bad?name"
          ] do
        assert {:error, :invalid_path} = PlatformPath.normalize(path)
      end
    end
  else
    test "keeps POSIX backslashes, colons and trailing dots literal" do
      assert {:ok, ~S(/workspace/a\b:c.)} = PlatformPath.normalize(~S(a\b:c.), "/workspace")
    end

    test "accepts extra leading POSIX slashes and identifies the normalized root" do
      assert {:ok, "/workspace"} = PlatformPath.normalize("///workspace")
      assert PlatformPath.root?("/")
      refute PlatformPath.root?("/workspace")
    end
  end
end
