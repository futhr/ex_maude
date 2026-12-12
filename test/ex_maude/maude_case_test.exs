defmodule ExMaude.MaudeCaseTest do
  @moduledoc false

  use ExMaude.MaudeCase

  test "unit tests run without a default Maude pool" do
    assert Process.whereis(:ex_maude_pool) == nil
  end

  @tag :integration
  test "integration tests get a working pool and the selected interpreter", context do
    assert context.maude_path == ExMaude.Binary.find()
    assert {:ok, "3"} = ExMaude.reduce("NAT", "1 + 2")
  end

  describe "create_temp_module/1" do
    test "creates a file with given content" do
      source = "fmod TEST-MODULE is sort Foo . endfm"
      path = create_temp_module(source)

      assert File.exists?(path)
      assert File.read!(path) == source
      assert String.ends_with?(path, ".maude")
    end

    test "creates unique files for each call" do
      path1 = create_temp_module("fmod A is endfm")
      path2 = create_temp_module("fmod B is endfm")

      assert path1 != path2
      assert File.exists?(path1)
      assert File.exists?(path2)
    end

    test "file is in temp directory" do
      path = create_temp_module("fmod C is endfm")
      tmp_dir = System.tmp_dir!()

      assert String.starts_with?(path, tmp_dir)
    end
  end
end
