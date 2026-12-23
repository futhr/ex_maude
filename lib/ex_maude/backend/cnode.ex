defmodule ExMaude.Backend.CNode do
  @moduledoc """
  C-Node backend for ExMaude.

  This backend communicates with Maude via a C-Node bridge process that uses
  Erlang distribution protocol for structured binary communication.

  ## Features

    * Full process isolation - C-Node crash doesn't affect the BEAM
    * Ref-tagged Erlang distribution messages around Maude text commands

  ## Trade-offs

    * Requires compiled C code (maude_bridge binary)
    * More complex deployment (native dependency)
    * Requires Erlang distribution (epmd must be running)

  ## Bridge and interpreter ownership

  The bridge's port is its lifeline. When the port closes, because the worker
  stopped or was killed or because the VM is gone, the bridge kills Maude's
  process group and exits, also in the middle of a command. It watches the
  distribution connection in the same way and answers the node's ticks while a
  command runs, so a command may take longer than the tick time.

  ## Requirements

  The C-Node bridge binary must be compiled:

      cd c_src && make

  Or it will be compiled automatically if `elixir_make` is configured.

  ## Configuration

      config :ex_maude,
        backend: :cnode,
        timeout: 30_000,
        max_response_bytes: 16_777_216

  """

  @behaviour ExMaude.Backend

  use GenServer
  require Logger

  alias ExMaude.{Binary, Command, Config, Dispatch, Error, Guard, Parser, Preloads, Telemetry}

  @default_timeout 30_000
  @default_max_response_bytes 16 * 1024 * 1024
  @maximum_response_bytes 2_147_483_000
  @ping_timeout 2_000
  @health_check_interval 5_000
  @connect_retries 10
  @connect_retry_delay 500
  @node_name_slots 1_024
  # Grace period on top of the command timeout for the bridge's own
  # timeout reply ({Ref, {:error, :read_failed}}) to arrive before we
  # give up on the receive.
  @reply_grace 500
  @max_cookie_bytes 255

  @typedoc """
  Internal state for the C-Node backend GenServer.
  """
  @type t :: %__MODULE__{
          cnode_name: atom() | nil,
          port: port() | nil,
          os_pid: non_neg_integer() | nil,
          maude_path: String.t() | nil,
          cookie: String.t(),
          connected: boolean(),
          max_response_bytes: pos_integer()
        }

  defstruct [
    :cnode_name,
    :port,
    :os_pid,
    :maude_path,
    cookie: "",
    connected: false,
    max_response_bytes: @default_max_response_bytes
  ]

  # Client API

  @impl ExMaude.Backend
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts)
  end

  @impl ExMaude.Backend
  def execute(server, command, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, Config.timeout(@default_timeout))
    Dispatch.call(server, :execute, command, timeout, Keyword.get(opts, :deadline_ms, :none))
  end

  @impl ExMaude.Backend
  def load_file(server, path) do
    Dispatch.call(server, :load_file, path, Config.timeout(@default_timeout))
  end

  @impl ExMaude.Backend
  def alive?(server) do
    GenServer.call(server, :alive?)
  catch
    :exit, _ -> false
  end

  @impl ExMaude.Backend
  def stop(server) do
    GenServer.stop(server, :normal)
  end

  # Server callbacks

  @impl GenServer
  def init(opts) do
    # Supervisor shutdown must run terminate/2 so the bridge is stopped.
    Process.flag(:trap_exit, true)

    maude_path = opts[:maude_path] || Binary.find() || "maude"
    cookie = opts[:cookie] || get_cookie()
    startup_timeout = opts[:startup_timeout_ms] || @default_timeout
    pool = Keyword.get(opts, :pool, :ex_maude_pool)
    preload_modules = Preloads.for_pool(pool, opts[:preload_modules])
    max_response_bytes = response_limit(opts[:max_response_bytes])

    state = %__MODULE__{
      maude_path: maude_path,
      cookie: cookie,
      max_response_bytes: max_response_bytes
    }

    result =
      with {:ok, state} <- start_cnode(state),
           {:ok, state} <- await_bridge_ready(state, startup_timeout),
           :ok <- preload_cnode_modules(state, preload_modules) do
        {:ok, state}
      end

    case result do
      {:ok, state} ->
        Preloads.mark_loaded(pool, preload_modules)
        schedule_health_check()
        # The bridge ends Maude with the VM by itself; see ExMaude.Guard.
        emit_telemetry(:start, %{maude_path: maude_path, guarded: true})
        {:ok, state}

      {:error, reason, state} ->
        cleanup_cnode(state)
        {:stop, {:cnode_start_failed, reason}}

      {:error, reason} ->
        {:stop, {:cnode_start_failed, reason}}
    end
  end

  @impl GenServer
  def handle_call({:execute, command, request}, from, %{connected: true} = state) do
    command = Command.normalize(command)

    run({:execute, command}, request, from, state, fn ->
      Telemetry.command_started(:cnode, command)
    end)
  end

  def handle_call({:execute, _, _}, _, %{connected: false} = state) do
    {:reply, {:error, Error.exception(:not_connected, "C-Node not connected")}, state}
  end

  def handle_call({:load_file, path, request}, from, %{connected: true} = state) do
    run({:load_file, path}, request, from, state, fn -> :ok end)
  end

  def handle_call({:load_file, _, _}, _, %{connected: false} = state) do
    {:reply, {:error, Error.exception(:not_connected, "C-Node not connected")}, state}
  end

  def handle_call(:alive?, _, state) do
    {:reply, state.connected, state}
  end

  @impl GenServer
  def handle_info(:health_check, state) do
    case send_cnode_command(
           state.cnode_name,
           :ping,
           @ping_timeout,
           state.max_response_bytes
         ) do
      :pong ->
        schedule_health_check()
        {:noreply, %{state | connected: true}}

      other ->
        # A bridge that stops answering pings is gone for good as far as
        # this worker is concerned — stop so the pool starts a fresh one
        # instead of serving :not_connected forever.
        Logger.warning("C-Node health check failed: #{inspect(other)}")
        emit_telemetry(:crash, %{reason: :health_check_failed})
        {:stop, {:shutdown, :health_check_failed}, state}
    end
  end

  def handle_info({:nodedown, node}, %{cnode_name: node} = state) do
    Logger.error("C-Node #{node} went down")
    emit_telemetry(:crash, %{node: node})
    {:stop, :nodedown, state}
  end

  def handle_info({port, {:data, data}}, %{port: port} = state) do
    output = to_string(data)
    Logger.debug("C-Node output: #{String.trim(output)}")

    # The READY signal may be mixed with other startup output. The bridge
    # prints it after its own ei_connect to this node succeeded, so the
    # first connect attempt normally succeeds immediately.
    if String.contains?(output, "READY") and not state.connected do
      Logger.info("C-Node ready, connecting...")
      handle_info({:connect_retry, @connect_retries}, state)
    else
      {:noreply, state}
    end
  end

  def handle_info({:connect_retry, 0}, state) do
    Logger.error("Failed to connect to C-Node after all retries: #{state.cnode_name}")
    {:stop, {:connect_failed, :retries_exhausted}, state}
  end

  def handle_info({:connect_retry, retries_left}, %{connected: false} = state) do
    if Node.connect(state.cnode_name) do
      Node.monitor(state.cnode_name, true)
      Logger.info("Connected to C-Node: #{state.cnode_name}")
      {:noreply, %{state | connected: true}}
    else
      Logger.warning(
        "Connect attempt to #{state.cnode_name} failed, #{retries_left - 1} retries left"
      )

      Process.send_after(self(), {:connect_retry, retries_left - 1}, @connect_retry_delay)
      {:noreply, state}
    end
  end

  def handle_info({:connect_retry, _}, state) do
    # Already connected — a stale retry message.
    {:noreply, state}
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    Logger.error("C-Node process exited with status #{status}")
    emit_telemetry(:crash, %{exit_status: status})
    {:stop, {:cnode_exit, status}, state}
  end

  def handle_info(_, state) do
    {:noreply, state}
  end

  @impl GenServer
  def terminate(reason, state) do
    Logger.debug("ExMaude.Backend.CNode terminating: #{inspect(reason)}")
    cleanup_cnode(state)
  rescue
    _ -> :ok
  end

  # Private functions

  defp start_cnode(state) do
    bridge_path = bridge_executable()

    cond do
      not File.exists?(bridge_path) ->
        {:error, {:missing_binary, bridge_path}}

      not Node.alive?() ->
        {:error, :node_not_distributed}

      true ->
        # Keep the distribution cookie out of process-listing arguments.
        with {:ok, {node_name_str, cnode_name_atom}} <- generate_node_name(),
             {:ok, cookie_frame} <- encode_cookie_handshake(state.cookie) do
          args = [node_name_str, state.maude_path, Atom.to_string(Node.self())]

          port =
            Port.open(
              {:spawn_executable, bridge_path},
              [
                :binary,
                :exit_status,
                :use_stdio,
                :stderr_to_stdout,
                {:args, args},
                :stream
              ]
            )

          true = Port.command(port, cookie_frame)
          {:os_pid, os_pid} = Port.info(port, :os_pid)

          {:ok,
           %{
             state
             | port: port,
               os_pid: os_pid,
               cnode_name: cnode_name_atom
           }}
        end
    end
  end

  @doc false
  @spec encode_cookie_handshake(String.t()) :: {:ok, binary()} | {:error, :invalid_cookie}
  def encode_cookie_handshake(cookie)
      when is_binary(cookie) and byte_size(cookie) in 1..@max_cookie_bytes do
    {:ok, <<byte_size(cookie)::unsigned-big-32, cookie::binary>>}
  end

  def encode_cookie_handshake(_), do: {:error, :invalid_cookie}

  defp run(operation, request, from, state, on_admitted) do
    case Dispatch.admit(request, from) do
      {:ok, request} ->
        on_admitted.()
        started = System.monotonic_time()

        # Neither a caller that dies nor a shutdown may leave this worker
        # waiting for the bridge.
        caller = Process.monitor(elem(from, 0))

        response =
          send_cnode_command(
            state.cnode_name,
            operation,
            request.budget,
            state.max_response_bytes,
            %{caller: caller, parent: parent(), port: state.port}
          )

        Process.demonitor(caller, [:flush])

        measurements = %{
          queue_time: max(started - request.submitted, 0),
          duration: System.monotonic_time() - started
        }

        settle(operation, response, measurements, {request, from}, state)

      {:error, outcome} ->
        Dispatch.refuse(outcome, request, :cnode, state)
    end
  end

  defp settle(_, {:error, %Error{type: :timeout}}, _, {request, _}, state),
    do: stop_on_bridge_failure(Error.timeout(request.timeout), state)

  defp settle(_, {:error, %Error{} = err}, _, _, state), do: stop_on_bridge_failure(err, state)

  defp settle(_, {:error, :caller_lost}, measurements, _, state) do
    Dispatch.completed(:cnode, :caller_lost, measurements)
    {:stop, {:shutdown, :caller_lost}, state}
  end

  # The supervisor asked this worker to stop; terminate/2 stops the bridge.
  defp settle(_, {:error, {:stopping, reason}}, _, _, state), do: {:stop, reason, state}

  defp settle(operation, response, measurements, {request, from}, state) do
    case Dispatch.settle(request, from) do
      :ok ->
        result = interpret(operation, response)
        Dispatch.completed(:cnode, Dispatch.result_outcome(result), measurements)
        {:reply, result, state}

      {:error, outcome} ->
        # Nobody saw this result, yet the command may have changed the session.
        Dispatch.completed(:cnode, outcome, measurements)
        {:stop, {:shutdown, outcome}, Dispatch.unseen(request), state}
    end
  end

  defp parent do
    case Process.get(:"$ancestors") do
      [pid | _] when is_pid(pid) -> pid
      [name | _] when is_atom(name) -> Process.whereis(name)
      _ -> nil
    end
  end

  defp interpret({:execute, _}, {:ok, raw}), do: Parser.parse_backend_response(raw)

  defp interpret({:execute, _}, other),
    do: {:error, Error.exception(:cnode_error, inspect(other))}

  defp interpret({:load_file, _}, :ok), do: :ok
  defp interpret({:load_file, _}, {:ok, output}), do: parse_load_response(output)

  # Semantic load failure (Maude warning/error text) — the session is still
  # healthy, keep the worker.
  defp interpret({:load_file, _}, {:error, output}), do: {:error, Error.from_output(output)}

  # A timeout or bridge-level failure leaves the bridge's Maude session in
  # an indeterminate state — Maude cannot cancel an in-flight computation,
  # and its eventual output would be misattributed to the next caller.
  # Reply, then stop so the pool starts a fresh bridge + Maude pair.
  defp stop_on_bridge_failure(%Error{} = err, state) do
    if err.type == :timeout do
      emit_telemetry(:timeout, %{timeout_ms: err.details.timeout_ms})
    end

    Dispatch.completed(:cnode, Dispatch.failure_outcome(err))
    {:stop, {:shutdown, {:bridge_failure, err.type}}, Dispatch.retiring({:error, err}), state}
  end

  # Sends a ref-tagged request and selectively receives the matching
  # {ref, reply}. Stale replies from previously timed-out commands carry a
  # different ref, are never matched here, and drain through the GenServer's
  # handle_info catch-all instead of being misattributed.
  defp send_cnode_command(cnode_name, request, timeout, max_response_bytes, watch \\ %{}) do
    ref = make_ref()
    caller = watch[:caller]
    parent = watch[:parent]
    port = watch[:port]

    try do
      send(
        {:any, cnode_name},
        build_request(request, ref, timeout, max_response_bytes)
      )

      receive do
        {^ref, response} -> normalize_response(response, timeout, max_response_bytes)
        {:DOWN, ^caller, :process, _, _} -> {:error, :caller_lost}
        {:EXIT, ^parent, reason} when is_pid(parent) -> {:error, {:stopping, reason}}
        # The bridge is gone, so no reply can come.
        {^port, {:exit_status, status}} when is_port(port) -> {:error, Error.crash(status)}
      after
        timeout + @reply_grace ->
          {:error, Error.timeout(timeout)}
      end
    catch
      kind, reason ->
        Logger.error("C-Node command failed: #{kind} - #{inspect(reason)}")
        {:error, Error.exception(:cnode_error, inspect(reason))}
    end
  end

  defp build_request({:execute, command}, ref, timeout, max_response_bytes),
    do: {:execute, ref, command, timeout, max_response_bytes}

  defp build_request({:load_file, path}, ref, timeout, max_response_bytes),
    do: {:load_file, ref, path, timeout, max_response_bytes}

  defp build_request(:ping, ref, _, _), do: {:ping, ref}

  # Bridge replies: {:ok, output} / :ok / :pong pass through; atom error
  # reasons are infrastructure failures (:read_timeout maps to the caller's
  # command deadline, :maude_eof to a crashed interpreter); binary error
  # payloads are semantic Maude output and keep their shape for the caller
  # to interpret.
  defp normalize_response({:ok, output}, _, _), do: {:ok, output}
  defp normalize_response(:ok, _, _), do: :ok
  defp normalize_response(:pong, _, _), do: :pong

  defp normalize_response({:error, :read_timeout}, timeout, _),
    do: {:error, Error.timeout(timeout)}

  defp normalize_response({:error, :maude_eof}, _, _),
    do: {:error, Error.crash(0)}

  defp normalize_response({:error, :response_too_large}, _, max_response_bytes),
    do: {:error, Error.response_too_large(max_response_bytes)}

  defp normalize_response({:error, reason}, _, _) when is_atom(reason),
    do: {:error, Error.exception(:cnode_error, "bridge failure: #{reason}")}

  defp normalize_response({:error, output}, _, _) when is_binary(output),
    do: {:error, output}

  defp normalize_response(other, _, _),
    do: {:error, Error.exception(:cnode_error, "unexpected bridge reply: #{inspect(other)}")}

  defp schedule_health_check do
    Process.send_after(self(), :health_check, @health_check_interval)
  end

  defp bridge_executable do
    priv_dir = Binary.priv_dir()
    Path.join(priv_dir, "maude_bridge")
  end

  defp get_cookie do
    case Node.get_cookie() do
      :nocookie -> "exmaude"
      cookie -> Atom.to_string(cookie)
    end
  end

  @doc false
  # sobelow_skip ["DOS.BinToAtom"]
  defp generate_node_name do
    # Distribution node names are atoms. Reuse a bounded set of slots so
    # worker restarts cannot grow the VM's atom table without limit.
    with {:ok, id} <- reserve_node_slot() do
      node_str = "maude_bridge_#{id}"
      # Extract hostname from current node (e.g., test@studio -> studio)
      hostname =
        Node.self()
        |> Atom.to_string()
        |> String.split("@")
        |> List.last()

      # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
      node_atom = :"maude_bridge_#{id}@#{hostname}"
      {:ok, {node_str, node_atom}}
    end
  end

  @doc false
  @spec reserve_node_slot(non_neg_integer()) :: {:ok, non_neg_integer()} | {:error, atom()}
  def reserve_node_slot(start \\ :erlang.unique_integer([:positive, :monotonic])) do
    Enum.find_value(0..(@node_name_slots - 1), {:error, :node_slots_exhausted}, fn offset ->
      slot = rem(start + offset, @node_name_slots)

      case :global.register_name({__MODULE__, node(), slot}, self()) do
        :yes -> {:ok, slot}
        :no -> nil
      end
    end)
  end

  defp await_bridge_ready(state, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    await_bridge_ready_until(state, deadline, "")
  end

  defp await_bridge_ready_until(state, deadline, output) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {port, {:data, data}} when port == state.port ->
        output = output <> to_string(data)

        if String.contains?(output, "READY") do
          connect_cnode(state, @connect_retries)
        else
          await_bridge_ready_until(state, deadline, output)
        end

      {port, {:exit_status, status}} when port == state.port ->
        {:error, {:cnode_exit, status, String.trim(output)}, state}
    after
      remaining -> {:error, :cnode_connection_timeout, state}
    end
  end

  defp connect_cnode(state, 0), do: {:error, :connect_retries_exhausted, state}

  defp connect_cnode(state, retries_left) do
    if Node.connect(state.cnode_name) do
      Node.monitor(state.cnode_name, true)
      {:ok, %{state | connected: true}}
    else
      Process.sleep(@connect_retry_delay)
      connect_cnode(state, retries_left - 1)
    end
  end

  defp preload_cnode_modules(_, []), do: :ok

  defp preload_cnode_modules(state, [path | paths]) do
    timeout = Config.timeout(@default_timeout)

    case send_cnode_command(
           state.cnode_name,
           {:load_file, path},
           timeout,
           state.max_response_bytes
         ) do
      :ok ->
        preload_cnode_modules(state, paths)

      {:ok, output} ->
        case parse_load_response(output) do
          :ok -> preload_cnode_modules(state, paths)
          {:error, error} -> {:error, {:preload_failed, path, error}, state}
        end

      {:error, output} when is_binary(output) ->
        {:error, {:preload_failed, path, Error.from_output(output)}, state}

      {:error, reason} ->
        {:error, {:preload_failed, path, reason}, state}
    end
  end

  defp parse_load_response(output) do
    case Parser.parse_backend_response(output) do
      {:ok, _} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  # The bridge ends Maude's process group and then itself when it is asked to
  # stop, and also when its port closes, which is what happens if this worker
  # is killed. Its process id is never signalled.
  defp cleanup_cnode(state) do
    if state.connected, do: send({:any, state.cnode_name}, :stop)

    if state.port && Port.info(state.port) do
      exited = state.connected and bridge_exited?(state.port, 1_000)

      try do
        Port.close(state.port)
      rescue
        ArgumentError -> :ok
      end

      unless exited, do: Guard.await_exit(state.os_pid)
    end

    :ok
  rescue
    _ -> :ok
  end

  defp bridge_exited?(port, timeout) do
    receive do
      {^port, {:exit_status, _}} -> true
    after
      timeout -> false
    end
  end

  defp emit_telemetry(event, measurements) do
    Telemetry.server_event(event, measurements, %{pid: self(), backend: :cnode})
  end

  defp response_limit(bytes)
       when is_integer(bytes) and bytes in 1..@maximum_response_bytes,
       do: bytes

  defp response_limit(_), do: Config.max_response_bytes(@default_max_response_bytes)
end
