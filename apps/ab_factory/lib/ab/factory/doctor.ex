defmodule AB.Factory.Doctor do
  @moduledoc """
  Preflight deployment readiness checker for `ab_factory` (`mix ab.factory doctor`).

  Validates every prerequisite needed before deploying the factory against a
  real GitHub repository (checkout, git executable, remote/repo alignment,
  verification command, forge read/write credentials, and distinct-family
  worker/reviewer provider models) without ever printing secrets.
  """

  alias AB.Factory.{Config, Remote}
  alias AB.Platform.Executable

  @type check_item :: %{
          name: String.t(),
          status: :ok | :error,
          detail: String.t()
        }

  @type report :: %{
          ready?: boolean(),
          checks: [check_item()]
        }

  @doc "Runs all preflight deployment checks against `env` (defaults to host environment)."
  @spec run(map() | nil) :: report()
  def run(env \\ nil) do
    get = fn key -> if is_map(env), do: Map.get(env, key), else: System.get_env(key) end

    checks = [
      check_git(),
      check_checkout(get.("AB_FACTORY_CHECKOUT")),
      check_repo_remote(get.("AB_FACTORY_REPO"), get.("AB_FACTORY_REMOTE")),
      check_command(get.("AB_FACTORY_CHECK") || ~s(["mix","test"])),
      check_forge_tokens(get.("AB_FORGE_READ_TOKEN"), get.("AB_FORGE_WRITE_TOKEN")),
      check_provider_models(get)
    ]

    %{
      ready?: Enum.all?(checks, &(&1.status == :ok)),
      checks: checks
    }
  end

  defp check_git do
    case Executable.resolve("git") do
      {:ok, exe} ->
        %{name: "git", status: :ok, detail: "resolved #{exe.path}"}

      {:error, reason} ->
        %{name: "git", status: :error, detail: "git unavailable: #{inspect(reason)}"}
    end
  end

  defp check_checkout(path) when is_binary(path) and path != "" do
    cond do
      not File.dir?(path) ->
        %{name: "checkout", status: :error, detail: "directory not found: #{path}"}

      not File.exists?(Path.join(path, ".git")) ->
        %{name: "checkout", status: :error, detail: "not a git repository: #{path}"}

      true ->
        %{name: "checkout", status: :ok, detail: "valid git checkout at #{path}"}
    end
  end

  defp check_checkout(_),
    do: %{name: "checkout", status: :error, detail: "AB_FACTORY_CHECKOUT is not set"}

  defp check_repo_remote(repo, remote) do
    with true <- (is_binary(repo) and repo != "") || {:error, "AB_FACTORY_REPO is not set"},
         {:ok, {owner, name}} <- AB.Forge.Types.parse_repo(repo),
         true <- (is_binary(remote) and remote != "") || {:error, "AB_FACTORY_REMOTE is not set"},
         true <-
           Remote.valid?(remote, owner, name) ||
             {:error, "AB_FACTORY_REMOTE does not match #{owner}/#{name}"} do
      %{name: "repo_remote", status: :ok, detail: "#{owner}/#{name} matches remote"}
    else
      {:error, msg} -> %{name: "repo_remote", status: :error, detail: to_string(msg)}
    end
  end

  defp check_command(raw_json) do
    case JSON.decode(raw_json) do
      {:ok, [bin | _rest] = argv} when is_binary(bin) ->
        case Executable.resolve(bin) do
          {:ok, _} ->
            %{name: "check_command", status: :ok, detail: "resolved #{inspect(argv)}"}

          {:error, reason} ->
            %{
              name: "check_command",
              status: :error,
              detail: "executable #{bin} not found (#{inspect(reason)})"
            }
        end

      _ ->
        %{
          name: "check_command",
          status: :error,
          detail: "AB_FACTORY_CHECK must be a JSON string array"
        }
    end
  end

  defp check_forge_tokens(read_tok, write_tok) do
    cond do
      not Config.text?(read_tok, 1024) ->
        %{name: "forge_tokens", status: :error, detail: "AB_FORGE_READ_TOKEN is missing"}

      not Config.text?(write_tok, 1024) ->
        %{name: "forge_tokens", status: :error, detail: "AB_FORGE_WRITE_TOKEN is missing"}

      true ->
        %{
          name: "forge_tokens",
          status: :ok,
          detail: "read and write forge tokens present (redacted)"
        }
    end
  end

  defp check_provider_models(get) do
    worker = get.("AB_FACTORY_WORKER_MODEL") || get.("NUMES_MODEL")
    reviewer = get.("AB_FACTORY_REVIEW_MODEL")

    has_key? =
      Enum.any?(~w(OPENROUTER_API_KEY OPENAI_API_KEY AB_PROVIDER_API_KEY NUMES_API_KEY), fn k ->
        Config.text?(get.(k), 1024)
      end)

    cond do
      not has_key? ->
        %{
          name: "provider_models",
          status: :error,
          detail: "no provider API key set (OPENROUTER_API_KEY, OPENAI_API_KEY, or NUMES_API_KEY)"
        }

      not Config.text?(worker, 256) ->
        %{
          name: "provider_models",
          status: :error,
          detail: "AB_FACTORY_WORKER_MODEL (or NUMES_MODEL) is not set"
        }

      not Config.text?(reviewer, 256) ->
        %{
          name: "provider_models",
          status: :error,
          detail: "AB_FACTORY_REVIEW_MODEL is not set"
        }

      model_family(worker) == model_family(reviewer) ->
        %{
          name: "provider_models",
          status: :error,
          detail:
            "worker (#{worker}) and reviewer (#{reviewer}) share model family #{model_family(worker)}; distinct families required"
        }

      true ->
        %{
          name: "provider_models",
          status: :ok,
          detail: "worker=#{worker}, reviewer=#{reviewer} (distinct families, API key present)"
        }
    end
  end

  defp model_family(model) do
    name = model |> String.downcase() |> String.split("/") |> List.last()

    case Regex.run(~r/\A[a-z]+/, name) do
      [word] -> word
      nil -> name
    end
  end
end
