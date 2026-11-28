defmodule AB.HTTPC.StreamTest do
  use ExUnit.Case, async: true

  @moduletag capture_log: true

  import ExUnit.CaptureLog

  alias AB.Data.JSON
  alias AB.HTTPC.{CircuitBreaker, Error, Response, Stream, Supervisor, TestCerts, TestServer}
  alias AB.HTTPC.SSE.Event
  alias AB.Observe.{Clock, Fault}

  defp client_name(tag), do: :"httpc_stream_#{tag}_#{System.unique_integer([:positive])}"

  defp start_server(opts) do
    server = start_supervised!({TestServer, opts})
    {server, TestServer.info(server)}
  end

  describe "SSE streaming over loopback HTTPS and HTTP" do
    test "parses SSE events split across chunks with CRLF, LF, comments, and multi-line data" do
      certs = TestCerts.generate(:loopback)

      {_server, info} =
        start_server(
          scheme: :https,
          ssl_opts: certs.server_ssl_opts,
          handler: fn req ->
            assert req.headers["accept"] == "text/event-stream"

            {:stream, 200, [{"content-type", "text/event-stream"}],
             [
               {:chunk, ": keep-alive\r\n"},
               {:chunk, "id: 1\r\nevent: delta\r"},
               {:chunk, "\ndata: line one\r\n"},
               {:chunk, "data: line two\r\n\r"},
               {:chunk, "\n"},
               {:chunk, "data: caf"},
               {:chunk, <<0xC3>>},
               {:chunk, <<0xA9, "\n\n">>},
               :done
             ]}
          end
        )

      client = client_name(:sse_split)

      start_supervised!({Supervisor, name: client, tls: [cacerts: certs.cacerts]})

      assert {:ok, %Stream{status: 200, mode: :sse} = stream} =
               AB.HTTPC.stream_sse([method: :get, url: info.url <> "/events"], client: client)

      assert {:ok,
              [
                %Event{id: "1", event: "delta", data: "line one\nline two"},
                %Event{id: "1", event: "message", data: "café"}
              ]} = Stream.collect(stream)

      assert {:ok, 0} == AB.HTTPC.in_flight(info.url, client: client)
    end

    test "streams partial tool-call JSON arguments across SSE chunks" do
      delta1 =
        JSON.encode!(%{
          "type" => "content_block_delta",
          "index" => 0,
          "delta" => %{"type" => "input_json_delta", "partial_json" => ~s({"command":"git )}
        })

      frag2 = ~s(status","args":["-s"]})

      delta2 =
        JSON.encode!(%{
          "type" => "content_block_delta",
          "index" => 0,
          "delta" => %{"type" => "input_json_delta", "partial_json" => frag2}
        })

      stop_evt = JSON.encode!(%{"type" => "content_block_stop", "index" => 0})

      frame1 = "event: content_block_delta\ndata: " <> delta1 <> "\n\n"
      frame2 = "event: content_block_delta\ndata: " <> delta2 <> "\n\n"
      frame3 = "event: content_block_stop\ndata: " <> stop_evt <> "\n\n"

      # Split right in the middle of JSON payloads and SSE delimiters.
      <<f1_a::binary-size(19), f1_b::binary>> = frame1
      <<f2_a::binary-size(27), f2_b::binary>> = frame2

      {_server, info} =
        start_server(
          scheme: :http,
          handler: fn _req ->
            {:stream, 200, [{"content-type", "text/event-stream"}],
             [
               {:chunk, f1_a},
               {:chunk, f1_b <> f2_a},
               {:chunk, f2_b},
               {:chunk, frame3},
               :done
             ]}
          end
        )

      client = client_name(:tool_args)
      start_supervised!({Supervisor, name: client})

      assert {:ok, stream} =
               AB.HTTPC.stream_sse(
                 [method: :post, url: info.url <> "/v1/messages", json: %{"stream" => true}],
                 client: client
               )

      assert {:ok, events} = Stream.collect(stream)

      expected_events = [
        "content_block_delta",
        "content_block_delta",
        "content_block_stop"
      ]

      assert Enum.map(events, & &1.event) == expected_events

      partial_json =
        events
        |> Enum.filter(&(&1.event == "content_block_delta"))
        |> Enum.map_join("", fn event ->
          {:ok, %{"delta" => %{"partial_json" => fragment}}} = Event.decode_json_object(event)
          fragment
        end)

      assert {:ok, %{"command" => "git status", "args" => ["-s"]}} =
               JSON.decode_object(partial_json)
    end

    test "surfaces an SSE error event after HTTP 200 as a structured error" do
      err_payload =
        JSON.encode!(%{
          "type" => "error",
          "error" => %{"type" => "overloaded_error", "message" => "Overloaded"}
        })

      {_server, info} =
        start_server(
          scheme: :http,
          handler: fn _req ->
            {:stream, 200, [{"content-type", "text/event-stream"}],
             [
               {:chunk, "event: message_start\ndata: {\"id\":\"m1\"}\n\n"},
               {:chunk, "event: error\ndata: " <> err_payload <> "\n\n"},
               {:chunk, "event: trailing\ndata: ignored\n\n"},
               :done
             ]}
          end
        )

      client = client_name(:sse_err_after_200)
      start_supervised!({Supervisor, name: client})

      assert {:ok, stream} =
               AB.HTTPC.stream_sse([method: :post, url: info.url <> "/stream"], client: client)

      assert {:event, %Event{event: "message_start", data: ~s({"id":"m1"})}} =
               Stream.next(stream)

      assert {:error,
              %Error{
                type: :sse_error,
                reason: :sse_error_event,
                status: 200,
                event: %Event{event: "error"},
                data: %{"type" => "error", "error" => %{"type" => "overloaded_error"}}
              }} = Stream.next(stream)

      assert :done == Stream.next(stream)
      assert {:ok, 0} == AB.HTTPC.in_flight(info.url, client: client)

      # With fail_on_error_event: false, the raw error event is delivered to caller.
      assert {:ok, raw_stream} =
               AB.HTTPC.stream_sse(
                 [method: :post, url: info.url <> "/stream"],
                 client: client,
                 fail_on_error_event: false
               )

      assert {:ok, [first, second, third]} = Stream.collect(raw_stream)
      assert first.event == "message_start"
      assert Event.error?(second)
      assert third.event == "trailing"
    end

    test "detects connection dropped mid-stream instead of treating it as clean EOF (W3)" do
      {_server, info} =
        start_server(
          scheme: :http,
          handler: fn _req ->
            {:stream, 200, [{"content-type", "text/event-stream"}],
             [
               {:chunk, "data: event-before-drop\n\n"},
               {:chunk, "data: truncated-no-end"},
               :drop
             ]}
          end
        )

      client = client_name(:mid_stream_drop)

      start_supervised!(
        {Supervisor,
         name: client, circuit_breaker: [failure_threshold: 1, open_timeout_ms: 5_000]}
      )

      assert {:ok, stream} =
               AB.HTTPC.stream_sse([method: :post, url: info.url <> "/stream"], client: client)

      assert {:error, %Error{type: :stream, reason: {:stream_interrupted, _}}, [first_event]} =
               Stream.collect(stream)

      assert first_event.data == "event-before-drop"
      assert {:ok, 0} == AB.HTTPC.in_flight(info.url, client: client)
      assert {:ok, :open} == AB.HTTPC.circuit_state(info.url, client: client)
    end

    test "returns structured HTTP error with bounded body on non-200 stream responses" do
      {_server, info} =
        start_server(
          scheme: :http,
          handler: fn req ->
            case req.path do
              "/429" ->
                {:response, 429, [{"retry-after", "5"}, {"content-type", "application/json"}],
                 ~s({"error":"rate_limited"})}

              "/500" ->
                {:response, 500, [], String.duplicate("E", 500)}
            end
          end
        )

      client = client_name(:stream_non200)
      start_supervised!({Supervisor, name: client})

      assert {:error,
              %Error{
                type: :http_status,
                status: 429,
                retry_after_ms: 5_000,
                body: ~s({"error":"rate_limited"})
              }} = AB.HTTPC.stream_sse([method: :post, url: info.url <> "/429"], client: client)

      client_500 = client_name(:stream_non200_500)
      start_supervised!({Supervisor, name: client_500})

      assert {:error, %Error{type: :http_status, status: 500, body: truncated}} =
               AB.HTTPC.stream_sse(
                 [method: :post, url: info.url <> "/500"],
                 client: client_500,
                 max_error_body_bytes: 64
               )

      assert byte_size(truncated) == 64
      assert {:ok, 0} == AB.HTTPC.in_flight(info.url, client: client_500)
    end
  end

  describe "per-chunk timeout, consumer crash, and back-pressure (W1, W4, W7, W8)" do
    test "triggers per-chunk timeout via injectable clock and ignores wall-clock jumps" do
      test_pid = self()

      {_server, info} =
        start_server(
          scheme: :http,
          handler: fn _req ->
            {:stream, 200, [{"content-type", "text/event-stream"}],
             [
               {:chunk, "data: first\n\n"},
               {:await, test_pid, :stall},
               {:chunk, "data: never\n\n"},
               :done
             ]}
          end
        )

      clock_pid = start_supervised!({Clock.Test, monotonic_ms: 0}, id: :chunk_timeout_clock)
      clock = Clock.Test.clock(clock_pid)
      client = client_name(:chunk_timeout)

      start_supervised!({Supervisor, name: client, clock: clock, chunk_timeout: 1_000})

      assert {:ok, stream} =
               AB.HTTPC.stream_sse([method: :get, url: info.url <> "/stall"], client: client)

      assert_receive {:server_ready, :stall, conn_pid}
      assert {:event, %Event{data: "first"}} = Stream.next(stream)
      assert :ok = Clock.Test.await_pending(clock, 1)

      # Wall-clock jump must NOT trigger the monotonic per-chunk timer (W7).
      :ok = Clock.Test.jump(clock, 3_600_000)

      next_task =
        Task.Supervisor.async_nolink(AB.Observe.TaskSupervisor, fn ->
          Stream.next(stream, 5_000)
        end)

      # Advance monotonic clock to fire the per-chunk idle timeout.
      :ok = Clock.Test.advance(clock, 1_000)

      assert {:error, %Error{type: :timeout, reason: :chunk_timeout}} =
               Task.await(next_task, 5_000)

      send(conn_pid, {:drop, :stall})
      assert {:ok, 0} == AB.HTTPC.in_flight(info.url, client: client)
    end

    test "cancels stream, closes peer socket, and releases permit when consumer crashes (W1, B9)" do
      test_pid = self()

      {_server, info} =
        start_server(
          scheme: :http,
          handler: fn _req ->
            {:stream, 200, [{"content-type", "text/event-stream"}],
             [
               {:chunk, "data: open\n\n"},
               {:await_client_close, test_pid, :consumer_crash_close}
             ]}
          end
        )

      client = client_name(:consumer_crash)
      start_supervised!({Supervisor, name: client, max_concurrency_per_host: 1})

      {:ok, consumer} =
        Task.Supervisor.start_child(AB.Observe.TaskSupervisor, fn ->
          {:ok, stream} =
            AB.HTTPC.stream_sse([method: :get, url: info.url <> "/hold"], client: client)

          send(test_pid, {:stream_opened, self(), stream.pid})

          receive do
            :stay -> :ok
          after
            5_000 -> :ok
          end
        end)

      assert_receive {:server_waiting_close, :consumer_crash_close}, 2_000
      assert_receive {:stream_opened, ^consumer, stream_pid}, 2_000
      assert {:ok, 1} == AB.HTTPC.in_flight(info.url, client: client)

      stream_mon = Process.monitor(stream_pid)
      Process.exit(consumer, :kill)
      assert_receive {:DOWN, ^stream_mon, :process, ^stream_pid, :normal}, 2_000
      assert_receive {:peer_closed, :consumer_crash_close}, 2_000
      assert {:ok, 0} == await_in_flight(info.url, client, 0, 100)
    end

    test "supports raw chunk streaming, lazy Stream.to_enum/2, and early close" do
      test_pid = self()

      {_server, info} =
        start_server(
          scheme: :http,
          handler: fn req ->
            case req.path do
              "/raw" ->
                {:stream, 200, [{"content-type", "application/octet-stream"}],
                 [
                   {:chunk, "alpha-"},
                   {:chunk, "beta-"},
                   {:chunk, "gamma"},
                   :done
                 ]}

              "/raw-early" ->
                {:stream, 200, [{"content-type", "application/octet-stream"}],
                 [
                   {:chunk, "alpha-"},
                   {:await_client_close, test_pid, :early_enum_close}
                 ]}
            end
          end
        )

      client = client_name(:raw_stream)
      start_supervised!({Supervisor, name: client})

      assert {:ok, %Stream{mode: :raw} = stream} =
               AB.HTTPC.stream([method: :get, url: info.url <> "/raw"], client: client)

      chunks =
        stream
        |> Stream.to_enum()
        |> Enum.map(fn {:chunk, bin} -> bin end)

      assert IO.iodata_to_binary(chunks) == "alpha-beta-gamma"
      assert {:ok, 0} == AB.HTTPC.in_flight(info.url, client: client)

      # Early halt during Stream.to_enum/2 closes the peer socket immediately.
      assert {:ok, %Stream{mode: :raw} = early_stream} =
               AB.HTTPC.stream([method: :get, url: info.url <> "/raw-early"], client: client)

      assert_receive {:server_waiting_close, :early_enum_close}, 2_000
      assert [{:chunk, "alpha-"}] == early_stream |> Stream.to_enum() |> Enum.take(1)
      assert_receive {:peer_closed, :early_enum_close}, 2_000
      assert {:ok, 0} == await_in_flight(info.url, client, 0, 100)
    end

    test "slow stream consumer withholds reader reply so upstream does not overrun buffer (B10, W8)" do
      test_pid = self()

      {_server, info} =
        start_server(
          scheme: :http,
          handler: fn _req ->
            {:stream, 200, [{"content-type", "text/event-stream"}],
             [
               {:chunk, "data: item-1\n\n"},
               {:await, test_pid, :c2},
               {:chunk, "data: item-2\n\n"},
               {:await, test_pid, :c3},
               {:chunk, "data: item-3\n\n"},
               {:await, test_pid, :c4},
               {:chunk, "data: item-4\n\n"},
               :done
             ]}
          end
        )

      client = client_name(:backpressure)
      start_supervised!({Supervisor, name: client})

      assert {:ok, stream} =
               AB.HTTPC.stream_sse(
                 [method: :get, url: info.url <> "/paced"],
                 client: client,
                 max_buffered_items: 4
               )

      assert_receive {:server_ready, :c2, conn_pid}, 2_000
      # Worker received item-1 and withheld the reply to the reader until consumer pulls it.
      assert :ok = await_pending_upstream(stream.pid, 2_000)
      assert 1 == :sys.get_state(stream.pid).queue_len

      # Release chunks 2, 3, and 4 on the server while consumer is still paused.
      send(conn_pid, {:continue, :c2})
      assert_receive {:server_ready, :c3, ^conn_pid}, 2_000
      send(conn_pid, {:continue, :c3})
      assert_receive {:server_ready, :c4, ^conn_pid}, 2_000
      send(conn_pid, {:continue, :c4})

      # Reader is still blocked on item-1's withheld reply, so no further chunks are read.
      state = :sys.get_state(stream.pid)
      assert state.pending_upstream != nil
      assert state.queue_len == 1
      assert state.bytes_received == byte_size("data: item-1\n\n")

      # Now consumer drains all 4 items cleanly without :stream_buffer_overflow.
      assert {:event, %Event{data: "item-1"}} = Stream.next(stream, 5_000)
      assert {:event, %Event{data: "item-2"}} = Stream.next(stream, 5_000)
      assert {:event, %Event{data: "item-3"}} = Stream.next(stream, 5_000)
      assert {:event, %Event{data: "item-4"}} = Stream.next(stream, 5_000)
      assert :done == Stream.next(stream, 5_000)
      assert {:ok, 0} == AB.HTTPC.in_flight(info.url, client: client)
    end

    test "slow consumer timeout ends stream with tagged error and releases permit and slot" do
      test_pid = self()

      {_server, info} =
        start_server(
          scheme: :http,
          handler: fn req ->
            if req.path == "/slow" do
              {:stream, 200, [{"content-type", "text/event-stream"}],
               [
                 {:chunk, "data: held\n\n"},
                 {:await, test_pid, :slow_consumer_hold},
                 :done
               ]}
            else
              {:stream, 200, [{"content-type", "text/event-stream"}],
               [{:chunk, "data: fresh\n\n"}, :done]}
            end
          end
        )

      clock_pid = start_supervised!({Clock.Test, monotonic_ms: 0}, id: :slow_consumer_clock)
      clock = Clock.Test.clock(clock_pid)
      client = client_name(:slow_consumer_timeout)

      start_supervised!(
        {Supervisor,
         name: client,
         clock: clock,
         chunk_timeout: 100,
         max_concurrency_per_host: 1,
         max_streams: 1}
      )

      assert {:ok, stream} =
               AB.HTTPC.stream_sse([method: :get, url: info.url <> "/slow"], client: client)

      assert_receive {:server_ready, :slow_consumer_hold, conn_pid}, 2_000
      assert :ok = await_pending_upstream(stream.pid, 2_000)
      assert {:ok, 1} == AB.HTTPC.in_flight(info.url, client: client)

      # Advance past chunk_timeout while consumer stays alive and does not pull.
      mon = Process.monitor(stream.pid)
      :ok = Clock.Test.advance(clock, 100)

      assert {:ok, 0} == await_in_flight(info.url, client, 0, 100)
      assert {:event, %Event{data: "held"}} = Stream.next(stream, 5_000)

      assert {:error, %Error{type: :timeout, reason: :consumer_timeout}} =
               Stream.next(stream, 5_000)

      assert_receive {:DOWN, ^mon, :process, _, :normal}, 2_000
      send(conn_pid, {:drop, :slow_consumer_hold})

      # Both host permit and max_streams: 1 slot are now free for a new stream.
      assert {:ok, fresh} =
               AB.HTTPC.stream_sse([method: :get, url: info.url <> "/fresh"], client: client)

      assert {:ok, [%Event{data: "fresh"}]} = Stream.collect(fresh)
    end

    test "enforces client default request_timeout on streams and rejects next/2 after deadline" do
      test_pid = self()

      {_server, info} =
        start_server(
          scheme: :http,
          handler: fn _req ->
            {:stream, 200, [{"content-type", "text/event-stream"}],
             [
               {:chunk, "data: queued-item\n\n"},
               {:await, test_pid, :default_req_timeout},
               :done
             ]}
          end
        )

      clock_pid = start_supervised!({Clock.Test, monotonic_ms: 0}, id: :stream_default_dl_clock)
      clock = Clock.Test.clock(clock_pid)
      client = client_name(:stream_default_dl)

      start_supervised!(
        {Supervisor, name: client, clock: clock, request_timeout: 150, chunk_timeout: 5_000}
      )

      assert {:ok, stream} =
               AB.HTTPC.stream_sse([method: :get, url: info.url <> "/dl"], client: client)

      assert_receive {:server_ready, :default_req_timeout, conn_pid}, 2_000
      assert :ok = await_pending_upstream(stream.pid, 2_000)

      # Advance past client's default request_timeout before consumer calls next/2.
      :ok = Clock.Test.advance(clock, 150)

      assert {:error, %Error{type: :timeout, reason: :timeout}} = Stream.next(stream, 5_000)
      assert {:ok, 0} == await_in_flight(info.url, client, 0, 100)
      send(conn_pid, {:drop, :default_req_timeout})
    end

    test "redacts credentials in :sys.get_status and OTP crash reports" do
      test_pid = self()

      {_server, info} =
        start_server(
          scheme: :http,
          handler: fn _req ->
            {:stream, 200,
             [{"content-type", "text/event-stream"}, {"set-cookie", "sid=c-secret"}],
             [
               {:chunk, "data: ok\n\n"},
               {:await, test_pid, :redact_hold},
               :done
             ]}
          end
        )

      client = client_name(:stream_redact)
      start_supervised!({Supervisor, name: client})

      auth_secret = "Bearer secret-stream-auth-token"
      body_secret = "secret-stream-request-body"
      query_secret = "secret-stream-query-val"
      userinfo_secret = "user-secret:pass-secret"
      userinfo_url = "http://#{userinfo_secret}@127.0.0.1:#{info.port}"

      assert {:ok, stream} =
               AB.HTTPC.stream_sse(
                 [
                   method: :post,
                   url: userinfo_url <> "/auth?api_key=" <> query_secret,
                   headers: [{"authorization", auth_secret}],
                   body: body_secret
                 ],
                 client: client
               )

      assert_receive {:server_ready, :redact_hold, conn_pid}, 2_000
      status_str = inspect(:sys.get_status(stream.pid))
      refute String.contains?(status_str, auth_secret)
      refute String.contains?(status_str, body_secret)
      refute String.contains?(status_str, query_secret)
      refute String.contains?(status_str, "user-secret")
      refute String.contains?(status_str, "pass-secret")
      refute String.contains?(status_str, "sid=c-secret")
      :ok = Stream.close(stream)
      send(conn_pid, {:drop, :redact_hold})

      fault_ref =
        Fault.raise_at(
          [:ab_httpc, :stream, :open],
          RuntimeError.exception("forced crash"),
          times: 1
        )

      on_exit(fn -> Fault.clear(fault_ref) end)

      crash_log =
        capture_log([level: :debug], fn ->
          assert {:error, %Error{type: :stream, reason: {:stream_open_crashed, _}}} =
                   AB.HTTPC.stream_sse(
                     [
                       method: :post,
                       url: userinfo_url <> "/crash?api_key=" <> query_secret,
                       headers: [{"authorization", auth_secret}],
                       body: body_secret
                     ],
                     client: client
                   )
        end)

      refute String.contains?(crash_log, auth_secret)
      refute String.contains?(crash_log, body_secret)
      refute String.contains?(crash_log, query_secret)
      refute String.contains?(crash_log, "user-secret")
      refute String.contains?(crash_log, "pass-secret")
    end

    test "ignores stale consumer_timeout from a previous chunk" do
      test_pid = self()

      {_server, info} =
        start_server(
          scheme: :http,
          handler: fn _req ->
            {:stream, 200, [{"content-type", "text/event-stream"}],
             [
               {:chunk, "data: c1\n\n"},
               {:await, test_pid, :c2},
               {:chunk, "data: c2\n\n"},
               :done
             ]}
          end
        )

      client = client_name(:stale_consumer_timer)
      start_supervised!({Supervisor, name: client})

      assert {:ok, stream} =
               AB.HTTPC.stream_sse([method: :get, url: info.url <> "/stale-timer"],
                 client: client,
                 max_buffered_items: 1,
                 receive_timeout: 5_000
               )

      assert_receive {:server_ready, :c2, conn_pid}, 2_000
      assert :ok = await_pending_upstream(stream.pid, 2_000)
      seq1 = :sys.get_state(stream.pid).backpressure_seq
      assert seq1 > 0

      assert {:event, %Event{data: "c1"}} = Stream.next(stream, 2_000)
      send(conn_pid, {:continue, :c2})
      assert :ok = await_pending_upstream(stream.pid, 2_000)
      seq2 = :sys.get_state(stream.pid).backpressure_seq
      assert seq2 > seq1

      # A stale consumer_timeout from chunk 1 must not abort chunk 2.
      send(stream.pid, {:consumer_timeout, seq1})

      assert {:event, %Event{data: "c2"}} = Stream.next(stream, 2_000)
      assert :done == Stream.next(stream, 2_000)
    end

    test "bounds internal buffer against fast producer and slow consumer (B10, W8)" do
      test_pid = self()

      {_server, info} =
        start_server(
          scheme: :http,
          handler: fn _req ->
            {:stream, 200, [{"content-type", "text/event-stream"}],
             [
               {:chunk, "data: 1\n\ndata: 2\n\ndata: 3\n\ndata: 4\n\n"},
               {:notify, test_pid, :burst_sent},
               :done
             ]}
          end
        )

      client = client_name(:overflow)
      start_supervised!({Supervisor, name: client})

      assert {:ok, stream} =
               AB.HTTPC.stream_sse(
                 [method: :get, url: info.url <> "/burst"],
                 client: client,
                 max_buffered_items: 2
               )

      assert_receive :burst_sent

      assert {:error, %Error{type: :overload, reason: :stream_buffer_overflow}, _partial} =
               Stream.collect(stream)
    end

    test "Stream.close/1 immediately terminates underlying server TCP socket" do
      test_pid = self()

      {_server, info} =
        start_server(
          scheme: :http,
          handler: fn _req ->
            {:stream, 200, [{"content-type", "text/event-stream"}],
             [
               {:chunk, "data: hi\n\n"},
               {:await_client_close, test_pid, :close_now}
             ]}
          end
        )

      client = client_name(:socket_close)
      start_supervised!({Supervisor, name: client})

      assert {:ok, stream} =
               AB.HTTPC.stream_sse([method: :get, url: info.url <> "/live"], client: client)

      assert_receive {:server_waiting_close, :close_now}, 2_000
      assert {:event, %Event{data: "hi"}} = Stream.next(stream)
      assert :ok = Stream.close(stream)
      assert_receive {:peer_closed, :close_now}, 2_000
      assert {:ok, 0} == await_in_flight(info.url, client, 0, 100)
    end

    test "stream crash between pulls reports :stream_exited error instead of :done" do
      test_pid = self()

      {_server, info} =
        start_server(
          scheme: :http,
          handler: fn _req ->
            {:stream, 200, [{"content-type", "text/event-stream"}],
             [
               {:chunk, "data: first\n\n"},
               {:await, test_pid, :hold_for_crash},
               :done
             ]}
          end
        )

      client = client_name(:stream_crash)
      start_supervised!({Supervisor, name: client})

      assert {:ok, stream} =
               AB.HTTPC.stream_sse([method: :get, url: info.url <> "/crash"], client: client)

      assert_receive {:server_ready, :hold_for_crash, conn_pid}
      assert {:event, %Event{data: "first"}} = Stream.next(stream)

      mon = Process.monitor(stream.pid)
      Process.exit(stream.pid, :kill)
      assert_receive {:DOWN, ^mon, :process, _, :killed}

      assert {:error, %Error{type: :stream, reason: {:stream_exited, :noproc}}} =
               Stream.next(stream)

      send(conn_pid, {:drop, :hold_for_crash})
    end

    test "timed-out Stream.next/2 does not lose the next arriving SSE event" do
      test_pid = self()

      {_server, info} =
        start_server(
          scheme: :http,
          handler: fn _req ->
            {:stream, 200, [{"content-type", "text/event-stream"}],
             [
               {:await, test_pid, :delayed_evt},
               {:chunk, "data: intact\n\n"},
               :done
             ]}
          end
        )

      client = client_name(:next_timeout)
      start_supervised!({Supervisor, name: client})

      assert {:ok, stream} =
               AB.HTTPC.stream_sse([method: :get, url: info.url <> "/delay"], client: client)

      assert_receive {:server_ready, :delayed_evt, conn_pid}
      assert {:error, %Error{type: :timeout, reason: :consumer_timeout}} = Stream.next(stream, 25)

      send(conn_pid, {:continue, :delayed_evt})
      assert {:event, %Event{data: "intact"}} = Stream.next(stream, 5_000)
      assert :done == Stream.next(stream, 5_000)
    end

    test "delivers valid SSE event before invalid UTF-8 error, supports gzip SSE and 103 Early Hints" do
      gz_sse = :zlib.gzip("data: one\n\ndata: two\n\n")

      {_server, info} =
        start_server(
          scheme: :http,
          handler: fn req ->
            case req.path do
              "/utf8-partial" ->
                {:stream, 200, [{"content-type", "text/event-stream"}],
                 [{:chunk, "data: valid-first\n\ndata: " <> <<0xFF, 0xFE>> <> "\n\n"}, :done]}

              "/gzip-sse" ->
                {:stream, 200,
                 [{"content-type", "text/event-stream"}, {"content-encoding", "gzip"}],
                 [{:chunk, gz_sse}, :done]}

              "/early-hints" ->
                {:raw,
                 "HTTP/1.1 103 Early Hints\r\nLink: </style.css>; rel=preload\r\n\r\n" <>
                   "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: 14\r\nConnection: close\r\n\r\n" <>
                   "data: hinted\n\n"}
            end
          end
        )

      client = client_name(:sse_extras)
      start_supervised!({Supervisor, name: client})

      # Valid event before malformed UTF-8 in same chunk is delivered first.
      assert {:ok, s1} =
               AB.HTTPC.stream_sse([method: :get, url: info.url <> "/utf8-partial"],
                 client: client
               )

      assert {:event, %Event{data: "valid-first"}} = Stream.next(s1)
      assert {:error, %Error{type: :sse_parse, reason: :invalid_utf8}} = Stream.next(s1)

      # Compressed gzip SSE stream.
      assert {:ok, s2} =
               AB.HTTPC.stream_sse([method: :get, url: info.url <> "/gzip-sse"],
                 client: client,
                 compressed: true
               )

      assert {:ok, [%Event{data: "one"}, %Event{data: "two"}]} = Stream.collect(s2)

      # 103 Early Hints before 200 OK.
      assert {:ok, s3} =
               AB.HTTPC.stream_sse([method: :get, url: info.url <> "/early-hints"],
                 client: client
               )

      assert {:ok, [%Event{data: "hinted"}]} = Stream.collect(s3)
    end

    test "SSE error event re-opens half-open circuit breaker and abandoned draining stream cleans up" do
      {_server, info} =
        start_server(
          scheme: :http,
          handler: fn req ->
            case req.path do
              "/err" ->
                {:stream, 200, [{"content-type", "text/event-stream"}],
                 [{:chunk, "event: error\ndata: {\"msg\":\"boom\"}\n\n"}, :done]}

              "/quick" ->
                {:stream, 200, [{"content-type", "text/event-stream"}],
                 [{:chunk, "data: done\n\n"}, :done]}
            end
          end
        )

      clock_pid = start_supervised!({Clock.Test, monotonic_ms: 0}, id: :drain_clock)
      clock = Clock.Test.clock(clock_pid)
      client = client_name(:sse_cb_drain)

      start_supervised!(
        {Supervisor,
         name: client,
         clock: clock,
         chunk_timeout: 500,
         circuit_breaker: [failure_threshold: 1, open_timeout_ms: 2_000]}
      )

      # Trip breaker, enter half_open, send SSE error event -> must re-open breaker.
      {:ok, cfg} = Supervisor.fetch_config(client)
      {:ok, cb} = AB.HTTPC.CircuitBreaker.ensure_started(cfg, info.host_key)
      {:ok, :pass} = AB.HTTPC.CircuitBreaker.allow(cb)
      :ok = AB.HTTPC.CircuitBreaker.record_failure(cb)
      :ok = Clock.Test.advance(clock, 2_000)
      assert :half_open == AB.HTTPC.CircuitBreaker.state(cb)

      assert {:ok, err_stream} =
               AB.HTTPC.stream_sse([method: :get, url: info.url <> "/err"], client: client)

      assert {:error, %Error{type: :sse_error}} = Stream.next(err_stream)
      assert :open == AB.HTTPC.CircuitBreaker.state(cb)

      # Advance past open cooldown and open a quick stream, then abandon it without draining.
      :ok = Clock.Test.advance(clock, 2_000)

      assert {:ok, abandoned} =
               AB.HTTPC.stream_sse([method: :get, url: info.url <> "/quick"], client: client)

      mon = Process.monitor(abandoned.pid)
      assert {:event, %Event{data: "done"}} = Stream.next(abandoned, 5_000)
      assert :ok = await_draining(abandoned.pid, 200)
      assert :ok = Clock.Test.await_pending(clock, 1)
      :ok = Clock.Test.advance(clock, 500)
      assert_receive {:DOWN, ^mon, :process, _, :normal}, 2_000
    end

    test "aborts queued stream before sending billable POST when owner dies while queued" do
      test_pid = self()

      {server, info} =
        start_server(
          scheme: :http,
          handler: fn req ->
            if req.count == 1 do
              {:stream, 200, [], [{:await, test_pid, :hold_slot}, {:chunk, "first"}]}
            else
              {:stream, 200, [{"content-type", "text/event-stream"}],
               [{:chunk, "data: billed\n\n"}, :done]}
            end
          end
        )

      clock_pid = start_supervised!({Clock.Test, monotonic_ms: 0}, id: :queued_owner_clock)
      clock = Clock.Test.clock(clock_pid)
      client = client_name(:queued_owner_dead)

      start_supervised!(
        {Supervisor,
         name: client,
         clock: clock,
         max_concurrency_per_host: 1,
         concurrency_wait_timeout: 5_000,
         retry: [mode: :never]}
      )

      first =
        Task.Supervisor.async_nolink(AB.Observe.TaskSupervisor, fn ->
          AB.HTTPC.get(info.url <> "/hold", client: client)
        end)

      assert_receive {:server_ready, :hold_slot, conn_pid}, 2_000
      before_owner = Clock.Test.pending(clock)

      {:ok, owner} =
        Task.Supervisor.start_child(AB.Observe.TaskSupervisor, fn ->
          _ =
            AB.HTTPC.stream_sse(
              [method: :post, url: info.url <> "/billable", body: "charge"],
              client: client
            )
        end)

      # Ensure both stream open timer and HostLimits waiter timer are registered before killing owner.
      assert :ok = Clock.Test.await_pending(clock, before_owner + 2)
      owner_mon = Process.monitor(owner)
      Process.exit(owner, :kill)
      assert_receive {:DOWN, ^owner_mon, :process, ^owner, :killed}, 2_000

      send(conn_pid, {:continue, :hold_slot})
      assert {:ok, %Response{status: 200}} = Task.await(first, 5_000)

      {:ok, cfg} = Supervisor.fetch_config(client)
      assert :ok = await_active_children(cfg.stream_sup, 0, 2_000)
      assert 1 == TestServer.request_count(server)
      assert {:ok, 0} == AB.HTTPC.in_flight(info.url, client: client)
    end

    test "rejects HTTP/2 conn_opts to preserve passive-socket TCP back-pressure" do
      assert_raise ArgumentError, ~r/only \[:http1\]/, fn ->
        Supervisor.start_link(name: client_name(:h2), conn_opts: [protocols: [:http2]])
      end

      assert_raise ArgumentError, ~r/only \[:http1\]/, fn ->
        Supervisor.start_link(name: client_name(:h12), conn_opts: [protocols: [:http1, :http2]])
      end

      assert_raise ArgumentError, ~r/client_settings/, fn ->
        Supervisor.start_link(name: client_name(:cs), conn_opts: [client_settings: []])
      end

      client = client_name(:h1_ok)
      start_supervised!({Supervisor, name: client, conn_opts: [protocols: [:http1]]})
      assert {:ok, _cfg} = Supervisor.fetch_config(client)
    end

    test "counts SSE event names and IDs against max_buffered_bytes" do
      big_name = String.duplicate("e", 400)
      big_id = String.duplicate("i", 400)

      {_server, info} =
        start_server(
          scheme: :http,
          handler: fn req ->
            case req.path do
              "/big-event" ->
                frame = "event: #{big_name}\ndata: x\n\n"

                {:stream, 200, [{"content-type", "text/event-stream"}],
                 [{:chunk, String.duplicate(frame, 4)}, :done]}

              "/big-id" ->
                frame = "id: #{big_id}\ndata: x\n\n"

                {:stream, 200, [{"content-type", "text/event-stream"}],
                 [{:chunk, String.duplicate(frame, 4)}, :done]}
            end
          end
        )

      client = client_name(:sse_bytes_cap)
      start_supervised!({Supervisor, name: client})

      for path <- ["/big-event", "/big-id"] do
        assert {:ok, stream} =
                 AB.HTTPC.stream_sse(
                   [method: :get, url: info.url <> path],
                   client: client,
                   max_buffered_items: 256,
                   max_buffered_bytes: 1_024
                 )

        assert {:error, %Error{type: :overload, reason: :stream_buffer_overflow}, _partial} =
                 Stream.collect(stream)
      end
    end

    test "timed-out Stream.next/2 on a busy worker with buffered events does not discard events" do
      test_pid = self()

      {_server, info} =
        start_server(
          scheme: :http,
          handler: fn _req ->
            {:stream, 200, [{"content-type", "text/event-stream"}],
             [
               {:chunk, "data: first\n\ndata: second\n\n"},
               {:await, test_pid, :hold_buffered},
               :done
             ]}
          end
        )

      client = client_name(:busy_timeout)
      start_supervised!({Supervisor, name: client})

      assert {:ok, stream} =
               AB.HTTPC.stream_sse([method: :get, url: info.url <> "/buf"], client: client)

      assert_receive {:server_ready, :hold_buffered, conn_pid}, 2_000
      assert :ok = await_queue_len(stream.pid, 2, 2_000)

      :sys.suspend(stream.pid)
      assert {:error, %Error{type: :timeout, reason: :consumer_timeout}} = Stream.next(stream, 20)
      :sys.resume(stream.pid)

      assert {:event, %Event{data: "first"}} = Stream.next(stream, 5_000)
      assert {:event, %Event{data: "second"}} = Stream.next(stream, 5_000)
      send(conn_pid, {:continue, :hold_buffered})
      assert :done == Stream.next(stream, 5_000)
    end

    test "recovers both buffered requests and SSE streams after simulated host sleep (W7)" do
      test_pid = self()

      {_server, info} =
        start_server(
          scheme: :http,
          handler: fn req ->
            send(test_pid, {:w7_conn, req.path, req.conn_id})

            case req.path do
              "/warm" ->
                {:keep_alive_then_drop, 200, [], "warm", test_pid, :stream_w7_drop}

              "/stall" ->
                {:stream, 200, [{"content-type", "text/event-stream"}],
                 [
                   {:chunk, "data: before-sleep\n\n"},
                   {:await, test_pid, :w7_stall},
                   :done
                 ]}

              "/resume-http" ->
                {:response, 200, [], "resumed-http"}

              "/resume-sse" ->
                {:stream, 200, [{"content-type", "text/event-stream"}],
                 [{:chunk, "data: resumed-sse\n\n"}, :done]}
            end
          end
        )

      clock_pid = start_supervised!({Clock.Test, monotonic_ms: 0}, id: :w7_stream_clock)
      clock = Clock.Test.clock(clock_pid)
      client = client_name(:w7_stream_resume)

      start_supervised!(
        {Supervisor,
         name: client,
         clock: clock,
         chunk_timeout: 1_000,
         conn_max_idle_time: 30_000,
         circuit_breaker: [failure_threshold: 5],
         retry: [mode: :never]}
      )

      # Open a live SSE stream that will stall across sleep.
      assert {:ok, stalled} =
               AB.HTTPC.stream_sse([method: :get, url: info.url <> "/stall"], client: client)

      assert_receive {:w7_conn, "/stall", _c_stall}
      assert_receive {:server_ready, :w7_stall, stall_conn}, 2_000
      assert {:event, %Event{data: "before-sleep"}} = Stream.next(stalled)
      assert :ok = Clock.Test.await_pending(clock, 1)

      # Populate a separate idle keep-alive socket in the pool before sleep.
      assert {:ok, %Response{status: 200, body: "warm"}} =
               AB.HTTPC.get(info.url <> "/warm", client: client)

      assert_receive {:w7_conn, "/warm", c_warm}
      assert_receive {:server_keep_alive_idle, :stream_w7_drop, idle_conn}, 2_000

      # Simulate sleep and resume: wall jump, NAT drop of idle socket, and chunk timeout.
      {:ok, w7_cfg} = Supervisor.fetch_config(client)
      assert {:ok, w7_pool_pid} = Finch.find_pool(w7_cfg.finch, Finch.Pool.new(info.url))
      :ok = Clock.Test.jump(clock, 3_600_000)
      send(idle_conn, {:drop_idle, :stream_w7_drop})
      assert_receive {:idle_dropped, :stream_w7_drop}, 2_000
      assert :ok = await_pool_idle_cleared(w7_pool_pid, 2_000)

      next_task =
        Task.Supervisor.async_nolink(AB.Observe.TaskSupervisor, fn ->
          Stream.next(stalled, 5_000)
        end)

      :ok = Clock.Test.advance(clock, 1_000)

      assert {:error, %Error{type: :timeout, reason: :chunk_timeout}} =
               Task.await(next_task, 5_000)

      send(stall_conn, {:drop, :w7_stall})

      # Both a non-retryable POST and a fresh SSE stream must reconnect cleanly after resume.
      assert {:ok, %Response{status: 200, body: "resumed-http", attempts: 1}} =
               AB.HTTPC.post(info.url <> "/resume-http", client: client, body: "after-sleep")

      assert_receive {:w7_conn, "/resume-http", c_http}
      assert c_http != c_warm

      assert {:ok, resumed_stream} =
               AB.HTTPC.stream_sse(
                 [method: :post, url: info.url <> "/resume-sse", body: "go"],
                 client: client
               )

      assert_receive {:w7_conn, "/resume-sse", c_sse}
      assert c_sse != c_warm
      assert {:ok, [%Event{data: "resumed-sse"}]} = Stream.collect(resumed_stream)
      assert {:ok, 0} == AB.HTTPC.in_flight(info.url, client: client)
    end

    test "records Retry-After on partial dropped 429 stream and preserves delays above 24 hours" do
      {drop_server, drop_info} =
        start_server(
          scheme: :http,
          handler: fn _req ->
            {:stream, 429, [{"retry-after", "120"}], [{:chunk, "err-part"}, :drop]}
          end
        )

      clock_pid = start_supervised!({Clock.Test, monotonic_ms: 0}, id: :stream_ra_clock)
      clock = Clock.Test.clock(clock_pid)
      client = client_name(:stream_partial_429)
      start_supervised!({Supervisor, name: client, clock: clock})

      assert {:error, %Error{type: :transport}} =
               AB.HTTPC.stream_sse([method: :post, url: drop_info.url <> "/s1"], client: client)

      assert {:error, %Error{type: :rate_limited, retry_after_ms: 120_000}} =
               AB.HTTPC.stream_sse([method: :post, url: drop_info.url <> "/s2"], client: client)

      assert 1 == TestServer.request_count(drop_server)

      {long_server, long_info} =
        start_server(
          scheme: :http,
          handler: fn _req ->
            {:response, 429, [{"retry-after", "172800"}], "wait 48h"}
          end
        )

      assert {:error, %Error{type: :http_status, status: 429, retry_after_ms: 172_800_000}} =
               AB.HTTPC.stream_sse([method: :post, url: long_info.url <> "/s1"], client: client)

      assert {:error, %Error{type: :rate_limited, retry_after_ms: 172_800_000}} =
               AB.HTTPC.stream_sse([method: :post, url: long_info.url <> "/s2"], client: client)

      assert 1 == TestServer.request_count(long_server)
    end

    test "SSE error event with fail_on_error_event: false still re-opens a half-open breaker" do
      err_payload =
        JSON.encode!(%{
          "type" => "error",
          "error" => %{"type" => "overloaded_error", "message" => "Overloaded"}
        })

      {_server, info} =
        start_server(
          scheme: :http,
          handler: fn _req ->
            {:stream, 200, [{"content-type", "text/event-stream"}],
             [{:chunk, "event: error\ndata: " <> err_payload <> "\n\n"}, :done]}
          end
        )

      clock_pid = start_supervised!({Clock.Test, monotonic_ms: 0}, id: :sse_err_data_cb_clock)
      clock = Clock.Test.clock(clock_pid)
      client = client_name(:sse_err_data_cb)

      start_supervised!(
        {Supervisor,
         name: client,
         clock: clock,
         circuit_breaker: [failure_threshold: 1, open_timeout_ms: 2_000]}
      )

      {:ok, cfg} = Supervisor.fetch_config(client)
      {:ok, cb} = CircuitBreaker.ensure_started(cfg, info.host_key)
      {:ok, :pass} = CircuitBreaker.allow(cb)
      :ok = CircuitBreaker.record_failure(cb)
      :ok = Clock.Test.advance(clock, 2_000)
      assert :half_open == CircuitBreaker.state(cb)

      assert {:ok, stream} =
               AB.HTTPC.stream_sse(
                 [method: :post, url: info.url <> "/err-data"],
                 client: client,
                 fail_on_error_event: false
               )

      assert {:ok, [err_evt]} = Stream.collect(stream)
      assert Event.error?(err_evt)
      assert :open == CircuitBreaker.state(cb)
    end
  end

  defp await_pending_upstream(pid, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_await_pending_upstream(pid, deadline)
  end

  defp do_await_pending_upstream(pid, deadline) do
    if :sys.get_state(pid).pending_upstream != nil do
      :ok
    else
      if System.monotonic_time(:millisecond) >= deadline do
        :timeout
      else
        receive do
        after
          5 -> do_await_pending_upstream(pid, deadline)
        end
      end
    end
  end

  defp await_pool_idle_cleared(pool_pid, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_await_pool_idle_cleared(pool_pid, deadline)
  end

  defp do_await_pool_idle_cleared(pool_pid, deadline) do
    if not has_open_mint_conn?(:sys.get_state(pool_pid, 1_000)) do
      :ok
    else
      if System.monotonic_time(:millisecond) >= deadline do
        :timeout
      else
        receive do
        after
          5 -> do_await_pool_idle_cleared(pool_pid, deadline)
        end
      end
    end
  end

  defp has_open_mint_conn?(%Mint.HTTP1{state: :open}), do: true

  defp has_open_mint_conn?(tuple) when is_tuple(tuple) do
    tuple |> Tuple.to_list() |> Enum.any?(&has_open_mint_conn?/1)
  end

  defp has_open_mint_conn?(list) when is_list(list) do
    Enum.any?(list, &has_open_mint_conn?/1)
  end

  defp has_open_mint_conn?(map) when is_map(map) and not is_struct(map) do
    map |> Map.values() |> Enum.any?(&has_open_mint_conn?/1)
  end

  defp has_open_mint_conn?(_other), do: false

  defp await_active_children(sup, target, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_await_active_children(sup, target, deadline)
  end

  defp do_await_active_children(sup, target, deadline) do
    if DynamicSupervisor.count_children(sup).active == target do
      :ok
    else
      if System.monotonic_time(:millisecond) >= deadline do
        :timeout
      else
        receive do
        after
          5 -> do_await_active_children(sup, target, deadline)
        end
      end
    end
  end

  defp await_queue_len(pid, target, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_await_queue_len(pid, target, deadline)
  end

  defp do_await_queue_len(pid, target, deadline) do
    if :sys.get_state(pid).queue_len >= target do
      :ok
    else
      if System.monotonic_time(:millisecond) >= deadline do
        :timeout
      else
        receive do
        after
          5 -> do_await_queue_len(pid, target, deadline)
        end
      end
    end
  end

  defp await_draining(pid, attempts) when attempts > 0 do
    if :sys.get_state(pid).phase == :draining do
      :ok
    else
      :erlang.yield()
      await_draining(pid, attempts - 1)
    end
  end

  defp await_draining(_pid, 0), do: :timeout

  defp await_in_flight(url, client, target, attempts) when attempts > 0 do
    case AB.HTTPC.in_flight(url, client: client) do
      {:ok, ^target} ->
        {:ok, target}

      _ ->
        receive do
        after
          5 -> await_in_flight(url, client, target, attempts - 1)
        end
    end
  end

  defp await_in_flight(url, client, _target, 0), do: AB.HTTPC.in_flight(url, client: client)
end
