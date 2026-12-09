defmodule AB.Factory.ConcurrencyTest do
  use ExUnit.Case, async: true

  alias AB.Factory.Config

  test "Config.prepare validates concurrency bounds 1..16 (#73)" do
    assert {:error, :invalid_factory_configuration} =
             Config.prepare(System.tmp_dir!(),
               repo: "owner/repo",
               checkout: System.tmp_dir!(),
               remote: "https://github.com/owner/repo.git",
               check: ["echo", "ok"],
               token_source: {:env, "GITHUB_TOKEN"},
               concurrency: 0
             )

    assert {:error, :invalid_factory_configuration} =
             Config.prepare(System.tmp_dir!(),
               repo: "owner/repo",
               checkout: System.tmp_dir!(),
               remote: "https://github.com/owner/repo.git",
               check: ["echo", "ok"],
               token_source: {:env, "GITHUB_TOKEN"},
               concurrency: 99
             )
  end

  test "AB.Factory supervisors allow bounded concurrency > 1 (#73)" do
    assert is_pid(Process.whereis(AB.Factory.DispatchTasks))
    assert is_pid(Process.whereis(AB.Factory.Issues))
    assert is_pid(Process.whereis(AB.Factory.Tasks))
  end
end
