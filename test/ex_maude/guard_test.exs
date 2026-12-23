defmodule ExMaude.GuardTest do
  use ExUnit.Case, async: true

  alias ExMaude.{Guard, OSProcess}

  doctest ExMaude.Guard

  @moduletag :tmp_dir
  # A guard that is not usable is reported in the log.
  @moduletag capture_log: true

  defp script(dir, name, body) do
    path = Path.join(dir, name)
    File.write!(path, "#!/bin/sh\n#{body}\n")
    File.chmod!(path, 0o755)
    path
  end

  describe "path/0 and available?/0" do
    test "the guard is expected in the application's priv directory" do
      assert Guard.path() == Path.join(ExMaude.Binary.priv_dir(), "maude_guard")
    end

    test "availability follows the built helper" do
      assert Guard.available?() == match?({:ok, path} when is_binary(path), Guard.launcher())
    end
  end

  test "an uncached guard probe cannot start Maude past the deadline", %{tmp_dir: dir} do
    marker = Path.join(dir, "started")

    helper =
      script(dir, "slow_guard", """
      if [ "$#" -eq 0 ]; then
        sleep 0.3
        exit 64
      fi
      touch "#{marker}"
      exec "$@"
      """)

    opts = [
      maude_path: Path.expand("../support/fake_maude.sh", __DIR__),
      guard_path: helper,
      guard: :required,
      startup_deadline_ms: System.monotonic_time(:millisecond) + 100
    ]

    Process.flag(:trap_exit, true)
    assert {:error, {:maude_start_failed, :no_prompt}} = ExMaude.Backend.Port.start_link(opts)
    refute File.exists?(marker)
    assert {:ok, ^helper} = Guard.launcher(guard_path: helper, guard: :required)
  end

  describe "launcher/1" do
    test "false never uses a guard", %{tmp_dir: dir} do
      assert {:ok, nil} = Guard.launcher(guard: false)
      assert {:ok, nil} = Guard.launcher(guard: false, guard_path: Path.join(dir, "missing"))
    end

    test "a missing guard is tolerated by default and refused when required", %{tmp_dir: dir} do
      missing = Path.join(dir, "missing")

      assert {:ok, nil} = Guard.launcher(guard: true, guard_path: missing)

      assert {:error, {:guard_unavailable, ^missing}} =
               Guard.launcher(guard: :required, guard_path: missing)
    end

    test "a file that is not the guard is not used", %{tmp_dir: dir} do
      foreign = script(dir, "foreign", "exit 0")

      assert {:ok, nil} = Guard.launcher(guard: true, guard_path: foreign)

      assert {:error, {:guard_unavailable, ^foreign}} =
               Guard.launcher(guard: :required, guard_path: foreign)
    end

    test "a file the system cannot execute is not used", %{tmp_dir: dir} do
      # What a helper built for another machine looks like: no such
      # interpreter, or a format the kernel does not know.
      for {name, content} <- [
            {"no-interpreter", "#!/nonexistent/interpreter\n"},
            {"unknown-format", :crypto.strong_rand_bytes(4096)}
          ] do
        foreign = Path.join(dir, name)
        File.write!(foreign, content)
        File.chmod!(foreign, 0o755)

        assert {:ok, nil} = Guard.launcher(guard: true, guard_path: foreign)

        assert {:error, {:guard_unavailable, ^foreign}} =
                 Guard.launcher(guard: :required, guard_path: foreign)
      end
    end

    @tag capture_log: true
    test "a helper that does not answer is given up on, and asked again", %{tmp_dir: dir} do
      # Silent the first time it runs and a guard after that, as a probe that
      # timed out under load would be.
      mark = Path.join(dir, "ran-before")

      helper =
        script(dir, "slow-once", """
        if [ -e '#{mark}' ]; then exit 64; fi
        : > '#{mark}'
        exec cat >/dev/null
        """)

      started = System.monotonic_time(:millisecond)
      assert {:ok, nil} = Guard.launcher(guard: true, guard_path: helper)
      assert (System.monotonic_time(:millisecond) - started) in 1_500..4_000
      refute_received {_, {:exit_status, _}}

      assert {:ok, ^helper} = Guard.launcher(guard: true, guard_path: helper)
    end

    test "an unusable guard that was not asked for is reported once", %{tmp_dir: dir} do
      missing = Path.join(dir, "missing")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, nil} = Guard.launcher(guard: true, guard_path: missing)
          assert {:ok, nil} = Guard.launcher(guard: true, guard_path: missing)
        end)

      assert [_, _] = String.split(log, "without maude_guard")
      assert log =~ missing

      quiet =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, nil} = Guard.launcher(guard: false, guard_path: missing)

          assert {:error, {:guard_unavailable, _}} =
                   Guard.launcher(guard: :required, guard_path: missing)
        end)

      refute quiet =~ "maude_guard"
    end

    test "checking the helper leaves nothing in the caller's mailbox", %{tmp_dir: dir} do
      Process.flag(:trap_exit, true)
      helper = script(dir, "chatty", "echo usage >&2\nexit 64")

      assert {:ok, ^helper} = Guard.launcher(guard_path: helper)
      Process.sleep(50)
      assert {:messages, []} = Process.info(self(), :messages)
    end

    test "a helper that answers like the guard is used", %{tmp_dir: dir} do
      helper = script(dir, "helper", "exit 64")
      assert {:ok, ^helper} = Guard.launcher(guard: true, guard_path: helper)
      assert {:ok, ^helper} = Guard.launcher(guard: :required, guard_path: helper)
    end

    test "removing execute permission invalidates a successful probe", %{tmp_dir: dir} do
      helper = script(dir, "helper", "exit 64")
      assert {:ok, ^helper} = Guard.launcher(guard_path: helper)
      File.chmod!(helper, 0o644)
      assert {:ok, nil} = Guard.launcher(guard_path: helper)

      assert {:error, {:guard_unavailable, ^helper}} =
               Guard.launcher(guard_path: helper, guard: :required)
    end

    test "a rebuilt helper is looked at again", %{tmp_dir: dir} do
      helper = script(dir, "rebuilt", "exit 1")
      assert {:ok, nil} = Guard.launcher(guard_path: helper)

      File.write!(helper, "#!/bin/sh\n# rebuilt\nexit 64\n")
      assert {:ok, ^helper} = Guard.launcher(guard_path: helper)
    end

    test "the application setting applies unless an option overrides it", %{tmp_dir: dir} do
      missing = Path.join(dir, "missing")
      assert Application.get_env(:ex_maude, :guard, true) == true
      assert {:ok, nil} = Guard.launcher(guard_path: missing)
    end

    test "any other setting is an error" do
      assert_raise ArgumentError, ~r/invalid :guard setting/, fn ->
        Guard.launcher(guard: :sometimes)
      end
    end
  end

  describe "wrap/3" do
    test "without a guard the command line is unchanged" do
      assert {:ok, {"/bin/echo", ["a"]}, false} = Guard.wrap("/bin/echo", ["a"], guard: false)
    end

    test "with a guard the program becomes its first argument", %{tmp_dir: dir} do
      helper = script(dir, "helper", "exit 64")

      assert {:ok, {^helper, ["/bin/echo", "a"]}, true} =
               Guard.wrap("/bin/echo", ["a"], guard_path: helper)
    end

    test "a program that cannot be started is reported as the VM reports it", %{tmp_dir: dir} do
      helper = script(dir, "helper", "exit 64")
      plain = Path.join(dir, "plain")
      File.write!(plain, "not a program")

      assert {:error, {:spawn, :enoent}} =
               Guard.wrap(Path.join(dir, "missing"), [], guard_path: helper)

      assert {:error, {:spawn, :eacces}} = Guard.wrap(plain, [], guard_path: helper)
      assert {:error, {:spawn, :eacces}} = Guard.wrap(dir, [], guard_path: helper)
    end
  end

  describe "the built guard" do
    unless Guard.available?(), do: @describetag(skip: "maude_guard not built")

    test "ends its program and the program's children when the port closes", %{tmp_dir: dir} do
      program =
        script(dir, "tree", "trap '' TERM\nsleep 600 &\necho ready\nwhile :; do sleep 600; done")

      port =
        Port.open({:spawn_executable, Guard.path()}, [:binary, :exit_status, args: [program]])

      assert_receive {^port, {:data, "ready\n"}}, 5_000
      {:os_pid, guard} = Port.info(port, :os_pid)
      tree = OSProcess.tree(guard)
      assert length(tree) >= 3

      Port.close(port)
      assert :ok = Guard.await_exit(guard)
      assert OSProcess.await_gone(tree) == []
    end

    test "reports its program's exit status", %{tmp_dir: dir} do
      program = script(dir, "seven", "exit 7")

      port =
        Port.open({:spawn_executable, Guard.path()}, [:binary, :exit_status, args: [program]])

      assert_receive {^port, {:exit_status, 7}}, 5_000
    end
  end

  describe "await_exit/1" do
    test "returns at once without a process id or for one that is gone" do
      assert :ok = Guard.await_exit(nil)

      {_, 0} = System.cmd("true", [])
      port = Port.open({:spawn_executable, "/bin/sh"}, [:exit_status, args: ["-c", "exit 0"]])
      {:os_pid, os_pid} = Port.info(port, :os_pid)
      assert_receive {^port, {:exit_status, 0}}, 5_000

      started = System.monotonic_time(:millisecond)
      assert :ok = Guard.await_exit(os_pid)
      assert System.monotonic_time(:millisecond) - started < 400
    end
  end
end
