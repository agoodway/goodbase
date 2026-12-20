defmodule GoodBase.Auth.LoginMethod do
  @moduledoc """
  Behaviour for a pluggable login method registered by a user app or optional
  upstream app.

  Register method modules in `config/user_app.exs`:

      config :goodbase, GoodBase.Auth,
        methods: [MyApp.Auth.Google]

  Each registered method automatically appears as a boolean toggle
  (`auth:method_<key>_enabled`) under Authentication at `/admin/settings` and
  participates in cross-setting lockout protection.

  Use `use GoodBase.Auth.LoginMethod` to inherit defaults for the optional
  callbacks. Implement at least one of `login_path/0` (rendered inside a shared
  panel on `/users/log-in`) or `component/0` (`{Module, :function}` invoked by
  `GoodBaseWeb.UserLive.Login` for custom UI such as passkeys or domain SSO).
  """

  @doc "Short identifier used in `auth:method_<key>_enabled`, e.g. `\"google\"`."
  @callback key() :: String.t()

  @doc "Human-readable name shown on `/admin/settings` and the login button."
  @callback label() :: String.t()

  @doc "Description shown under the toggle on `/admin/settings`."
  @callback description() :: String.t()

  @doc "Whether the method is enabled by default when no config or override exists."
  @callback default_enabled?() :: boolean()

  @doc "Optional config path `[app, key | path]` used as the setting's base value."
  @callback config_path() :: [atom()] | nil

  @doc "Optional environment variable that locks the toggle to its configured value."
  @callback env() :: String.t() | nil

  @doc "Optional Heroicon name rendered on the login button for `login_path/0` methods."
  @callback icon() :: String.t() | nil

  @doc """
  Whether runtime configuration (such as OAuth client credentials) is present.

  Methods returning `false` are hidden on `/users/log-in` and do not count as an
  active login method for lockout protection.
  """
  @callback ready?() :: boolean()

  @doc "Whether this method can re-authenticate sudo mode on `/users/log-in`."
  @callback supports_sudo?() :: boolean()

  @doc "Redirect path for simple provider buttons (e.g. `\"/auth/google\"`), or `nil`."
  @callback login_path() :: String.t() | nil

  @doc """
  Optional `{Module, :function}` Phoenix component rendered on `/users/log-in`.

  The component receives `current_scope`, `reauthenticating?`, and `email`.
  """
  @callback component() :: {module(), atom()} | nil

  @doc "Whether to offer this login method during registration."
  @callback show_on_registration?() :: boolean()
  @optional_callbacks show_on_registration?: 0

  @doc false
  defmacro __using__(_opts) do
    quote do
      @behaviour GoodBase.Auth.LoginMethod

      @impl true
      def description, do: "Allow users to sign in with #{label()}."

      @impl true
      def default_enabled?, do: true

      @impl true
      def config_path, do: nil

      @impl true
      def env, do: nil

      @impl true
      def icon, do: nil

      @impl true
      def ready?, do: true

      @impl true
      def supports_sudo?, do: true

      @impl true
      def login_path, do: nil

      @impl true
      def component, do: nil

      @impl true
      def show_on_registration?, do: true

      defoverridable show_on_registration?: 0,
                     description: 0,
                     default_enabled?: 0,
                     config_path: 0,
                     env: 0,
                     icon: 0,
                     ready?: 0,
                     supports_sudo?: 0,
                     login_path: 0,
                     component: 0
    end
  end
end
