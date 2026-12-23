defmodule ExMaude.Verification.Budget do
  @moduledoc """
  Computes the time left for a bounded operation.

  Pass the deadline and the current time in monotonic milliseconds from
  the same VM. With `:none` as the deadline, the operation keeps its full
  timeout.
  """

  @doc """
  Narrows a positive operation cap to the remaining absolute budget.

  A deadline at or before `now` returns `{:error, :expired}`. Invalid inputs return
  `{:error, :invalid}`. Signed integer timestamps are valid clock observations.
  """
  @spec remaining(pos_integer(), integer() | :none, integer()) ::
          {:ok, pos_integer()} | {:error, :expired | :invalid}
  def remaining(timeout, :none, now) when is_integer(timeout) and timeout > 0 and is_integer(now),
    do: {:ok, timeout}

  def remaining(timeout, deadline, now)
      when is_integer(timeout) and timeout > 0 and is_integer(deadline) and is_integer(now) do
    if deadline > now, do: {:ok, min(timeout, deadline - now)}, else: {:error, :expired}
  end

  def remaining(_, _, _), do: {:error, :invalid}
end
