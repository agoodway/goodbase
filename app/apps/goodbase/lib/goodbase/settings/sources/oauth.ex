defmodule GoodBase.Settings.Sources.Oauth do
  @moduledoc "App settings for the OAuth server's dynamic client registration (`GoodBase.Oauth.Registration`)."
  @behaviour GoodBase.Settings.Source

  alias GoodBase.Settings.Setting

  @impl true
  def key, do: "oauth"

  @impl true
  def name, do: "OAuth"

  @impl true
  def description, do: "How MCP clients may register themselves with the OAuth server."

  @impl true
  def settings do
    [
      %Setting{
        key: "oauth:dcr_allow_any_https",
        label: "Allow any HTTPS redirect at registration",
        description:
          "Let dynamic client registration accept any public https:// redirect URI, " <>
            "not only the allowlist. Turn on to let new cloud agents connect without a deploy.",
        type: :boolean,
        default: false,
        config: [:goodbase, GoodBase.Oauth, :dcr_allow_any_https],
        env: "OAUTH_DCR_ALLOW_ANY_HTTPS"
      }
    ]
  end
end
