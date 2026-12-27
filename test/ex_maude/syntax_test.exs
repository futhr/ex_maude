defmodule ExMaude.SyntaxTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias ExMaude.Syntax

  @letters %{7 => "a", 8 => "b", 9 => "t", 10 => "n", 11 => "v", 12 => "f", 13 => "r"}

  # What Maude 3.5.1 prints for the bytes of a string.
  defp printed(string) do
    content =
      for <<byte <- string>>, into: "" do
        cond do
          byte in [?", ?\\] -> <<?\\, byte>>
          byte in 32..126 -> <<byte>>
          letter = @letters[byte] -> "\\" <> letter
          true -> "\\" <> String.pad_leading(Integer.to_string(byte, 8), 3, "0")
        end
      end

    ~s("#{content}")
  end

  test "reads the escapes that Maude prints" do
    assert Syntax.quoted_strings(~S("k\303\266k" "\001\177" "a\tb\n" "\\n \\303 \"")) ==
             ["kök", <<1, 127>>, "a\tb\n", ~S(\n \303 ")]
  end

  property "every string comes back from its printed form" do
    check all(strings <- list_of(one_of([string(:printable), binary()]), length: 3)) do
      output = Enum.map_join(strings, ", ", &printed/1)
      assert Syntax.quoted_strings(output) == strings
    end
  end

  property "every accepted string comes back from the form that is sent" do
    check all(string <- string(:printable), ExMaude.Validation.string?(string)) do
      assert Syntax.quoted_strings(Syntax.encode_string(string)) == [string]
    end
  end
end
