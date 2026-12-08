defmodule AB.Desktop.Backend do
  @moduledoc "Behaviour for desktop shell backends (`:wx` native window or system browser fallback)."

  @type handle :: term()

  @callback available?() :: boolean()
  @callback open(url :: String.t(), opts :: keyword()) :: {:ok, handle()} | {:error, term()}
  @callback navigate(handle(), url :: String.t()) :: :ok | {:error, term()}
  @callback close(handle()) :: :ok
end
