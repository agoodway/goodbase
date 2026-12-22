defmodule GoodBase.Vault.NamespaceTest do
  use ExUnit.Case, async: true

  alias GoodBase.Vault.Namespace

  doctest Namespace

  test "an ID needs an owner segment and a name, in plugin-ID characters" do
    for id <- ["webhooks.signing_secrets", "acme.account.tokens", "my-plugin.keys_2"],
        do: assert(Namespace.valid_id?(id), id)

    for id <- [
          "webhooks",
          "Webhooks.secrets",
          "1app.keys",
          "app..keys",
          "app.keys.",
          "app.k ey",
          nil
        ],
        do: refute(Namespace.valid_id?(id), inspect(id))

    long = "a." <> String.duplicate("b", 126)
    assert Namespace.valid_id?(long)
    refute Namespace.valid_id?(long <> "b")
  end

  test "hyphens and dots map to distinct env name characters" do
    assert Namespace.dedicated_env("my-plugin.api_keys") ==
             {"GOODBASE_VAULT_KEY_MY_PLUGIN__API_KEYS",
              "GOODBASE_VAULT_KEY_MY_PLUGIN__API_KEYS_PREVIOUS"}
  end
end
