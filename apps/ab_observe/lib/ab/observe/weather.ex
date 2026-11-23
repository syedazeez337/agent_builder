defmodule AB.Observe.Weather do
  @moduledoc """
  Bad weather for tests, built on `AB.Observe.Fault`.

  * `disk_full/2` - writes fail with `:enospc` (weather W5).
  * `file_locked/2` - a Windows sharing violation, `:eacces` or `:ebusy`,
    that clears after `:times` failures, as an antivirus scan or an editor
    holding the file would (weather W6).
  * `network_loss/2` - connections fail with `:econnrefused`, `:closed`,
    `:timeout`, `:nxdomain` or `:econnreset` (weather W3).

  Each takes the point to affect and the options of `AB.Observe.Fault.inject/3`,
  and returns the injection reference.

  `files_adapter/1` returns an `AB.Platform.Files.Adapter` whose operations
  pass through the points `[:weather, :files, operation]`, so the real
  `AB.Platform.Files` code meets the weather:

      adapter = Weather.files_adapter(os: :windows, sleep: fn _ms -> :ok end)
      Weather.file_locked(Weather.files_point(:rename), times: 2)
      {:ok, _} = AB.Platform.Files.write(path, "data", adapter: adapter)
  """

  alias AB.Observe.Fault
  alias AB.Platform.Files.Adapter

  @file_operations [:read, :lstat, :open, :write, :sync, :close, :chmod, :rename, :link, :remove]
  @sharing [:eacces, :ebusy]
  @network [:econnrefused, :closed, :timeout, :nxdomain, :econnreset]

  @type file_operation ::
          :read
          | :lstat
          | :open
          | :write
          | :sync
          | :close
          | :chmod
          | :rename
          | :link
          | :remove
  @type adapter_options :: [
          base: Adapter.t(),
          os: AB.Platform.os_family(),
          sleep: (non_neg_integer() -> term())
        ]

  @doc "Makes `point` fail with `{:error, :enospc}`."
  @spec disk_full(Fault.point_name(), Fault.options()) :: reference()
  def disk_full(point, opts \\ []), do: Fault.error_at(point, :enospc, opts)

  @doc """
  Makes `point` fail with a sharing violation.

  Options: `:reason` (`:eacces`, the default, or `:ebusy`) and `:times`
  (default 2, so the lock clears); other options go to
  `AB.Observe.Fault.inject/3`.
  """
  @spec file_locked(Fault.point_name(), keyword()) :: reference()
  def file_locked(point, opts \\ []) do
    {reason, opts} = Keyword.pop(opts, :reason, :eacces)

    if reason not in @sharing do
      raise ArgumentError, "file lock reason must be one of #{inspect(@sharing)}"
    end

    Fault.error_at(point, reason, Keyword.put_new(opts, :times, 2))
  end

  @doc """
  Makes `point` fail as if the network were down.

  Option `:reason` is one of #{inspect(@network)} (default
  `:econnrefused`); other options go to `AB.Observe.Fault.inject/3`.
  """
  @spec network_loss(Fault.point_name(), keyword()) :: reference()
  def network_loss(point, opts \\ []) do
    {reason, opts} = Keyword.pop(opts, :reason, :econnrefused)

    if reason not in @network do
      raise ArgumentError, "network loss reason must be one of #{inspect(@network)}"
    end

    Fault.error_at(point, reason, opts)
  end

  @doc "Returns the point name used by `files_adapter/1` for `operation`."
  @spec files_point(file_operation()) :: Fault.point_name()
  def files_point(operation) when operation in @file_operations, do: [:weather, :files, operation]

  @doc """
  Returns a files adapter whose operations pass through the weather points.

  Options:

  * `:base` - the adapter to wrap (default `%AB.Platform.Files.Adapter{}`).
  * `:os` - report this OS family, for example `:windows` to exercise the
    Windows retry rules on any host.
  * `:sleep` - replace the retry sleep, for example with a no-op so retries
    take no real time.

  Point metadata contains the operation and path. Rename and link use the
  destination as the path and include the staging path under the source key.
  Operations on an open file have a nil path.
  """
  @spec files_adapter(adapter_options()) :: Adapter.t()
  def files_adapter(opts \\ []) do
    opts = Keyword.validate!(opts, [:os, :sleep, base: %Adapter{}])
    base = opts[:base]

    unless is_struct(base, Adapter) and
             (not Keyword.has_key?(opts, :os) or
                opts[:os] in [:windows, :macos, :linux, :other_unix]) and
             (not Keyword.has_key?(opts, :sleep) or is_function(opts[:sleep], 1)) do
      raise ArgumentError, "invalid files adapter options"
    end

    adapter = %Adapter{
      base
      | read: wrap1(:read, base.read),
        lstat: wrap1(:lstat, base.lstat),
        open: wrap2(:open, base.open, :path),
        write: wrap2(:write, base.write, :device),
        sync: wrap1(:sync, base.sync, :device),
        close: wrap1(:close, base.close, :device),
        chmod: wrap2(:chmod, base.chmod, :path),
        rename: wrap2(:rename, base.rename, :publication),
        link: wrap2(:link, base.link, :publication),
        remove: wrap1(:remove, base.remove)
    }

    adapter
    |> then(&if(opts[:os], do: %{&1 | os_family: fn -> opts[:os] end}, else: &1))
    |> then(&if(opts[:sleep], do: %{&1 | sleep: opts[:sleep]}, else: &1))
  end

  defp wrap1(operation, fun, kind \\ :path) do
    point = files_point(operation)

    fn arg ->
      with :ok <- Fault.point(point, metadata(operation, kind, arg)), do: fun.(arg)
    end
  end

  defp wrap2(operation, fun, kind) do
    point = files_point(operation)

    fn first, second ->
      details =
        case kind do
          :publication -> %{operation: operation, path: second, source: first}
          _ -> metadata(operation, kind, first)
        end

      with :ok <- Fault.point(point, details), do: fun.(first, second)
    end
  end

  defp metadata(operation, :path, path), do: %{operation: operation, path: path}
  defp metadata(operation, :device, _device), do: %{operation: operation, path: nil}
end
