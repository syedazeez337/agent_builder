defmodule AB.Process.GuardianTest do
  use ExUnit.Case, async: true

  alias AB.Process.{Guardian, Transport}

  @tag :tmp_dir
  test "an empty setting and absent home use the platform-normalized temp directory", %{
    tmp_dir: root
  } do
    assert {:ok, path} = Transport.state_dir("", root, nil)
    assert Path.dirname(path) == Path.expand(root)
    assert String.starts_with?(Path.basename(path), "agent-builder-process-")
    assert Transport.state_dir(nil, nil, nil) == {:error, :invalid_state_dir}
  end

  @tag :tmp_dir
  test "a transient boot failure retries at a bounded rate", %{tmp_dir: root} do
    test = self()
    tag = make_ref()
    :ok = :telemetry.attach(tag, [:ab, :process, :guardian], &__MODULE__.report/4, test)
    on_exit(fn -> :telemetry.detach(tag) end)

    guardian =
      start_supervised!(
        {Guardian,
         name: nil,
         root: {:ok, root},
         helper: {:ok, :fixture},
         open: fn :fixture, "guardian", _, _ ->
           send(test, {:attempt, self(), System.monotonic_time(:millisecond)})
           {:error, :fixture_boot_failed}
         end}
      )

    assert_receive {:attempt, ^guardian, first}, 2_000
    assert_receive {:retry, ^guardian, 100}, 2_000
    assert_receive {:attempt, ^guardian, second}, 1_000
    assert second - first >= 100
    assert_receive {:retry, ^guardian, 200}, 1_000
    assert Guardian.session(guardian) == {:error, :guardian_unavailable}
  end

  test "immutable configuration errors don't schedule retries" do
    guardian =
      start_supervised!(
        {Guardian, name: nil, root: {:error, :invalid_state_dir}, helper: {:ok, :fixture}}
      )

    assert Guardian.session(guardian) == {:error, :guardian_unavailable}
    assert %{phase: :configuration_error, timer: nil} = :sys.get_state(guardian, 2_000)
  end

  @tag :native_process
  @tag :tmp_dir
  test "a guardian retries successfully after an unwritable state root is repaired", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "root")
    File.write!(path, "not a directory")
    tag = make_ref()
    :ok = :telemetry.attach(tag, [:ab, :process, :guardian], &__MODULE__.report/4, self())
    on_exit(fn -> :telemetry.detach(tag) end)

    guardian =
      start_supervised!(
        {Guardian, name: nil, root: {:ok, path}, helper: Transport.helper_config()}
      )

    assert_receive {:retry, ^guardian, _}, 12_000
    File.rm!(path)
    File.mkdir!(path)
    assert_receive {:ready, ^guardian}, 12_000
    assert {:ok, %{dir: session}} = Guardian.session(guardian)
    assert File.dir?(session)
  end

  @tag :native_process
  @tag :tmp_dir
  test "boot clears a stale session with only a receipt and a staged write", %{tmp_dir: root} do
    old = Path.join(root, "s-" <> String.duplicate("a", 32))
    File.mkdir!(old)
    File.write!(Path.join(old, "owner"), "4294967295\nold\nexpired\n")
    File.write!(Path.join(old, "r-" <> String.duplicate("b", 32) <> ".done"), "clean\n")
    File.write!(Path.join(old, ".ab-write-fixture"), "partial")

    guardian =
      start_supervised!(
        {Guardian, name: nil, root: {:ok, root}, helper: Transport.helper_config()}
      )

    assert {:ok, %{dir: dir}} = Guardian.session(guardian)
    assert dir != old
    refute File.exists?(old)
  end

  def report(_, %{retry_ms: delay}, %{guardian: guardian, outcome: outcome}, test) do
    cond do
      delay > 0 -> send(test, {:retry, guardian, delay})
      outcome == :ready -> send(test, {:ready, guardian})
      true -> :ok
    end
  end
end
