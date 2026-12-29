defmodule ExMaude.Dispatch do
  @moduledoc false

  # A timed-out GenServer.call stays in the worker's mailbox. Refuse it before
  # writing, or retire the session if delivery of the result is uncertain.

  alias ExMaude.{Error, Telemetry}
  alias ExMaude.Verification.Budget

  # How long a caller waits past the expiry for the worker's own timeout reply.
  @reply_grace_ms 1_000
  # A retiring worker may be stuck in a synchronous telemetry handler.
  @retire_wait_ms 5_000

  # A retiring worker replies to its active caller before stopping. Only
  # queued calls can receive these exits without a reply.
  @retirements [
    :command_timeout,
    :response_too_large,
    :unexpected_output,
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
      # Keep the original target even if a registered name is rebound on exit.
      target = GenServer.whereis(server) || server

      try do
        GenServer.call(target, {operation, argument, request}, request.budget + @reply_grace_ms)
      catch
        :exit, {:timeout, _} ->
          {:error, Error.timeout(timeout)}

        :exit, {{:shutdown, reason}, _} ->
          # The worker stopped before answering this call.
          {:error, Error.pool_error({:worker_stopped, reason})}
      else
        {:confirm, worker, ref, reply} ->
          send(worker, ref)
          reply

        {:retiring, worker, reply} ->
          await_exit(worker, target)
          reply

        reply ->
          reply
      end
    end
  end

  @doc false
  # Marks the reply of a worker that stops right after sending it.
  @spec retiring(reply) :: {:retiring, pid(), reply} when reply: term()
  def retiring(reply), do: {:retiring, self(), reply}

  @doc false
  # The reply for a result that came too late or lost its caller.
  @spec unseen(request()) :: {:retiring, pid(), {:error, Error.t()}}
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

  defp await_exit(pid, target) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, _} -> :ok
    after
      @retire_wait_ms ->
        if pid == target do
          Process.exit(pid, :kill)
          receive do: ({:DOWN, ^ref, :process, ^pid, _} -> :ok)
        else
          Process.demonitor(ref, [:flush])
        end
    end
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
  # Telemetry handlers run synchronously. Check the budget again after the
  # handler, deferring the remote clock query until just before dispatch.
  @spec admit(request(), GenServer.from(), (-> :ok)) ::
          {:ok, request()} | {:error, :dispatch_expired | :caller_lost}
  def admit(request, {caller, _} = from, on_start) do
    with :ok <- check_local(request, caller) do
      on_start.()
      admit(request, from)
    end
  end

  defp check_local(_, caller) when node(caller) != node(), do: :ok

  defp check_local(request, caller) do
    cond do
      not Process.alive?(caller) -> {:error, :caller_lost}
      request.expires_at <= System.monotonic_time(:millisecond) -> {:error, :dispatch_expired}
      true -> :ok
    end
  end

  @doc false
  @spec admit(request(), GenServer.from()) ::
          {:ok, request()} | {:error, :dispatch_expired | :caller_lost}
  def admit(request, {caller, _} = from) when node(caller) != node() do
    # Ask the caller's VM how much time is left after mailbox and pool waits.
    # Anchoring the answer before the round trip can only shorten the budget.
    started = System.monotonic_time()
    now = System.convert_time_unit(started, :native, :millisecond)

    with {:ok, remote} <-
           :erpc.call(node(caller), __MODULE__, :admit, [request, from], request.budget) do
      elapsed = System.convert_time_unit(request.budget - remote.budget, :millisecond, :native)

      local = %{
        remote
        | expires_at: now + remote.budget,
          submitted: started - elapsed
      }

      narrow(local)
    end
  catch
    :error, {:erpc, :timeout} -> {:error, :dispatch_expired}
    :error, {:erpc, :noconnection} -> {:error, :caller_lost}
  end

  def admit(request, {caller, _}) do
    with :ok <- check_local(request, caller), do: narrow(request)
  end

  defp narrow(request) do
    remaining = request.expires_at - System.monotonic_time(:millisecond)
    if remaining > 0, do: {:ok, %{request | budget: remaining}}, else: {:error, :dispatch_expired}
  end

  @doc false
  @spec settle(request(), GenServer.from()) :: :ok | {:error, :caller_lost | :late_completion}
  def settle(request, {caller, _}) do
    cond do
      node(caller) == node() and not Process.alive?(caller) ->
        {:error, :caller_lost}

      System.monotonic_time(:millisecond) >= request.expires_at ->
        {:error, :late_completion}

      true ->
        :ok
    end
  end

  @doc false
  # Sending a reply does not tell us whether the call alias is still active.
  # Only reuse a stateful interpreter once the caller acknowledges the result.
  @spec deliver(request(), GenServer.from(), term(), atom(), map()) ::
          :ok | {:error, :caller_lost | :late_completion}
  def deliver(request, from, result, backend, measurements) do
    delivery =
      case settle(request, from) do
        :ok ->
          confirm(from, result)

        {:error, _} = error ->
          GenServer.reply(from, unseen(request))
          error
      end

    outcome =
      case delivery do
        :ok -> result_outcome(result)
        {:error, reason} -> reason
      end

    completed(backend, outcome, measurements)
    delivery
  end

  defp confirm({caller, _} = from, result) do
    ref = Process.monitor(caller)
    GenServer.reply(from, {:confirm, self(), ref, result})

    try do
      receive do
        ^ref -> :ok
        {:DOWN, ^ref, :process, _, _} -> {:error, :caller_lost}
      after
        @reply_grace_ms -> {:error, :late_completion}
      end
    after
      Process.demonitor(ref, [:flush])
    end
  end

  @doc false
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
