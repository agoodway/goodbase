# Command palette design

## Intent

Give every signed-in page a ⌘K palette: one list that mixes links (go somewhere), actions (do something) and resources (records found by typing). Goodbase ships the palette and a few entries of its own. A product app built on Goodbase adds its entries without editing an upstream file, because users rebase on upstream and an edited upstream file breaks that.

## Goals

- ⌘K (Ctrl+K off macOS) opens the palette on every signed-in page, under all three layouts (`app`, `dashboard`, `admin`).
- One contract, a provider module, through which a user app adds links, actions and resource search.
- Entries depend on who is asking: the signed-in user, their superadmin flag, and the account they are looking at.
- Goodbase's own entries come through the same contract.

## Non-goals

- A palette for signed-out visitors.
- Steps inside the palette (asking for a name, a confirmation, a second choice). An action that needs input navigates to a page with a form.
- Actions whose effect is in the browser only (such as changing the theme).
- A keyboard shortcut per command, recently used entries, fuzzy ranking.

## Anti-goals

- A user app has to edit a file in `apps/goodbase` or `apps/goodbase_web` to add an entry.
- A provider that raises, hangs or returns junk breaks the palette or the page under it.
- The browser decides what runs. The server never takes a path or an action from the client.
- An entry or a search result from an account the user cannot access is shown.
- A new npm dependency, bundle or external script.

## Constraints

- `apps/goodbase_web` is upstream and stays generic. The dependency runs from the user app to upstream.
- Only `root.html.heex` wraps all three layouts.
- The web app has no npm setup. Client code is `app.js` plus colocated hooks, which `app.js` already loads.
- Colours come from the daisyUI theme tokens in `assets/css/app.css`.

## Approaches

1. **Provider modules, palette rendered on the server (picked).** A behaviour in upstream; the user app implements it and names the module in config. All three kinds of entry are added the same way, permission checks run on the server with the real scope, and user apps write only Elixir. Costs a round trip per search and a small hook for the keyboard.
2. **Config for links and actions, a behaviour only for search.** Follows `:admin_nav`. One config line per link, but two mechanisms, and config entries cannot depend on who is asking. Rejected.
3. **Palette in JavaScript with a JSON search endpoint.** Instant filtering, but user apps extend in JS as well as Elixir, permissions are checked twice, and it adds an API. Rejected.

## Design

### What the user sees

```
┌──────────────────────────────────────────────┐
│ 🔍  ord                                  esc │
├──────────────────────────────────────────────┤
│ GO TO                                        │
│ ▸ Orders                                     │
│ ACTIONS                                      │
│   Create order                               │
│ ORDERS                                       │
│   #1042   Dana Whitfield                     │
│   #1043   Orchard Supply                     │
└──────────────────────────────────────────────┘
```

- ⌘K / Ctrl+K toggles it. Esc or a click outside closes it. Up and Down move the highlight, Enter runs the highlighted entry, and a click runs the clicked one. Closing returns focus to where it was.
- Before typing, it lists every provider's commands, grouped. Typing filters the commands by title and keywords and adds search results under their groups.
- A visible trigger, `Layouts.command_palette_trigger/1` (a search-style button showing the shortcut), sits in the dashboard top bar and the admin nav. A user app's own layout can place it too.
- It is a modal dialog with a combobox and listbox, labelled for screen readers.

### The contract

`GoodBaseWeb.CommandPalette.Provider` is a behaviour with two optional callbacks:

```elixir
@callback commands(Context.t()) :: [Command.t()]
@callback search(query :: String.t(), Context.t()) :: [Command.t()]
```

- `commands/1` is called each time the palette opens. Its entries show before typing and are filtered as the user types.
- `search/2` is called as the user types, with the trimmed query, once it is at least 2 characters long. It returns resources.
- `Context` is a struct: `scope` (the signed-in `GoodBase.Accounts.Scope`) and `account` (the account being viewed, or `nil`). Callbacks take the struct so a field can be added later without changing a provider's function heads.
- `Command` is a struct:
  - `id` (required, unique within its provider), `title` (required).
  - `subtitle`, `group` (a heading; default "Commands"), `icon` (a heroicon name), `keywords` (extra words the filter matches).
  - Exactly one target:
    - `navigate: path` goes to a page in the app.
    - `href: path` with an optional `method` (`:delete` and so on) does a full page request. Sign out uses it.
    - `run: fun` is an action: a function that takes the `Context` and returns `:ok`, `{:ok, message}`, `{:navigate, path}` or `{:error, message}`. The palette closes, shows the message as a toast, and goes to the path when one is given.

A provider returns only what its `Context` may see. It is the one place that check lives.

### Registration

```elixir
config :goodbase_web, :command_palette, providers: [Shop.Palette]
```

- Groups appear in provider order, Goodbase's own first.
- Goodbase's entries are `GoodBaseWeb.CommandPalette.Builtin`, always included and not part of the list, so a user app's list does not have to restate it. `builtin: false` under the same key leaves it out.
- `Builtin` provides: Dashboard, Settings, one "Switch to <account>" per other account the user belongs to, each `:admin_nav` item for superadmins, and Sign out.

### How it runs

- The palette is one LiveView, `GoodBaseWeb.CommandPaletteLive`, rendered sticky from `root.html.heex` when a user is signed in. It reads the user from the session the way other LiveViews do. Sticky keeps it alive across live navigation, and LiveView lets a sticky view send the page to a new address and stay up (`Phoenix.LiveView.Channel.handle_redirect/4` has a branch for it).
- Its hook is colocated. The hook owns the shortcut, the highlight and focus. On open it tells the server two things it reads from the page: the account slug, from a `data-palette-account` attribute the dashboard layout sets, and whether the page has a main LiveView.
- On open, the server resolves the slug with `AccountContext.get_account_for_user_by_slug/2` (no access means `account: nil`), builds the `Context`, and calls every provider's `commands/1`.
- The server holds the list it built. The browser sends back only which entry was chosen, and the server looks it up. A choice it does not hold is ignored.
- For a `navigate` target the palette live-navigates when the page has a main LiveView and does a full redirect when it does not (the controller-rendered home page).
- Each provider's `search/2` runs as its own async task. Results that arrive for a query the user has since changed are dropped. The palette shows at most 8 results per group.
- A `commands/1` or `search/2` call that raises, exits, takes longer than 3 seconds, or returns something that is not a list of well-formed commands contributes nothing and is logged. These are reads, so a late one is killed. The built-in filtering keeps working with whatever the other providers returned.
- A `run` is a write, so it is never cut off. It runs in a supervised task that is not linked to the palette. The palette closes as soon as the entry is chosen and stays usable; the toast or navigation follows when the action returns, however long that takes, and the action finishes even if the user has left the page. A `run` that raises is logged and shows a generic error toast. The moduledoc tells authors this: an action may take as long as it needs, runs once per choice, and is not interrupted.
- An action changes data behind the page. Telling the page to refresh is the action's job (PubSub, or `{:navigate, path}`); the palette does not reload anything.

## Left to the builder

- Module layout under `GoodBaseWeb.CommandPalette`, exact classes, the trigger's look, the debounce (about 150 ms) and the filter's matching rule (case-insensitive, every typed word must match title or keywords).
- How the toast is rendered, reusing `flash/1` from `core_components.ex` if it fits.
- Test shape. It must cover: a test provider added through config contributes all three kinds; an action's four results; a raising and a slow provider; the choice lookup ignoring an unknown id; account resolution refusing a foreign slug; no palette when signed out; `builtin: false`.
- A `command-palette.md` feature file for the `verify-goodbase` skill, and one run of it.
- Documentation of the contract in the behaviour's moduledoc, written for the user-app author.
