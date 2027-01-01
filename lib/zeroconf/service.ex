defmodule Zeroconf.Service do
  @moduledoc """
  Layer 0 resolved or registered DNS-SD service struct.

  Returned by `resolve_service/3` and `register_service/2`.
  """

  use Zeroconf.Boundary, top_level?: true, deps: [], exports: []

  @type txt_entry :: String.t() | {String.t(), binary()}
  @type txt :: [txt_entry()]

  @type t :: %__MODULE__{
          name: String.t(),
          type: String.t(),
          domain: String.t(),
          subtypes: [String.t()],
          host: String.t() | nil,
          port: :inet.port_number(),
          txt: txt(),
          addresses: Enumerable.t(),
          interface_index: non_neg_integer()
        }

  @enforce_keys [:name, :type]
  defstruct [
    :name,
    :type,
    domain: "local",
    subtypes: [],
    host: nil,
    port: 0,
    txt: [],
    addresses: [],
    interface_index: 0
  ]
end
