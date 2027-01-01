defmodule Zeroconf.Instance do
  @moduledoc """
  Layer 0 discovered DNS-SD service instance struct.
  """

  use Zeroconf.Boundary, top_level?: true, deps: [], exports: []
end
