defmodule ExMaude.Backend.CNodeTest do
  @moduledoc false

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias ExMaude.Backend
  alias ExMaude.Backend.CNode

  test "live workers reserve different bounded node slots" do
    parent = self()

    workers =
      for _ <- 1..3 do
        spawn_monitor(fn ->
          send(parent, {self(), CNode.reserve_node_slot(0)})
          receive do: (:stop -> :ok)
        end)
      end

    slots =
      for {pid, _} <- workers do
        assert_receive {^pid, {:ok, slot}}, 5_000
        slot
      end

    assert length(Enum.uniq(slots)) == 3
    assert Enum.all?(slots, &(&1 in 0..1023))

    for {pid, ref} <- workers do
      send(pid, :stop)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000
    end

    # The registry processes monitor exits asynchronously.
    released = hd(slots)

    assert Enum.reduce_while(1..100, false, fn _, _ ->
             if :global.whereis_name({CNode, node(), released}) == :undefined do
               {:halt, true}
             else
               Process.sleep(10)
               {:cont, false}
             end
           end)

    assert {:ok, ^released} = CNode.reserve_node_slot(released)
  end

  unless Node.alive?() do
    test "reports the missing startup prerequisite on a non-distributed node" do
      Process.flag(:trap_exit, true)
      assert {:error, {:cnode_start_failed, reason}} = CNode.start_link([])

      if Backend.available?(:cnode) do
        assert reason == :node_not_distributed
      else
        assert {:missing_binary, path} = reason
        refute File.exists?(path)
      end
    end
  end

  describe "cookie handshake" do
    test "encodes the cookie outside process arguments" do
      assert {:ok, <<6::unsigned-big-32, "secret">>} =
               CNode.encode_cookie_handshake("secret")
    end

    test "rejects empty and oversized cookies" do
      assert {:error, :invalid_cookie} = CNode.encode_cookie_handshake("")
      assert {:error, :invalid_cookie} = CNode.encode_cookie_handshake(String.duplicate("x", 256))
    end
  end

  describe "availability" do
    test "available? checks for maude_bridge binary" do
      priv_dir = :code.priv_dir(:ex_maude)
      binary_path = Path.join(priv_dir, "maude_bridge")
      binary_exists = File.exists?(binary_path)

      assert Backend.available?(:cnode) == binary_exists
    end
  end

  test "a stopped server is unavailable for new commands" do
    {pid, ref} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
    refute CNode.alive?(pid)
    assert catch_exit(CNode.execute(pid, "test", timeout: 100))
  end

  describe "callback behavior for disconnected state" do
    test "execute and load_file return not_connected errors" do
      state = %CNode{connected: false}

      assert {:reply, {:error, execute_error}, ^state} =
               CNode.handle_call({:execute, "reduce in NAT : 1 .", 100}, self(), state)

      assert execute_error.type == :not_connected

      assert {:reply, {:error, load_error}, ^state} =
               CNode.handle_call({:load_file, "/tmp/missing.maude", 100}, self(), state)

      assert load_error.type == :not_connected
    end

    test "connected execute stops on bridge send failure" do
      state = %CNode{connected: true, cnode_name: :missing_cnode}

      {worker, ref} = from = {self(), make_ref()}

      # Allow dispatch to finish even when synchronous telemetry handlers are busy.
      # Expiry before dispatch keeps the worker alive and misses the bridge failure.
      assert {:stop, {:shutdown, {:bridge_failure, type}}, ^state} =
               CNode.handle_call(
                 {:execute, "reduce in NAT : 1 .", request(2_000)},
                 from,
                 state
               )

      assert_received {^ref, {:retiring, ^worker, {:error, error}}}
      assert type in [:timeout, :cnode_error]
      assert error.type == type
    end

    test "alive? reflects connection state" do
      disconnected = %CNode{connected: false}
      connected = %CNode{connected: true}

      assert {:reply, false, ^disconnected} = CNode.handle_call(:alive?, self(), disconnected)
      assert {:reply, true, ^connected} = CNode.handle_call(:alive?, self(), connected)
    end

    test "connection retry exhaustion stops the worker" do
      state = %CNode{cnode_name: :missing_cnode}

      assert capture_log(fn ->
               assert {:stop, {:connect_failed, :retries_exhausted}, ^state} =
                        CNode.handle_info({:connect_retry, 0}, state)
             end) =~ "Failed to connect to C-Node"
    end

    test "stale connection retry is ignored after connection" do
      state = %CNode{connected: true}

      assert {:noreply, ^state} = CNode.handle_info({:connect_retry, 5}, state)
    end

    test "nodedown for the bridge stops the worker" do
      state = %CNode{cnode_name: :bridge@localhost}

      assert capture_log(fn ->
               assert {:stop, :nodedown, ^state} =
                        CNode.handle_info({:nodedown, :bridge@localhost}, state)
             end) =~ "went down"
    end

    test "unrelated info messages are ignored" do
      state = %CNode{}

      assert {:noreply, ^state} = CNode.handle_info(:unrelated, state)
    end
  end

  defp request(timeout) do
    {:ok, request} = ExMaude.Dispatch.new(timeout)
    request
  end
end
