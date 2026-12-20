defmodule GoodBase.Accounts.PasswordPolicy.Default do
  @moduledoc "Default password length and opt-in character class requirements."
  @behaviour GoodBase.Accounts.PasswordPolicy
  import Ecto.Changeset

  @rules [
    {:require_lowercase, ~r/\p{Ll}/u, "must contain a lowercase letter"},
    {:require_uppercase, ~r/\p{Lu}/u, "must contain an uppercase letter"},
    {:require_digit, ~r/\p{Nd}/u, "must contain a digit"},
    {:require_symbol, ~r/[\p{P}\p{S}]/u, "must contain a symbol"}
  ]

  @impl true
  def validate(changeset, opts) do
    validated =
      validate_length(changeset, :password,
        min: Keyword.get(opts, :min_length, 12),
        max: Keyword.get(opts, :max_length, 72)
      )

    Enum.reduce(@rules, validated, fn {key, regex, message}, acc ->
      if opts[key], do: validate_format(acc, :password, regex, message: message), else: acc
    end)
  end
end
