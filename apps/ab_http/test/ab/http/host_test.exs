defmodule AB.HTTP.HostTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.HTTP.Host

  describe "failure cases: missing, empty, duplicate and oversized Host" do
    test "rejects missing and duplicate Host headers" do
      assert {:error, :missing_host} = Host.validate_headers([], allowed_ports: 4000)

      assert {:error, :multiple_hosts} =
               Host.validate_headers(["127.0.0.1:4000", "evil.com:4000"], allowed_ports: 4000)

      assert {:error, :multiple_hosts} =
               Host.validate_headers(["localhost:4000", "localhost:4000"], allowed_ports: 4000)
    end

    test "rejects empty, non-binary and oversized Host values" do
      assert {:error, :empty_host} = Host.validate("", allowed_ports: 4000)
      assert {:error, :malformed_host} = Host.validate(nil, allowed_ports: 4000)
      assert {:error, :host_too_long} = Host.validate(String.duplicate("a", 256))
    end
  end

  describe "failure cases: DNS rebinding and foreign Host values" do
    test "rejects foreign domains and DNS-rebinding suffixes and subdomains" do
      for host <- [
            "evil.com",
            "evil.com:4000",
            "127.0.0.1.evil.com:4000",
            "localhost.evil.com:4000",
            "evil-localhost:4000",
            "localhost-evil:4000",
            "sub.localhost:4000",
            "a.b.localhost:4000",
            "localhost.:4000",
            "localtest.me:4000",
            "127.0.0.1.nip.io:4000",
            "lvh.me:4000"
          ] do
        assert {:error, :foreign_host} = Host.validate(host, allowed_ports: 4000)
      end
    end

    test "rejects obfuscated, non-loopback and IPv4-mapped IP addresses" do
      for host <- [
            "0.0.0.0:4000",
            "127.0.0.2:4000",
            "127.1:4000",
            "0177.0.0.1:4000",
            "0x7f000001:4000",
            "2130706433:4000",
            "192.168.1.1:4000",
            "10.0.0.1:4000",
            "[::]:4000",
            "[::ffff:127.0.0.1]:4000",
            "[::ffff:7f00:1]:4000",
            "[fe80::1]:4000",
            "[::2]:4000"
          ] do
        assert {:error, :foreign_host} = Host.validate(host, allowed_ports: 4000)
      end
    end

    test "rejects malformed hosts, smuggling attempts and unbracketed IPv6" do
      for host <- [
            "::1",
            "::1:4000",
            "[::1",
            "::1]",
            "[::1]foo",
            "[127.0.0.1]:4000",
            "[localhost]:4000",
            "[::1%25lo0]:4000",
            "127.0.0.1@evil.com:4000",
            "evil.com@127.0.0.1:4000",
            "localhost/evil:4000",
            "localhost?foo=1",
            "localhost#frag",
            "localhost:4000, evil.com",
            " localhost:4000",
            "localhost:4000 ",
            "localhost:4000\r\nX-Injected: 1",
            "localhost\0:4000",
            "localhost:",
            "localhost:0",
            "localhost:04000",
            "localhost:65536",
            "localhost:abc",
            "localhost:-1",
            "localhost:+4000",
            "127.0.0.1:4000:80",
            ":4000"
          ] do
        assert {:error, :malformed_host} = Host.validate(host, allowed_ports: 4000)
      end
    end

    test "rejects port mismatches including omitted port when bound port is not 80" do
      assert {:error, :port_mismatch} = Host.validate("127.0.0.1:9999", allowed_ports: 4000)
      assert {:error, :port_mismatch} = Host.validate("localhost:9999", allowed_ports: 4000)
      assert {:error, :port_mismatch} = Host.validate("[::1]:9999", allowed_ports: 4000)
      assert {:error, :port_mismatch} = Host.validate("localhost", allowed_ports: 4000)
      assert {:error, :port_mismatch} = Host.validate("127.0.0.1", allowed_ports: 4000)
      assert {:error, :port_mismatch} = Host.validate("[::1]", allowed_ports: 4000)
    end

    test "rejects localhost when allow_localhost is false" do
      assert {:error, :foreign_host} =
               Host.validate("localhost:4000", allowed_ports: 4000, allow_localhost: false)

      assert {:ok, %{kind: :ipv4}} =
               Host.validate("127.0.0.1:4000", allowed_ports: 4000, allow_localhost: false)

      assert {:ok, %{kind: :ipv6}} =
               Host.validate("[::1]:4000", allowed_ports: 4000, allow_localhost: false)
    end

    test "fails closed when dynamic port resolver is initializing" do
      assert {:error, :initializing} =
               Host.validate("127.0.0.1:4000", allowed_ports: fn -> :initializing end)
    end
  end

  describe "valid loopback Host headers" do
    test "accepts 127.0.0.1, localhost (case-insensitive ASCII) and [::1]" do
      assert {:ok, %{host: "127.0.0.1", port: 4000, effective_port: 4000, kind: :ipv4}} =
               Host.validate("127.0.0.1:4000", allowed_ports: [4000])

      assert {:ok, %{host: "localhost", port: 4000, effective_port: 4000, kind: :localhost}} =
               Host.validate("LocalHost:4000", allowed_ports: MapSet.new([4000]))

      assert {:ok, %{host: "[::1]", port: 4000, effective_port: 4000, kind: :ipv6}} =
               Host.validate("[::1]:4000", allowed_ports: 4000)

      assert {:ok, %{host: "[::1]", port: 4000, effective_port: 4000, kind: :ipv6}} =
               Host.validate("[0:0:0:0:0:0:0:1]:4000", allowed_ports: 4000)

      assert {:ok, %{host: "localhost", port: nil, effective_port: 80, kind: :localhost}} =
               Host.validate("localhost", allowed_ports: 80)
    end
  end

  describe "properties" do
    property "arbitrary binaries never crash validate/2 and only accept loopback hosts" do
      check all(input <- binary()) do
        case Host.validate(input, allowed_ports: :any) do
          {:ok, %{host: host, effective_port: port, kind: kind}} ->
            assert host in ["127.0.0.1", "localhost", "[::1]"]
            assert port in 1..65_535
            assert kind in [:ipv4, :localhost, :ipv6]

          {:error, reason} ->
            assert reason in [
                     :empty_host,
                     :host_too_long,
                     :malformed_host,
                     :foreign_host,
                     :port_mismatch
                   ]
        end
      end
    end

    property "any DNS-rebinding domain suffix appended to loopback is rejected" do
      check all(
              prefix <- member_of(["localhost", "127.0.0.1"]),
              label <- string(:alphanumeric, min_length: 1, max_length: 16),
              tld <- member_of(["com", "net", "io", "local", "localhost"]),
              port <- integer(1..65_535)
            ) do
        host = "#{prefix}.#{label}.#{tld}:#{port}"
        assert {:error, :foreign_host} = Host.validate(host, allowed_ports: port)
      end
    end

    property "valid loopback hosts with matching ports always succeed" do
      check all(
              host <- member_of(["127.0.0.1", "localhost", "LOCALHOST", "[::1]"]),
              port <- integer(1..65_535)
            ) do
        assert {:ok, %{effective_port: ^port}} =
                 Host.validate("#{host}:#{port}", allowed_ports: port)
      end
    end
  end
end
