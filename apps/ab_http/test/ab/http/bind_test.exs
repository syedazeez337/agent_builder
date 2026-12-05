defmodule AB.HTTP.BindTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.HTTP.Bind

  describe "validate_ip/1 failure cases" do
    test "rejects wildcard and non-loopback IPv4 addresses" do
      for ip <- [
            {0, 0, 0, 0},
            "0.0.0.0",
            :any,
            {127, 0, 0, 2},
            "127.0.0.2",
            {127, 1, 2, 3},
            {192, 168, 1, 1},
            "192.168.1.1",
            {10, 0, 0, 1},
            {8, 8, 8, 8}
          ] do
        assert {:error, :non_loopback_ip} = Bind.validate_ip(ip)
        refute Bind.loopback_ip?(ip)
      end
    end

    test "rejects wildcard, link-local and IPv4-mapped IPv6 addresses" do
      for ip <- [
            {0, 0, 0, 0, 0, 0, 0, 0},
            "::",
            "[::]",
            {0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 1},
            "::ffff:127.0.0.1",
            "[::ffff:127.0.0.1]",
            {0xFE80, 0, 0, 0, 0, 0, 0, 1},
            "fe80::1",
            {0, 0, 0, 0, 0, 0, 0, 2},
            "::2"
          ] do
        assert {:error, :non_loopback_ip} = Bind.validate_ip(ip)
        refute Bind.loopback_ip?(ip)
      end
    end

    test "rejects malformed IP values" do
      for bad <- [
            nil,
            "",
            :loopback,
            "localhost",
            "127.0.0.1:4000",
            "[127.0.0.1]",
            "[::1",
            "::1]",
            " 127.0.0.1",
            "127.0.0.1\n",
            {127, 0, 0, 256},
            {127, 0, 0},
            String.duplicate("1", 100),
            42
          ] do
        assert {:error, :invalid_ip} = Bind.validate_ip(bad)
      end
    end
  end

  describe "validate_ip/1 loopback acceptance" do
    test "accepts IPv4 and IPv6 loopback in tuple, atom and string forms" do
      assert {:ok, {127, 0, 0, 1}} = Bind.validate_ip({127, 0, 0, 1})
      assert {:ok, {127, 0, 0, 1}} = Bind.validate_ip(:ipv4)
      assert {:ok, {127, 0, 0, 1}} = Bind.validate_ip("127.0.0.1")

      assert {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} = Bind.validate_ip({0, 0, 0, 0, 0, 0, 0, 1})
      assert {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} = Bind.validate_ip(:ipv6)
      assert {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} = Bind.validate_ip("::1")
      assert {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} = Bind.validate_ip("[::1]")
      assert {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} = Bind.validate_ip("0:0:0:0:0:0:0:1")

      assert Bind.loopback_ip?(Bind.ipv4_loopback())
      assert Bind.loopback_ip?(Bind.ipv6_loopback())
    end
  end

  describe "validate_ips/1 and validate_port/1" do
    test "rejects empty, malformed or non-loopback IP lists" do
      assert {:error, :empty_ips} = Bind.validate_ips([])
      assert {:error, :non_loopback_ip} = Bind.validate_ips([{127, 0, 0, 1}, {0, 0, 0, 0}])
      assert {:error, :invalid_ip} = Bind.validate_ips(:not_a_list)
      assert {:error, :invalid_ip} = Bind.validate_ips([{127, 0, 0, 1} | :bad])
    end

    test "deduplicates valid loopback lists while preserving order" do
      assert {:ok, [{127, 0, 0, 1}, {0, 0, 0, 0, 0, 0, 0, 1}]} =
               Bind.validate_ips([:ipv4, "::1", "127.0.0.1", "[::1]"])
    end

    test "validates TCP port range" do
      assert {:ok, 0} = Bind.validate_port(0)
      assert {:ok, 65_535} = Bind.validate_port(65_535)

      for bad <- [-1, 65_536, "4000", nil, :auto] do
        assert {:error, :invalid_port} = Bind.validate_port(bad)
      end
    end
  end

  describe "transport options and formatting" do
    test "uses explicit :inet and :inet6 with ipv6_v6only: true" do
      assert [:inet] == Bind.transport_options({127, 0, 0, 1})
      assert [:inet6, ipv6_v6only: true] == Bind.transport_options({0, 0, 0, 0, 0, 0, 0, 1})
    end

    test "formats loopback IP strings and authorities" do
      assert "127.0.0.1" == Bind.format_ip({127, 0, 0, 1})
      assert "::1" == Bind.format_ip({0, 0, 0, 0, 0, 0, 0, 1})
      assert "127.0.0.1:4000" == Bind.format_authority({127, 0, 0, 1}, 4000)
      assert "[::1]:4000" == Bind.format_authority({0, 0, 0, 0, 0, 0, 0, 1}, 4000)
    end
  end

  describe "properties" do
    property "any non-127.0.0.1 IPv4 tuple is rejected as :non_loopback_ip" do
      check all(
              a <- integer(0..255),
              b <- integer(0..255),
              c <- integer(0..255),
              d <- integer(0..255),
              {a, b, c, d} != {127, 0, 0, 1}
            ) do
        assert {:error, :non_loopback_ip} = Bind.validate_ip({a, b, c, d})
      end
    end

    property "any non-::1 IPv6 tuple is rejected as :non_loopback_ip" do
      check all(
              parts <- list_of(integer(0..0xFFFF), length: 8),
              ip = List.to_tuple(parts),
              ip != {0, 0, 0, 0, 0, 0, 0, 1}
            ) do
        assert {:error, :non_loopback_ip} = Bind.validate_ip(ip)
      end
    end

    property "arbitrary binaries never crash validate_ip/1 and only yield loopback tuples" do
      check all(input <- binary()) do
        case Bind.validate_ip(input) do
          {:ok, ip} -> assert Bind.loopback_ip?(ip)
          {:error, reason} -> assert reason in [:non_loopback_ip, :invalid_ip]
        end
      end
    end
  end
end
