defmodule ExMaude.Verification.CommandEchoIntegrationTest do
  use ExUnit.Case, async: false
  alias ExMaude.Verification.SearchRun
  @moduletag :integration
  @model """
  mod ECHO is
    protecting NAT .
    sort S .
    op pair : Nat Nat -> S [ctor] .
    op bad : -> S [ctor] .
    rl [fail] : pair(2, 3) => bad .
  endm
  """
  test "actual compact and spaced queries retain distinct bytes and identical paths" do
    path = ExMaude.Binary.find() || flunk("Maude executable required")

    query = %{
      module: "ECHO",
      initial: "pair(2,3)",
      pattern: "bad",
      max_depth: 2,
      max_solutions: 2
    }

    assert {:ok, compact} = SearchRun.run(@model, query, maude_path: path)

    assert {:ok, spaced} =
             SearchRun.run(@model, %{query | initial: "pair(2, 3)"}, maude_path: path)

    if directory = System.get_env("ECHO_EVIDENCE_DIR") do
      File.mkdir_p!(directory)

      File.write!(
        Path.join(directory, "real-receipts.etf"),
        :erlang.term_to_binary({compact, spaced})
      )
    end

    assert compact.termination == :completed_declared_bound
    assert spaced.termination == :completed_declared_bound
    assert compact.solutions == spaced.solutions
    refute compact.query_digest == spaced.query_digest
    assert compact.model_digest == spaced.model_digest
    assert compact.trace.bytes == spaced.trace.bytes
    assert {:ok, decoded} = ExMaude.Verification.Path.decode(compact.trace.bytes, 1)
    assert length(decoded.nodes) == 2
    assert length(decoded.edges) == 1
    assert compact.parser_version == "ex_maude.search-run.v4"
  end

  test "a query with letters outside ASCII is recognized in its echo" do
    path = ExMaude.Binary.find() || flunk("Maude executable required")

    model = """
    mod ECHO is
      protecting STRING .
      sort S .
      op named : String -> S [ctor] .
      rl [rename] : named("kök") => named("東京") .
    endm
    """

    query = %{module: "ECHO", initial: ~S|named("kök")|, pattern: ~S|named("東京")|}
    query = Map.merge(query, %{max_depth: 2, max_solutions: 1})

    assert {:ok, receipt} = SearchRun.run(model, query, maude_path: path)

    if directory = System.get_env("ECHO_EVIDENCE_DIR") do
      File.mkdir_p!(directory)
      File.write!(Path.join(directory, "unicode-receipt.etf"), :erlang.term_to_binary(receipt))
    end

    assert receipt.termination == :solution_limit
    assert [%{solution: 1}] = receipt.solutions
  end
end
