defmodule ExMaude.PreloadsTest do
  @moduledoc false

  use ExUnit.Case, async: false

  import ExMaude.MaudeCase, only: [start_maude_pool!: 1]

  alias ExMaude.Preloads

  setup do
    configured = Application.get_env(:ex_maude, :preload_modules)

    Application.put_env(:ex_maude, :preload_modules, ["/configured.maude"])

    for pool <- [:pool_a, :pool_b] do
      start_maude_pool!(
        name: pool,
        pool_size: 1,
        pool_max_overflow: 0,
        maude_path: Path.expand("../support/fake_maude.sh", __DIR__),
        preload_modules: []
      )
    end

    on_exit(fn ->
      restore(:preload_modules, configured)
    end)
  end

  test "keeps remembered modules isolated by pool" do
    assert :ok = Preloads.remember(:pool_a, "/a.maude")
    assert :ok = Preloads.remember(:pool_b, "/b.maude")

    assert Preloads.for_pool(:pool_a) == ["/configured.maude", "/a.maude"]
    assert Preloads.for_pool(:pool_b) == ["/configured.maude", "/b.maude"]
    assert Preloads.runtime_for_pool(:pool_a) == ["/a.maude"]
    assert Preloads.runtime_for_pool(:pool_b) == ["/b.maude"]
  end

  test "deduplicates configured and remembered modules" do
    assert :ok = Preloads.remember(:pool_a, "/configured.maude")
    assert Preloads.for_pool(:pool_a) == ["/configured.maude"]
  end

  test "reloaded configured sources follow later runtime sources" do
    :ok = Preloads.remember(:pool_a, "/runtime.maude")
    :ok = Preloads.remember(:pool_a, "/configured.maude")
    assert Preloads.for_pool(:pool_a) == ["/runtime.maude", "/configured.maude"]
  end

  test "does not lose concurrent updates" do
    paths = Enum.map(1..50, &"/concurrent-#{&1}.maude")

    paths
    |> Task.async_stream(&Preloads.remember(:pool_a, &1),
      max_concurrency: 50,
      ordered: false,
      timeout: 30_000
    )
    |> Enum.each(fn {:ok, result} -> assert result == :ok end)

    remembered = Preloads.for_pool(:pool_a) -- ["/configured.maude"]
    assert MapSet.new(remembered) == MapSet.new(paths)
  end

  test "tracks loaded content without replaying its source path" do
    suffix = System.unique_integer([:positive])
    path = Path.join(System.tmp_dir!(), "preload_identity_#{suffix}.maude")
    File.write!(path, "fmod PRELOAD-IDENTITY is endfm")
    on_exit(fn -> File.rm(path) end)

    assert :ok = Preloads.mark_loaded(:pool_a, [path], ExMaude.Pool.checkout(pool: :pool_a))
    assert {:ok, identity} = Preloads.identity(path)
    assert identity in Preloads.loaded_for_pool(:pool_a)
    refute path in Preloads.runtime_for_pool(:pool_a)
  end

  @tag :tmp_dir
  test "only an unchanged file at the same path in the same pool skips loading", %{tmp_dir: dir} do
    path = Path.join(dir, "first.maude")
    other = Path.join(dir, "second.maude")
    source = "fmod FIRST is endfm"
    File.write!(path, source)
    File.write!(other, source)

    handler = make_ref()

    :ok =
      :telemetry.attach(
        handler,
        [:ex_maude, :server, :command_start],
        fn _, _, %{pid: worker}, recipient -> send(recipient, {:command, worker}) end,
        self()
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert :ok = ExMaude.ensure_file_loaded(path, pool: :pool_a)
    assert_received {:command, first}
    assert :ok = ExMaude.ensure_file_loaded(Path.relative_to_cwd(path), pool: :pool_a)
    refute_received {:command, _}

    assert :ok = ExMaude.ensure_file_loaded(other, pool: :pool_a)
    assert_received {:command, ^first}
    assert :ok = ExMaude.ensure_file_loaded(path, pool: :pool_b)
    assert_received {:command, second}
    refute first == second

    File.write!(path, "fmod OTHER is endfm")
    assert :ok = ExMaude.ensure_file_loaded(path, pool: :pool_a)
    assert_received {:command, ^first}
    assert :ok = ExMaude.ensure_file_loaded(other, pool: :pool_a)
    refute_received {:command, _}
  end

  @tag :tmp_dir
  test "loaded identities require every live worker and exclude replacements", %{tmp_dir: dir} do
    pool = :partial_identity_pool

    start_maude_pool!(
      name: pool,
      pool_size: 2,
      pool_max_overflow: 0,
      preload_modules: [],
      worker_module: ExMaude.Backend.Port,
      maude_path: Path.expand("../support/fake_maude.sh", __DIR__)
    )

    path = Path.join(dir, "module.maude")
    File.write!(path, "fmod IDENTITY is endfm")
    {:ok, identity} = Preloads.identity(path)
    first = ExMaude.Pool.checkout(pool: pool)
    second = ExMaude.Pool.checkout(pool: pool)

    refute Preloads.loaded?(:missing_pool, path)
    refute Preloads.loaded?(pool, path)
    assert :ok = Preloads.mark_loaded(pool, [path], first)
    refute Preloads.loaded?(pool, path)
    refute identity in Preloads.loaded_for_pool(pool)
    assert :ok = Preloads.mark_loaded(pool, [path], second)
    assert Preloads.loaded?(pool, path)
    assert identity in Preloads.loaded_for_pool(pool)

    File.write!(path, "fmod CHANGED is endfm")
    refute Preloads.loaded?(pool, path)
    :ok = Preloads.mark_loaded(pool, [path], first)
    refute Preloads.loaded?(pool, path)
    File.write!(path, "fmod IDENTITY is endfm")
    refute Preloads.loaded?(pool, path)

    GenServer.stop(first)
    replacement = ExMaude.Pool.checkout(pool: pool)
    refute replacement in [first, second]
    refute Preloads.loaded?(pool, path)
    refute identity in Preloads.loaded_for_pool(pool)
    assert :ok = Preloads.mark_loaded(pool, [path], replacement)
    assert Preloads.loaded?(pool, path)
    assert identity in Preloads.loaded_for_pool(pool)

    :ok = File.rm(path)
    refute Preloads.loaded?(pool, path)
  end

  test "identical source has distinct pool-owned files" do
    source = "fmod PRIVATE-SOURCE is endfm"
    assert {:ok, first} = Preloads.cache_source(:pool_a, source)
    assert {:ok, ^first} = Preloads.cache_source(:pool_a, source)
    assert {:ok, second} = Preloads.cache_source(:pool_b, source)
    refute Path.dirname(first) == Path.dirname(second)
    assert File.read!(first) == source
    assert File.read!(second) == source
    assert Bitwise.band(File.stat!(Path.dirname(first)).mode, 0o777) == 0o700
  end

  defp restore(key, nil), do: Application.delete_env(:ex_maude, key)
  defp restore(key, value), do: Application.put_env(:ex_maude, key, value)
end
