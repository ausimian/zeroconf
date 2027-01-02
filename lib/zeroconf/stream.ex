defmodule Zeroconf.Stream do
  @moduledoc """
  Layer 3 `Stream.resource/3` wrappers for host address resolution, service
  resolution, and raw DNS record querying.

  All streams are lazy: the underlying `Zeroconf.Server` watch starts when
  enumeration begins and is cancelled in `after_fun` as soon as enumeration
  halts or `timeout` expires. Results are deduplicated as they arrive, and a
  timeout with no results yields an empty stream (`[]`) without raising.

  ## Deadline and timeout semantics

    * **Positive `:timeout` (milliseconds)** — computes a monotonic deadline
      when enumeration starts and enforces it in both the watch-owning relay
      process and the enumerator. Once the deadline is reached, the relay exits
      immediately so `Zeroconf.Server` cancels the underlying backend watch
      even while the consumer is busy or the stream is suspended, and the
      enumerator halts before consuming another event. Any buffered events that
      arrived before the deadline but remain unconsumed once the deadline
      expires are discarded and flushed during cleanup.
    * **Zero timeout (`timeout: 0`)** — treated as an immediately expired
      deadline. Options are still validated up front, and enumerating the
      stream halts immediately with `[]` without starting a backend watch.
    * **Infinite timeout (`timeout: :infinity`)** — never expires by clock;
      stays open until the backend signals `:done` or `{:error, _}`, the server
      exits, or the consumer halts early (for example via `Enum.take/2`).

  Invalid caller options (such as negative timeouts, unknown address families,
  or malformed option lists) raise `%Zeroconf.Error{reason: :invalid_option}`
  up front rather than masking programming errors as empty timeouts.
  """

  alias Zeroconf.{Error, Instance, Record, Server, Service}

  @default_timeout 5_000
  @max_u16 65_535
  @max_timeout 0xFFFF_FFFF

  @doc """
  Resolves SRV + TXT metadata for `instance` and attaches a lazy `addresses`
  stream of `:inet.ip_address()` tuples to the returned `%Zeroconf.Service{}`.

  ## Options

    * `:timeout` — deadline in milliseconds (or `:infinity`), default `5_000`.
    * `:family` — `:any` (default), `:inet`, or `:inet6`.
  """
  @spec resolve_service(GenServer.server(), Instance.t(), keyword()) ::
          {:ok, Service.t()} | {:error, Error.t()}
  def resolve_service(server, %Instance{} = instance, opts \\ []) do
    if Keyword.keyword?(opts) do
      timeout = Keyword.get(opts, :timeout, @default_timeout)
      family = Keyword.get(opts, :family, :any)

      case Server.resolve_service_meta(server, instance, opts) do
        {:ok, %Service{host: host, interface_index: interface_index} = service}
        when is_binary(host) and byte_size(host) > 0 ->
          addresses =
            resolve_host(server, host,
              timeout: timeout,
              family: family,
              interface_index: interface_index
            )

          {:ok, %{service | addresses: addresses}}

        {:ok, %Service{} = service} ->
          {:ok, %{service | addresses: []}}

        {:error, _reason} = error ->
          error
      end
    else
      {:error, Error.new(:invalid_option, {:opts, opts})}
    end
  end

  @doc """
  Returns a lazy stream of deduplicated `:inet.ip_address()` tuples resolved
  for `hostname`.

  ## Options

    * `:timeout` — deadline in milliseconds (or `:infinity`), default `5_000`.
      `0` halts immediately with `[]` without starting a watch; positive values
      enforce a hard monotonic deadline across both watch ownership and event
      consumption (discarding unconsumed buffered events once expired);
      `:infinity` disables clock expiry.
    * `:family` — `:any` (default), `:inet`, or `:inet6`.
    * `:interface_index` — network interface index (`0` for all interfaces),
      default `0`.
  """
  @spec resolve_host(GenServer.server(), String.t(), keyword()) :: Enumerable.t()
  def resolve_host(server, hostname, opts \\ []) do
    validate_non_empty_binary!(hostname, :hostname)
    validate_keyword_list!(opts)

    timeout = Keyword.get(opts, :timeout, @default_timeout)
    family = Keyword.get(opts, :family, :any)
    interface_index = Keyword.get(opts, :interface_index, 0)

    validate_timeout!(timeout)
    validate_family!(family)
    validate_non_neg_integer!(interface_index, :interface_index)

    Stream.resource(
      fn ->
        start_watch(server, timeout, fn target, owner, server_deadline, call_token ->
          Server.watch_host_until(
            target,
            hostname,
            [
              family: family,
              interface_index: interface_index,
              owner: owner
            ],
            server_deadline,
            call_token
          )
        end)
      end,
      fn state -> next_address(state, family) end,
      &cleanup_watch/1
    )
  end

  @doc """
  Returns a lazy stream of deduplicated `%Zeroconf.Record{}` structs matching
  `name` and `rr_type`.

  ## Options

    * `:timeout` — deadline in milliseconds (or `:infinity`), default `5_000`.
      `0` halts immediately with `[]` without starting a watch; positive values
      enforce a hard monotonic deadline across both watch ownership and event
      consumption (discarding unconsumed buffered events once expired);
      `:infinity` disables clock expiry.
    * `:class` — DNS record class, default `:in`.
    * `:interface_index` — network interface index (`0` for all interfaces),
      default `0`.
  """
  @spec query_record(GenServer.server(), String.t(), Record.rr_type(), keyword()) ::
          Enumerable.t()
  def query_record(server, name, rr_type, opts \\ []) do
    validate_non_empty_binary!(name, :name)
    validate_rr_type!(rr_type)
    validate_keyword_list!(opts)

    timeout = Keyword.get(opts, :timeout, @default_timeout)
    rr_class = Keyword.get(opts, :class, :in)
    interface_index = Keyword.get(opts, :interface_index, 0)

    validate_timeout!(timeout)
    validate_rr_class!(rr_class)
    validate_non_neg_integer!(interface_index, :interface_index)

    Stream.resource(
      fn ->
        start_watch(server, timeout, fn target, owner, server_deadline, call_token ->
          Server.watch_record_until(
            target,
            name,
            rr_type,
            [
              class: rr_class,
              interface_index: interface_index,
              owner: owner
            ],
            server_deadline,
            call_token
          )
        end)
      end,
      &next_record/1,
      &cleanup_watch/1
    )
  end

  # ---------------------------------------------------------------------------
  # Stream.resource callbacks
  # ---------------------------------------------------------------------------

  # Resolve `server` once to a concrete PID (`target`) so monitor creation,
  # watch registration, and final cancellation all target the exact same server
  # incarnation across supervisor restarts. A per-enumeration relay owns the
  # watch, enforces the monotonic deadline, and monitors both the enumerator
  # and `target`, preserving FIFO delivery of final events before server
  # disconnect while releasing the watch promptly on expiry or early halt even
  # when the enumerator is busy or suspended.
  defp start_watch(_server, 0, _start_fun), do: :halted

  defp start_watch(server, timeout, start_fun) do
    case GenServer.whereis(server) do
      target when is_pid(target) ->
        deadline = deadline_for(timeout)
        server_deadline = server_deadline_for(deadline)
        stream_tag = make_ref()
        {relay_pid, relay_mon} = spawn_relay(self(), target, stream_tag, deadline)

        result =
          try do
            start_watch_safe(target, relay_pid, server_deadline, start_fun)
          rescue
            err ->
              stop_relay(relay_pid, relay_mon)
              flush_stream(stream_tag)
              reraise err, __STACKTRACE__
          end

        case result do
          {:ok, ref} ->
            %{
              target: target,
              ref: ref,
              relay_pid: relay_pid,
              relay_mon: relay_mon,
              stream_tag: stream_tag,
              deadline: deadline,
              seen: MapSet.new()
            }

          {:invalid_option, %Error{} = err} ->
            stop_relay(relay_pid, relay_mon)
            flush_stream(stream_tag)
            raise err

          :error ->
            stop_relay(relay_pid, relay_mon)
            flush_stream(stream_tag)
            :halted
        end

      _not_running ->
        :halted
    end
  end

  defp start_watch_safe(target, owner, server_deadline, start_fun) do
    call_token = if server_deadline == :infinity, do: nil, else: make_ref()

    try do
      case start_fun.(target, owner, server_deadline, call_token) do
        {:ok, ref} -> {:ok, ref}
        {:error, %Error{reason: :invalid_option} = err} -> {:invalid_option, err}
        {:error, _reason} -> :error
      end
    catch
      :exit, {:timeout, _} ->
        if call_token != nil do
          Server.abandon_call(target, call_token)
        end

        :error

      :exit, _reason ->
        :error
    end
  end

  defp next_address(:halted, _family), do: {:halt, :halted}

  defp next_address(%{deadline: deadline} = state, family) do
    case remaining_ms(deadline) do
      0 -> {:halt, state}
      remaining -> receive_address(state, family, remaining)
    end
  end

  defp receive_address(
         %{
           ref: ref,
           relay_mon: relay_mon,
           stream_tag: stream_tag,
           deadline: deadline,
           seen: seen
         } = state,
         family,
         remaining
       ) do
    receive do
      {^stream_tag, ^ref, {:address_added, ip, _if_idx}} ->
        if deadline_expired?(deadline) do
          {:halt, state}
        else
          maybe_emit_address(ip, family, seen, state)
        end

      {^stream_tag, ^ref, {:address_removed, _ip, _if_idx}} ->
        if deadline_expired?(deadline), do: {:halt, state}, else: {[], state}

      {^stream_tag, ^ref, :all_for_now} ->
        if deadline_expired?(deadline), do: {:halt, state}, else: {[], state}

      {^stream_tag, ^ref, :done} ->
        {:halt, state}

      {^stream_tag, ^ref, {:error, _err}} ->
        {:halt, state}

      {:DOWN, ^relay_mon, :process, _pid, _reason} ->
        {:halt, %{state | target: nil, relay_pid: nil, relay_mon: nil}}
    after
      remaining ->
        {:halt, state}
    end
  end

  defp maybe_emit_address(ip, family, seen, state) do
    if matches_family?(ip, family) and not MapSet.member?(seen, ip) do
      {[ip], %{state | seen: MapSet.put(seen, ip)}}
    else
      {[], state}
    end
  end

  defp next_record(:halted), do: {:halt, :halted}

  defp next_record(%{deadline: deadline} = state) do
    case remaining_ms(deadline) do
      0 -> {:halt, state}
      remaining -> receive_record(state, remaining)
    end
  end

  defp receive_record(
         %{
           ref: ref,
           relay_mon: relay_mon,
           stream_tag: stream_tag,
           deadline: deadline,
           seen: seen
         } = state,
         remaining
       ) do
    receive do
      {^stream_tag, ^ref, {:record_added, %Record{} = record}} ->
        if deadline_expired?(deadline) do
          {:halt, state}
        else
          maybe_emit_record(record, seen, state)
        end

      {^stream_tag, ^ref, {:record_removed, _record}} ->
        if deadline_expired?(deadline), do: {:halt, state}, else: {[], state}

      {^stream_tag, ^ref, :all_for_now} ->
        if deadline_expired?(deadline), do: {:halt, state}, else: {[], state}

      {^stream_tag, ^ref, :done} ->
        {:halt, state}

      {^stream_tag, ^ref, {:error, _err}} ->
        {:halt, state}

      {:DOWN, ^relay_mon, :process, _pid, _reason} ->
        {:halt, %{state | target: nil, relay_pid: nil, relay_mon: nil}}
    after
      remaining ->
        {:halt, state}
    end
  end

  defp maybe_emit_record(record, seen, state) do
    key = record_dedup_key(record)

    if MapSet.member?(seen, key) do
      {[], state}
    else
      {[record], %{state | seen: MapSet.put(seen, key)}}
    end
  end

  defp cleanup_watch(:halted), do: :ok

  defp cleanup_watch(%{
         target: target,
         ref: ref,
         relay_pid: relay_pid,
         relay_mon: relay_mon,
         stream_tag: stream_tag
       }) do
    stop_relay(relay_pid, relay_mon)

    if target != nil do
      Server.cancel_async(target, ref)
    end

    flush_stream(stream_tag)
  end

  defp spawn_relay(enumerator, target, stream_tag, deadline) do
    spawn_monitor(fn ->
      enum_mon = Process.monitor(enumerator)
      target_mon = Process.monitor(target)
      relay_loop(enumerator, enum_mon, target_mon, stream_tag, deadline)
    end)
  end

  defp relay_loop(enumerator, enum_mon, target_mon, stream_tag, deadline) do
    case remaining_ms(deadline) do
      0 ->
        :ok

      remaining ->
        relay_receive(enumerator, enum_mon, target_mon, stream_tag, deadline, remaining)
    end
  end

  defp relay_receive(enumerator, enum_mon, target_mon, stream_tag, deadline, remaining) do
    receive do
      {:zeroconf, ref, event} ->
        if deadline_expired?(deadline) do
          :ok
        else
          send(enumerator, {stream_tag, ref, event})
          relay_loop(enumerator, enum_mon, target_mon, stream_tag, deadline)
        end

      {:DOWN, ^enum_mon, :process, ^enumerator, _reason} ->
        :ok

      {:DOWN, ^target_mon, :process, _target, _reason} ->
        :ok
    after
      remaining ->
        :ok
    end
  end

  defp stop_relay(nil, nil), do: :ok

  defp stop_relay(relay_pid, relay_mon) do
    Process.demonitor(relay_mon, [:flush])
    shutdown_mon = Process.monitor(relay_pid)
    Process.exit(relay_pid, :kill)

    receive do
      {:DOWN, ^shutdown_mon, :process, ^relay_pid, _reason} -> :ok
    end
  end

  defp flush_stream(stream_tag) do
    receive do
      {^stream_tag, _ref, _event} -> flush_stream(stream_tag)
    after
      0 -> :ok
    end
  end

  defp server_deadline_for(:infinity), do: :infinity
  defp server_deadline_for(deadline_ms), do: {:monotonic, deadline_ms, false}

  defp deadline_for(:infinity), do: :infinity

  defp deadline_for(ms) when is_integer(ms) and ms >= 0 do
    System.monotonic_time(:millisecond) + ms
  end

  defp deadline_expired?(:infinity), do: false
  defp deadline_expired?(deadline), do: System.monotonic_time(:millisecond) >= deadline

  defp remaining_ms(:infinity), do: :infinity

  defp remaining_ms(deadline) do
    max(deadline - System.monotonic_time(:millisecond), 0)
  end

  defp matches_family?({_, _, _, _}, :inet), do: true
  defp matches_family?({_, _, _, _, _, _, _, _}, :inet6), do: true
  defp matches_family?({_, _, _, _}, :any), do: true
  defp matches_family?({_, _, _, _, _, _, _, _}, :any), do: true
  defp matches_family?(_ip, _family), do: false

  defp record_dedup_key(%Record{
         name: name,
         type: type,
         class: class,
         rdata: rdata,
         interface_index: interface_index
       }) do
    {name, type, class, rdata, interface_index}
  end

  # ---------------------------------------------------------------------------
  # Option validation helpers
  # ---------------------------------------------------------------------------

  defp validate_keyword_list!(opts) do
    if Keyword.keyword?(opts), do: :ok, else: raise(Error.new(:invalid_option, {:opts, opts}))
  end

  defp validate_non_empty_binary!(val, _key) when is_binary(val) and byte_size(val) > 0, do: :ok
  defp validate_non_empty_binary!(val, key), do: raise(Error.new(:invalid_option, {key, val}))

  defp validate_timeout!(:infinity), do: :ok
  defp validate_timeout!(ms) when is_integer(ms) and ms >= 0 and ms <= @max_timeout, do: :ok
  defp validate_timeout!(other), do: raise(Error.new(:invalid_option, {:timeout, other}))

  defp validate_family!(f) when f in [:any, :inet, :inet6], do: :ok
  defp validate_family!(other), do: raise(Error.new(:invalid_option, {:family, other}))

  defp validate_non_neg_integer!(val, _key) when is_integer(val) and val >= 0, do: :ok
  defp validate_non_neg_integer!(val, key), do: raise(Error.new(:invalid_option, {key, val}))

  defp validate_rr_type!(t) when t in [:a, :aaaa, :txt, :ptr, :srv, :cname], do: :ok
  defp validate_rr_type!(t) when is_integer(t) and t >= 0 and t <= @max_u16, do: :ok
  defp validate_rr_type!(other), do: raise(Error.new(:invalid_option, {:type, other}))

  defp validate_rr_class!(:in), do: :ok
  defp validate_rr_class!(c) when is_integer(c) and c >= 0 and c <= @max_u16, do: :ok
  defp validate_rr_class!(other), do: raise(Error.new(:invalid_option, {:class, other}))
end
