defmodule AB.Forge.GitHubTest do
  use ExUnit.Case, async: true

  alias AB.Data.ID

  alias AB.Forge.{
    CheckRun,
    CombinedStatus,
    Comment,
    Effects,
    Error,
    GitHub,
    MergeResult,
    Page,
    PullRequest,
    Supervisor,
    Writer
  }

  alias AB.Forge.Test.FakeGitHub
  alias AB.Journal
  alias AB.Journal.{Disk, EffectIntent, EffectOutcome, OperatorHold, Record, Run}
  alias AB.Observe.Chaos
  alias AB.Observe.Clock
  alias AB.Observe.Clock.Test, as: TestClock
  alias AB.Observe.Telemetry.Collector

  @read_token "ghp_test_read_token_secret_0001"
  @write_token "ghp_test_write_token_secret_0002"

  defmodule FailingSyncBackend do
    @moduledoc false

    def open(_config, run, _timeout), do: {:ok, {:handle, run}}
    def read(_handle, _from, _limit, _timeout), do: {:ok, []}
    def record_intent(_handle, _intent, _timeout), do: {:ok, :recorded}
    def sync(_handle, _timeout), do: {:error, :enospc}
    def close(_handle, _timeout), do: {:ok, :closed}
  end

  defmodule FailOutcomeSyncBackend do
    @moduledoc false

    alias AB.Journal.Disk

    def open(config, run, timeout) do
      case Disk.open(config, run, timeout) do
        {:ok, {disk_handle, stored}} ->
          {:ok, {{disk_handle, :atomics.new(1, signed: false)}, stored}}

        error ->
          error
      end
    end

    def read({disk_handle, _counter}, from, limit, timeout),
      do: Disk.read(disk_handle, from, limit, timeout)

    def record_intent({disk_handle, _counter}, intent, timeout),
      do: Disk.record_intent(disk_handle, intent, timeout)

    # Simulate an unsynced outcome buffer that is lost if outcome sync fails.
    def record_outcome({_disk_handle, _counter}, _outcome, _timeout), do: {:ok, :buffered}

    def sync({disk_handle, counter}, timeout) do
      case :atomics.add_get(counter, 1, 1) do
        1 -> Disk.sync(disk_handle, timeout)
        _ -> {:error, :enospc}
      end
    end

    def close({disk_handle, _counter}, timeout), do: Disk.close(disk_handle, timeout)
  end

  defmodule GetOnlyHTTPC do
    @moduledoc false

    def request([{:method, :get} | _rest], _opts) do
      {:ok, %AB.HTTPC.Response{status: 200, headers: %{}, body: "{}"}}
    end
  end

  defp put_temp_token(token) do
    key = :"forge_test_tok_#{System.unique_integer([:positive])}"
    Application.put_env(:ab_forge, key, token)
    on_exit(fn -> Application.delete_env(:ab_forge, key) end)
    {:app_env, :ab_forge, key}
  end

  defp start_stack(handler, opts \\ []) do
    suffix = System.unique_integer([:positive])
    {httpc_retry, forge_extra} = Keyword.pop(opts, :httpc_retry, mode: :never)
    {monotonic_ms, forge_extra} = Keyword.pop(forge_extra, :monotonic_ms, -500_000_000)
    {writer_start_timeout, forge_extra} = Keyword.pop(forge_extra, :writer_start_timeout, 1_000)
    {writer_max_in_flight, forge_extra} = Keyword.pop(forge_extra, :writer_max_in_flight, 16)

    server = start_supervised!({FakeGitHub, handler: handler}, id: {:fake_github, suffix})

    clock_pid =
      start_supervised!({TestClock, monotonic_ms: monotonic_ms}, id: {:test_clock, suffix})

    clock = TestClock.clock(clock_pid)
    httpc_name = Module.concat(__MODULE__, :"HTTPC_#{suffix}")
    forge_name = Module.concat(__MODULE__, :"Forge_#{suffix}")
    read_source = put_temp_token(@read_token)
    write_source = put_temp_token(@write_token)

    start_supervised!(
      {AB.HTTPC.Supervisor,
       name: httpc_name,
       clock: clock,
       retry: httpc_retry,
       request_timeout: 5_000,
       receive_timeout: 5_000}
    )

    forge_opts =
      Keyword.merge(
        [
          name: forge_name,
          base_url: FakeGitHub.base_url(server),
          httpc: AB.HTTPC,
          httpc_client: httpc_name,
          clock: clock,
          read_token_source: read_source,
          max_pages: 5,
          max_rate_limit_wait_ms: 10_000,
          max_rate_limit_retries: 2
        ],
        forge_extra
      )

    start_supervised!({Supervisor, forge_opts})

    writer =
      start_supervised!(
        {Writer,
         client: forge_name,
         token_source: write_source,
         owner: self(),
         max_in_flight: writer_max_in_flight,
         start_timeout: writer_start_timeout},
        id: {:forge_writer, suffix}
      )

    %{
      server: server,
      clock: clock,
      client: forge_name,
      writer: writer,
      httpc_client: httpc_name
    }
  end

  defp open_test_journal(tmp_dir) do
    run = %Run{id: ID.new!("run"), created_at_ms: System.system_time(:millisecond)}
    {:ok, {journal, _stored}} = Journal.open(Disk, [root: tmp_dir], run, 5_000)

    on_exit(fn ->
      _ = Journal.close(journal, 5_000)
    end)

    {journal, run}
  end

  describe "read operations and pagination" do
    test "get_pull_request returns state, head SHA, base, and mergeable with proper headers" do
      handler = fn req ->
        assert req.method == "GET"
        assert req.path == "/repos/acme/demo/pulls/42"

        {200, [],
         %{
           "number" => 42,
           "state" => "open",
           "merged" => false,
           "mergeable" => true,
           "mergeable_state" => "clean",
           "title" => "Fix widget",
           "body" => "Details",
           "html_url" => "https://github.com/acme/demo/pull/42",
           "draft" => false,
           "head" => %{"sha" => "abc123def456", "ref" => "feat/widget"},
           "base" => %{"ref" => "main"}
         }}
      end

      %{server: server, client: client} = start_stack(handler)

      assert {:ok, %PullRequest{} = pr} =
               AB.Forge.get_pull_request("acme/demo", 42, client: client)

      assert pr.number == 42
      assert pr.state == :open
      assert pr.merged == false
      assert pr.head_sha == "abc123def456"
      assert pr.head_ref == "feat/widget"
      assert pr.base_ref == "main"
      assert pr.mergeable == true
      assert pr.mergeable_state == "clean"

      [req] = FakeGitHub.requests(server)
      assert req.headers["authorization"] == "Bearer #{@read_token}"
      assert req.headers["accept"] == "application/vnd.github+json"
      assert req.headers["x-github-api-version"] == "2022-11-28"
    end

    test "list_check_runs and get_combined_status expose truncation and follow relative links" do
      handler = fn req ->
        case {req.path, req.query} do
          {"/repos/acme/demo/commits/sha111/check-runs", "per_page=100"} ->
            {200, [{"link", ~s(<?page=2>; rel="next")}],
             %{
               "total_count" => 3,
               "check_runs" => [
                 %{
                   "id" => 1,
                   "name" => "ci-linux",
                   "status" => "completed",
                   "conclusion" => "success"
                 }
               ]
             }}

          {"/repos/acme/demo/commits/sha111/check-runs", "page=2"} ->
            {200, [{"link", ~s(<?page=3>; rel="next")}],
             %{
               "total_count" => 3,
               "check_runs" => [
                 %{
                   "id" => 2,
                   "name" => "ci-windows",
                   "status" => "completed",
                   "conclusion" => "success"
                 }
               ]
             }}

          {"/repos/acme/demo/commits/sha111/check-runs", "page=3"} ->
            {200, [],
             %{
               "total_count" => 3,
               "check_runs" => [
                 %{
                   "id" => 3,
                   "name" => "ci-macos",
                   "status" => "completed",
                   "conclusion" => "failure"
                 }
               ]
             }}

          {"/repos/acme/demo/commits/sha111/status", "per_page=100"} ->
            {200, [{"link", ~s(<?page=2>; rel="next")}],
             %{
               "state" => "success",
               "sha" => "sha111",
               "total_count" => 2,
               "statuses" => [%{"id" => 10, "context" => "lint", "state" => "success"}]
             }}

          {"/repos/acme/demo/commits/sha111/status", "page=2"} ->
            {200, [],
             %{
               "state" => "success",
               "sha" => "sha111",
               "total_count" => 2,
               "statuses" => [%{"id" => 11, "context" => "audit", "state" => "success"}]
             }}
        end
      end

      %{client: client} = start_stack(handler)

      assert {:ok,
              %Page{
                items: [%CheckRun{id: 1, name: "ci-linux"}, %CheckRun{id: 2, name: "ci-windows"}],
                pages_fetched: 2,
                truncated?: true
              }} =
               AB.Forge.list_check_runs({"acme", "demo"}, "sha111", client: client, max_pages: 2)

      assert {:ok, %Page{items: all_runs, pages_fetched: 3, truncated?: false}} =
               AB.Forge.list_check_runs({"acme", "demo"}, "sha111", client: client, max_pages: 5)

      assert length(all_runs) == 3

      assert {:ok, %CombinedStatus{statuses: [s1], pages_fetched: 1, truncated?: true}} =
               AB.Forge.get_combined_status({"acme", "demo"}, "sha111",
                 client: client,
                 max_pages: 1
               )

      assert s1.context == "lint"

      assert {:ok, %CombinedStatus{statuses: statuses, pages_fetched: 2, truncated?: false}} =
               AB.Forge.get_combined_status({"acme", "demo"}, "sha111", client: client)

      assert Enum.map(statuses, & &1.context) == ["lint", "audit"]
    end

    test "list_comments resolves query-relative Link headers and rejects cross-origin links" do
      handler = fn req ->
        case {req.path, req.query} do
          {"/repos/acme/demo/issues/7/comments", "per_page=100"} ->
            {200, [{"link", ~s(<?page=2>; rel="next")}], [%{"id" => 1, "body" => "first"}]}

          {"/repos/acme/demo/issues/7/comments", "page=2"} ->
            {200, [], [%{"id" => 2, "body" => "second"}]}

          {"/repos/acme/demo/issues/8/comments", _} ->
            {200, [{"link", ~s(<https://evil.example/comments?page=2>; rel="next")}],
             [%{"id" => 1, "body" => "evil"}]}
        end
      end

      %{client: client} = start_stack(handler)

      assert {:ok, %Page{items: [%Comment{id: 1}, %Comment{id: 2}], truncated?: false}} =
               AB.Forge.list_comments("acme/demo", 7, client: client)

      assert {:error,
              %Error{
                type: :malformed_response,
                reason: {:invalid_pagination_link, :cross_origin_link}
              }} =
               AB.Forge.list_comments("acme/demo", 8, client: client)
    end
  end

  describe "mandatory journal, sync durability, and secret redaction" do
    @tag :tmp_dir
    test "writes refuse missing journal or missing intent_id without making HTTP requests", %{
      tmp_dir: tmp_dir
    } do
      {journal, _run} = open_test_journal(tmp_dir)
      %{server: server, writer: writer} = start_stack(fn _req -> {200, [], %{}} end)

      assert {:error, %Error{type: :invalid_input, reason: :journal_required}} =
               AB.Forge.merge_pull_request(writer, "acme/demo", 1, "sha1",
                 intent_id: ID.new!("eff")
               )

      assert {:error, %Error{type: :invalid_input, reason: :intent_id_required}} =
               AB.Forge.create_comment(writer, "acme/demo", 1, "hi", journal: journal)

      assert {:error, %Error{type: :invalid_input, reason: :journal_required}} =
               AB.Forge.create_pull_request(
                 writer,
                 "acme/demo",
                 %{title: "t", head: "a", base: "main"},
                 intent_id: ID.new!("eff")
               )

      assert FakeGitHub.requests(server) == []
      assert {:ok, []} = Journal.read(journal, 1, 10, 5_000)
    end

    test "journal sync failure before dispatch sends zero HTTP requests" do
      run = %Run{id: ID.new!("run"), created_at_ms: System.system_time(:millisecond)}
      {:ok, {failing_journal, _}} = Journal.open(FailingSyncBackend, [], run, 5_000)
      %{server: server, writer: writer} = start_stack(fn _req -> {200, [], %{}} end)

      assert {:error, %Error{type: :journal_error, reason: {:record_intent_failed, :enospc}}} =
               AB.Forge.merge_pull_request(writer, "acme/demo", 1, "sha1",
                 journal: failing_journal,
                 intent_id: ID.new!("eff")
               )

      assert FakeGitHub.requests(server) == []
    end

    @tag :tmp_dir
    test "outcome sync failure returns journal_error and leaves intent unresolved on reopen", %{
      tmp_dir: tmp_dir
    } do
      run = %Run{id: ID.new!("run"), created_at_ms: System.system_time(:millisecond)}
      {:ok, {journal, _}} = Journal.open(FailOutcomeSyncBackend, [root: tmp_dir], run, 5_000)
      intent_id = ID.new!("eff")

      handler = fn _req ->
        {200, [], %{"merged" => true, "sha" => "merged1", "message" => "ok"}}
      end

      %{writer: writer} = start_stack(handler)

      assert {:error, %Error{type: :journal_error, reason: {:record_outcome_failed, :enospc}}} =
               AB.Forge.merge_pull_request(writer, "acme/demo", 12, "sha12",
                 journal: journal,
                 intent_id: intent_id
               )

      assert {:ok, :closed} = Journal.close(journal, 5_000)
      assert {:ok, {reopened, _}} = Journal.open(Disk, [root: tmp_dir], run, 5_000)
      on_exit(fn -> _ = Journal.close(reopened, 5_000) end)

      assert {:ok, [{_seq, %EffectIntent{id: ^intent_id}}]} =
               Journal.list_unresolved(reopened, 1, 10, 5_000)
    end

    @tag :tmp_dir
    test "tokens never appear in telemetry, errors, or journal records", %{tmp_dir: tmp_dir} do
      {journal, _run} = open_test_journal(tmp_dir)
      ref = Collector.attach(AB.Forge.Telemetry.events())
      on_exit(fn -> Collector.detach(ref) end)

      handler = fn _req ->
        {401, [], %{"message" => "Bad credentials"}}
      end

      %{writer: writer} = start_stack(handler)

      assert {:error, %Error{type: :unauthorized} = err} =
               AB.Forge.create_comment(writer, "acme/demo", 1, "hi",
                 journal: journal,
                 intent_id: ID.new!("eff")
               )

      refute inspect(err) =~ @read_token
      refute inspect(err) =~ @write_token

      events = Collector.flush(ref)
      refute inspect(events) =~ @read_token
      refute inspect(events) =~ @write_token

      {:ok, records} = Journal.read(journal, 1, 50, 5_000)
      refute inspect(records) =~ @read_token
      refute inspect(records) =~ @write_token
    end
  end

  describe "merge guard (Done-when) and durable journaled writes" do
    @tag :tmp_dir
    test "merge_pull_request persists intent and outcome across journal close and reopen", %{
      tmp_dir: tmp_dir
    } do
      {journal, run} = open_test_journal(tmp_dir)
      intent_id = ID.new!("eff")

      handler = fn req ->
        assert req.method == "PUT"
        assert req.path == "/repos/acme/demo/pulls/12/merge"
        assert req.headers["authorization"] == "Bearer #{@write_token}"
        assert req.json["sha"] == "deadbeef1234"
        assert req.json["merge_method"] == "squash"

        {200, [],
         %{
           "merged" => true,
           "sha" => "merged9999",
           "message" => "Pull Request successfully merged"
         }}
      end

      %{writer: writer} = start_stack(handler)

      assert {:ok, %MergeResult{merged: true, sha: "merged9999"}} =
               AB.Forge.merge_pull_request(writer, "acme/demo", 12, "deadbeef1234",
                 merge_method: :squash,
                 journal: journal,
                 intent_id: intent_id
               )

      assert {:ok, :closed} = Journal.close(journal, 5_000)
      assert {:ok, {reopened, _}} = Journal.open(Disk, [root: tmp_dir], run, 5_000)
      on_exit(fn -> _ = Journal.close(reopened, 5_000) end)

      assert {:ok,
              [
                %Record{
                  kind: "effect_intent",
                  payload: %EffectIntent{
                    id: ^intent_id,
                    operation: "forge.github.merge_pull_request"
                  }
                },
                %Record{
                  kind: "effect_outcome",
                  payload: %EffectOutcome{intent_id: ^intent_id, status: :succeeded}
                }
              ]} = Journal.read(reopened, 1, 10, 5_000)

      assert {:error, %Error{type: :already_executed, intent_id: ^intent_id}} =
               AB.Forge.merge_pull_request(writer, "acme/demo", 12, "deadbeef1234",
                 journal: reopened,
                 intent_id: intent_id
               )
    end

    @tag :tmp_dir
    test "stateful head movement after review causes merge refusal with :head_mismatch", %{
      tmp_dir: tmp_dir
    } do
      {journal, _run} = open_test_journal(tmp_dir)
      pr_state = start_supervised!({Agent, fn -> %{head: "sha_reviewed_v1", merged: false} end})

      handler = fn req ->
        state = Agent.get(pr_state, & &1)

        case {req.method, req.path} do
          {"GET", "/repos/acme/demo/pulls/15"} ->
            {200, [],
             %{
               "number" => 15,
               "state" => if(state.merged, do: "closed", else: "open"),
               "merged" => state.merged,
               "head" => %{"sha" => state.head, "ref" => "feat/x"},
               "base" => %{"ref" => "main"}
             }}

          {"PUT", "/repos/acme/demo/pulls/15/merge"} ->
            if req.json["sha"] == state.head do
              Agent.update(pr_state, &%{&1 | merged: true})
              {200, [], %{"merged" => true, "sha" => "merge_commit"}}
            else
              {409, [], %{"message" => "Head branch was modified. Review and try again."}}
            end
        end
      end

      %{client: client, writer: writer} = start_stack(handler)

      assert {:ok, %PullRequest{state: :open, head_sha: "sha_reviewed_v1"}} =
               AB.Forge.get_pull_request("acme/demo", 15, client: client)

      Agent.update(pr_state, &%{&1 | head: "sha_moved_v2"})

      assert {:error, %Error{type: :head_mismatch, status: 409}} =
               AB.Forge.merge_pull_request(writer, "acme/demo", 15, "sha_reviewed_v1",
                 journal: journal,
                 intent_id: ID.new!("eff")
               )

      assert {:ok, %PullRequest{state: :open, merged: false, head_sha: "sha_moved_v2"}} =
               AB.Forge.get_pull_request("acme/demo", 15, client: client)

      handler_405 = fn _req -> {405, [], %{"message" => "Head branch was modified."}} end
      %{writer: writer_405} = start_stack(handler_405)

      assert {:error, %Error{type: :head_mismatch, status: 405}} =
               AB.Forge.merge_pull_request(writer_405, "acme/demo", 15, "sha_reviewed_v1",
                 journal: journal,
                 intent_id: ID.new!("eff")
               )
    end

    @tag :tmp_dir
    test "create_comment and create_pull_request survive journal reopen", %{tmp_dir: tmp_dir} do
      {journal, run} = open_test_journal(tmp_dir)
      comment_id = ID.new!("eff")
      pr_id = ID.new!("eff")

      handler = fn req ->
        case {req.method, req.path} do
          {"POST", "/repos/acme/demo/issues/9/comments"} ->
            {201, [], %{"id" => 501, "body" => req.json["body"], "user" => %{"login" => "bot"}}}

          {"POST", "/repos/acme/demo/pulls"} ->
            {201, [],
             %{
               "number" => 77,
               "state" => "open",
               "merged" => false,
               "title" => req.json["title"],
               "body" => req.json["body"],
               "head" => %{"sha" => "head77", "ref" => req.json["head"]},
               "base" => %{"ref" => req.json["base"]}
             }}
        end
      end

      %{writer: writer} = start_stack(handler)

      assert {:ok, %Comment{id: 501, body: comment_body}} =
               AB.Forge.create_comment(writer, "acme/demo", 9, "LGTM",
                 journal: journal,
                 intent_id: comment_id
               )

      assert comment_body =~ "LGTM"
      assert comment_body =~ Effects.marker(comment_id)

      assert {:ok, %PullRequest{number: 77, body: pr_body}} =
               AB.Forge.create_pull_request(
                 writer,
                 "acme/demo",
                 %{title: "Add feature", head: "feat/x", base: "main", body: "Summary"},
                 journal: journal,
                 intent_id: pr_id
               )

      assert pr_body =~ "Summary"
      assert pr_body =~ Effects.marker(pr_id)

      assert {:ok, :closed} = Journal.close(journal, 5_000)
      assert {:ok, {reopened, _}} = Journal.open(Disk, [root: tmp_dir], run, 5_000)
      on_exit(fn -> _ = Journal.close(reopened, 5_000) end)

      assert {:ok, records} = Journal.read(reopened, 1, 20, 5_000)

      assert Enum.any?(
               records,
               &match?(
                 %Record{kind: "effect_intent", payload: %EffectIntent{id: ^comment_id}},
                 &1
               )
             )

      assert Enum.any?(
               records,
               &match?(
                 %Record{
                   kind: "effect_outcome",
                   payload: %EffectOutcome{intent_id: ^comment_id, status: :succeeded}
                 },
                 &1
               )
             )

      assert Enum.any?(
               records,
               &match?(%Record{kind: "effect_intent", payload: %EffectIntent{id: ^pr_id}}, &1)
             )

      assert Enum.any?(
               records,
               &match?(
                 %Record{
                   kind: "effect_outcome",
                   payload: %EffectOutcome{intent_id: ^pr_id, status: :succeeded}
                 },
                 &1
               )
             )
    end
  end

  describe "rate limits (W4)" do
    test "429 with Retry-After waits via injectable clock and retries" do
      counter = :atomics.new(1, signed: false)

      handler = fn _req ->
        case :atomics.add_get(counter, 1, 1) do
          1 ->
            {429, [{"retry-after", "2"}], %{"message" => "rate limited"}}

          _ ->
            {200, [],
             %{
               "number" => 5,
               "state" => "open",
               "merged" => false,
               "head" => %{"sha" => "s5"}
             }}
        end
      end

      %{clock: clock, client: client} = start_stack(handler)
      {:ok, %{host_key: host_key}} = Supervisor.fetch_config(client)

      wait_ref =
        Collector.attach([[:ab, :forge, :rate_limit, :wait]],
          filter: fn {_ev, _m, meta} -> meta.host == host_key end
        )

      on_exit(fn -> Collector.detach(wait_ref) end)
      baseline = TestClock.pending(clock)

      task =
        Task.async(fn ->
          AB.Forge.get_pull_request("acme/demo", 5, client: client)
        end)

      assert {:ok, {[:ab, :forge, :rate_limit, :wait], %{wait_ms: 2_000}, _meta}} =
               Collector.next(wait_ref, 2_000)

      assert :ok = TestClock.await_pending(clock, baseline + 1, 2_000)
      :ok = TestClock.advance(clock, 2_000)

      assert {:ok, %PullRequest{number: 5, head_sha: "s5"}} = Task.await(task, 5_000)
      assert :atomics.get(counter, 1) == 2
    end

    test "403 secondary limit waits on Retry-After and defaults to 60s when absent" do
      counter = :atomics.new(1, signed: false)

      handler = fn _req ->
        case :atomics.add_get(counter, 1, 1) do
          1 ->
            {403, [{"retry-after", "3"}],
             %{"message" => "You have exceeded a secondary rate limit."}}

          _ ->
            {200, [],
             %{
               "number" => 6,
               "state" => "open",
               "merged" => false,
               "head" => %{"sha" => "s6"}
             }}
        end
      end

      %{clock: clock, client: client} = start_stack(handler)
      {:ok, %{host_key: host_key}} = Supervisor.fetch_config(client)

      wait_ref =
        Collector.attach([[:ab, :forge, :rate_limit, :wait]],
          filter: fn {_ev, _m, meta} -> meta.host == host_key end
        )

      on_exit(fn -> Collector.detach(wait_ref) end)
      baseline = TestClock.pending(clock)

      task =
        Task.async(fn ->
          AB.Forge.get_pull_request("acme/demo", 6, client: client)
        end)

      assert {:ok, {[:ab, :forge, :rate_limit, :wait], %{wait_ms: 3_000}, _meta}} =
               Collector.next(wait_ref, 2_000)

      assert :ok = TestClock.await_pending(clock, baseline + 1, 2_000)
      :ok = TestClock.advance(clock, 3_000)

      assert {:ok, %PullRequest{number: 6}} = Task.await(task, 5_000)
      assert :atomics.get(counter, 1) == 2

      # Without Retry-After, default 60s exceeds max_rate_limit_wait_ms (10s).
      no_hint_handler = fn _req ->
        {403, [{"x-ratelimit-remaining", "4999"}],
         %{"message" => "You have exceeded a secondary rate limit."}}
      end

      %{client: client_no_hint} = start_stack(no_hint_handler)

      assert {:error, %Error{type: :rate_limited, retry_after_ms: 60_000, retryable?: true}} =
               AB.Forge.get_pull_request("acme/demo", 6, client: client_no_hint)
    end

    test "returns :rate_limited immediately when Retry-After exceeds max_rate_limit_wait_ms" do
      handler = fn _req ->
        {429, [{"retry-after", "120"}], %{"message" => "too many requests"}}
      end

      %{client: client} = start_stack(handler, max_rate_limit_wait_ms: 5_000)

      assert {:error, %Error{type: :rate_limited, retry_after_ms: 120_000, retryable?: true}} =
               AB.Forge.get_pull_request("acme/demo", 1, client: client)
    end

    test "proactively waits when previous response returned x-ratelimit-remaining: 0" do
      counter = :atomics.new(1, signed: false)
      clock_pid = start_supervised!({TestClock, monotonic_ms: -100_000})
      clock = TestClock.clock(clock_pid)
      now_s = div(Clock.system_time(clock, :millisecond), 1_000)
      reset_s = now_s + 4

      handler = fn _req ->
        case :atomics.add_get(counter, 1, 1) do
          1 ->
            {200,
             [
               {"x-ratelimit-remaining", "0"},
               {"x-ratelimit-reset", Integer.to_string(reset_s)}
             ],
             %{"number" => 1, "state" => "open", "merged" => false, "head" => %{"sha" => "a1"}}}

          _ ->
            {200, [],
             %{"number" => 2, "state" => "open", "merged" => false, "head" => %{"sha" => "a2"}}}
        end
      end

      server = start_supervised!({FakeGitHub, handler: handler})
      suffix = System.unique_integer([:positive])
      httpc_name = Module.concat(__MODULE__, :"HTTPC_Proactive_#{suffix}")
      forge_name = Module.concat(__MODULE__, :"Forge_Proactive_#{suffix}")
      read_source = put_temp_token(@read_token)

      start_supervised!(
        {AB.HTTPC.Supervisor, name: httpc_name, clock: clock, retry: [mode: :never]}
      )

      start_supervised!(
        {Supervisor,
         name: forge_name,
         base_url: FakeGitHub.base_url(server),
         httpc: AB.HTTPC,
         httpc_client: httpc_name,
         clock: clock,
         read_token_source: read_source,
         max_rate_limit_wait_ms: 10_000}
      )

      assert {:ok, %PullRequest{number: 1}} =
               AB.Forge.get_pull_request("acme/demo", 1, client: forge_name)

      {:ok, %{host_key: host_key}} = Supervisor.fetch_config(forge_name)

      wait_ref =
        Collector.attach([[:ab, :forge, :rate_limit, :wait]],
          filter: fn {_ev, _m, meta} -> meta.host == host_key end
        )

      on_exit(fn -> Collector.detach(wait_ref) end)
      baseline = TestClock.pending(clock)

      task =
        Task.async(fn ->
          AB.Forge.get_pull_request("acme/demo", 2, client: forge_name)
        end)

      assert {:ok, {[:ab, :forge, :rate_limit, :wait], %{wait_ms: 4_000}, _meta}} =
               Collector.next(wait_ref, 2_000)

      assert :ok = TestClock.await_pending(clock, baseline + 1, 2_000)
      :ok = TestClock.advance(clock, 4_000)

      assert {:ok, %PullRequest{number: 2}} = Task.await(task, 5_000)
    end
  end

  describe "dropped connection, retry prevention, and reconciliation (W2, W3)" do
    @tag :tmp_dir
    test "dropped connection blocks repeats by both same intent_id and fresh intent_id", %{
      tmp_dir: tmp_dir
    } do
      {journal, _run} = open_test_journal(tmp_dir)
      merged_state = :atomics.new(1, signed: false)
      intent_id = ID.new!("eff")

      handler = fn req ->
        case {req.method, req.path} do
          {"PUT", "/repos/acme/demo/pulls/20/merge"} ->
            :atomics.put(merged_state, 1, 1)
            :drop

          {"POST", "/repos/acme/demo/issues/20/comments"} ->
            :drop

          {"GET", "/repos/acme/demo/pulls/20"} ->
            merged? = :atomics.get(merged_state, 1) == 1

            {200, [],
             %{
               "number" => 20,
               "state" => if(merged?, do: "closed", else: "open"),
               "merged" => merged?,
               "head" => %{"sha" => "expected_sha_20"}
             }}
        end
      end

      %{server: server, client: client, writer: writer} =
        start_stack(handler, httpc_retry: [mode: :idempotent, max_retries: 3])

      assert {:error, %Error{type: :unknown_outcome, intent_id: ^intent_id}} =
               AB.Forge.merge_pull_request(writer, "acme/demo", 20, "expected_sha_20",
                 journal: journal,
                 intent_id: intent_id
               )

      assert length(Enum.filter(FakeGitHub.requests(server), &(&1.method == "PUT"))) == 1

      # Repeating with the SAME intent_id refuses without sending a 2nd PUT.
      assert {:error, %Error{type: :reconciliation_required, intent_id: ^intent_id}} =
               AB.Forge.merge_pull_request(writer, "acme/demo", 20, "expected_sha_20",
                 journal: journal,
                 intent_id: intent_id
               )

      # Repeating the same merge target with a FRESH intent_id also refuses!
      assert {:error, %Error{type: :reconciliation_required, intent_id: ^intent_id}} =
               AB.Forge.merge_pull_request(writer, "acme/demo", 20, "expected_sha_20",
                 journal: journal,
                 intent_id: ID.new!("eff")
               )

      assert length(Enum.filter(FakeGitHub.requests(server), &(&1.method == "PUT"))) == 1

      # Same protection for dropped comments retried with a fresh intent_id.
      comment_id_1 = ID.new!("eff")

      assert {:error, %Error{type: :unknown_outcome, intent_id: ^comment_id_1}} =
               AB.Forge.create_comment(writer, "acme/demo", 20, "Please check",
                 journal: journal,
                 intent_id: comment_id_1
               )

      assert {:error, %Error{type: :reconciliation_required, intent_id: ^comment_id_1}} =
               AB.Forge.create_comment(writer, "Acme/Demo", 20, "Please check",
                 journal: journal,
                 intent_id: ID.new!("eff")
               )

      assert length(Enum.filter(FakeGitHub.requests(server), &(&1.method == "POST"))) == 1

      # Journal holds the ambiguous merge outcome.
      assert {:ok, holds} = Journal.list_operator_holds(journal, 1, 10, 5_000)

      merge_hold =
        Enum.find_value(holds, fn {_seq, %OperatorHold{intent: i, outcome: o}} ->
          if i.id == intent_id, do: {i, o}
        end)

      assert {hold_intent, %EffectOutcome{status: :ambiguous}} = merge_hold

      checker = AB.Forge.reconciliation_checker(client: client)
      assert :succeeded == checker.(hold_intent)

      :atomics.put(merged_state, 1, 0)
      assert :unknown == checker.(hold_intent)
    end

    @tag :tmp_dir
    test "AB.Journal.reconcile/3 holds open PR with moved head as operator hold", %{
      tmp_dir: tmp_dir
    } do
      {journal, _run} = open_test_journal(tmp_dir)
      found_comment_id = ID.new!("eff")
      missing_comment_id = ID.new!("eff")
      missing_pr_id = ID.new!("eff")
      moved_open_merge_id = ID.new!("eff")
      merged_other_sha_id = ID.new!("eff")

      found_marker = Effects.marker(found_comment_id)
      missing_comment_marker = Effects.marker(missing_comment_id)
      missing_pr_marker = Effects.marker(missing_pr_id)

      handler = fn req ->
        case {req.method, req.path} do
          {"GET", "/repos/acme/demo/issues/30/comments"} ->
            {200, [], [%{"id" => 1, "body" => "Posted\n\n#{found_marker}"}]}

          {"GET", "/repos/acme/demo/pulls"} ->
            {200, [], []}

          {"GET", "/repos/acme/demo/pulls/32"} ->
            {200, [],
             %{
               "number" => 32,
               "state" => "open",
               "merged" => false,
               "head" => %{"sha" => "sha32_moved"}
             }}

          {"GET", "/repos/acme/demo/pulls/33"} ->
            {200, [],
             %{
               "number" => 33,
               "state" => "closed",
               "merged" => true,
               "head" => %{"sha" => "sha33_different"}
             }}
        end
      end

      %{client: client} = start_stack(handler)

      intents = [
        %EffectIntent{
          id: found_comment_id,
          operation: "forge.github.create_comment",
          arguments: %{
            "owner" => "acme",
            "repo" => "demo",
            "pull_number" => 30,
            "idempotency_marker" => found_marker
          }
        },
        %EffectIntent{
          id: missing_comment_id,
          operation: "forge.github.create_comment",
          arguments: %{
            "owner" => "acme",
            "repo" => "demo",
            "pull_number" => 30,
            "idempotency_marker" => missing_comment_marker
          }
        },
        %EffectIntent{
          id: missing_pr_id,
          operation: "forge.github.create_pull_request",
          arguments: %{
            "owner" => "acme",
            "repo" => "demo",
            "head" => "feat/missing",
            "base" => "main",
            "idempotency_marker" => missing_pr_marker
          }
        },
        %EffectIntent{
          id: moved_open_merge_id,
          operation: "forge.github.merge_pull_request",
          arguments: %{
            "owner" => "acme",
            "repo" => "demo",
            "pull_number" => 32,
            "expected_head_sha" => "sha32_old"
          }
        },
        %EffectIntent{
          id: merged_other_sha_id,
          operation: "forge.github.merge_pull_request",
          arguments: %{
            "owner" => "acme",
            "repo" => "demo",
            "pull_number" => 33,
            "expected_head_sha" => "sha33_old"
          }
        }
      ]

      for intent <- intents do
        assert {:ok, _} = Journal.record_intent(journal, intent, 5_000)
      end

      assert {:ok, _seq} = Journal.sync(journal, 5_000)

      checker = GitHub.reconciliation_checker(client)
      assert {:ok, _seq} = Journal.reconcile(journal, checker, 5_000)

      assert {:ok, []} = Journal.list_unresolved(journal, 1, 10, 5_000)

      # Missing comment, missing PR, and open PR with moved head all stay on operator hold.
      # Only found_comment_id (:succeeded) and merged_other_sha_id (:failed) are resolved.
      assert {:ok, holds} = Journal.list_operator_holds(journal, 1, 10, 5_000)
      hold_ids = Enum.map(holds, fn {_seq, %OperatorHold{intent: i}} -> i.id end)

      assert Enum.sort(hold_ids) ==
               Enum.sort([missing_comment_id, missing_pr_id, moved_open_merge_id])
    end
  end

  describe "writer non-blocking resilience (B7, B8)" do
    @tag :tmp_dir
    test "suspended task supervisor does not freeze Writer or block in-flight writes", %{
      tmp_dir: tmp_dir
    } do
      {journal, _run} = open_test_journal(tmp_dir)
      test_pid = self()

      handler = fn req ->
        send(test_pid, {:handler_entered, self()})

        receive do
          :release ->
            {201, [], %{"id" => 101, "body" => req.json["body"], "user" => %{"login" => "bot"}}}
        after
          5_000 ->
            {500, [], %{"message" => "timed out"}}
        end
      end

      %{client: client, writer: writer} = start_stack(handler, writer_start_timeout: 150)
      {:ok, %{task_sup: task_sup}} = Supervisor.fetch_config(client)

      # Issue write 1 from owner using send_request so we can issue write 2 on the same Writer.
      req1 =
        :gen_server.send_request(
          writer,
          {:create_comment, "acme/demo", 1, "first",
           [journal: journal, intent_id: ID.new!("eff")]}
        )

      assert_receive {:handler_entered, handler_pid}, 2_000

      # Suspend the task supervisor while write 1 is in flight.
      :ok = :sys.suspend(task_sup)

      try do
        req2 =
          :gen_server.send_request(
            writer,
            {:create_comment, "acme/demo", 1, "second",
             [journal: journal, intent_id: ID.new!("eff")]}
          )

        # Write 1 still completes through the same Writer while task_sup is suspended.
        send(handler_pid, :release)
        assert {:reply, {:ok, %Comment{id: 101}}} = :gen_server.wait_response(req1, 2_000)

        # Write 2 hits the bounded start_timeout instead of hanging the Writer.
        assert {:reply, {:error, %Error{type: :overloaded, reason: :task_supervisor_timeout}}} =
                 :gen_server.wait_response(req2, 2_000)

        # Queued start message in task_sup mailbox uses MFA with token-source ref only.
        {:messages, queued} = task_sup |> Process.whereis() |> Process.info(:messages)

        start_specs = for {:"$gen_call", _from, {:start_child, spec}} <- queued, do: spec

        assert [spec] = start_specs
        assert {Task, :start_link, [Writer, :run_write_task, args]} = extract_start_mfa(spec)
        assert Enum.any?(args, &match?({:app_env, :ab_forge, _key}, &1))
        refute Enum.any?(args, &is_function/1)
        refute Enum.any?(args, &(&1 == @write_token))
      after
        :ok = :sys.resume(task_sup)
      end
    end

    @tag :tmp_dir
    test "transport FunctionClauseError is sanitized without crashing task or leaking token", %{
      tmp_dir: tmp_dir
    } do
      {journal, _run} = open_test_journal(tmp_dir)
      %{writer: writer} = start_stack(fn _req -> {200, [], %{}} end, httpc: GetOnlyHTTPC)
      intent_id = ID.new!("eff")

      assert {:error,
              %Error{
                type: :unknown_outcome,
                reason: {:transport_exception, FunctionClauseError},
                intent_id: ^intent_id
              } = err} =
               AB.Forge.create_comment(writer, "acme/demo", 1, "hi",
                 journal: journal,
                 intent_id: intent_id
               )

      refute inspect(err) =~ @write_token
    end

    @tag :tmp_dir
    test "overlapping writes to the same target with different intent IDs are serialized", %{
      tmp_dir: tmp_dir
    } do
      {journal, _run} = open_test_journal(tmp_dir)
      test_pid = self()

      handler = fn req ->
        send(test_pid, {:overlap_entered, self()})

        receive do
          :release ->
            {201, [], %{"id" => 201, "body" => req.json["body"], "user" => %{"login" => "bot"}}}
        after
          5_000 ->
            {500, [], %{"message" => "timed out"}}
        end
      end

      %{server: server, writer: writer} = start_stack(handler)

      req1 =
        :gen_server.send_request(
          writer,
          {:create_comment, "acme/demo", 5, "same body",
           [journal: journal, intent_id: ID.new!("eff")]}
        )

      assert_receive {:overlap_entered, handler_pid}, 2_000

      # Second overlapping write with different casing and a fresh intent_id is rejected.
      assert {:error,
              %Error{type: :reconciliation_required, reason: :concurrent_operation_in_flight}} =
               AB.Forge.create_comment(writer, "Acme/Demo", 5, "same body",
                 journal: journal,
                 intent_id: ID.new!("eff")
               )

      send(handler_pid, :release)
      assert {:reply, {:ok, %Comment{id: 201}}} = :gen_server.wait_response(req1, 2_000)
      assert length(FakeGitHub.requests(server)) == 1
    end

    @tag :tmp_dir
    test "timed-out task starts remain counted against max_in_flight until supervisor replies", %{
      tmp_dir: tmp_dir
    } do
      {journal, _run} = open_test_journal(tmp_dir)

      handler = fn req ->
        {201, [], %{"id" => 301, "body" => req.json["body"], "user" => %{"login" => "bot"}}}
      end

      %{server: server, client: client, writer: writer} =
        start_stack(handler, writer_max_in_flight: 1, writer_start_timeout: 100)

      {:ok, %{task_sup: task_sup}} = Supervisor.fetch_config(client)
      :ok = :sys.suspend(task_sup)

      try do
        assert {:error, %Error{type: :overloaded, reason: :task_supervisor_timeout}} =
                 AB.Forge.create_comment(writer, "acme/demo", 9, "req 1",
                   journal: journal,
                   intent_id: ID.new!("eff")
                 )

        # Slot is still occupied while task_sup has not replied.
        assert {:error, %Error{type: :overloaded, reason: :writer_overloaded}} =
                 AB.Forge.create_comment(writer, "acme/demo", 9, "req 2",
                   journal: journal,
                   intent_id: ID.new!("eff")
                 )
      after
        :ok = :sys.resume(task_sup)
      end

      # Wait for task_sup to drain the queued start and Writer to release the slot.
      _ = DynamicSupervisor.count_children(task_sup)
      await_writer_idle!(writer, 2_000)

      # Once resumed, task_sup replies, Writer kills the late task and releases the slot.
      assert {:ok, %Comment{id: 301}} =
               AB.Forge.create_comment(writer, "acme/demo", 9, "req 3",
                 journal: journal,
                 intent_id: ID.new!("eff")
               )

      # Only req 3 reached the server; late-started req 1 was killed before dispatch.
      assert length(FakeGitHub.requests(server)) == 1
    end
  end

  defp extract_start_mfa(%{start: mfa}), do: mfa
  defp extract_start_mfa(spec) when is_tuple(spec) and tuple_size(spec) >= 1, do: elem(spec, 0)

  defp await_writer_idle!(writer, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_await_writer_idle!(writer, deadline)
  end

  defp do_await_writer_idle!(writer, deadline) do
    state = :sys.get_state(writer)

    if map_size(state.starting) == 0 and map_size(state.in_flight) == 0 do
      :ok
    else
      if System.monotonic_time(:millisecond) >= deadline do
        flunk("writer did not release timed-out start slot before deadline")
      end

      receive do
      after
        5 -> do_await_writer_idle!(writer, deadline)
      end
    end
  end

  describe "bad input and malformed nested JSON responses (W9)" do
    @tag :tmp_dir
    test "malformed nested JSON never raises on reads or after a 201 write", %{tmp_dir: tmp_dir} do
      {journal, _run} = open_test_journal(tmp_dir)

      handler = fn req ->
        case {req.method, req.path} do
          {"GET", "/repos/acme/demo/pulls/1"} ->
            {200, [], "not-valid-json{{{"}

          {"GET", "/repos/acme/demo/pulls/2"} ->
            {200, [], %{"number" => 2, "state" => "open", "head" => 123, "base" => "scalar"}}

          {"POST", "/repos/acme/demo/issues/3/comments"} ->
            {201, [], %{"id" => 99, "body" => "ok", "user" => 123}}
        end
      end

      %{client: client, writer: writer} = start_stack(handler)

      assert {:error, %Error{type: :invalid_input}} =
               AB.Forge.get_pull_request("bad/repo/extra", 1, client: client)

      assert {:error, %Error{type: :invalid_input}} =
               AB.Forge.get_pull_request("acme/demo", 0, client: client)

      assert {:error, %Error{type: :malformed_response}} =
               AB.Forge.get_pull_request("acme/demo", 1, client: client)

      assert {:error, %Error{type: :malformed_response}} =
               AB.Forge.get_pull_request("acme/demo", 2, client: client)

      intent_id = ID.new!("eff")

      assert {:error, %Error{type: :unknown_outcome, intent_id: ^intent_id}} =
               AB.Forge.create_comment(writer, "acme/demo", 3, "hi",
                 journal: journal,
                 intent_id: intent_id
               )

      assert {:ok, [{_seq, %OperatorHold{intent: %EffectIntent{id: ^intent_id}}}]} =
               Journal.list_operator_holds(journal, 1, 10, 5_000)
    end
  end

  describe "supervision chaos (W1)" do
    test "AB.Forge.Supervisor converges under worker kills with concurrent load" do
      handler = fn _req ->
        {200, [{"x-ratelimit-remaining", "4999"}],
         %{"number" => 1, "state" => "open", "merged" => false, "head" => %{"sha" => "abc"}}}
      end

      %{client: client} = start_stack(handler)
      sup = Supervisor.supervisor_name(client)

      assert {:ok, report} =
               Chaos.run(sup,
                 kills: 3,
                 concurrency: 2,
                 load: fn ->
                   AB.Forge.get_pull_request("acme/demo", 1, client: client)
                 end
               )

      assert report.converged?
      assert report.root_alive?
    end
  end
end
