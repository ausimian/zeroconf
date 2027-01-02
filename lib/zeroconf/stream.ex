defmodule Zeroconf.Stream do
  @moduledoc """
  Layer 3 `Stream.resource/3` wrappers for continuous discovery
  (`browse_services/3`, `browse_service_types/2`, `browse_domains/2`,
  `watch_record/4`) and bounded resolution/querying (`resolve_service/3`,
  `resolve_host/3`, `query_record/4`).

  All streams are lazy: the underlying `Zeroconf.Server` subscription starts
  when enumeration begins, runs through an isolated per-enumeration relay
  process owned by the enumerator, and is cancelled in `after_fun` as soon as
  enumeration halts, raises, or expires. Unrelated messages in the enumerator's
  mailbox (such as `Task` replies or other active `{other_ref, event}`
  subscriptions) are left untouched.

  ## Continuous discovery streams

  `browse_services/3`, `browse_service_types/2`, `browse_domains/2`, and
  `watch_record/4` yield event payloads directly (for example
  `{:service_added, %Zeroconf.Instance{}}` or `{:record_removed, %Zeroconf.Record{}}`,
  not `{ref, event}` tuples). Internal daemon batch markers (`:all_for_now` and
  `:done`) are excluded and never end a continuous discovery stream.

  Each continuous discovery stream accepts an optional `:timeout` (`:infinity`
  by default, or `0..0xFFFF_FFFF` milliseconds):

    * **Infinite timeout (`timeout: :infinity`, default)** — stays open until
      the consumer halts (for example via `Enum.take/2`) or an error occurs.
    * **Positive `:timeout` (milliseconds)** — computes one monotonic deadline
      when enumeration begins covering both watch setup and event consumption.
      Results do not reset the deadline. When the deadline expires, the relay
      exits immediately so `Zeroconf.Server` cancels the underlying backend
      watch even while the consumer is paused or suspended, and the stream
      terminates normally without yielding `:timeout` or raising.
    * **Zero timeout (`timeout: 0`)** — validates options eagerly up front and
      halts immediately with `[]` on enumeration without opening a backend
      watch.

  Startup failures (other than finite `:timeout` expiry) and runtime operational
  failures (`{:error, %Zeroconf.Error{}}` events or `Zeroconf.Server`
  exit/disconnect) raise `%Zeroconf.Error{}`.

  ## Bounded resolution & query deadline semantics

  `resolve_host/3` and `query_record/4` deduplicate results as they arrive and
  yield an empty or partial stream without raising when a timeout expires, the
  backend emits an error, or the server exits:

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

  Invalid caller options (such as unknown or duplicate keys, negative timeouts,
  unknown address families, or malformed option lists) raise
  `%Zeroconf.Error{reason: :invalid_option}` up front rather than deferring
  validation to enumeration or masking programming errors as empty timeouts.
  """

  alias Zeroconf.{Error, Instance, Options, Record, Server, Service}

  # ---------------------------------------------------------------------------
  # Continuous discovery streams
  # ---------------------------------------------------------------------------

  @doc """
  Returns a lazy stream of service discovery event payloads for base service
  `type` (for example `"_http._tcp"`).

  Options are validated eagerly up front; the underlying `Zeroconf.Server`
  subscription starts when enumeration begins and cancels automatically on halt,
  consumer exception, or enumerator exit. Re-enumerating opens a fresh
  independent subscription.

  ## Options

    * `:domain` — domain to browse (default `"local"`).
    * `:interface_index` — network interface index (`0` for all interfaces),
      default `0`.
    * `:subtype` — optional portable single DNS-SD subtype label starting with
      `"_"` (`3..63` bytes, for example `"_admin"`). Pass the base service type
      as `type` rather than native Avahi (`"_admin._sub._http._tcp"`) or
      Bonjour (`"_http._tcp,_admin"`) subtype syntax; emitted
      `%Zeroconf.Instance{}` structs always carry the base service `type`.
    * `:timeout` — absolute deadline in milliseconds (`0..0xFFFF_FFFF`) or
      `:infinity` (default `:infinity`).
  """
  @spec browse_services(GenServer.server(), String.t(), keyword()) :: Enumerable.t()
  def browse_services(server, type, opts \\ []) do
    parsed_opts = validate_browse_services!(type, opts)
    domain = Keyword.fetch!(parsed_opts, :domain)
    interface_index = Keyword.fetch!(parsed_opts, :interface_index)
    timeout = Keyword.fetch!(parsed_opts, :timeout)
    subtype_opt = Keyword.take(parsed_opts, [:subtype])

    Stream.resource(
      fn ->
        start_watch(server, timeout, :raise, fn target, owner, server_deadline, call_token ->
          Server.browse_services_until(
            target,
            type,
            [
              domain: domain,
              interface_index: interface_index,
              owner: owner
            ] ++ subtype_opt,
            server_deadline,
            call_token
          )
        end)
      end,
      &next_discovery_event/1,
      &cleanup_watch/1
    )
  end

  @doc """
  Returns a lazy stream of service-type discovery event payloads.

  Options are validated eagerly up front; the underlying `Zeroconf.Server`
  subscription starts when enumeration begins and cancels automatically on halt,
  timeout expiry, consumer exception, or enumerator exit. Re-enumerating opens
  a fresh independent subscription.

  ## Options

    * `:domain` — domain to browse (default `"local"`).
    * `:interface_index` — network interface index (`0` for all interfaces),
      default `0`.
    * `:timeout` — absolute deadline in milliseconds (`0..0xFFFF_FFFF`) or
      `:infinity` (default `:infinity`).
  """
  @spec browse_service_types(GenServer.server(), keyword()) :: Enumerable.t()
  def browse_service_types(server, opts \\ []) do
    parsed_opts = validate_browse_service_types!(opts)
    domain = Keyword.fetch!(parsed_opts, :domain)
    interface_index = Keyword.fetch!(parsed_opts, :interface_index)
    timeout = Keyword.fetch!(parsed_opts, :timeout)

    Stream.resource(
      fn ->
        start_watch(server, timeout, :raise, fn target, owner, server_deadline, call_token ->
          Server.browse_service_types_until(
            target,
            [
              domain: domain,
              interface_index: interface_index,
              owner: owner
            ],
            server_deadline,
            call_token
          )
        end)
      end,
      &next_discovery_event/1,
      &cleanup_watch/1
    )
  end

  @doc """
  Returns a lazy stream of domain discovery event payloads.

  Options are validated eagerly up front; the underlying `Zeroconf.Server`
  subscription starts when enumeration begins and cancels automatically on halt,
  timeout expiry, consumer exception, or enumerator exit. Re-enumerating opens
  a fresh independent subscription.

  ## Options

    * `:type` — `:browse` (default) or `:register`.
    * `:interface_index` — network interface index (`0` for all interfaces),
      default `0`.
    * `:timeout` — absolute deadline in milliseconds (`0..0xFFFF_FFFF`) or
      `:infinity` (default `:infinity`).
  """
  @spec browse_domains(GenServer.server(), keyword()) :: Enumerable.t()
  def browse_domains(server, opts \\ []) do
    parsed_opts = validate_browse_domains!(opts)
    domain_type = Keyword.fetch!(parsed_opts, :type)
    interface_index = Keyword.fetch!(parsed_opts, :interface_index)
    timeout = Keyword.fetch!(parsed_opts, :timeout)

    Stream.resource(
      fn ->
        start_watch(server, timeout, :raise, fn target, owner, server_deadline, call_token ->
          Server.browse_domains_until(
            target,
            [
              type: domain_type,
              interface_index: interface_index,
              owner: owner
            ],
            server_deadline,
            call_token
          )
        end)
      end,
      &next_discovery_event/1,
      &cleanup_watch/1
    )
  end

  @doc """
  Returns a lazy stream of continuous DNS resource record watch event payloads
  matching `name` and `rr_type`.

  Options are validated eagerly up front; the underlying `Zeroconf.Server`
  subscription starts when enumeration begins and cancels automatically on halt,
  timeout expiry, consumer exception, or enumerator exit. Re-enumerating opens
  a fresh independent subscription.

  ## Options

    * `:class` — DNS record class, default `:in`.
    * `:interface_index` — network interface index (`0` for all interfaces),
      default `0`.
    * `:timeout` — absolute deadline in milliseconds (`0..0xFFFF_FFFF`) or
      `:infinity` (default `:infinity`).
  """
  @spec watch_record(GenServer.server(), String.t(), Record.rr_type(), keyword()) ::
          Enumerable.t()
  def watch_record(server, name, rr_type, opts \\ []) do
    parsed_opts = validate_watch_record!(name, rr_type, opts)
    rr_class = Keyword.fetch!(parsed_opts, :class)
    interface_index = Keyword.fetch!(parsed_opts, :interface_index)
    timeout = Keyword.fetch!(parsed_opts, :timeout)

    Stream.resource(
      fn ->
        start_watch(server, timeout, :raise, fn target, owner, server_deadline, call_token ->
          Server.watch_record_stream_until(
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
      &next_discovery_event/1,
      &cleanup_watch/1
    )
  end

  # ---------------------------------------------------------------------------
  # Bounded resolution & querying streams
  # ---------------------------------------------------------------------------

  @doc """
  Resolves SRV + TXT metadata for `instance` and attaches a lazy `addresses`
  stream to the returned `%Zeroconf.Service{}`.

  By default (`scoped: false`), `service.addresses` yields bare
  `:inet.ip_address()` tuples deduplicated by IP. Pass `scoped: true` to yield
  `{ip, interface_index}` tuples deduplicated by `{ip, interface_index}` so
  link-local IPv6 addresses on multiple interfaces remain distinguishable.

  ## Options

    * `:timeout` — deadline in milliseconds (or `:infinity`), default `5_000`.
    * `:family` — `:any` (default), `:inet`, or `:inet6`.
    * `:scoped` — boolean; when `true`, yields `{ip, interface_index}` tuples
      deduplicated by `{ip, interface_index}` instead of bare IP tuples
      (default `false`).

  ## Connecting to a link-local IPv6 service

      {:ok, service} = Zeroconf.resolve_service(zc, instance, family: :inet6, scoped: true)
      [{ip, if_idx}] = Enum.take(service.addresses, 1)

      {:ok, sock} = :socket.open(:inet6, :stream, :tcp)
      :ok = :socket.connect(sock, %{family: :inet6, addr: ip, port: service.port, scope_id: if_idx})
  """
  @spec resolve_service(GenServer.server(), Instance.t(), keyword()) ::
          {:ok, Service.t()} | {:error, Error.t()}
  def resolve_service(server, %Instance{} = instance, opts \\ []) do
    with :ok <- Options.validate_instance(instance),
         {:ok, parsed_opts} <- Options.parse_resolve_service_opts(opts) do
      timeout = Keyword.fetch!(parsed_opts, :timeout)
      family = Keyword.fetch!(parsed_opts, :family)
      scoped = Keyword.fetch!(parsed_opts, :scoped)
      meta_opts = Keyword.delete(parsed_opts, :scoped)

      case Server.resolve_service_meta(server, instance, meta_opts) do
        {:ok, %Service{host: host, interface_index: interface_index} = service}
        when is_binary(host) and byte_size(host) > 0 ->
          addresses =
            resolve_host(server, host,
              timeout: timeout,
              family: family,
              interface_index: interface_index,
              scoped: scoped
            )

          {:ok, %{service | addresses: addresses}}

        {:ok, %Service{} = service} ->
          {:ok, %{service | addresses: []}}

        {:error, _reason} = error ->
          error
      end
    end
  end

  @doc """
  Returns a lazy stream of deduplicated address results resolved for `hostname`.

  By default (`scoped: false`), yields bare `:inet.ip_address()` tuples
  deduplicated by IP. Pass `scoped: true` to yield `{ip, interface_index}`
  tuples deduplicated by `{ip, interface_index}`, preserving the interface
  scope ID needed for link-local IPv6 connections.

  ## Options

    * `:timeout` — deadline in milliseconds (or `:infinity`), default `5_000`.
      `0` halts immediately with `[]` without starting a watch; positive values
      enforce a hard monotonic deadline across both watch ownership and event
      consumption (discarding unconsumed buffered events once expired);
      `:infinity` disables clock expiry.
    * `:family` — `:any` (default), `:inet`, or `:inet6`.
    * `:interface_index` — network interface index (`0` for all interfaces),
      default `0`.
    * `:scoped` — boolean; when `true`, yields `{ip, interface_index}` tuples
      deduplicated by `{ip, interface_index}` instead of bare IP tuples
      (default `false`).

  ## Connecting to a link-local IPv6 host

      [{ip, if_idx}] =
        Zeroconf.resolve_host(zc, "printer.local", family: :inet6, scoped: true)
        |> Enum.take(1)

      {:ok, sock} = :socket.open(:inet6, :stream, :tcp)
      :ok = :socket.connect(sock, %{family: :inet6, addr: ip, port: port, scope_id: if_idx})
  """
  @spec resolve_host(GenServer.server(), String.t(), keyword()) :: Enumerable.t()
  def resolve_host(server, hostname, opts \\ []) do
    parsed_opts = validate_resolve_host!(hostname, opts)
    timeout = Keyword.fetch!(parsed_opts, :timeout)
    family = Keyword.fetch!(parsed_opts, :family)
    interface_index = Keyword.fetch!(parsed_opts, :interface_index)
    scoped = Keyword.fetch!(parsed_opts, :scoped)

    Stream.resource(
      fn ->
        start_watch(server, timeout, :halt, fn target, owner, server_deadline, call_token ->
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
      fn state -> next_address(state, family, scoped) end,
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
    parsed_opts = validate_query_record!(name, rr_type, opts)
    timeout = Keyword.fetch!(parsed_opts, :timeout)
    rr_class = Keyword.fetch!(parsed_opts, :class)
    interface_index = Keyword.fetch!(parsed_opts, :interface_index)

    Stream.resource(
      fn ->
        start_watch(server, timeout, :halt, fn target, owner, server_deadline, call_token ->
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
  defp start_watch(_server, 0, _on_error, _start_fun), do: :halted

  defp start_watch(server, timeout, on_error, start_fun) do
    deadline = deadline_for(timeout)
    server_deadline = server_deadline_for(deadline)

    case Server.resolve_server_within(server, server_deadline) do
      {:ok, target} ->
        if deadline_expired?(deadline) do
          :halted
        else
          start_watch_on_target(target, deadline, server_deadline, on_error, start_fun)
        end

      :timeout ->
        :halted

      :not_found ->
        if deadline_expired?(deadline) do
          :halted
        else
          handle_start_error(Error.new(:disconnected, :noproc), on_error, deadline)
        end
    end
  end

  defp start_watch_on_target(target, deadline, server_deadline, on_error, start_fun) do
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
        send(relay_pid, {stream_tag, ref})

        %{
          target: target,
          ref: ref,
          relay_pid: relay_pid,
          relay_mon: relay_mon,
          stream_tag: stream_tag,
          deadline: deadline,
          seen: MapSet.new()
        }

      {:error, %Error{} = err} ->
        stop_relay(relay_pid, relay_mon)
        flush_stream(stream_tag)
        handle_start_error(err, on_error, deadline)
    end
  end

  defp handle_start_error(%Error{reason: :invalid_option} = err, _on_error, _deadline),
    do: raise(err)

  defp handle_start_error(%Error{reason: :timeout} = err, :raise, deadline) do
    if deadline_expired?(deadline) do
      :halted
    else
      raise err
    end
  end

  defp handle_start_error(%Error{} = err, :raise, _deadline), do: raise(err)
  defp handle_start_error(%Error{}, :halt, _deadline), do: :halted

  defp start_watch_safe(target, owner, server_deadline, start_fun) do
    call_token = if server_deadline == :infinity, do: nil, else: make_ref()

    try do
      case start_fun.(target, owner, server_deadline, call_token) do
        {:ok, ref} -> {:ok, ref}
        {:error, %Error{} = err} -> {:error, err}
        {:error, reason} -> {:error, Error.new(:daemon_error, reason)}
      end
    catch
      :exit, {:timeout, _} ->
        if call_token != nil do
          Server.abandon_call(target, call_token)
        end

        {:error, Error.new(:timeout)}

      :exit, reason ->
        {:error, Error.new(:disconnected, reason)}
    end
  end

  defp next_discovery_event(:halted), do: {:halt, :halted}

  defp next_discovery_event(%{deadline: deadline} = state) do
    case remaining_ms(deadline) do
      0 -> {:halt, state}
      remaining -> receive_discovery_event(state, remaining)
    end
  end

  defp receive_discovery_event(
         %{
           ref: ref,
           relay_mon: relay_mon,
           stream_tag: stream_tag,
           deadline: deadline
         } = state,
         remaining
       ) do
    receive do
      {^stream_tag, ^ref, {:error, %Error{} = err}} ->
        if deadline_expired?(deadline) do
          {:halt, state}
        else
          raise err
        end

      {^stream_tag, ^ref, :timeout} ->
        {:halt, state}

      {^stream_tag, ^ref, marker} when marker in [:all_for_now, :done] ->
        if deadline_expired?(deadline), do: {:halt, state}, else: {[], state}

      {^stream_tag, ^ref, event} ->
        if deadline_expired?(deadline) do
          {:halt, state}
        else
          {[event], state}
        end

      {^stream_tag, :server_down, reason} ->
        if deadline_expired?(deadline) do
          {:halt, %{state | target: nil}}
        else
          raise Error.new(:disconnected, reason)
        end

      {:DOWN, ^relay_mon, :process, _pid, reason} ->
        if deadline_expired?(deadline) do
          {:halt, %{state | target: nil, relay_pid: nil, relay_mon: nil}}
        else
          raise Error.new(:disconnected, reason)
        end
    after
      remaining ->
        next_discovery_event(state)
    end
  end

  defp next_address(:halted, _family, _scoped), do: {:halt, :halted}

  defp next_address(%{deadline: deadline} = state, family, scoped) do
    case remaining_ms(deadline) do
      0 -> {:halt, state}
      remaining -> receive_address(state, family, scoped, remaining)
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
         scoped,
         remaining
       ) do
    receive do
      {^stream_tag, ^ref, {:address_added, ip, if_idx}} ->
        if deadline_expired?(deadline) do
          {:halt, state}
        else
          maybe_emit_address(ip, if_idx, family, scoped, seen, state)
        end

      {^stream_tag, ^ref, {:address_removed, _ip, _if_idx}} ->
        if deadline_expired?(deadline), do: {:halt, state}, else: {[], state}

      {^stream_tag, ^ref, :all_for_now} ->
        if deadline_expired?(deadline), do: {:halt, state}, else: {[], state}

      {^stream_tag, ^ref, :done} ->
        {:halt, state}

      {^stream_tag, ^ref, {:error, _err}} ->
        {:halt, state}

      {^stream_tag, :server_down, _reason} ->
        {:halt, %{state | target: nil}}

      {:DOWN, ^relay_mon, :process, _pid, _reason} ->
        {:halt, %{state | target: nil, relay_pid: nil, relay_mon: nil}}
    after
      remaining ->
        {:halt, state}
    end
  end

  defp maybe_emit_address(ip, if_idx, family, scoped, seen, state) do
    entry = if scoped, do: {ip, if_idx}, else: ip

    if matches_family?(ip, family) and not MapSet.member?(seen, entry) do
      {[entry], %{state | seen: MapSet.put(seen, entry)}}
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

      {^stream_tag, :server_down, _reason} ->
        {:halt, %{state | target: nil}}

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
      relay_await_ref(enumerator, enum_mon, target_mon, stream_tag, deadline)
    end)
  end

  defp relay_await_ref(enumerator, enum_mon, target_mon, stream_tag, deadline) do
    case remaining_ms(deadline) do
      0 ->
        :ok

      remaining ->
        receive do
          {^stream_tag, ref} ->
            relay_loop(enumerator, enum_mon, target_mon, stream_tag, ref, deadline)

          {:DOWN, ^enum_mon, :process, ^enumerator, _reason} ->
            :ok
        after
          remaining ->
            relay_await_ref(enumerator, enum_mon, target_mon, stream_tag, deadline)
        end
    end
  end

  defp relay_loop(enumerator, enum_mon, target_mon, stream_tag, ref, deadline) do
    case remaining_ms(deadline) do
      0 ->
        :ok

      remaining ->
        relay_receive(enumerator, enum_mon, target_mon, stream_tag, ref, deadline, remaining)
    end
  end

  defp relay_receive(enumerator, enum_mon, target_mon, stream_tag, ref, deadline, remaining) do
    receive do
      {^ref, event} ->
        if deadline_expired?(deadline) do
          :ok
        else
          send(enumerator, {stream_tag, ref, event})
          relay_loop(enumerator, enum_mon, target_mon, stream_tag, ref, deadline)
        end

      {:DOWN, ^enum_mon, :process, ^enumerator, _reason} ->
        :ok

      {:DOWN, ^target_mon, :process, _target, reason} ->
        if not deadline_expired?(deadline) do
          send(enumerator, {stream_tag, :server_down, reason})
        end

        :ok
    after
      remaining ->
        relay_loop(enumerator, enum_mon, target_mon, stream_tag, ref, deadline)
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

  defp validate_browse_services!(type, opts) do
    with :ok <- Options.validate_browse_service_type(type),
         {:ok, parsed_opts} <- Options.parse_browse_services_stream_opts(opts),
         :ok <- Options.validate_browse_service_subtype_pair(type, parsed_opts) do
      parsed_opts
    else
      {:error, %Error{} = err} -> raise err
    end
  end

  defp validate_browse_service_types!(opts) do
    case Options.parse_browse_service_types_stream_opts(opts) do
      {:ok, parsed_opts} -> parsed_opts
      {:error, %Error{} = err} -> raise err
    end
  end

  defp validate_browse_domains!(opts) do
    case Options.parse_browse_domains_stream_opts(opts) do
      {:ok, parsed_opts} -> parsed_opts
      {:error, %Error{} = err} -> raise err
    end
  end

  defp validate_watch_record!(name, rr_type, opts) do
    with :ok <- Options.validate_non_empty_binary(name, :name),
         :ok <- Options.validate_rr_type(rr_type),
         {:ok, parsed_opts} <- Options.parse_watch_record_stream_opts(opts) do
      parsed_opts
    else
      {:error, %Error{} = err} -> raise err
    end
  end

  defp validate_resolve_host!(hostname, opts) do
    with :ok <- Options.validate_non_empty_binary(hostname, :hostname),
         {:ok, parsed_opts} <- Options.parse_resolve_host_opts(opts) do
      parsed_opts
    else
      {:error, %Error{} = err} -> raise err
    end
  end

  defp validate_query_record!(name, rr_type, opts) do
    with :ok <- Options.validate_non_empty_binary(name, :name),
         :ok <- Options.validate_rr_type(rr_type),
         {:ok, parsed_opts} <- Options.parse_query_record_opts(opts) do
      parsed_opts
    else
      {:error, %Error{} = err} -> raise err
    end
  end
end
