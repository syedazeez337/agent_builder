defmodule AB.Forge.Writer do
  @moduledoc """
  Dispatcher-owned process executing forge write operations.

  Write credentials are loaded from a runtime application configuration
  `:token_source` reference (`{:app_env, ...}`) so raw tokens, capturing
  closures, and OS environment variables never appear in child specifications,
  queued supervisor messages, crash reports, or child OS process environments.
  `format_status/1` redacts process state.

  Only the process recorded as `:owner` (defaulting to the caller of
  `start_link/1`) may invoke write operations. Overlapping writes to the same
  operation target are serialized inside this process so two concurrent calls
  with different intent IDs cannot both bypass the journal resend check.

  Write tasks are launched asynchronously via `:gen_server.send_request/4` with
  a bounded `:start_timeout`. Timed-out starts remain counted against
  `:max_in_flight` until the task supervisor replies or exits, and any
  late-started task is killed immediately.
  """

  use GenServer

  alias AB.Forge.{
    Comment,
    Credentials,
    Effects,
    Error,
    MergeResult,
    PullRequest,
    Supervisor,
    Types
  }

  alias AB.Observe.Label

  @default_max_in_flight 16
  @default_start_timeout 1_000
  @default_call_timeout 65_000
  @heap_limit 2_000_000

  @type writer :: GenServer.server()

  @type option ::
          {:client, atom()}
          | {:token_source, Credentials.token_source()}
          | {:owner, pid()}
          | {:max_in_flight, pos_integer()}
          | {:start_timeout, pos_integer()}
          | {:name, GenServer.name()}

  @doc """
  Validates `opts` before building the child specification so raw tokens or
  closures can never enter supervisor MFAs.
  """
  @spec child_spec([option()]) :: Supervisor.child_spec()
  def child_spec(opts) when is_list(opts) do
    _validated = validate_opts!(opts)

    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :permanent,
      shutdown: 5_000
    }
  end

  @doc """
  Starts a dispatcher-owned `AB.Forge.Writer` process.

  Options:

    * `:client` - the `AB.Forge.Supervisor` client name (default `AB.Forge`).
    * `:token_source` (required) - a runtime application config reference
      (`{:app_env, app, key}` or `{:app_env, app, key, subkey}`). Raw tokens,
      closures, and OS environment variable sources are rejected.
    * `:owner` - the sole process permitted to invoke writes (defaults to
      `self()`).
    * `:max_in_flight` - maximum concurrent write tasks including pending
      starts (default `16`).
    * `:start_timeout` - timeout in ms for starting a write task under the
      task supervisor (default `1_000`).
    * `:name` - optional registered name.
  """
  @spec start_link([option()]) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    validated = validate_opts!(opts)
    owner = validated.owner || self()
    gen_opts = if validated.name, do: [name: validated.name], else: []

    init_args = %{
      client: validated.client,
      token_source: validated.token_source,
      owner: owner,
      max_in_flight: validated.max_in_flight,
      start_timeout: validated.start_timeout
    }

    GenServer.start_link(__MODULE__, init_args, gen_opts)
  end

  @doc "Executes a `create_comment` write through this writer."
  @spec create_comment(writer(), Types.repo(), pos_integer(), String.t(), keyword()) ::
          {:ok, Comment.t()} | {:error, Error.t()}
  def create_comment(writer, repo, number, body, opts) when is_list(opts) do
    call_writer(writer, {:create_comment, repo, number, body, opts}, opts)
  end

  @doc "Executes a `create_pull_request` write through this writer."
  @spec create_pull_request(writer(), Types.repo(), map() | keyword(), keyword()) ::
          {:ok, PullRequest.t()} | {:error, Error.t()}
  def create_pull_request(writer, repo, params, opts) when is_list(opts) do
    call_writer(writer, {:create_pull_request, repo, params, opts}, opts)
  end

  @doc "Executes a `merge_pull_request` write through this writer."
  @spec merge_pull_request(writer(), Types.repo(), pos_integer(), String.t(), keyword()) ::
          {:ok, MergeResult.t()} | {:error, Error.t()}
  def merge_pull_request(writer, repo, number, expected_head_sha, opts) when is_list(opts) do
    call_writer(writer, {:merge_pull_request, repo, number, expected_head_sha, opts}, opts)
  end

  @doc false
  @spec run_write_task(
          module(),
          atom(),
          Credentials.token_source(),
          tuple(),
          pid(),
          reference(),
          pos_integer()
        ) :: :ok
  def run_write_task(adapter, client, token_source, request, writer_pid, write_ref, start_timeout) do
    op = elem(request, 0)
    Label.set(:forge_write_task, op)
    Logger.metadata(rung: 12)
    Process.flag(:max_heap_size, %{size: @heap_limit, kill: true, error_logger: false})

    receive do
      {:run, ^write_ref} ->
        result =
          case Credentials.resolve_source(:write_token, token_source, required: true) do
            {:ok, token} ->
              execute_adapter_write(adapter, client, fn -> token end, request)

            {:error, %Error{} = err} ->
              {:error, %{err | operation: op}}
          end

        send(writer_pid, {:write_result, write_ref, result})
        :ok

      {:cancel, ^write_ref} ->
        :ok
    after
      start_timeout ->
        :ok
    end
  end

  # --- GenServer callbacks ---

  @impl GenServer
  def init(%{
        client: client,
        token_source: source,
        owner: owner,
        max_in_flight: max_in_flight,
        start_timeout: start_timeout
      }) do
    Label.set(:forge_writer, String.byte_slice(inspect(client), 0, 128))
    Logger.metadata(rung: 12)
    Process.flag(:max_heap_size, %{size: @heap_limit, kill: true, error_logger: false})

    case Credentials.resolve_source(:write_token, source, required: true) do
      {:ok, _token} ->
        {:ok,
         %{
           client: client,
           token_source: source,
           owner: owner,
           max_in_flight: max_in_flight,
           start_timeout: start_timeout,
           starting: %{},
           in_flight: %{},
           active_targets: MapSet.new(),
           start_reqids: :gen_server.reqids_new()
         }}

      {:error, %Error{reason: reason}} ->
        {:stop, reason}
    end
  end

  @impl GenServer
  def format_status(status) when is_map(status) do
    Map.update(status, :state, nil, &redact_state/1)
  end

  @impl GenServer
  def handle_call({op, _a, _b, _c, _d} = request, from, state)
      when op in [:create_comment, :merge_pull_request] do
    dispatch_write(request, from, state)
  end

  def handle_call({:create_pull_request, _repo, _params, _opts} = request, from, state) do
    dispatch_write(request, from, state)
  end

  @impl GenServer
  def handle_info({:start_timeout, write_ref}, state) do
    case Map.get(state.starting, write_ref) do
      {:pending, from, op, _timer, target_key} ->
        err = Error.new(:overloaded, :task_supervisor_timeout, operation: op)
        GenServer.reply(from, {:error, err})
        # Keep the slot counted in `starting` until task_sup replies or exits.
        starting = Map.put(state.starting, write_ref, {:timed_out, op, target_key})
        {:noreply, %{state | starting: starting}}

      _other ->
        {:noreply, state}
    end
  end

  def handle_info({:write_result, write_ref, result}, state) do
    case Map.pop(state.in_flight, write_ref) do
      {{from, _op, mon_ref, target_key}, rest} ->
        Process.demonitor(mon_ref, [:flush])
        GenServer.reply(from, result)
        targets = release_target(state.active_targets, target_key)
        {:noreply, %{state | in_flight: rest, active_targets: targets}}

      {nil, _} ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, mon_ref, :process, _pid, reason} = msg, state) do
    case pop_by_monitor(state.in_flight, mon_ref) do
      {{from, op, target_key}, rest} ->
        err =
          Error.new(:unknown_outcome, {:writer_task_crashed, sanitize_exit(reason)},
            operation: op
          )

        GenServer.reply(from, {:error, err})
        targets = release_target(state.active_targets, target_key)
        {:noreply, %{state | in_flight: rest, active_targets: targets}}

      nil ->
        check_start_response(msg, state)
    end
  end

  def handle_info(msg, state) do
    check_start_response(msg, state)
  end

  # --- Helpers ---

  defp check_start_response(msg, state) do
    case :gen_server.check_response(msg, state.start_reqids, true) do
      {{:reply, {:ok, pid}}, write_ref, next_reqids} ->
        handle_task_started(pid, write_ref, %{state | start_reqids: next_reqids})

      {{:reply, {:error, reason}}, write_ref, next_reqids} ->
        handle_task_start_failed(reason, write_ref, %{state | start_reqids: next_reqids})

      {{:error, {reason, _server}}, write_ref, next_reqids} ->
        handle_task_start_failed(reason, write_ref, %{state | start_reqids: next_reqids})

      :no_request ->
        {:noreply, state}

      :no_reply ->
        {:noreply, state}
    end
  end

  defp validate_opts!(opts) do
    opts =
      Keyword.validate!(opts, [
        :token_source,
        :owner,
        :name,
        client: AB.Forge,
        max_in_flight: @default_max_in_flight,
        start_timeout: @default_start_timeout
      ])

    client = opts[:client]
    owner = opts[:owner]
    max_in_flight = opts[:max_in_flight]
    start_timeout = opts[:start_timeout]

    unless is_atom(client) and not is_nil(client) do
      raise ArgumentError, "invalid :client: #{inspect(client)}"
    end

    unless is_nil(owner) or is_pid(owner) do
      raise ArgumentError, "invalid :owner: #{inspect(owner)}"
    end

    unless is_integer(max_in_flight) and max_in_flight > 0 do
      raise ArgumentError, "invalid :max_in_flight: #{inspect(max_in_flight)}"
    end

    unless is_integer(start_timeout) and start_timeout > 0 do
      raise ArgumentError, "invalid :start_timeout: #{inspect(start_timeout)}"
    end

    source =
      case Credentials.validate_source(:write_token, opts[:token_source]) do
        {:ok, nil} ->
          raise ArgumentError, "missing required :token_source for AB.Forge.Writer"

        {:ok, valid} ->
          valid

        {:error, %Error{message: msg}} ->
          raise ArgumentError, msg
      end

    %{
      client: client,
      token_source: source,
      owner: owner,
      max_in_flight: max_in_flight,
      start_timeout: start_timeout,
      name: opts[:name]
    }
  end

  defp call_writer(writer, request, opts) do
    timeout = Keyword.get(opts, :call_timeout, @default_call_timeout)
    GenServer.call(writer, request, timeout)
  catch
    :exit, {:timeout, _} ->
      {:error, Error.new(:unknown_outcome, :writer_call_timeout, operation: elem(request, 0))}

    :exit, reason ->
      {:error, Error.new(:writer_unavailable, sanitize_exit(reason), operation: elem(request, 0))}
  end

  defp dispatch_write(request, {caller_pid, _tag} = from, state) do
    op = elem(request, 0)
    active = map_size(state.in_flight) + map_size(state.starting)
    target_key = Effects.request_target_key(request)

    cond do
      caller_pid != state.owner ->
        {:reply, {:error, Error.new(:unauthorized, :writer_owner_only, operation: op)}, state}

      active >= state.max_in_flight ->
        {:reply, {:error, Error.new(:overloaded, :writer_overloaded, operation: op)}, state}

      target_key != nil and MapSet.member?(state.active_targets, target_key) ->
        {:reply,
         {:error,
          Error.new(:reconciliation_required, :concurrent_operation_in_flight, operation: op)},
         state}

      true ->
        case Supervisor.fetch_config(state.client) do
          {:ok, config} ->
            enqueue_write_task(config, request, target_key, from, state)

          {:error, %Error{} = err} ->
            {:reply, {:error, %{err | operation: op}}, state}
        end
    end
  end

  defp enqueue_write_task(config, request, target_key, from, state) do
    op = elem(request, 0)

    case Process.whereis(config.task_sup) do
      task_sup_pid when is_pid(task_sup_pid) ->
        write_ref = make_ref()

        mfa =
          {Task, :start_link,
           [
             __MODULE__,
             :run_write_task,
             [
               config.adapter,
               state.client,
               state.token_source,
               request,
               self(),
               write_ref,
               state.start_timeout
             ]
           ]}

        child = {mfa, :temporary, 5_000, :worker, [Task]}

        next_reqids =
          :gen_server.send_request(
            task_sup_pid,
            {:start_child, child},
            write_ref,
            state.start_reqids
          )

        timer = Process.send_after(self(), {:start_timeout, write_ref}, state.start_timeout)
        starting = Map.put(state.starting, write_ref, {:pending, from, op, timer, target_key})
        targets = acquire_target(state.active_targets, target_key)

        {:noreply,
         %{state | starting: starting, active_targets: targets, start_reqids: next_reqids}}

      nil ->
        {:reply, {:error, Error.new(:overloaded, :task_supervisor_unavailable, operation: op)},
         state}
    end
  end

  defp handle_task_started(pid, write_ref, state) do
    case Map.pop(state.starting, write_ref) do
      {{:pending, from, op, timer, target_key}, rest} ->
        Process.cancel_timer(timer)
        mon_ref = Process.monitor(pid)
        send(pid, {:run, write_ref})
        in_flight = Map.put(state.in_flight, write_ref, {from, op, mon_ref, target_key})
        {:noreply, %{state | starting: rest, in_flight: in_flight}}

      {{:timed_out, _op, target_key}, rest} ->
        # Timed out while task_sup was stalled; kill late-started task and release slot.
        Process.exit(pid, :kill)
        targets = release_target(state.active_targets, target_key)
        {:noreply, %{state | starting: rest, active_targets: targets}}

      {nil, _} ->
        Process.exit(pid, :kill)
        {:noreply, state}
    end
  end

  defp handle_task_start_failed(reason, write_ref, state) do
    case Map.pop(state.starting, write_ref) do
      {{:pending, from, op, timer, target_key}, rest} ->
        Process.cancel_timer(timer)
        err = Error.new(:overloaded, {:task_start_failed, sanitize_exit(reason)}, operation: op)
        GenServer.reply(from, {:error, err})
        targets = release_target(state.active_targets, target_key)
        {:noreply, %{state | starting: rest, active_targets: targets}}

      {{:timed_out, _op, target_key}, rest} ->
        targets = release_target(state.active_targets, target_key)
        {:noreply, %{state | starting: rest, active_targets: targets}}

      {nil, _} ->
        {:noreply, state}
    end
  end

  defp pop_by_monitor(in_flight, mon_ref) do
    case Enum.find(in_flight, fn {_ref, {_from, _op, ref, _key}} -> ref == mon_ref end) do
      {write_ref, {from, op, ^mon_ref, target_key}} ->
        {{from, op, target_key}, Map.delete(in_flight, write_ref)}

      nil ->
        nil
    end
  end

  defp acquire_target(targets, nil), do: targets
  defp acquire_target(targets, key), do: MapSet.put(targets, key)

  defp release_target(targets, nil), do: targets
  defp release_target(targets, key), do: MapSet.delete(targets, key)

  defp execute_adapter_write(adapter, client, token_reader, request) do
    {fun, args} =
      case request do
        {:create_comment, repo, number, body, opts} ->
          {:do_create_comment, [client, token_reader, repo, number, body, opts]}

        {:create_pull_request, repo, params, opts} ->
          {:do_create_pull_request, [client, token_reader, repo, params, opts]}

        {:merge_pull_request, repo, number, expected_head_sha, opts} ->
          {:do_merge_pull_request, [client, token_reader, repo, number, expected_head_sha, opts]}
      end

    if Code.ensure_loaded?(adapter) and function_exported?(adapter, fun, length(args)) do
      apply(adapter, fun, args)
    else
      {:error,
       Error.new(:invalid_input, {:unsupported_adapter, adapter}, operation: elem(request, 0))}
    end
  end

  defp redact_state(%{token_source: _} = state) do
    %{state | token_source: :redacted}
  end

  defp redact_state(other), do: other

  defp sanitize_exit({reason, _mfa}) when is_atom(reason), do: reason
  defp sanitize_exit(reason) when is_atom(reason), do: reason
  defp sanitize_exit(_other), do: :exit
end
