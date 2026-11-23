defmodule AB.Data.Application do
  @moduledoc false

  use Application
  use Supervisor

  @impl Application
  def start(_type, _args) do
    :ok = AB.Data.ID.init_default_generator()
    :ok = AB.Data.Schema.init_meta_schema()
    :ok = AB.Data.Contracts.init_cache()
    Supervisor.start_link(__MODULE__, :ok, name: AB.Data.Supervisor)
  end

  @impl Supervisor
  def init(:ok) do
    Process.set_label({AB.Data, :supervisor})
    :ok = AB.Data.BlobStore.TmpTracker.ensure_table()

    children = [
      AB.Data.BlobStore.TmpTracker,
      {Task.Supervisor, name: AB.Data.TaskSupervisor},
      AB.Data.Schema.Isolator
    ]

    # Each independent child can restart once within the restart window.
    Supervisor.init(children, strategy: :one_for_one, max_restarts: length(children))
  end
end
