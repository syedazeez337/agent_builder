defmodule AB.HTTP.Session do
  @moduledoc """
  Public metadata for an authenticated HTTP session.

  A session struct never holds the raw access token or its digest, so it is
  safe to assign on `Plug.Conn` and inspect in logs or crash reports.
  """

  @enforce_keys [:id, :issued_at_ms]
  defstruct [:id, :issued_at_ms, :expires_at_ms, metadata: %{}]

  @type t :: %__MODULE__{
          id: String.t(),
          issued_at_ms: integer(),
          expires_at_ms: integer() | nil,
          metadata: map()
        }

  @doc """
  Returns true when `session` has an expiration deadline that has passed at
  monotonic time `now_ms`.
  """
  @spec expired?(t(), integer()) :: boolean()
  def expired?(%__MODULE__{expires_at_ms: nil}, _now_ms), do: false

  def expired?(%__MODULE__{expires_at_ms: expires_at_ms}, now_ms) when is_integer(now_ms) do
    now_ms >= expires_at_ms
  end
end
