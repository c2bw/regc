defmodule Regc.Oci.Schema.Value do
  @moduledoc false

  alias Regc.Oci.RFC3339

  @type rule ::
          :optional_boolean
          | :optional_empty_object_map
          | :optional_non_empty_string
          | :optional_non_negative_integer
          | :optional_string
          | :optional_string_list
          | :optional_string_map
          | :optional_timestamp
          | :required_non_empty_string

  @optional_rules [
    :optional_boolean,
    :optional_empty_object_map,
    :optional_non_empty_string,
    :optional_non_negative_integer,
    :optional_string,
    :optional_string_list,
    :optional_string_map,
    :optional_timestamp
  ]

  @spec valid?(term(), rule()) :: boolean()
  def valid?(value, :required_non_empty_string),
    do: is_binary(value) and value != ""

  def valid?(nil, rule) when rule in @optional_rules, do: true

  def valid?(value, :optional_string), do: is_binary(value)
  def valid?(value, :optional_non_empty_string), do: is_binary(value) and value != ""

  def valid?(values, :optional_string_list) when is_list(values),
    do: Enum.all?(values, &is_binary/1)

  def valid?(values, :optional_empty_object_map) when is_map(values) do
    Enum.all?(values, fn {key, value} ->
      is_binary(key) and is_map(value) and map_size(value) == 0
    end)
  end

  def valid?(values, :optional_string_map) when is_map(values) do
    Enum.all?(values, fn {key, value} -> is_binary(key) and is_binary(value) end)
  end

  def valid?(value, :optional_boolean), do: is_boolean(value)

  def valid?(value, :optional_non_negative_integer),
    do: is_integer(value) and value >= 0

  def valid?(value, :optional_timestamp) when is_binary(value), do: RFC3339.valid?(value)
  def valid?(_value, _rule), do: false
end
