defmodule ExMaude.Guard do
  @moduledoc """
  Controls process cleanup for Port and NIF workers on Unix.

  A busy Maude process can keep rewriting after the VM closes its pipes.
  `maude_guard` watches a pipe connected to the VM and kills Maude's process
  group when the pipe closes. This also covers a VM crash or abrupt halt.
  The C-Node bridge manages its own process group independently of this setting.

  ## Configuration

  Set `:guard` on a worker, on `ExMaude.Pool.child_spec/1` or in application
  configuration. Worker options take precedence.

    * `true` (default) uses the helper when available. On Unix, ExMaude logs
      a warning once per missing or unusable helper path.
    * `:required` fails startup if the helper cannot run.
    * `false` starts the configured executable directly.

  For example, an application can require the guard by default.

      config :ex_maude, guard: :required

  Building the helper requires Make and a C compiler. Setting
  `EX_MAUDE_BUILD_CNODE=0` skips both native helpers. Use `available?/0` to
  check the helper in the deployed environment. Windows has no guard.

  ## Limits

  On Linux the guard also adopts orphaned descendants, and the kernel kills
  the direct child if the guard dies. On macOS a process that leaves the group
  can survive, as can the interpreter if the guard itself receives `SIGKILL`.
  A PTY wrapper can put Maude in a separate session where cleanup depends on
  terminal hangup.

  Unguarded workers target only the direct child during orderly shutdown.
  Descendants can survive even a normal stop. After an abrupt VM exit the
  interpreter itself may also survive. An unguarded NIF child can inherit
  open pipe descriptors and delay cleanup by other workers' helpers.
  """

  import Bitwise, only: [&&&: 2]

  alias ExMaude.Binary

  require Logger

  # A runnable helper exits with EX_USAGE when called without arguments.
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
  def available?, do: usable?(path(), :none)

  @doc false
  @spec launcher(keyword()) ::
          {:ok, Path.t() | nil} | {:error, :timeout | {:guard_unavailable, Path.t()}}
  def launcher(opts \\ []) do
    guard = Keyword.get(opts, :guard_path) || path()
    mode = mode(opts)

    deadline = Keyword.get(opts, :startup_deadline_ms, :none)
    available = mode != false and usable?(guard, deadline)

    cond do
      is_integer(deadline) and System.monotonic_time(:millisecond) >= deadline ->
        {:error, :timeout}

      mode == false ->
        {:ok, nil}

      available ->
        {:ok, guard}

      mode == :required ->
        {:error, {:guard_unavailable, guard}}

      true ->
        unguarded(guard)
    end
  end

  # Warn once per path only when falling back implicitly.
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
  # Preserve the spawn error that Port.open would report for an unwrapped executable.
  @spec wrap(Path.t(), [String.t()], keyword()) ::
          {:ok, {Path.t(), [String.t()]}, boolean()}
          | {:error, :timeout | {:guard_unavailable, Path.t()} | {:spawn, File.posix()}}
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

  # A release built against a different libc may contain an unusable binary.
  defp usable?(guard, deadline) do
    case identity(guard) do
      {:ok, identity} -> remembered(guard, identity, deadline)
      :error -> false
    end
  end

  defp identity(guard) do
    with {:unix, _} <- :os.type(),
         {:ok, %File.Stat{type: :regular} = stat} <- File.stat(guard),
         true <- (stat.mode &&& 0o111) != 0 do
      {:ok, {stat.inode, stat.mode, stat.mtime, stat.ctime, stat.size}}
    else
      _ -> :error
    end
  end

  defp remembered(guard, identity, deadline) do
    key = {__MODULE__, guard}

    case :persistent_term.get(key, nil) do
      {^identity, runs} ->
        runs

      _ ->
        cap = System.monotonic_time(:millisecond) + @probe_timeout_ms
        expires = if deadline == :none, do: cap, else: min(cap, deadline)
        remember(key, identity, probe(guard, expires))
    end
  end

  # Retry inconclusive probes on the next launch.
  defp remember(key, identity, {:answer, runs}) do
    :persistent_term.put(key, {identity, runs})
    runs
  end

  defp remember(_, _, :unknown), do: false

  defp probe(guard, deadline) do
    if System.monotonic_time(:millisecond) < deadline do
      port =
        Port.open({:spawn_executable, guard}, [:binary, :exit_status, :stderr_to_stdout, args: []])

      await_usage(port, deadline)
    else
      :unknown
    end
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

  # Unlink before flushing so no later exit message reaches the worker.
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
  # Poll for exit without sending a signal to a potentially reused PID.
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
