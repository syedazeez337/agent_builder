defmodule AB.Journal.DiskSupervisionTest do
  use ExUnit.Case, async: false

  alias AB.Data.ID
  alias AB.Journal
  alias AB.Journal.{Disk, Run}
  alias AB.Observe.{Chaos, Clock}

  @moduletag :tmp_dir
  @timeout 2_000
  @kills 8

  setup %{tmp_dir: root} do
    clock = Clock.Test.clock(start_supervised!(Clock.Test))
    run = %Run{id: ID.new!("run"), created_at_ms: Clock.system_time(clock)}
    on_exit(fn -> stop_writer(run.id) end)
    %{run: run, config: [root: root, clock: clock]}
  end

  test "an expired open request does not claim the run when the supervisor resumes", ctx do
    assert :ok = :sys.suspend(AB.Journal.Writers, @timeout)

    try do
      assert {:error, :timeout} = Journal.open(Disk, ctx.config, ctx.run, 20)
    after
      assert :ok = :sys.resume(AB.Journal.Writers, @timeout)
    end

    assert {:ok, {journal, _run}} = Journal.open(Disk, ctx.config, ctx.run, @timeout)
    assert {:ok, []} = Journal.read(journal, 1, 10, @timeout)
    assert {:ok, :closed} = Journal.close(journal, @timeout)
  end

  test "the writer tree converges under read load with every synced record present once", ctx do
    assert {:ok, {journal, _run}} = Journal.open(Disk, ctx.config, ctx.run, @timeout)

    records =
      for value <- 1..24 do
        assert {:ok, record} = Journal.append(journal, "step", %{"value" => value}, @timeout)
        record
      end

    assert {:ok, 24} = Journal.sync(journal, @timeout)
    handles = :ets.new(:chaos_handles, [:set, :protected])
    :ets.insert(handles, {:journal, journal})
    activity = :atomics.new(2, [])

    load = fn ->
      current = :ets.lookup_element(handles, :journal, 2)

      if :atomics.get(activity, 2) < @kills do
        :atomics.add(activity, 1, 1)
        Journal.read(current, 1, 8, @timeout)
      end
    end

    check = fn ->
      :atomics.get(activity, 1) > 0 and recover_prefix(handles, ctx, records, activity)
    end

    assert {:ok, report} =
             Chaos.run(AB.Journal.Writers, kills: @kills, load: load, check: check, seed: 42)

    assert report.converged?
    assert length(report.kills) == @kills
    assert report.load_runs > 0
    final = :ets.lookup_element(handles, :journal, 2)
    assert {:ok, ^records} = Journal.read(final, 1, 128, @timeout)
    assert {:ok, 24} = Journal.sync(final, @timeout)
    assert {:ok, :closed} = Journal.close(final, @timeout)
  end

  defp recover_prefix(handles, ctx, records, activity) do
    journal = :ets.lookup_element(handles, :journal, 2)

    case Journal.read(journal, 1, 128, @timeout) do
      {:ok, ^records} ->
        true

      {:error, :unavailable} ->
        with {:ok, {reopened, _run}} <- Journal.open(Disk, ctx.config, ctx.run, @timeout) do
          verified = Journal.read(reopened, 1, 128, @timeout) == {:ok, records}
          # Let the load finish on the old handle before publishing the last
          # recovered handle used for the final durability check.
          :atomics.add(activity, 2, 1)
          :ets.insert(handles, {:journal, reopened})
          verified
        end

      _other ->
        false
    end
  end

  defp stop_writer(run_id) do
    for {_, pid, _, _} <- DynamicSupervisor.which_children(AB.Journal.Writers),
        AB.Observe.Label.get(pid) == {:ab, :journal_writer, run_id} do
      DynamicSupervisor.terminate_child(AB.Journal.Writers, pid)
    end
  end
end
