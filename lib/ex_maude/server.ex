defmodule ExMaude.Server do
  @moduledoc """
  Runs commands on a specific Maude worker.

  Use `ExMaude.Pool.transaction/2` to borrow a worker. `start_link/1` starts
  a dedicated worker using the configured `ExMaude.Backend`. A dedicated
  worker retains module definitions and selection until it stops.

      {:ok, pid} = ExMaude.Server.start_link([])
      {:ok, "3"} = ExMaude.Server.execute(pid, "reduce in NAT : 1 + 2 .")
      :ok = ExMaude.Server.stop(pid)

  Worker options include `:maude_path`, `:preload_modules` and
  `:max_response_bytes` (default 16 MiB). Port and NIF workers also accept
  `:guard`. See `ExMaude.Guard` for startup and shutdown behavior.
  """

  alias ExMaude.{Backend, Config}

  @default_timeout_ms 5_000

  @doc """
  Starts a new Maude server process using the configured backend.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    Backend.impl().start_link(opts)
  end

  @doc """
  Executes a Maude command and waits for the result.

  ## Options

    * `:timeout` limits the command in milliseconds, including time queued
      at the worker. Defaults to the configured timeout, otherwise 5,000 ms
      for Port and 30,000 ms for C-Node and NIF.
    * `:deadline_ms` sets an absolute expiry on the caller's
      `System.monotonic_time(:millisecond)` clock.
  """
  @spec execute(GenServer.server(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def execute(server, command, opts \\ []) do
    backend_for(server).execute(server, command, opts)
  end

  @doc """
  Loads a Maude file into this server's session.
  """
  @spec load_file(GenServer.server(), Path.t()) :: :ok | {:error, term()}
  def load_file(server, path) do
    backend_for(server).load_file(server, path)
  end

  @doc """
  Checks if the Maude process is alive.
  """
  @spec alive?(GenServer.server()) :: boolean()
  def alive?(server) do
    backend_for(server).alive?(server)
  end

  @doc """
  Stops the Maude server.
  """
  @spec stop(GenServer.server()) :: :ok
  def stop(server) do
    backend_for(server).stop(server)
  end

  @doc """
  Returns the default timeout in milliseconds.
  """
  @spec default_timeout() :: pos_integer()
  def default_timeout, do: Config.timeout(@default_timeout_ms)

  defp backend_for(server) when is_pid(server) and node(server) == node() do
    with {:dictionary, dictionary} <- Process.info(server, :dictionary),
         {module, :init, 1} <- Keyword.get(dictionary, :"$initial_call"),
         true <- module in backend_modules() do
      module
    else
      _ -> Backend.impl()
    end
  end

  defp backend_for(_), do: Backend.impl()

  defp backend_modules do
    [ExMaude.Backend.Port, ExMaude.Backend.CNode, ExMaude.Backend.NIF]
  end
end
