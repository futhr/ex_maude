defmodule ExMaude.Dispatch do
  @moduledoc false

  # Admission control shared by the backend workers.
  #
  # A worker call can outlive its caller: `GenServer.call/3` gives up, but the
  # message stays queued. Every request therefore carries an absolute expiry
  # recorded before submission, and a worker refuses requests that expired or
  # lost their caller before anything reached Maude. Such a refusal leaves the
  # session clean. Once a command may have been written, an unusable outcome
  # retires the worker instead.
  #
  # A retiring worker wraps its last reply with `retiring/1`. The caller then
  # waits for the worker to exit before returning, so capacity is restored only
  # after retirement and the pool cannot hand the same worker out again.

  alias ExMaude.{Error, Telemetry}
  alias ExMaude.Verification.Budget

  # How long a caller waits past the expiry for the worker's own timeout reply.
  @reply_grace_ms 1_000
  # A worker accepts a result only this long past the expiry. Keeping it well
  # inside the caller's wait stops a reply from crossing the caller's timeout.
  @accept_grace_ms 500
  # Upper bound on waiting for a retiring worker to exit.
  @retire_wait_ms 5_000

  # `{:shutdown, reason}` exits with which a worker retires on its own. It
  # replies to the caller of an admitted command before stopping, so a caller
  # that sees one of these as an exit knows its own command was never admitted.
  # A kill or a crash proves nothing and is absent on purpose.
  @retirements [
    :command_timeout,
    :response_too_large,
    :caller_lost,
    :late_completion,
    :health_check_failed
  ]

  @type request :: %{
          timeout: non_neg_integer(),
          budget: non_neg_integer(),
          expires_at: integer(),
          submitted: integer()
        }
  @type outcome ::
          :ok
          | :error
          | :timeout
          | :dispatch_expired
          | :caller_lost
          | :late_completion
          | :response_too_large
          | :transport_error

  @doc false
  @spec call(GenServer.server(), atom(), term(), non_neg_integer(), integer() | :none) :: term()
  def call(server, operation, argument, timeout, deadline \\ :none) do
    with {:ok, request} <- new(timeout, deadline) do
      try do
        GenServer.call(server, {operation, argument, request}, request.budget + @reply_grace_ms)
      catch
        :exit, {:timeout, _} ->
          {:error, Error.timeout(timeout)}

        :exit, {{:shutdown, reason}, _} ->
          # The worker stopped before answering this call.
          {:error, Error.pool_error({:worker_stopped, reason})}
      else
        {:retiring, reply} ->
          await_exit(server)
          reply

        reply ->
          reply
      end
    end
  end

  @doc false
  # Marks the reply of a worker that stops right after sending it.
  @spec retiring(reply) :: {:retiring, reply} when reply: term()
  def retiring(reply), do: {:retiring, reply}

  @doc false
  # The reply for a result that came too late or lost its caller.
  @spec unseen(request()) :: {:retiring, {:error, Error.t()}}
  def unseen(request), do: retiring({:error, Error.timeout(request.timeout)})

  @doc false
  # Whether a pool error proves that the worker never admitted the command, in
  # which case running it on another worker cannot repeat a side effect.
  @spec never_admitted?(term()) :: boolean()
  def never_admitted?({:worker_stopped, reason}), do: retirement?({:shutdown, reason})
  def never_admitted?({reason, {GenServer, :call, _}}), do: retirement?(reason)
  def never_admitted?(_), do: false

  # The call was never delivered.
  defp retirement?(:noproc), do: true
  # The interpreter or bridge exited; a worker reports that between commands.
  defp retirement?(:nodedown), do: true
  defp retirement?({kind, _}) when kind in [:maude_exit, :cnode_exit], do: true

  defp retirement?({:shutdown, {kind, _}}) when kind in [:native_failure, :bridge_failure],
    do: true

  defp retirement?({:shutdown, reason}), do: reason in @retirements
  defp retirement?(_), do: false

  defp await_exit(server) do
    with pid when is_pid(pid) <- GenServer.whereis(server) do
      ref = Process.monitor(pid)

      receive do
        {:DOWN, ^ref, :process, ^pid, _} -> :ok
      after
        @retire_wait_ms -> Process.demonitor(ref, [:flush])
      end
    end

    :ok
  end

  @doc false
  @spec new(non_neg_integer(), integer() | :none) :: {:ok, request()} | {:error, Error.t()}
  def new(timeout, deadline \\ :none)

  def new(timeout, deadline) when is_integer(deadline) or deadline == :none do
    now = System.monotonic_time(:millisecond)

    budget =
      case Budget.remaining(timeout, deadline, now) do
        {:ok, budget} -> budget
        {:error, _} -> 0
      end

    request = %{
      timeout: timeout,
      budget: budget,
      expires_at: now + budget,
      submitted: System.monotonic_time()
    }

    if budget == 0, do: {:error, expired(request)}, else: {:ok, request}
  end

  def new(_, _),
    do: {:error, Error.new(:validation, "deadline_ms must be a monotonic millisecond integer")}

  @doc false
  # Admits a request with its budget narrowed to the time that is left.
  @spec admit(request(), GenServer.from()) ::
          {:ok, request()} | {:error, :dispatch_expired | :caller_lost}
  def admit(%{budget: budget}, {caller, _}) when node(caller) != node() and budget <= 0,
    do: {:error, :dispatch_expired}

  def admit(request, {caller, _}) when node(caller) != node() do
    # Monotonic clocks are not comparable between nodes.
    now = System.monotonic_time(:millisecond)

    {:ok, %{request | expires_at: now + request.budget, submitted: System.monotonic_time()}}
  end

  def admit(request, {caller, _}) do
    remaining = request.expires_at - System.monotonic_time(:millisecond)

    cond do
      not Process.alive?(caller) -> {:error, :caller_lost}
      remaining <= 0 -> {:error, :dispatch_expired}
      true -> {:ok, %{request | budget: remaining}}
    end
  end

  @doc false
  # Charges a request for the time it waited inside a worker before its turn.
  # A local request carries an expiry that counts the wait already. One from
  # another node has only its budget, because monotonic clocks are not
  # comparable between nodes.
  @spec waited(request(), GenServer.from(), integer()) :: request()
  def waited(request, {caller, _}, waited_ms) when node(caller) != node(),
    do: %{request | budget: max(request.budget - max(waited_ms, 0), 0)}

  def waited(request, _, _), do: request

  @doc false
  # Whether the caller can still observe a result that is ready now. If not,
  # it saw a failure for a command that changed the session.
  @spec settle(request(), GenServer.from()) :: :ok | {:error, :caller_lost | :late_completion}
  def settle(request, {caller, _}) do
    cond do
      node(caller) == node() and not Process.alive?(caller) ->
        {:error, :caller_lost}

      System.monotonic_time(:millisecond) >= request.expires_at + @accept_grace_ms ->
        {:error, :late_completion}

      true ->
        :ok
    end
  end

  @doc false
  # The callback result for a request that never reached Maude.
  @spec refuse(:dispatch_expired | :caller_lost, request(), atom(), state) ::
          {:reply, {:error, Error.t()}, state} | {:noreply, state}
        when state: struct()
  def refuse(outcome, request, backend, state) do
    queue_time = System.monotonic_time() - request.submitted
    completed(backend, outcome, %{queue_time: queue_time})

    case outcome do
      :dispatch_expired -> {:reply, {:error, expired(request)}, state}
      :caller_lost -> {:noreply, state}
    end
  end

  @doc false
  @spec completed(atom(), outcome(), map()) :: :ok
  def completed(backend, outcome, measurements \\ %{}) do
    Telemetry.server_event(
      :command_complete,
      Map.merge(measurements, %{success: outcome == :ok, outcome: outcome}),
      %{pid: self(), backend: backend}
    )
  end

  @doc false
  @spec failure_outcome(Error.t()) :: :timeout | :response_too_large | :transport_error
  def failure_outcome(%Error{type: type}) when type in [:timeout, :response_too_large], do: type
  def failure_outcome(%Error{}), do: :transport_error

  @doc false
  @spec result_outcome(:ok | {:ok, term()} | {:error, term()}) :: :ok | :error
  def result_outcome({:error, _}), do: :error
  def result_outcome(_), do: :ok

  defp expired(request) do
    error = Error.timeout(request.timeout)
    %{error | details: Map.put(error.details, :dispatched, false)}
  end
end
