defmodule ExMaude.Pool.Owner do
  @moduledoc false

  # Poolboy signals its worker supervisor and exits without waiting for it.
  # Keep the application alive until that supervisor has stopped its children.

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
      {:ok, pool} ->
        [supervisor] = children(pool)
        {:ok, {pool, supervisor}}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @impl GenServer
  def handle_info({:EXIT, pool, reason}, {pool, _} = state), do: {:stop, reason, state}
  def handle_info(_, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_, {pool, supervisor}) do
    refs = Enum.map([pool, supervisor], &Process.monitor/1)
    Process.exit(pool, :shutdown)
    await(refs, System.monotonic_time(:millisecond) + @worker_wait_ms, {pool, supervisor})
  end

  # A pool links to its workers as well as their supervisor. Only follow
  # parent links so an unrelated process linked to the pool is never killed.
  defp children(pid) do
    case Process.info(pid, :links) do
      {:links, links} ->
        for child <- links,
            is_pid(child),
            node(child) == node(),
            child != self(),
            Process.info(child, :parent) == {:parent, pid},
            do: child

      nil ->
        []
    end
  end

  defp await([], _, _), do: :ok

  defp await(refs, deadline, state) do
    receive do
      {:DOWN, ref, :process, _, _} -> await(List.delete(refs, ref), deadline, state)
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> force_stop(state)
    end
  end

  # During overflow startup both poolboy and its supervisor can be blocked
  # in start_link. The new worker is already linked to the supervisor.
  defp force_stop({pool, supervisor}) do
    stop_and_wait(pool)
    Enum.each(children(supervisor), &stop_and_wait/1)
    stop_and_wait(supervisor)
  end

  defp stop_and_wait(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    receive do: ({:DOWN, ^ref, :process, ^pid, _} -> :ok)
  end
end
