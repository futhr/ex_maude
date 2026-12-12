defmodule ExMaude.ServerTest do
  use ExUnit.Case, async: false

  alias ExMaude.{Error, Server}

  @fake_maude Path.expand("../support/fake_maude.sh", __DIR__)

  defp start_server(opts) do
    start_supervised!(%{
      id: Server,
      start: {Server, :start_link, [opts]},
      restart: :temporary
    })
  end

  defp set_config(key, value) do
    original = Application.fetch_env(:ex_maude, key)

    on_exit(fn ->
      case original do
        {:ok, previous} -> Application.put_env(:ex_maude, key, previous)
        :error -> Application.delete_env(:ex_maude, key)
      end
    end)

    Application.put_env(:ex_maude, key, value)
  end

  test "normalizes whitespace and terminates each command exactly once" do
    pid = start_server(maude_path: @fake_maude)

    for command <- ["  first   ", "first .", "first .\n"] do
      assert {:ok, ~s("echo:first .")} = Server.execute(pid, command)
    end

    assert {:ok, ~s("echo:second .")} = Server.execute(pid, "second")
  end

  test "stopping a live worker ends its session" do
    pid = start_server(maude_path: @fake_maude)
    assert Server.alive?(pid)
    assert :ok = Server.stop(pid)
    refute Process.alive?(pid)
    refute Server.alive?(pid)
  end

  test "an existing worker keeps its backend when configuration changes" do
    pid = start_server(maude_path: @fake_maude)
    set_config(:backend, :nif)

    assert :ok = Server.load_file(pid, "/tmp/example.maude")
    assert {:ok, ~s("echo:still here .")} = Server.execute(pid, "still here")
    assert Server.alive?(pid)
  end

  test "the configured timeout applies to commands and retires a stalled worker" do
    assert Server.default_timeout() == 5_000
    pid = start_server(maude_path: @fake_maude)
    ref = Process.monitor(pid)
    set_config(:timeout, 60)

    assert Server.default_timeout() == 60

    assert {:error, %Error{type: :timeout, details: %{timeout_ms: 60}}} =
             Server.execute(pid, "hang")

    assert_receive {:DOWN, ^ref, :process, ^pid, {:shutdown, :command_timeout}}, 1_000
  end

  test "an explicit command timeout overrides the configured timeout" do
    set_config(:timeout, 5_000)
    pid = start_server(maude_path: @fake_maude)

    assert {:error, %Error{type: :timeout, details: %{timeout_ms: 80}}} =
             Server.execute(pid, "hang", timeout: 80)
  end

  @tag :integration
  @tag :tmp_dir
  test "a preloaded module and a runtime load share the same session", %{tmp_dir: dir} do
    initial = Path.join(dir, "initial.maude")
    next = Path.join(dir, "next.maude")
    File.write!(initial, "fmod INITIAL is protecting NAT . op n : -> Nat . eq n = 2 . endfm")
    File.write!(next, "fmod NEXT is protecting INITIAL . op m : -> Nat . eq m = n + 1 . endfm")
    pid = start_server(preload_modules: [initial])

    assert {:ok, "2"} = Server.execute(pid, "reduce in INITIAL : n")
    assert :ok = Server.load_file(pid, next)
    assert {:ok, "3"} = Server.execute(pid, "reduce in NEXT : m")
  end

  @tag :integration
  test "a missing file or invalid term does not prevent subsequent reductions" do
    pid = start_server([])
    assert {:error, %Error{}} = Server.load_file(pid, "/nonexistent/file.maude")
    assert {:error, %Error{}} = Server.execute(pid, "reduce in NAT : invalid$$syntax .")
    assert {:ok, "3"} = Server.execute(pid, "reduce in NAT : 1 + 2 .")
    assert {:ok, "6"} = Server.execute(pid, "reduce in NAT : 3 + 3 .")
  end
end
