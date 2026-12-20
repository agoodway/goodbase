defmodule GoodBase.Auth do
  @moduledoc """
  Installation-wide authentication policy backed by `GoodBase.Settings`
  (`GoodBase.Settings.Sources.Auth`) and pluggable login methods
  (`GoodBase.Auth.LoginMethod`).
  """

  alias GoodBase.Auth.Catalog
  alias GoodBase.Settings

  @doc "Whether email-link (magic link) login is enabled."
  @spec magic_link_enabled?() :: boolean()
  def magic_link_enabled?, do: Settings.get("auth:magic_link_enabled") == true

  @doc "Whether email-and-password login is enabled."
  @spec password_enabled?() :: boolean()
  def password_enabled?, do: Settings.get("auth:password_enabled") == true

  @doc "Whether self-service registration is enabled."
  @spec registration_enabled?() :: boolean()
  def registration_enabled?, do: Settings.get("auth:registration_enabled") == true

  @doc """
  Whether new password registrations must confirm their email before logging in.

  Applies when registering with email and password (magic link disabled).
  Magic-link registration always confirms by email.
  """
  @spec require_email_confirmation?() :: boolean()
  def require_email_confirmation?, do: Settings.get("auth:require_email_confirmation") == true

  @doc """
  Whether self-service email registration can be used right now.

  Requires `registration_enabled?/0` and at least one built-in email login
  method (`magic_link_enabled?/0` or `password_enabled?/0`).
  """
  @spec self_registration_available?() :: boolean()
  def self_registration_available? do
    registration_enabled?() and (magic_link_enabled?() or password_enabled?())
  end

  @doc """
  Whether the pluggable login method with `key` is registered, ready, and
  enabled in app settings.
  """
  @spec method_enabled?(String.t()) :: boolean()
  def method_enabled?(key) when is_binary(key) do
    case Catalog.fetch(key) do
      {:ok, method} -> method_ready?(method) and Settings.get(Catalog.setting_key(key)) == true
      :error -> false
    end
  end

  @doc """
  Enabled, ready pluggable login methods in registration order.

  ## Options

    * `:sudo` - when `true`, includes only methods whose `supports_sudo?/0`
      returns `true` (default `false`).
  """
  @spec enabled_methods(keyword()) :: [module()]
  def enabled_methods(opts \\ []) do
    sudo_only? = Keyword.get(opts, :sudo, false)

    Enum.filter(Catalog.methods(), fn method ->
      method_ready?(method) and
        Settings.get(Catalog.setting_key(method)) == true and
        (not sudo_only? or method_supports_sudo?(method))
    end)
  end

  @doc "Whether `method`'s runtime configuration is ready."
  @spec method_ready?(module()) :: boolean()
  def method_ready?(method), do: Catalog.call_optional(method, :ready?, true) == true

  @doc "Whether `method` can satisfy sudo-mode re-authentication."
  @spec method_supports_sudo?(module()) :: boolean()
  def method_supports_sudo?(method),
    do: Catalog.call_optional(method, :supports_sudo?, true) == true

  @doc "Whether at least one usable login method is currently enabled."
  @spec any_login_method_enabled?() :: boolean()
  def any_login_method_enabled? do
    magic_link_enabled?() or password_enabled?() or enabled_methods() != []
  end
end
