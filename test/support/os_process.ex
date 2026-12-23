defmodule ExMaude.OSProcess do
  @moduledoc """
  Looks at operating-system processes from tests.

  A guarded worker's process id is the guard's, and the interpreter is the
  guard's child. `tree/1` returns both, so a test can check that nothing of a
  worker is left without knowing how it was started.
  """

  @doc """
  Returns whether the process exists. A process that exited but was not yet
  collected by its parent still exists.
  """
  @spec alive?(non_neg_integer()) :: boolean()
  def alive?(os_pid) do
    match?({_, 0}, System.cmd("kill", ["-0", Integer.to_string(os_pid)], stderr_to_stdout: true))
  end

  @doc """
  Returns the direct children of a process.
  """
  @spec children(non_neg_integer()) :: [non_neg_integer()]
  def children(os_pid) do
    case System.cmd("pgrep", ["-P", Integer.to_string(os_pid)], stderr_to_stdout: true) do
      {output, 0} -> Enum.map(String.split(output), &String.to_integer/1)
      _ -> []
    end
  end

  @doc """
  Returns a process followed by all of its descendants, parents first.
  """
  @spec tree(non_neg_integer()) :: [non_neg_integer()]
  def tree(os_pid), do: [os_pid | Enum.flat_map(children(os_pid), &tree/1)]

  @doc """
  Returns the scheduler state letters of a process, such as `"T"` for a
  stopped one, or `""` when it does not exist.
  """
  @spec state(non_neg_integer()) :: String.t()
  def state(os_pid) do
    case System.cmd("ps", ["-o", "state=", "-p", Integer.to_string(os_pid)],
           stderr_to_stdout: true
         ) do
      {state, 0} -> String.trim(state)
      _ -> ""
    end
  end

  @doc """
  Writes a launcher into `dir` that starts `program` with `variable` set, and
  returns its path.

  A worker's environment cannot be set from a test in another way that works
  for every backend: the NIF's children inherit the VM's environment as it was
  when the VM started.
  """
  @spec with_env(Path.t(), Path.t(), String.t(), String.t()) :: Path.t()
  def with_env(dir, program, variable, value) do
    path = Path.join(dir, "launch_#{System.unique_integer([:positive])}.sh")

    File.write!(
      path,
      "#!/bin/sh\n#{variable}=#{shell_quote(value)} exec #{shell_quote(program)} \"$@\"\n"
    )

    File.chmod!(path, 0o755)
    path
  end

  @doc """
  Waits until none of the processes exists and returns those that still do
  after `timeout` milliseconds.
  """
  @spec await_gone([non_neg_integer()], non_neg_integer()) :: [non_neg_integer()]
  def await_gone(os_pids, timeout \\ 2_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    await_gone_until(os_pids, deadline)
  end

  # Test directories are named after tests, apostrophes included.
  defp shell_quote(text), do: "'" <> String.replace(text, "'", "'\\''") <> "'"

  defp await_gone_until(os_pids, deadline) do
    case Enum.filter(os_pids, &alive?/1) do
      [] ->
        []

      left ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(10)
          await_gone_until(left, deadline)
        else
          left
        end
    end
  end
end
