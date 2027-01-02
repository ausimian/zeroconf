defmodule Zeroconf.Service do
  @moduledoc """
  Layer 0 resolved or registered DNS-SD service struct.

  Returned by `resolve_service/3` and `register_service/2`.
  """

  use Zeroconf.Boundary, top_level?: true, deps: [], exports: []

  @type txt_entry :: String.t() | {String.t(), binary()}
  @type txt :: [txt_entry()]

  @typedoc """
  An element yielded by `addresses`: either a bare `:inet.ip_address()`
  (default, `scoped: false`) or `{ip, interface_index}` when resolved with
  `scoped: true`.
  """
  @type address :: :inet.ip_address() | {:inet.ip_address(), non_neg_integer()}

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
