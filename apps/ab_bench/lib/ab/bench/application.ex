defmodule AB.Bench.Application do
  @moduledoc "Supervises benchmark cleanup pool, registry, admission gate, watcher and workers."

  use Application

  @impl Application
  @doc "Starts the benchmark supervision tree."
  @spec start(Application.start_type(), term()) :: Supervisor.on_start()
  def start(_type, _args) do
    Process.set_label({:ab, :bench_application, nil})
    AB.Bench.Supervisor.start_link([])
  end
end

defmodule AB.Bench.Supervisor do
  @moduledoc false

  use Supervisor

  @handles_table :ab_bench_handles
  @workspaces_table :ab_bench_workspaces
  @workers_table :ab_bench_workers
  @meta_table :ab_bench_meta
  @slots_table :ab_bench_slots

  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(_opts \\ []) do
    Supervisor.start_link(__MODULE__, [], name: __MODULE__)
  end

  @impl Supervisor
  def init([]) do
    Process.set_label({:ab, :bench_supervisor, nil})

    # Owned by the root supervisor so crashing any supervised child (including
    # Cleanups, Registry, Admission, Watcher or Workers) preserves recovery state.
    _ = :ets.new(@handles_table, [:named_table, :set, :public, read_concurrency: true])
    _ = :ets.new(@workspaces_table, [:named_table, :set, :public, read_concurrency: true])
    _ = :ets.new(@workers_table, [:named_table, :set, :public, read_concurrency: true])
    _ = :ets.new(@meta_table, [:named_table, :set, :public, read_concurrency: true])

    _ =
      :ets.new(@slots_table, [
        :named_table,
        :set,
        :public,
        read_concurrency: true,
        write_concurrency: true
      ])

    children = [
      {Task.Supervisor, name: AB.Bench.HandleCleanups, max_children: 8},
      {Task.Supervisor, name: AB.Bench.Cleanups, max_children: 8},
      {Registry, keys: :unique, name: AB.Bench.Registry},
      AB.Bench.Admission,
      AB.Bench.Watcher,
      {Task.Supervisor, name: AB.Bench.Workers, max_children: 2}
    ]

    Supervisor.init(children, strategy: :rest_for_one, max_restarts: 32, max_seconds: 5)
  end
end
