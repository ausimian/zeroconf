defmodule Zeroconf.Options do
  @moduledoc """
  Layer 1 pure option and portable input validation shared by `Zeroconf`,
  `Zeroconf.Server`, and `Zeroconf.Stream`.

  ## Option list rules

    * Options must be a proper keyword list (`[{atom(), term()}]`). Non-lists,
      improper lists, and non-keyword entries fail with
      `%Zeroconf.Error{reason: :invalid_option, detail: {:opts, opts}}`.
    * Unknown keys (including internal keys such as `:deadline` and misspelled
      keys) fail with
      `%Zeroconf.Error{reason: :invalid_option, detail: {:unknown_option, key}}`
      before any backend resources are opened.
    * Duplicate keys in a public option list fail with
      `%Zeroconf.Error{reason: :invalid_option, detail: {:duplicate_option, key}}`
      rather than silently shadowing earlier values.
    * On `start_link/1`, backend-specific options live inside `:backend_opts`,
      which must be a proper keyword list whose keys are preserved verbatim for
      `c:Zeroconf.Backend.init/1`.

  ## Portable value ranges

    * `:port` — `0..65_535` (uint16)
    * `:interface_index` — `0..0xFFFF_FFFF` (uint32)
    * `:ttl` (publication: `register_alias`, `register_record`, `update_record`) —
      `1..0xFFFF_FFFF` (positive uint32; `0` and `nil` are rejected)
    * `record.ttl` (observed / `reconfirm_record`) — `nil` (unknown observed TTL)
      or `0..0xFFFF_FFFF`
    * `rdata` — binary with `byte_size(rdata) <= 65_535` (16-bit DNS RDLENGTH)
    * `rr_type` — `:a | :aaaa | :txt | :ptr | :srv | :cname` or `1..65_535`
    * `rr_class` — `:in` or `1..65_535`
    * `:timeout` — `:infinity` or `0..0xFFFF_FFFF`
    * `:family` — `:any | :inet | :inet6`
    * `:type` (domain browse) — `:browse | :register`
    * `:subtype` (`browse_services`) — single portable UTF-8 DNS-SD subtype
      label starting with `"_"` (`3..63` bytes; no `.`, `,`, `\\`, ASCII or
      Unicode whitespace, or ASCII control bytes)
    * `:subtypes` (`register_service`) — list of single portable UTF-8 DNS-SD
      subtype labels starting with `"_"` (`3..63` bytes each; no `.`, `,`,
      `\\`, ASCII or Unicode whitespace, or ASCII control bytes)
    * `:owner` — `pid()` (publishing and low-level `Zeroconf.Server` subscriptions)
    * `:into` — `pid()` (opting public discovery calls into `{ref, event}` messages)
    * `:auto_rename`, `:shared`, `:scoped` — `boolean()`
  """

  use Zeroconf.Boundary,
    top_level?: true,
    deps: [
      Zeroconf.Error,
      Zeroconf.Instance,
      Zeroconf.Service,
      Zeroconf.Record,
      Zeroconf.Codec
    ],
    exports: :all

  alias Zeroconf.Codec.Txt
  alias Zeroconf.{Error, Instance, Record}

  @default_ttl 120
  @default_timeout 5_000
  @min_subtype_bytes 3
  @max_label_bytes 63
  @max_u16 65_535
  @max_u32 0xFFFF_FFFF

  @start_link_keys [:name, :backend, :backend_opts]
  @register_service_keys [
    :name,
    :type,
    :port,
    :txt,
    :subtypes,
    :domain,
    :host,
    :interface_index,
    :auto_rename,
    :owner
  ]
  @register_alias_keys [:interface_index, :ttl, :shared, :owner]
  @register_record_keys [:shared, :owner]
  @update_record_keys [:ttl]
  @browse_services_keys [:domain, :interface_index, :timeout, :subtype, :owner]
  @browse_service_types_keys [:domain, :interface_index, :timeout, :owner]
  @browse_domains_keys [:type, :interface_index, :timeout, :owner]
  @watch_record_keys [:class, :interface_index, :timeout, :owner]
  @watch_host_keys [:family, :interface_index, :owner]
  @browse_services_stream_keys [:domain, :interface_index, :timeout, :subtype]
  @browse_service_types_stream_keys [:domain, :interface_index, :timeout]
  @browse_domains_stream_keys [:type, :interface_index, :timeout]
  @watch_record_stream_keys [:class, :interface_index, :timeout]
  @public_browse_services_keys [:domain, :interface_index, :timeout, :subtype, :into]
  @public_browse_service_types_keys [:domain, :interface_index, :timeout, :into]
  @public_browse_domains_keys [:type, :interface_index, :timeout, :into]
  @public_watch_record_keys [:class, :interface_index, :timeout, :into]
  @resolve_service_keys [:timeout, :family, :scoped]
  @resolve_host_keys [:timeout, :family, :interface_index, :scoped]
  @query_record_keys [:timeout, :class, :interface_index]
  @resolve_address_keys [:timeout, :interface_index]

  @type start_link_opts :: %{
          name: GenServer.name() | nil,
          backend: module() | nil,
          backend_opts: keyword()
        }

  @type discovery_opts_result ::
          {:stream, {:ok, keyword()} | {:error, Error.t()}}
          | {:into, {:ok, pid(), keyword()} | {:error, Error.t()}}

  # ---------------------------------------------------------------------------
  # Operation option parsers
  # ---------------------------------------------------------------------------

  @doc """
  Validates and normalises options for `Zeroconf.start_link/1` and
  `Zeroconf.Server.start_link/1`.

  When `backend_required?` is `true`, `:backend` must be a module atom; when
  `false`, `:backend` may be omitted or `nil` for OS auto-detection. Keys inside
  `:backend_opts` are preserved verbatim for `c:Zeroconf.Backend.init/1`.
  """
  @spec parse_start_link_opts(term(), boolean()) :: {:ok, start_link_opts()} | {:error, Error.t()}
  def parse_start_link_opts(opts, backend_required?) when is_boolean(backend_required?) do
    with {:ok, map} <- parse_known_opts(opts, @start_link_keys) do
      name = fetch_opt(map, :name, nil)
      backend = fetch_opt(map, :backend, nil)
      backend_opts = fetch_opt(map, :backend_opts, [])

      with :ok <- validate_server_name(name),
           :ok <- validate_backend(backend, backend_required?),
           :ok <- validate_backend_opts(backend_opts) do
        {:ok, %{name: name, backend: backend, backend_opts: backend_opts}}
      end
    end
  end

  @doc """
  Validates and normalises options for `register_service`.
  """
  @spec parse_register_service_opts(term(), pid()) ::
          {:ok, pid(), keyword()} | {:error, Error.t()}
  def parse_register_service_opts(opts, caller_pid) do
    with {:ok, map} <- parse_known_opts(opts, @register_service_keys) do
      name = fetch_opt(map, :name, nil)
      type = fetch_opt(map, :type, nil)
      port = fetch_opt(map, :port, nil)
      txt = fetch_opt(map, :txt, [])
      subtypes = fetch_opt(map, :subtypes, [])
      domain = fetch_opt(map, :domain, "local")
      host = fetch_opt(map, :host, nil)
      interface_index = fetch_opt(map, :interface_index, 0)
      auto_rename = fetch_opt(map, :auto_rename, false)
      owner = fetch_opt(map, :owner, caller_pid)

      with :ok <- validate_non_empty_binary(name, :name),
           :ok <- validate_non_empty_binary(type, :type),
           :ok <- validate_port(port),
           {:ok, _encoded} <- Txt.encode_entries(txt),
           :ok <- validate_subtypes(subtypes),
           :ok <- validate_binary(domain, :domain),
           :ok <- validate_optional_binary(host, :host),
           :ok <- validate_interface_index(interface_index),
           :ok <- validate_boolean(auto_rename, :auto_rename),
           :ok <- validate_owner(owner) do
        {:ok, owner,
         [
           name: name,
           type: type,
           port: port,
           txt: txt,
           subtypes: subtypes,
           domain: domain,
           host: host,
           interface_index: interface_index,
           auto_rename: auto_rename
         ]}
      end
    end
  end

  @doc """
  Validates and normalises options for `register_alias`.
  """
  @spec parse_register_alias_opts(term(), pid()) ::
          {:ok, pid(), keyword()} | {:error, Error.t()}
  def parse_register_alias_opts(opts, caller_pid) do
    with {:ok, map} <- parse_known_opts(opts, @register_alias_keys) do
      interface_index = fetch_opt(map, :interface_index, 0)
      ttl = fetch_opt(map, :ttl, @default_ttl)
      shared = fetch_opt(map, :shared, false)
      owner = fetch_opt(map, :owner, caller_pid)

      with :ok <- validate_interface_index(interface_index),
           :ok <- validate_publish_ttl(ttl),
           :ok <- validate_boolean(shared, :shared),
           :ok <- validate_owner(owner) do
        {:ok, owner, [interface_index: interface_index, ttl: ttl, shared: shared]}
      end
    end
  end

  @doc """
  Validates and normalises options for `register_record`.
  """
  @spec parse_register_record_opts(term(), pid()) ::
          {:ok, pid(), keyword()} | {:error, Error.t()}
  def parse_register_record_opts(opts, caller_pid) do
    with {:ok, map} <- parse_known_opts(opts, @register_record_keys) do
      shared = fetch_opt(map, :shared, false)
      owner = fetch_opt(map, :owner, caller_pid)

      with :ok <- validate_boolean(shared, :shared),
           :ok <- validate_owner(owner) do
        {:ok, owner, [shared: shared]}
      end
    end
  end

  @doc """
  Validates and normalises options for `update_record`.
  """
  @spec parse_update_record_opts(term()) :: {:ok, keyword()} | {:error, Error.t()}
  def parse_update_record_opts(opts) do
    with {:ok, map} <- parse_known_opts(opts, @update_record_keys) do
      ttl = fetch_opt(map, :ttl, @default_ttl)

      with :ok <- validate_publish_ttl(ttl) do
        {:ok, [ttl: ttl]}
      end
    end
  end

  @doc """
  Validates and normalises options for `browse_services`.
  """
  @spec parse_browse_services_opts(term(), pid()) ::
          {:ok, pid(), keyword()} | {:error, Error.t()}
  def parse_browse_services_opts(opts, caller_pid) do
    with {:ok, map} <- parse_known_opts(opts, @browse_services_keys),
         {:ok, parsed_opts} <- parse_browse_services_fields(map) do
      owner = fetch_opt(map, :owner, caller_pid)

      with :ok <- validate_owner(owner) do
        {:ok, owner, parsed_opts}
      end
    end
  end

  @doc """
  Validates and normalises options for `browse_service_types`.
  """
  @spec parse_browse_service_types_opts(term(), pid()) ::
          {:ok, pid(), keyword()} | {:error, Error.t()}
  def parse_browse_service_types_opts(opts, caller_pid) do
    parse_browse_domain_if_opts(opts, @browse_service_types_keys, caller_pid)
  end

  @doc """
  Validates and normalises options for `browse_domains`.
  """
  @spec parse_browse_domains_opts(term(), pid()) ::
          {:ok, pid(), keyword()} | {:error, Error.t()}
  def parse_browse_domains_opts(opts, caller_pid) do
    with {:ok, map} <- parse_known_opts(opts, @browse_domains_keys),
         {:ok, parsed_opts} <- parse_browse_domains_fields(map) do
      owner = fetch_opt(map, :owner, caller_pid)

      with :ok <- validate_owner(owner) do
        {:ok, owner, parsed_opts}
      end
    end
  end

  @doc """
  Validates and normalises options for `watch_record`.
  """
  @spec parse_watch_record_opts(term(), pid()) ::
          {:ok, pid(), keyword()} | {:error, Error.t()}
  def parse_watch_record_opts(opts, caller_pid) do
    with {:ok, map} <- parse_known_opts(opts, @watch_record_keys),
         {:ok, parsed_opts} <- parse_watch_record_fields(map) do
      owner = fetch_opt(map, :owner, caller_pid)

      with :ok <- validate_owner(owner) do
        {:ok, owner, parsed_opts}
      end
    end
  end

  @doc """
  Validates and normalises options for `watch_host`.
  """
  @spec parse_watch_host_opts(term(), pid()) ::
          {:ok, pid(), keyword()} | {:error, Error.t()}
  def parse_watch_host_opts(opts, caller_pid) do
    with {:ok, map} <- parse_known_opts(opts, @watch_host_keys) do
      family = fetch_opt(map, :family, :any)
      interface_index = fetch_opt(map, :interface_index, 0)
      owner = fetch_opt(map, :owner, caller_pid)

      with :ok <- validate_family(family),
           :ok <- validate_interface_index(interface_index),
           :ok <- validate_owner(owner) do
        {:ok, owner, [family: family, interface_index: interface_index]}
      end
    end
  end

  @doc """
  Validates and normalises stream-mode options for
  `Zeroconf.Stream.browse_services/3`.
  """
  @spec parse_browse_services_stream_opts(term()) :: {:ok, keyword()} | {:error, Error.t()}
  def parse_browse_services_stream_opts(opts) do
    with {:ok, map} <- parse_known_opts(opts, @browse_services_stream_keys) do
      parse_browse_services_fields(map)
    end
  end

  @doc """
  Validates and normalises stream-mode options for
  `Zeroconf.Stream.browse_service_types/2`.
  """
  @spec parse_browse_service_types_stream_opts(term()) :: {:ok, keyword()} | {:error, Error.t()}
  def parse_browse_service_types_stream_opts(opts) do
    parse_browse_domain_if_stream_opts(opts, @browse_service_types_stream_keys)
  end

  @doc """
  Validates and normalises stream-mode options for
  `Zeroconf.Stream.browse_domains/2`.
  """
  @spec parse_browse_domains_stream_opts(term()) :: {:ok, keyword()} | {:error, Error.t()}
  def parse_browse_domains_stream_opts(opts) do
    with {:ok, map} <- parse_known_opts(opts, @browse_domains_stream_keys) do
      parse_browse_domains_fields(map)
    end
  end

  @doc """
  Validates and normalises stream-mode options for
  `Zeroconf.Stream.watch_record/4`.
  """
  @spec parse_watch_record_stream_opts(term()) :: {:ok, keyword()} | {:error, Error.t()}
  def parse_watch_record_stream_opts(opts) do
    with {:ok, map} <- parse_known_opts(opts, @watch_record_stream_keys) do
      parse_watch_record_fields(map)
    end
  end

  @doc """
  Validates and normalises public options for `Zeroconf.browse_services/3`,
  selecting lazy stream mode when `:into` is omitted and immediate message mode
  when `:into` is provided.
  """
  @spec parse_public_browse_services_opts(term()) :: discovery_opts_result()
  def parse_public_browse_services_opts(opts) do
    if has_into_opt?(opts) do
      result =
        with {:ok, map} <- parse_known_opts(opts, @public_browse_services_keys),
             {:ok, parsed_opts} <- parse_browse_services_fields(map),
             {:ok, pid} <- fetch_and_validate_into(map) do
          {:ok, pid, parsed_opts}
        end

      {:into, result}
    else
      result =
        with {:ok, map} <- parse_known_opts(opts, @public_browse_services_keys) do
          parse_browse_services_fields(map)
        end

      {:stream, result}
    end
  end

  @doc """
  Validates and normalises public options for `Zeroconf.browse_service_types/2`,
  selecting lazy stream mode when `:into` is omitted and immediate message mode
  when `:into` is provided.
  """
  @spec parse_public_browse_service_types_opts(term()) :: discovery_opts_result()
  def parse_public_browse_service_types_opts(opts) do
    parse_public_browse_domain_if_opts(opts, @public_browse_service_types_keys)
  end

  @doc """
  Validates and normalises public options for `Zeroconf.browse_domains/2`,
  selecting lazy stream mode when `:into` is omitted and immediate message mode
  when `:into` is provided.
  """
  @spec parse_public_browse_domains_opts(term()) :: discovery_opts_result()
  def parse_public_browse_domains_opts(opts) do
    if has_into_opt?(opts) do
      result =
        with {:ok, map} <- parse_known_opts(opts, @public_browse_domains_keys),
             {:ok, parsed_opts} <- parse_browse_domains_fields(map),
             {:ok, pid} <- fetch_and_validate_into(map) do
          {:ok, pid, parsed_opts}
        end

      {:into, result}
    else
      result =
        with {:ok, map} <- parse_known_opts(opts, @public_browse_domains_keys) do
          parse_browse_domains_fields(map)
        end

      {:stream, result}
    end
  end

  @doc """
  Validates and normalises public options for `Zeroconf.watch_record/4`,
  selecting lazy stream mode when `:into` is omitted and immediate message mode
  when `:into` is provided.
  """
  @spec parse_public_watch_record_opts(term()) :: discovery_opts_result()
  def parse_public_watch_record_opts(opts) do
    if has_into_opt?(opts) do
      result =
        with {:ok, map} <- parse_known_opts(opts, @public_watch_record_keys),
             {:ok, parsed_opts} <- parse_watch_record_fields(map),
             {:ok, pid} <- fetch_and_validate_into(map) do
          {:ok, pid, parsed_opts}
        end

      {:into, result}
    else
      result =
        with {:ok, map} <- parse_known_opts(opts, @public_watch_record_keys) do
          parse_watch_record_fields(map)
        end

      {:stream, result}
    end
  end

  @doc """
  Validates and normalises options for `resolve_service` / `resolve_service_meta`.
  """
  @spec parse_resolve_service_opts(term()) :: {:ok, keyword()} | {:error, Error.t()}
  def parse_resolve_service_opts(opts) do
    with {:ok, map} <- parse_known_opts(opts, @resolve_service_keys) do
      timeout = fetch_opt(map, :timeout, @default_timeout)
      family = fetch_opt(map, :family, :any)
      scoped = fetch_opt(map, :scoped, false)

      with :ok <- validate_timeout(timeout),
           :ok <- validate_family(family),
           :ok <- validate_boolean(scoped, :scoped) do
        {:ok, [timeout: timeout, family: family, scoped: scoped]}
      end
    end
  end

  @doc """
  Validates and normalises options for `resolve_host`.
  """
  @spec parse_resolve_host_opts(term()) :: {:ok, keyword()} | {:error, Error.t()}
  def parse_resolve_host_opts(opts) do
    with {:ok, map} <- parse_known_opts(opts, @resolve_host_keys) do
      timeout = fetch_opt(map, :timeout, @default_timeout)
      family = fetch_opt(map, :family, :any)
      interface_index = fetch_opt(map, :interface_index, 0)
      scoped = fetch_opt(map, :scoped, false)

      with :ok <- validate_timeout(timeout),
           :ok <- validate_family(family),
           :ok <- validate_interface_index(interface_index),
           :ok <- validate_boolean(scoped, :scoped) do
        {:ok,
         [timeout: timeout, family: family, interface_index: interface_index, scoped: scoped]}
      end
    end
  end

  @doc """
  Validates and normalises options for `query_record`.
  """
  @spec parse_query_record_opts(term()) :: {:ok, keyword()} | {:error, Error.t()}
  def parse_query_record_opts(opts) do
    with {:ok, map} <- parse_known_opts(opts, @query_record_keys) do
      timeout = fetch_opt(map, :timeout, @default_timeout)
      rr_class = fetch_opt(map, :class, :in)
      interface_index = fetch_opt(map, :interface_index, 0)

      with :ok <- validate_timeout(timeout),
           :ok <- validate_rr_class(rr_class),
           :ok <- validate_interface_index(interface_index) do
        {:ok, [timeout: timeout, class: rr_class, interface_index: interface_index]}
      end
    end
  end

  @doc """
  Validates and normalises options for `resolve_address`.
  """
  @spec parse_resolve_address_opts(term()) :: {:ok, keyword()} | {:error, Error.t()}
  def parse_resolve_address_opts(opts) do
    with {:ok, map} <- parse_known_opts(opts, @resolve_address_keys) do
      timeout = fetch_opt(map, :timeout, @default_timeout)
      interface_index = fetch_opt(map, :interface_index, 0)

      with :ok <- validate_timeout(timeout),
           :ok <- validate_interface_index(interface_index) do
        {:ok, [timeout: timeout, interface_index: interface_index]}
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Struct & scalar validators
  # ---------------------------------------------------------------------------

  @doc """
  Validates the portable fields of a `%Zeroconf.Instance{}`.
  """
  @spec validate_instance(Instance.t()) :: :ok | {:error, Error.t()}
  def validate_instance(%Instance{
        name: name,
        type: type,
        domain: domain,
        interface_index: interface_index
      }) do
    with :ok <- validate_non_empty_binary(name, :name),
         :ok <- validate_non_empty_binary(type, :type),
         :ok <- validate_binary(domain, :domain) do
      validate_interface_index(interface_index)
    end
  end

  @doc """
  Validates a `%Zeroconf.Record{}` for publication (`register_record`).

  Requires a positive uint32 `:ttl` in `1..0xFFFF_FFFF`.
  """
  @spec validate_publish_record(Record.t()) :: :ok | {:error, Error.t()}
  def validate_publish_record(%Record{
        name: name,
        type: rr_type,
        class: rr_class,
        rdata: rdata,
        ttl: ttl,
        interface_index: interface_index
      }) do
    with :ok <- validate_non_empty_binary(name, :name),
         :ok <- validate_rr_type(rr_type),
         :ok <- validate_rr_class(rr_class),
         :ok <- validate_rdata(rdata),
         :ok <- validate_publish_ttl(ttl) do
      validate_interface_index(interface_index)
    end
  end

  @doc """
  Validates a `%Zeroconf.Record{}` for cache reconfirmation (`reconfirm_record`).

  Accepts `ttl: nil` (unknown observed TTL) as well as `0..0xFFFF_FFFF`.
  """
  @spec validate_reconfirm_record(Record.t()) :: :ok | {:error, Error.t()}
  def validate_reconfirm_record(%Record{
        name: name,
        type: rr_type,
        class: rr_class,
        rdata: rdata,
        ttl: ttl,
        interface_index: interface_index
      }) do
    with :ok <- validate_non_empty_binary(name, :name),
         :ok <- validate_rr_type(rr_type),
         :ok <- validate_rr_class(rr_class),
         :ok <- validate_rdata(rdata),
         :ok <- validate_observed_ttl(ttl) do
      validate_interface_index(interface_index)
    end
  end

  @doc """
  Validates that `opts` is a proper keyword list (`[{atom(), term()}]`).
  """
  @spec validate_keyword_list(term()) :: :ok | {:error, Error.t()}
  def validate_keyword_list(opts), do: do_validate_keyword_list(opts, opts)

  @doc """
  Validates that `val` is a non-empty binary.
  """
  @spec validate_non_empty_binary(term(), atom()) :: :ok | {:error, Error.t()}
  def validate_non_empty_binary(val, _key) when is_binary(val) and byte_size(val) > 0, do: :ok
  def validate_non_empty_binary(val, key), do: {:error, Error.new(:invalid_option, {key, val})}

  @doc """
  Validates a base DNS-SD service type passed to `browse_services`.

  Requires a valid UTF-8 string containing exactly two non-empty dot-separated
  labels (with an optional single trailing `"."`, such as `"_http._tcp"`,
  `"_sub._tcp"`, or `"_SuB._udp."`). Rejects 1-label, empty-label, and
  3+-label forms (including `"_admin._http._tcp"`, `"_sub._http._tcp"`, and
  Avahi `"_admin._sub._http._tcp"`), Bonjour `,` syntax, backslashes (`\\`),
  invalid UTF-8, ASCII or Unicode whitespace, and ASCII control bytes. Pass the
  base service type and supply any subtype filter via the portable `:subtype`
  option.
  """
  @spec validate_browse_service_type(term()) :: :ok | {:error, Error.t()}
  def validate_browse_service_type(type) when is_binary(type) and byte_size(type) > 0 do
    if valid_utf8_portable_bytes?(type) and valid_two_label_type?(type, :label1_start) do
      :ok
    else
      {:error, Error.new(:invalid_option, {:type, type})}
    end
  end

  def validate_browse_service_type(other) do
    {:error, Error.new(:invalid_option, {:type, other})}
  end

  @doc """
  Validates a single portable UTF-8 DNS-SD subtype label starting with `"_"`
  (`3..63` bytes, containing no `.`, `,`, `\\`, ASCII or Unicode whitespace, or
  ASCII control bytes).
  """
  @spec validate_subtype(term()) :: :ok | {:error, Error.t()}
  def validate_subtype(subtype) do
    if valid_subtype_label?(subtype) do
      :ok
    else
      {:error, Error.new(:invalid_option, {:subtype, subtype})}
    end
  end

  @doc """
  Validates that `type` and an optional `:subtype` in `parsed_opts` do not form
  the reserved Bonjour service-type enumeration combination (`"_dns-sd._udp"`
  with `subtype: "_services"`, case-insensitively, with or without a trailing
  `"."`).
  """
  @spec validate_browse_service_subtype_pair(String.t(), keyword()) :: :ok | {:error, Error.t()}
  def validate_browse_service_subtype_pair(type, parsed_opts) do
    case fetch_kw_opt(parsed_opts, :subtype) do
      :error ->
        :ok

      {:ok, subtype} ->
        if dns_sd_udp_type?(type) and services_subtype?(subtype) do
          {:error, Error.new(:invalid_option, {:subtype, subtype})}
        else
          :ok
        end
    end
  end

  @doc """
  Validates DNS record RDATA (`is_binary/1` and `byte_size <= 65_535`).
  """
  @spec validate_rdata(term()) :: :ok | {:error, Error.t()}
  def validate_rdata(rdata) when is_binary(rdata) and byte_size(rdata) <= @max_u16, do: :ok

  def validate_rdata(rdata) when is_binary(rdata) do
    {:error, Error.new(:invalid_option, {:rdata, :too_long})}
  end

  def validate_rdata(other) do
    {:error, Error.new(:invalid_option, {:rdata, other})}
  end

  @doc """
  Validates a portable DNS RR type (`:a | :aaaa | :txt | :ptr | :srv | :cname`
  or `1..65_535`).
  """
  @spec validate_rr_type(term()) :: :ok | {:error, Error.t()}
  def validate_rr_type(rr_type) do
    case Record.rr_type_to_code(rr_type) do
      {:ok, _code} -> :ok
      :error -> {:error, Error.new(:invalid_option, {:type, rr_type})}
    end
  end

  @doc """
  Validates a portable DNS RR class (`:in` or `1..65_535`).
  """
  @spec validate_rr_class(term()) :: :ok | {:error, Error.t()}
  def validate_rr_class(rr_class) do
    case Record.rr_class_to_code(rr_class) do
      {:ok, _code} -> :ok
      :error -> {:error, Error.new(:invalid_option, {:class, rr_class})}
    end
  end

  @doc """
  Validates a portable timeout (`:infinity` or `0..0xFFFF_FFFF`).
  """
  @spec validate_timeout(term()) :: :ok | {:error, Error.t()}
  def validate_timeout(:infinity), do: :ok
  def validate_timeout(ms) when is_integer(ms) and ms >= 0 and ms <= @max_u32, do: :ok
  def validate_timeout(other), do: {:error, Error.new(:invalid_option, {:timeout, other})}

  @doc """
  Validates a publication TTL (`1..0xFFFF_FFFF`).
  """
  @spec validate_publish_ttl(term()) :: :ok | {:error, Error.t()}
  def validate_publish_ttl(ttl) when is_integer(ttl) and ttl >= 1 and ttl <= @max_u32, do: :ok
  def validate_publish_ttl(other), do: {:error, Error.new(:invalid_option, {:ttl, other})}

  @doc """
  Validates an observed record TTL (`nil` or `0..0xFFFF_FFFF`).
  """
  @spec validate_observed_ttl(term()) :: :ok | {:error, Error.t()}
  def validate_observed_ttl(nil), do: :ok
  def validate_observed_ttl(ttl) when is_integer(ttl) and ttl >= 0 and ttl <= @max_u32, do: :ok
  def validate_observed_ttl(other), do: {:error, Error.new(:invalid_option, {:ttl, other})}

  @doc """
  Validates a portable network interface index (`0..0xFFFF_FFFF`).
  """
  @spec validate_interface_index(term()) :: :ok | {:error, Error.t()}
  def validate_interface_index(idx) when is_integer(idx) and idx >= 0 and idx <= @max_u32, do: :ok

  def validate_interface_index(other),
    do: {:error, Error.new(:invalid_option, {:interface_index, other})}

  @doc """
  Validates a TCP/UDP port number (`0..65_535`).
  """
  @spec validate_port(term()) :: :ok | {:error, Error.t()}
  def validate_port(port) when is_integer(port) and port >= 0 and port <= @max_u16, do: :ok
  def validate_port(other), do: {:error, Error.new(:invalid_option, {:port, other})}

  @doc """
  Validates an address family (`:any | :inet | :inet6`).
  """
  @spec validate_family(term()) :: :ok | {:error, Error.t()}
  def validate_family(:any), do: :ok
  def validate_family(:inet), do: :ok
  def validate_family(:inet6), do: :ok
  def validate_family(other), do: {:error, Error.new(:invalid_option, {:family, other})}

  # ---------------------------------------------------------------------------
  # Private helpers (plain recursion; Lynx-friendly)
  # ---------------------------------------------------------------------------

  defp parse_browse_domain_if_opts(opts, allowed_keys, caller_pid) do
    with {:ok, map} <- parse_known_opts(opts, allowed_keys),
         {:ok, parsed_opts} <- parse_browse_domain_if_fields(map) do
      owner = fetch_opt(map, :owner, caller_pid)

      with :ok <- validate_owner(owner) do
        {:ok, owner, parsed_opts}
      end
    end
  end

  defp parse_browse_domain_if_stream_opts(opts, allowed_keys) do
    with {:ok, map} <- parse_known_opts(opts, allowed_keys) do
      parse_browse_domain_if_fields(map)
    end
  end

  defp parse_public_browse_domain_if_opts(opts, allowed_keys) do
    if has_into_opt?(opts) do
      result =
        with {:ok, map} <- parse_known_opts(opts, allowed_keys),
             {:ok, parsed_opts} <- parse_browse_domain_if_fields(map),
             {:ok, pid} <- fetch_and_validate_into(map) do
          {:ok, pid, parsed_opts}
        end

      {:into, result}
    else
      result =
        with {:ok, map} <- parse_known_opts(opts, allowed_keys) do
          parse_browse_domain_if_fields(map)
        end

      {:stream, result}
    end
  end

  defp parse_browse_services_fields(map) do
    domain = fetch_opt(map, :domain, "local")
    interface_index = fetch_opt(map, :interface_index, 0)
    timeout = fetch_opt(map, :timeout, :infinity)

    with :ok <- validate_binary(domain, :domain),
         :ok <- validate_interface_index(interface_index),
         :ok <- validate_timeout(timeout) do
      maybe_put_subtype(map, domain, interface_index, timeout)
    end
  end

  defp maybe_put_subtype(map, domain, interface_index, timeout) do
    case Map.fetch(map, :subtype) do
      :error ->
        {:ok, [domain: domain, interface_index: interface_index, timeout: timeout]}

      {:ok, subtype} ->
        with :ok <- validate_subtype(subtype) do
          {:ok,
           [domain: domain, interface_index: interface_index, timeout: timeout, subtype: subtype]}
        end
    end
  end

  defp parse_browse_domain_if_fields(map) do
    domain = fetch_opt(map, :domain, "local")
    interface_index = fetch_opt(map, :interface_index, 0)
    timeout = fetch_opt(map, :timeout, :infinity)

    with :ok <- validate_binary(domain, :domain),
         :ok <- validate_interface_index(interface_index),
         :ok <- validate_timeout(timeout) do
      {:ok, [domain: domain, interface_index: interface_index, timeout: timeout]}
    end
  end

  defp parse_browse_domains_fields(map) do
    domain_type = fetch_opt(map, :type, :browse)
    interface_index = fetch_opt(map, :interface_index, 0)
    timeout = fetch_opt(map, :timeout, :infinity)

    with :ok <- validate_domain_browse_type(domain_type),
         :ok <- validate_interface_index(interface_index),
         :ok <- validate_timeout(timeout) do
      {:ok, [type: domain_type, interface_index: interface_index, timeout: timeout]}
    end
  end

  defp parse_watch_record_fields(map) do
    rr_class = fetch_opt(map, :class, :in)
    interface_index = fetch_opt(map, :interface_index, 0)
    timeout = fetch_opt(map, :timeout, :infinity)

    with :ok <- validate_rr_class(rr_class),
         :ok <- validate_interface_index(interface_index),
         :ok <- validate_timeout(timeout) do
      {:ok, [class: rr_class, interface_index: interface_index, timeout: timeout]}
    end
  end

  defp has_into_opt?([{:into, _val} | _rest]), do: true
  defp has_into_opt?([_head | rest]), do: has_into_opt?(rest)
  defp has_into_opt?(_other), do: false

  defp fetch_and_validate_into(map) do
    case Map.fetch(map, :into) do
      {:ok, pid} when is_pid(pid) -> {:ok, pid}
      {:ok, other} -> {:error, Error.new(:invalid_option, {:into, other})}
      :error -> {:error, Error.new(:invalid_option, {:into, nil})}
    end
  end

  defp parse_known_opts(opts, allowed_keys) do
    with :ok <- do_validate_keyword_list(opts, opts) do
      collect_opts(opts, allowed_keys, %{})
    end
  end

  defp collect_opts([], _allowed, acc), do: {:ok, acc}

  defp collect_opts([{key, val} | rest], allowed, acc) do
    cond do
      not member?(allowed, key) ->
        {:error, Error.new(:invalid_option, {:unknown_option, key})}

      Map.has_key?(acc, key) ->
        {:error, Error.new(:invalid_option, {:duplicate_option, key})}

      true ->
        collect_opts(rest, allowed, Map.put(acc, key, val))
    end
  end

  defp do_validate_keyword_list([], _orig), do: :ok

  defp do_validate_keyword_list([{key, _val} | rest], orig) when is_atom(key) do
    do_validate_keyword_list(rest, orig)
  end

  defp do_validate_keyword_list(_invalid, orig) do
    {:error, Error.new(:invalid_option, {:opts, orig})}
  end

  defp member?([], _target), do: false
  defp member?([head | _rest], target) when head === target, do: true
  defp member?([_head | rest], target), do: member?(rest, target)

  defp fetch_opt(map, key, default) do
    case Map.fetch(map, key) do
      {:ok, val} -> val
      :error -> default
    end
  end

  defp validate_server_name(nil), do: :ok
  defp validate_server_name(name) when is_atom(name) and not is_boolean(name), do: :ok
  defp validate_server_name({:global, _term}), do: :ok

  defp validate_server_name({:via, mod, _term})
       when is_atom(mod) and mod != nil and not is_boolean(mod),
       do: :ok

  defp validate_server_name(other), do: {:error, Error.new(:invalid_option, {:name, other})}

  defp validate_backend(nil, false), do: :ok

  defp validate_backend(backend, _required?)
       when is_atom(backend) and backend != nil and not is_boolean(backend),
       do: :ok

  defp validate_backend(other, _required?),
    do: {:error, Error.new(:invalid_option, {:backend, other})}

  defp validate_backend_opts(backend_opts) do
    case do_validate_keyword_list(backend_opts, backend_opts) do
      :ok -> :ok
      {:error, _err} -> {:error, Error.new(:invalid_option, {:backend_opts, backend_opts})}
    end
  end

  defp validate_binary(val, _key) when is_binary(val), do: :ok
  defp validate_binary(val, key), do: {:error, Error.new(:invalid_option, {key, val})}

  defp validate_optional_binary(nil, _key), do: :ok
  defp validate_optional_binary(val, _key) when is_binary(val), do: :ok
  defp validate_optional_binary(val, key), do: {:error, Error.new(:invalid_option, {key, val})}

  defp validate_boolean(val, _key) when is_boolean(val), do: :ok
  defp validate_boolean(val, key), do: {:error, Error.new(:invalid_option, {key, val})}

  defp validate_owner(pid) when is_pid(pid), do: :ok
  defp validate_owner(other), do: {:error, Error.new(:invalid_option, {:owner, other})}

  defp validate_subtypes(subtypes), do: do_validate_subtypes(subtypes, subtypes)

  defp do_validate_subtypes([], _orig), do: :ok

  defp do_validate_subtypes([subtype | rest], orig) do
    if valid_subtype_label?(subtype) do
      do_validate_subtypes(rest, orig)
    else
      {:error, Error.new(:invalid_option, {:subtypes, orig})}
    end
  end

  defp do_validate_subtypes(_other, orig) do
    {:error, Error.new(:invalid_option, {:subtypes, orig})}
  end

  defp valid_subtype_label?(<<"_", rest::binary>> = label)
       when byte_size(label) >= @min_subtype_bytes and byte_size(label) <= @max_label_bytes do
    valid_utf8_portable_bytes?(rest) and no_dot?(rest)
  end

  defp valid_subtype_label?(_other), do: false

  defp no_dot?(<<>>), do: true
  defp no_dot?(<<?., _rest::binary>>), do: false
  defp no_dot?(<<_byte, rest::binary>>), do: no_dot?(rest)

  defp valid_two_label_type?(<<>>, :label2_body), do: true
  defp valid_two_label_type?(<<?.>>, :label2_body), do: true
  defp valid_two_label_type?(<<>>, _state), do: false

  defp valid_two_label_type?(<<?., rest::binary>>, :label1_body) do
    valid_two_label_type?(rest, :label2_start)
  end

  defp valid_two_label_type?(<<?., _rest::binary>>, _state), do: false

  defp valid_two_label_type?(<<?_, s, u, b>>, :label2_start)
       when (s == ?s or s == ?S) and (u == ?u or u == ?U) and (b == ?b or b == ?B),
       do: false

  defp valid_two_label_type?(<<?_, s, u, b, ?.>>, :label2_start)
       when (s == ?s or s == ?S) and (u == ?u or u == ?U) and (b == ?b or b == ?B),
       do: false

  defp valid_two_label_type?(<<_byte, rest::binary>>, state) do
    valid_two_label_type?(rest, advance_type_label_state(state))
  end

  defp advance_type_label_state(:label1_start), do: :label1_body
  defp advance_type_label_state(:label1_body), do: :label1_body
  defp advance_type_label_state(:label2_start), do: :label2_body
  defp advance_type_label_state(:label2_body), do: :label2_body

  defp valid_utf8_portable_bytes?(<<>>), do: true

  defp valid_utf8_portable_bytes?(<<b1, rest::binary>>) when b1 < 0x80 do
    valid_ascii_portable_byte?(b1) and valid_utf8_portable_bytes?(rest)
  end

  defp valid_utf8_portable_bytes?(<<b1, b2, rest::binary>>) when b1 >= 0xC2 and b1 <= 0xDF do
    valid_utf8_2byte_non_ws?(b1, b2) and valid_utf8_portable_bytes?(rest)
  end

  defp valid_utf8_portable_bytes?(<<b1, b2, b3, rest::binary>>) when b1 >= 0xE0 and b1 <= 0xEF do
    valid_utf8_3byte_non_ws?(b1, b2, b3) and valid_utf8_portable_bytes?(rest)
  end

  defp valid_utf8_portable_bytes?(<<b1, b2, b3, b4, rest::binary>>)
       when b1 >= 0xF0 and b1 <= 0xF4 do
    valid_utf8_4byte?(b1, b2, b3, b4) and valid_utf8_portable_bytes?(rest)
  end

  defp valid_utf8_portable_bytes?(_invalid), do: false

  defp valid_ascii_portable_byte?(b1)
       when b1 <= 0x20 or b1 == 0x7F or b1 == ?, or b1 == ?\\,
       do: false

  defp valid_ascii_portable_byte?(_b1), do: true

  defp valid_utf8_2byte_non_ws?(0xC2, 0x85), do: false
  defp valid_utf8_2byte_non_ws?(0xC2, 0xA0), do: false
  defp valid_utf8_2byte_non_ws?(_b1, b2), do: utf8_cont?(b2)

  defp valid_utf8_3byte_non_ws?(b1, b2, b3) do
    utf8_cont?(b2) and utf8_cont?(b3) and valid_utf8_3byte?(b1, b2) and
      not unicode_whitespace_3byte?(b1, b2, b3)
  end

  defp valid_utf8_4byte?(b1, b2, b3, b4) do
    utf8_cont?(b2) and utf8_cont?(b3) and utf8_cont?(b4) and valid_utf8_4byte_lead?(b1, b2)
  end

  defp utf8_cont?(b), do: b >= 0x80 and b <= 0xBF

  defp valid_utf8_3byte?(0xE0, b2), do: b2 >= 0xA0
  defp valid_utf8_3byte?(0xED, b2), do: b2 <= 0x9F
  defp valid_utf8_3byte?(_b1, _b2), do: true

  defp valid_utf8_4byte_lead?(0xF0, b2), do: b2 >= 0x90
  defp valid_utf8_4byte_lead?(0xF4, b2), do: b2 <= 0x8F
  defp valid_utf8_4byte_lead?(_b1, _b2), do: true

  defp unicode_whitespace_3byte?(0xE1, 0x9A, 0x80), do: true
  defp unicode_whitespace_3byte?(0xE1, 0xA0, 0x8E), do: true
  defp unicode_whitespace_3byte?(0xE2, 0x80, b3) when b3 >= 0x80 and b3 <= 0x8A, do: true
  defp unicode_whitespace_3byte?(0xE2, 0x80, 0xA8), do: true
  defp unicode_whitespace_3byte?(0xE2, 0x80, 0xA9), do: true
  defp unicode_whitespace_3byte?(0xE2, 0x80, 0xAF), do: true
  defp unicode_whitespace_3byte?(0xE2, 0x81, 0x9F), do: true
  defp unicode_whitespace_3byte?(0xE3, 0x80, 0x80), do: true
  defp unicode_whitespace_3byte?(_b1, _b2, _b3), do: false

  defp fetch_kw_opt([], _key), do: :error
  defp fetch_kw_opt([{key, val} | _rest], key), do: {:ok, val}
  defp fetch_kw_opt([_other | rest], key), do: fetch_kw_opt(rest, key)

  defp dns_sd_udp_type?(type) when byte_size(type) == 12 do
    ascii_ieq?(type, "_dns-sd._udp")
  end

  defp dns_sd_udp_type?(type) when byte_size(type) == 13 do
    ascii_ieq?(type, "_dns-sd._udp.")
  end

  defp dns_sd_udp_type?(_other), do: false

  defp services_subtype?(subtype) when byte_size(subtype) == 9 do
    ascii_ieq?(subtype, "_services")
  end

  defp services_subtype?(_other), do: false

  defp ascii_ieq?(<<>>, <<>>), do: true

  defp ascii_ieq?(<<b1, r1::binary>>, <<b2, r2::binary>>) do
    ascii_byte_ieq?(b1, b2) and ascii_ieq?(r1, r2)
  end

  defp ascii_ieq?(_a, _b), do: false

  defp ascii_byte_ieq?(b, b), do: true
  defp ascii_byte_ieq?(b1, b2) when b2 >= ?a and b2 <= ?z and b1 == b2 - 32, do: true
  defp ascii_byte_ieq?(_b1, _b2), do: false

  defp validate_domain_browse_type(:browse), do: :ok
  defp validate_domain_browse_type(:register), do: :ok

  defp validate_domain_browse_type(other),
    do: {:error, Error.new(:invalid_option, {:type, other})}
end
