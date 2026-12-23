defmodule ExMaude.Verification.Version do
  @moduledoc """
  Reads the version label reported by an executable.

  `decode/1` trims ASCII whitespace at the edges and preserves the remaining
  bytes. The label can include build information and carries no proof of
  executable identity.
  """

  alias ExMaude.Error

  @max_bytes 65_536
  @layout [32, 9, 10, 13]

  @doc """
  Decodes a nonempty UTF-8 version label with no NUL bytes.

  Trims leading and trailing spaces, tabs, CR and LF. Invalid or empty
  labels return a parse error. Non-binary inputs return a validation error.
  Inputs over 64 KiB return `:response_too_large`.
  """
  @spec decode(binary()) :: {:ok, String.t()} | {:error, Error.t()}
  def decode(bytes) when is_binary(bytes) and byte_size(bytes) > @max_bytes,
    do: {:error, Error.response_too_large(@max_bytes)}

  def decode(bytes) when is_binary(bytes) do
    with true <- String.valid?(bytes) and not String.contains?(bytes, <<0>>),
         label = trim_right(trim_left(bytes)),
         true <- label != "" do
      {:ok, label}
    else
      _ -> {:error, Error.new(:parse_error, "version label is missing or malformed")}
    end
  end

  def decode(_), do: {:error, Error.new(:validation, "version bytes must be binary")}

  defp trim_left(<<character, rest::binary>>) when character in @layout, do: trim_left(rest)
  defp trim_left(bytes), do: bytes
  defp trim_right(<<>>), do: <<>>

  defp trim_right(bytes) do
    size = byte_size(bytes)

    if :binary.at(bytes, size - 1) in @layout,
      do: trim_right(binary_part(bytes, 0, size - 1)),
      else: bytes
  end
end
