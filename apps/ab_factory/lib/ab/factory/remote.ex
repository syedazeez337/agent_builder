defmodule AB.Factory.Remote do
  @moduledoc false

  alias AB.Factory.Exec
  alias AB.Forge.{Credentials, Supervisor}

  @spec valid?(String.t(), String.t(), String.t()) :: boolean()
  def valid?(remote, owner, repo) do
    expected_path = "/#{owner}/#{repo}.git"

    if String.valid?(remote) and not String.contains?(remote, [<<0>>, "\n", "\r"]) do
      case URI.new(remote) do
        {:ok,
         %URI{
           scheme: "ssh",
           userinfo: "git",
           port: nil,
           path: ^expected_path,
           host: host,
           query: nil,
           fragment: nil
         }}
        when is_binary(host) ->
          Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9._-]*\z/, host)

        {:ok,
         %URI{
           scheme: "https",
           host: "github.com",
           port: 443,
           path: ^expected_path,
           userinfo: nil,
           query: nil,
           fragment: nil
         }} ->
          true

        _ ->
          Path.type(remote) == :absolute and not String.contains?(remote, "://")
      end
    else
      false
    end
  end

  @spec https?(String.t()) :: boolean()
  def https?(remote), do: String.starts_with?(remote, "https://")

  @spec read(map(), [String.t()]) :: {:ok, binary()} | {:error, term()}
  def read(ctx, args) do
    if https?(ctx.remote) do
      with {:ok, %{read_token: token}} when is_binary(token) <-
             Supervisor.fetch_config(ctx.client.name) do
        Exec.git(ctx.checkout, args, config: credential_config(ctx.remote, token))
      else
        _ -> {:error, :missing_git_read_token}
      end
    else
      Exec.git(ctx.checkout, args)
    end
  end

  @spec push(map(), String.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def push(ctx, ref, commit, expected) do
    with {:ok, token} <-
           Credentials.resolve_source(:write_token, ctx.token_source, required: true),
         {:ok, _} <-
           Exec.git(
             ctx.checkout,
             [
               "push",
               "--porcelain",
               "--no-verify",
               "--no-follow-tags",
               "--recurse-submodules=no",
               "--force-with-lease=#{ref}:#{expected}",
               "--",
               ctx.remote,
               "#{commit}:#{ref}"
             ],
             config: credential_config(ctx.remote, token)
           ) do
      :ok
    else
      _ -> {:error, :effect_unconfirmed}
    end
  end

  @spec ssh_probe(String.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def ssh_probe(repo, checkout, remote) do
    with {:ok, {owner, name}} <- AB.Forge.Types.parse_repo(repo),
         {:ok, checkout} <- AB.Factory.Config.normalize(checkout),
         "ssh://" <> _ <- remote,
         true <- valid?(remote, owner, name),
         true <- is_nil(System.get_env("GIT_SSH")) and is_nil(System.get_env("GIT_SSH_VARIANT")),
         :ok <- direct(checkout),
         {:ok, _} <- Exec.git(checkout, ["ls-remote", "--refs", "--", remote]) do
      :ok
    else
      _ -> {:error, :ssh_probe_failed}
    end
  end

  @spec direct(String.t()) :: :ok | {:error, term()}
  def direct(checkout) do
    case Exec.git(checkout, [
           "config",
           "--name-only",
           "--get-regexp",
           "^url\\..*\\.(insteadof|pushinsteadof)$"
         ]) do
      {:error, {:command_exit, 1}} -> :ok
      {:ok, _} -> {:error, :remote_url_rewrite}
      {:error, _} = error -> error
    end
  end

  @spec credential_config(String.t(), String.t()) :: [{String.t(), String.t()}]
  def credential_config(remote, token) do
    [
      {"http.followRedirects", "false"},
      {"http.sslVerify", "true"},
      {"http.#{remote}.extraHeader", ""},
      {"http.#{remote}.extraHeader",
       "Authorization: Basic " <> Base.encode64("x-access-token:" <> token)}
    ]
  end

  @spec head(map(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def head(ctx, ref) do
    case read(ctx, ["ls-remote", "--refs", "--exit-code", "--", ctx.remote, ref]) do
      {:ok, raw} -> parse_head(raw, ref)
      {:error, {:command_exit, 2}} -> {:error, :ref_not_found}
      {:error, _} = error -> error
    end
  end

  @spec parse_head(binary(), String.t()) :: {:ok, String.t()} | {:error, :invalid_remote_head}
  def parse_head(output, ref) do
    # AB.Process merges stdout and stderr. Only an exact ref line is evidence.
    matches =
      for line <- :binary.split(output, ["\r\n", "\n"], [:global]),
          [oid, ^ref] <- [:binary.split(line, "\t", [:global])],
          Regex.match?(~r/\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/, oid),
          do: oid

    case matches do
      [oid] -> {:ok, oid}
      _ -> {:error, :invalid_remote_head}
    end
  end
end
