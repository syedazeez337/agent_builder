defmodule AB.Platform.Executable.Adapter do
  @moduledoc """
  Host operations used during executable lookup and batch preparation.

  The defaults use the current platform, environment and filesystem. Tests
  can substitute these operations and the delay between stat attempts.
  """

  defstruct os_family: &AB.Platform.os_family/0,
            get_env: &System.get_env/1,
            stat: &File.stat/1,
            sleep: &:timer.sleep/1

  @type t :: %__MODULE__{
          os_family: (-> AB.Platform.os_family()),
          get_env: (String.t() -> String.t() | nil),
          stat: (Path.t() -> {:ok, File.Stat.t()} | {:error, File.posix()}),
          sleep: (non_neg_integer() -> any())
        }
end
