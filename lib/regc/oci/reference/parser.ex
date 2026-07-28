defmodule Regc.Oci.Reference.Parser do
  @moduledoc false

  alias Regc.Host, as: HostConfig
  alias Regc.Oci.{Digest, Options}
  alias Regc.Oci.Registry.{Authority, Host}

  @repository_component ~r/\A[a-z0-9]+(?:(?:[._]|__|[-]+)[a-z0-9]+)*\z/
  @tag ~r/\A[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}\z/
  @default_registry "docker.io"
  @official_repository_prefix "library"

  @type fields :: %{
          required(:scheme) => String.t(),
          required(:registry) => String.t(),
          required(:repository) => String.t(),
          required(:tag) => String.t() | nil,
          required(:digest) => String.t() | nil
        }

  @type parse_error :: {:error, atom(), String.t()}

  @spec parse(String.t(), Options.t()) :: {:ok, fields()} | parse_error()
  def parse(input, %Options{} = options) do
    with {:ok, scheme, unqualified, explicit_scheme?} <- split_scheme(input),
         {:ok, name_and_tag, digest} <- split_digest(unqualified),
         name_and_tag <- qualify_name(name_and_tag, explicit_scheme?),
         {:ok, registry, repository, tag} <- split_name(name_and_tag),
         repository <- qualify_repository(registry, repository),
         :ok <- validate_registry(registry),
         :ok <- validate_repository(repository),
         :ok <- validate_tag(tag),
         :ok <- validate_digest(digest),
         :ok <- validate_selector(tag, digest),
         :ok <- validate_scheme(scheme, registry, options) do
      {:ok,
       %{
         scheme: scheme,
         registry: String.downcase(registry),
         repository: repository,
         tag: tag,
         digest: digest
       }}
    end
  end

  defp split_scheme(input) do
    case Regex.run(~r/\A(https?):\/\/(.+)\z/i, input) do
      [_, scheme, rest] -> {:ok, String.downcase(scheme), rest, true}
      nil -> {:ok, "https", input, false}
    end
  end

  defp split_digest(input) do
    case String.split(input, "@") do
      [name] -> {:ok, name, nil}
      [name, digest] when name != "" and digest != "" -> {:ok, name, digest}
      _other -> {:error, :invalid_reference, "reference contains an invalid digest selector"}
    end
  end

  defp qualify_name(name, true), do: name

  defp qualify_name(name, false) do
    case String.split(name, "/") do
      [image] ->
        "#{@default_registry}/#{@official_repository_prefix}/#{image}"

      [first | _rest] ->
        if explicit_registry?(first), do: name, else: "#{@default_registry}/#{name}"
    end
  end

  defp explicit_registry?(component) do
    String.contains?(component, [".", ":"]) or String.downcase(component) == "localhost"
  end

  defp qualify_repository(registry, repository) do
    if String.downcase(registry) in ["docker.io", "index.docker.io"] and
         not String.contains?(repository, "/") do
      "#{@official_repository_prefix}/#{repository}"
    else
      repository
    end
  end

  defp split_name(input) do
    case String.split(input, "/") do
      [registry | repository_parts] when repository_parts != [] ->
        {repository_parts, tag} = take_tag(repository_parts)
        {:ok, registry, Enum.join(repository_parts, "/"), tag}

      _other ->
        {:error, :invalid_reference,
         "a fully qualified registry/repository reference is required"}
    end
  end

  defp take_tag(parts) do
    {leading, [last]} = Enum.split(parts, -1)

    case String.split(last, ":", parts: 2) do
      [name, tag] -> {leading ++ [name], tag}
      [name] -> {leading ++ [name], nil}
    end
  end

  defp validate_registry(registry) do
    case Authority.validate(registry) do
      :ok -> :ok
      {:error, :invalid_authority} -> malformed_registry()
    end
  end

  defp malformed_registry,
    do: {:error, :invalid_reference, "registry is malformed"}

  defp validate_repository(repository) do
    cond do
      repository == "" ->
        {:error, :invalid_reference, "repository cannot be empty"}

      repository != String.downcase(repository) ->
        {:error, :invalid_reference, "repository must be lowercase"}

      Enum.all?(String.split(repository, "/"), &Regex.match?(@repository_component, &1)) ->
        :ok

      true ->
        {:error, :invalid_reference, "repository is malformed"}
    end
  end

  defp validate_tag(nil), do: :ok

  defp validate_tag(tag) do
    if Regex.match?(@tag, tag),
      do: :ok,
      else: {:error, :invalid_reference, "tag is malformed"}
  end

  defp validate_digest(nil), do: :ok

  defp validate_digest(digest) do
    case Digest.parse(digest) do
      {:ok, _algorithm, _encoded} ->
        :ok

      {:error, :unsupported_digest_algorithm} ->
        {:error, :unsupported_digest_algorithm, "digest algorithm is not supported"}

      {:error, :invalid_digest} ->
        {:error, :invalid_reference, "digest is malformed"}
    end
  end

  defp validate_selector(nil, nil),
    do: {:error, :invalid_reference, "reference must include a tag or digest"}

  defp validate_selector(_tag, _digest), do: :ok

  defp validate_scheme("https", _registry, _options), do: :ok

  defp validate_scheme("http", registry, %Options{} = options) do
    if options.allow_insecure or Host.local?(registry) or
         HostConfig.tls_disabled?(options.host_configs, registry),
       do: :ok,
       else: {:error, :invalid_reference, "plain HTTP requires allow_insecure: true"}
  end
end
