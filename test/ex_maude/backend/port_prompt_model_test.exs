defmodule ExMaude.Backend.Port.PromptModelTest do
  use ExUnit.Case, async: true

  alias ExMaude.Backend.Port.Reply
  alias ExMaude.Binary

  @moduletag :integration
  @moduletag :tmp_dir

  @cursors %{
    0 => "line",
    1 => "m",
    2 => "ma",
    3 => "mau",
    4 => "maud",
    5 => "maude",
    6 => "greater",
    :body => "inText"
  }
  @symbols %{
    ?\r => "newline",
    ?\n => "newline",
    ?M => "capM",
    ?a => "a",
    ?u => "u",
    ?d => "d",
    ?e => "e",
    ?> => "gt",
    ?\s => "space"
  }

  test "no byte stream separates the line grammar from the one-byte decoder", %{tmp_dir: dir} do
    observations = observe()
    assert map_size(observations) == 72
    output = search(dir, observations)
    assert output =~ "No solution.", output
    assert output =~ "states: 9 ", output

    for {key, alternative} <- [
          {{"inText", "capM"}, "m"},
          {{"maude", "gt"}, "complete"},
          {{"greater", "space"}, "inText"}
        ] do
      output = search(dir, Map.replace!(observations, key, alternative))
      assert output =~ "Solution 1 ", output
    end
  end

  defp observe do
    for {cursor, name} <- @cursors, byte <- 0..255, reduce: %{} do
      table ->
        key = {name, Map.get(@symbols, byte, "other")}
        next = transition(cursor, byte)
        assert Map.get(table, key, next) == next
        Map.put(table, key, next)
    end
  end

  defp transition(cursor, byte) do
    prefix = if cursor == :body, do: "x", else: binary_part("Maude> ", 0, cursor)
    {:more, reply} = Reply.push(%Reply{}, prefix, 100)
    assert reply.cursor == cursor

    case Reply.push(reply, <<byte>>, 100) do
      {:ok, "", ""} -> "complete"
      {:more, reply} -> Map.fetch!(@cursors, reply.cursor)
    end
  end

  defp search(dir, table) do
    equations =
      Enum.map_join(Enum.sort(table), "\n", fn {{from, symbol}, to} ->
        "eq observed(#{from}, #{symbol}) = #{to} ."
      end)

    model = Path.expand("../../support/port_framing.maude", __DIR__)
    path = Path.join(dir, "check.maude")
    File.write!(path, String.replace(File.read!(model), "--- INSERT OBSERVATIONS", equations))

    {output, status} =
      System.cmd(Binary.find(), ["-no-banner", "-no-advise", "-no-wrap", path],
        stderr_to_stdout: true
      )

    assert status == 0, output
    refute output =~ "Warning:", output
    output
  end
end
