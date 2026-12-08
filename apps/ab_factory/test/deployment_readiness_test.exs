defmodule AB.Factory.DeploymentReadinessTest do
  use ExUnit.Case, async: true

  alias AB.Factory.{Doctor, Proof, Retrospective}

  test "Doctor.run/1 reports missing prerequisites clearly and passes when all env vars are valid" do
    bad = Doctor.run(%{})
    assert bad.ready? == false
    assert Enum.any?(bad.checks, &(&1.name == "checkout" and &1.status == :error))
    assert Enum.any?(bad.checks, &(&1.name == "forge_tokens" and &1.status == :error))
    assert Enum.any?(bad.checks, &(&1.name == "provider_models" and &1.status == :error))

    repo_root = Path.expand("../..", File.cwd!())

    # Same model family rejected
    same_family =
      Doctor.run(%{
        "AB_FACTORY_CHECKOUT" => repo_root,
        "AB_FACTORY_REPO" => "acme/demo",
        "AB_FACTORY_REMOTE" => "https://github.com/acme/demo.git",
        "AB_FACTORY_CHECK" => ~s(["git","--version"]),
        "AB_FORGE_READ_TOKEN" => "ghp_read_123456",
        "AB_FORGE_WRITE_TOKEN" => "ghp_write_123456",
        "OPENROUTER_API_KEY" => "sk-or-test-123456",
        "AB_FACTORY_WORKER_MODEL" => "deepseek/deepseek-v4.1",
        "AB_FACTORY_REVIEW_MODEL" => "deepseek/deepseek-v4.0"
      })

    assert same_family.ready? == false
    assert Enum.any?(same_family.checks, &(&1.name == "provider_models" and &1.status == :error))

    # Distinct model families pass
    good =
      Doctor.run(%{
        "AB_FACTORY_CHECKOUT" => repo_root,
        "AB_FACTORY_REPO" => "acme/demo",
        "AB_FACTORY_REMOTE" => "https://github.com/acme/demo.git",
        "AB_FACTORY_CHECK" => ~s(["git","--version"]),
        "AB_FORGE_READ_TOKEN" => "ghp_read_123456",
        "AB_FORGE_WRITE_TOKEN" => "ghp_write_123456",
        "OPENROUTER_API_KEY" => "sk-or-test-123456",
        "AB_FACTORY_WORKER_MODEL" => "deepseek/deepseek-v4.1",
        "AB_FACTORY_REVIEW_MODEL" => "anthropic/claude-sonnet-4"
      })

    assert good.ready? == true
    assert Enum.all?(good.checks, &(&1.status == :ok))
  end

  test "#123 & #125: Proof captures literal command output with secret redaction, and Retrospective extracts lessons" do
    tmp = Path.join(System.tmp_dir!(), "ab_proof_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf(tmp) end)

    secret = "sk-super-secret-token-99999"

    proof =
      Proof.new("issue-42", String.duplicate("b", 40))
      |> Proof.note("Verifying git version with secret #{secret}")
      |> Proof.exec("git", ["--version"], secrets: [secret])

    assert Proof.all_passed?(proof) == true
    md = Proof.to_markdown(proof)
    assert md =~ "git --version"
    assert md =~ "Exit status: `0`"
    refute md =~ secret

    proof_path = Path.join(tmp, "proof.md")
    assert {:ok, _} = Proof.save(proof, proof_path)
    assert File.exists?(proof_path)

    # Retrospective on a failed run produces concrete proposals and saves JSON + MD
    retro =
      Retrospective.analyze(
        %{id: "issue-42", phase: :failed, error: :test_failed, tier: "B"},
        proof
      )

    assert retro.outcome == :failed
    assert retro.friction_points != []
    assert retro.proposed_rule_updates != []
    assert {:ok, %{json: j, markdown: m}} = Retrospective.save(tmp, retro)
    assert File.exists?(j)
    assert File.exists?(m)
  end
end
