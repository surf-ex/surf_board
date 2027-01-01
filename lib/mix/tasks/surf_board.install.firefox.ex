defmodule Mix.Tasks.SurfBoard.Install.Firefox do
  @moduledoc """
  Installs Firefox into `.browsers/`, recording the binary path in
  `.browsers/PATHS`. Leaves the other browsers' entries untouched.

  ## Usage

      mix surf_board.install.firefox                  # latest stable
      mix surf_board.install.firefox stable_162.0.2   # specific version

  ## Requirements

  Requires `npx` (Node.js) for the download only.
  """
  use Mix.Task

  @shortdoc "Install Firefox"

  @impl true
  def run(args) do
    SurfBoard.Installer.install_firefox(List.first(args) || "stable")
  end
end
