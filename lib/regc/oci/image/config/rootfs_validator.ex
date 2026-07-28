defmodule Regc.Oci.Image.Config.RootfsValidator do
  @moduledoc false

  alias Regc.Oci.{Digest, Error, Reference}
  alias Regc.Oci.Schema.Value

  @spec validate(term(), term(), Reference.t()) :: :ok | {:error, Error.t()}
  def validate(history, rootfs, %Reference{} = reference) do
    with :ok <- validate_history(history, reference),
         :ok <- validate_rootfs(rootfs, reference) do
      :ok
    end
  end

  defp validate_history(nil, _reference), do: :ok

  defp validate_history(history, reference) when is_list(history) do
    history
    |> Enum.reduce_while(:ok, fn entry, :ok ->
      case validate_history_entry(entry) do
        :ok -> {:cont, :ok}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      :ok -> :ok
      :error -> error("image config history contains an invalid entry", reference)
    end
  end

  defp validate_history(_history, reference) do
    error("image config history field must be an array of objects", reference)
  end

  defp validate_history_entry(entry) when is_map(entry) do
    valid? =
      Value.valid?(entry["created"], :optional_timestamp) and
        Value.valid?(entry["author"], :optional_string) and
        Value.valid?(entry["created_by"], :optional_string) and
        Value.valid?(entry["comment"], :optional_string) and
        Value.valid?(entry["empty_layer"], :optional_boolean)

    if valid?, do: :ok, else: :error
  end

  defp validate_history_entry(_entry), do: :error

  defp validate_rootfs(%{"type" => "layers", "diff_ids" => diff_ids}, reference)
       when is_list(diff_ids) do
    case Enum.find(diff_ids, &(not valid_digest?(&1))) do
      nil ->
        :ok

      _invalid ->
        error("image config rootfs diff_ids must contain valid supported digests", reference)
    end
  end

  defp validate_rootfs(rootfs, reference) when is_map(rootfs) do
    error("image config rootfs must have type \"layers\" and a diff_ids array", reference)
  end

  defp validate_rootfs(nil, reference) do
    error("image config rootfs field is required", reference)
  end

  defp validate_rootfs(_rootfs, reference) do
    error("image config rootfs field must be an object", reference)
  end

  defp valid_digest?(digest) when is_binary(digest) do
    match?({:ok, _algorithm, _encoded}, Digest.parse(digest))
  end

  defp valid_digest?(_digest), do: false

  defp error(message, reference) do
    Error.result(:config_decode, :invalid_config, message, reference: reference)
  end
end
