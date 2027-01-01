defmodule Zeroconf.Instance do
  @moduledoc """
  Layer 0 discovered DNS-SD service instance struct.

  Returned by service browsing before full SRV/TXT/address resolution.
  """

  use Zeroconf.Boundary, top_level?: true, deps: [], exports: []

  @type t :: %__MODULE__{
          name: String.t(),
          type: String.t(),
          domain: String.t(),
          interface_index: non_neg_integer()
        }

  @enforce_keys [:name, :type]
  defstruct [
    :name,
    :type,
    domain: "local",
    interface_index: 0
  ]
end
