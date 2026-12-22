defmodule ExMaude.Pool.Owner do
  @moduledoc false

  # Owns a poolboy pool so that stopping it is synchronous.
  #
  # Poolboy signals its worker supervisor and exits without waiting. A VM that
  # is shutting down can then halt before the workers have cleaned up, and an
  # interpreter that is busy with a command keeps running with no owner. This
  # process stops the pool and returns only once the pool, its supervisor and
  # every worker are gone.

  use GenServer

  # Poolboy gives its workers five seconds before it kills them.
  @worker_wait_ms 5_500

  @doc false
  @spec shutdown_ms() :: 6_500
  def shutdown_ms, do: @worker_wait_ms + 1_000

  @doc false
  @spec start_link(keyword(), keyword()) :: GenServer.on_start()
  def start_link(pool_config, worker_opts),
    do: GenServer.start_link(__MODULE__, {pool_config, worker_opts})

  @impl GenServer
  def init({pool_config, worker_opts}) do
    Process.flag(:trap_exit, true)

    case :poolboy.start_link(pool_config, worker_opts) do
      {:ok, pool} -> {:ok, pool}
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl GenServer
  def handle_info({:EXIT, pool, reason}, pool), do: {:stop, reason, nil}
  def handle_info(_, pool), do: {:noreply, pool}

  @impl GenServer
  def terminate(_, nil), do: :ok

  def terminate(_, pool) do
    # The pool links its supervisor and every worker. The supervisor exits
    # last, after a worker that was still starting.
    watched = for pid <- [pool | linked(pool)], pid != self(), do: Process.monitor(pid)

    # This process is the pool's parent, so the pool runs its own shutdown.
    Process.exit(pool, :shutdown)
    await(watched, System.monotonic_time(:millisecond) + @worker_wait_ms)
  end

  defp linked(pool) do
    case Process.info(pool, :links) do
      {:links, links} -> Enum.filter(links, &is_pid/1)
      nil -> []
    end
  end

  defp await([], _), do: :ok

  defp await(watched, deadline) do
    receive do
      {:DOWN, ref, :process, _, _} -> await(List.delete(watched, ref), deadline)
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> :ok
    end
  end
end
