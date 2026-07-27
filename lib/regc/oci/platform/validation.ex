defmodule Regc.Oci.Platform.Validation do
  @moduledoc false

  alias Regc.Oci.{Error, Reference}
  alias Regc.Oci.Platform.{Matcher, Parser}

  @spec validate_direct_features(map(), Reference.t()) ::
          :ok | {:error, Error.t()}
  def validate_direct_features(%{features: []}, %Reference{}), do: :ok

  def validate_direct_features(
        %{features: features},
        %Reference{} = reference
      ) do
    Error.result(
      :platform,
      :platform_features_unverifiable,
      "CPU features cannot be verified for a direct image manifest",
      reference: reference,
      details: %{features: features}
    )
  end

  @spec validate_config(map(), map(), Reference.t()) ::
          :ok | {:error, Error.t()}
  def validate_config(config, expected, reference) do
    validate_config(config, expected, reference, :requested)
  end

  @spec validate_config(map(), map(), Reference.t(), :requested | :descriptor) ::
          :ok | {:error, Error.t()}
  def validate_config(
        config,
        expected,
        %Reference{} = reference,
        source
      )
      when is_map(config) and is_map(expected) and source in [:requested, :descriptor] do
    actual = Parser.from_config(config)

    if Matcher.config_matches?(actual, expected) do
      :ok
    else
      Error.result(
        :platform,
        :platform_mismatch,
        mismatch_message(source),
        reference: reference,
        details: %{
          requested: Matcher.details(expected),
          actual: Matcher.details(actual),
          source: source
        }
      )
    end
  end

  defp mismatch_message(:requested),
    do: "image config does not match the requested platform"

  defp mismatch_message(:descriptor),
    do: "image config does not match the selected descriptor platform"
end
