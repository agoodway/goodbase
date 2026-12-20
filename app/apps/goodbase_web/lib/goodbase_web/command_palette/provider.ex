defmodule GoodBaseWeb.CommandPalette.Provider do
  @moduledoc """
  Behaviour for adding links, actions, and searchable resources to the ⌘K
  command palette without modifying upstream Goodbase files.

  ## Registering a provider

  Add your provider module(s) in `config/user_app.exs`:

      config :goodbase_web, :command_palette, providers: [MyAppWeb.Palette]

  Goodbase's built-in entries (`GoodBaseWeb.CommandPalette.Builtin`) are always
  included first so your config does not need to repeat them. Set
  `builtin: false` under the same key to omit them:

      config :goodbase_web, :command_palette,
        builtin: false,
        providers: [MyAppWeb.Palette]

  ## Implementing callbacks

  Both callbacks are optional; implement whichever your app needs:

    * `commands/1` is called each time the palette opens. Its entries appear
      immediately before typing and are filtered as the user types (every typed
      word must match `title` or `keywords`, case-insensitively).
    * `search/2` is called with the trimmed query once it is at least 2
      characters long. Each provider's `search/2` runs concurrently in its own
      async task and returns resource matches.

  Both callbacks receive a `%GoodBaseWeb.CommandPalette.Context{}` carrying
  `scope` (the signed-in `GoodBase.Accounts.Scope`, loaded with the viewed
  account when applicable) and `account` (the `GoodBase.Accounts.Account`
  currently being viewed, or `nil`). **Your provider is the single place where
  authorization lives:** return only entries and records that `context.scope`
  is allowed to see or run.

  ## Commands and targets

  Return `%GoodBaseWeb.CommandPalette.Command{}` structs. Each command needs a
  non-empty `:id` (unique within its provider), a non-empty `:title`, and
  **exactly one** target:

    * `navigate: "/path"` — goes to a page in the app (live navigation when a
      main LiveView is active, full redirect on controller-rendered pages).
    * `href: "/path"` (with optional `method: :get | :post | :put | :patch | :delete`)
      — performs a full HTTP request.
    * `run: fn context -> result end` — executes an action on the server and
      returns one of:
      * `:ok`
      * `{:ok, message}` (shows an info toast)
      * `{:navigate, path}` (navigates to `path`)
      * `{:error, message}` (shows an error toast)

  ## Failure isolation and `run` semantics

    * Read callbacks (`commands/1` and `search/2`) have a 3-second budget. A
      read that raises, exits, times out, or returns malformed entries is
      logged, killed if still running, and contributes nothing so other
      providers keep working.
    * Write actions (`run`) are never cut off. When chosen, the palette closes
      immediately and runs the function once in an unlinked supervised task. An
      action may take as long as it needs and finishes even if the user closes
      the palette or leaves the page. If it raises, the error is logged and a
      generic error toast is shown.
    * If an action mutates data shown behind the palette, refreshing the page
      is the action's responsibility (broadcast over PubSub or return
      `{:navigate, path}`).

  ## Example

      defmodule MyAppWeb.Palette do
        @behaviour GoodBaseWeb.CommandPalette.Provider

        alias GoodBaseWeb.CommandPalette.{Command, Context}

        @impl true
        def commands(%Context{account: nil}), do: []

        def commands(%Context{account: account}) do
          [
            %Command{
              id: "orders",
              title: "Orders",
              group: "Go to",
              icon: "hero-shopping-bag-mini",
              keywords: ["sales"],
              navigate: "/dashboard/accounts/\#{account.slug}/orders"
            }
          ]
        end

        @impl true
        def search(_query, %Context{account: nil}), do: []

        def search(query, %Context{scope: scope, account: account}) do
          MyApp.Orders.search(scope, query, limit: 8)
          |> Enum.map(fn order ->
            %Command{
              id: "order-\#{order.id}",
              title: "\#\#{order.number}",
              subtitle: order.customer_name,
              group: "Orders",
              navigate: "/dashboard/accounts/\#{account.slug}/orders/\#{order.id}"
            }
          end)
        end
      end
  """

  alias GoodBaseWeb.CommandPalette.{Command, Context}

  @callback commands(Context.t()) :: [Command.t()]
  @callback search(query :: String.t(), Context.t()) :: [Command.t()]

  @optional_callbacks commands: 1, search: 2
end
