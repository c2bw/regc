defmodule Regc.Host do
  @moduledoc """
  Per-registry endpoint, TLS, routing, and request-limit configuration.

  Host-map keys are logical registry names. `:hostname` may point that logical
  name at an alias, while `:path_prefix` places the Distribution API below a
  reverse-proxy prefix.
  """

  alias Regc.Oci.Registry.Authority

  @tls_modes [:undefined, :enabled, :insecure, :disabled]

  @enforce_keys [:name]
  defstruct [
    :name,
    :hostname,
    :ca_certfile,
    :client_certfile,
    :client_keyfile,
    :credential_host,
    tls: :undefined,
    path_prefix: "",
    mirrors: [],
    resolved_mirrors: [],
    priority: 0,
    disable_head: false,
    request_rate: 0,
    request_concurrency: 3
  ]

  @type tls_mode :: :undefined | :enabled | :insecure | :disabled
  @type t :: %__MODULE__{
          name: String.t(),
          hostname: String.t(),
          tls: tls_mode(),
          ca_certfile: String.t() | nil,
          client_certfile: String.t() | nil,
          client_keyfile: String.t() | nil,
          credential_host: String.t() | nil,
          path_prefix: String.t(),
          mirrors: [String.t()],
          resolved_mirrors: [t()],
          priority: non_neg_integer(),
          disable_head: boolean(),
          request_rate: number(),
          request_concurrency: pos_integer()
        }

  @spec normalize_all(map()) :: {:ok, %{optional(String.t()) => t()}} | {:error, term()}
  def normalize_all(hosts) when is_map(hosts) do
    Enum.reduce_while(hosts, {:ok, %{}}, fn {name, config}, {:ok, normalized} ->
      case new(name, config) do
        {:ok, host} ->
          {:cont, {:ok, Map.put(normalized, normalize_name(name), host)}}

        {:error, reason} ->
          {:halt, {:error, {:host, name, reason}}}
      end
    end)
  end

  def normalize_all(_hosts), do: {:error, :invalid_hosts}

  @spec new(String.t(), map() | keyword() | t()) :: {:ok, t()} | {:error, term()}
  def new(name, %__MODULE__{} = host) when is_binary(name) do
    validate(%{host | name: normalize_name(name)})
  end

  def new(name, config) when is_binary(name) and (is_map(config) or is_list(config)) do
    config = if is_list(config), do: Map.new(config), else: config
    name = normalize_name(name)

    host = %__MODULE__{
      name: name,
      hostname: value(config, :hostname, "hostname") || default_hostname(name),
      tls: normalize_tls(value(config, :tls, "tls")),
      ca_certfile:
        value(config, :ca_certfile, "ca_certfile") ||
          value(config, :reg_cert, "reg_cert") ||
          value(config, :regcert, "regcert"),
      client_certfile:
        value(config, :client_certfile, "client_certfile") ||
          value(config, :client_cert, "client_cert"),
      client_keyfile:
        value(config, :client_keyfile, "client_keyfile") ||
          value(config, :client_key, "client_key"),
      credential_host: value(config, :credential_host, "credential_host"),
      path_prefix: normalize_path_prefix(value(config, :path_prefix, "path_prefix") || ""),
      mirrors: value(config, :mirrors, "mirrors") || [],
      priority: value(config, :priority, "priority") || 0,
      disable_head: value(config, :disable_head, "disable_head") || false,
      request_rate:
        value(config, :request_rate, "request_rate") ||
          value(config, :req_per_sec, "req_per_sec") || 0,
      request_concurrency:
        value(config, :request_concurrency, "request_concurrency") ||
          value(config, :req_concurrent, "req_concurrent") || 3
    }

    validate(host)
  rescue
    _cause -> {:error, :invalid_host_config}
  end

  def new(_name, _config), do: {:error, :invalid_host_config}

  @doc false
  @spec resolve(Regc.Oci.Reference.t(), map()) ::
          {:ok, Regc.Oci.Reference.t()} | {:error, term()}
  def resolve(%Regc.Oci.Reference{} = reference, hosts) when is_map(hosts) do
    configured =
      Map.get(hosts, normalize_name(reference.registry)) ||
        Map.get(hosts, reference.registry)

    with {:ok, host} <- resolved_host(reference, configured),
         {:ok, mirrors} <- resolve_mirrors(host, hosts) do
      host = %{host | resolved_mirrors: mirrors}
      scheme = if host.tls == :disabled, do: "http", else: "https"

      {:ok,
       %{
         reference
         | scheme: scheme,
           api_registry: host.hostname,
           path_prefix: host.path_prefix,
           host: host
       }}
    end
  end

  def resolve(%Regc.Oci.Reference{} = reference, _hosts),
    do: resolve(reference, %{})

  @doc false
  @spec tls_disabled?(map(), String.t()) :: boolean()
  def tls_disabled?(hosts, registry) when is_map(hosts) do
    case Map.get(hosts, normalize_name(registry)) || Map.get(hosts, registry) do
      %__MODULE__{tls: :disabled} ->
        true

      config when is_map(config) or is_list(config) ->
        match?({:ok, %__MODULE__{tls: :disabled}}, new(registry, config))

      _missing ->
        false
    end
  end

  def tls_disabled?(_hosts, _registry), do: false

  @doc false
  @spec tls_options(t() | nil, String.t()) :: {:ok, keyword()} | {:error, term()}
  def tls_options(%__MODULE__{tls: :insecure} = host, server_name) do
    {:ok,
     [
       verify: :verify_none,
       server_name_indication: String.to_charlist(server_name)
     ] ++ client_certificate_options(host)}
  end

  def tls_options(%__MODULE__{} = host, server_name) do
    with {:ok, cacerts} <- ca_certificates(host) do
      {:ok,
       [
         verify: :verify_peer,
         cacerts: cacerts,
         server_name_indication: String.to_charlist(server_name),
         customize_hostname_check: [
           match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
         ]
       ] ++ client_certificate_options(host)}
    end
  end

  def tls_options(nil, server_name) do
    tls_options(
      %__MODULE__{name: server_name, hostname: server_name, tls: :enabled},
      server_name
    )
  end

  @doc false
  def default_hostname(name) when name in ["docker.io", "index.docker.io"],
    do: "registry-1.docker.io"

  def default_hostname(name), do: name

  @doc false
  def credential_name(%Regc.Oci.Reference{
        host: %__MODULE__{credential_host: credential_host}
      })
      when is_binary(credential_host) and credential_host != "",
      do: credential_host

  def credential_name(%Regc.Oci.Reference{host: %__MODULE__{name: name}}),
    do: name

  def credential_name(%Regc.Oci.Reference{registry: registry}), do: registry

  @doc false
  @spec endpoint_config(map(), URI.t()) :: t() | nil
  def endpoint_config(hosts, %URI{scheme: scheme, host: hostname, port: port})
      when is_map(hosts) and is_binary(scheme) and is_binary(hostname) do
    authority =
      if port in [nil, URI.default_port(scheme)],
        do: String.downcase(hostname),
        else: "#{String.downcase(hostname)}:#{port}"

    Enum.find_value(hosts, fn {name, host} ->
      if normalize_name(name) == authority or
           String.downcase(host.hostname) == authority do
        tls =
          if host.tls == :undefined,
            do: if(scheme == "http", do: :disabled, else: :enabled),
            else: host.tls

        %{host | tls: tls}
      end
    end)
  end

  def endpoint_config(_hosts, _uri), do: nil

  defp resolved_host(reference, nil) do
    tls = if reference.scheme == "http", do: :disabled, else: :enabled

    {:ok,
     %__MODULE__{
       name: normalize_name(reference.registry),
       hostname: default_hostname(normalize_name(reference.registry)),
       tls: tls
     }}
  end

  defp resolved_host(reference, %__MODULE__{} = configured) do
    effective_tls =
      if configured.tls == :undefined,
        do: if(reference.scheme == "http", do: :disabled, else: :enabled),
        else: configured.tls

    {:ok, %{configured | tls: effective_tls}}
  end

  defp resolved_host(reference, configured) do
    with {:ok, host} <- new(reference.registry, configured) do
      resolved_host(reference, host)
    end
  end

  defp resolve_mirrors(%__MODULE__{mirrors: mirrors, name: name}, hosts) do
    mirrors
    |> Enum.uniq()
    |> Enum.reduce_while({:ok, []}, fn mirror_name, {:ok, resolved} ->
      if normalize_name(mirror_name) == name do
        {:halt, {:error, :mirror_cycle}}
      else
        configured =
          Map.get(hosts, normalize_name(mirror_name)) ||
            Map.get(hosts, mirror_name)

        synthetic = %Regc.Oci.Reference{
          scheme: "https",
          registry: mirror_name,
          repository: "_mirror",
          original: mirror_name
        }

        case resolved_host(synthetic, configured) do
          {:ok, host} -> {:cont, {:ok, [host | resolved]}}
          {:error, reason} -> {:halt, {:error, {:mirror, mirror_name, reason}}}
        end
      end
    end)
    |> case do
      {:ok, resolved} ->
        {:ok,
         resolved
         |> Enum.reverse()
         |> Enum.sort_by(& &1.priority, :desc)}

      {:error, _reason} = error ->
        error
    end
  end

  defp validate(%__MODULE__{} = host) do
    cond do
      Authority.validate(host.name) != :ok ->
        {:error, :invalid_name}

      Authority.validate(host.hostname) != :ok ->
        {:error, :invalid_hostname}

      host.tls not in @tls_modes ->
        {:error, :invalid_tls}

      not optional_path?(host.ca_certfile) ->
        {:error, :invalid_ca_certfile}

      not optional_path?(host.client_certfile) ->
        {:error, :invalid_client_certfile}

      not optional_path?(host.client_keyfile) ->
        {:error, :invalid_client_keyfile}

      present?(host.client_certfile) != present?(host.client_keyfile) ->
        {:error, :incomplete_client_certificate}

      not optional_path?(host.credential_host) ->
        {:error, :invalid_credential_host}

      not valid_path_prefix?(host.path_prefix) ->
        {:error, :invalid_path_prefix}

      not valid_mirrors?(host.mirrors) ->
        {:error, :invalid_mirrors}

      not is_integer(host.priority) or host.priority < 0 ->
        {:error, :invalid_priority}

      not is_boolean(host.disable_head) ->
        {:error, :invalid_disable_head}

      not is_number(host.request_rate) or host.request_rate < 0 ->
        {:error, :invalid_request_rate}

      not is_integer(host.request_concurrency) or host.request_concurrency <= 0 ->
        {:error, :invalid_request_concurrency}

      true ->
        {:ok, host}
    end
  end

  defp normalize_tls(nil), do: :undefined
  defp normalize_tls(""), do: :undefined
  defp normalize_tls(value) when value in @tls_modes, do: value
  defp normalize_tls("enabled"), do: :enabled
  defp normalize_tls("insecure"), do: :insecure
  defp normalize_tls("disabled"), do: :disabled
  defp normalize_tls(_value), do: :invalid

  defp normalize_name(name), do: String.downcase(name)

  defp normalize_path_prefix(""), do: ""

  defp normalize_path_prefix(prefix) when is_binary(prefix) do
    case prefix |> String.trim() |> String.trim("/") do
      "" -> ""
      trimmed -> "/" <> trimmed
    end
  end

  defp normalize_path_prefix(_prefix), do: :invalid

  defp valid_path_prefix?(""), do: true

  defp valid_path_prefix?(prefix) when is_binary(prefix) do
    String.starts_with?(prefix, "/") and
      Enum.all?(String.split(prefix, "/", trim: true), fn segment ->
        segment not in [".", ".."] and Regex.match?(~r/\A[A-Za-z0-9._~-]+\z/, segment)
      end)
  end

  defp valid_path_prefix?(_prefix), do: false

  defp valid_mirrors?(mirrors) when is_list(mirrors) do
    Enum.all?(mirrors, fn mirror ->
      is_binary(mirror) and Authority.validate(mirror) == :ok
    end)
  end

  defp valid_mirrors?(_mirrors), do: false

  defp optional_path?(nil), do: true
  defp optional_path?(path), do: is_binary(path) and path != ""
  defp present?(value), do: is_binary(value) and value != ""

  defp ca_certificates(%__MODULE__{ca_certfile: nil}),
    do: {:ok, :public_key.cacerts_get()}

  defp ca_certificates(%__MODULE__{ca_certfile: path}) do
    with {:ok, pem} <- File.read(path),
         certificates when certificates != [] <-
           pem
           |> :public_key.pem_decode()
           |> Enum.flat_map(fn
             {:Certificate, der, _encryption} -> [der]
             _entry -> []
           end) do
      {:ok, :public_key.cacerts_get() ++ certificates}
    else
      {:error, reason} -> {:error, {:tls_config, {:ca_certfile, reason}}}
      [] -> {:error, {:tls_config, :invalid_ca_certfile}}
    end
  rescue
    cause -> {:error, {:tls_config, cause}}
  end

  defp client_certificate_options(%__MODULE__{
         client_certfile: certfile,
         client_keyfile: keyfile
       })
       when is_binary(certfile) and is_binary(keyfile) do
    [
      certfile: String.to_charlist(certfile),
      keyfile: String.to_charlist(keyfile)
    ]
  end

  defp client_certificate_options(_host), do: []

  defp value(map, atom_key, string_key),
    do: Map.get(map, atom_key, Map.get(map, string_key))
end
