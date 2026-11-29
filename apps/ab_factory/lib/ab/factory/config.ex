defmodule AB.Factory.Config do
  @moduledoc false

  alias AB.Factory.{Exec, Remote}
  alias AB.Platform.Path, as: PlatformPath

  @spec root() :: String.t()
  def root,
    do:
      System.get_env("AB_FACTORY_HOME") ||
        Path.join(System.user_home!(), ".agent_builder/factory")

  @spec normalize(String.t()) :: {:ok, String.t()} | {:error, term()}
  def normalize(root), do: PlatformPath.normalize(root)

  @spec prepare(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def prepare(root, opts) do
    with {:ok, {owner, name}} <- AB.Forge.Types.parse_repo(opts[:repo]),
         {:ok, checkout} <- normalize(opts[:checkout]),
         {:ok, client} <- AB.Forge.Supervisor.fetch_config(Keyword.get(opts, :forge, AB.Forge)),
         remote when is_binary(remote) and byte_size(remote) in 1..2048 <- opts[:remote],
         true <- Remote.valid?(remote, owner, name),
         true <- valid_check?(opts[:check]),
         true <- is_tuple(opts[:token_source]),
         {:ok, worker, reviewer, models} <- profiles(opts) do
      slug = "#{owner}/#{name}"

      seal =
        :crypto.hash(
          :sha256,
          JSON.encode!([slug, checkout, remote, opts[:check], client.base_url, models])
        )
        |> Base.encode16(case: :lower)

      {:ok,
       %{
         root: root,
         repo: String.downcase(slug),
         checkout: checkout,
         remote: remote,
         check: opts[:check],
         client: Map.delete(client, :read_token),
         token_source: opts[:token_source],
         seal: seal,
         worker: worker,
         reviewer: reviewer
       }}
    else
      _ -> {:error, :invalid_factory_configuration}
    end
  end

  @spec secrets() :: [String.t()]
  def secrets do
    (Enum.map(Exec.secret_vars(), &System.get_env/1) ++
       [
         Application.get_env(:ab_factory, :read_token),
         Application.get_env(:ab_factory, :write_token)
       ])
    |> Enum.filter(&(&1 not in ["", nil]))
  end

  defp valid_check?([_ | _] = command) when length(command) <= 32 do
    Enum.all?(command, &text?(&1, 256)) and IO.iodata_length(command) <= 2_048
  end

  defp valid_check?(_), do: false

  defp profiles(opts) do
    case Keyword.fetch(opts, :agent_profiles) do
      {:ok, {worker, reviewer}} when is_list(worker) and is_list(reviewer) ->
        if text?(worker[:model], 256) and text?(reviewer[:model], 256) and
             family(worker[:model]) != family(reviewer[:model]) do
          {:ok, worker, reviewer, ["embedded", worker[:model], reviewer[:model]]}
        else
          {:error, :review_requires_a_distinct_family}
        end

      {:ok, _} ->
        {:error, :invalid_agent_profiles}

      :error ->
        model = opts[:review_model]
        models = Enum.map(~w(NUMES_MODEL CROWLLM_MODEL), &System.get_env/1)
        worker_families = Enum.map(Enum.reject(models, &(&1 in [nil, ""])), &family/1)

        if text?(model, 256) and worker_families != [] and family(model) not in worker_families and
             text?(System.get_env("NUMES_API_KEY"), 1024) do
          endpoints = Enum.map(~w(NUMES_ENDPOINT CROWLLM_ENDPOINT), &System.get_env/1)

          {:ok, [provider: :failover], [provider: :openai_compatible, model: model],
           models ++ [model] ++ endpoints}
        else
          {:error, :review_requires_a_distinct_family}
        end
    end
  end

  # Gateway prefixes and free-tier suffixes do not change the model family.
  defp family(model) do
    name = model |> String.downcase() |> String.split("/") |> List.last()

    case Regex.run(~r/\A[a-z]+/, name) do
      [word] -> word
      nil -> name
    end
  end

  @spec text?(term(), pos_integer()) :: boolean()
  def text?(text, limit),
    do:
      is_binary(text) and byte_size(text) in 1..limit and String.valid?(text) and
        not String.contains?(text, <<0>>)
end
