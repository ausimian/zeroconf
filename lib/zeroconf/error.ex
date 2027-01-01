defmodule Zeroconf.Error do
  @moduledoc """
  Layer 0 structured error type for Zeroconf operations.
  """

  use Zeroconf.Boundary, top_level?: true, deps: [], exports: []
end
