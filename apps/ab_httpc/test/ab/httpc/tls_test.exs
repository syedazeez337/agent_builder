defmodule AB.HTTPC.TLSTest do
  use ExUnit.Case, async: true

  @moduletag capture_log: true

  alias AB.HTTPC.{Error, Response, Supervisor, TestCerts, TestServer, TLS}

  defp client_name(tag), do: :"httpc_tls_#{tag}_#{System.unique_integer([:positive])}"

  defp start_https_server(certs) do
    server =
      start_supervised!(
        {TestServer,
         scheme: :https,
         ssl_opts: certs.server_ssl_opts,
         handler: fn _req ->
           {:response, 200, [{"content-type", "application/json"}], ~s({"tls":"ok"})}
         end},
        id: {:https_server, System.unique_integer([:positive])}
      )

    TestServer.info(server)
  end

  describe "transport_opts/1" do
    test "defaults to verify_peer, OS trust store, and HTTPS hostname matching" do
      assert {:ok, opts} = TLS.transport_opts()
      assert Keyword.fetch!(opts, :verify) == :verify_peer
      assert Keyword.fetch!(opts, :depth) == 3

      cacerts = Keyword.fetch!(opts, :cacerts)
      assert is_list(cacerts) and cacerts != []

      match_check = Keyword.fetch!(opts, :customize_hostname_check)
      assert is_function(Keyword.fetch!(match_check, :match_fun), 2)
    end

    test "rejects verify_none, verify_fun, partial_chain, sni disable/override, and legacy TLS" do
      assert {:error, {:insecure_tls_option, :verify_none_forbidden}} =
               TLS.transport_opts(verify: :verify_none)

      assert {:error, {:insecure_tls_option, :verify_fun_forbidden}} =
               TLS.transport_opts(verify_fun: {fn _, _, s -> {:valid, s} end, nil})

      assert {:error, {:insecure_tls_option, :partial_chain_forbidden}} =
               TLS.transport_opts(partial_chain: fn _ -> :unknown_ca end)

      assert {:error, {:insecure_tls_option, :sni_disable_forbidden}} =
               TLS.transport_opts(server_name_indication: :disable)

      assert {:error, {:insecure_tls_option, :sni_override_forbidden}} =
               TLS.transport_opts(server_name_indication: ~c"override.test")

      assert {:error, {:insecure_tls_option, :versions}} =
               TLS.transport_opts(versions: [:"tlsv1.1"])

      assert {:error, {:invalid_tls_option, :cacerts}} = TLS.transport_opts(cacerts: [])
      assert {:error, {:invalid_tls_option, :depth}} = TLS.transport_opts(depth: 0)

      assert_raise ArgumentError, fn -> TLS.transport_opts!(verify: :verify_none) end
    end

    test "supervisor refuses transport_opts and hostname bypass in conn_opts" do
      assert_raise ArgumentError, ~r/pass TLS settings through :tls/, fn ->
        Supervisor.start_link(
          name: client_name(:bad_conn),
          conn_opts: [transport_opts: [verify: :verify_none]]
        )
      end

      assert_raise ArgumentError, ~r/hostname override/, fn ->
        Supervisor.start_link(
          name: client_name(:bad_hostname),
          conn_opts: [hostname: "pinned.test"]
        )
      end
    end
  end

  describe "live loopback TLS verification (W9, W11)" do
    test "succeeds when CA and loopback IP/DNS SAN match the request URL host" do
      certs = TestCerts.generate(:loopback)
      server = start_https_server(certs)
      client = client_name(:valid)

      start_supervised!({Supervisor, name: client, tls: [cacerts: certs.cacerts]})

      assert {:ok, %Response{status: 200} = resp} =
               AB.HTTPC.get(server.url <> "/ping", client: client)

      assert {:ok, %{"tls" => "ok"}} = Response.json(resp)
    end

    test "supports RFC 6125 HTTPS hostname matching via match_fun" do
      {:ok, opts} = TLS.transport_opts()
      match_fun = opts |> Keyword.fetch!(:customize_hostname_check) |> Keyword.fetch!(:match_fun)
      assert match_fun.({:dns_id, ~c"api.good.test"}, {:dNSName, ~c"*.good.test"}) == true
      assert match_fun.({:dns_id, ~c"a.b.good.test"}, {:dNSName, ~c"*.good.test"}) == false
      assert match_fun.({:dns_id, ~c"evil.test"}, {:dNSName, ~c"*.good.test"}) == false
    end

    test "rejects a wrong-host certificate even when signed by a trusted CA" do
      certs = TestCerts.generate("wrong.test")
      server = start_https_server(certs)
      client = client_name(:wrong_host)

      start_supervised!(
        {Supervisor, name: client, tls: [cacerts: certs.cacerts], retry: [max_retries: 2]}
      )

      assert {:error, %Error{type: :tls, retryable?: false, attempts: 1}} =
               AB.HTTPC.get(server.url <> "/ping", client: client)
    end

    test "rejects a certificate signed by an untrusted CA" do
      server_certs = TestCerts.generate(:loopback)
      other_ca = TestCerts.generate(:loopback)
      server = start_https_server(server_certs)
      client = client_name(:untrusted_ca)

      start_supervised!(
        {Supervisor, name: client, tls: [cacerts: other_ca.cacerts], retry: [max_retries: 2]}
      )

      assert {:error, %Error{type: :tls, retryable?: false, attempts: 1}} =
               AB.HTTPC.get(server.url <> "/ping", client: client)
    end

    test "default OS trust store rejects a local self-signed CA" do
      server_certs = TestCerts.generate(:loopback)
      server = start_https_server(server_certs)
      client = client_name(:os_store)

      start_supervised!({Supervisor, name: client, retry: [max_retries: 1]})

      assert {:error, %Error{type: :tls, retryable?: false, attempts: 1}} =
               AB.HTTPC.get(server.url <> "/ping", client: client)
    end

    test "applies configured TLS trust store to mixed-case HTTPS hostnames" do
      certs = TestCerts.generate(:loopback)
      server = start_https_server(certs)
      client = client_name(:mixed_case_host)

      start_supervised!({Supervisor, name: client, tls: [cacerts: certs.cacerts]})

      assert {:ok, %Response{status: 200} = resp} =
               AB.HTTPC.get("https://LOCALHOST:#{server.port}/ping", client: client)

      assert {:ok, %{"tls" => "ok"}} = Response.json(resp)
    end

    test "disables Finch SSLKEYLOGFILE even when env var is set" do
      keylog_path =
        Path.join(
          System.tmp_dir!(),
          "ab_httpc_keylog_#{System.unique_integer([:positive])}.log"
        )

      prev = System.get_env("SSLKEYLOGFILE")
      System.put_env("SSLKEYLOGFILE", keylog_path)

      on_exit(fn ->
        if prev == nil do
          System.delete_env("SSLKEYLOGFILE")
        else
          System.put_env("SSLKEYLOGFILE", prev)
        end

        _ = File.rm(keylog_path)
      end)

      certs = TestCerts.generate(:loopback)
      server = start_https_server(certs)
      client = client_name(:no_keylog)

      start_supervised!({Supervisor, name: client, tls: [cacerts: certs.cacerts]})

      assert {:ok, %Response{status: 200}} = AB.HTTPC.get(server.url <> "/ping", client: client)

      # Finch 0.25.0 unconditionally opens SSLKEYLOGFILE in pool_options!/1 before
      # applying our :pools config, creating a 0-byte file, but our ssl_key_log_file: ""
      # pool option ensures zero TLS session secrets are ever written to it.
      if File.exists?(keylog_path) do
        assert File.read!(keylog_path) == ""
      end
    end

    test "recreated HTTPS pool inherits strict TLS config from default pool and plain HTTP still works" do
      trusted_certs = TestCerts.generate(:loopback)
      untrusted_certs = TestCerts.generate(:loopback)
      trusted_server = start_https_server(trusted_certs)
      untrusted_server = start_https_server(untrusted_certs)

      http_server_pid =
        start_supervised!(
          {TestServer,
           scheme: :http,
           handler: fn _req ->
             {:response, 200, [{"content-type", "text/plain"}], "http-ok"}
           end},
          id: {:http_server, System.unique_integer([:positive])}
        )

      http_server = TestServer.info(http_server_pid)
      client = client_name(:recreate_default_tls)

      start_supervised!(
        {Supervisor, name: client, tls: [cacerts: trusted_certs.cacerts], retry: [mode: :never]}
      )

      {:ok, cfg} = Supervisor.fetch_config(client)
      trusted_pool = Finch.Pool.new(trusted_server.url)

      assert {:ok, %Response{status: 200}} =
               AB.HTTPC.get(trusted_server.url <> "/before", client: client)

      assert {:ok, pool_pid1} = Finch.find_pool(cfg.finch, trusted_pool)

      # Evict all dynamically created pools so the next HTTPS request recreates from :default.
      pool_sup = Finch.Pool.Manager.supervisor_name(cfg.finch)

      for {_, child_pid, _, _} <- DynamicSupervisor.which_children(pool_sup),
          is_pid(child_pid) do
        _ = DynamicSupervisor.terminate_child(pool_sup, child_pid)
      end

      assert :ok = await_pool_evicted(cfg.finch, trusted_pool, 2_000)

      assert {:ok, %Response{status: 200}} =
               AB.HTTPC.get(trusted_server.url <> "/after", client: client)

      assert {:ok, pool_pid2} = Finch.find_pool(cfg.finch, trusted_pool)
      assert pool_pid2 != pool_pid1

      assert {:error, %Error{type: :tls, retryable?: false}} =
               AB.HTTPC.get(untrusted_server.url <> "/untrusted", client: client)

      # Plain HTTP still succeeds on the same Finch instance whose :default has TLS opts.
      assert {:ok, %Response{status: 200, body: "http-ok"}} =
               AB.HTTPC.get(http_server.url <> "/plain", client: client)
    end
  end

  defp await_pool_evicted(finch, pool, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_await_pool_evicted(finch, pool, deadline)
  end

  defp do_await_pool_evicted(finch, pool, deadline) do
    case Finch.find_pool(finch, pool) do
      :error ->
        :ok

      {:ok, _pid} ->
        if System.monotonic_time(:millisecond) >= deadline do
          :timeout
        else
          receive do
          after
            5 -> do_await_pool_evicted(finch, pool, deadline)
          end
        end
    end
  end
end
