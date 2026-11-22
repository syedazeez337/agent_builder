defmodule AB.Platform.Files.Adapter do
  @moduledoc """
  Host operations used by `AB.Platform.Files`.

  Defaults use the current OS, Elixir file operations and a timer. Tests can
  substitute file operations to simulate OS errors and a sleep function to
  record delays without waiting.
  """

  defstruct os_family: &AB.Platform.os_family/0,
            read: &File.read/1,
            lstat: &File.lstat/1,
            open: &:file.open/2,
            write: &:file.write/2,
            sync: &:file.sync/1,
            close: &:file.close/1,
            chmod: &File.chmod/2,
            rename: &File.rename/2,
            link: &File.ln/2,
            remove: &File.rm/1,
            sleep: &:timer.sleep/1

  @type t :: %__MODULE__{
          os_family: (-> AB.Platform.os_family()),
          read: (Path.t() -> {:ok, binary()} | {:error, File.posix()}),
          lstat: (Path.t() -> {:ok, File.Stat.t()} | {:error, File.posix()}),
          open: (Path.t(), [atom()] -> {:ok, :file.io_device()} | {:error, File.posix()}),
          write: (:file.io_device(), iodata() -> :ok | {:error, File.posix()}),
          sync: (:file.io_device() -> :ok | {:error, File.posix()}),
          close: (:file.io_device() -> :ok | {:error, File.posix()}),
          chmod: (Path.t(), non_neg_integer() -> :ok | {:error, File.posix()}),
          rename: (Path.t(), Path.t() -> :ok | {:error, File.posix()}),
          link: (Path.t(), Path.t() -> :ok | {:error, File.posix()}),
          remove: (Path.t() -> :ok | {:error, File.posix()}),
          sleep: (non_neg_integer() -> :ok)
        }
end
