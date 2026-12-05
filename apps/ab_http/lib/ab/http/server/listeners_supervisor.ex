defmodule AB.HTTP.Server.ListenersSupervisor do
  @moduledoc """
  Supervises one or more loopback Bandit listeners and their trailing
  `AB.HTTP.Server.Registrar` with `:rest_for_one`.

  If any Bandit listener crashes and restarts, the registrar restarts after it
  and refreshes the bound ports in the server's runtime ETS table.
  """

  use Supervisor

  alias AB.HTTP.Bind
  alias AB.HTTP.Plug.Pipeline
  alias AB.HTTP.Server.Handler
  alias AB.HTTP.Server.Registrar
  alias AB.Observe.Label

  @doc "Starts the `:rest_for_one` listener supervisor."
  @spec start_link(map()) :: Supervisor.on_start()
  def start_link(config) when is_map(config) do
    Supervisor.start_link(__MODULE__, config)
  end

  @impl Supervisor
  def init(config) do
    Label.set(:http_listeners, config.id)

    {bandit_children, listener_names} =
      config.ips
      |> Enum.with_index()
      |> Enum.map(fn {ip, index} ->
        listener_name = {:via, Registry, {AB.HTTP.Registry, {:listener, config.id, index}}}

        bandit_opts = [
          plug: {Pipeline, config.pipeline_opts},
          scheme: :http,
          ip: ip,
          port: config.port,
          startup_log: config.startup_log,
          http_options: [
            log_exceptions_with_status_codes: [],
            log_protocol_errors: false
          ],
          http_1_options: [
            max_request_line_length: config.max_request_line_bytes,
            max_header_length: config.max_header_bytes,
            max_header_count: config.max_header_count,
            max_requests: config.max_requests
          ],
          http_2_options: [
            enabled: false
          ],
          thousand_island_options: [
            handler_module: Handler,
            num_acceptors: config.num_acceptors,
            num_connections: config.num_connections,
            read_timeout: config.read_timeout,
            shutdown_timeout: config.shutdown_timeout,
            transport_options: Bind.transport_options(ip),
            supervisor_options: [name: listener_name]
          ]
        ]

        {Supervisor.child_spec({Bandit, bandit_opts}, id: {:listener, index}), listener_name}
      end)
      |> Enum.unzip()

    registrar =
      {Registrar,
       server_id: config.id,
       listener_names: listener_names,
       runtime_table: config.runtime_table,
       runtime_key_prefix: config.runtime_key_prefix}

    Supervisor.init(bandit_children ++ [registrar],
      strategy: :rest_for_one,
      max_restarts: config.max_restarts,
      max_seconds: config.max_seconds
    )
  end
end
