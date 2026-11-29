defmodule AB.Forge.PaginationTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.Forge.Pagination

  @base_url "https://api.github.com"

  describe "parse_link_header/1" do
    test "parses standard GitHub Link header with next and last" do
      header =
        ~s(<https://api.github.com/repos/o/r/issues/1/comments?page=2>; rel="next", ) <>
          ~s(<https://api.github.com/repos/o/r/issues/1/comments?page=5>; rel="last")

      assert Pagination.parse_link_header(header) == [
               {"https://api.github.com/repos/o/r/issues/1/comments?page=2", ["next"]},
               {"https://api.github.com/repos/o/r/issues/1/comments?page=5", ["last"]}
             ]
    end

    test "handles unquoted rel, multiple rels, and commas inside quoted parameters" do
      header =
        ~s(<https://api.github.com/items?page=2>; title="a, b"; rel=next, ) <>
          ~s(<https://api.github.com/items?page=1>; rel="prev first")

      assert Pagination.parse_link_header(header) == [
               {"https://api.github.com/items?page=2", ["next"]},
               {"https://api.github.com/items?page=1", ["prev", "first"]}
             ]
    end

    test "ignores malformed entries" do
      raw = ~s(garbage, <>, <https://api.github.com/p2>; rel="next")
      assert Pagination.parse_link_header(raw) == [{"https://api.github.com/p2", ["next"]}]
    end
  end

  describe "next_url/3" do
    test "returns {:ok, url} for same-origin next link" do
      headers = %{
        "link" => [
          ~s(<https://api.github.com/repos/o/r/issues/1/comments?page=2>; rel="next")
        ]
      }

      assert Pagination.next_url(headers, @base_url) ==
               {:ok, "https://api.github.com/repos/o/r/issues/1/comments?page=2"}
    end

    test "resolves query-relative next links against the current request URL" do
      current_url = "https://api.github.com/repos/o/r/issues/1/comments?per_page=100"
      headers = %{"link" => [~s(<?page=2>; rel="next")]}

      assert Pagination.next_url(headers, current_url, @base_url) ==
               {:ok, "https://api.github.com/repos/o/r/issues/1/comments?page=2"}
    end

    test "resolves path-relative next links against the current request URL" do
      current_url = "https://api.github.com/repos/o/r/issues/1/comments?per_page=100"
      headers = %{"link" => [~s(</repos/o/r/issues/1/comments?page=2>; rel="next")]}

      assert Pagination.next_url(headers, current_url, @base_url) ==
               {:ok, "https://api.github.com/repos/o/r/issues/1/comments?page=2"}
    end

    test "returns :none when no next rel is present" do
      headers = %{"link" => [~s(<https://api.github.com/p1>; rel="prev")]}
      assert Pagination.next_url(headers, @base_url) == :none
      assert Pagination.next_url(%{}, @base_url) == :none
    end

    test "rejects cross-origin, different-port, and scheme-downgrade links" do
      cross_host = %{"link" => [~s(<https://evil.example/steal?page=2>; rel="next")]}
      assert Pagination.next_url(cross_host, @base_url) == {:error, :cross_origin_link}

      diff_port = %{"link" => [~s(<https://api.github.com:8443/p2>; rel="next")]}
      assert Pagination.next_url(diff_port, @base_url) == {:error, :cross_origin_link}

      downgrade = %{"link" => [~s(<http://api.github.com/p2>; rel="next")]}
      assert Pagination.next_url(downgrade, @base_url) == {:error, :cross_origin_link}
    end
  end

  describe "property tests" do
    property "parse_link_header never crashes on arbitrary strings" do
      check all(raw <- StreamData.string(:printable)) do
        entries = Pagination.parse_link_header(raw)
        assert is_list(entries)

        for {url, rels} <- entries do
          assert is_binary(url)
          assert is_list(rels)
        end
      end
    end

    property "same-origin next links always resolve while foreign hosts are rejected" do
      check all(
              page <- StreamData.integer(2..500),
              path <- StreamData.string(:alphanumeric, min_length: 1, max_length: 20)
            ) do
        same = %{"link" => [~s(<https://api.github.com/#{path}?page=#{page}>; rel="next")]}

        assert {:ok, "https://api.github.com/" <> _} = Pagination.next_url(same, @base_url)

        foreign = %{"link" => [~s(<https://other.example/#{path}?page=#{page}>; rel="next")]}
        assert {:error, :cross_origin_link} = Pagination.next_url(foreign, @base_url)
      end
    end
  end
end
