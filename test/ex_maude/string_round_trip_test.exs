defmodule ExMaude.StringRoundTripTest do
  @moduledoc false

  use ExUnit.Case, async: true

  alias ExMaude.Syntax

  test "quoted output restores punctuation and unicode without consuming the next value" do
    for word <- ExMaude.StringCorpus.values() do
      text = Syntax.encode_string(word) <> " " <> Syntax.encode_string("tail")
      assert Syntax.quoted_strings(text) == [word, "tail"]
    end
  end
end
