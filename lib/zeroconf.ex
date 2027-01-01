defmodule Zeroconf do
  @moduledoc """
  Core Elixir/OTP mDNS / DNS-SD library defining the public API, data structs,
  pure RFC 6763 TXT and DNS label codecs, `Zeroconf.Backend` behaviour, and
  process-linked ownership supervision.
  """

  use Zeroconf.Boundary,
    deps: [
      Zeroconf.Error,
      Zeroconf.Instance,
      Zeroconf.Service,
      Zeroconf.Record,
      Zeroconf.Codec,
      Zeroconf.Machine,
      Zeroconf.Backend,
      Zeroconf.Server
    ],
    exports: :all
end
