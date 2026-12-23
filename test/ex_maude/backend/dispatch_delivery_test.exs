defmodule ExMaude.Backend.DispatchDeliveryTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias ExMaude.Backend.{CNode, NIF, Port}
  alias ExMaude.{Error, NIFCase}

  @fake_maude Path.expand("../../support/fake_maude.sh", __DIR__)

  @spec pause(list(), map(), map(), tuple()) :: :ok
  def pause(_, _, %{pid: worker}, {worker, controller, ref}) do
    send(controller, {:paused, ref})

    receive do
      ^ref -> :ok
    after
      10_000 -> :ok
    end
  end

  def pause(_, _, _, _), do: :ok

  defp gate(worker, event) do
    ref = make_ref()

    :ok =
      :telemetry.attach(
        ref,
        [:ex_maude, :server, event],
        &__MODULE__.pause/4,
        {worker, self(), ref}
      )

    on_exit(fn -> :telemetry.detach(ref) end)
    ref
  end

  defp release(worker, ref) do
    :ok = :telemetry.detach(ref)
    send(worker, ref)
  end

  for backend <- [Port, NIF, CNode] do
    describe "#{inspect(backend)}" do
      case backend do
        NIF ->
          @describetag :nif
          unless NIFCase.nif_available?(), do: @describetag(skip: "NIF not built")

        CNode ->
          @describetag :cnode
          unless Node.alive?(), do: @describetag(skip: "requires distribution")

        Port ->
          :ok
      end

      setup do
        backend = unquote(backend)
        worker = start_supervised!({backend, maude_path: @fake_maude}, restart: :temporary)
        %{worker: worker, backend: backend}
      end

      test "time in a start handler counts against the deadline", %{
        worker: worker,
        backend: backend
      } do
        ref = gate(worker, :command_start)
        deadline = System.monotonic_time(:millisecond) + 200
        call = Task.async(fn -> backend.execute(worker, "hang", deadline_ms: deadline) end)
        assert_receive {:paused, ^ref}, 1_000
        Process.sleep(max(deadline - System.monotonic_time(:millisecond) + 1, 0))
        release(worker, ref)
        assert {:error, %Error{type: :timeout, details: %{dispatched: false}}} = Task.await(call)
        assert {:ok, _} = backend.execute(worker, "next")
      end

      test "the caller receives the result before completion telemetry", %{
        worker: worker,
        backend: backend
      } do
        ref = gate(worker, :command_complete)
        call = Task.async(fn -> backend.execute(worker, "first", timeout: 1_000) end)
        assert_receive {:paused, ^ref}, 2_000
        result = Task.yield(call, 500)
        release(worker, ref)
        assert {:ok, {:ok, response}} = result
        assert response =~ "first"
        assert {:ok, _} = backend.execute(worker, "next")
      end
    end
  end

  test "a retiring worker stuck in telemetry is dead before checkout can resume" do
    worker = start_supervised!({Port, maude_path: @fake_maude}, restart: :temporary)
    ref = gate(worker, :timeout)
    assert {:error, %Error{type: :timeout}} = Port.execute(worker, "hang", timeout: 50)
    assert_received {:paused, ^ref}
    refute Process.alive?(worker)
  end

  @tag :cnode
  unless Node.alive?(), do: @tag(skip: "requires distribution")

  test "remote calls include time spent in the mailbox before admission" do
    paths = Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
    opts = %{name: :peer.random_name(), connection: :standard_io, args: [~c"+S", ~c"2" | paths]}
    {:ok, peer, _} = :peer.start_link(opts)

    try do
      {:ok, _} = :peer.call(peer, Application, :ensure_all_started, [:elixir])
      true = :peer.call(peer, Node, :connect, [node()])
      worker = start_supervised!({Port, maude_path: @fake_maude}, restart: :temporary)
      assert {:ok, _} = :peer.call(peer, ExMaude.Server, :execute, [worker, "control"])
      # Keep the caller alive inside its reply allowance. A liveness check
      # alone would let this request start with a fresh budget.
      ref = gate(worker, :command_start)

      call =
        Task.async(fn ->
          :peer.call(peer, Port, :execute, [worker, "hang", [timeout: 200]])
        end)

      assert_receive {:paused, ^ref}, 1_000
      Process.sleep(210)
      release(worker, ref)
      assert {:error, %Error{type: :timeout, details: %{dispatched: false}}} = Task.await(call)

      # Also let the call alias expire before the worker reads its mailbox.
      :ok = :sys.suspend(worker)

      try do
        assert {:error, %Error{type: :timeout}} =
                 :peer.call(peer, Port, :execute, [worker, "hang", [timeout: 50]])
      after
        :ok = :sys.resume(worker)
      end

      assert {:ok, _} = Port.execute(worker, "next")
    after
      :peer.stop(peer)
    end
  end
end
