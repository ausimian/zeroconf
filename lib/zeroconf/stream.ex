defmodule Zeroconf.Stream do
  @moduledoc """
  Layer 3 `Stream.resource/3` wrappers for host address resolution, service
  resolution, and raw DNS record querying.

  All streams are lazy: the underlying `Zeroconf.Server` watch starts when
  enumeration begins and is cancelled in `after_fun` as soon as enumeration
  halts or `timeout` expires. Results are deduplicated as they arrive, and a
  timeout with no results yields an empty stream (`[]`) without raising.

  Invalid caller options (such as negative timeouts, unknown address families,
  or malformed option lists) raise `%Zeroconf.Error{reason: :invalid_option}`
  up front rather than masking programming errors as empty timeouts.
  """

  alias Zeroconf.{Error, Instance, Record, Server, Service}

  @default_timeout 5_000
  @max_u16 65_535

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
        start_watch(server, timeout, fn target, server_deadline, call_token ->
          Server.watch_host_until(
            target,
            hostname,
            [
              family: family,
              interface_index: interface_index,
              owner: self()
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
        start_watch(server, timeout, fn target, server_deadline, call_token ->
          Server.watch_record_until(
            target,
            name,
            rr_type,
            [
              class: rr_class,
              interface_index: interface_index,
              owner: self()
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
  # incarnation across supervisor restarts.
  defp start_watch(server, timeout, start_fun) do
    case GenServer.whereis(server) do
      target when is_pid(target) ->
        deadline = deadline_for(timeout)
        server_deadline = server_deadline_for(deadline, timeout)
        mon = Process.monitor(target)

        case start_watch_safe(target, server_deadline, start_fun) do
          {:ok, ref} ->
            {:active, target, ref, mon, deadline, MapSet.new()}

          {:invalid_option, %Error{} = err} ->
            Process.demonitor(mon, [:flush])
            raise err

          :error ->
            Process.demonitor(mon, [:flush])
            :halted
        end

      _not_running ->
        :halted
    end
  end

  defp start_watch_safe(target, server_deadline, start_fun) do
    call_token = if server_deadline == :infinity, do: nil, else: make_ref()

    try do
      case start_fun.(target, server_deadline, call_token) do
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

  defp next_address({:active, target, ref, mon, deadline, seen} = state, family) do
    remaining = remaining_ms(deadline)

    receive do
      {:zeroconf, ^ref, {:address_added, ip, _if_idx}} ->
        if matches_family?(ip, family) and not MapSet.member?(seen, ip) do
          {[ip], {:active, target, ref, mon, deadline, MapSet.put(seen, ip)}}
        else
          {[], state}
        end

      {:zeroconf, ^ref, {:address_removed, _ip, _if_idx}} ->
        {[], state}

      {:zeroconf, ^ref, :all_for_now} ->
        {[], state}

      {:zeroconf, ^ref, :done} ->
        {:halt, state}

      {:zeroconf, ^ref, {:error, _err}} ->
        {:halt, state}

      {:DOWN, ^mon, :process, _pid, _reason} ->
        {:halt, {:down, ref, mon}}
    after
      remaining ->
        {:halt, state}
    end
  end

  defp next_record(:halted), do: {:halt, :halted}

  defp next_record({:active, target, ref, mon, deadline, seen} = state) do
    remaining = remaining_ms(deadline)

    receive do
      {:zeroconf, ^ref, {:record_added, %Record{} = record}} ->
        key = record_dedup_key(record)

        if MapSet.member?(seen, key) do
          {[], state}
        else
          {[record], {:active, target, ref, mon, deadline, MapSet.put(seen, key)}}
        end

      {:zeroconf, ^ref, {:record_removed, _record}} ->
        {[], state}

      {:zeroconf, ^ref, :all_for_now} ->
        {[], state}

      {:zeroconf, ^ref, :done} ->
        {:halt, state}

      {:zeroconf, ^ref, {:error, _err}} ->
        {:halt, state}

      {:DOWN, ^mon, :process, _pid, _reason} ->
        {:halt, {:down, ref, mon}}
    after
      remaining ->
        {:halt, state}
    end
  end

  defp cleanup_watch(:halted), do: :ok

  defp cleanup_watch({:down, ref, mon}) do
    Process.demonitor(mon, [:flush])
    flush_ref(ref)
  end

  defp cleanup_watch({:active, target, ref, mon, _deadline, _seen}) do
    Process.demonitor(mon, [:flush])
    cancel_safe(target, ref)
    flush_ref(ref)
  end

  defp cancel_safe(target, ref) do
    Server.cancel(target, ref)
    :ok
  catch
    :exit, _reason -> :ok
  end

  defp flush_ref(ref) do
    receive do
      {:zeroconf, ^ref, _event} -> flush_ref(ref)
    after
      0 -> :ok
    end
  end

  defp server_deadline_for(:infinity, _timeout), do: :infinity
  defp server_deadline_for(deadline_ms, 0), do: {:monotonic, deadline_ms, true}
  defp server_deadline_for(deadline_ms, _timeout), do: {:monotonic, deadline_ms, false}

  defp deadline_for(:infinity), do: :infinity

  defp deadline_for(ms) when is_integer(ms) and ms >= 0 do
    System.monotonic_time(:millisecond) + ms
  end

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
  defp validate_timeout!(ms) when is_integer(ms) and ms >= 0, do: :ok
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
