defmodule AB.Journal.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    Process.set_label({:ab, :journal_application, nil})

    # Load schema atoms before a fresh node safely decodes any persisted terms.
    Enum.each([AB.Journal.Record, AB.Journal.EffectIntent, AB.Journal.EffectOutcome], fn module ->
      Code.ensure_loaded!(module)
    end)

    children = [
      {Registry, keys: :unique, name: AB.Journal.Registry},
      {DynamicSupervisor, name: AB.Journal.Writers, strategy: :one_for_one, max_children: 64},
      {DynamicSupervisor, name: AB.Journal.Checkers, strategy: :one_for_one, max_children: 64}
    ]

    Supervisor.start_link(children, strategy: :rest_for_one, name: AB.Journal.Supervisor)
  end
end
