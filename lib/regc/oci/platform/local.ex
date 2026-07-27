defmodule Regc.Oci.Platform.Local do
  @moduledoc false

  @spec detect() :: {String.t(), String.t()}
  def detect do
    {family, _name} = :os.type()

    os =
      case family do
        :win32 -> "windows"
        :unix -> :os.cmd(~c"uname -s") |> to_string() |> String.trim() |> String.downcase()
        other -> to_string(other)
      end

    architecture =
      :erlang.system_info(:system_architecture)
      |> to_string()
      |> String.split("-")
      |> hd()

    {os, architecture}
  end
end
