defmodule AB.HTTPC.Application do
  @moduledoc """
  OTP application for `ab_httpc`.

  Starts the default supervised HTTP client tree (`AB.HTTPC.Supervisor`) with
  runtime configuration from `:ab_httpc` application env.
  """

  use Application

  @impl Application
  def start(_type, _args) do
    opts = Application.get_env(:ab_httpc, :default_client, [])
    AB.HTTPC.Supervisor.start_link(Keyword.put_new(opts, :name, AB.HTTPC))
  end
end
