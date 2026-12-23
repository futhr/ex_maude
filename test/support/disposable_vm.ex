defmodule ExMaude.DisposableVM do
  @moduledoc """
  Runs a support script in its own VM and returns the term it reports.

  A separate VM gives a scenario its own scheduler configuration and makes
  thread and process counts meaningful. The script prints one line of the form
  `MARKER <base64 term>`.
  """

  @support Path.expand(".", __DIR__)

  @doc """
  Runs `script` from `test/support` with `args` and decodes its report.

  ## Options

    * `:marker` - first word of the report line (default: `"PROBE"`)
    * `:erl` - emulator flags (default: `"+SDio 1"`)
    * `:env` - environment for the VM; its children inherit it
    * `:sname` - short node name, for scripts that need distribution
    * `:watchdog` - seconds after which the VM is killed (default: 45)
    * `:status` - exit status the VM is expected to end with (default: 0)
  """
  @spec run(String.t(), [String.t()], keyword()) :: {:ok, term()} | {:error, String.t()}
  def run(script, args, opts \\ []) do
    marker = Keyword.get(opts, :marker, "PROBE")
    paths = Enum.flat_map(:code.get_path(), &["-pa", to_string(&1)])
    name = if sname = opts[:sname], do: ["--sname", sname], else: []

    # The perl alarm is a watchdog outside the VM under test.
    command =
      Enum.concat([
        ["-e", "alarm shift; exec @ARGV or die", to_string(Keyword.get(opts, :watchdog, 45))],
        [System.find_executable("elixir")],
        name,
        ["--erl", Keyword.get(opts, :erl, "+SDio 1")],
        paths,
        [Path.join(@support, script)],
        args
      ])

    {output, status} =
      System.cmd(System.find_executable("perl"), command,
        stderr_to_stdout: true,
        env: Keyword.get(opts, :env, [])
      )

    with true <- status == Keyword.get(opts, :status, 0),
         [_, encoded] <- Regex.run(~r/^#{marker} (\S+)$/m, output) do
      {:ok, :erlang.binary_to_term(Base.decode64!(encoded))}
    else
      _ -> {:error, "exit status #{status}\n#{output}"}
    end
  end
end
