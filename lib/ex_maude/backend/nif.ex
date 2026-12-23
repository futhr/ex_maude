defmodule ExMaude.Backend.NIF do
  @moduledoc """
  NIF-based backend for ExMaude using Rustler.

  Manages a Maude subprocess from Rust, communicating via stdin/stdout pipes
  through dedicated reader threads. It avoids an Erlang Port or distribution
  hop, but should be benchmarked with the caller's own workload. Like any NIF,
  the native extension shares the BEAM's OS process.

  ## Features

    * Per-command deadlines that include time spent waiting for the worker and
      for a scheduler; an expired command is never sent to Maude
    * Waits for Maude on the `DirtyIo` schedulers; stopping never waits there
    * Cleanup threads reserved before each interpreter starts
    * Structured error returns (`:timeout`, `:eof`, `:io_error`, `:lock_poisoned`)

  ## Trade-offs

    * **No process isolation** — a segfault in the NIF crashes the BEAM.
      Rustler wraps NIF entry points in `std::panic::catch_unwind`, so a
      Rust `panic!` becomes an Elixir exception; segfaults from `unsafe`
      code are still fatal.
    * More complex deployment than the Port backend.
    * **Shared schedulers** — each running command occupies one dirty I/O
      scheduler until it finishes. The VM has ten by default and also uses them
      for file operations, so enough long commands delay unrelated file I/O.
      Port does not have this cost. Prefer Port unless you measured a benefit.

  ## Shutdown and upgrades

  An interpreter belongs to its worker and is ended when the worker exits,
  including a forced exit. Stop the pools, then call `drain/1` to wait until
  every child has been reaped.

  The interpreter runs behind `maude_guard` when that helper is built, which
  also ends it, and every process it started, when the VM halts, crashes or is
  killed. See `ExMaude.Guard` and its `:guard` option.

  Native code cannot be upgraded in place. Replace the VM to deploy a new
  version, and never purge the backend's modules in a running one.

  ## Configuration

      config :ex_maude,
        backend: :nif,
        max_response_bytes: 16_777_216

  ## Getting the NIF

  Published Hex packages use checksummed precompiled binaries for the supported
  targets below. The release pipeline generates the checksum file after the
  matching GitHub release assets exist and before publishing the package.

  A source checkout intentionally has an empty checksum file, so development
  builds must opt into compilation from source (requires a Rust toolchain):

      EX_MAUDE_BUILD=1 mix compile --force        # in this project
      EX_MAUDE_BUILD=1 mix deps.compile ex_maude  # as a dependency

  Use `:port` as the default when a precompiled NIF is unavailable and a local
  Rust build is not desired.
  """

  @behaviour ExMaude.Backend

  use GenServer
  require Logger

  alias ExMaude.{Binary, Command, Config, Dispatch, Error, Guard, Parser, Preloads, Telemetry}

  @default_timeout 30_000
  @default_max_response_bytes 16 * 1024 * 1024
  @maximum_response_bytes 2_147_483_000
  @cleanup_wait_ms 400
  @cleanup_poll_ms 5

  @typedoc """
  Internal state for the NIF backend GenServer.
  """
  @type t :: %__MODULE__{
          handle: reference() | nil,
          maude_path: String.t() | nil,
          max_response_bytes: pos_integer()
        }

  defstruct handle: nil,
            maude_path: nil,
            max_response_bytes: @default_max_response_bytes

  defmodule Native do
    @moduledoc false

    # Source builds are opt-in. A path dependency may share this checkout
    # (and its ignored build artifacts) with another project, while Rustler
    # itself is intentionally optional and therefore not inherited by
    # consumers. Letting an artifact force compilation would make consumer
    # builds depend on unrelated local state.
    @force_build System.get_env("EX_MAUDE_BUILD") in ["1", "true"]
    @checksum_file "checksum-Elixir.ExMaude.Backend.NIF.Native.exs"
    @has_precompiled (case File.read(@checksum_file) do
                        {:ok, content} ->
                          {checksums, _} = Code.eval_string(content)
                          map_size(checksums) > 0

                        _ ->
                          false
                      end)

    if @has_precompiled or @force_build do
      mix_config = Mix.Project.config()
      version = mix_config[:version]
      github_url = mix_config[:package][:links]["GitHub"]

      use RustlerPrecompiled,
        otp_app: :ex_maude,
        crate: "ex_maude_nif",
        base_url: "#{github_url}/releases/download/v#{version}",
        version: version,
        targets: ~w(
          aarch64-apple-darwin
          aarch64-unknown-linux-gnu
          aarch64-unknown-linux-musl
          x86_64-apple-darwin
          x86_64-unknown-linux-gnu
          x86_64-unknown-linux-musl
          x86_64-pc-windows-gnu
          x86_64-pc-windows-msvc
        ),
        force_build: @force_build
    end

    # NIF stubs — replaced at load time by Rust implementations.
    #
    # The specs include `{:error, term()}` because Rustler returns
    # `Err(rustler::Error::Term(t))` as the wrapped tuple `{:error, t}`
    # rather than raising. The Elixir wrapper pattern-matches on these.

    @doc false
    @spec nif_loaded() :: boolean()
    def nif_loaded, do: :erlang.nif_error(:nif_not_loaded)

    @doc false
    @spec start(String.t()) :: reference() | {:error, term()}
    def start(_), do: :erlang.nif_error(:nif_not_loaded)

    @doc false
    @spec start_with_timeout(String.t(), non_neg_integer()) :: reference() | {:error, term()}
    def start_with_timeout(_, _), do: :erlang.nif_error(:nif_not_loaded)

    @doc false
    @spec execute_with_timeout(reference(), String.t(), non_neg_integer()) ::
            binary() | {:error, term()}
    def execute_with_timeout(_, _, _), do: :erlang.nif_error(:nif_not_loaded)

    @doc false
    @spec start_before(String.t(), non_neg_integer(), integer()) ::
            reference() | {:error, term()}
    def start_before(_, _, _), do: :erlang.nif_error(:nif_not_loaded)

    @doc false
    # Starts Maude behind the guard at the first path. The second has to name
    # the Maude executable itself. The deadline is as for start_before/3.
    @spec start_guarded(String.t(), String.t(), non_neg_integer(), integer() | nil) ::
            reference() | {:error, term()}
    def start_guarded(_, _, _, _), do: :erlang.nif_error(:nif_not_loaded)

    @doc false
    # The limits are `{timeout_ms, deadline_ms, max_response_bytes}`.
    @spec execute_before(
            reference(),
            pid(),
            String.t(),
            {non_neg_integer(), integer(), pos_integer()}
          ) :: {integer(), binary()} | {:error, term()}
    def execute_before(_, _, _, _), do: :erlang.nif_error(:nif_not_loaded)

    @doc false
    @spec stop(reference()) :: :ok
    def stop(_), do: :erlang.nif_error(:nif_not_loaded)

    @doc false
    @spec cleaned(reference()) :: boolean()
    def cleaned(_), do: :erlang.nif_error(:nif_not_loaded)

    @doc false
    @spec cleanup_status() :: {non_neg_integer(), non_neg_integer()}
    def cleanup_status, do: :erlang.nif_error(:nif_not_loaded)

    @doc false
    @spec close_admission() :: :ok
    def close_admission, do: :erlang.nif_error(:nif_not_loaded)

    @doc false
    @spec alive(reference()) :: boolean()
    def alive(_), do: :erlang.nif_error(:nif_not_loaded)

    @doc false
    @spec child_pid(reference()) :: non_neg_integer() | {:error, term()}
    def child_pid(_), do: :erlang.nif_error(:nif_not_loaded)

    @doc false
    @spec last_spawned_pid() :: non_neg_integer()
    def last_spawned_pid, do: :erlang.nif_error(:nif_not_loaded)
  end

  # Client API

  @impl ExMaude.Backend
  @doc """
  Starts the NIF backend worker.

  ## Options

    * `:maude_path` - Path to Maude executable (optional, auto-detected)
    * `:startup_timeout_ms` - Limit for the first prompt (default: 10000)
    * `:startup_deadline_ms` - Optional `System.monotonic_time(:millisecond)`
      timestamp that bounds startup and all preloads together. Without it each
      preload has its own timeout.

  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts)
  end

  @impl ExMaude.Backend
  @doc """
  Executes a Maude command via NIF.

  ## Options

    * `:timeout` - Maximum time to wait in milliseconds, counted from this
      call (default: 30000)
    * `:deadline_ms` - Optional `System.monotonic_time(:millisecond)` timestamp
      that shortens the timeout

  A timeout error whose details contain `dispatched: false` means Maude never
  received the command.
  """
  @spec execute(GenServer.server(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def execute(server, command, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, Config.timeout(@default_timeout))
    Dispatch.call(server, :execute, command, timeout, Keyword.get(opts, :deadline_ms, :none))
  end

  @impl ExMaude.Backend
  @doc """
  Loads a Maude file via NIF.

  Uses application configuration `:timeout`, with a 30,000 ms fallback when
  unset. This function does not accept per-call options.
  """
  @spec load_file(GenServer.server(), Path.t()) :: :ok | {:error, term()}
  def load_file(server, path) do
    Dispatch.call(server, :load_file, path, Config.timeout(@default_timeout))
  end

  @impl ExMaude.Backend
  @doc """
  Checks if the NIF backend is alive.
  """
  @spec alive?(GenServer.server()) :: boolean()
  def alive?(server) do
    GenServer.call(server, :alive?)
  catch
    :exit, _ -> false
  end

  @impl ExMaude.Backend
  @doc """
  Stops the NIF backend worker.
  """
  @spec stop(GenServer.server()) :: :ok
  def stop(server) do
    GenServer.stop(server, :normal)
  end

  @doc """
  Waits until every NIF interpreter in this VM has been cleaned up.

  Call this during host shutdown, after stopping all pools and workers that use
  this backend. It refuses new interpreters for the rest of the VM's lifetime,
  then waits until each child is reaped and its threads have ended.

  Returns `{:error, {:pending, count}}` if interpreters remain after `timeout`
  milliseconds, for example because a worker is still running. It may be called
  again. Returns `:ok` immediately when the native library is not loaded.
  """
  @spec drain(non_neg_integer()) :: :ok | {:error, {:pending, pos_integer()}}
  def drain(timeout \\ 5_000) when is_integer(timeout) and timeout >= 0 do
    if ExMaude.Backend.available?(:nif) do
      Native.close_admission()
      await_drained(System.monotonic_time(:millisecond) + timeout)
    else
      :ok
    end
  end

  defp await_drained(deadline) do
    case Native.cleanup_status() do
      {0, _} ->
        :ok

      {owned, _} ->
        if System.monotonic_time(:millisecond) >= deadline do
          {:error, {:pending, owned}}
        else
          Process.sleep(@cleanup_poll_ms)
          await_drained(deadline)
        end
    end
  end

  # Server callbacks

  @impl GenServer
  def init(opts) do
    maude_path = opts[:maude_path] || Binary.find() || "maude"
    pool = Keyword.get(opts, :pool, :ex_maude_pool)
    preload_modules = Preloads.for_pool(pool, opts[:preload_modules])
    startup_timeout = opts[:startup_timeout_ms] || 10_000
    startup_deadline = Keyword.get(opts, :startup_deadline_ms, :none)
    max_response_bytes = response_limit(opts[:max_response_bytes])

    case start_native(maude_path, startup_timeout, startup_deadline, opts) do
      {:ok, handle, guarded} ->
        case preload_native_modules(
               handle,
               preload_modules,
               max_response_bytes,
               startup_deadline
             ) do
          :ok ->
            Preloads.mark_loaded(pool, preload_modules)
            emit_telemetry(:start, %{maude_path: maude_path, guarded: guarded})

            {:ok,
             %__MODULE__{
               handle: handle,
               maude_path: maude_path,
               max_response_bytes: max_response_bytes
             }}

          {:error, reason} ->
            retire(handle)
            {:stop, {:preload_failed, reason}}
        end

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @impl GenServer
  def handle_call({:execute, command, request}, from, state) do
    run(Command.normalize(command), request, from, state, fn command ->
      Telemetry.command_started(:nif, command)
    end)
  end

  def handle_call({:load_file, path, request}, from, state) do
    command = Command.normalize(Command.load_file(path))

    with {:reply, {:ok, _}, state} <- run(command, request, from, state, fn _ -> :ok end) do
      {:reply, :ok, state}
    end
  end

  def handle_call(:alive?, _, %{handle: handle} = state) do
    alive =
      try do
        Native.alive(handle)
      rescue
        _ -> false
      end

    {:reply, alive, state}
  end

  @impl GenServer
  def handle_info(_, state), do: {:noreply, state}

  @impl GenServer
  def terminate(reason, %{handle: handle}) do
    Logger.debug("ExMaude.Backend.NIF terminating: #{inspect(reason)}")
    if handle, do: retire(handle)
    :ok
  end

  defp run(command, request, from, state, on_admitted) do
    case Dispatch.admit(request, from) do
      {:ok, request} ->
        on_admitted.(command)

        case run_native_execute(state, command, request, watched(from)) do
          {:ok, {entered, raw}} ->
            settle(raw, entered, request, from, state)

          # The deadline passed while this call waited for a scheduler.
          {:error, :expired} ->
            Dispatch.refuse(:dispatch_expired, request, :nif, state)

          # The caller was gone on native entry; nothing was written.
          {:error, :abandoned} ->
            Dispatch.refuse(:caller_lost, request, :nif, state)

          # The caller died during the command, which killed the interpreter.
          {:error, :caller_lost} ->
            Dispatch.completed(:nif, :caller_lost)
            {:stop, {:shutdown, :caller_lost}, state}

          {:error, err} ->
            stop_on_native_failure(err, state)
        end

      {:error, outcome} ->
        Dispatch.refuse(outcome, request, :nif, state)
    end
  end

  defp settle(raw, entered, request, from, state) do
    entered = System.convert_time_unit(entered, :nanosecond, :native)

    measurements = %{
      queue_time: max(entered - request.submitted, 0),
      duration: System.monotonic_time() - entered,
      response_size: byte_size(raw)
    }

    case Dispatch.settle(request, from) do
      :ok ->
        result = Parser.parse_backend_response(raw)
        Dispatch.completed(:nif, Dispatch.result_outcome(result), measurements)
        {:reply, result, state}

      {:error, outcome} ->
        # Nobody saw this result, yet the command may have changed the session.
        Dispatch.completed(:nif, outcome, measurements)
        {:stop, {:shutdown, outcome}, Dispatch.unseen(request), state}
    end
  end

  # The native call watches this process and releases the interpreter if it
  # dies. Only local processes can be watched.
  defp watched({caller, _}) when node(caller) == node(), do: caller
  defp watched(_), do: self()

  # Every error surfaced by the native layer (timeout, EOF, I/O failure,
  # poisoned lock) leaves the subprocess and its reader channel in an
  # untrustworthy state: Maude may still be computing, and its eventual
  # output sits in the channel where it would be served as the *next*
  # command's response. Reply, then stop so the pool starts a fresh worker.
  defp stop_on_native_failure(%Error{} = err, state) do
    if err.type == :timeout do
      emit_telemetry(:timeout, %{timeout_ms: err.details.timeout_ms})
    end

    Dispatch.completed(:nif, Dispatch.failure_outcome(err))
    {:stop, {:shutdown, {:native_failure, err.type}}, Dispatch.retiring({:error, err}), state}
  end

  # Stopping only signals the native cleanup thread, which keeps ownership of
  # the child if it is not reaped within this wait.
  defp retire(handle) do
    started = System.monotonic_time()
    Native.stop(handle)
    outcome = await_cleaned(handle, System.monotonic_time(:millisecond) + @cleanup_wait_ms)
    {_, pending} = Native.cleanup_status()

    emit_telemetry(:cleanup, %{
      duration: System.monotonic_time() - started,
      pending_cleanups: pending,
      outcome: outcome
    })
  rescue
    _ -> :ok
  end

  defp await_cleaned(handle, deadline) do
    cond do
      Native.cleaned(handle) ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        :pending

      true ->
        Process.sleep(@cleanup_poll_ms)
        await_cleaned(handle, deadline)
    end
  end

  defp start_native(maude_path, timeout, deadline, opts) do
    with {:ok, guard} <- Guard.launcher(opts) do
      start_native(maude_path, timeout, deadline, guard, guard != nil)
    end
  end

  # The guard starts the program it is given and searches no path.
  defp native_start(maude_path, timeout, deadline, guard) when is_binary(guard) do
    program = System.find_executable(maude_path) || maude_path
    Native.start_guarded(guard, program, timeout, if(deadline != :none, do: deadline))
  end

  defp native_start(maude_path, timeout, :none, nil),
    do: Native.start_with_timeout(maude_path, timeout)

  defp native_start(maude_path, timeout, deadline, nil),
    do: Native.start_before(maude_path, timeout, deadline)

  defp start_native(maude_path, timeout, deadline, guard, guarded) do
    case safe_call(fn -> native_start(maude_path, timeout, deadline, guard) end) do
      {:ok, handle} when is_reference(handle) ->
        {:ok, handle, guarded}

      {:ok, other} ->
        {:error, {:nif_start_failed, Error.exception(:nif_error, inspect(other))}}

      {:error, :expired} ->
        {:error, {:nif_start_failed, Error.timeout(timeout)}}

      {:error, %Error{type: :nif_not_loaded} = err} ->
        {:error, {:nif_not_loaded, err.message}}

      {:error, %Error{} = err} ->
        {:error, {:nif_start_failed, err}}
    end
  end

  defp run_native_execute(state, command, request, watched) do
    safe_call(fn ->
      Native.execute_before(
        state.handle,
        watched,
        command,
        {request.timeout, request.expires_at, state.max_response_bytes}
      )
    end)
  end

  # Wraps a NIF call and maps both raised errors and returned `{:error, t}`
  # tuples into a uniform `{:ok, value} | {:error, %Error{}}` shape. The
  # NIFs we wrap return either a successful payload (`reference()` for
  # `start/1`, `{entered, binary}` for `execute_before/4`) or `{:error, t}`.
  # `:expired`, `:abandoned` and `:caller_lost` stay atoms: the first two mean
  # nothing was sent, and the last one has no caller to report an error to.
  defp safe_call(fun) do
    case fun.() do
      {entered, output} when is_integer(entered) -> {:ok, {entered, output}}
      handle when is_reference(handle) -> {:ok, handle}
      {:error, kept} when kept in [:expired, :abandoned, :caller_lost] -> {:error, kept}
      {:error, term} -> {:error, decode_nif_error(term)}
    end
  rescue
    e in [UndefinedFunctionError] ->
      {:error, nif_not_loaded(Exception.message(e))}

    e in [ErlangError] ->
      case Map.get(e, :original) do
        :nif_not_loaded ->
          {:error, nif_not_loaded("Rustler did not populate the NIF function table.")}

        term ->
          {:error, decode_nif_error(term)}
      end

    e ->
      {:error, Error.exception(:nif_error, Exception.message(e))}
  end

  defp decode_nif_error({:timeout, ms}) when is_integer(ms), do: Error.timeout(ms)
  defp decode_nif_error({:response_too_large, bytes}), do: Error.response_too_large(bytes)
  defp decode_nif_error(:eof), do: Error.crash(0)

  defp decode_nif_error(:draining),
    do: Error.exception(:nif_error, "the NIF backend is draining and accepts no new workers")

  defp decode_nif_error({:io_error, msg}), do: Error.exception(:nif_error, msg)

  defp decode_nif_error({:lock_poisoned, what}),
    do: Error.exception(:nif_error, "lock poisoned: #{what}")

  defp decode_nif_error(other), do: Error.exception(:nif_error, inspect(other))

  defp nif_not_loaded(detail) do
    Error.exception(
      :nif_not_loaded,
      "NIF binary failed to load — set EX_MAUDE_BUILD=1 to build from source, " <>
        "or check that your platform is in the supported targets list. " <>
        "Underlying: #{detail}"
    )
  end

  defp preload_native_modules(_, [], _, _), do: :ok

  defp preload_native_modules(handle, [path | paths], max_response_bytes, deadline) do
    command = Command.normalize(Command.load_file(path))

    with {:ok, request} <- Dispatch.new(Config.timeout(@default_timeout), deadline),
         {:ok, {_, raw}} <-
           run_native_execute(
             %{handle: handle, max_response_bytes: max_response_bytes},
             command,
             request,
             self()
           ),
         {:ok, _} <- Parser.parse_backend_response(raw) do
      preload_native_modules(handle, paths, max_response_bytes, deadline)
    else
      {:error, :expired} -> {:error, {path, Error.timeout(Config.timeout(@default_timeout))}}
      {:error, reason} -> {:error, {path, reason}}
    end
  end

  defp response_limit(bytes)
       when is_integer(bytes) and bytes in 1..@maximum_response_bytes,
       do: bytes

  defp response_limit(_), do: Config.max_response_bytes(@default_max_response_bytes)

  defp emit_telemetry(event, measurements) do
    Telemetry.server_event(event, measurements, %{pid: self(), backend: :nif})
  end
end
