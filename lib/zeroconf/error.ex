defmodule Zeroconf.Error do
  @moduledoc """
  Layer 0 structured error type for Zeroconf operations.

  Layers 1 and 2 construct `%Zeroconf.Error{}` using only structured fields
  (`:reason` and `:detail`); human-readable formatting happens lazily in
  `Exception.message/1`.

  ## Common reasons

  | Reason | Meaning |
  | --- | --- |
  | `:invalid_option` | Unknown, duplicate, or out-of-range option or argument (including oversized record RDATA with detail `{:rdata, :too_long}`; validated before opening backend resources). |
  | `:invalid_txt` | Malformed RFC 6763 TXT record entry list (e.g. key containing `=` or entry > 255 bytes). |
  | `:invalid_dns_name` | Invalid DNS label or name. |
  | `:invalid_rdata` | Malformed DNS record RDATA or IP address (for example an invalid IP passed to `Zeroconf.resolve_address/3` or `Zeroconf.register_alias/4`). |
  | `:invalid_state` | Operation is not valid in the current backend or protocol state. |
  | `:collision` | Name or record conflict (for example a late post-establishment collision on a service registered with `auto_rename: false`). |
  | `:not_found` | Requested resource or lookup target was not found. |
  | `:unsupported` | Operation or OS platform is not supported by the backend. |
  | `:timeout` | Operation deadline expired before completion. |
  | `:backend_not_loaded` | Auto-detected or requested backend module is not loaded on the code path. |
  | `:daemon_error` | Error reported by the underlying platform mDNS daemon. |
  | `:disconnected` | Connection to `Zeroconf.Server` or the underlying mDNS daemon was lost. |

  ## How errors surface

  - **Continuous discovery streams** (`Zeroconf.browse_services/3`,
    `Zeroconf.browse_service_types/2`, `Zeroconf.browse_domains/2`,
    `Zeroconf.watch_record/4`) raise `%Zeroconf.Error{}` on invalid options,
    non-timeout startup failures, runtime error events, and server disconnects.
  - **Continuous discovery with `into: pid`** returns
    `{:error, %Zeroconf.Error{}}` on startup failures (including invalid
    options, setup timeout, and server exit) and delivers runtime errors as
    `{ref, {:error, %Zeroconf.Error{}}}`.
  - **Bounded resolutions** (`Zeroconf.resolve_host/3`,
    `Zeroconf.query_record/4`) raise `:invalid_option` eagerly on bad input
    and if the backend returns `:invalid_option` during startup; other startup
    failures and all subsequent runtime errors, timeouts, and server exits halt
    silently with empty or partial results.
  - **Direct calls** (`Zeroconf.register_service/2`,
    `Zeroconf.register_alias/4`, `Zeroconf.register_record/3`,
    `Zeroconf.update_service_txt/3`, `Zeroconf.update_record/4`,
    `Zeroconf.resolve_service/3`, `Zeroconf.resolve_address/3`,
    `Zeroconf.reconfirm_record/2`) return `{:error, %Zeroconf.Error{}}` (with
    `:collision` and `:not_found` also returned as bare atoms where documented).
  """

  use Zeroconf.Boundary, top_level?: true, deps: [], exports: []

  @type reason ::
          :collision
          | :not_found
          | :unsupported
          | :timeout
          | :backend_not_loaded
          | :invalid_txt
          | :invalid_dns_name
          | :invalid_rdata
          | :invalid_option
          | :invalid_state
          | :daemon_error
          | :disconnected
          | atom()

  @type t :: %__MODULE__{
          reason: reason(),
          detail: term()
        }

  defexception [:reason, :detail]

  @doc """
  Builds a `%Zeroconf.Error{}` with the given `reason` and optional `detail`.
  """
  @spec new(atom(), term()) :: t()
  def new(reason, detail \\ nil) when is_atom(reason) do
    %__MODULE__{reason: reason, detail: detail}
  end

  @impl true
  def message(%__MODULE__{reason: reason, detail: nil}) do
    format_reason(reason)
  end

  def message(%__MODULE__{reason: reason, detail: detail}) when is_binary(detail) do
    "#{format_reason(reason)}: #{detail}"
  end

  def message(%__MODULE__{reason: reason, detail: detail}) do
    "#{format_reason(reason)}: #{inspect(detail)}"
  end

  defp format_reason(:collision), do: "name or record collision"
  defp format_reason(:not_found), do: "resource not found"
  defp format_reason(:unsupported), do: "operation not supported by backend"
  defp format_reason(:timeout), do: "operation timed out"
  defp format_reason(:backend_not_loaded), do: "zeroconf backend is not loaded"
  defp format_reason(:invalid_txt), do: "invalid DNS-SD TXT record"
  defp format_reason(:invalid_dns_name), do: "invalid DNS name"
  defp format_reason(:invalid_rdata), do: "invalid DNS record rdata"
  defp format_reason(:invalid_option), do: "invalid option"
  defp format_reason(:invalid_state), do: "operation not valid in current state"
  defp format_reason(:daemon_error), do: "mDNS daemon error"
  defp format_reason(:disconnected), do: "mDNS daemon disconnected"
  defp format_reason(reason), do: Atom.to_string(reason)
end
