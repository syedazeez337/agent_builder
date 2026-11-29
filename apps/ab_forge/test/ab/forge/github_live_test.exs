defmodule AB.Forge.GitHubLiveTest do
  use ExUnit.Case, async: false

  alias AB.Data.{ID, JSON}
  alias AB.Forge.{Error, PullRequest, Supervisor, Writer}
  alias AB.HTTPC.Response
  alias AB.Journal
  alias AB.Journal.{Disk, Run}

  @moduletag :live

  setup %{tmp_dir: tmp_dir} do
    repo = System.get_env("AB_FORGE_TEST_REPO")
    read_token = System.get_env("AB_FORGE_TEST_READ_TOKEN")
    write_token = System.get_env("AB_FORGE_TEST_TOKEN")

    if repo in [nil, ""] or read_token in [nil, ""] or write_token in [nil, ""] do
      raise "Live forge test requires AB_FORGE_TEST_REPO, AB_FORGE_TEST_READ_TOKEN, " <>
              "and AB_FORGE_TEST_TOKEN"
    end

    suffix = System.unique_integer([:positive])
    read_key = :"live_read_token_#{suffix}"
    write_key = :"live_write_token_#{suffix}"
    Application.put_env(:ab_forge, read_key, read_token)
    Application.put_env(:ab_forge, write_key, write_token)

    on_exit(fn ->
      Application.delete_env(:ab_forge, read_key)
      Application.delete_env(:ab_forge, write_key)
    end)

    client_name = Module.concat(__MODULE__, :"LiveClient_#{suffix}")

    start_supervised!(
      {Supervisor, name: client_name, read_token_source: {:app_env, :ab_forge, read_key}}
    )

    writer =
      start_supervised!(
        {Writer,
         client: client_name, token_source: {:app_env, :ab_forge, write_key}, owner: self()}
      )

    run = %Run{id: ID.new!("run"), created_at_ms: System.system_time(:millisecond)}
    {:ok, {journal, _stored}} = Journal.open(Disk, [root: tmp_dir], run, 5_000)

    on_exit(fn ->
      _ = Journal.close(journal, 5_000)
    end)

    {:ok,
     %{client: client_name, writer: writer, repo: repo, token: write_token, journal: journal}}
  end

  @tag :tmp_dir
  test "refuses merge with :head_mismatch after a real commit moves the PR head", %{
    client: client,
    writer: writer,
    repo: repo,
    token: token,
    journal: journal
  } do
    pr_number =
      case System.get_env("AB_FORGE_TEST_PR") do
        nil -> 1
        raw -> String.to_integer(raw)
      end

    assert {:ok, %PullRequest{number: ^pr_number, state: :open, head_sha: old_sha, head_ref: ref}} =
             AB.Forge.get_pull_request(repo, pr_number, client: client)

    assert is_binary(old_sha) and old_sha != ""
    assert is_binary(ref) and ref != ""

    new_sha = push_empty_commit!(repo, ref, old_sha, token)
    assert new_sha != old_sha

    intent_id = ID.new!("eff")

    assert {:error, %Error{type: :head_mismatch}} =
             AB.Forge.merge_pull_request(writer, repo, pr_number, old_sha,
               journal: journal,
               intent_id: intent_id
             )

    assert {:ok, %PullRequest{state: :open, merged: false, head_sha: ^new_sha}} =
             AB.Forge.get_pull_request(repo, pr_number, client: client)
  end

  defp push_empty_commit!(repo, head_ref, parent_sha, token) do
    headers = [
      {"accept", "application/vnd.github+json"},
      {"authorization", "Bearer " <> token},
      {"user-agent", "agent-builder-forge-live-test/0.1"},
      {"x-github-api-version", "2022-11-28"}
    ]

    base = "https://api.github.com/repos/#{repo}"

    {:ok, %Response{status: 200, body: commit_body}} =
      AB.HTTPC.request(method: :get, url: "#{base}/git/commits/#{parent_sha}", headers: headers)

    {:ok, %{"tree" => %{"sha" => tree_sha}}} = JSON.decode_object(commit_body)

    {:ok, %Response{status: 201, body: created_body}} =
      AB.HTTPC.request(
        method: :post,
        url: "#{base}/git/commits",
        headers: headers,
        json: %{
          "message" => "ab_forge live head-movement test",
          "tree" => tree_sha,
          "parents" => [parent_sha]
        }
      )

    {:ok, %{"sha" => new_sha}} = JSON.decode_object(created_body)

    {:ok, %Response{status: 200}} =
      AB.HTTPC.request(
        method: :patch,
        url: "#{base}/git/refs/heads/#{head_ref}",
        headers: headers,
        json: %{"sha" => new_sha}
      )

    new_sha
  end
end
