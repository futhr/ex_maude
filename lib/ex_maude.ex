defmodule ExMaude do
  @moduledoc """
  Reduce terms, apply rewrite rules and search Maude models from Elixir.

  For the bundled rule models, see `ExMaude.IoT` and `ExMaude.AI`.
  For a search that records bounds, termination and evidence, see
  `ExMaude.Verification.SearchRun`.

  ## Quick Start

  Add `ExMaude.Pool.child_spec/1` to your application's supervision tree.
  In a fresh IEx session you can start a temporary pool yourself.

      {:ok, supervisor} =
        Supervisor.start_link([ExMaude.Pool.child_spec(pool_size: 2)], strategy: :one_for_one)

      {:ok, "6"} = ExMaude.reduce("NAT", "1 + 2 + 3")
      {:ok, [%{substitution: %{"N:Nat" => "0"}}]} = ExMaude.search("NAT", "0", "N:Nat")

      Supervisor.stop(supervisor)

  ## Configuration

      config :ex_maude,
        backend: :port,                # :port | :cnode | :nif
        maude_path: nil,               # config/env/installed binary/PATH
        pool_size: 4,                  # Worker processes
        pool_max_overflow: 2,          # Extra workers under load
        timeout: 5_000,                # Default command timeout
        guard: true,                   # See ExMaude.Guard
        max_response_bytes: 16_777_216,
        use_pty: false,                # PTY wrapper opt-in (Port backend only)
        preload_modules: [],           # Modules loaded when workers start
        telemetry_include_commands: false

  ## Command deadlines

  `:timeout` starts when the command is submitted to a worker. To include
  pool checkout, pass `deadline_ms: System.monotonic_time(:millisecond) + 5_000`.
  A timeout with `details: %{dispatched: false}` means the command was never
  sent. Other timeouts can leave the outcome unknown. Cleanup can extend the
  time it takes for a call to return.

  ## Backends

  Each pool worker maintains a persistent session with a separate Maude
  process. Select the backend before starting the pool.

  | Backend | Transport | Notes |
  |---------|-----------|-------|
  | `:port` | Erlang Port over pipes | Default, no NIF required |
  | `:cnode` | Erlang distribution to a C bridge | Needs epmd and the compiled bridge |
  | `:nif` | Rustler NIF driving subprocess pipes | A native crash can terminate the VM |

  """

  @doc """
  Reduces a term in the given module to its normal form.

  ## Examples

      ExMaude.reduce("NAT", "1 + 2")
      #=> {:ok, "3"}

      ExMaude.reduce("STRING", ~s("hello" + " " + "world"))
      #=> {:ok, ~s("hello world")}

  ## Options

    * `:timeout` - Maximum time in milliseconds (default: 5000)
  """
  @spec reduce(String.t(), String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  defdelegate reduce(module, term, opts \\ []), to: ExMaude.Maude

  @doc """
  Rewrites a term using the rules in the given module.

  Rewrite rules can be nondeterministic. Set `:max_rewrites` to bound the
  number of rule applications and `:timeout` to limit command time.

  ## Examples

      :ok = ExMaude.load_module("mod STEP is sort S . ops a b : -> S . rl a => b . endm")
      {:ok, "b"} = ExMaude.rewrite("STEP", "a", max_rewrites: 1)
  """
  @spec rewrite(String.t(), String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  defdelegate rewrite(module, term, opts \\ []), to: ExMaude.Maude

  @doc """
  Searches for states reachable from an initial term.

  By default, the initial state can match the pattern without a rewrite.
  The result lists matching states within the search bounds. An empty list
  alone does not establish that the target is unreachable.

  ## Examples

      ExMaude.search("NAT", "0", "N:Nat")
      #=> {:ok, [%{solution: 1, state_num: 0, substitution: %{"N:Nat" => "0"}}]}

  ## Options

    * `:max_depth` - Maximum search depth (default: 100)
    * `:max_solutions` - Maximum solutions to find (default: 1)
    * `:arrow` - Search arrow: `=>1` (one step), `=>+` (one or more),
      `=>*` (zero or more), `=>!` (terminal states only) (default: `=>*`)
    * `:condition` - Additional search condition (`such that ...`)
    * `:timeout` - Maximum time in milliseconds (default: 30000)
  """
  @spec search(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, list(map())} | {:error, term()}
  defdelegate search(module, initial, pattern, opts \\ []), to: ExMaude.Maude

  @doc """
  Loads a Maude file into all pool workers.

  ## Examples

      ExMaude.load_file("/path/to/my-module.maude")
      #=> :ok

  Pass `pool: name` to load into a caller-owned named pool.
  """
  @spec load_file(Path.t(), keyword()) :: :ok | {:error, ExMaude.Error.t()}
  defdelegate load_file(path, opts \\ []), to: ExMaude.Maude

  @doc """
  Ensures every current worker has loaded the current contents of a file.

  Prefer this over `load_file/2` on any path that can run concurrently.
  See `ExMaude.Maude.ensure_file_loaded/2`.
  """
  @spec ensure_file_loaded(Path.t(), keyword()) :: :ok | {:error, ExMaude.Error.t()}
  defdelegate ensure_file_loaded(path, opts \\ []), to: ExMaude.Maude

  @doc """
  Loads a Maude module from a string.

  ## Examples

      ExMaude.load_module("fmod MY-MOD is sort Foo . endfm")
      #=> :ok

  Pass `pool: name` to load into a caller-owned named pool.
  """
  @spec load_module(String.t(), keyword()) :: :ok | {:error, ExMaude.Error.t()}
  defdelegate load_module(source, opts \\ []), to: ExMaude.Maude

  @doc """
  Executes a raw Maude command and returns the output.

  Use this for commands not covered by the high-level API.

  ## Examples

      ExMaude.execute("show module NAT .")
      #=> {:ok, "fmod NAT is ..."}
  """
  @spec execute(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  defdelegate execute(command, opts \\ []), to: ExMaude.Maude

  @doc """
  Returns the Maude interpreter version.

  Runs `maude --version` on the resolved binary; works without a started
  pool.

  ## Examples

      ExMaude.version()
      #=> {:ok, "3.5.1"}
  """
  @spec version() :: {:ok, String.t()} | {:error, term()}
  defdelegate version(), to: ExMaude.Maude

  @doc """
  Parses a term in the given module without reducing it.

  Useful for checking syntax and seeing how Maude disambiguates a term.

  ## Examples

      ExMaude.parse("NAT", "1 + 2 + 3")
      #=> {:ok, "NzNat: 1 + 2 + 3"}

  ## Options

    * `:timeout` - Maximum time in milliseconds (default: 5000)
  """
  @spec parse(String.t(), String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  defdelegate parse(module, term, opts \\ []), to: ExMaude.Maude

  @doc """
  Shows the definition of a loaded module.

  ## Examples

      ExMaude.show_module("NAT")
      #=> {:ok, "fmod NAT is ..."}
  """
  @spec show_module(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  defdelegate show_module(module, opts \\ []), to: ExMaude.Maude

  @doc """
  Lists all loaded modules.

  ## Examples

      {:ok, modules} = ExMaude.list_modules()
  """
  @spec list_modules(keyword()) :: {:ok, String.t()} | {:error, term()}
  defdelegate list_modules(opts \\ []), to: ExMaude.Maude

  @doc """
  Returns the path to the bundled IoT rules Maude module.
  """
  @spec iot_rules_path() :: Path.t()
  def iot_rules_path do
    :ex_maude
    |> :code.priv_dir()
    |> Path.join("maude/iot-rules.maude")
  end

  @doc """
  Returns the path to the bundled AI rules Maude module.

  The AI rule model covers tool-invocation arguments, capability grants,
  sovereignty constraints, authority levels, and approval gates.
  """
  @spec ai_rules_path() :: Path.t()
  def ai_rules_path do
    :ex_maude
    |> :code.priv_dir()
    |> Path.join("maude/ai-rules.maude")
  end
end
