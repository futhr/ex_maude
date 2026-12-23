defmodule ExMaude.Backend.Port do
  @moduledoc """
  Port-based backend for ExMaude.

  This backend communicates with Maude via an Erlang Port over plain pipes,
  passing `-interactive` so Maude prints its prompt for response detection
  (the same mode the C-Node and NIF backends use).

  ## Features

    * Full process isolation - Maude crashes don't affect the BEAM
    * Works with any Maude installation
    * Works without native code. With a C compiler present, the small
      `maude_guard` helper is built and used; see `ExMaude.Guard`

  ## Trade-offs

    * Port messaging and text parsing occur for every command
    * Regex-based error detection
    * Larger memory footprint per worker

  ## Configuration

      config :ex_maude,
        backend: :port,
        max_response_bytes: 16_777_216,
        use_pty: false,  # Set to true to wrap Maude in a PTY (script/unbuffer)
        guard: true      # true | false | :required, see ExMaude.Guard

  ## Timeouts and worker lifecycle

  Each command carries its own timeout. When it fires, the caller receives
  `{:error, %ExMaude.Error{type: :timeout}}` and the worker **stops** with
  `{:shutdown, :command_timeout}` so the pool replaces it with a fresh
  process. Maude has no way to cancel an in-flight computation, so a
  timed-out session is in an indeterminate state — reusing it could deliver
  the previous command's response to the next caller.

  A command that arrives while another one runs waits its turn. The pool hands
  a worker to one caller at a time, but a load that is sent to every worker
  also reaches the checked-out ones. The waiting command's deadline keeps
  running, and a command whose deadline passes before its turn is never sent.

  ## Interpreter ownership

  The interpreter runs behind `maude_guard` when that helper is built. Closing
  the port, which also happens when the worker is killed and when the VM goes
  away in any manner, makes the guard kill the interpreter's process group.
  Without the guard the worker signals the interpreter's process id when it
  stops, and nothing ends a busy interpreter once the VM is gone.

  Optional `:startup_deadline_ms` is an integer timestamp in this VM's monotonic
  millisecond clock. It caps the whole initial prompt/model-preload sequence;
  `:startup_timeout_ms` still caps each wait. Omitting the deadline preserves
  the per-wait behavior. Expired startup retires its native process. This does
  not impose a deadline on later commands or preempt synchronous filesystem I/O.
  """

  @behaviour ExMaude.Backend

  use GenServer
  require Logger

  alias ExMaude.{Binary, Command, Config, Dispatch, Error, Guard, Preloads, Telemetry}

  @default_timeout_ms 5_000
  @default_max_response_bytes 16 * 1024 * 1024
  @startup_timeout_ms 10_000
  @prompt_marker "Maude> "
  @prompt_marker_size byte_size(@prompt_marker)
  @maximum_response_bytes 2_147_483_000
  @maude_args ["-no-banner", "-no-wrap", "-no-advise"]

  @typedoc """
  The in-flight command, if any.

  The `ref` ties the pending command to its `{:command_timeout, ref}` timer
  message: a timer that fires after its command completed carries a stale
  ref and is ignored instead of cutting into the next command.
  """
  @type pending :: %{
          from: GenServer.from(),
          ref: reference(),
          timer: reference(),
          timeout: pos_integer(),
          request: map(),
          started: integer(),
          caller_ref: reference()
        }

  @typedoc """
  Internal state for the Port backend GenServer.
  """
  @type t :: %__MODULE__{
          port: port() | nil,
          buffer: [binary()],
          buffer_size: non_neg_integer(),
          scan_tail: binary(),
          pending: pending() | nil,
          waiting: :queue.queue({term(), GenServer.from(), integer()}),
          maude_path: String.t() | nil,
          os_pid: non_neg_integer() | nil,
          guarded: boolean(),
          max_response_bytes: pos_integer(),
          owner: pid() | nil,
          owner_ref: reference() | nil
        }

  defstruct port: nil,
            buffer: [],
            buffer_size: 0,
            scan_tail: "",
            pending: nil,
            waiting: :queue.new(),
            maude_path: nil,
            os_pid: nil,
            guarded: false,
            max_response_bytes: @default_max_response_bytes,
            owner: nil,
            owner_ref: nil

  # Client API

  @impl ExMaude.Backend
  def start_link(opts \\ []) do
    with :ok <- validate_deadline(opts) do
      GenServer.start_link(__MODULE__, opts)
    end
  end

  @doc """
  Starts an unlinked worker owned by the calling process.

  Owner death during startup or operation retires the worker and native process.
  Startup errors return without changing the caller's exit flags. Use
  `start_link/1` when the host's supervision tree owns the worker lifetime.
  """
  @spec start(keyword()) :: {:ok, pid()} | {:error, term()}
  def start(opts \\ []) do
    with :ok <- validate_deadline(opts) do
      case GenServer.start(__MODULE__, {:owned, self(), opts}) do
        :ignore -> {:error, Error.new(:pool_error, "owned worker initialization was ignored")}
        result -> result
      end
    end
  end

  defp validate_deadline(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      case Keyword.get_values(opts, :startup_deadline_ms) do
        [] -> :ok
        [deadline] when is_integer(deadline) -> :ok
        _ -> {:error, Error.new(:validation, "startup deadline must be one monotonic integer")}
      end
    else
      {:error, Error.new(:validation, "Port options must be a keyword list")}
    end
  end

  defp validate_deadline(_),
    do: {:error, Error.new(:validation, "Port options must be a keyword list")}

  @impl ExMaude.Backend
  def execute(server, command, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, Config.timeout(@default_timeout_ms))
    Dispatch.call(server, :execute, command, timeout, Keyword.get(opts, :deadline_ms, :none))
  end

  @impl ExMaude.Backend
  def load_file(server, path) do
    case execute(server, Command.load_file(path)) do
      {:ok, _} -> :ok
      error -> error
    end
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
  def init({:owned, owner, opts}), do: initialize(opts, owner)
  def init(opts), do: initialize(opts, nil)

  defp initialize(opts, owner) do
    # Supervisor shutdown must run terminate/2 before the worker exits.
    Process.flag(:trap_exit, true)

    maude_path = opts[:maude_path] || find_maude_path()
    pool = Keyword.get(opts, :pool, :ex_maude_pool)

    preload_modules = preload_paths(opts, pool)

    startup_timeout =
      {opts[:startup_timeout_ms] || @startup_timeout_ms,
       Keyword.get(opts, :startup_deadline_ms, :none)}

    max_response_bytes = response_limit(opts[:max_response_bytes])

    case start_before_deadline(maude_path, opts, startup_timeout) do
      {:ok, port, guarded} ->
        state = %__MODULE__{
          port: port,
          maude_path: maude_path,
          os_pid: port_os_pid(port),
          guarded: guarded,
          max_response_bytes: max_response_bytes,
          owner: owner,
          owner_ref: if(owner, do: Process.monitor(owner))
        }

        # Untrappable exits can skip terminate/2, including during startup.
        # A guarded interpreter ends when the port closes with its worker, so
        # only an unguarded one needs its process id signalled.
        guard_os_process(self(), if(guarded, do: nil, else: state.os_pid), state.owner)

        case become_ready(state, preload_modules, startup_timeout) do
          {:ok, state} ->
            remember_preloads(opts, pool, preload_modules)
            emit_telemetry(:start, %{maude_path: maude_path, guarded: guarded})
            {:ok, state}

          {:error, reason} ->
            # init returning {:stop, _} skips terminate/2 — clean up inline.
            shutdown_maude(state)
            {:stop, {:maude_start_failed, reason}}
        end

      {:error, reason} ->
        {:stop, {:maude_start_failed, reason}}
    end
  end

  defp start_before_deadline(maude_path, opts, startup) do
    with {:ok, _} <- startup_remaining(startup), do: start_maude_port(maude_path, opts)
  end

  defp startup_remaining({timeout, deadline}, now \\ System.monotonic_time(:millisecond)) do
    case ExMaude.Verification.Budget.remaining(
           timeout,
           deadline,
           now
         ) do
      {:ok, _} = budget -> budget
      _ -> {:error, :no_prompt}
    end
  end

  @impl GenServer
  def handle_call({:execute, command, request}, from, %{pending: nil} = state) do
    case Dispatch.admit(request, from) do
      {:ok, request} ->
        command = Command.port_command(command)

        if Port.command(state.port, command, [:nosuspend]) do
          begin_command(command, request, from, state)
        else
          {:reply, {:error, Error.new(:busy, "Maude input pipe is full")}, state}
        end

      {:error, outcome} ->
        Dispatch.refuse(outcome, request, :port, state)
    end
  end

  def handle_call({:execute, _, _} = call, from, state) do
    # A command is in flight, so this one waits its turn, as it would in the
    # mailbox of a backend that blocks during a command. The pool hands a
    # worker to one caller at a time, but a load sent to every worker also
    # reaches the workers that are checked out. The caller's deadline keeps
    # running while it waits and is checked again when its turn comes.
    queued = {call, from, System.monotonic_time(:millisecond)}
    {:noreply, %{state | waiting: :queue.in(queued, state.waiting)}}
  end

  def handle_call(:alive?, _, state) do
    alive = port_alive?(state.port)
    {:reply, alive, state}
  end

  @impl GenServer
  def handle_info({port, {:data, data}}, %{port: port} = state) do
    chunk = IO.iodata_to_binary(data)
    chunks = [chunk | state.buffer]
    buffer_size = state.buffer_size + byte_size(chunk)

    case prompt_offset(state.scan_tail, chunk, state.buffer_size) do
      {:ok, offset} when offset <= state.max_response_bytes ->
        complete_command(assemble_response(chunks, offset), state)

      {:ok, _} ->
        response_too_large(%{state | buffer_size: buffer_size})

      :error when buffer_size > state.max_response_bytes + @prompt_marker_size ->
        response_too_large(%{state | buffer_size: buffer_size})

      :error ->
        {:noreply,
         %{
           state
           | buffer: chunks,
             buffer_size: buffer_size,
             scan_tail: next_scan_tail(state.scan_tail, chunk)
         }}
    end
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    Logger.error("Maude process exited with status #{status}")
    emit_telemetry(:crash, %{exit_status: status})

    if state.pending do
      GenServer.reply(state.pending.from, Dispatch.retiring({:error, Error.crash(status)}))
    end

    {:stop, {:maude_exit, status}, %{state | pending: nil}}
  end

  def handle_info({:command_timeout, ref}, %{pending: %{ref: ref} = pending} = state) do
    GenServer.reply(pending.from, Dispatch.retiring({:error, Error.timeout(pending.timeout)}))

    emit_telemetry(:timeout, %{
      buffer_size: state.buffer_size,
      timeout_ms: pending.timeout
    })

    Dispatch.completed(:port, :timeout, pending_times(pending))

    # Maude is still chewing on the timed-out command; its eventual output
    # would be misattributed to the next caller. Stop so the pool replaces
    # this worker with a fresh process. {:shutdown, _} keeps logs quiet.
    {:stop, {:shutdown, :command_timeout}, %{state | pending: nil}}
  end

  def handle_info({:command_timeout, _}, state) do
    # The timer fired after its command completed (cancel_timer lost the
    # race); the ref no longer matches the pending command, so drop it.
    {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{pending: %{caller_ref: ref}} = state) do
    # The command may already have changed the session, and its response has
    # no recipient. Stop instead of handing that state to the next caller.
    Dispatch.completed(:port, :caller_lost, pending_times(state.pending))
    {:stop, {:shutdown, :caller_lost}, %{state | pending: nil}}
  end

  def handle_info({:DOWN, ref, :process, owner, _}, %{owner_ref: ref, owner: owner} = state)
      when is_reference(ref) do
    {:stop, {:shutdown, :owner_lost}, state}
  end

  def handle_info(_, state) do
    {:noreply, state}
  end

  @impl GenServer
  def terminate(reason, state) do
    Logger.debug("ExMaude.Backend.Port terminating: #{inspect(reason)}")
    shutdown_maude(state)
    :ok
  end

  # Private functions

  defp begin_command(command, request, {caller, _} = from, state) do
    ref = make_ref()
    timer = Process.send_after(self(), {:command_timeout, ref}, request.budget)

    Telemetry.command_started(:port, command)

    pending = %{
      from: from,
      ref: ref,
      timer: timer,
      timeout: request.timeout,
      request: request,
      started: System.monotonic_time(),
      caller_ref: Process.monitor(caller)
    }

    {:noreply, reset_response(%{state | pending: pending})}
  end

  defp complete_command(raw, %{pending: nil} = state) do
    # Output without a command, such as a prompt repeated by the interpreter.
    outcome = Dispatch.result_outcome(parse_response(raw))
    Dispatch.completed(:port, outcome, %{response_size: byte_size(raw)})
    {:noreply, reset_response(state)}
  end

  defp complete_command(raw, %{pending: pending} = state) do
    measurements = Map.put(pending_times(pending), :response_size, byte_size(raw))

    case Dispatch.settle(pending.request, pending.from) do
      :ok ->
        response = parse_response(raw)
        reply_to_pending(pending, response)
        Dispatch.completed(:port, Dispatch.result_outcome(response), measurements)
        next_command(reset_response(%{state | pending: nil}))

      {:error, outcome} ->
        reply_to_pending(pending, Dispatch.unseen(pending.request))
        Dispatch.completed(:port, outcome, measurements)
        {:stop, {:shutdown, outcome}, reset_response(%{state | pending: nil})}
    end
  end

  # Starts the command that has waited longest, if any. One that was refused,
  # because its deadline passed or its caller is gone, makes room for the next.
  defp next_command(%{pending: nil} = state) do
    case :queue.out(state.waiting) do
      {:empty, _} ->
        {:noreply, state}

      {{:value, {{:execute, command, request}, from, queued_at}}, waiting} ->
        waited = System.monotonic_time(:millisecond) - queued_at
        call = {:execute, command, Dispatch.waited(request, from, waited)}

        case handle_call(call, from, %{state | waiting: waiting}) do
          {:reply, reply, state} ->
            GenServer.reply(from, reply)
            next_command(state)

          {:noreply, %{pending: nil} = state} ->
            next_command(state)

          {:noreply, state} ->
            {:noreply, state}
        end
    end
  end

  defp pending_times(pending) do
    %{
      queue_time: max(pending.started - pending.request.submitted, 0),
      duration: System.monotonic_time() - pending.started
    }
  end

  defp shutdown_maude(state) do
    if state.port do
      try do
        if port_alive?(state.port) do
          Port.command(state.port, "quit\n", [:nosuspend])
          Port.close(state.port)
        end
      rescue
        ArgumentError -> :ok
      end
    end

    # Closing the port is the whole request to a guard, which then kills the
    # interpreter's process group. Its process id is never signalled: killing
    # the guard itself would leave the interpreter behind.
    if state.guarded,
      do: Guard.await_exit(state.os_pid),
      else: kill_os_process(state.os_pid)
  end

  # Without a guard: a wedged Maude (e.g. mid-infinite-rewrite) never reads
  # the `quit`, and Port.close/1 does not signal the OS process — without this
  # a timed-out command would leak a CPU-pegged interpreter. In PTY mode the
  # pid is the wrapper's; killing it tears down its PTY and Maude with it.
  defp guard_os_process(worker, os_pid, owner) do
    spawn(fn ->
      ref = Process.monitor(worker)
      owner_ref = if owner, do: Process.monitor(owner)

      receive do
        {:DOWN, ^ref, :process, ^worker, reason} ->
          if owner_ref, do: Process.demonitor(owner_ref, [:flush])
          guard_retirement(reason, os_pid)

        {:DOWN, ^owner_ref, :process, ^owner, _} ->
          Process.exit(worker, :kill)

          receive do
            {:DOWN, ^ref, :process, ^worker, reason} -> guard_retirement(reason, os_pid)
          end
      end
    end)
  end

  defp guard_retirement(reason, _) when reason in [:normal, :shutdown], do: :ok
  defp guard_retirement({:shutdown, _}, _), do: :ok
  defp guard_retirement(_, os_pid), do: kill_os_process(os_pid)

  defp preload_paths(opts, pool) do
    if opts[:isolated_preloads],
      do: opts[:preload_modules] || [],
      else: Preloads.for_pool(pool, opts[:preload_modules])
  end

  defp remember_preloads(opts, pool, paths) do
    unless opts[:isolated_preloads], do: Preloads.mark_loaded(pool, paths)
  end

  defp kill_os_process(nil), do: :ok

  defp kill_os_process(os_pid) do
    System.cmd("kill", ["-KILL", Integer.to_string(os_pid)], stderr_to_stdout: true)
    :ok
  rescue
    _ -> :ok
  end

  defp port_os_pid(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, os_pid} -> os_pid
      nil -> nil
    end
  end

  defp start_maude_port(maude_path, opts) do
    maude_executable = find_executable(maude_path)
    use_pty = Keyword.get(opts, :use_pty, Application.get_env(:ex_maude, :use_pty, false))

    {executable, args} = resolve_launcher(use_pty, :os.type(), maude_executable)

    case Guard.wrap(executable, args, opts) do
      {:ok, launcher, guarded} -> open_port(launcher, guarded)
      {:error, {:spawn, reason}} -> {:error, %ErlangError{original: reason}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp open_port({executable, args}, guarded) do
    port =
      Port.open(
        {:spawn_executable, executable},
        [
          :binary,
          :exit_status,
          :use_stdio,
          :stderr_to_stdout,
          {:args, args},
          :stream
        ]
      )

    {:ok, port, guarded}
  rescue
    e -> {:error, e}
  end

  @doc false
  # Maude only prints its `Maude>` prompt when it believes it is interactive:
  # either stdin is a TTY (PTY wrapper) or `-interactive` forces it. Every
  # branch must produce one of the two — a launcher with neither yields a
  # worker whose commands can never complete.
  #
  # PTY wrappers: macOS `script -q`, Linux `unbuffer` (expect) or `script -qc`.
  # When no wrapper exists (minimal containers), fall back to plain pipes
  # with `-interactive`, the same mode the NIF and C-Node backends use.
  @spec resolve_launcher(boolean(), {atom(), atom()}, String.t(), (String.t() -> String.t() | nil)) ::
          {String.t(), [String.t()]}
  def resolve_launcher(use_pty?, os_type, executable, finder \\ &System.find_executable/1)

  def resolve_launcher(false, _, executable, _) do
    {executable, ["-interactive" | @maude_args]}
  end

  def resolve_launcher(true, {:unix, :darwin}, executable, finder) do
    case finder.("script") do
      nil -> {executable, ["-interactive" | @maude_args]}
      script_path -> {script_path, ["-q", "/dev/null", executable | @maude_args]}
    end
  end

  def resolve_launcher(true, {:unix, _}, executable, finder) do
    # Linux: prefer `unbuffer` (from expect); fall back to `script -qc`
    # whose syntax differs from macOS.
    cond do
      unbuffer = finder.("unbuffer") ->
        {unbuffer, [executable | @maude_args]}

      script = finder.("script") ->
        cmd = Enum.map_join([executable | @maude_args], " ", &shell_quote/1)
        {script, ["-qc", cmd, "/dev/null"]}

      true ->
        {executable, ["-interactive" | @maude_args]}
    end
  end

  def resolve_launcher(true, _, executable, _) do
    {executable, ["-interactive" | @maude_args]}
  end

  defp shell_quote(argument) do
    "'" <> String.replace(argument, "'", "'\\''") <> "'"
  end

  defp find_executable(path) do
    case System.find_executable(path) do
      nil -> raise "Maude executable not found at #{path}"
      found -> found
    end
  end

  defp find_maude_path do
    Binary.find() || "maude"
  end

  defp become_ready(state, preload, startup_timeout) do
    with {:ok, state, _} <- wait_for_ready(state, startup_timeout),
         {:ok, state} <- preload_modules(state, preload, startup_timeout),
         {:ok, _} <- startup_remaining(startup_timeout) do
      {:ok, state}
    end
  end

  defp wait_for_ready(state, startup_timeout) do
    now = System.monotonic_time(:millisecond)

    with {:ok, remaining} <- startup_remaining(startup_timeout, now) do
      deadline = now + remaining
      wait_for_ready_until(state, "", deadline)
    end
  end

  defp wait_for_ready_until(state, buffer, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {port, {:data, data}} when port == state.port ->
        buffer = buffer <> to_string(data)

        case prompt_offset("", buffer, 0) do
          {:ok, offset} when offset <= state.max_response_bytes ->
            {:ok, reset_response(state), binary_part(buffer, 0, offset)}

          {:ok, _} ->
            {:error, :response_too_large}

          :error when byte_size(buffer) > state.max_response_bytes + @prompt_marker_size ->
            {:error, :response_too_large}

          :error ->
            wait_for_ready_until(state, buffer, deadline)
        end

      {port, {:exit_status, status}} when port == state.port ->
        {:error, {:exited_during_startup, status}}

      {:DOWN, ref, :process, owner, _} when ref == state.owner_ref and owner == state.owner ->
        {:error, :owner_lost}
    after
      remaining ->
        Logger.error("Timeout waiting for Maude prompt")
        {:error, :no_prompt}
    end
  end

  defp preload_modules(state, [], _), do: {:ok, state}

  defp preload_modules(state, [path | rest], startup_timeout) do
    if File.exists?(path) do
      with {:ok, _} <- startup_remaining(startup_timeout),
           true <-
             Port.command(state.port, Command.port_command(Command.load_file(path)), [:nosuspend]),
           {:ok, state, output} <- wait_for_ready(state, startup_timeout),
           {:ok, _} <- parse_response(output) do
        preload_modules(state, rest, startup_timeout)
      else
        {:error, reason} -> {:error, {:preload_failed, path, reason}}
        false -> {:error, {:preload_failed, path, Error.pool_error(:preload_write_refused)}}
      end
    else
      {:error, {:preload_failed, path, Error.file_not_found(path)}}
    end
  end

  defp parse_response(buffer), do: ExMaude.Parser.parse_backend_response(buffer)

  defp assemble_response(chunks, response_size) do
    chunks
    |> Enum.reverse()
    |> IO.iodata_to_binary()
    |> binary_part(0, response_size)
  end

  defp response_limit(bytes)
       when is_integer(bytes) and bytes in 1..@maximum_response_bytes,
       do: bytes

  defp response_limit(_), do: Config.max_response_bytes(@default_max_response_bytes)

  defp response_too_large(state) do
    error = Error.response_too_large(state.max_response_bytes)
    reply_to_pending(state.pending, Dispatch.retiring({:error, error}))

    emit_telemetry(:command_complete, %{
      success: false,
      outcome: :response_too_large,
      response_size: state.buffer_size,
      max_response_bytes: state.max_response_bytes
    })

    {:stop, {:shutdown, :response_too_large}, reset_response(%{state | pending: nil})}
  end

  defp reply_to_pending(nil, _), do: :ok

  defp reply_to_pending(pending, response) do
    Process.cancel_timer(pending.timer)
    Process.demonitor(pending.caller_ref, [:flush])
    GenServer.reply(pending.from, response)
  end

  defp reset_response(state) do
    %{state | buffer: [], buffer_size: 0, scan_tail: ""}
  end

  defp next_scan_tail(tail, chunk) do
    combined = tail <> chunk
    start = max(byte_size(combined) - @prompt_marker_size, 0)
    binary_part(combined, start, byte_size(combined) - start)
  end

  defp prompt_offset(tail, chunk, preceding_size) do
    candidate = tail <> chunk
    base_offset = preceding_size - byte_size(tail)
    find_prompt(candidate, base_offset, 0)
  end

  defp find_prompt(candidate, base_offset, search_start) do
    scope_size = byte_size(candidate) - search_start

    case :binary.match(candidate, @prompt_marker, scope: {search_start, scope_size}) do
      {offset, _} ->
        absolute_offset = base_offset + offset

        if prompt_boundary?(candidate, offset, absolute_offset) do
          {:ok, absolute_offset}
        else
          find_prompt(candidate, base_offset, offset + 1)
        end

      :nomatch ->
        :error
    end
  end

  defp prompt_boundary?(_, _, 0), do: true

  defp prompt_boundary?(candidate, offset, _) when offset > 0 do
    :binary.at(candidate, offset - 1) in [?\n, ?\r]
  end

  defp prompt_boundary?(_, _, _), do: false

  defp port_alive?(port), do: Port.info(port) != nil

  defp emit_telemetry(event, measurements) do
    Telemetry.server_event(event, measurements, %{pid: self(), backend: :port})
  end
end
