defmodule AB.Agent.Options do
  @moduledoc false

  require Logger

  alias AB.Agent.{Completion, Files, Gateway, RepoGrounding}
  alias AB.Observe.Clock
  alias AB.Platform.Path, as: ScopedPath
  alias AB.Provider.{Failover, OpenAICompatible}
  alias AB.Tools.Redact

  @gateways [
    {"openrouter", "OPENROUTER_API_KEY", "OPENROUTER_MODEL"},
    {"numes", "NUMES_API_KEY", "NUMES_MODEL"},
    {"crowllm", "CROWLLM_API_KEY", "CROWLLM_MODEL"}
  ]
  @fallback_timeout_ms 20_000

  @derive {Inspect, only: []}
  defstruct [:initial, :runtime]

  @limits [
    max_turns: {1, 200, 100_000},
    max_tokens: {1, 20_000_000, 2_000_000_000},
    context_tokens: {1, 200_000, 2_097_152},
    wall_ms: {1, 1_800_000, 86_400_000},
    turn_timeout_ms: {1, 180_000, 600_000},
    max_output_tokens: {1, 32_768, 131_072},
    chunk_timeout_ms: {1, 120_000, 600_000},
    max_retries: {0, 2, 5},
    max_model_retries: {0, 4, 15}
  ]
  @unlimited_allowed [:max_turns, :max_tokens]
  @keys Keyword.keys(@limits) ++
          ~w(root worktree task provider model endpoint mode tool_preset shell_backend
             editable_context auto_compact verify_completion completion_mode adversarial_audit
             completion_max_nudges independent_review critic_model critic_mode critic_max_rounds
             adaptive_reasoning reasoning_effort repo_map_context
             instruction_files skill_files system_prompt max_cost_nano_usd clock notify on_event
             adapter provider_options)a

  @doc """
  Validates a reusable provider profile (for example from `AB.Factory.Config`)
  using the same option rules as `prepare/1` and `with_initial/3`.
  """
  @spec validate_profile(keyword()) :: :ok | {:error, term()}
  def validate_profile(profile) when is_list(profile) do
    with {:ok, _session} <- prepare(profile),
         provider = Keyword.get(profile, :provider, :mock),
         {:ok, _model, _failover} <- models(provider, profile) do
      :ok
    end
  end

  def validate_profile(_), do: {:error, :invalid_options}

  def prepare(opts) do
    with true <- Keyword.keyword?(opts),
         true <- Enum.all?(Keyword.keys(opts), &(&1 in @keys)),
         clock = Keyword.get(opts, :clock, Clock.system()),
         true <- valid_clock?(clock),
         notify = Keyword.get(opts, :notify),
         true <- is_nil(notify) or is_pid(notify),
         callback = Keyword.get(opts, :on_event, fn _ -> :ok end),
         true <- is_function(callback, 1),
         adapter = Keyword.get(opts, :adapter),
         true <- is_nil(adapter) or exports?(adapter, turn: 2),
         endpoint = Keyword.get(opts, :endpoint),
         true <- is_nil(endpoint) or text?(endpoint, 512),
         provider_options = Keyword.get(opts, :provider_options, []),
         true <- Keyword.keyword?(provider_options),
         provider_options =
           if(is_binary(endpoint),
             do: Keyword.put_new(provider_options, :endpoint, endpoint),
             else: provider_options
           ),
         {timeouts, provider_options} <-
           Keyword.pop(
             provider_options,
             :target_timeouts,
             Application.get_env(:ab_agent, :target_timeouts, %{})
           ),
         true <- valid_target_timeouts?(timeouts) do
      {:ok,
       %__MODULE__{
         runtime: %{
           clock: clock,
           notify: notify,
           on_event: callback,
           adapter: adapter,
           provider_options: Keyword.delete(provider_options, :api_key),
           target_timeouts: timeouts,
           openrouter_endpoint: endpoint_override("OPENROUTER_ENDPOINT"),
           numes_endpoint:
             endpoint_override("NUMES_ENDPOINT") || "https://api.numes.ai/api/v1/chat/completions",
           crowllm_endpoint: endpoint_override("CROWLLM_ENDPOINT")
         }
       }}
    else
      false -> {:error, :invalid_options}
    end
  end

  def with_initial(session, opts, root) do
    with {:ok, snapshot} <- initial(opts, root, session.runtime) do
      {:ok, %{session | initial: snapshot}}
    end
  end

  def root(opts) do
    default =
      System.get_env("AB_AGENT_HOME") || Path.join(System.user_home!(), ".agent_builder/agent")

    ScopedPath.normalize(Keyword.get(opts, :root, default))
  end

  defp location(opts, root) do
    with {:ok, worktree} <- ScopedPath.normalize(Keyword.get(opts, :worktree)),
         {:ok, false} <- ScopedPath.within?(worktree, root),
         {:ok, _} <- Files.check(worktree, worktree, :directory) do
      {:ok, worktree}
    else
      {:ok, true} -> {:error, :journal_within_worktree}
      error -> error
    end
  end

  defp initial(opts, root, runtime) do
    task = Keyword.get(opts, :task)
    provider = Keyword.get(opts, :provider, :mock)
    mode = Keyword.get(opts, :mode, :native)
    tool_preset = Keyword.get(opts, :tool_preset, :full)

    shell_backend =
      Keyword.get(opts, :shell_backend, Application.get_env(:ab_agent, :shell_backend, :elish))

    editable_context = Keyword.get(opts, :editable_context, mode == :freehand)
    auto_compact = Keyword.get(opts, :auto_compact, true)
    verify_completion = Keyword.get(opts, :verify_completion, false)
    instructions = configured_files(opts, :instruction_files)
    skills = configured_files(opts, :skill_files)
    system_prompt = Keyword.get(opts, :system_prompt)
    cost = Keyword.get(opts, :max_cost_nano_usd)

    with true <- text?(task, 65_536),
         true <- mode in [:native, :freehand],
         true <- tool_preset in [:full, :flagship, "full", "flagship"],
         true <- shell_backend in [:elish, :elish_mcp, :fastsh],
         true <- is_boolean(editable_context),
         true <- is_boolean(auto_compact),
         true <- is_boolean(verify_completion),
         true <- is_nil(system_prompt) or text?(system_prompt, 32_768),
         {:ok, model, failover_models} <- models(provider, opts),
         true <- is_nil(cost) or (is_integer(cost) and cost in 1..1_000_000_000_000_000),
         true <- paths?(instructions) and paths?(skills),
         {:ok, limits} <- limits(opts),
         {:ok, worktree} <- location(opts, root),
         secrets = secrets(),
         ^worktree <- Redact.redact_string(worktree, secrets),
         ^model <- Redact.redact_string(model, secrets),
         ^failover_models <- Redact.redact(failover_models, secrets),
         started_at_ms = Clock.system_time(runtime.clock),
         expires_at = started_at_ms + limits["wall_ms"],
         {:ok, context} <- Files.instructions(worktree, instructions, skills, secrets) do
      system_msgs =
        if is_binary(system_prompt),
          do: [["system", Redact.redact_string(system_prompt, secrets)]],
          else: []

      repo_map_msgs =
        case Keyword.get(opts, :repo_map_context) do
          text when is_binary(text) and byte_size(text) > 0 ->
            [["system", Redact.redact_string(text, secrets)]]

          _ ->
            []
        end

      reasoning_effort =
        case Keyword.get(opts, :reasoning_effort) do
          e when e in [:none, :minimal, :low, :medium, :high, :adaptive] ->
            Atom.to_string(e)

          e
          when is_binary(e) and
                 e in [
                   "none",
                   "minimal",
                   "low",
                   "medium",
                   "high",
                   "adaptive",
                   "fixed:none",
                   "fixed:minimal",
                   "fixed:low",
                   "fixed:medium",
                   "fixed:high"
                 ] ->
            e

          _ ->
            nil
        end

      adaptive_reasoning =
        Keyword.get(opts, :adaptive_reasoning, provider == :failover) == true

      env_msg =
        if is_nil(runtime.adapter),
          do: [["system", environment_context(worktree, shell_backend)]],
          else: []

      adversarial_audit = Keyword.get(opts, :adversarial_audit, false) == true
      completion_mode = Keyword.get(opts, :completion_mode, :user_recheck_early)
      independent_review = Keyword.get(opts, :independent_review, false) == true

      critic_model =
        case Keyword.get(opts, :critic_model) do
          m when is_binary(m) and m != "" -> Redact.redact_string(m, secrets)
          _ -> nil
        end

      critic_mode =
        case Keyword.get(opts, :critic_mode, :task_first_changes) do
          m when m in [:task_first_changes, "task_first_changes"] -> "task_first_changes"
          m when m in [:task_first_trajectory, "task_first_trajectory"] -> "task_first_trajectory"
          _ -> "task_first_changes"
        end

      critic_max_rounds =
        case Keyword.get(opts, :critic_max_rounds) do
          n when is_integer(n) and n in 1..4 -> n
          _ -> 1
        end

      completion_max_nudges =
        case Keyword.get(opts, :completion_max_nudges) do
          n when is_integer(n) and n in 1..4 -> n
          _ -> if(adversarial_audit, do: 2, else: 1)
        end

      {:ok,
       %{
         "version" => 1,
         "base" =>
           system_msgs ++
             env_msg ++
             repo_map_msgs ++ context ++ [["user", Redact.redact_string(task, secrets)]],
         "worktree" => worktree,
         "provider" => Atom.to_string(provider),
         "mode" => Atom.to_string(mode),
         "tool_preset" => to_string(tool_preset),
         "shell_backend" => Atom.to_string(shell_backend),
         "editable_context" => editable_context,
         "auto_compact" => auto_compact,
         "completion" =>
           Completion.initial(verify_completion,
             mode: completion_mode,
             max_nudges: completion_max_nudges,
             adversarial_audit: adversarial_audit
           ),
         "independent_review" => independent_review,
         "critic_model" => critic_model,
         "critic_mode" => critic_mode,
         "critic_max_rounds" => critic_max_rounds,
         "critic_rounds" => 0,
         "adaptive_reasoning" => adaptive_reasoning,
         "reasoning_effort" => reasoning_effort,
         "recent_tools" => [],
         "model" => model,
         "failover_models" => failover_models,
         "limits" => Map.put(limits, "max_cost_nano_usd", cost),
         "started_at_ms" => started_at_ms,
         "expires_at" => expires_at,
         "groups" => [],
         "pending" => [],
         "summary" => nil,
         "turns" => 0,
         "incomplete_retries" => 0,
         "model_retries" => 0,
         "total_model_retries" => 0,
         "tokens" => 0,
         "input_tokens" => 0,
         "cache_read_tokens" => 0,
         "cost" => 0,
         "result" => nil
       }}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_options}
    end
  end

  def provider(snapshot, runtime, timeout, callback, session_id \\ nil)

  def provider(%{"provider" => "failover"} = snapshot, runtime, timeout, callback, session_id) do
    models = snapshot["failover_models"]
    deadline = Clock.monotonic_time(runtime.clock) + timeout

    configured =
      for {name, _, _} <- @gateways, Map.has_key?(models, name) do
        target(name, models[name], runtime, session_id)
      end

    retry_429? = length(configured) == 1
    chunk_timeout_ms = get_in(snapshot, ["limits", "chunk_timeout_ms"])
    max_retries = get_in(snapshot, ["limits", "max_retries"])

    targets =
      Enum.with_index(configured, fn opts, index ->
        name = Keyword.fetch!(opts, :name)
        default = if index == 0, do: timeout, else: @fallback_timeout_ms
        limit = min(Map.get(runtime.target_timeouts, name, default), timeout)

        target_opts =
          opts
          |> maybe_put_opt(:chunk_timeout_ms, chunk_timeout_ms)
          |> Keyword.merge(
            timeout_ms: limit,
            retry_429?: retry_429?,
            gateway_max_retries: max_retries,
            agent_gateway: {name, runtime.clock, deadline, callback}
          )

        {Gateway, target_opts}
      end)

    opts =
      Keyword.merge(runtime.provider_options,
        targets: targets,
        clock: runtime.clock,
        on_event: callback
      )

    {:ok, Failover, opts}
  end

  def provider(snapshot, runtime, timeout, callback, session_id) do
    {adapter, preset} = preset(snapshot["provider"], runtime)

    base =
      if is_binary(session_id) and snapshot["provider"] == "openai_compatible",
        do: Keyword.put(preset, :session_id, session_id),
        else: preset

    base =
      if snapshot["provider"] in ["openai_compatible", "anthropic"] do
        base
        |> maybe_put_opt(:chunk_timeout_ms, get_in(snapshot, ["limits", "chunk_timeout_ms"]))
        |> maybe_put_opt(:max_retries, get_in(snapshot, ["limits", "max_retries"]))
      else
        base
      end

    opts =
      base
      |> Keyword.merge(runtime.provider_options)
      |> Keyword.merge(timeout_ms: max(timeout, 1), on_event: callback)

    case {runtime.adapter || adapter, opts} do
      {AB.Provider.Mock, opts} ->
        with {:ok, script} <- mock_script(opts, snapshot) do
          {:ok, AB.Provider.Mock, Keyword.put(opts, :script, script)}
        end

      {module, opts} ->
        {:ok, module, opts}
    end
  end

  def secrets do
    AB.Platform.provider_secret_env_vars()
    |> Enum.map(&System.get_env/1)
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
  end

  defp preset("mock", _), do: {AB.Provider.Mock, []}

  defp preset("openai_compatible", runtime) do
    explicit_endpoint = Keyword.get(runtime.provider_options, :endpoint)

    endpoint =
      cond do
        is_binary(explicit_endpoint) and explicit_endpoint != "" ->
          explicit_endpoint

        base = first_non_empty_env(~w(OPENAI_BASE_URL)) ->
          trimmed = String.trim_trailing(base, "/")

          if String.ends_with?(trimmed, "/chat/completions"),
            do: trimmed,
            else: trimmed <> "/chat/completions"

        true ->
          runtime.numes_endpoint
      end

    api_key = api_key_for_endpoint(endpoint)

    {AB.Provider.OpenAICompatible,
     [
       endpoint: endpoint,
       api_key: api_key
     ]}
  end

  defp preset("anthropic", _),
    do: {AB.Provider.Anthropic, [api_key: System.get_env("ANTHROPIC_API_KEY")]}

  defp api_key_for_endpoint(endpoint) when is_binary(endpoint) do
    preferred =
      cond do
        String.contains?(endpoint, "openrouter.ai") ->
          ~w(OPENROUTER_API_KEY OPENAI_API_KEY AB_PROVIDER_API_KEY NUMES_API_KEY)

        String.contains?(endpoint, "api.openai.com") ->
          ~w(OPENAI_API_KEY OPENROUTER_API_KEY AB_PROVIDER_API_KEY NUMES_API_KEY)

        true ->
          ~w(NUMES_API_KEY OPENAI_API_KEY OPENROUTER_API_KEY AB_PROVIDER_API_KEY)
      end

    first_non_empty_env(preferred)
  end

  defp api_key_for_endpoint(_),
    do:
      first_non_empty_env(~w(NUMES_API_KEY OPENAI_API_KEY OPENROUTER_API_KEY AB_PROVIDER_API_KEY))

  defp first_non_empty_env(vars) do
    Enum.find_value(vars, fn var ->
      case System.get_env(var) do
        val when is_binary(val) and val != "" -> val
        _ -> nil
      end
    end)
  end

  defp target("openrouter", model, runtime, session_id) do
    {OpenAICompatible, opts} = OpenAICompatible.openrouter_target(model)

    opts =
      if is_binary(session_id),
        do: Keyword.put(opts, :session_id, session_id),
        else: opts

    if runtime.openrouter_endpoint,
      do: Keyword.put(opts, :endpoint, runtime.openrouter_endpoint),
      else: opts
  end

  defp target("numes", model, runtime, _session_id) do
    [name: :numes, model: model, api_key_env: "NUMES_API_KEY", endpoint: runtime.numes_endpoint]
  end

  defp target("crowllm", model, runtime, _session_id) do
    {OpenAICompatible, opts} = OpenAICompatible.crowllm_target(model)

    if runtime.crowllm_endpoint,
      do: Keyword.put(opts, :endpoint, runtime.crowllm_endpoint),
      else: opts
  end

  defp endpoint_override(var) do
    case System.get_env(var) do
      "" -> nil
      value -> value
    end
  end

  defp valid_target_timeouts?(timeouts) do
    is_map(timeouts) and
      Enum.all?(timeouts, fn {name, ms} ->
        name in [:openrouter, :numes, :crowllm] and ms in 1..600_000
      end)
  end

  defp models(:failover, opts) do
    if Keyword.has_key?(opts, :model) do
      {:error, :failover_models_from_env}
    else
      failover_models()
    end
  end

  defp models(provider, opts) when provider in [:mock, :openai_compatible, :anthropic] do
    model = Keyword.get(opts, :model, default_model(provider))
    if text?(model, 256), do: {:ok, model, nil}, else: {:error, :invalid_options}
  end

  defp models(_, _), do: {:error, :invalid_options}

  defp failover_models do
    models =
      Enum.reduce(@gateways, %{}, fn {name, key_var, model_var}, models ->
        key = System.get_env(key_var)
        model = System.get_env(model_var)

        missing =
          for {var, value, limit} <- [{key_var, key, 4096}, {model_var, model, 512}],
              not text?(value, limit),
              do: var

        case missing do
          [] ->
            Map.put(models, name, model)

          vars ->
            Logger.warning("Skipping #{name} failover target. Set #{Enum.join(vars, ", ")}.")
            models
        end
      end)

    if map_size(models) == 0, do: {:error, :no_failover_targets}, else: {:ok, "failover", models}
  end

  defp mock_script(opts, snapshot) do
    cond do
      opts[:script] ->
        {:ok, opts[:script]}

      path = Application.get_env(:ab_agent, :mock_fixture) ->
        AB.Provider.Mock.load(path)

      true ->
        AB.Provider.Mock.decode(
          JSON.encode!(%{
            "version" => 1,
            "turns" => [
              %{
                "messages" => snapshot["base"],
                "events" => [
                  ["text_delta", "Mock run finished."],
                  ["message_stop", "end_turn"]
                ]
              }
            ]
          })
        )
    end
  end

  defp configured_files(opts, key),
    do: Keyword.get(opts, key, Application.get_env(:ab_agent, key, []))

  defp default_model(:mock), do: "mock"
  defp default_model(:openai_compatible), do: System.get_env("NUMES_MODEL")
  defp default_model(:anthropic), do: System.get_env("ANTHROPIC_MODEL")

  defp text?(value, max),
    do:
      is_binary(value) and byte_size(value) in 1..max and String.valid?(value) and
        String.trim(value) != ""

  defp valid_clock?({module, _}), do: exports?(module, Clock.behaviour_info(:callbacks))
  defp valid_clock?(_), do: false

  defp exports?(module, callbacks) do
    is_atom(module) and Code.ensure_loaded?(module) and
      Enum.all?(callbacks, fn {name, arity} -> function_exported?(module, name, arity) end)
  end

  defp paths?(paths),
    do: is_list(paths) and length(paths) <= 8 and Enum.all?(paths, &text?(&1, 512))

  defp environment_context(worktree, shell_backend) do
    os_name =
      case :os.type() do
        {:win32, _} -> "Windows (native)"
        {:unix, :darwin} -> "macOS"
        {:unix, name} -> "Linux/#{name}"
      end

    shell_desc =
      case {:os.type(), shell_backend} do
        {{:win32, _}, :elish} ->
          "elish (pure-Elixir builtins + AB.Process + persistent PowerShell)"

        {{:win32, _}, backend} ->
          "#{backend} (Windows native)"

        {_, :elish} ->
          "elish (pure-Elixir builtins + AB.Process + bash -lc)"

        {_, backend} ->
          "#{backend}"
      end

    grounding = RepoGrounding.summarize(worktree)
    grounding_block = if is_binary(grounding), do: "\n" <> grounding, else: ""

    """
    <environment>
    cwd: #{worktree}
    os: #{os_name}
    shell: #{shell_desc}
    git_worktree: #{worktree}#{grounding_block}
    </environment>
    """
    |> String.trim()
  end

  defp maybe_put_opt(opts, _key, nil), do: opts
  defp maybe_put_opt(opts, key, value), do: Keyword.put(opts, key, value)

  defp limits(opts) do
    Enum.reduce_while(@limits, {:ok, %{}}, fn {key, {minimum, default, maximum}}, {:ok, limits} ->
      value = Keyword.get(opts, key, default)

      cond do
        key in @unlimited_allowed and value in [:infinity, "infinity", nil] ->
          {:cont, {:ok, Map.put(limits, Atom.to_string(key), nil)}}

        is_integer(value) and value in minimum..maximum ->
          {:cont, {:ok, Map.put(limits, Atom.to_string(key), value)}}

        true ->
          {:halt, {:error, {:invalid_budget, key}}}
      end
    end)
  end
end
