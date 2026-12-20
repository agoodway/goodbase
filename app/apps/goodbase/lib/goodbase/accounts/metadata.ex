defmodule GoodBase.Accounts.Metadata do
  @moduledoc "Shared validation for user and account metadata."
  import Ecto.Changeset
  defp validator(key), do: Application.get_env(:goodbase, GoodBase.Accounts, [])[key]

  @doc "Checks the configured metadata validator functions."
  @spec validate!() :: :ok
  def validate! do
    Enum.each([:account_metadata_validator, :user_metadata_validator], &validate_validator!/1)
  end

  defp validate_validator!(key) do
    case validator(key) do
      nil ->
        :ok

      {m, f} when is_atom(m) and is_atom(f) ->
        unless Code.ensure_loaded?(m) and function_exported?(m, f, 1),
          do: raise(ArgumentError, "invalid #{key}")

      _ ->
        raise ArgumentError, "invalid #{key}"
    end
  end

  @doc "Casts metadata and applies the configured validator."
  @spec changeset(struct(), map(), atom()) :: Ecto.Changeset.t()
  def changeset(record, metadata, key) do
    changeset = cast(record, %{metadata: metadata}, [:metadata]) |> validate_required([:metadata])

    case validator(key) do
      nil -> changeset
      {m, f} -> apply(m, f, [changeset])
    end
  end
end
