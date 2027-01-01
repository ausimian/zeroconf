defmodule Zeroconf.Codec do
  @moduledoc """
  Layer 1 pure codecs (`Txt`, `DnsName`, and `Rdata`).
  """

  use Zeroconf.Boundary,
    top_level?: true,
    deps: [Zeroconf.Error, Zeroconf.Instance, Zeroconf.Service, Zeroconf.Record],
    exports: :all
end
