defmodule GoodBase.Runtime.Plugin do
  @moduledoc "Runtime services and the audited production read API."

  alias GoodBase.{Runtime, RuntimeWeb}

  @prefix "/api/v1/runtime/production"

  @doc "Public migrations stay with the existing host repository."
  def manifest do
    %{
      "format" => 1,
      "id" => "goodbase.runtime",
      "version" => to_string(Application.spec(:goodbase_runtime, :vsn)),
      "host_api" => "~> 1.0",
      "requires" => [],
      "handlers" => [],
      "services" => [],
      "schema" => nil
    }
  end

  @doc false
  def handle(_, _, _, _), do: {:error, :unavailable}

  @doc "Keep the observation marker exclusive to development hosts."
  def registrations do
    [
      row(:runtime, %{scope: :node, startup: :required, supervisor: Runtime.Application}),
      row(:permission_feature, %{module: Runtime.Production.Access.Permissions}),
      %{
        kind: :api_router,
        key: "runtime",
        capability: "api",
        owns: true,
        options: %{module: RuntimeWeb.ApiRouter, prefix: @prefix}
      }
    ] ++ head()
  end

  defp head do
    if Runtime.Local.environment() == :dev do
      [row(:root_head, %{module: Runtime.Observation.Views.Head, function: :root_head})]
    else
      []
    end
  end

  defp row(kind, options), do: %{kind: kind, key: "runtime", options: options, capability: nil}
end
