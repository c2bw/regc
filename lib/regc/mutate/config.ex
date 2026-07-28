defmodule Regc.Mutate.Config do
  @moduledoc """
  Immutable OCI/Docker image-config transformations.

  Labels, volumes, exposed ports, and timestamps are changed in the config
  document only. `Regc.Mutate.finalize/2` computes the new config blob
  descriptor and propagates it into the image manifest.
  """

  alias Regc.Mutate
  alias Regc.Mutate.Image

  @timestamp_options [:mode, :base_layers]

  @doc """
  Sets a config label. A `nil` value removes the label.
  """
  @spec put_label(Image.t(), String.t(), String.t() | nil) ::
          {:ok, Image.t()} | {:error, Regc.Error.t()}
  def put_label(%Image{} = mutation, name, value)
      when is_binary(name) and name != "" and
             (is_binary(value) or is_nil(value)) do
    with {:ok, config} <- Mutate.require_config(mutation, :config_label),
         {:ok, runtime} <- runtime_config(config, :config_label) do
      labels = runtime["Labels"] || %{}

      updated_runtime =
        cond do
          is_nil(value) and not Map.has_key?(labels, name) ->
            runtime

          is_nil(value) ->
            Map.put(runtime, "Labels", Map.delete(labels, name))

          true ->
            Map.put(runtime, "Labels", Map.put(labels, name, value))
        end

      updated = put_runtime_config(config, runtime, updated_runtime)

      Mutate.update_config(
        mutation,
        updated,
        :config_label,
        %{name: name, action: if(is_nil(value), do: :delete, else: :set)}
      )
    end
  end

  def put_label(%Image{}, _name, _value) do
    Mutate.error(
      :config_label,
      :invalid_option,
      "label name must be non-empty and value must be a string or nil"
    )
  end

  @doc """
  Removes a config label.
  """
  @spec delete_label(Image.t(), String.t()) ::
          {:ok, Image.t()} | {:error, Regc.Error.t()}
  def delete_label(%Image{} = mutation, name), do: put_label(mutation, name, nil)

  @doc """
  Adds a volume path to the runtime config.
  """
  @spec add_volume(Image.t(), String.t()) ::
          {:ok, Image.t()} | {:error, Regc.Error.t()}
  def add_volume(%Image{} = mutation, path) when is_binary(path) and path != "",
    do: update_empty_object_map(mutation, "Volumes", path, :add, :config_volume)

  def add_volume(%Image{}, _path), do: invalid_map_key(:config_volume, "volume")

  @doc """
  Removes a volume path from the runtime config.
  """
  @spec remove_volume(Image.t(), String.t()) ::
          {:ok, Image.t()} | {:error, Regc.Error.t()}
  def remove_volume(%Image{} = mutation, path) when is_binary(path) and path != "",
    do: update_empty_object_map(mutation, "Volumes", path, :remove, :config_volume)

  def remove_volume(%Image{}, _path), do: invalid_map_key(:config_volume, "volume")

  @doc """
  Adds an exposed-port key such as `"8080"` or `"8080/tcp"`.
  """
  @spec add_exposed_port(Image.t(), String.t()) ::
          {:ok, Image.t()} | {:error, Regc.Error.t()}
  def add_exposed_port(%Image{} = mutation, port) when is_binary(port) and port != "",
    do:
      update_empty_object_map(
        mutation,
        "ExposedPorts",
        port,
        :add,
        :config_exposed_port
      )

  def add_exposed_port(%Image{}, _port),
    do: invalid_map_key(:config_exposed_port, "exposed port")

  @doc """
  Removes an exposed-port key.
  """
  @spec remove_exposed_port(Image.t(), String.t()) ::
          {:ok, Image.t()} | {:error, Regc.Error.t()}
  def remove_exposed_port(%Image{} = mutation, port)
      when is_binary(port) and port != "",
      do:
        update_empty_object_map(
          mutation,
          "ExposedPorts",
          port,
          :remove,
          :config_exposed_port
        )

  def remove_exposed_port(%Image{}, _port),
    do: invalid_map_key(:config_exposed_port, "exposed port")

  @doc """
  Normalizes existing config and history timestamps.

  Options:

    * `:mode` - `:set` replaces every selected timestamp; `:max` only caps
      timestamps after the supplied value (default `:max`).
    * `:base_layers` - leaves history belonging to this many leading non-empty
      base layers unchanged. The top-level config `created` field is still
      normalized (default `0`).

  The timestamp may be a `DateTime` or an RFC 3339 string and is emitted in
  canonical UTC form when a field changes.
  """
  @spec normalize_timestamps(Image.t(), DateTime.t() | String.t(), keyword()) ::
          {:ok, Image.t()} | {:error, Regc.Error.t()}
  def normalize_timestamps(mutation, timestamp, opts \\ [])

  def normalize_timestamps(%Image{} = mutation, timestamp, opts)
      when is_list(opts) do
    normalize_timestamps_as(
      mutation,
      timestamp,
      opts,
      :config_timestamps,
      %{}
    )
  end

  def normalize_timestamps(%Image{}, _timestamp, _opts),
    do: invalid_timestamp_options()

  @doc """
  Reads an RFC 3339 timestamp from a config label and normalizes timestamps.
  """
  @spec normalize_timestamps_from_label(Image.t(), String.t(), keyword()) ::
          {:ok, Image.t()} | {:error, Regc.Error.t()}
  def normalize_timestamps_from_label(mutation, label, opts \\ [])

  def normalize_timestamps_from_label(%Image{} = mutation, label, opts)
      when is_binary(label) and label != "" and is_list(opts) do
    with {:ok, config} <-
           Mutate.require_config(
             mutation,
             :config_timestamps
           ),
         {:ok, runtime} <- runtime_config(config, :config_timestamps),
         value when is_binary(value) <- get_in(runtime, ["Labels", label]) do
      normalize_timestamps_as(
        mutation,
        value,
        opts,
        :config_timestamps,
        %{source_label: label}
      )
    else
      nil ->
        Mutate.error(
          :config_timestamps,
          :label_not_found,
          "timestamp label was not found",
          details: %{label: label}
        )

      {:error, %Regc.Error{}} = failure ->
        failure
    end
  end

  def normalize_timestamps_from_label(%Image{}, _label, _opts) do
    Mutate.error(
      :config_timestamps,
      :invalid_option,
      "timestamp label must be non-empty and options must be a keyword list"
    )
  end

  defp update_empty_object_map(mutation, field, key, action, operation) do
    with {:ok, config} <- Mutate.require_config(mutation, operation),
         {:ok, runtime} <- runtime_config(config, operation) do
      values = runtime[field] || %{}

      updated_runtime =
        case action do
          :add ->
            Map.put(runtime, field, Map.put(values, key, %{}))

          :remove ->
            if Map.has_key?(values, key),
              do: Map.put(runtime, field, Map.delete(values, key)),
              else: runtime
        end

      updated = put_runtime_config(config, runtime, updated_runtime)

      Mutate.update_config(
        mutation,
        updated,
        operation,
        %{name: key, action: action}
      )
    end
  end

  defp runtime_config(%{"config" => nil}, _operation), do: {:ok, %{}}
  defp runtime_config(%{"config" => runtime}, _operation) when is_map(runtime), do: {:ok, runtime}
  defp runtime_config(config, _operation) when not is_map_key(config, "config"), do: {:ok, %{}}

  defp runtime_config(_config, operation) do
    Mutate.error(
      operation,
      :invalid_config,
      "image runtime config must be an object"
    )
  end

  defp put_runtime_config(config, runtime, runtime), do: config
  defp put_runtime_config(config, _runtime, updated), do: Map.put(config, "config", updated)

  defp normalize_timestamps_as(
         mutation,
         timestamp,
         opts,
         operation,
         extra_details
       ) do
    if Keyword.keyword?(opts) do
      {timestamp_opts, unknown_opts} = Keyword.split(opts, @timestamp_options)
      mode = Keyword.get(timestamp_opts, :mode, :max)
      base_layers = Keyword.get(timestamp_opts, :base_layers, 0)

      with :ok <- reject_unknown_timestamp_options(unknown_opts),
           :ok <- validate_timestamp_mode(mode),
           :ok <- validate_base_layers(base_layers),
           {:ok, target} <- parse_timestamp(timestamp, :target),
           {:ok, config} <- Mutate.require_config(mutation, operation),
           {:ok, updated} <-
             update_config_timestamps(
               config,
               target,
               mode,
               base_layers
             ) do
        details =
          Map.merge(
            %{
              timestamp: DateTime.to_iso8601(target),
              mode: mode,
              base_layers: base_layers
            },
            extra_details
          )

        Mutate.update_config(
          mutation,
          updated,
          operation,
          details
        )
      end
    else
      invalid_timestamp_options()
    end
  end

  defp update_config_timestamps(config, target, mode, base_layers) do
    with {:ok, created} <-
           update_timestamp_value(
             config["created"],
             target,
             mode,
             :created
           ),
         history when is_list(history) <- config["history"] || [],
         start_index <- history_start_index(history, base_layers),
         {:ok, history} <-
           update_history_timestamps(
             history,
             start_index,
             target,
             mode
           ) do
      updated =
        config
        |> put_optional_existing("created", created)
        |> put_history_if_present(history)

      {:ok, updated}
    else
      {:error, %Regc.Error{}} = failure ->
        failure

      _invalid ->
        Mutate.error(
          :config_timestamps,
          :invalid_config,
          "image config history must be a list"
        )
    end
  end

  defp update_history_timestamps(history, start_index, target, mode) do
    history
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {entry, index}, {:ok, entries} ->
      if index < start_index do
        {:cont, {:ok, entries ++ [entry]}}
      else
        case update_history_entry(entry, target, mode, index) do
          {:ok, updated} -> {:cont, {:ok, entries ++ [updated]}}
          {:error, %Regc.Error{}} = failure -> {:halt, failure}
        end
      end
    end)
  end

  defp update_history_entry(entry, target, mode, index) when is_map(entry) do
    with {:ok, created} <-
           update_timestamp_value(
             entry["created"],
             target,
             mode,
             {:history, index}
           ) do
      {:ok, put_optional_existing(entry, "created", created)}
    end
  end

  defp update_history_entry(_entry, _target, _mode, index) do
    Mutate.error(
      :config_timestamps,
      :invalid_config,
      "image config history entry is invalid",
      details: %{index: index}
    )
  end

  defp update_timestamp_value(nil, _target, _mode, _field), do: {:ok, nil}

  defp update_timestamp_value(value, target, mode, field) do
    with {:ok, current} <- parse_timestamp(value, field) do
      updated =
        case mode do
          :set -> target
          :max -> if DateTime.compare(current, target) == :gt, do: target, else: current
        end

      if DateTime.compare(updated, current) == :eq,
        do: {:ok, value},
        else: {:ok, DateTime.to_iso8601(updated)}
    end
  end

  defp parse_timestamp(%DateTime{} = timestamp, _field) do
    microseconds = DateTime.to_unix(timestamp, :microsecond)
    {:ok, DateTime.from_unix!(microseconds, :microsecond)}
  end

  defp parse_timestamp(timestamp, field) when is_binary(timestamp) do
    case DateTime.from_iso8601(timestamp) do
      {:ok, parsed, _offset} ->
        {:ok, parsed}

      {:error, reason} ->
        Mutate.error(
          :config_timestamps,
          :invalid_timestamp,
          "timestamp is not valid RFC 3339",
          cause: reason,
          details: %{field: field}
        )
    end
  end

  defp parse_timestamp(_timestamp, field) do
    Mutate.error(
      :config_timestamps,
      :invalid_timestamp,
      "timestamp must be a DateTime or RFC 3339 string",
      details: %{field: field}
    )
  end

  defp history_start_index(_history, 0), do: 0

  defp history_start_index(history, base_layers) do
    history
    |> Enum.with_index()
    |> Enum.reduce_while({0, length(history)}, fn {entry, index}, {layers, fallback} ->
      layers = if entry["empty_layer"] == true, do: layers, else: layers + 1

      if layers == base_layers,
        do: {:halt, {layers, index + 1}},
        else: {:cont, {layers, fallback}}
    end)
    |> elem(1)
  end

  defp put_optional_existing(document, _key, nil), do: document

  defp put_optional_existing(document, key, value) do
    if Map.has_key?(document, key),
      do: Map.put(document, key, value),
      else: document
  end

  defp put_history_if_present(config, history) do
    if Map.has_key?(config, "history"),
      do: Map.put(config, "history", history),
      else: config
  end

  defp reject_unknown_timestamp_options([]), do: :ok

  defp reject_unknown_timestamp_options(options) do
    Mutate.error(
      :config_timestamps,
      :invalid_option,
      "timestamp mutation option is not supported",
      cause: {:invalid_option, options |> Keyword.keys() |> hd()}
    )
  end

  defp validate_timestamp_mode(mode) when mode in [:set, :max], do: :ok
  defp validate_timestamp_mode(_mode), do: invalid_timestamp_options()

  defp validate_base_layers(value) when is_integer(value) and value >= 0, do: :ok
  defp validate_base_layers(_value), do: invalid_timestamp_options()

  defp invalid_timestamp_options do
    Mutate.error(
      :config_timestamps,
      :invalid_option,
      "timestamp mode must be :set or :max and base_layers must be non-negative"
    )
  end

  defp invalid_map_key(operation, name) do
    Mutate.error(
      operation,
      :invalid_option,
      "#{name} must be a non-empty string"
    )
  end
end
