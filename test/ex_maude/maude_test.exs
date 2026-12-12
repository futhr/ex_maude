defmodule ExMaude.MaudeTest do
  @moduledoc false

  use ExMaude.MaudeCase

  alias ExMaude.{Error, Maude, Pool}

  doctest ExMaude.Maude

  @stages """
  mod STAGES is
    sort Stage .
    ops start middle finish : -> Stage .
    rl start => middle .
    rl middle => finish .
  endm
  """

  describe "load_file/1 validation" do
    test "returns error for non-existent file" do
      result = Maude.load_file("/nonexistent/path/to/file.maude")
      assert {:error, %Error{type: :file_not_found}} = result
    end

    test "error contains path in details" do
      path = "/missing/module.maude"
      {:error, error} = Maude.load_file(path)

      assert error.details.path == path
    end
  end

  describe "ensure_file_loaded/2 validation" do
    test "returns a structured error for a non-existent file" do
      assert {:error, %Error{type: :file_not_found}} =
               Maude.ensure_file_loaded("/nonexistent/path/to/file.maude")
    end
  end

  test "loading source requires a running pool" do
    assert {:error, %Error{type: :pool_error, details: %{reason: :not_started}}} =
             Maude.load_module(@stages, pool: :missing_module_pool)
  end

  describe "reduce/3 integration" do
    @tag :integration
    test "reduces NAT expression", %{maude_available: true} do
      {:ok, result} = Maude.reduce("NAT", "1 + 2 + 3")
      assert result == "6"
    end

    @tag :integration
    test "reduces BOOL expression", %{maude_available: true} do
      {:ok, result} = Maude.reduce("BOOL", "true and false")
      assert result == "false"
    end

    @tag :integration
    test "reduces with timeout option", %{maude_available: true} do
      {:ok, result} = Maude.reduce("NAT", "1 + 1", timeout: 10_000)
      assert result == "2"
    end

    @tag :integration
    test "reduces a partial function to a kind-level result", %{maude_available: true} do
      # 1 / 0 has no well-sorted normal form; Maude answers `result [Rat]: 1 / 0`.
      {:ok, result} = Maude.reduce("RAT", "1 / 0")
      assert result == "1 / 0"
    end

    @tag :integration
    test "handles invalid module", %{maude_available: true} do
      result = Maude.reduce("NONEXISTENT-MODULE", "1 + 1")
      assert {:error, %Error{}} = result
    end

    @tag :integration
    test "handles parse error", %{maude_available: true} do
      result = Maude.reduce("NAT", "invalid$$syntax")
      assert {:error, %Error{}} = result
    end
  end

  describe "rewrite/3 integration" do
    @tag :integration
    test "rewrites simple term", %{maude_available: true} do
      {:ok, result} = Maude.rewrite("NAT", "0", max_rewrites: 10)
      assert result == "0"
    end

    @tag :integration
    test "respects max_rewrites", %{maude_available: true} do
      assert :ok = Maude.load_module(@stages)
      assert {:ok, "middle"} = Maude.rewrite("STAGES", "start", max_rewrites: 1)
      assert {:ok, "finish"} = Maude.rewrite("STAGES", "start", max_rewrites: 2)
    end
  end

  describe "execute/2 integration" do
    @tag :integration
    test "executes raw command", %{maude_available: true} do
      assert {:ok, "4"} = Maude.execute("reduce in NAT : 2 + 2 .")
    end
  end

  describe "version/0 integration" do
    @tag :integration
    test "reports the selected interpreter version", %{maude_path: path} do
      assert {:ok, version} = Maude.version()
      assert version =~ ~r/^\d+\.\d+/

      if ExMaude.Binary.bundled?() and path == ExMaude.Binary.bundled_path() do
        assert version == ExMaude.Binary.version()
      end
    end

    test "reports a structured error for an unrunnable binary" do
      assert {:error, %Error{type: :file_not_found}} = Maude.version("/nonexistent/maude")
    end
  end

  describe "parse/3 integration" do
    @tag :integration
    test "parses term without reducing", %{maude_available: true} do
      assert {:ok, "NzNat: 1 + 2"} = Maude.parse("NAT", "1 + 2")
    end
  end

  describe "show_module/2 integration" do
    @tag :integration
    test "shows module definition", %{maude_available: true} do
      {:ok, output} = Maude.show_module("NAT")
      assert output =~ "fmod NAT is"
      assert output =~ "endfm"
    end
  end

  describe "list_modules/1 integration" do
    @tag :integration
    test "lists all modules", %{maude_available: true} do
      assert :ok = Maude.load_module(@stages)
      assert {:ok, output} = Maude.list_modules()
      modules = ExMaude.Parser.parse_module_list(output)
      assert %{type: :fmod, name: "NAT"} in modules
      assert %{type: :mod, name: "STAGES"} in modules
    end
  end

  describe "search/4 integration" do
    @tag :integration
    test "zero-step search binds the initial state", %{maude_available: true} do
      assert {:ok, [%{solution: 1, state_num: 0, substitution: %{"N:Nat" => "0"}}]} =
               Maude.search("NAT", "0", "N:Nat", max_solutions: 1, max_depth: 1)
    end

    @tag :integration
    test "search uses only the selected pool and respects the depth bound", %{maude_path: path} do
      pool = :ex_maude_named_search_pool
      start_named_pool(pool, path)
      assert :ok = Maude.load_module(@stages, pool: pool)

      assert {:error, %Error{type: :module_not_found}} =
               Maude.search("STAGES", "start", "finish")

      assert {:ok, []} = Maude.search("STAGES", "start", "finish", pool: pool, max_depth: 1)

      assert {:ok, [%{solution: 1, state_num: 2, substitution: bindings}]} =
               Maude.search("STAGES", "start", "finish", pool: pool, max_depth: 2)

      assert bindings == %{}
    end

    @tag :integration
    test "keeps dynamically loaded modules isolated by pool",
         %{maude_available: true, maude_path: path} do
      pool_a = :ex_maude_module_pool_a
      pool_b = :ex_maude_module_pool_b
      start_named_pool(pool_a, path)
      start_named_pool(pool_b, path)

      source = "fmod NAMED-ONLY is sort Answer . op answer : -> Answer . endfm"
      assert :ok = Maude.load_module(source, pool: pool_a)
      assert {:ok, "answer"} = Maude.reduce("NAMED-ONLY", "answer", pool: pool_a)

      assert {:error, %Error{type: :module_not_found}} =
               Maude.reduce("NAMED-ONLY", "answer", pool: pool_b)
    end

    @tag :integration
    test "replays a named pool's modules after worker replacement",
         %{maude_available: true, maude_path: path} do
      pool = :ex_maude_replacement_pool
      start_named_pool(pool, path)

      source = "fmod REPLAYED is sort Answer . op answer : -> Answer . endfm"
      assert :ok = Maude.load_module(source, pool: pool)

      worker = Pool.checkout(pool: pool)
      Pool.checkin(worker, pool: pool)
      Process.exit(worker, :kill)

      assert_eventually(fn ->
        case Maude.reduce("REPLAYED", "answer", pool: pool) do
          {:ok, "answer"} -> true
          _ -> false
        end
      end)
    end
  end

  defp start_named_pool(pool, maude_path) do
    start_maude_pool!(name: pool, pool_size: 1, pool_max_overflow: 0, maude_path: maude_path)
  end

  defp assert_eventually(fun, attempts \\ 50)
  defp assert_eventually(fun, 0), do: assert(fun.())

  defp assert_eventually(fun, attempts) do
    if fun.() do
      :ok
    else
      Process.sleep(20)
      assert_eventually(fun, attempts - 1)
    end
  end
end
