defmodule AB.Forge.CredentialsTest do
  use ExUnit.Case, async: true

  alias AB.Forge.{Credentials, Error, Supervisor, Writer}

  @read_secret "ghp_read_secret_token_1234567890"
  @write_secret "ghp_write_secret_token_abcdefghij"

  defp put_temp_env(token) do
    key = :"test_token_#{System.unique_integer([:positive])}"
    Application.put_env(:ab_forge, key, token)
    on_exit(fn -> Application.delete_env(:ab_forge, key) end)
    {:app_env, :ab_forge, key}
  end

  describe "validate_source/2 and resolve_source/3" do
    test "rejects raw binary tokens and closures so secrets never enter supervisor MFAs" do
      assert {:error,
              %Error{
                type: :invalid_input,
                reason: {:raw_token_forbidden_in_options, :write_token}
              } = err} =
               Credentials.validate_source(:write_token, @write_secret)

      refute err.message =~ @write_secret
      refute inspect(err) =~ @write_secret

      assert {:error,
              %Error{
                type: :invalid_input,
                reason: {:closure_token_source_forbidden, :write_token}
              }} =
               Credentials.validate_source(:write_token, fn -> {:ok, @write_secret} end)

      assert {:error,
              %Error{
                type: :invalid_input,
                reason: {:system_env_token_source_forbidden, :write_token}
              }} =
               Credentials.validate_source(:write_token, {:system_env, "GH_TOKEN"})
    end

    test "resolves app_env token sources without leaking bad token text" do
      good_source = put_temp_env(@read_secret)
      assert {:ok, @read_secret} = Credentials.resolve_source(:read_token, good_source)

      bad_source = put_temp_env("ghp_secret\r\nX-Injected: yes")

      assert {:error, %Error{type: :invalid_input} = err} =
               Credentials.resolve_source(:write_token, bad_source)

      refute err.message =~ "ghp_secret"
      refute inspect(err) =~ "ghp_secret"
    end
  end

  describe "child_spec validation, secret isolation, and owner-only enforcement" do
    test "Supervisor.child_spec rejects raw tokens, closures, and sub-60s secondary wait" do
      client_name = Module.concat(__MODULE__, :"Client_#{System.unique_integer([:positive])}")

      assert_raise ArgumentError, fn ->
        Supervisor.child_spec(name: client_name, read_token_source: @read_secret)
      end

      assert_raise ArgumentError, fn ->
        Supervisor.child_spec(name: client_name, read_token_source: fn -> @read_secret end)
      end

      assert_raise ArgumentError, fn ->
        Supervisor.child_spec(name: client_name, secondary_default_wait_ms: 0)
      end

      assert_raise ArgumentError, fn ->
        Supervisor.child_spec(name: client_name, secondary_default_wait_ms: 59_999)
      end

      read_source = put_temp_env(@read_secret)

      start_supervised!(
        {Supervisor,
         name: client_name, base_url: "http://127.0.0.1:4000", read_token_source: read_source}
      )

      {:ok, config} = Supervisor.fetch_config(client_name)
      refute Map.has_key?(config, :write_token)
      refute inspect(config) =~ @write_secret
    end

    test "Writer validates child_spec, hides token, and rejects non-owners" do
      client_name = Module.concat(__MODULE__, :"Writer_#{System.unique_integer([:positive])}")
      read_source = put_temp_env(@read_secret)
      write_source = put_temp_env(@write_secret)

      start_supervised!(
        {Supervisor,
         name: client_name, base_url: "http://127.0.0.1:4000", read_token_source: read_source}
      )

      assert_raise ArgumentError, fn ->
        Writer.child_spec(client: client_name, token_source: @write_secret)
      end

      assert_raise ArgumentError, fn ->
        Writer.child_spec(client: client_name, token_source: fn -> @write_secret end)
      end

      assert_raise ArgumentError, fn ->
        Writer.child_spec(client: client_name, token_source: {:system_env, "GH_TOKEN"})
      end

      spec = Writer.child_spec(client: client_name, token_source: write_source, owner: self())
      refute inspect(spec) =~ @write_secret

      writer = start_supervised!(spec)

      refute inspect(:sys.get_state(writer)) =~ @write_secret
      refute inspect(:sys.get_status(writer)) =~ @write_secret

      # A different process holding the writer pid is refused.
      non_owner_result =
        Task.async(fn ->
          AB.Forge.create_comment(writer, "acme/demo", 1, "hi", [])
        end)
        |> Task.await(5_000)

      assert {:error, %Error{type: :unauthorized, reason: :writer_owner_only}} = non_owner_result
    end
  end
end
