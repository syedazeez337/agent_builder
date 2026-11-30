defmodule AB.Harness.Plugin do
  @moduledoc """
  Behaviour for worker-engine plugins (built-in native engine and optional
  external CLIs such as Claude Code, Codex, and agy).
  """

  alias AB.Harness.{Brief, Result}

  defmodule Capabilities do
    @moduledoc "Declared capabilities of a worker-engine plugin."

    @enforce_keys [:external?, :streaming?, :modes]
    defstruct [
      :external?,
      :streaming?,
      :modes,
      resume?: false,
      structured_output?: true
    ]

    @type t :: %__MODULE__{
            external?: boolean(),
            streaming?: boolean(),
            modes: [Brief.mode()],
            resume?: boolean(),
            structured_output?: boolean()
          }
  end

  defmodule Info do
    @moduledoc "Discovery and version check result for one plugin."

    @enforce_keys [:id, :module, :available?, :capabilities]
    defstruct [
      :id,
      :module,
      :available?,
      :capabilities,
      :executable,
      :version,
      :min_version,
      :reason
    ]

    @type t :: %__MODULE__{
            id: String.t(),
            module: module(),
            available?: boolean(),
            capabilities: Capabilities.t(),
            executable: String.t() | nil,
            version: String.t() | nil,
            min_version: String.t() | nil,
            reason: term() | nil
          }
  end

  @doc "Stable lowercase plugin identifier (for example `\"native\"`, `\"claude_code\"`)."
  @callback id() :: String.t()

  @doc "Returns the plugin's static capabilities."
  @callback capabilities() :: Capabilities.t()

  @doc "Checks whether the plugin is available and meets its minimum version."
  @callback discover(keyword()) :: {:ok, Info.t()} | {:error, term()}

  @doc """
  Executes `brief` synchronously inside the caller's supervised runner process
  and returns a schema-valid `AB.Harness.Result.t()`.
  """
  @callback execute(Brief.t(), keyword()) :: {:ok, Result.t()} | {:error, term()}
end
