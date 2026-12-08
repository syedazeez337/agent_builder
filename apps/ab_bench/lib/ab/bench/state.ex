defmodule AB.Bench.State do
  @moduledoc false

  @cleanup_start_timeout 500
  @cleanup_heap_words 8_388_608
  @handle_cleanup_heap_words 33_554_432
  @max_cleanup_queue_len 16
  @max_failed_leases 256

  @handles_table :ab_bench_handles
  @workspaces_table :ab_bench_workspaces
  @workers_table :ab_bench_workers
  @meta_table :ab_bench_meta
  @slots_table :ab_bench_slots

  @type cleanup_state :: nil | {:starting, reference()} | {:running, pid()}
  @type workspace_status ::
          :reserved
          | :creating
          | :active
          | :pending_empty_cleanup
          | :pending_cleanup
          | :handle_close_failed
          | :handle_close_failed_released
          | :retained

  # Slot tuple: {{scope, slot}, target_pid, caller_pid}
  # Fixed slot indices per scope keep ETS bounded while reclaiming dead callers
  # or restarted targets without relying on caller after blocks.

  @spec claim_slot(atom(), pid(), pos_integer()) :: {:ok, pos_integer()} | :full | :unavailable
  def claim_slot(scope, target_pid, max_slots)
      when is_atom(scope) and is_pid(target_pid) and is_integer(max_slots) and max_slots > 0 do
    do_claim_slot(1, max_slots, scope, target_pid, self())
  rescue
    ArgumentError -> :unavailable
  end

  defp do_claim_slot(slot, max_slots, _scope, _target_pid, _caller) when slot > max_slots,
    do: :full

  defp do_claim_slot(slot, max_slots, scope, target_pid, caller) do
    key = {scope, slot}

    if :ets.insert_new(@slots_table, {key, target_pid, caller}) do
      {:ok, slot}
    else
      case :ets.lookup(@slots_table, key) do
        [{^key, old_target, old_caller}] when old_target != target_pid ->
          if replace_slot(key, old_target, old_caller, target_pid, caller) do
            {:ok, slot}
          else
            do_claim_slot(slot + 1, max_slots, scope, target_pid, caller)
          end

        [{^key, ^target_pid, old_caller}] ->
          if not Process.alive?(old_caller) and
               replace_slot(key, target_pid, old_caller, target_pid, caller) do
            {:ok, slot}
          else
            do_claim_slot(slot + 1, max_slots, scope, target_pid, caller)
          end

        [] ->
          if :ets.insert_new(@slots_table, {key, target_pid, caller}) do
            {:ok, slot}
          else
            do_claim_slot(slot + 1, max_slots, scope, target_pid, caller)
          end
      end
    end
  end

  defp replace_slot(key, old_target, old_caller, new_target, new_caller) do
    spec = [
      {
        {key, old_target, old_caller},
        [],
        [{{{:const, key}, new_target, new_caller}}]
      }
    ]

    :ets.select_replace(@slots_table, spec) == 1
  end

  @spec count_slots(atom(), pid()) :: {:ok, non_neg_integer()} | :unavailable
  def count_slots(scope, target_pid) when is_atom(scope) and is_pid(target_pid) do
    spec = [{{{scope, :"$1"}, :"$2", :"$3"}, [], [{{:"$1", :"$2", :"$3"}}]}]

    count =
      @slots_table
      |> :ets.select(spec)
      |> Enum.reduce(0, fn {slot, entry_target, caller}, acc ->
        if entry_target == target_pid and Process.alive?(caller) do
          acc + 1
        else
          key = {scope, slot}
          _ = :ets.select_delete(@slots_table, [{{key, entry_target, caller}, [], [true]}])
          acc
        end
      end)

    {:ok, count}
  rescue
    ArgumentError -> :unavailable
  end

  @spec release_slot(atom(), pos_integer(), pid(), pid()) :: :ok
  def release_slot(scope, slot, target_pid, caller)
      when is_atom(scope) and is_integer(slot) and slot > 0 and is_pid(target_pid) and
             is_pid(caller) do
    key = {scope, slot}
    _ = :ets.select_delete(@slots_table, [{{key, target_pid, caller}, [], [true]}])
    :ok
  rescue
    ArgumentError -> :ok
  end

  @spec slot_count(atom()) :: non_neg_integer()
  def slot_count(scope) when is_atom(scope) do
    :ets.select_count(@slots_table, [{{{scope, :_}, :_, :_}, [], [true]}])
  rescue
    ArgumentError -> 0
  end

  @spec record_failed_lease(reference()) :: :ok
  def record_failed_lease(lease) when is_reference(lease) do
    unless :ets.member(@meta_table, {:failed_lease, lease}) do
      seq = :ets.update_counter(@meta_table, :failed_lease_seq, {2, 1}, {:failed_lease_seq, 0})
      slot = rem(seq - 1, @max_failed_leases)

      case :ets.lookup(@meta_table, {:failed_lease_ring, slot}) do
        [{_, old_lease}] -> :ets.delete(@meta_table, {:failed_lease, old_lease})
        [] -> :ok
      end

      :ets.insert(@meta_table, [
        {{:failed_lease, lease}, true},
        {{:failed_lease_ring, slot}, lease}
      ])
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @spec lease_close_failed?(reference()) :: boolean()
  def lease_close_failed?(lease) when is_reference(lease) do
    :ets.member(@meta_table, {:failed_lease, lease}) or workspace_close_failed?(lease)
  rescue
    ArgumentError -> workspace_close_failed?(lease)
  end

  # Handle tuple: {worker, caller, lease, adapter, handle, attempts, cleanup_state}

  @spec put_handle(pid(), pid(), reference() | nil, module(), term()) :: :ok
  def put_handle(worker, caller, lease, adapter, handle)
      when is_pid(worker) and is_pid(caller) and is_atom(adapter) do
    :ets.insert(@handles_table, {worker, caller, lease, adapter, handle, 0, nil})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @spec get_handle(pid()) ::
          {pid(), reference() | nil, module(), term(), non_neg_integer(), cleanup_state()} | nil
  def get_handle(worker) when is_pid(worker) do
    case :ets.lookup(@handles_table, worker) do
      [{^worker, caller, lease, adapter, handle, attempts, cleanup_state}] ->
        {caller, lease, adapter, handle, attempts, cleanup_state}

      [] ->
        nil
    end
  rescue
    ArgumentError -> nil
  end

  @spec claim_handle_start(pid(), reference()) :: boolean()
  def claim_handle_start(worker, token) when is_pid(worker) and is_reference(token) do
    spec = [
      {
        {worker, :"$1", :"$2", :"$3", :"$4", :"$5", nil},
        [],
        [{{worker, :"$1", :"$2", :"$3", :"$4", :"$5", {:const, {:starting, token}}}}]
      }
    ]

    :ets.select_replace(@handles_table, spec) == 1
  rescue
    ArgumentError -> false
  end

  @spec cancel_handle_start(pid(), reference()) :: boolean()
  def cancel_handle_start(worker, token) when is_pid(worker) and is_reference(token) do
    spec = [
      {
        {worker, :"$1", :"$2", :"$3", :"$4", :"$5", {:starting, token}},
        [],
        [{{worker, :"$1", :"$2", :"$3", :"$4", :"$5", nil}}]
      }
    ]

    :ets.select_replace(@handles_table, spec) == 1
  rescue
    ArgumentError -> false
  end

  @spec activate_handle_cleanup(pid(), reference(), pid()) :: boolean()
  def activate_handle_cleanup(worker, token, pid)
      when is_pid(worker) and is_reference(token) and is_pid(pid) do
    spec = [
      {
        {worker, :"$1", :"$2", :"$3", :"$4", :"$5", {:starting, token}},
        [],
        [{{worker, :"$1", :"$2", :"$3", :"$4", :"$5", {:const, {:running, pid}}}}]
      }
    ]

    :ets.select_replace(@handles_table, spec) == 1
  rescue
    ArgumentError -> false
  end

  @spec clear_handle_cleanup(pid()) :: :ok
  def clear_handle_cleanup(worker) when is_pid(worker) do
    _ = :ets.update_element(@handles_table, worker, {7, nil})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @spec handle_claim_matches?(pid(), reference()) :: boolean()
  def handle_claim_matches?(worker, token) when is_pid(worker) and is_reference(token) do
    spec = [{{worker, :_, :_, :_, :_, :_, {:starting, token}}, [], [true]}]
    :ets.select_count(@handles_table, spec) == 1
  rescue
    ArgumentError -> false
  end

  @spec has_handle?(pid()) :: boolean()
  def has_handle?(worker) when is_pid(worker) do
    :ets.member(@handles_table, worker)
  rescue
    ArgumentError -> false
  end

  @spec get_handle_meta(pid()) ::
          {pid(), reference() | nil, non_neg_integer(), cleanup_state()} | nil
  def get_handle_meta(worker) when is_pid(worker) do
    spec = [
      {
        {worker, :"$1", :"$2", :_, :_, :"$3", :"$4"},
        [],
        [{{:"$1", :"$2", :"$3", :"$4"}}]
      }
    ]

    case :ets.select(@handles_table, spec) do
      [meta] -> meta
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @spec get_handle_payload(pid()) :: {module(), term()} | nil
  def get_handle_payload(worker) when is_pid(worker) do
    spec = [
      {
        {worker, :_, :_, :"$1", :"$2", :_, :_},
        [],
        [{{:"$1", :"$2"}}]
      }
    ]

    case :ets.select(@handles_table, spec) do
      [payload] -> payload
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @spec list_dead_handle_workers() :: [pid()]
  def list_dead_handle_workers do
    spec = [{{:"$1", :_, :_, :_, :_, :_, :_}, [], [:"$1"]}]

    @handles_table
    |> :ets.select(spec)
    |> Enum.reject(&Process.alive?/1)
  rescue
    ArgumentError -> []
  end

  @spec list_lease_dead_handle_workers(reference()) :: [pid()]
  def list_lease_dead_handle_workers(lease) when is_reference(lease) do
    spec = [{{:"$1", :_, lease, :_, :_, :_, :_}, [], [:"$1"]}]

    @handles_table
    |> :ets.select(spec)
    |> Enum.reject(&Process.alive?/1)
  rescue
    ArgumentError -> []
  end

  @spec has_lease_handles?(reference()) :: boolean()
  def has_lease_handles?(lease) when is_reference(lease) do
    :ets.select_count(@handles_table, [{{:_, :_, lease, :_, :_, :_, :_}, [], [true]}]) > 0
  rescue
    ArgumentError -> false
  end

  @spec bump_handle_attempts(pid()) :: non_neg_integer() | nil
  def bump_handle_attempts(worker) when is_pid(worker) do
    :ets.update_counter(@handles_table, worker, {6, 1})
  rescue
    ArgumentError -> nil
  end

  @spec delete_handle(pid()) :: :ok
  def delete_handle(worker) when is_pid(worker) do
    :ets.delete(@handles_table, worker)
    :ok
  rescue
    ArgumentError -> :ok
  end

  # Active worker tracking: {worker, lease}

  @spec put_worker(pid(), reference()) :: :ok
  def put_worker(worker, lease) when is_pid(worker) and is_reference(lease) do
    :ets.insert(@workers_table, {worker, lease})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @spec delete_worker(pid()) :: :ok
  def delete_worker(worker) when is_pid(worker) do
    :ets.delete(@workers_table, worker)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @spec list_lease_workers(reference()) :: [pid()]
  def list_lease_workers(lease) when is_reference(lease) do
    @workers_table
    |> :ets.tab2list()
    |> Enum.reduce([], fn
      {worker, ^lease}, acc ->
        if Process.alive?(worker) do
          [worker | acc]
        else
          :ets.delete(@workers_table, worker)
          acc
        end

      _, acc ->
        acc
    end)
  rescue
    ArgumentError -> []
  end

  @spec has_live_lease_workers?(reference()) :: boolean()
  def has_live_lease_workers?(lease) when is_reference(lease) do
    list_lease_workers(lease) != []
  end

  # Workspace tuple: {lease, caller, path, status, attempts}
  # status: :reserved | :creating | :active | :pending_empty_cleanup
  #         | :pending_cleanup | :handle_close_failed | :handle_close_failed_released

  @spec put_workspace(reference(), pid(), Path.t(), :active | :reserved) :: :ok
  def put_workspace(lease, caller, path, status \\ :active)
      when is_reference(lease) and is_pid(caller) and is_binary(path) and
             status in [:active, :reserved] do
    :ets.insert(@workspaces_table, {lease, caller, path, status, 0})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @spec begin_workspace_create(reference()) :: boolean()
  def begin_workspace_create(lease) when is_reference(lease) do
    spec = [
      {
        {lease, :"$1", :"$2", :reserved, :"$3"},
        [],
        [{{lease, :"$1", :"$2", :creating, :"$3"}}]
      }
    ]

    :ets.select_replace(@workspaces_table, spec) == 1
  rescue
    ArgumentError -> false
  end

  @spec abort_workspace_create(reference()) :: boolean()
  def abort_workspace_create(lease) when is_reference(lease) do
    spec = [
      {
        {lease, :"$1", :"$2", :creating, :"$3"},
        [],
        [{{lease, :"$1", :"$2", :reserved, :"$3"}}]
      }
    ]

    :ets.select_replace(@workspaces_table, spec) == 1
  rescue
    ArgumentError -> false
  end

  @spec activate_workspace(reference()) :: boolean()
  def activate_workspace(lease) when is_reference(lease) do
    spec = [
      {
        {lease, :"$1", :"$2", :reserved, :"$3"},
        [],
        [{{lease, :"$1", :"$2", :active, :"$3"}}]
      },
      {
        {lease, :"$1", :"$2", :creating, :"$3"},
        [],
        [{{lease, :"$1", :"$2", :active, :"$3"}}]
      }
    ]

    :ets.select_replace(@workspaces_table, spec) == 1
  rescue
    ArgumentError -> false
  end

  @spec delete_reserved_workspace(reference()) :: boolean()
  def delete_reserved_workspace(lease) when is_reference(lease) do
    :ets.select_delete(@workspaces_table, [{{lease, :_, :_, :reserved, :_}, [], [true]}]) == 1
  rescue
    ArgumentError -> false
  end

  @spec workspace_pending_cleanup?(reference(), :full | :empty) :: boolean()
  def workspace_pending_cleanup?(lease, :full) when is_reference(lease) do
    match?({_caller, _path, :pending_cleanup, _attempts}, get_workspace(lease))
  end

  def workspace_pending_cleanup?(lease, :empty) when is_reference(lease) do
    match?({_caller, _path, :pending_empty_cleanup, _attempts}, get_workspace(lease))
  end

  @spec get_workspace(reference()) ::
          {pid(), Path.t(), workspace_status(), non_neg_integer()} | nil
  def get_workspace(lease) when is_reference(lease) do
    case :ets.lookup(@workspaces_table, lease) do
      [{^lease, caller, path, status, attempts}] -> {caller, path, status, attempts}
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @spec mark_workspace_close_failed(reference()) :: :ok
  def mark_workspace_close_failed(lease) when is_reference(lease) do
    spec = [
      {
        {lease, :"$1", :"$2", :active, :"$3"},
        [],
        [{{lease, :"$1", :"$2", :handle_close_failed, :"$3"}}]
      },
      {
        {lease, :"$1", :"$2", :pending_cleanup, :"$3"},
        [],
        [{{lease, :"$1", :"$2", :handle_close_failed_released, :"$3"}}]
      }
    ]

    _ = :ets.select_replace(@workspaces_table, spec)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @spec release_workspace(reference(), pid()) :: :ok
  def release_workspace(lease, caller) when is_reference(lease) and is_pid(caller) do
    _ = :ets.select_delete(@workspaces_table, [{{lease, caller, :_, :reserved, :_}, [], [true]}])

    spec = [
      {
        {lease, caller, :"$1", :creating, :"$2"},
        [],
        [{{lease, caller, :"$1", :pending_empty_cleanup, :"$2"}}]
      },
      {
        {lease, caller, :"$1", :active, :"$2"},
        [],
        [{{lease, caller, :"$1", :pending_cleanup, :"$2"}}]
      },
      {
        {lease, caller, :"$1", :handle_close_failed, :"$2"},
        [],
        [{{lease, caller, :"$1", :handle_close_failed_released, :"$2"}}]
      }
    ]

    _ = :ets.select_replace(@workspaces_table, spec)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @spec workspace_close_failed?(reference()) :: boolean()
  def workspace_close_failed?(lease) when is_reference(lease) do
    case get_workspace(lease) do
      {_caller, _path, status, _attempts}
      when status in [:handle_close_failed, :handle_close_failed_released] ->
        true

      _ ->
        false
    end
  end

  @spec mark_workspace_pending(reference()) ::
          {:full | :empty, pid(), Path.t(), non_neg_integer()}
          | :handle_close_failed
          | :retained
          | :reserved
          | nil
  def mark_workspace_pending(lease) when is_reference(lease) do
    case :ets.lookup(@workspaces_table, lease) do
      [{^lease, _caller, _path, :retained, _attempts}] ->
        :retained

      _ ->
        if lease_close_failed?(lease) do
          :handle_close_failed
        else
          do_mark_workspace_pending(lease)
        end
    end
  rescue
    ArgumentError -> nil
  end

  defp do_mark_workspace_pending(lease) do
    case :ets.lookup(@workspaces_table, lease) do
      [{^lease, _caller, _path, :retained, _attempts}] ->
        :retained

      [{^lease, _caller, _path, status, _attempts}]
      when status in [:handle_close_failed, :handle_close_failed_released] ->
        :handle_close_failed

      [{^lease, _caller, _path, :reserved, _attempts}] ->
        if delete_reserved_workspace(lease), do: :reserved, else: mark_workspace_pending(lease)

      [{^lease, caller, path, :creating, attempts}] ->
        spec = [
          {
            {lease, :"$1", :"$2", :creating, :"$3"},
            [],
            [{{lease, :"$1", :"$2", :pending_empty_cleanup, :"$3"}}]
          }
        ]

        if :ets.select_replace(@workspaces_table, spec) == 1 do
          {:empty, caller, path, attempts}
        else
          mark_workspace_pending(lease)
        end

      [{^lease, caller, path, :pending_empty_cleanup, attempts}] ->
        {:empty, caller, path, attempts}

      [{^lease, caller, path, :active, attempts}] ->
        spec = [
          {
            {lease, :"$1", :"$2", :active, :"$3"},
            [],
            [{{lease, :"$1", :"$2", :pending_cleanup, :"$3"}}]
          }
        ]

        if :ets.select_replace(@workspaces_table, spec) == 1 do
          {:full, caller, path, attempts}
        else
          mark_workspace_pending(lease)
        end

      [{^lease, caller, path, :pending_cleanup, attempts}] ->
        {:full, caller, path, attempts}

      [] ->
        nil
    end
  end

  @spec retain_workspace(reference()) :: boolean()
  def retain_workspace(lease) when is_reference(lease) do
    spec =
      for status <- [
            :creating,
            :active,
            :pending_empty_cleanup,
            :pending_cleanup,
            :handle_close_failed,
            :handle_close_failed_released
          ] do
        {{lease, :"$1", :"$2", status, :_}, [], [{{lease, :"$1", :"$2", :retained, 0}}]}
      end

    :ets.select_replace(@workspaces_table, spec) == 1
  rescue
    ArgumentError -> false
  end

  @spec workspace_retained?(reference()) :: boolean()
  def workspace_retained?(lease) when is_reference(lease) do
    match?({_caller, _path, :retained, _attempts}, get_workspace(lease))
  end

  @spec list_retained_workspaces() :: [
          {reference(), pid(), Path.t(), :retained, non_neg_integer()}
        ]
  def list_retained_workspaces do
    :ets.select(@workspaces_table, [{{:"$1", :"$2", :"$3", :retained, :"$4"}, [], [:"$_"]}])
  rescue
    ArgumentError -> []
  end

  @spec bump_workspace_attempts(reference()) :: non_neg_integer() | nil
  def bump_workspace_attempts(lease) when is_reference(lease) do
    :ets.update_counter(@workspaces_table, lease, {5, 1})
  rescue
    ArgumentError -> nil
  end

  @spec delete_workspace(reference()) :: :ok
  def delete_workspace(lease) when is_reference(lease) do
    :ets.delete(@workspaces_table, lease)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @spec delete_workspace_if_present(reference()) :: boolean()
  def delete_workspace_if_present(lease) when is_reference(lease) do
    :ets.select_delete(@workspaces_table, [{{lease, :_, :_, :_, :_}, [], [true]}]) == 1
  rescue
    ArgumentError -> false
  end

  @spec list_workspaces() :: [
          {reference(), pid(), Path.t(), workspace_status(), non_neg_integer()}
        ]
  def list_workspaces do
    :ets.tab2list(@workspaces_table)
  rescue
    ArgumentError -> []
  end

  @spec list_pending_workspaces() :: [
          {reference(), pid(), Path.t(), workspace_status(), non_neg_integer()}
        ]
  def list_pending_workspaces do
    @workspaces_table
    |> :ets.tab2list()
    |> Enum.filter(fn {_lease, caller, _path, status, _attempts} ->
      status != :retained and
        (status in [:pending_cleanup, :pending_empty_cleanup, :handle_close_failed_released] or
           not Process.alive?(caller))
    end)
  rescue
    ArgumentError -> []
  end

  @spec put_quiet_logger(reference(), pid(), pid() | nil) :: :ok
  def put_quiet_logger(token, task_pid, gl_pid)
      when is_reference(token) and is_pid(task_pid) do
    :ets.insert(@meta_table, {:quiet_logger, token, task_pid, gl_pid})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @spec clear_quiet_logger(reference()) :: :ok
  def clear_quiet_logger(token) when is_reference(token) do
    _ = :ets.select_delete(@meta_table, [{{:quiet_logger, token, :_, :_}, [], [true]}])
    :ok
  rescue
    ArgumentError -> :ok
  end

  @spec get_quiet_logger() :: {reference(), pid(), pid() | nil} | nil
  def get_quiet_logger do
    case :ets.lookup(@meta_table, :quiet_logger) do
      [{:quiet_logger, token, task_pid, gl_pid}] ->
        if Process.alive?(task_pid) do
          {token, task_pid, gl_pid}
        else
          clear_quiet_logger(token)
          nil
        end

      [] ->
        nil
    end
  rescue
    ArgumentError -> nil
  end

  @spec workspace_count() :: non_neg_integer()
  def workspace_count do
    case :ets.info(@workspaces_table, :size) do
      count when is_integer(count) -> count
      _ -> 0
    end
  rescue
    ArgumentError -> 0
  end

  @spec handle_count() :: non_neg_integer()
  def handle_count do
    case :ets.info(@handles_table, :size) do
      count when is_integer(count) -> count
      _ -> 0
    end
  rescue
    ArgumentError -> 0
  end

  @doc false
  @spec send_cleanup_request(atom(), pos_integer(), (-> any()), keyword()) ::
          {:ok, :gen_server.request_id()} | {:error, :busy} | :error
  def send_cleanup_request(label, timeout_ms, fun, opts \\ [])
      when is_atom(label) and is_integer(timeout_ms) and timeout_ms > 0 and is_function(fun, 0) do
    pool = Keyword.get(opts, :pool, AB.Bench.Cleanups)

    case Process.whereis(pool) do
      pid when is_pid(pid) ->
        case Process.info(pid, :message_queue_len) do
          {:message_queue_len, len} when len < @max_cleanup_queue_len ->
            child = build_cleanup_child(label, timeout_ms, fun, opts)
            {:ok, :gen_server.send_request(pid, {:start_child, child})}

          {:message_queue_len, _len} ->
            {:error, :busy}

          nil ->
            :error
        end

      nil ->
        :error
    end
  end

  @doc false
  @spec start_cleanup_task(atom(), pos_integer(), (-> any()), keyword()) :: {:ok, pid()} | :error
  def start_cleanup_task(label, timeout_ms, fun, opts \\ [])
      when is_atom(label) and is_integer(timeout_ms) and timeout_ms > 0 and is_function(fun, 0) do
    case send_cleanup_request(label, timeout_ms, fun, opts) do
      {:ok, req_id} ->
        case :gen_server.wait_response(req_id, @cleanup_start_timeout) do
          {:reply, {:ok, pid}} -> {:ok, pid}
          _ -> :error
        end

      _ ->
        :error
    end
  end

  defp build_cleanup_child(label, timeout_ms, fun, opts) do
    start_timeout_ms = Keyword.get(opts, :start_timeout_ms, @cleanup_start_timeout)
    claim = Keyword.get(opts, :claim)

    default_heap =
      if label == :adapter_handle, do: @handle_cleanup_heap_words, else: @cleanup_heap_words

    heap_words = Keyword.get(opts, :max_heap_words, default_heap)
    now_ms = System.monotonic_time(:millisecond)
    start_deadline_ms = now_ms + start_timeout_ms
    run_deadline_ms = now_ms + timeout_ms

    wrapped = fn ->
      Process.set_label({:ab, :bench_cleanup, label})
      Logger.metadata(rung: 19)

      if label == :adapter_handle and json_io_redirect_active?() do
        redirect_to_stderr()
      end

      Process.flag(:max_heap_size, %{
        size: heap_words,
        include_shared_binaries: true,
        kill: true,
        error_logger: true
      })

      remaining = max(run_deadline_ms - System.monotonic_time(:millisecond), 1)
      _ = :timer.kill_after(remaining)

      should_run? =
        case claim do
          {worker, token} -> activate_handle_cleanup(worker, token, self())
          nil -> true
        end

      if should_run? do
        try do
          fun.()
        rescue
          _ -> :ok
        catch
          _, _ -> :ok
        end
      end
    end

    mfa = {__MODULE__, :start_bounded_task, [start_deadline_ms, claim, wrapped]}
    {mfa, :temporary, :brutal_kill, :worker, [Task]}
  end

  @max_retained_handle_retries 3

  @doc false
  @spec retain_handle(reference(), module(), term()) :: :ok
  def retain_handle(lease, adapter, handle) when is_reference(lease) and is_atom(adapter) do
    key = {:retained_handles, lease}

    existing =
      case :ets.lookup(@meta_table, key) do
        [{^key, list}] when is_list(list) -> list
        _ -> []
      end

    already_present? =
      Enum.any?(existing, fn {a, h, _left} -> a == adapter and h == handle end)

    updated =
      if already_present? do
        existing
      else
        [{adapter, handle, @max_retained_handle_retries} | Enum.take(existing, 31)]
      end

    :ets.insert(@meta_table, {key, updated})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc false
  @spec retained_handles(reference()) :: [{module(), term()}]
  def retained_handles(lease) when is_reference(lease) do
    case :ets.lookup(@meta_table, {:retained_handles, lease}) do
      [{{:retained_handles, ^lease}, list}] when is_list(list) ->
        Enum.map(list, fn {adapter, handle, _left} -> {adapter, handle} end)

      _ ->
        []
    end
  rescue
    ArgumentError -> []
  end

  @doc false
  @spec retry_retained_handles(reference()) :: :ok | {:error, :handles_remaining}
  def retry_retained_handles(lease) when is_reference(lease) do
    key = {:retained_handles, lease}

    case :ets.lookup(@meta_table, key) do
      [{{:retained_handles, ^lease}, handles}] when is_list(handles) and handles != [] ->
        remaining =
          Enum.flat_map(handles, fn {adapter, handle, left} ->
            closed? =
              try do
                adapter.close(handle) == :ok
              rescue
                _ -> false
              catch
                _, _ -> false
              end

            cond do
              closed? -> []
              left > 1 -> [{adapter, handle, left - 1}]
              true -> []
            end
          end)

        if remaining == [] do
          :ets.delete(@meta_table, key)
          :ok
        else
          :ets.insert(@meta_table, {key, remaining})
          {:error, :handles_remaining}
        end

      _ ->
        :ok
    end
  rescue
    ArgumentError -> :ok
  end

  @doc false
  @spec clear_retained_handles(reference()) :: :ok
  def clear_retained_handles(lease) when is_reference(lease) do
    :ets.delete(@meta_table, {:retained_handles, lease})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc false
  @spec start_bounded_task(integer(), {pid(), reference()} | nil, (-> any())) ::
          {:ok, pid()} | :ignore
  def start_bounded_task(start_deadline_ms, claim, fun) do
    claim_valid? =
      case claim do
        {worker, token} -> handle_claim_matches?(worker, token)
        nil -> true
      end

    if claim_valid? and System.monotonic_time(:millisecond) < start_deadline_ms do
      Task.start_link(fun)
    else
      :ignore
    end
  end

  defp json_io_redirect_active? do
    match?({_tok, _pid, gl} when is_pid(gl), get_quiet_logger())
  end

  defp redirect_to_stderr do
    case Process.whereis(:standard_error) do
      stderr when is_pid(stderr) ->
        try do
          Process.group_leader(self(), stderr)
        rescue
          ArgumentError -> :ok
        end

      _ ->
        :ok
    end
  end
end
