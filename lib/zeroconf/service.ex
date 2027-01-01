defmodule Zeroconf.Service do
  @moduledoc """
  Layer 0 resolved or registered DNS-SD service struct.
  """

  use Zeroconf.Boundary, top_level?: true, deps: [], exports: []
end
