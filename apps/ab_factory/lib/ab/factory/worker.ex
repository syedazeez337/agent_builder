defmodule AB.Factory.Worker do
  @moduledoc "Contract for starting and resuming a durable worker or reviewer run."

  @type id :: String.t()
  @type result ::
          %{status: :running}
          | %{
              required(:status) => :completed | :failed | :blocked | :cancelled | :unknown,
              required(:report) => String.t()
            }

  @doc "Starts a run with a brief and an isolated directory."
  @callback start(String.t(), String.t(), keyword()) :: {:ok, id(), pid()} | {:error, term()}

  @doc "Resumes an existing run without starting another one."
  @callback resume(id(), keyword()) :: {:ok, pid()} | {:error, term()}

  @doc "Reads the engine's durable terminal result or live progress."
  @callback status(id(), keyword()) :: {:ok, result()} | {:error, term()}
end
