defmodule GoodBase.Notifications.Source do
  @moduledoc """
  Behaviour for a group of related notification kinds.

  A source's kind names must start with `"<key>:"`. A user app lists its
  sources in `config :goodbase, GoodBase.Notifications, sources: [...]`.

  `render/2` turns a stored notification into what its reader sees. It runs
  each time the notification is listed or emailed, with the reader's scope
  loaded for the notification's account, so it can re-check access: return
  `path: nil` when the reader can no longer open the subject. It must not
  raise on `params` written by an older version of the source.
  """

  alias GoodBase.Accounts.Scope
  alias GoodBase.Notifications.{Kind, Notification}

  @type rendered :: %{title: String.t(), body: String.t() | nil, path: String.t() | nil}

  @doc "Short identifier used as the prefix of every kind name, e.g. `\"members\"`."
  @callback key() :: String.t()

  @doc "Human-readable group heading on the settings page."
  @callback name() :: String.t()

  @doc "The kinds this source declares."
  @callback kinds() :: [Kind.t()]

  @doc "What the reader sees for `notification`."
  @callback render(Notification.t(), Scope.t()) :: rendered()

  @doc "The email subject and text. Optional; defaults to the rendered title, body and link."
  @callback render_email(Notification.t(), Scope.t()) :: %{subject: String.t(), text: String.t()}

  @optional_callbacks render_email: 2
end
