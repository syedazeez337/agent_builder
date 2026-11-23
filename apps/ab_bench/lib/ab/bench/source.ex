defmodule AB.Bench.Source do
  @moduledoc "Reference source reader for a trusted fixture tree."

  alias AB.Platform.Files
  alias AB.Platform.Files.Adapter
  alias AB.Platform.Path, as: PlatformPath

  @max_bytes 1_048_576

  @doc """
  Reads at most 1 MiB of UTF-8 source while preserving line endings. The root
  must be a trusted fixture tree. Paths must stay within it.
  """
  @spec open_file(Path.t(), Path.t()) :: {:ok, binary()} | {:error, term()}
  def open_file(root, relative) do
    with {:ok, path} <- PlatformPath.resolve_within(root, relative) do
      Files.read(path, adapter: %Adapter{read: &read_source/1})
    end
  end

  defp read_source(path) do
    case File.lstat(path) do
      {:ok, %{type: :regular, size: size}} when size <= @max_bytes -> read_bytes(path)
      {:ok, %{type: :regular}} -> {:error, :source_too_large}
      {:ok, _} -> {:error, :source_not_regular}
      {:error, reason} -> {:error, reason}
    end
  end

  defp read_bytes(path) do
    case File.open(path, [:read, :binary, :raw], &:file.read(&1, @max_bytes + 1)) do
      {:ok, {:ok, bytes}} when byte_size(bytes) > @max_bytes -> {:error, :source_too_large}
      {:ok, {:ok, bytes}} -> validate_text(bytes)
      {:ok, :eof} -> {:ok, ""}
      {:ok, {:error, reason}} -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  defp validate_text(bytes) do
    if String.valid?(bytes) and :binary.match(bytes, <<0>>) == :nomatch,
      do: {:ok, bytes},
      else: {:error, :invalid_source}
  end
end
