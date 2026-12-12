defmodule ExMaude.MaudeCase do
  @moduledoc """
  Starts the default pool for tests tagged `:integration`. Untagged tests
  can use the file helpers without starting an interpreter.

  Run `mix test --include integration` to exercise Maude. Integration tests
  receive the resolved `:maude_path` and fail if no executable is available.
  """

  use ExUnit.CaseTemplate

  using do
    quote do
      import ExMaude.MaudeCase
    end
  end

  setup context do
    if context[:integration] do
      path = ExMaude.Binary.find() || flunk("Integration tests require a Maude executable")
      start_maude_pool!(maude_path: path)
      {:ok, maude_available: true, maude_path: path}
    else
      :ok
    end
  end

  @doc "Starts a supervised pool and waits for its initial workers during teardown."
  @spec start_maude_pool!(keyword()) :: pid()
  def start_maude_pool!(opts) do
    pool = start_supervised!(ExMaude.Pool.child_spec(opts))
    workers = GenServer.call(pool, :get_all_workers)

    # Poolboy signals its worker supervisor and exits before Port cleanup finishes.
    on_exit(fn ->
      for {_, pid, _, _} when is_pid(pid) <- workers do
        ref = Process.monitor(pid)
        assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000
      end
    end)

    pool
  end

  @doc """
  Creates a temporary Maude module file for testing.

  Returns the path to the temporary file. The file is automatically
  deleted when the test process exits.

  ## Examples

      path = create_temp_module("fmod TEST is sort Foo . endfm")
      :ok = ExMaude.load_file(path)
  """
  @spec create_temp_module(String.t()) :: Path.t()
  def create_temp_module(source) do
    tmp_dir = System.tmp_dir!()
    filename = "ex_maude_test_#{:erlang.unique_integer([:positive])}.maude"
    path = Path.join(tmp_dir, filename)

    File.write!(path, source)

    # Register cleanup on test exit
    ExUnit.Callbacks.on_exit(fn -> File.rm(path) end)

    path
  end
end
