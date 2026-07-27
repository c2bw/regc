defmodule Regc.Oci.Image.Config.Validator do
  @moduledoc false

  alias Regc.Oci.{Error, Reference}
  alias Regc.Oci.Image.Config.{RootfsValidator, RuntimeValidator}
  alias Regc.Oci.Schema.Value

  @spec validate(map(), String.t() | nil, Reference.t()) ::
          :ok | {:error, Error.t()}
  def validate(document, media_type, %Reference{} = reference) when is_map(document) do
    with :ok <- validate_required_string(document["architecture"], :architecture, reference),
         :ok <- validate_required_string(document["os"], :os, reference),
         :ok <- validate_optional_string(document["variant"], :variant, reference),
         :ok <- validate_optional_string(document["os.version"], :"os.version", reference),
         :ok <- validate_optional_string_list(document["os.features"], :"os.features", reference),
         :ok <- validate_optional_string(document["author"], :author, reference),
         :ok <- validate_created(document["created"], reference),
         :ok <- RuntimeValidator.validate(document["config"], media_type, reference),
         :ok <- RootfsValidator.validate(document["history"], document["rootfs"], reference) do
      :ok
    end
  end

  defp validate_created(nil, _reference), do: :ok

  defp validate_created(created, reference) do
    if Value.valid?(created, :optional_timestamp),
      do: :ok,
      else: error("image config created field must be an RFC 3339 timestamp", reference)
  end

  defp validate_required_string(value, field, reference) do
    if Value.valid?(value, :required_non_empty_string),
      do: :ok,
      else: error("image config #{field} field must be a non-empty string", reference)
  end

  defp validate_optional_string(value, field, reference) do
    if Value.valid?(value, :optional_non_empty_string),
      do: :ok,
      else: error("image config #{field} field must be a non-empty string", reference)
  end

  defp validate_optional_string_list(values, field, reference) do
    if Value.valid?(values, :optional_string_list),
      do: :ok,
      else: error("image config #{field} field must be an array of strings", reference)
  end

  defp error(message, reference) do
    Error.result(:config_decode, :invalid_config, message, reference: reference)
  end
end
