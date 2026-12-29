defmodule ExMaude.Backend.Port.ReplyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias ExMaude.Backend.Port.Reply

  @prompt "Maude> "

  test "every cut preserves the first frame and the entire following response" do
    for ending <- ["\r", "\n", "\r\n"],
        raw <- [
          "",
          "result String: \"café 🍎 Maude> \\\"quoted\\\"\"" <> ending,
          "Maude>" <> ending <> " Maude> inline" <> ending,
          "x" <> ending <> ending
        ] do
      limit = max(1, byte_size(raw))
      next = "result Nat: 42" <> ending
      suffix = next <> @prompt
      bytes = raw <> @prompt <> suffix

      for cut <- 0..byte_size(bytes) do
        <<left::binary-size(^cut), right::binary>> = bytes
        assert {:ok, ^raw, ^suffix} = collect([left, right], limit)
        assert {:ok, ^next, ""} = collect([suffix], byte_size(next))
        if cut < byte_size(raw) + 7, do: assert({:more, _} = collect([left], limit))
      end
    end
  end

  test "charge a partial prompt to the payload as soon as the prefix breaks" do
    for prefix <- 0..6 do
      possible = "abc\n" <> binary_part(@prompt, 0, prefix)
      assert {:more, reply} = collect([possible], 4)
      assert :response_too_large = Reply.push(reply, "!", 4)
      assert :response_too_large = Reply.push(reply, "\n", 4)
      assert :response_too_large = collect([possible, "!", "\nMaude> "], 4)
    end

    assert :response_too_large = collect(["abcdM"], 4)
    assert :response_too_large = collect(["abcd\nMaude> "], 4)
  end

  property "arbitrary chunk boundaries agree with the first line prompt in the complete bytes" do
    token =
      one_of([
        binary(max_length: 60),
        member_of([
          "\r",
          "\n",
          "Maude> ",
          "Maude>",
          "🍎",
          "aMaude> ",
          "\rMaude> ",
          "M",
          "au",
          "de> "
        ])
      ])

    check all(chunks <- list_of(token, max_length: 60), limit <- integer(1..256), max_runs: 600) do
      chunks = chunks ++ ["\nMaude> ", "more"]
      bytes = IO.iodata_to_binary(chunks)
      [{offset, 7}] = Regex.run(~r/(?:\A|(?<=[\r\n]))Maude> /, bytes, return: :index)
      <<raw::binary-size(^offset), "Maude> ", rest::binary>> = bytes
      expected = if offset > limit, do: :response_too_large, else: {:ok, raw, rest}
      assert collect(chunks, limit) == expected
      assert collect([bytes], limit) == expected
      assert collect(for(<<byte <- bytes>>, do: <<byte>>), limit) == expected
    end
  end

  defp collect(chunks, limit, reply \\ %Reply{})
  defp collect([], _, reply), do: {:more, reply}

  defp collect([chunk | chunks], limit, reply) do
    case Reply.push(reply, chunk, limit) do
      {:ok, raw, rest} -> {:ok, raw, IO.iodata_to_binary([rest | chunks])}
      {:more, next} -> collect(chunks, limit, next)
      :response_too_large -> :response_too_large
    end
  end
end
