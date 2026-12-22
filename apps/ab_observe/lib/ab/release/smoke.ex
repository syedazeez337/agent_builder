defmodule AB.Release.Smoke do
  @moduledoc """
  Runtime verification entrypoint for OTP release profiles (`ab_agent`,
  `ab_factory`, `ab_console`).

  Invoked over RPC by `scripts/release-smoke.ps1` on Windows, macOS, and Linux
  to confirm core OTP applications are booted, bounded task execution and
  atomic file publication work, and graceful shutdown drain succeeds.
  """

  alias AB.Platform.Files
  alias AB.Release.Drain

  @core_agent_apps [
    :ab_platform,
    :ab_process,
    :ab_data,
    :ab_journal,
    :ab_observe,
    :ab_httpc,
    :ab_provider,
    :ab_tools,
    :ab_workspace,
    :ab_index,
    :ab_agent
  ]

  @core_factory_apps @core_agent_apps ++ [:ab_forge, :ab_factory]
  @console_apps @core_factory_apps ++ [:ab_http, :ab_graph, :ab_mcp, :ab_web]

  @doc "Returns the required OTP application list for a release profile."
  @spec expected_apps(:ab_agent | :ab_factory | :ab_console) :: [atom()]
  def expected_apps(:ab_agent), do: @core_agent_apps
  def expected_apps(:ab_factory), do: @core_factory_apps
  def expected_apps(:ab_console), do: @console_apps

  @doc """
  Verifies a booted release node for `profile`, printing a single machine-checked
  status line for `scripts/release-smoke.ps1`.
  """
  @spec verify(:ab_agent | :ab_factory | :ab_console) :: :ok
  def verify(profile \\ :ab_agent) when profile in [:ab_agent, :ab_factory, :ab_console] do
    started =
      Application.started_applications()
      |> Enum.map(&elem(&1, 0))
      |> MapSet.new()

    required = expected_apps(profile)
    missing = Enum.reject(required, &MapSet.member?(started, &1))
    all_started? = missing == []

    task_ok? =
      try do
        task =
          Task.Supervisor.async(AB.Observe.TaskSupervisor, fn ->
            tmp =
              Path.join(
                System.tmp_dir!(),
                "ab_rel_smoke_#{System.unique_integer([:positive, :monotonic])}.txt"
              )

            try do
              with {:ok, _} <- Files.write(tmp, "release-smoke-ok"),
                   {:ok, "release-smoke-ok"} <- Files.read(tmp) do
                :ok
              end
            after
              _ = File.rm(tmp)
            end
          end)

        Task.await(task, 5_000) == :ok
      catch
        _, _ -> false
      end

    drain_ok? =
      try do
        :ok = Drain.register("release_smoke_probe", fn -> :ok end)
        {:ok, %{drained: drained, errors: 0}} = Drain.drain(Drain, 5_000)
        drained >= 1
      catch
        _, _ -> false
      end

    ok? = all_started? and task_ok? and drain_ok?

    IO.puts(
      "ab_release ok profile=#{profile} started=#{ok?} apps=#{length(required) - length(missing)}/#{length(required)} task=#{task_ok?} drain=#{drain_ok?}"
    )

    :ok
  end
end
