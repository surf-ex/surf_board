defmodule Mix.Tasks.SurfBoard.Install.Chrome do
  @moduledoc """
  Installs Chrome for Testing into `.browsers/`, recording the binary
  path in `.browsers/PATHS`.

  Leaves any existing `LIGHTPANDA=` entry in PATHS untouched.

  ## Usage

      mix surf_board.install.chrome              # latest stable
      mix surf_board.install.chrome 147.0.7727   # specific version

  ## Requirements

  Requires `npx` (Node.js) for the download only.
  """
  use Mix.Task

  @shortdoc "Install Chrome for Testing"

  @impl true
  def run(args) do
    version = List.first(args) || "stable"
    SurfBoard.Installer.install_chrome(version)
  end
end
