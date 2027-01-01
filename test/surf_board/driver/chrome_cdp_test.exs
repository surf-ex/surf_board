defmodule SurfBoard.Driver.ChromeCDPTest do
  use ExUnit.Case, async: true

  alias SurfBoard.Driver.ChromeCDP

  test "start_link's :args and :chrome_path reach the Chrome server" do
    opts = [args: ["--lang=fr"], chrome_path: "/opt/chrome"]

    {:ok, {_flags, children}} = ChromeCDP.Supervised.init({MyChrome, opts})

    assert %{start: {_mod, :start_link, [server_opts]}} =
             Enum.find(children, &(&1.id == SurfBoard.Driver.Chrome.Server))

    assert server_opts[:args] == ["--lang=fr"]
    assert server_opts[:chrome_path] == "/opt/chrome"
  end
end
