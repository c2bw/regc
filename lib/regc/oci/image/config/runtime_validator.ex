defmodule Regc.Oci.Image.Config.RuntimeValidator do
  @moduledoc false

  alias Regc.Oci.{Error, MediaType, Reference}
  alias Regc.Oci.Schema.Value

  @config_rules [
    {["User", "WorkingDir", "StopSignal"], :optional_string, "a string"},
    {["Env", "Entrypoint", "Cmd"], :optional_string_list, "an array of strings"},
    {["ExposedPorts", "Volumes"], :optional_empty_object_map,
     "an object whose values are empty objects"},
    {["Labels"], :optional_string_map, "an object containing string values"},
    {["ArgsEscaped"], :optional_boolean, "a boolean"}
  ]
  @docker_rules [
    {["Hostname", "Domainname", "Image", "MacAddress"], :optional_string, "a string"},
    {["OnBuild", "Shell"], :optional_string_list, "an array of strings"},
    {[
       "AttachStdin",
       "AttachStdout",
       "AttachStderr",
       "Tty",
       "OpenStdin",
       "StdinOnce",
       "NetworkDisabled"
     ], :optional_boolean, "a boolean"}
  ]
  @healthcheck_rules [
    {["Test"], :optional_string_list, "an array of strings"},
    {["Interval", "Timeout", "StartPeriod", "StartInterval", "Retries"],
     :optional_non_negative_integer, "a non-negative integer"}
  ]

  @spec validate(term(), String.t() | nil, Reference.t()) ::
          :ok | {:error, Error.t()}
  def validate(nil, _media_type, _reference), do: :ok

  def validate(config, media_type, %Reference{} = reference) when is_map(config) do
    with :ok <- validate_rules(config, @config_rules, reference),
         :ok <- validate_docker_config(config, media_type, reference) do
      :ok
    end
  end

  def validate(_config, _media_type, reference) do
    error("image config config field must be an object", reference)
  end

  defp validate_docker_config(config, media_type, reference) do
    if MediaType.docker_config?(media_type) do
      with :ok <- validate_rules(config, @docker_rules, reference),
           :ok <- validate_healthcheck(config["Healthcheck"], reference) do
        :ok
      end
    else
      :ok
    end
  end

  defp validate_healthcheck(nil, _reference), do: :ok

  defp validate_healthcheck(healthcheck, reference) when is_map(healthcheck) do
    validate_rules(healthcheck, @healthcheck_rules, reference, "config.Healthcheck")
  end

  defp validate_healthcheck(_healthcheck, reference) do
    error("image config config.Healthcheck field must be an object", reference)
  end

  defp validate_rules(config, rules, reference, path \\ "config") do
    Enum.reduce_while(rules, :ok, fn {fields, validator, expected}, :ok ->
      case Enum.find(fields, fn field ->
             not Value.valid?(Map.get(config, field), validator)
           end) do
        nil ->
          {:cont, :ok}

        field ->
          {:halt, error("image config #{path}.#{field} field must be #{expected}", reference)}
      end
    end)
  end

  defp error(message, reference) do
    Error.result(:config_decode, :invalid_config, message, reference: reference)
  end
end
