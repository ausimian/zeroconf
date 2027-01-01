defmodule Zeroconf.Machine do
  @moduledoc """
  Layer 1 pure Sans-I/O protocol and ownership state machines (`Registry`).
  """

  use Zeroconf.Boundary,
    top_level?: true,
    deps: [Zeroconf.Error, Zeroconf.Instance, Zeroconf.Service, Zeroconf.Record, Zeroconf.Codec],
    exports: :all
end
