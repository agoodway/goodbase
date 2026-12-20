defmodule GoodBase.Webhooks.Inbound.PluginExtension do
  @moduledoc "Admission validation for transactional inbound webhook capabilities."
  alias GoodBase.Webhooks.Inbound.{Action, Catalog, Handler}

  @doc "Projects validated declarations without exposing executable modules."
  def validate!(_id, declarations) do
    Enum.map(declarations, fn %{id: id, handler: mod, version: version} ->
      metadata = Catalog.validate_handler!(mod)

      if Action.action?(mod) or not function_exported?(mod, :extract_metadata, 2) or
           not function_exported?(mod, :handle_challenge, 3) do
        raise ArgumentError,
              "expected a local inbound handler with metadata and challenge callbacks"
      end

      {kind, options} =
        case Handler.normalize_verifier(metadata.verifier) do
          {:ok, :configurable} -> {:configurable, %{}}
          {:ok, pair} -> pair
        end

      validate_options!(metadata.verifier, options)

      %{
        "id" => id,
        "key" => metadata.key,
        "version" => version,
        "scope" => to_string(metadata.scope),
        "verifier" => to_string(kind),
        "options" => options,
        "sensitive_headers" => metadata.sensitive_headers |> Enum.uniq() |> Enum.sort()
      }
    end)
  end

  defp validate_options!({_kind, opts}, normalized) do
    keys = Keyword.keys(opts)

    unless Enum.uniq(keys) == keys and
             Enum.all?(keys, &Map.has_key?(normalized, Atom.to_string(&1))) do
      raise ArgumentError, "duplicate or unused verifier option"
    end
  end

  defp validate_options!(_, _), do: :ok

  @doc "Checks all owners against each other before the catalog is published."
  defdelegate validate_candidate!(candidate), to: Catalog, as: :validate_owners!
end
