defmodule AB.Data.BlobStore.FS.Local do
  @moduledoc """
  Default local filesystem implementation of `AB.Data.BlobStore.FS`.
  """

  @behaviour AB.Data.BlobStore.FS

  @impl true
  def open(path, modes), do: :file.open(path, modes)

  @impl true
  def read_chunk(io, size), do: :file.read(io, size)

  @impl true
  def write(io, data), do: :file.write(io, data)

  @impl true
  def sync(io), do: :file.sync(io)

  @impl true
  def close(io), do: :file.close(io)

  @impl true
  def chmod(path, mode), do: File.chmod(path, mode)

  @impl true
  def link(existing, new), do: File.ln(existing, new)

  @impl true
  def rm(path), do: File.rm(path)

  @impl true
  def mkdir_p(path), do: File.mkdir_p(path)

  @impl true
  def lstat(path), do: File.lstat(path)

  @impl true
  def stat(path), do: File.stat(path)

  @impl true
  def ls(path), do: File.ls(path)
end
