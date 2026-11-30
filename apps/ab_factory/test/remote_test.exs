defmodule AB.Factory.RemoteTest do
  use ExUnit.Case, async: true

  alias AB.Factory.{Exec, Remote}

  @remote "https://github.com/owner/repo.git"
  @head String.duplicate("a", 40)
  @ref "refs/heads/main"

  test "HTTPS credentials are scoped to the authorized Git launch" do
    argv = ["push", "--", @remote, "#{@head}:#{@ref}"]
    token = "fixture-write-value"
    {:ok, launch} = Exec.git_launch(File.cwd!(), argv, Remote.credential_config(@remote, token))
    {:ok, normal} = Exec.git_launch(File.cwd!(), ["status"], [])
    env = Map.new(launch.env)
    authorization = "Authorization: Basic " <> Base.encode64("x-access-token:" <> token)

    assert Enum.any?(0..(String.to_integer(env["GIT_CONFIG_COUNT"]) - 1), fn i ->
             env["GIT_CONFIG_KEY_#{i}"] == "http.#{@remote}.extraHeader" and
               env["GIT_CONFIG_VALUE_#{i}"] == authorization
           end)

    refute Enum.any?(launch.args, &String.contains?(&1, [token, authorization]))
    refute String.contains?(inspect(launch), [token, authorization])
    refute Enum.any?(normal.env, fn {_, value} -> value == authorization end)
    refute token in Map.values(System.get_env())
  end

  test "accepts a clean SSH host alias for the selected repo" do
    assert Remote.valid?("ssh://git@github-project/owner/repo.git", "owner", "repo")
    refute Remote.valid?("https://github-project/owner/repo.git", "owner", "repo")
    refute Remote.valid?("ssh://git@github-project/owner/other.git", "owner", "repo")
    refute Remote.valid?("ssh://git@-option/owner/repo.git", "owner", "repo")
  end

  test "reads the requested ref despite warnings before and after Git output" do
    rows = "Warning: host key added\r\n#{@head}\t#{@ref}\r\nremote: extra message\r\n"
    assert {:ok, @head} = Remote.parse_head(rows, @ref)
    assert {:error, :invalid_remote_head} = Remote.parse_head(rows, "refs/heads/other")
    assert {:error, :invalid_remote_head} = Remote.parse_head(rows <> "#{@head}\t#{@ref}", @ref)
  end

  test "the Windows quickstart installs its vault and invokes the factory SSH probe" do
    guide = File.read!(Path.expand("../../../docs/guide/quickstart.md", __DIR__))
    [setup, _usage] = String.split(guide, "Get-Secret NUMES_API_KEY", parts: 2)
    assert setup =~ "Install-Module Microsoft.PowerShell.SecretManagement -Scope CurrentUser"
    assert setup =~ "Install-Module Microsoft.PowerShell.SecretStore -Scope CurrentUser"
    assert setup =~ "mix ab.factory check-ssh"
  end
end
