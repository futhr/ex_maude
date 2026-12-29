defmodule ExMaude.Backend.Port.Reply do
  @moduledoc false

  @prompt "Maude> "
  @width byte_size(@prompt)

  # A number counts bytes of a prompt at the start of the current line.
  # In the body of a line even a complete prompt is ordinary text.
  @type cursor :: :body | 0..6
  @type t :: %__MODULE__{chunks: [binary()], size: non_neg_integer(), cursor: cursor()}
  defstruct chunks: [], size: 0, cursor: 0

  @doc "Consume one read and return the first complete frame with any unread suffix."
  @spec push(t(), binary(), pos_integer()) ::
          {:more, t()} | {:ok, binary(), binary()} | :response_too_large
  def push(reply, "", _), do: {:more, reply}

  def push(reply, chunk, limit) do
    case scan(reply.cursor, chunk, 0) do
      {:done, consumed} ->
        finish(reply, chunk, consumed, limit)

      cursor ->
        size = reply.size + byte_size(chunk)
        pending = if cursor == :body, do: 0, else: cursor

        if size - pending > limit do
          :response_too_large
        else
          {:more, %__MODULE__{size: size, chunks: [chunk | reply.chunks], cursor: cursor}}
        end
    end
  end

  defp finish(reply, chunk, consumed, limit) do
    size = reply.size + consumed - @width

    if size > limit do
      :response_too_large
    else
      <<last::binary-size(^consumed), rest::binary>> = chunk
      bytes = IO.iodata_to_binary(Enum.reverse(reply.chunks, [last]))
      {:ok, binary_part(bytes, 0, size), rest}
    end
  end

  defp scan(cursor, "", _), do: cursor

  # Look for the full marker in the VM. An inline marker ends in a
  # space and cannot overlap a later marker or introduce a line break.
  defp scan(:body, chunk, offset) when byte_size(chunk) > @width do
    case :binary.match(chunk, @prompt) do
      {index, _} ->
        next = index + @width

        if index > 0 and :binary.at(chunk, index - 1) in [?\n, ?\r] do
          {:done, offset + next}
        else
          scan(:body, binary_part(chunk, next, byte_size(chunk) - next), offset + next)
        end

      :nomatch ->
        suffix(chunk)
    end
  end

  defp scan(cursor, <<byte, rest::binary>>, offset) do
    cond do
      byte in [?\n, ?\r] -> scan(0, rest, offset + 1)
      cursor == :body -> scan(:body, rest, offset + 1)
      byte != :binary.at(@prompt, cursor) -> scan(:body, rest, offset + 1)
      cursor + 1 == @width -> {:done, offset + 1}
      true -> scan(cursor + 1, rest, offset + 1)
    end
  end

  # One line ending and at most six bytes of a partial prompt can matter
  # on the next read. A final line ending needs no further inspection.
  defp suffix(chunk) do
    case :binary.last(chunk) do
      byte when byte in [?\n, ?\r] ->
        0

      byte when byte in ~c"Maude>" ->
        scan(:body, binary_part(chunk, byte_size(chunk) - @width, @width), 0)

      _ ->
        :body
    end
  end
end
