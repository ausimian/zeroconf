defmodule Zeroconf.Contract.FakeSuite do
  @moduledoc """
  Shared deterministic public API contract suite executed against any
  `Zeroconf.Contract.Fixture` implementation.

  ## Usage

      defmodule MyBackend.ContractTest do
        use ExUnit.Case, async: true
        use Zeroconf.Contract.FakeSuite, fixture: MyBackend.Contract.FakeFixture
      end

  Optional `:only` / `:except` scenario filters accept any subset of:
  `[:publishing, :browsing, :resolution, :lifecycle, :options_and_validation]`.
  """

  @scenarios [
    publishing: Zeroconf.Contract.Scenarios.Publishing,
    browsing: Zeroconf.Contract.Scenarios.Browsing,
    resolution: Zeroconf.Contract.Scenarios.Resolution,
    lifecycle: Zeroconf.Contract.Scenarios.Lifecycle,
    options_and_validation: Zeroconf.Contract.Scenarios.OptionsAndValidation
  ]

  defmacro __using__(opts) do
    fixture = Keyword.fetch!(opts, :fixture)
    only = Keyword.get(opts, :only)
    except = Keyword.get(opts, :except, [])

    selected =
      @scenarios
      |> Enum.filter(fn {name, _mod} ->
        (is_nil(only) or name in only) and name not in except
      end)

    for {_name, scenario_mod} <- selected do
      quote do
        use unquote(scenario_mod), fixture: unquote(fixture)
      end
    end
  end
end
