defmodule AB.Forge.Application do
  @moduledoc """
  OTP application for `ab_forge`.

  Starts the default supervised forge client (`AB.Forge.Supervisor`) using
  runtime configuration from `:ab_forge`.
  """

  use Application

  @impl Application
  def start(_type, _args) do
    opts = Application.get_env(:ab_forge, :default_client, [])
    AB.Forge.Supervisor.start_link(Keyword.put_new(opts, :name, AB.Forge))
  end
end
