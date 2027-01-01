defmodule Zeroconf.Test do
  @moduledoc false

  use Zeroconf.Boundary,
    top_level?: true,
    deps: [
      Zeroconf,
      Zeroconf.Error,
      Zeroconf.Instance,
      Zeroconf.Service,
      Zeroconf.Record,
      Zeroconf.Codec,
      Zeroconf.Machine,
      Zeroconf.Backend,
      Zeroconf.Server
    ],
    exports: []
end
