defmodule Mix.Tasks.SurfBoard.Install do
  @moduledoc """
  Installs Chrome for Testing, Firefox and Lightpanda — everything the
  browser drivers need, into one project-local `.browsers/` dir.

  Uses `npx @puppeteer/browsers install` to download Chrome and Firefox,
  and the `lightpanda` package to download Lightpanda. Writes the
  resolved binary paths to `.browsers/PATHS` so
  `SurfBoard.Launcher.BrowserPaths` can find them.

  ## Usage

      mix surf_board.install              # all browsers, latest stable Chrome
      mix surf_board.install 147.0.7727   # all browsers, specific Chrome version

  To install just one browser, use the scoped subtasks:

      mix surf_board.install.chrome       # Chrome for Testing only
      mix surf_board.install.lightpanda   # Lightpanda only
      mix surf_board.install.firefox      # Firefox only

  The Lightpanda release is baked into the `lightpanda` dependency; bump
  the dep to upgrade it.

  ## Requirements

  Requires `npx` (Node.js) to download Chrome and Firefox; nothing needs
  Node at runtime. Downloads are cached — subsequent runs are fast.
  """
  use Mix.Task

  @shortdoc "Install Chrome for Testing, Firefox and Lightpanda"

  @impl true
  def run(args) do
    version = List.first(args) || "stable"
    SurfBoard.Installer.install_all(version)
  end
end
