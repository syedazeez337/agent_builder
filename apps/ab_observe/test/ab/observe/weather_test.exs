defmodule AB.Observe.WeatherTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir
  @moduletag capture_log: true

  alias AB.Observe.{Fault, Weather}
  alias AB.Platform.Files

  defp no_sleep(test) do
    fn ms ->
      send(test, {:slept, ms})
      :ok
    end
  end

  defp clear_on_exit(ref), do: on_exit(fn -> Fault.clear(ref) end)

  test "disk full makes a real staged write fail and leaves no file (W5)", %{tmp_dir: dir} do
    path = Path.join(dir, "journal.bin")
    clear_on_exit(Weather.disk_full(Weather.files_point(:write)))

    assert {:error, :enospc} = Files.write(path, "bytes", adapter: Weather.files_adapter())
    assert File.ls!(dir) == []
  end

  test "a transient Windows lock is retried and the write succeeds (W6)", %{tmp_dir: dir} do
    path = Path.join(dir, "locked.txt")
    File.write!(path, "old")

    ref =
      Weather.file_locked(Weather.files_point(:rename),
        when: &(&1.path == path and Path.basename(&1.source) =~ ".ab-write-")
      )

    clear_on_exit(ref)

    adapter = Weather.files_adapter(os: :windows, sleep: no_sleep(self()))
    assert {:ok, ^path} = Files.write(path, "new", adapter: adapter)
    assert File.read!(path) == "new"
    assert Fault.hits(ref) == 2
    assert_received {:slept, 10}
    assert_received {:slept, 20}
  end

  test "a staged hard link can target its destination path", %{tmp_dir: dir} do
    locked = Path.join(dir, "locked")
    free = Path.join(dir, "free")
    ref = Weather.file_locked(Weather.files_point(:link), when: &(&1.path == locked))
    clear_on_exit(ref)

    adapter = Weather.files_adapter(os: :linux)
    assert {:error, :eacces} = Files.write_new(locked, "locked data", adapter: adapter)
    assert {:ok, ^free} = Files.write_new(free, "free data", adapter: adapter)
    assert Fault.hits(ref) == 1
    assert File.ls!(dir) == ["free"]
  end

  test "a lock that outlasts the retries is reported, not hidden (W6)", %{tmp_dir: dir} do
    path = Path.join(dir, "held.txt")
    clear_on_exit(Weather.file_locked(Weather.files_point(:read), reason: :ebusy, times: 100))
    File.write!(path, "x")

    adapter = Weather.files_adapter(os: :windows, sleep: no_sleep(self()))
    assert {:error, :ebusy} = Files.read(path, adapter: adapter)
  end

  test "Unix does not retry a sharing error, as on a real Unix host (W11)", %{tmp_dir: dir} do
    path = Path.join(dir, "unix.txt")
    File.write!(path, "x")
    ref = Weather.file_locked(Weather.files_point(:read))
    clear_on_exit(ref)

    adapter = Weather.files_adapter(os: :linux, sleep: no_sleep(self()))
    assert {:error, :eacces} = Files.read(path, adapter: adapter)
    assert Fault.hits(ref) == 1
    refute_received {:slept, _}
  end

  test "faults can target one path through the point metadata", %{tmp_dir: dir} do
    locked = Path.join(dir, "locked")
    free = Path.join(dir, "free")
    File.write!(locked, "1")
    File.write!(free, "2")

    clear_on_exit(
      Weather.file_locked(Weather.files_point(:read), times: 100, when: &(&1.path == locked))
    )

    adapter = Weather.files_adapter(os: :linux)
    assert {:error, :eacces} = Files.read(locked, adapter: adapter)
    assert {:ok, "2"} = Files.read(free, adapter: adapter)
  end

  test "without faults the weather adapter behaves like the default one", %{tmp_dir: dir} do
    path = Path.join(dir, "plain")
    adapter = Weather.files_adapter()
    assert {:ok, ^path} = Files.write_new(path, "data", adapter: adapter)
    assert {:ok, "data"} = Files.read(path, adapter: adapter)
    assert adapter.os_family.() == AB.Platform.os_family()
  end

  test "network loss returns the chosen reason (W3)" do
    point = [:weather_test, :connect]

    for reason <- [:econnrefused, :closed, :timeout, :nxdomain, :econnreset] do
      ref = Weather.network_loss(point, reason: reason)
      assert Fault.run(point, fn -> {:ok, :connected} end) == {:error, reason}
      Fault.clear(ref)
    end

    ref = Weather.network_loss(point, times: 1)
    clear_on_exit(ref)
    assert Fault.run(point, fn -> {:ok, :connected} end) == {:error, :econnrefused}
    assert Fault.run(point, fn -> {:ok, :connected} end) == {:ok, :connected}
  end

  test "rejects unknown reasons and operations" do
    assert_raise ArgumentError, fn -> Weather.file_locked(:p, reason: :enospc) end
    assert_raise ArgumentError, fn -> Weather.network_loss(:p, reason: :eacces) end
    assert_raise FunctionClauseError, fn -> apply(Weather, :files_point, [:format_disk]) end
    assert_raise ArgumentError, fn -> Weather.files_adapter(bogus: true) end
    assert_raise ArgumentError, fn -> Weather.files_adapter(base: :bad) end
    assert_raise ArgumentError, fn -> Weather.files_adapter(os: :bad) end
    assert_raise ArgumentError, fn -> Weather.files_adapter(sleep: :bad) end
  end
end
