defmodule AB.HTTP.Application do
  @moduledoc """
  Starts the bounded init task supervisor, process registry, dynamic server
  supervisor, and server manager for `ab_http`.

  `AB.HTTP.Supervisor` owns the recovery ETS tables (`:ab_http_managed_servers`,
  `:ab_http_managed_runtime`, and `:ab_http_managed_sessions`) directly so
  managed server specifications (scrubbed of plaintext tokens), bound port
  allowlists, and active sessions survive crashes of any child process
  (`InitTasks`, `Registry`, `ServerSupervisor`, or `ServerManager`). No TCP
  port is opened automatically on application boot.
  """

  use Application

  @impl Application
  def start(_type, _args) do
    AB.HTTP.Supervisor.start_link([])
  end
end

defmodule AB.HTTP.Supervisor do
  @moduledoc false

  use Supervisor

  alias AB.Observe.Label

  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(_opts \\ []) do
    Supervisor.start_link(__MODULE__, [], name: __MODULE__)
  end

  @impl Supervisor
  def init([]) do
    Label.set(:http_supervisor, "default")

    # Owned by the root supervisor so crashes of any child process preserve
    # managed server specs, runtime port allowlists, and active session digests.
    _ = :ets.new(:ab_http_managed_servers, [:named_table, :set, :public, read_concurrency: true])
    _ = :ets.new(:ab_http_managed_runtime, [:named_table, :set, :public, read_concurrency: true])
    _ = :ets.new(:ab_http_managed_sessions, [:named_table, :set, :public, read_concurrency: true])

    children = [
      {Task.Supervisor, name: AB.HTTP.InitTasks, max_children: 64},
      {Registry, keys: :unique, name: AB.HTTP.Registry},
      {DynamicSupervisor,
       name: AB.HTTP.ServerSupervisor, strategy: :one_for_one, max_restarts: 5, max_seconds: 5},
      AB.HTTP.ServerManager
    ]

    Supervisor.init(children,
      strategy: :rest_for_one,
      max_restarts: 10,
      max_seconds: 5
    )
  end
end
