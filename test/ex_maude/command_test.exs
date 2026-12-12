defmodule ExMaude.CommandTest do
  use ExUnit.Case, async: true

  alias ExMaude.Command

  describe "reduce/3 command building" do
    test "builds correct reduce command format" do
      assert Command.reduce("NAT", "1 + 2 + 3") == "reduce in NAT : 1 + 2 + 3"
    end
  end

  describe "rewrite/3 command building" do
    test "builds rewrite command without max_rewrites" do
      assert Command.rewrite("MY-MOD", "initial", []) == "rewrite in MY-MOD : initial"
    end

    test "builds rewrite command with max_rewrites" do
      assert Command.rewrite("MY-MOD", "initial", max_rewrites: 100) ==
               "rewrite [100] in MY-MOD : initial"
    end
  end

  describe "search/4 command building" do
    test "builds search command with defaults" do
      assert Command.search("MY-MOD", "init", "goal", []) ==
               "search [1, 100] in MY-MOD : init =>* goal"
    end

    test "distinguishes a depth bound from an explicit unbounded search" do
      assert Command.search("M", "a", "b", max_solutions: 5, max_depth: 50) ==
               "search [5, 50] in M : a =>* b"

      assert Command.search("M", "a", "b", max_solutions: 5, max_depth: :unbounded) ==
               "search [5] in M : a =>* b"
    end

    test "supports different arrow operators" do
      for arrow <- ["=>1", "=>+", "=>*", "=>!"] do
        assert Command.search("M", "a", "b", arrow: arrow) =~ " #{arrow} "
      end
    end

    test "supports condition clause" do
      assert Command.search("M", "a", "S:State", condition: "property(S)") =~
               "such that property(S)"
    end
  end

  describe "parse/3 command building" do
    test "builds parse command" do
      assert Command.parse("NAT", "1 + 2") == "parse in NAT : 1 + 2"
    end
  end

  describe "load_file/1" do
    test "quotes file paths as one Maude argument" do
      assert Command.load_file(~s|/tmp/a "quoted" module.maude|) ==
               ~s|load "/tmp/a \\"quoted\\" module.maude"|
    end
  end
end
