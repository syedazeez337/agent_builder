defmodule AB.Tools.RedactTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.Data.ID
  alias AB.Tools.{Context, Policy, Redact}

  test "redacts context credentials, token patterns, and sensitive keys" do
    {:ok, role} = Policy.role(:worker)
    {:ok, actor} = Policy.new_actor("worker-1", role)

    {:ok, context} =
      Context.new(
        run_id: ID.new!("run"),
        actor: actor,
        credentials: %{
          model_api: "my-custom-api-secret-999",
          forge_read: "custom-forge-read-val"
        }
      )

    payload = %{
      "note" => "using my-custom-api-secret-999 and custom-forge-read-val",
      "github" => "token ghp_1234567890abcdefghijklmnop",
      "openai" => "key sk-proj_1234567890abcdefghijklmno",
      "aws" => "aws AKIAIOSFODNN7EXAMPLE",
      "header" => "Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9",
      "password" => "hunter2",
      "nested" => %{"api_key" => "plain-key-value", "safe" => "hello"}
    }

    redacted = Redact.redact(payload, context)
    serialized = inspect(redacted)

    refute String.contains?(serialized, "my-custom-api-secret-999")
    refute String.contains?(serialized, "custom-forge-read-val")
    refute String.contains?(serialized, "ghp_1234567890abcdefghijklmnop")
    refute String.contains?(serialized, "sk-proj_1234567890abcdefghijklmno")
    refute String.contains?(serialized, "AKIAIOSFODNN7EXAMPLE")
    refute String.contains?(serialized, "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9")
    refute String.contains?(serialized, "hunter2")
    refute String.contains?(serialized, "plain-key-value")

    assert redacted["nested"]["safe"] == "hello"
    assert redacted["password"] == "[REDACTED]"
  end

  test "redacts PEM private key blocks" do
    pem = """
    -----BEGIN RSA PRIVATE KEY-----
    MIIEowIBAAKCAQEAtokenbodyline1
    MIIEowIBAAKCAQEAtokenbodyline2
    -----END RSA PRIVATE KEY-----
    """

    result = Redact.redact_string("prefix " <> pem <> " suffix")
    refute String.contains?(result, "MIIEowIBAAKCAQEAtokenbodyline1")
    assert String.contains?(result, "[REDACTED]")
  end

  test "journal_safe bounds oversized and deeply nested payloads" do
    huge = %{
      "big" => String.duplicate("a", 10_000),
      "many" => Enum.to_list(1..500),
      "secret" => "top-secret-value"
    }

    safe = Redact.journal_safe(huge, ["top-secret-value"])
    assert is_map(safe)
    assert safe["secret"] == "[REDACTED]"
    assert byte_size(safe["big"]) <= 512
    assert {:ok, encoded} = AB.Data.JSON.encode(safe)
    assert byte_size(encoded) < 4_096
  end

  test "journal_safe drops non-string map keys without inspecting them" do
    secret = "secret-inside-tuple-key-999"

    payload = %{
      {:header, secret} => "value",
      :atom_key => "ignored",
      "ok" => "visible"
    }

    safe = Redact.journal_safe(payload, [secret])
    assert safe == %{"ok" => "visible"}
    refute String.contains?(inspect(safe), secret)
  end

  property "literal secrets never survive redact_string" do
    check all(
            prefix <- string(:alphanumeric, max_length: 20),
            secret <- string(:alphanumeric, min_length: 8, max_length: 32),
            suffix <- string(:alphanumeric, max_length: 20)
          ) do
      input = prefix <> secret <> suffix
      redacted = Redact.redact_string(input, [secret])
      refute String.contains?(redacted, secret)
      assert String.contains?(redacted, "[REDACTED]")
    end
  end
end
