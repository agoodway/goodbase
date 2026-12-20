defmodule GoodBase.Webhooks.Encrypted.Binary do
  @moduledoc "An Ecto type for a binary stored encrypted with `GoodBase.Webhooks.Vault`."
  use Cloak.Ecto.Binary, vault: GoodBase.Webhooks.Vault
end
