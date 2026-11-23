defmodule AB.Data.HashTest do
  use ExUnit.Case, async: true

  alias AB.Data.Hash

  @moduletag :tmp_dir

  @empty_sha256 "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
  @abc_sha256 "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
  @nist_448_sha256 "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"

  describe "sha256/1 and sha256_stream/1" do
    test "matches standard NIST SHA-256 vectors" do
      assert Hash.sha256("") == @empty_sha256
      assert Hash.sha256("abc") == @abc_sha256

      assert Hash.sha256("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq") ==
               @nist_448_sha256
    end

    test "handles iodata and streams identically to flat binaries" do
      iodata = ["a", ["b"], ?c]
      assert Hash.sha256(iodata) == @abc_sha256
      assert Hash.sha256_stream(["a", "b", "c"]) == @abc_sha256
      assert byte_size(Hash.sha256_raw("abc")) == 32
    end
  end

  describe "sha256_file/1" do
    test "hashes empty, multi-chunk, binary CRLF, and Unicode-path files", %{tmp_dir: root} do
      empty_path = Path.join(root, "empty.bin")
      File.write!(empty_path, "")
      assert {:ok, @empty_sha256} = Hash.sha256_file(empty_path)

      large = :binary.copy(<<0, 1, ?\r, ?\n, 255, "abc">>, 25_000)
      unicode_dir = Path.join(root, "space dir café")
      File.mkdir_p!(unicode_dir)
      large_path = Path.join(unicode_dir, "payload 数据.bin")
      File.write!(large_path, large)

      assert {:ok, digest} = Hash.sha256_file(large_path)
      assert digest == Hash.sha256(large)
    end

    test "returns tagged errors for missing files and directories", %{tmp_dir: root} do
      assert {:error, :enoent} = Hash.sha256_file(Path.join(root, "does-not-exist"))
      assert {:error, :eisdir} = Hash.sha256_file(root)
    end
  end

  describe "sha256_json/1" do
    test "produces identical digests regardless of map key insertion order" do
      a = %{"b" => 2, "a" => %{"y" => true, "x" => nil}}
      b = %{"a" => %{"x" => nil, "y" => true}, "b" => 2}

      assert {:ok, d1} = Hash.sha256_json(a)
      assert {:ok, d2} = Hash.sha256_json(b)
      assert d1 == d2
      assert Hash.valid?(d1)
    end

    test "returns error for non-JSON-encodable values" do
      assert {:error, {:encode_error, _}} = Hash.sha256_json({:bad, :tuple})
    end
  end

  describe "parse/2, format/1, valid?/1, and verify/2" do
    test "parses bare and tagged lowercase digests and enforces case policy" do
      assert Hash.valid?(@abc_sha256)
      refute Hash.valid?(String.upcase(@abc_sha256))
      refute Hash.valid?("sha256:" <> @abc_sha256)
      refute Hash.valid?("short")
      refute Hash.valid?(123)

      assert {:ok, @abc_sha256} = Hash.parse(@abc_sha256)
      assert {:ok, @abc_sha256} = Hash.parse("sha256:" <> @abc_sha256)
      assert {:ok, "sha256:" <> @abc_sha256} = Hash.format(@abc_sha256)

      upper = String.upcase(@abc_sha256)
      assert {:error, :invalid_digest} = Hash.parse(upper)
      assert {:ok, @abc_sha256} = Hash.parse(upper, case: :any)
      assert {:ok, @abc_sha256} = Hash.parse("sha256:" <> upper, case: :any)

      assert {:error, :invalid_digest} = Hash.parse("md5:" <> @abc_sha256)
      assert {:error, :invalid_digest} = Hash.parse("g" <> String.slice(@abc_sha256, 1..63))
      assert {:error, :invalid_digest} = Hash.parse(nil)
    end

    test "verifies data and files in constant time", %{tmp_dir: root} do
      assert :ok = Hash.verify("abc", @abc_sha256)
      assert :ok = Hash.verify("abc", "sha256:" <> @abc_sha256)
      assert {:error, :mismatch} = Hash.verify("abd", @abc_sha256)
      assert {:error, :invalid_digest} = Hash.verify("abc", "not-a-digest")

      path = Path.join(root, "check.txt")
      File.write!(path, "abc")
      assert :ok = Hash.verify_file(path, @abc_sha256)
      assert {:error, :mismatch} = Hash.verify_file(path, @empty_sha256)
      assert {:error, :enoent} = Hash.verify_file(Path.join(root, "missing"), @abc_sha256)
    end
  end
end
