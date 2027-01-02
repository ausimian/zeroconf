unless Code.ensure_loaded?(Zeroconf.Contract.Loaded) do
  contract_dir = __DIR__

  files = [
    "fixture.exs",
    "helpers.exs",
    "scenarios/publishing.exs",
    "scenarios/browsing.exs",
    "scenarios/resolution.exs",
    "scenarios/lifecycle.exs",
    "scenarios/options_and_validation.exs",
    "scenarios/live_integration.exs",
    "fake_suite.exs",
    "live_suite.exs"
  ]

  Enum.each(files, fn rel ->
    Code.require_file(Path.join(contract_dir, rel))
  end)

  defmodule Zeroconf.Contract.Loaded do
    @moduledoc false
  end
end
