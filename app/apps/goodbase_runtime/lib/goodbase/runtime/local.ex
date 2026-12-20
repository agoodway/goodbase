defmodule GoodBase.Runtime.Local do
  @moduledoc "Host profile shared by the local recorder, identity and tracing services."

  @default Mix.env()

  @doc "The umbrella defaults to its build profile. Releases always use production."
  @spec environment() :: :dev | :test | :prod
  def environment do
    case {System.get_env("RELEASE_NAME"),
          Application.get_env(:goodbase_runtime, :environment, @default)} do
      {nil, mode} when mode in [:dev, :test] -> mode
      _ -> :prod
    end
  end

  @doc "Only development and test hosts may serve local requests."
  @spec build?() :: boolean()
  def build?, do: environment() in [:dev, :test]
end
