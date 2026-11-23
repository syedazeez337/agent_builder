defmodule AB.Data.BlobStore.FS do
  @moduledoc """
  Filesystem behaviour used by `AB.Data.BlobStore.Disk`.

  Defaults to `AB.Data.BlobStore.FS.Local`. Tests inject custom implementations
  to simulate disk-full writes (W5), transient Windows file locks or antivirus
  scans (W6), and concurrent publication barriers deterministically across all
  operating systems.
  """

  @callback open(Path.t(), [atom()]) :: {:ok, term()} | {:error, File.posix()}
  @callback read_chunk(term(), pos_integer()) :: {:ok, binary()} | :eof | {:error, File.posix()}
  @callback write(term(), iodata()) :: :ok | {:error, File.posix()}
  @callback sync(term()) :: :ok | {:error, File.posix()}
  @callback close(term()) :: :ok | {:error, File.posix()}
  @callback chmod(Path.t(), non_neg_integer()) :: :ok | {:error, File.posix()}
  @callback link(Path.t(), Path.t()) :: :ok | {:error, File.posix()}
  @callback rm(Path.t()) :: :ok | {:error, File.posix()}
  @callback mkdir_p(Path.t()) :: :ok | {:error, File.posix()}
  @callback lstat(Path.t()) :: {:ok, File.Stat.t()} | {:error, File.posix()}
  @callback stat(Path.t()) :: {:ok, File.Stat.t()} | {:error, File.posix()}
  @callback ls(Path.t()) :: {:ok, [String.t()]} | {:error, File.posix()}
end
