defmodule ExMaude.NIFCase do
  @moduledoc """
  Skips NIF integration tests at compile time when the library is unavailable.
  Build it locally with `EX_MAUDE_BUILD=1 mix compile --force`.
  """

  use ExUnit.CaseTemplate

  using do
    quote do
      import ExMaude.NIFCase

      unless ExMaude.NIFCase.nif_available?() do
        @moduletag skip: "NIF not built — set EX_MAUDE_BUILD=1 and recompile"
      end
    end
  end

  @doc "Whether the NIF function table was populated at load time."
  @spec nif_available?() :: boolean()
  def nif_available? do
    ExMaude.Backend.NIF.Native.nif_loaded()
  rescue
    _ -> false
  catch
    _, _ -> false
  end
end
