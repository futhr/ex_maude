defmodule ExMaude.Syntax do
  @moduledoc false

  # Maude prints these control characters as a letter. It prints every other
  # byte outside printable ASCII as three octal digits.
  @escapes %{?a => 7, ?b => 8, ?t => 9, ?n => 10, ?v => 11, ?f => 12, ?r => 13}

  @doc false
  @spec encode_string(String.t()) :: String.t()
  def encode_string(value) when is_binary(value) do
    escaped =
      value
      |> String.replace("\\", "\\\\")
      |> String.replace("\"", "\\\"")

    ~s("#{escaped}")
  end

  @doc false
  @spec quoted_strings(String.t()) :: [String.t()]
  def quoted_strings(input) when is_binary(input) do
    ~r/"((?:\\.|[^"\\])*)"/s
    |> Regex.scan(input, capture: :all_but_first)
    |> Enum.map(fn [content] -> decode_string_content(content) end)
  end

  @doc false
  @spec captured_strings(Regex.t(), String.t()) :: [String.t()]
  def captured_strings(regex, input) do
    regex
    |> Regex.scan(input, capture: :all_but_first)
    |> Enum.map(fn [content] -> decode_string_content(content) end)
  end

  defp decode_string_content(content), do: decode(content, <<>>)

  defp decode(<<?\\, a, b, c, rest::binary>>, decoded)
       when a in ?0..?3 and b in ?0..?7 and c in ?0..?7,
       do: decode(rest, <<decoded::binary, (a - ?0) * 64 + (b - ?0) * 8 + c - ?0>>)

  defp decode(<<?\\, char, rest::binary>>, decoded) when char in [?\\, ?"],
    do: decode(rest, <<decoded::binary, char>>)

  defp decode(<<?\\, char, rest::binary>>, decoded) when is_map_key(@escapes, char),
    do: decode(rest, <<decoded::binary, @escapes[char]>>)

  defp decode(<<byte, rest::binary>>, decoded), do: decode(rest, <<decoded::binary, byte>>)
  defp decode(<<>>, decoded), do: decoded
end
