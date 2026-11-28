defmodule AB.Journal.Disk.Log do
  @moduledoc false

  alias AB.Journal.{Record, Run}
  alias AB.Observe.{Clock, Fault}
  alias AB.Platform.{Files, Retry}

  # OTP 29's internal halt log framing. A read-only preflight is necessary
  # because OTP repair also skips corrupt *complete* items and replaces the
  # source file. Our envelopes are always smaller than OTP's MD5 threshold.
  @file_magic <<1, 2, 3, 4>>
  @opened <<6, 7, 8, 9>>
  @closed <<99, 88, 77, 11>>
  @item_magic <<98, 87, 76, 65>>
  @max_item_bytes 16_384

  @spec max_item_bytes() :: pos_integer()
  def max_item_bytes, do: @max_item_bytes

  @spec open(
          map(),
          map(),
          (Record.t(), pos_integer(), map() -> {:ok, map()} | {:error, term()}),
          integer()
        ) :: {:ok, Run.t(), map()} | {:error, term()}
  def open(options, initial, fold, deadline) do
    with :ok <- result(Fault.point([:journal, :open], %{run_id: options.run.id})),
         :ok <- await_previous_owner({:repair, options.key}),
         :ok <- await_previous_owner(options.key),
         :ok <- sharing_retry(fn -> File.mkdir_p(options.root) end, options.clock),
         :ok <- restore_repair_if_missing(options),
         {:ok, recovery} <- inspect_log(options, initial, fold, deadline),
         :ok <- prepare(options, recovery),
         :ok <- open_current(options, recovery) do
      case finish_open(options, recovery) do
        {:ok, _run, _projection} = success ->
          success

        {:error, _reason} = error ->
          _close_result = :disk_log.close(options.key)
          error
      end
    end
  end

  @spec prune(String.t(), Clock.t(), String.t()) :: :ok | {:error, term()}
  def prune(path, clock, run_id) do
    remove = fn -> Fault.run([:journal, :remove], %{run_id: run_id}, fn -> File.rm(path) end) end
    sharing_retry(remove, clock)
  end

  @spec result(term()) :: :ok | {:error, term()}
  def result(:ok), do: :ok
  def result({:error, {:file_error, _file, reason}}), do: result({:error, reason})
  def result({:error, {:storage, _reason}} = error), do: error

  def result({:error, {reason, _file}})
      when reason in [:not_a_log_file, :corrupt_log_file, :need_repair],
      do: {:error, :corrupt}

  def result({:error, :full}), do: {:error, {:storage, :enospc}}
  def result({:error, reason}) when reason in [:corrupt, :timeout], do: {:error, reason}

  def result({:error, reason}) when is_atom(reason) do
    if List.starts_with?(:erl_posix_msg.message(reason), ~c"unknown POSIX error:"),
      do: {:error, :unavailable},
      else: {:error, {:storage, reason}}
  end

  def result({:error, _reason}), do: {:error, :unavailable}

  defp await_previous_owner(name) do
    # A killed writer can leave OTP closing its file after Registry releases
    # the key. Never attach to that log or scan while its cache is flushing.
    wait = fn ->
      case :disk_log.info(name) do
        {:error, :no_such_log} -> :ok
        _ -> {:error, :ebusy}
      end
    end

    retry(wait, [:ebusy], Clock.system()) |> result()
  end

  defp inspect_log(options, initial, fold, deadline) do
    reader = fn -> :file.open(options.path, [:read, :binary, :raw, {:read_ahead, 65_536}]) end

    case retry(reader, sharing_errors(), options.clock) do
      {:ok, file} ->
        try do
          with {:ok, status} <- file_header(file) do
            scan(file, status, nil, initial, options.run.id, fold, deadline)
          end
        after
          :file.close(file)
        end

      {:error, :enoent} ->
        {:ok, %{status: :new, run: nil, projection: initial, tail: 0}}

      {:error, _reason} = error ->
        result(error)
    end
  end

  defp file_header(file) do
    case :file.read(file, 8) do
      {:ok, <<@file_magic, @opened>>} -> {:ok, :open}
      {:ok, <<@file_magic, @closed>>} -> {:ok, :closed}
      {:error, _reason} = error -> result(error)
      _ -> {:error, :corrupt}
    end
  end

  defp scan(file, status, run, state, requested_id, fold, deadline) do
    if Clock.remaining(Clock.system(), deadline) == 0 do
      {:error, :timeout}
    else
      case item(file) do
        {:ok, term, size} ->
          with {:ok, run, state} <- apply_item(term, size, run, state, requested_id, fold) do
            scan(file, status, run, state, requested_id, fold, deadline)
          end

        {:tail, tail} ->
          {:ok, %{status: status, run: run, projection: state, tail: tail}}

        {:error, _reason} = error ->
          error
      end
    end
  end

  defp item(file) do
    case :file.read(file, 8) do
      :eof -> {:tail, 0}
      {:ok, <<size::32, @item_magic>>} when size in 1..@max_item_bytes -> body(file, size)
      {:ok, bytes} when byte_size(bytes) < 8 -> partial_header(bytes)
      {:ok, _bytes} -> {:error, :corrupt}
      {:error, _reason} = error -> result(error)
    end
  end

  defp partial_header(bytes) do
    case bytes do
      <<size::32, magic::binary>> when size in 1..@max_item_bytes ->
        if binary_part(@item_magic, 0, byte_size(magic)) == magic,
          do: {:tail, byte_size(bytes)},
          else: {:error, :corrupt}

      <<_length_prefix::binary>> when byte_size(bytes) < 4 ->
        prefix_bits = (4 - byte_size(bytes)) * 8
        minimum_size = Bitwise.bsl(:binary.decode_unsigned(bytes), prefix_bits)

        if minimum_size <= @max_item_bytes,
          do: {:tail, byte_size(bytes)},
          else: {:error, :corrupt}

      _ ->
        {:error, :corrupt}
    end
  end

  defp body(file, size) do
    case :file.read(file, size) do
      {:ok, bytes} when byte_size(bytes) == size ->
        case decode(bytes) do
          {:ok, term, ^size} -> {:ok, term, size}
          _ -> {:error, :corrupt}
        end

      {:ok, <<131, _rest::binary>> = bytes} ->
        case decode(bytes) do
          {:ok, _term, _used} -> {:error, :corrupt}
          :error -> {:tail, 8 + byte_size(bytes)}
        end

      :eof ->
        {:tail, 8}

      {:ok, _bytes} ->
        {:error, :corrupt}

      {:error, _reason} = error ->
        result(error)
    end
  end

  defp decode(<<131, 80, _rest::binary>>), do: :error

  defp decode(bytes) do
    {term, used} = :erlang.binary_to_term(bytes, [:safe, :used])
    {:ok, term, used}
  rescue
    ArgumentError -> :error
  end

  defp apply_item({:run, %Run{} = run, checksum}, _size, nil, state, requested_id, _fold) do
    with :ok <- Run.validate(run),
         true <- checksum == run_checksum(run),
         true <- run.id == requested_id || {:error, :run_conflict} do
      {:ok, run, state}
    else
      {:error, reason} when reason in [:run_conflict, :unsupported_version] -> {:error, reason}
      _ -> {:error, :corrupt}
    end
  end

  defp apply_item(%Record{run_id: id} = record, size, %Run{id: id} = run, state, id, fold) do
    with {:ok, state} <- fold.(record, size, state), do: {:ok, run, state}
  end

  defp apply_item(_term, _size, _run, _state, _requested_id, _fold), do: {:error, :corrupt}

  defp prepare(options, %{tail: tail} = recovery) when tail > 0 do
    stage = repair_path(options)
    expected = recovery.projection.sequence + if(recovery.run, do: 1, else: 0)

    # OTP rewrites the log during repair. Repair a copy so power loss before
    # the repaired file is synced cannot destroy the original synced prefix.
    with {:ok, data} <- read_copy(options.path, options.clock),
         :ok <- publish(stage, data, options.clock),
         :ok <- sharing_retry(fn -> mark(stage, @opened) end, options.clock),
         :ok <- repair_copy(options, stage, expected, tail),
         {:ok, repaired} <- read_copy(stage, options.clock),
         :ok <- result(Fault.point([:journal, :before_repair_publish], %{run_id: options.run.id})),
         :ok <- publish(options.path, repaired, options.clock) do
      clean_repair(options)
    end
  end

  defp prepare(options, %{status: :open, tail: 0}) do
    # A verified complete log needs no rewrite after losing its owner.
    with :ok <- sharing_retry(fn -> mark(options.path, @closed) end, options.clock),
         do: clean_repair(options)
  end

  defp prepare(options, _recovery), do: clean_repair(options)

  defp repair_copy(options, stage, expected, tail) do
    name = {:repair, options.key}

    case open_log(name, stage, true, options.clock) do
      {:repaired, ^name, {:recovered, count}, {:badbytes, bad}} ->
        checked = if count == expected and bad == tail, do: :ok, else: {:error, :corrupt}
        synced = with :ok <- checked, do: result(:disk_log.sync(name))
        closed = result(:disk_log.close(name))
        with :ok <- synced, do: closed

      :ok ->
        _close_result = :disk_log.close(name)
        {:error, :corrupt}

      {:error, _reason} = error ->
        error
    end
  end

  defp restore_repair_if_missing(options) do
    # Windows replacement can briefly leave the destination missing. The
    # fixed repair copy remains available until publication has succeeded.
    case File.lstat(options.path) do
      {:error, :enoent} ->
        read = fn -> File.read(repair_path(options)) end

        case retry(read, sharing_errors(), options.clock) do
          {:error, :enoent} -> :ok
          {:ok, data} -> publish(options.path, data, options.clock)
          {:error, _reason} = error -> result(error)
        end

      _exists_or_unreadable ->
        :ok
    end
  end

  defp clean_repair(options) do
    stage = repair_path(options)

    with :ok <- remove_if_present(stage <> ".TMP", options.clock),
         do: remove_if_present(stage, options.clock)
  end

  defp remove_if_present(path, clock) do
    case sharing_retry(fn -> File.rm(path) end, clock) do
      {:error, {:storage, :enoent}} -> :ok
      result -> result
    end
  end

  defp repair_path(options), do: options.path <> ".repair"

  defp read_copy(path, clock) do
    case Files.read(path, file_options(clock)) do
      {:ok, _data} = success -> success
      {:error, _reason} = error -> result(error)
    end
  end

  defp publish(path, data, clock) do
    case Files.write(path, data, file_options(clock)) do
      {:ok, _path} -> :ok
      {:error, _reason} = error -> result(error)
    end
  end

  defp file_options(clock), do: [adapter: %Files.Adapter{sleep: &Clock.sleep(clock, &1)}]

  defp open_current(options, %{status: :new}),
    do: open_log(options.key, options.path, false, options.clock)

  defp open_current(options, _recovery) do
    # OTP tries its creation path when its initial read open fails. A read
    # handle keeps a Windows sharing lock from denying just that first open.
    guard = fn -> :file.open(options.path, [:read, :raw, :binary]) end

    case retry(guard, sharing_errors(), options.clock) do
      {:ok, file} ->
        try do
          open_log(options.key, options.path, false, options.clock)
        after
          :file.close(file)
        end

      {:error, _reason} = error ->
        result(error)
    end
  end

  defp open_log(name, path, repair, clock) do
    open = fn ->
      :disk_log.open(
        name: name,
        file: String.to_charlist(path),
        format: :internal,
        type: :halt,
        repair: repair,
        quiet: true
      )
    end

    case retry(open, sharing_errors(), clock) do
      {:ok, ^name} -> :ok
      {:repaired, ^name, _recovered, _badbytes} = repaired -> repaired
      {:error, _reason} = error -> result(error)
    end
  end

  defp mark(path, status) do
    with {:ok, file} <- :file.open(path, [:read, :write, :binary, :raw]) do
      try do
        with :ok <- :file.pwrite(file, 4, status), do: :file.sync(file)
      after
        :file.close(file)
      end
    end
  end

  defp finish_open(options, %{run: nil, projection: projection}) do
    run = options.run

    with :ok <- result(:disk_log.log(options.key, {:run, run, run_checksum(run)})),
         :ok <- result(:disk_log.sync(options.key)) do
      {:ok, run, projection}
    end
  end

  defp finish_open(_options, recovery), do: {:ok, recovery.run, recovery.projection}

  defp run_checksum(run), do: :crypto.hash(:sha256, :erlang.term_to_binary(run, [:deterministic]))

  defp sharing_errors do
    if AB.Platform.os_family() == :windows, do: [:eacces, :ebusy], else: []
  end

  defp sharing_retry(action, clock), do: action |> retry(sharing_errors(), clock) |> result()

  defp retry(action, errors, clock) do
    # OTP wraps filesystem errors. Unwrap them for the common retry policy.
    call = fn ->
      case action.() do
        {:error, {:file_error, _path, reason}} -> {:error, reason}
        result -> result
      end
    end

    Retry.run(call, errors, 5, 2, &Clock.sleep(clock, &1), fn _reason, attempt, delay ->
      :telemetry.execute(
        [:ab, :journal, :disk, :retry],
        %{attempt: attempt, delay_ms: delay},
        %{}
      )
    end)
  end
end
