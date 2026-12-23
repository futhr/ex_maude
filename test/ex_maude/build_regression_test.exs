defmodule ExMaude.BuildRegressionTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir
  @project_file Path.expand("../../mix.exs", __DIR__)
  @makefile Path.expand("../../c_src/Makefile", __DIR__)
  @check_file Path.expand("../../.check.exs", __DIR__)
  @guard_sources ~w(maude_guard.c maude_child.h)
  @no_c_toolchain is_nil(System.find_executable("cc")) or is_nil(System.find_executable("make"))

  test "installation examples use the current package version" do
    version = Mix.Project.config()[:version]
    root = Path.dirname(@project_file)
    notebooks = Path.wildcard(Path.join(root, "notebooks/*.livemd"))

    for file <- [Path.join(root, "README.md") | notebooks] do
      assert File.read!(file) =~ ~s({:ex_maude, "~> #{version}"}),
             "Update the ExMaude requirement in #{Path.relative_to_cwd(file)}"
    end
  end

  # A copy of c_src with the real guard and an empty bridge.
  defp copy_sources(dir) do
    source_dir = Path.join(dir, "c_src")
    File.mkdir!(source_dir)
    File.cp!(@makefile, Path.join(source_dir, "Makefile"))

    for file <- @guard_sources do
      File.cp!(Path.join(Path.dirname(@makefile), file), Path.join(source_dir, file))
    end

    File.write!(Path.join(source_dir, "maude_bridge.c"), "int main(void) { return 0; }\n")
    source_dir
  end

  test "a clean checkout retains the C-Node gate before the bridge is built", %{tmp_dir: dir} do
    File.mkdir!(Path.join(dir, "c_src"))

    script =
      "{config, _} = Code.eval_file(System.fetch_env!(\"CHECK_CONFIG\")); " <>
        "tools = Keyword.fetch!(config, :tools); " <>
        "IO.inspect(tools |> Keyword.fetch!(:test_cnode) |> Keyword.fetch!(:enabled))"

    {output, status} =
      System.cmd(System.find_executable("elixir"), ["-e", script],
        cd: dir,
        stderr_to_stdout: true,
        env: [{"CHECK_CONFIG", @check_file}]
      )

    assert status == 0, output
    assert String.trim(output) == "true"
  end

  test "a clean checkout can disable C or skip a missing compiler", %{tmp_dir: dir} do
    File.mkdir!(Path.join(dir, "c_src"))

    script =
      "Mix.start(); Code.compile_file(System.fetch_env!(\"PROJECT_FILE\")); " <>
        "IO.puts(:elixir_make in ExMaude.MixProject.project()[:compilers])"

    for {mode, compiler, expected} <- [
          {"0", "cc", "false"},
          {nil, "/nonexistent/ex_maude_cc", "false"},
          {"1", "/nonexistent/ex_maude_cc", "true"}
        ] do
      {output, status} =
        System.cmd(System.find_executable("elixir"), ["-e", script],
          cd: dir,
          stderr_to_stdout: true,
          env: [{"PROJECT_FILE", @project_file}, {"CC", compiler}, {"EX_MAUDE_BUILD_CNODE", mode}]
        )

      assert status == 0, output
      assert String.trim(output) == expected
    end
  end

  @tag skip: @no_c_toolchain
  test "the guard builds and runs without erl_interface", %{tmp_dir: dir} do
    source_dir = copy_sources(dir)

    # An Erlang that has no erl_interface, ahead of the real one.
    bin = Path.join(dir, "bin")
    File.mkdir!(bin)
    File.write!(Path.join(bin, "erl"), "#!/bin/sh\nexit 1\n")
    File.chmod!(Path.join(bin, "erl"), 0o755)

    {output, status} =
      System.cmd("make", [],
        cd: source_dir,
        stderr_to_stdout: true,
        env: [{"CC", "cc"}, {"PATH", bin <> ":" <> System.fetch_env!("PATH")}]
      )

    assert status == 0, output
    assert output =~ "erl_interface library not found"
    refute File.exists?(Path.join(dir, "priv/maude_bridge"))

    guard = Path.join(dir, "priv/maude_guard")
    assert {:ok, ^guard} = ExMaude.Guard.launcher(guard: :required, guard_path: guard)
  end

  @tag skip: @no_c_toolchain
  test "Makefile changes invalidate an otherwise current C build", %{tmp_dir: dir} do
    source_dir = copy_sources(dir)

    {output, status} =
      System.cmd("make", [], cd: source_dir, stderr_to_stdout: true, env: [{"CC", "cc"}])

    assert status == 0, output
    assert File.regular?(Path.join(dir, "priv/maude_guard"))

    # Without erl_interface only the guard is built.
    bridge? = File.regular?(Path.join(dir, "priv/maude_bridge"))
    assert bridge? or output =~ "erl_interface library not found"

    targets = ["../priv/maude_guard"] ++ if(bridge?, do: ["../priv/maude_bridge"], else: [])
    built = [Path.join(dir, "priv/maude_guard")] ++ Path.wildcard(Path.join(source_dir, "*.o"))
    query = &System.cmd("make", ["-q", &1], cd: source_dir, stderr_to_stdout: true)

    for target <- targets, do: assert({_, 0} = query.(target))

    newest = Enum.max(for file <- built, do: File.stat!(file, time: :posix).mtime)
    File.touch!(Path.join(source_dir, "Makefile"), newest + 2)

    for target <- targets, do: assert({_, 1} = query.(target))
  end
end
