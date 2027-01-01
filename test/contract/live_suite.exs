defmodule Zeroconf.Contract.LiveSuite do
  @moduledoc """
  Shared live-daemon integration contract suite executed against any
  `Zeroconf.Contract.LiveFixture` implementation (real `avahi-daemon` on Linux
  or real `mDNSResponder` on macOS).

  ## Usage

      defmodule MyBackend.LiveContractTest do
        use ExUnit.Case, async: false
        @moduletag :avahi
        use Zeroconf.Contract.LiveSuite, fixture: MyBackend.Contract.LiveFixture
      end
  """

  defmacro __using__(opts) do
    fixture = Keyword.fetch!(opts, :fixture)

    quote do
      use Zeroconf.Contract.Scenarios.LiveIntegration, fixture: unquote(fixture)
    end
  end
end
