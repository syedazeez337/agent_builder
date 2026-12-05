if AB.Platform.os_family() == :windows do
  defmodule AB.Process.WarmBenchTest do
    use ExUnit.Case, async: false

    alias AB.Platform.Executable
    alias AB.Process, as: Runner
    alias AB.Process.{Guardian, Launcher, TestFixture}

    @tag :bench
    @tag :native_process
    @tag :tmp_dir
    @tag timeout: 360_000
    test "both Windows backends report cold readiness and 100 sequential and concurrent launches",
         %{tmp_dir: root} do
      system = System.fetch_env!("SystemRoot")
      assert {:ok, executable} = Executable.resolve(Path.join(system, "System32/cmd.exe"))
      assert {:ok, launch} = Executable.prepare(executable, ["/d", "/c", "exit", "0"], "")
      pool = start_supervised!({Task.Supervisor, max_children: 8})
      tag = make_ref()
      test = self()

      :ok =
        :telemetry.attach_many(
          tag,
          Enum.map(
            [:target_created, :intent, :handshake, :native_cleanup, :cleanup],
            &[:ab, :process, &1]
          ),
          &__MODULE__.timing/4,
          {test, tag}
        )

      on_exit(fn -> :telemetry.detach(tag) end)

      results =
        Map.new([:per_job, :warm], fn backend ->
          options = [
            windows_backend: backend,
            state_dir: Path.join(root, Atom.to_string(backend))
          ]

          before_ready =
            if backend == :per_job,
              do: TestFixture.configure_process_app(options),
              else: TestFixture.restart_process_app(options)

          assert {:ok, session} = Guardian.session()
          assert {:ok, session} = Launcher.session(session)
          assert Map.has_key?(session, :warm) == (backend == :warm)
          ready_ms = ms(System.monotonic_time() - before_ready)
          IO.puts("#{backend} cold readiness #{ready_ms} ms")

          sequential = Enum.map(1..100, fn _ -> sample(launch) end)
          sequential = summarize(backend, "sequential", sequential, tag)

          concurrent =
            pool
            |> Task.Supervisor.async_stream_nolink(1..100, fn _ -> sample(launch) end,
              max_concurrency: 8,
              timeout: 45_000
            )
            |> Enum.map(fn {:ok, sample} -> sample end)

          concurrent = summarize(backend, "concurrency 8", concurrent, tag)
          {backend, {sequential, concurrent}}
        end)

      for {{legacy_create, legacy_exit}, {warm_create, warm_exit}} <-
            Enum.zip(Tuple.to_list(results.per_job), Tuple.to_list(results.warm)) do
        assert warm_create.p50 * 2 <= legacy_create.p50
        assert warm_exit.p95 <= legacy_exit.p95
      end
    end

    def timing(
          [:ab, :process, :target_created],
          %{system_time: time},
          %{worker: worker},
          {pid, tag}
        ),
        do: send(pid, {tag, :created, worker, time})

    def timing([:ab, :process, stage], %{duration: duration}, _meta, {pid, tag}),
      do: send(pid, {tag, :stage, stage, duration})

    defp sample(launch) do
      start = System.system_time(:nanosecond)
      monotonic = System.monotonic_time()
      assert {:ok, worker} = Runner.start(launch, timeout: 30_000)
      assert {:ok, {:exit, 0}} = Runner.next(worker, 30_000)
      {worker, start, System.monotonic_time() - monotonic}
    end

    defp summarize(backend, load, samples, tag) do
      creation =
        Enum.map(samples, fn {worker, start, _} ->
          assert_receive {^tag, :created, ^worker, created}, 2_000
          (created - start) / 1_000_000
        end)

      creation = print(backend, load, "start to creation", creation)
      terminal = print(backend, load, "start to terminal", Enum.map(samples, &ms(elem(&1, 2))))

      for {stage, durations} <- drain_stages(tag, %{}) do
        print(backend, load, stage, Enum.map(durations, &ms/1))
      end

      {creation, terminal}
    end

    defp drain_stages(tag, stages) do
      receive do
        {^tag, :stage, name, duration} ->
          drain_stages(tag, Map.update(stages, name, [duration], &[duration | &1]))
      after
        0 -> stages
      end
    end

    defp print(backend, load, name, values) do
      sorted = Enum.sort(values)
      count = length(sorted)
      p50 = Enum.at(sorted, ceil(count * 0.50) - 1)
      p95 = Enum.at(sorted, ceil(count * 0.95) - 1)

      IO.puts(
        "#{backend} #{load} #{name} p50=#{Float.round(p50, 3)} ms p95=#{Float.round(p95, 3)} ms"
      )

      %{p50: p50, p95: p95}
    end

    defp ms(native), do: System.convert_time_unit(native, :native, :microsecond) / 1_000
  end
end
