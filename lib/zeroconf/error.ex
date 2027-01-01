defmodule Zeroconf.Error do
  @moduledoc """
  Layer 0 structured error type for Zeroconf operations.

  Layers 1 and 2 construct `%Zeroconf.Error{}` using only structured fields
  (`:reason` and `:detail`); human-readable formatting happens lazily in
  `Exception.message/1`.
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
