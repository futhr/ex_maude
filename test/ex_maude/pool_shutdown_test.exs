defmodule ExMaude.PoolShutdownTest do
  @moduledoc """
  Checks that no interpreter is left behind when the VM ends, however it ends.

  Each case runs in its own VM. Every worker is busy with a command that never
  ends when the VM goes away, which is the case that end-of-input cannot clean
  up: an interpreter in the middle of a command does not read its input.

  An orderly stop runs the workers' shutdown. A halt, a crash and `SIGKILL`
  run nothing in the VM, so there only the guard, or the C-Node bridge, can
  end the interpreters. Those cases use interpreters that have a child of
  their own, which has to go as well.
  """

  use ExUnit.Case, async: true

  alias ExMaude.{Backend, DisposableVM, Guard, NIFCase}

  @fake_maude Path.expand("../support/fake_maude.sh", __DIR__)

  # How the VM ends and the exit status that gives it.
  @exits [stop: 0, halt: 0, crash: 1, kill: 137]

  @moduletag :tmp_dir
  @moduletag timeout: 60_000

  describe "without a guard, an orderly stop leaves nothing behind:" do
    test "port", %{tmp_dir: dir} do
      assert_nothing_left(
        end_while_busy("port", dir, command: "hang", exit: :stop, guard: false),
        dir
      )
    end

    @tag :nif
    @tag :integration
    unless NIFCase.nif_available?(), do: @tag(skip: "NIF not built")

    test "nif", %{tmp_dir: dir} do
      assert_nothing_left(
        end_while_busy("nif", dir, command: "hang", exit: :stop, guard: false),
        dir
      )
    end
  end

  for {exit, _} <- @exits do
    describe "with a guard, #{exit} leaves nothing behind:" do
      @describetag exit: exit

      unless Guard.available?(), do: @describetag(skip: "maude_guard not built")

      test "port", %{tmp_dir: dir, exit: exit} do
        assert_nothing_left(end_while_busy("port", dir, exit: exit), dir)
      end

      # The wrapper gives the interpreter a session of its own, out of the
      # guard's process group. It still ends: on Linux the guard finds it, and
      # elsewhere it loses its terminal with the wrapper.
      unless System.find_executable("script"), do: @tag(skip: "script is not installed")

      test "port behind a pseudo-terminal", %{tmp_dir: dir, exit: exit} do
        result = end_while_busy("port", dir, exit: exit, pty: true)
        assert_nothing_left(result, dir)
      end

      @tag :nif
      @tag :integration
      unless NIFCase.nif_available?(), do: @tag(skip: "NIF not built")

      test "nif", %{tmp_dir: dir, exit: exit} do
        assert_nothing_left(end_while_busy("nif", dir, exit: exit), dir)
      end
    end

    describe "the bridge leaves nothing behind after #{exit}:" do
      @describetag exit: exit
      @describetag :cnode

      unless Backend.available?(:cnode), do: @describetag(skip: "maude_bridge not built")

      test "cnode", %{tmp_dir: dir, exit: exit} do
        name = "shutdown_#{System.pid()}_#{System.unique_integer([:positive])}"
        result = end_while_busy("cnode", dir, exit: exit, sname: name)
        assert_nothing_left(result, dir)
      end
    end
  end

  # Options: `:exit` (required), `:command` (default `brood`), `:guard`
  # (default true), `:pty`; the rest goes to the disposable VM.
  defp end_while_busy(backend, dir, opts) do
    {exit, opts} = Keyword.pop!(opts, :exit)
    {command, opts} = Keyword.pop(opts, :command, "brood")
    {guard, opts} = Keyword.pop(opts, :guard, true)
    {pty, opts} = Keyword.pop(opts, :pty, false)

    env = [
      {"FAKE_MAUDE_JOURNAL", dir},
      {"ERL_CRASH_DUMP", "/dev/null"},
      {"PROBE_PTY", if(pty, do: "1", else: "0")}
    ]

    opts = Keyword.merge([erl: "+SDio 10", env: env, status: @exits[exit]], opts)
    args = [backend, @fake_maude, command, to_string(exit), to_string(guard)]

    assert {:ok, result} = DisposableVM.run("pool_shutdown_probe.exs", args, opts)
    result
  end

  # The VM has exited by now, so nothing is left in it that could clean up.
  defp assert_nothing_left(result, dir) do
    assert result.wedged == 4
    assert %{in_use: 4} = result.status
    assert length(result.os_pids) == 4

    {broods, journals} = Enum.split_with(File.ls!(dir), &String.ends_with?(&1, ".brood"))
    interpreters = for file <- journals, do: hd(String.split(file, "."))
    children = for file <- broods, do: String.trim(File.read!(Path.join(dir, file)))

    assert length(interpreters) == 4
    assert length(children) in [0, 4]

    for {kind, os_pids} <- [
          interpreter: interpreters,
          "interpreter's child": children,
          "worker's process": Enum.map(result.os_pids, &Integer.to_string/1)
        ],
        os_pid <- os_pids do
      assert gone?(os_pid, 200), "#{kind} #{os_pid} outlived the VM"
    end
  end

  # An orphan stays visible until its new parent has reaped it.
  defp gone?(os_pid, attempts) do
    case System.cmd("kill", ["-0", os_pid], stderr_to_stdout: true) do
      {_, 0} when attempts > 0 -> Process.sleep(10) && gone?(os_pid, attempts - 1)
      {_, status} -> status != 0
    end
  end
end
