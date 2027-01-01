defmodule Zeroconf.Backend do
  @moduledoc """
  Behaviour seam for platform mDNS / DNS-SD backends injected into Layer 2.
  """

  use Zeroconf.Boundary,
    top_level?: true,
    deps: [
      Zeroconf.Error,
      Zeroconf.Instance,
      Zeroconf.Service,
      Zeroconf.Record,
      Zeroconf.Codec,
      Zeroconf.Machine
    ],
    exports: []
end
