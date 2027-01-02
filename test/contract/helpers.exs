defmodule Zeroconf.Contract.Helpers do
  @moduledoc """
  Shared helper utilities for deterministic and live Zeroconf contract suites.
  """

  import ExUnit.Assertions

  alias Zeroconf.Error
  alias Zeroconf.Machine.Registry

  @doc """
  Inspects the live `Zeroconf.Server` ownership registry, `handle_meta`,
  pending request tracking, and provisional handoff counts.
  """
  @spec registry_stats(pid()) :: %{
          handles: non_neg_integer(),
          backend_refs: non_neg_integer(),
          owners: non_neg_integer(),
          monitors: non_neg_integer(),
          handle_meta: non_neg_integer(),
          pending: non_neg_integer(),
          pending_monitors: non_neg_integer(),
          pending_order: non_neg_integer(),
          abandoned_pending: non_neg_integer(),
          provisional_handoffs: non_neg_integer(),
          provisional_monitors: non_neg_integer()
        }
  def registry_stats(zc) when is_pid(zc) do
    state = :sys.get_state(zc)
    registry = state.registry

    %{
      handles: map_size(registry.refs),
      backend_refs: map_size(registry.backend_refs),
      owners: map_size(registry.owners),
      monitors: map_size(registry.monitors),
      handle_meta: map_size(state.handle_meta),
      pending: map_size(state.pending),
      pending_monitors: map_size(state.pending_monitors),
      pending_order: length(state.pending_order),
      abandoned_pending: map_size(state.abandoned_pending),
      provisional_handoffs: map_size(state.provisional_handoffs),
      provisional_monitors: map_size(state.provisional_monitors)
    }
  end

  @doc """
  Returns `{:ok, backend_ref}` for a public handle `ref` tracked by `zc`.
  """
  @spec backend_ref_for(pid(), reference()) :: {:ok, term()} | :error
  def backend_ref_for(zc, ref) when is_pid(zc) and is_reference(ref) do
    %{registry: registry} = :sys.get_state(zc)

    case Registry.lookup_by_ref(registry, ref) do
      {:ok, %{backend_ref: backend_ref}} -> {:ok, backend_ref}
      :error -> :error
    end
  end

  @doc """
  Returns real BEAM process monitors held by `zc` via `Process.info(zc, :monitors)`.
  """
  @spec beam_monitors(pid()) :: [{:process, pid() | {atom(), node()}}]
  def beam_monitors(zc) when is_pid(zc) do
    case Process.info(zc, :monitors) do
      {:monitors, mons} -> Enum.sort(mons)
      nil -> []
    end
  end

  @doc """
  Returns the expected baseline BEAM monitor list for `zc` when idle.
  """
  @spec baseline_beam_monitors(module(), pid()) :: [{:process, pid()}]
  def baseline_beam_monitors(fixture, zc) when is_pid(zc) do
    zc
    |> fixture.baseline_monitor_pids()
    |> Enum.map(&{:process, &1})
    |> Enum.sort()
  end

  @doc """
  Asserts that `Zeroconf.Server`'s registry, real BEAM process monitors,
  `handle_meta`, pending tables, backend adapter handles, and fake daemon
  handles have all returned to zero/baseline within `timeout_ms`.
  """
  @spec assert_clean_state(module(), map(), pos_integer()) :: :ok
  def assert_clean_state(fixture, %{zc: zc} = ctx, timeout_ms \\ 1_000) do
    wait_until(
      fn ->
        reg = registry_stats(zc)
        res = fixture.resource_counts(ctx)
        actual_mons = beam_monitors(zc)
        expected_mons = baseline_beam_monitors(fixture, zc)

        registry_empty?(reg) and
          actual_mons == expected_mons and
          res.backend_handles == 0 and
          res.daemon_handles == 0 and
          Map.get(res, :pending_ops, 0) == 0
      end,
      timeout_ms,
      fn ->
        "expected clean registry, BEAM monitors, handle_meta, pending, and backend/daemon resources, got " <>
          "registry=#{inspect(registry_stats(zc))} " <>
          "beam_monitors=#{inspect(beam_monitors(zc))} " <>
          "expected_monitors=#{inspect(baseline_beam_monitors(fixture, zc))} " <>
          "resources=#{inspect(fixture.resource_counts(ctx))}"
      end
    )
  end

  @doc """
  Asserts that `Zeroconf.Server`'s live registry, real BEAM monitors, and
  backend handles match `expected` (with zero pending/abandoned/provisional
  entries; when `expected == 0`, asserts every tracking field is empty and
  real BEAM monitors match the backend baseline).
  """
  @spec assert_live_handle_count(module(), pid(), non_neg_integer(), pos_integer()) :: :ok
  def assert_live_handle_count(fixture, zc, expected, timeout_ms \\ 2_000)

  def assert_live_handle_count(fixture, zc, 0, timeout_ms) do
    wait_until(
      fn ->
        reg = registry_stats(zc)
        backend_count = fixture.live_handle_count(zc)
        actual_mons = beam_monitors(zc)
        expected_mons = baseline_beam_monitors(fixture, zc)

        registry_empty?(reg) and actual_mons == expected_mons and backend_count == 0
      end,
      timeout_ms,
      fn ->
        "expected 0 live handles and clean registry/monitors, got " <>
          "registry=#{inspect(registry_stats(zc))} " <>
          "beam_monitors=#{inspect(beam_monitors(zc))} " <>
          "expected_monitors=#{inspect(baseline_beam_monitors(fixture, zc))} " <>
          "backend_handles=#{fixture.live_handle_count(zc)}"
      end
    )
  end

  def assert_live_handle_count(fixture, zc, expected, timeout_ms) do
    wait_until(
      fn ->
        reg = registry_stats(zc)
        live_counts_match?(reg, expected, fixture.live_handle_count(zc))
      end,
      timeout_ms,
      fn ->
        "expected #{expected} live handle(s), got registry=#{inspect(registry_stats(zc))} " <>
          "backend_handles=#{fixture.live_handle_count(zc)}"
      end
    )
  end

  defp live_counts_match?(reg, expected, backend_count) do
    reg.handles == expected and
      reg.backend_refs == expected and
      reg.handle_meta <= expected and
      backend_count == expected and
      no_transient_entries?(reg)
  end

  defp no_transient_entries?(reg) do
    Enum.all?(
      [
        reg.pending,
        reg.pending_monitors,
        reg.pending_order,
        reg.abandoned_pending,
        reg.provisional_handoffs,
        reg.provisional_monitors
      ],
      &(&1 == 0)
    )
  end

  defp registry_empty?(reg) do
    Enum.all?(Map.values(reg), &(&1 == 0))
  end

  @doc """
  Polls `pred` until it returns truthy or fails after `timeout_ms`.
  """
  @spec wait_until((-> boolean()), pos_integer(), (-> String.t()) | nil) :: :ok
  def wait_until(pred, timeout_ms \\ 1_000, message_fun \\ nil) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_until(pred, deadline, message_fun)
  end

  defp do_wait_until(pred, deadline, message_fun) do
    cond do
      pred.() ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        msg =
          if is_function(message_fun, 0),
            do: message_fun.(),
            else: "condition not met in time"

        flunk(msg)

      true ->
        Process.sleep(10)
        do_wait_until(pred, deadline, message_fun)
    end
  end

  @doc """
  Polls `fun` until it returns `{:ok, value}` or fails after `timeout_ms`.
  """
  @spec eventually_value((-> {:ok, term()} | :retry), pos_integer()) :: term()
  def eventually_value(fun, timeout_ms \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_eventually_value(fun, deadline)
  end

  defp do_eventually_value(fun, deadline) do
    case fun.() do
      {:ok, value} ->
        value

      :retry ->
        retry_or_fail(fun, deadline)
    end
  end

  defp retry_or_fail(fun, deadline) do
    if System.monotonic_time(:millisecond) >= deadline do
      flunk("condition not met in time")
    else
      Process.sleep(50)
      do_eventually_value(fun, deadline)
    end
  end

  @doc """
  Waits for a `{^ref, event}` message for which `matcher.(event)` returns
  `{:match, value}`.
  """
  @spec await_event!(reference(), (term() -> {:match, term()} | :continue), pos_integer()) ::
          term()
  def await_event!(ref, matcher, timeout_ms \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_await_event!(ref, matcher, deadline)
  end

  defp do_await_event!(ref, matcher, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^ref, {:error, %Error{} = err}} ->
        handle_error_event(ref, err, matcher)

      {^ref, event} ->
        handle_matched_event(ref, event, matcher, deadline)
    after
      remaining ->
        flunk("timed out waiting for matching {#{inspect(ref)}, ...} event")
    end
  end

  defp handle_error_event(ref, err, matcher) do
    case matcher.({:error, err}) do
      {:match, value} -> value
      :continue -> flunk("unexpected error event on #{inspect(ref)}: #{inspect(err)}")
    end
  end

  defp handle_matched_event(ref, event, matcher, deadline) do
    case matcher.(event) do
      {:match, value} -> value
      :continue -> do_await_event!(ref, matcher, deadline)
    end
  end

  @doc """
  Collects `{^ref, event}` messages until `{^ref, :timeout}` arrives.
  """
  @spec collect_until_timeout!(reference(), pos_integer()) :: [term()]
  def collect_until_timeout!(ref, timeout_ms \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_collect_until_timeout!(ref, deadline, [])
  end

  defp do_collect_until_timeout!(ref, deadline, acc) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^ref, :timeout} ->
        Enum.reverse(acc)

      {^ref, {:error, %Error{} = err}} ->
        flunk("unexpected error event before :timeout on #{inspect(ref)}: #{inspect(err)}")

      {^ref, event} ->
        do_collect_until_timeout!(ref, deadline, [event | acc])
    after
      remaining ->
        flunk("timed out waiting for {#{inspect(ref)}, :timeout}")
    end
  end

  @doc """
  Asserts observed record TTL conforms to the backend's declared capability
  (`:integer` on Bonjour vs `:nil` on Avahi).
  """
  @spec assert_observed_ttl(non_neg_integer() | nil, map()) :: :ok
  def assert_observed_ttl(ttl, caps) do
    case Map.get(caps, :observed_record_ttl, :integer) do
      nil ->
        assert is_nil(ttl), "expected observed TTL nil, got #{inspect(ttl)}"

      :integer ->
        assert is_integer(ttl) and ttl >= 0,
               "expected observed non-negative integer TTL, got #{inspect(ttl)}"
    end

    :ok
  end

  @doc "Stops a `GenServer` or `Supervisor` safely if still alive."
  @spec stop_safely(pid() | nil) :: :ok
  def stop_safely(nil), do: :ok

  def stop_safely(pid) when is_pid(pid) do
    if Process.alive?(pid) do
      GenServer.stop(pid, :normal, 5_000)
    end

    :ok
  catch
    :exit, _reason -> :ok
  end

  @doc "Generates a unique lowercase hex token for live daemon test isolation."
  @spec unique_token(pos_integer()) :: String.t()
  def unique_token(bytes \\ 3) do
    bytes |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
  end

  @doc "Builds an RFC 6335 compliant unique DNS-SD service type (`<= 15` chars)."
  @spec unique_service_type(String.t()) :: String.t()
  def unique_service_type(token), do: "_zc#{token}._tcp"

  @doc "Returns `true` when `ip` is a valid IPv4 or IPv6 address tuple."
  @spec valid_ip?(term()) :: boolean()
  def valid_ip?({a, b, c, d})
      when a in 0..255 and b in 0..255 and c in 0..255 and d in 0..255,
      do: true

  def valid_ip?({a, b, c, d, e, f, g, h})
      when a in 0..65_535 and b in 0..65_535 and c in 0..65_535 and d in 0..65_535 and
             e in 0..65_535 and f in 0..65_535 and g in 0..65_535 and h in 0..65_535,
      do: true

  def valid_ip?(_other), do: false

  @doc "Compares a reverse-resolved hostname against an expected `.local` hostname."
  @spec matches_host?(String.t(), String.t()) :: boolean()
  def matches_host?(reversed, host_name) do
    rev = reversed |> String.trim_trailing(".") |> String.downcase()
    fqdn = host_name |> String.trim_trailing(".") |> String.downcase()
    bare = String.trim_trailing(fqdn, ".local")
    rev == fqdn or rev == bare
  end
end
