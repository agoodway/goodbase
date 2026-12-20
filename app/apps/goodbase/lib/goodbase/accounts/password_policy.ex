defmodule GoodBase.Accounts.PasswordPolicy do
  @moduledoc "Custom password validation after required-field validation, before hashing."
  alias GoodBase.Accounts.PasswordPolicy.Default
  @doc "Validates the virtual password field before hashing."
  @callback validate(Ecto.Changeset.t(), keyword()) :: Ecto.Changeset.t()
  defp config, do: Application.get_env(:goodbase, __MODULE__, [])
  defp policy, do: Keyword.get(config(), :module, Default)

  @doc "Checks the configured policy module."
  @spec validate!() :: :ok
  def validate!, do: GoodBase.DomainExtensions.validate!([policy()], __MODULE__)

  @doc "Runs the configured password policy."
  @spec validate(Ecto.Changeset.t(), keyword()) :: Ecto.Changeset.t()
  def validate(changeset, opts), do: policy().validate(changeset, Keyword.merge(opts, config()))
end
