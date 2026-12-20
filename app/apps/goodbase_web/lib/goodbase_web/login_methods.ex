defmodule GoodBaseWeb.LoginMethods do
  @moduledoc "Shared login method buttons and custom authentication components."
  use GoodBaseWeb, :html
  alias GoodBase.Auth.Catalog, as: AuthCatalog

  @doc "Renders enabled methods with the current authentication context."
  def buttons(assigns) do
    ~H"""
    <.panel
      :if={@link_methods != []}
      id="pluggable_login_methods"
      title={
        if @magic_link_enabled? or @password_enabled?,
          do: "Other ways to sign in",
          else: "Single sign-on"
      }
      icon="hero-key"
    >
      <div class="space-y-2">
        <.button
          :for={method <- @link_methods}
          id={"login_method_#{method.key()}"}
          href={AuthCatalog.call_optional(method, :login_path, nil)}
          icon={AuthCatalog.call_optional(method, :icon, nil)}
          variant={if !@magic_link_enabled? and !@password_enabled?, do: "primary", else: "soft"}
          class="w-full"
        >
          Continue with {method.label()}
        </.button>
      </div>
    </.panel>

    <%= for {method, {mod, fun}} <- @component_methods do %>
      <div id={"login_method_#{method.key()}"}>
        {apply(mod, fun, [
          %{
            __changed__: nil,
            current_scope: @current_scope,
            reauthenticating?: @reauthenticating?,
            email: @email
          }
        ])}
      </div>
    <% end %>
    """
  end

  @doc "Separates custom components from authentication links."
  @spec split([module()]) :: {list(), list()}
  def split(methods) do
    methods
    |> Enum.reduce({[], []}, &classify_method/2)
    |> then(fn {components, links} -> {Enum.reverse(components), Enum.reverse(links)} end)
  end

  defp classify_method(method, {components, links}) do
    case AuthCatalog.call_optional(method, :component, nil) do
      {mod, fun} when is_atom(mod) and is_atom(fun) ->
        {[{method, {mod, fun}} | components], links}

      nil ->
        if is_binary(AuthCatalog.call_optional(method, :login_path, nil)),
          do: {components, [method | links]},
          else: {components, links}
    end
  end
end
