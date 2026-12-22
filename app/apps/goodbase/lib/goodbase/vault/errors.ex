defmodule GoodBase.Vault.NoKeyError do
  @moduledoc "Raised or returned when a namespace has no active key, or is not declared."
  defexception [:namespace, :reason]

  @type t :: %__MODULE__{namespace: String.t(), reason: :no_key | :undeclared}

  @impl true
  def message(%{namespace: ns, reason: :undeclared}),
    do: "vault namespace #{inspect(ns)} is not declared"

  def message(%{namespace: ns}),
    do: "vault namespace #{inspect(ns)} has no key, so nothing in it can be encrypted or read"
end

defmodule GoodBase.Vault.DecryptError do
  @moduledoc "Raised or returned when a ciphertext matches no key in its namespace's keyring."
  defexception [:namespace, :reason]

  @type t :: %__MODULE__{namespace: String.t(), reason: :unknown_tag | :invalid}

  @impl true
  def message(%{namespace: ns, reason: :unknown_tag}),
    do: "vault namespace #{inspect(ns)} has no key for this value's tag"

  def message(%{namespace: ns}),
    do: "vault namespace #{inspect(ns)} could not decrypt a value with the key its tag names"
end

defmodule GoodBase.Vault.BootError do
  @moduledoc """
  Raised when keyrings fail validation at boot or reload. `problems` holds
  one line per problem, naming namespaces and env vars, never key material.
  """
  defexception problems: []

  @type t :: %__MODULE__{problems: [String.t()]}

  @impl true
  def message(%{problems: problems}),
    do: Enum.join(["The vault cannot start:" | Enum.map(problems, &("  * " <> &1))], "\n")
end
