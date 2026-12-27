defmodule ExMaude.StringCorpus do
  @moduledoc false

  import ExUnit.Assertions

  alias ExMaude.Syntax

  @alphabet ["a", "å", "🍎", "中", "\"", "\\", "&", "<", "'"]

  @spec values() :: [String.t()]
  def values, do: Enum.flat_map(0..4, &words/1)

  defp words(0), do: [""]
  defp words(n), do: for(word <- words(n - 1), char <- @alphabet, do: word <> char)

  @spec round_trip!(module(), pid()) :: :ok
  def round_trip!(backend, pid) do
    for value <- ["Maude> ", "中 Maude> \"🍎\""] ++ values() do
      command = "reduce in STRING : " <> Syntax.encode_string(value)
      assert {:ok, result} = backend.execute(pid, command)
      assert Syntax.quoted_strings(result) == [value]
    end

    assert {:ok, "42"} = backend.execute(pid, "reduce in NAT : 40 + 2")
    :ok
  end
end
