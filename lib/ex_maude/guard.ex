defmodule ExMaude.Guard do
  @moduledoc """
  The helper process that ends an interpreter when the Erlang VM goes away.

  The VM never signals an operating-system child. However it stops, whether by
  `System.stop/1`, `System.halt/1`, a crash or `SIGKILL`, it only closes its
  pipes, and a Maude that is rewriting does not look at them. Without help, a
  busy interpreter therefore outlives the VM and keeps a processor busy.

  `maude_guard` is a small C program that ExMaude builds next to the C-Node
  bridge. Workers start Maude through it. The guard puts the interpreter in a
  process group of its own and kills that group the moment the VM's end of the
  pipe closes, so wrappers and other descendants go with it. Stopping a worker
  uses the same path: the worker closes its port, and never signals a process
  id.

  ## Coverage

    * **Port** and **NIF** workers start Maude through the guard.
    * **C-Node** workers need no guard: the bridge applies the same rules to
      the Maude it starts.
    * On Linux the interpreter is also ended when the guard itself is killed,
      and descendants that left the process group are found and ended.
    * On macOS neither of those two is possible. A guard that is killed with
      `SIGKILL` leaves its interpreter, and a descendant that moved to its own
      session survives. With `use_pty: true` Maude is such a descendant. It
      still ends there, because it loses its terminal when the wrapper is
      killed.
    * Windows has no guard.

  ## Configuration

      # Default: use the guard when it is built.
      config :ex_maude, guard: true

      # Refuse to start a worker that would run without it.
      config :ex_maude, guard: :required

      # Never use it.
      config :ex_maude, guard: false

  A pool can override the setting: `ExMaude.Pool.child_spec(guard: :required)`.

  The guard is compiled from `c_src/maude_guard.c` when the package is
  compiled and a C compiler is present. Without one, or with
  `EX_MAUDE_BUILD_CNODE=0`, workers start Maude directly and an abrupt VM exit
  can leave busy interpreters behind. A worker that starts this way without
  having been told to logs a warning, once. Use `available?/0` to check at
  boot, or set `guard: :required` to make a missing guard a start failure.

  ## Without the guard

  A Port worker's interpreter keeps running if it is busy when the VM exits
  abruptly. So does a NIF worker's, and that one also inherits every
  descriptor the VM had open without close-on-exec, among them the pipes that
  the helpers of other workers watch. A C-Node bridge in the same VM then does
  not notice that the VM is gone until the NIF's interpreter ends. Do not
  combine `guard: false` with the NIF backend where interpreters must not
  outlive the VM.
  """

  import Bitwise, only: [&&&: 2]

  alias ExMaude.Binary

  require Logger

  # What the guard exits with when it is given no program to run, and how
  # long it gets to say so.
  @usage_status 64
  @probe_timeout_ms 2_000

  @typedoc """
  `true` uses the guard when it is built, `:required` refuses to run without
  it and `false` never uses it.
  """
  @type mode :: boolean() | :required

  @doc """
  Returns where the guard executable is expected.
  """
  @spec path() :: Path.t()
  def path, do: Path.join(Binary.priv_dir(), "maude_guard")

  @doc """
  Returns whether the guard is built for this installation and can be run on
  this machine.

  A release that was compiled in one image and runs in another can carry a
  guard that the second cannot execute, for example after a change of C
  library. That counts as not available.

  ## Examples

      iex> is_boolean(ExMaude.Guard.available?())
      true

  """
  @spec available?() :: boolean()
  def available?, do: usable?(path())

  @doc false
  # The executable to start an interpreter through, or `nil` to start it
  # directly. `:guard` in `opts` overrides the application setting, and
  # `:guard_path` the location, which tests use.
  @spec launcher(keyword()) :: {:ok, Path.t() | nil} | {:error, {:guard_unavailable, Path.t()}}
  def launcher(opts \\ []) do
    guard = Keyword.get(opts, :guard_path) || path()
    mode = mode(opts)

    cond do
      mode == false -> {:ok, nil}
      usable?(guard) -> {:ok, guard}
      mode == :required -> {:error, {:guard_unavailable, guard}}
      true -> unguarded(guard)
    end
  end

  # Running without the guard is allowed here, but nobody chose it. Said once
  # for each place the guard was looked for, where a guard can exist at all.
  defp unguarded(guard) do
    key = {__MODULE__, :unguarded, guard}

    if match?({:unix, _}, :os.type()) and not :persistent_term.get(key, false) do
      :persistent_term.put(key, true)

      Logger.warning(
        "ExMaude runs Maude without maude_guard (not usable at #{guard}): an interpreter " <>
          "that is busy when the VM exits abruptly keeps running. Compile ex_maude with a " <>
          "C compiler and Make, or set `config :ex_maude, guard: false` to accept this."
      )
    end

    {:ok, nil}
  end

  @doc false
  # The command line that starts `executable`, behind the guard when one is
  # used, and whether it is. The VM reports a missing or non-executable
  # program when it opens a port. Behind a guard it would only see the guard's
  # exit status, so the program is checked here and reported the same way.
  @spec wrap(Path.t(), [String.t()], keyword()) ::
          {:ok, {Path.t(), [String.t()]}, boolean()}
          | {:error, {:guard_unavailable, Path.t()} | {:spawn, File.posix()}}
  def wrap(executable, args, opts \\ []) do
    case launcher(opts) do
      {:ok, nil} ->
        {:ok, {executable, args}, false}

      {:ok, guard} ->
        with :ok <- startable(executable), do: {:ok, {guard, [executable | args]}, true}

      {:error, _} = error ->
        error
    end
  end

  defp startable(executable) do
    case File.stat(executable) do
      {:ok, %File.Stat{type: :regular, mode: mode}} when (mode &&& 0o111) != 0 -> :ok
      {:ok, _} -> {:error, {:spawn, :eacces}}
      {:error, reason} -> {:error, {:spawn, reason}}
    end
  end

  # Whether the helper exists and can be executed here. One that was built
  # for another system, such as an image with a different C library, is a
  # regular file that does not run. Without arguments the guard only reports a
  # usage error, which is the answer looked for. The answer is kept for as
  # long as the file is unchanged.
  defp usable?(guard) do
    case identity(guard) do
      {:ok, identity} -> remembered(guard, identity)
      :error -> false
    end
  end

  defp identity(guard) do
    with {:unix, _} <- :os.type(),
         {:ok, %File.Stat{type: :regular, mtime: mtime, size: size}} <- File.stat(guard) do
      {:ok, {mtime, size}}
    else
      _ -> :error
    end
  end

  defp remembered(guard, identity) do
    key = {__MODULE__, guard}

    case :persistent_term.get(key, nil) do
      {^identity, runs} -> runs
      _ -> remember(key, identity, probe(guard))
    end
  end

  # Only an answer from the file itself is kept. A probe that could not be
  # started or did not finish in time, as under memory or load pressure, says
  # nothing about the file and is tried again by the next worker.
  defp remember(key, identity, {:answer, runs}) do
    :persistent_term.put(key, {identity, runs})
    runs
  end

  defp remember(_, _, :unknown), do: false

  # A file the system cannot execute exits with the error's number. One that
  # does not answer in time is not used; closing the port ends its input and
  # nothing more is done about it.
  defp probe(guard) do
    port =
      Port.open({:spawn_executable, guard}, [:binary, :exit_status, :stderr_to_stdout, args: []])

    await_usage(port, System.monotonic_time(:millisecond) + @probe_timeout_ms)
  rescue
    _ in [ErlangError, ArgumentError] -> :unknown
  end

  defp await_usage(port, deadline) do
    receive do
      {^port, {:data, _}} ->
        await_usage(port, deadline)

      {^port, {:exit_status, status}} ->
        forget(port)
        {:answer, status == @usage_status}
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        forget(port)
        :unknown
    end
  end

  # Closes the port if it is still open and removes what it left in the
  # mailbox. After the unlink no exit message can follow.
  defp forget(port) do
    Process.unlink(port)
    if Port.info(port), do: Port.close(port)
    flush(port)
  rescue
    ArgumentError -> flush(port)
  end

  defp flush(port) do
    receive do
      {^port, _} -> flush(port)
      {:EXIT, ^port, _} -> flush(port)
    after
      0 -> :ok
    end
  end

  @doc false
  # Waits, for at most about half a second, until the process a closed port
  # belonged to is gone. It only asks whether the id exists and signals nothing.
  @spec await_exit(non_neg_integer() | nil) :: :ok
  def await_exit(os_pid), do: await_exit(os_pid, 50)

  defp await_exit(nil, _), do: :ok
  defp await_exit(_, 0), do: :ok

  defp await_exit(os_pid, attempts) do
    case System.cmd("kill", ["-0", Integer.to_string(os_pid)], stderr_to_stdout: true) do
      {_, 0} ->
        Process.sleep(10)
        await_exit(os_pid, attempts - 1)

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  end

  defp mode(opts) do
    case Keyword.get(opts, :guard, Application.get_env(:ex_maude, :guard, true)) do
      mode when mode in [true, false, :required] -> mode
      other -> raise ArgumentError, "invalid :guard setting: #{inspect(other)}"
    end
  end
end
