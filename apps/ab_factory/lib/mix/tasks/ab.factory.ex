defmodule Mix.Tasks.Ab.Factory do
  @shortdoc "Adds, dispatches and inspects factory issues"
  @moduledoc """
  Run from the umbrella root. See docs/guide/quickstart.md for setup.

  ## Usage

      mix ab.factory --help
      mix ab.factory doctor
      mix ab.factory check-ssh
      mix ab.factory issue add --title TITLE --body BODY --repo OWNER/REPO --base BRANCH --tier A
      mix ab.factory run
      mix ab.factory status [ID]
      mix ab.factory approve ID
      mix ab.factory reject ID

  ## Required environment variables for `run` and `doctor`

    * `AB_FACTORY_REPO`         Target GitHub repository (`owner/repo`)
    * `AB_FACTORY_CHECKOUT`     Local path to git clone
    * `AB_FACTORY_REMOTE`       Git push URL matching `owner/repo`
    * `AB_FACTORY_CHECK`        JSON argv for verification (default: `["mix","test"]`)
    * `AB_FACTORY_WORKER_MODEL` Worker model ID (or `NUMES_MODEL` / `CROWLLM_MODEL`)
    * `AB_FACTORY_REVIEW_MODEL` Reviewer model ID from a distinct model family
    * `AB_FORGE_READ_TOKEN`     GitHub read token
    * `AB_FORGE_WRITE_TOKEN`    GitHub write token (held only by dispatcher)
    * `OPENROUTER_API_KEY`      (or `OPENAI_API_KEY` / `NUMES_API_KEY`)
  """

  use Mix.Task

  alias AB.Factory
  alias AB.Factory.Config

  @impl Mix.Task
  @spec run([String.t()]) :: :ok
  def run(args) do
    if args == [] or "--help" in args or "-h" in args do
      Mix.shell().info(@moduledoc)
      :ok
    else
      do_run(args)
    end
  end

  defp do_run(args) do
    root = Config.root()

    result =
      case args do
        ["run"] -> dispatch(root)
        ["doctor"] -> start(fn -> {:ok, AB.Factory.Doctor.run()} end)
        ["check-ssh"] -> start(&check_ssh/0)
        ["issue", "add" | flags] -> start(fn -> add(root, flags) end)
        ["status"] -> start(fn -> Factory.status(root) end)
        ["status", id] -> start(fn -> Factory.status(root, id) end)
        ["approve", id] -> start(fn -> Factory.decide(root, id, :approve) end)
        ["reject", id] -> start(fn -> Factory.decide(root, id, :reject) end)
        _ -> {:error, :invalid_command}
      end

    case result do
      {:ok, id} when is_binary(id) ->
        Mix.shell().info(id)

      {:ok, data} ->
        Mix.shell().info(JSON.encode!(data))

        if is_list(data) and Enum.any?(data, &Map.has_key?(&1, :error)),
          do: Mix.raise("Factory dispatch was interrupted. See the issue results.")

      {:error, reason} ->
        Mix.raise("Factory command failed (#{label(reason)}). See mix help ab.factory.")
    end

    :ok
  end

  defp check_ssh do
    with :ok <-
           AB.Factory.Remote.ssh_probe(
             System.get_env("AB_FACTORY_REPO"),
             System.get_env("AB_FACTORY_CHECKOUT"),
             System.get_env("AB_FACTORY_REMOTE")
           ) do
      {:ok, "Factory SSH probe passed."}
    end
  end

  defp add(root, flags) do
    switches = [title: :string, body: :string, repo: :string, base: :string, tier: :string]

    case OptionParser.parse(flags, strict: switches) do
      {opts, [], []} when length(opts) == 5 ->
        Factory.add(root, Map.new(opts, fn {key, value} -> {Atom.to_string(key), value} end))

      _ ->
        {:error, :invalid_issue_options}
    end
  end

  defp dispatch(root) do
    with {:ok, check} <- JSON.decode(System.get_env("AB_FACTORY_CHECK") || ~s(["mix","test"])),
         :ok <- load_tokens() do
      Application.put_env(:ab_forge, :default_client,
        httpc: AB.Factory.ForgeHTTP,
        read_token_source: {:app_env, :ab_factory, :read_token}
      )

      start(fn ->
        Factory.run(root,
          repo: System.get_env("AB_FACTORY_REPO"),
          checkout: System.get_env("AB_FACTORY_CHECKOUT"),
          remote: System.get_env("AB_FACTORY_REMOTE"),
          check: check,
          worker_model: System.get_env("AB_FACTORY_WORKER_MODEL"),
          review_model: System.get_env("AB_FACTORY_REVIEW_MODEL"),
          endpoint: System.get_env("AB_FACTORY_ENDPOINT"),
          token_source: {:app_env, :ab_factory, :write_token}
        )
      end)
    else
      _ -> {:error, :invalid_runtime_configuration}
    end
  end

  defp start(fun) do
    Mix.Task.run("app.start")
    fun.()
  end

  defp load_tokens do
    read = System.get_env("AB_FORGE_READ_TOKEN")
    write = System.get_env("AB_FORGE_WRITE_TOKEN")
    System.delete_env("AB_FORGE_READ_TOKEN")
    System.delete_env("AB_FORGE_WRITE_TOKEN")

    if Config.text?(read, 1024) and Config.text?(write, 1024) do
      Application.put_env(:ab_factory, :read_token, read)
      Application.put_env(:ab_factory, :write_token, write)
      :ok
    else
      {:error, :missing_forge_credentials}
    end
  end

  defp label(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp label(_), do: "operation_failed"
end
