defmodule ExMaude.PoolShutdownTest do
  @moduledoc """
  Checks that an orderly VM stop leaves no interpreter behind.

  Each backend runs in its own VM. Every worker is busy with a command that
  never ends when the VM stops, which is the case that end-of-input cannot
  clean up: an interpreter in the middle of a command does not read its input.
  """

  use ExUnit.Case, async: true

  alias ExMaude.{Backend, DisposableVM, NIFCase}

  @fake_maude Path.expand("../support/fake_maude.sh", __DIR__)

  @moduletag :tmp_dir
  @moduletag timeout: 60_000

  test "port", %{tmp_dir: dir} do
    assert_nothing_left(stop_while_busy("port", dir), dir)
  end

  @tag :nif
  @tag :integration
  unless NIFCase.nif_available?(), do: @tag(skip: "NIF not built")

  test "nif", %{tmp_dir: dir} do
    assert_nothing_left(stop_while_busy("nif", dir), dir)
  end

  @tag :cnode
  unless Backend.available?(:cnode), do: @tag(skip: "maude_bridge not built")

  test "cnode", %{tmp_dir: dir} do
    name = "shutdown_#{System.pid()}_#{System.unique_integer([:positive])}"
    assert_nothing_left(stop_while_busy("cnode", dir, sname: name), dir)
  end

  defp stop_while_busy(backend, dir, opts \\ []) do
    opts = Keyword.merge([erl: "+SDio 10", env: [{"FAKE_MAUDE_JOURNAL", dir}]], opts)

    assert {:ok, result} =
             DisposableVM.run("pool_shutdown_probe.exs", [backend, @fake_maude], opts)

    result
  end

  # The VM has exited by now, so nothing is left that could still clean up.
  defp assert_nothing_left(result, dir) do
    assert result.wedged == 4
    assert %{in_use: 4} = result.status

    interpreters = for file <- File.ls!(dir), do: hd(String.split(file, "."))
    assert length(interpreters) == 4

    for os_pid <- interpreters ++ Enum.map(result.os_pids, &Integer.to_string/1) do
      assert gone?(os_pid, 100), "process #{os_pid} outlived the VM"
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
