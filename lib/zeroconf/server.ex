defmodule Zeroconf.Server do
  @moduledoc """
  Layer 2 OTP `GenServer` coordinating resource ownership, process monitors,
  and backend routing.
  """

  use Zeroconf.Boundary,
    top_level?: true,
    deps: [
      Zeroconf.Error,
      Zeroconf.Instance,
      Zeroconf.Service,
      Zeroconf.Record,
      Zeroconf.Codec,
      Zeroconf.Machine,
      Zeroconf.Backend
    ],
    exports: :all
end
