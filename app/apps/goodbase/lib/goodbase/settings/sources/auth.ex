defmodule GoodBase.Settings.Sources.Auth do
  @moduledoc """
  Installation-wide authentication settings (`GoodBase.Auth`): login methods
  (email link, password, and any registered `GoodBase.Auth.LoginMethod`
  modules), self-service registration, and email confirmation policy.
  """
  @behaviour GoodBase.Settings.Source

  import Ecto.Query

  alias GoodBase.Accounts.{Scope, User}
  alias GoodBase.Auth
  alias GoodBase.Auth.Catalog, as: AuthCatalog
  alias GoodBase.Repo
  alias GoodBase.Settings.Setting

  @impl true
  def key, do: "auth"

  @impl true
  def name, do: "Authentication"

  @impl true
  def description,
    do: "Login methods offered on the sign-in page, registration access, and email confirmation."

  @impl true
  def settings do
    built_in_login_settings() ++ custom_method_settings() ++ registration_settings()
  end

  @impl true
  def validate(values, %Scope{} = scope) do
    magic_link? = Map.get(values, "auth:magic_link_enabled") == true
    password? = Map.get(values, "auth:password_enabled") == true
    custom? = ready_custom_enabled?(values)

    cond do
      not (magic_link? or password? or custom?) ->
        {:error, "At least one ready login method must remain enabled."}

      password_only?(magic_link?, password?, custom?) and not user_has_password?(scope) ->
        {:error,
         "Set a password in your account settings before disabling email link login, " <>
           "or you will be locked out."}

      true ->
        :ok
    end
  end

  defp ready_custom_enabled?(values) do
    Enum.any?(AuthCatalog.methods(), fn method ->
      Auth.method_ready?(method) and Map.get(values, AuthCatalog.setting_key(method)) == true
    end)
  end

  defp password_only?(false, true, false), do: true
  defp password_only?(_, _, _), do: false

  defp built_in_login_settings do
    [
      %Setting{
        key: "auth:magic_link_enabled",
        group: "Login methods",
        label: "Email link login",
        description: "Allow users to sign in with a one-time emailed login link.",
        type: :boolean,
        default: true,
        config: [:goodbase, GoodBase.Auth, :magic_link_enabled],
        env: "AUTH_MAGIC_LINK_ENABLED"
      },
      %Setting{
        key: "auth:password_enabled",
        group: "Login methods",
        label: "Password login",
        description:
          "Allow users to sign in with an email address and password, manage passwords in settings, and reset forgotten passwords.",
        type: :boolean,
        default: true,
        config: [:goodbase, GoodBase.Auth, :password_enabled],
        env: "AUTH_PASSWORD_ENABLED"
      }
    ]
  end

  defp custom_method_settings do
    Enum.map(AuthCatalog.methods(), fn method ->
      label = method.label()

      base_desc =
        AuthCatalog.call_optional(method, :description, "Allow users to sign in with #{label}.")

      description =
        if Auth.method_ready?(method) do
          base_desc
        else
          base_desc <> " Currently unavailable: runtime configuration is not ready."
        end

      %Setting{
        key: AuthCatalog.setting_key(method),
        group: "Login methods",
        label: label,
        description: description,
        type: :boolean,
        default: AuthCatalog.call_optional(method, :default_enabled?, true),
        config: AuthCatalog.call_optional(method, :config_path, nil),
        env: AuthCatalog.call_optional(method, :env, nil)
      }
    end)
  end

  defp registration_settings do
    [
      %Setting{
        key: "auth:registration_enabled",
        group: "Registration",
        label: "Allow self-service registration",
        description:
          "Show sign-up links and allow new visitors to create an account at /users/register. Turn off for invite-only installations.",
        type: :boolean,
        default: true,
        config: [:goodbase, GoodBase.Auth, :registration_enabled],
        env: "AUTH_REGISTRATION_ENABLED"
      },
      %Setting{
        key: "auth:require_email_confirmation",
        group: "Registration",
        label: "Require email confirmation",
        description:
          "When registering with email and password (email link login disabled), require new users to confirm their email address before logging in. Turn off to sign them in immediately.",
        type: :boolean,
        default: true,
        config: [:goodbase, GoodBase.Auth, :require_email_confirmation],
        env: "AUTH_REQUIRE_EMAIL_CONFIRMATION"
      }
    ]
  end

  defp user_has_password?(%Scope{user: %User{id: user_id} = user}) do
    case Repo.one(from u in User, where: u.id == ^user_id, select: not is_nil(u.hashed_password)) do
      nil -> not is_nil(user.hashed_password)
      has_password? -> has_password?
    end
  end

  defp user_has_password?(_scope), do: false
end
