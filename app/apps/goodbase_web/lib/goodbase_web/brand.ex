defmodule GoodBaseWeb.Brand do
  @moduledoc """
  The product's name and mark, shown in the page title, the site-wide top
  bar, the dashboard sidebar, the admin nav and the API reference. A user app
  sets its own in config:

      config :goodbase_web, :brand,
        name: "Acme",
        mark: "AC",
        logo: "/images/logo.svg"

  `mark` is a few letters drawn in a square, used when there is no `logo`.
  `logo` is a path to a static image, drawn at 2rem square in its place.

  Superadmins override `name` and `mark` at `/admin/settings`
  (`GoodBase.Settings.Sources.Brand`).
  """

  @doc "The product name. Default: \"GoodBase\"."
  @spec name() :: String.t()
  def name, do: GoodBase.Settings.get("brand:name")

  @doc "The letters drawn as the mark when there is no logo. Default: \"GB\"."
  @spec mark() :: String.t()
  def mark, do: GoodBase.Settings.get("brand:mark")

  @doc "The path of a static logo image, or nil."
  @spec logo() :: String.t() | nil
  def logo, do: path(:logo)

  @doc "Optional dark theme variant of the logo."
  @spec logo_dark() :: String.t() | nil
  def logo_dark, do: path(:logo_dark)

  @doc "Optional favicon path."
  @spec favicon() :: String.t() | nil
  def favicon, do: path(:favicon)

  @doc "Suffix including any separator, for pages with a title."
  @spec title_suffix() :: String.t()
  def title_suffix,
    do: Application.get_env(:goodbase_web, :brand, [])[:title_suffix] || " · #{name()}"

  defp path(key) do
    case Application.get_env(:goodbase_web, :brand, [])[key] do
      value when is_binary(value) and value != "" -> value
      _other -> nil
    end
  end
end
