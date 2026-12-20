defmodule GoodBase.Templates.Kind do
  @moduledoc """
  Behaviour for a template kind (medium / output type), such as `"email"`,
  `"sms"`, `"component"`, or a user-app custom kind like `"slack"` or `"push"`.

  Use `use GoodBase.Templates.Kind` to get sensible defaults for all optional
  callbacks. Register custom kinds in `config/user_app.exs`:

      config :goodbase, GoodBase.Templates, kinds: [MyApp.Templates.Kinds.Slack]

  Optional upstream apps register kinds via the keyword-merged
  `config :goodbase, :extra_template_kinds, my_app: [MyApp.Templates.Kinds.Push]`.

  Because `apps/goodbase` must not depend on `apps/goodbase_web`, admin UI hooks
  (`preview_component/0`, `index_panel_component/0`) return `{Module, :function}`
  MFAs invoked only by `goodbase_web`.
  """

  alias GoodBase.Accounts.User
  alias GoodBase.Templates.{Part, Template}

  @type test_action :: %{
          label: String.t(),
          run: (Template.t(), map(), User.t() -> {:ok, String.t()} | {:error, String.t()})
        }

  @doc "Short identifier in lowercase letters, digits, or `_`, e.g. `\"sms\"`."
  @callback key() :: String.t()

  @doc "Singular human-readable label, e.g. `\"SMS\"`."
  @callback label() :: String.t()

  @doc ~s(Plural human-readable label for filter tabs, e.g. `"Emails"` or `"Components"`.)
  @callback plural_label() :: String.t()

  @doc "Short explanation shown in the admin UI."
  @callback description() :: String.t()

  @doc "Heroicon name used in admin UI badges and panels, e.g. `\"hero-envelope\"`."
  @callback icon() :: String.t()

  @doc "Editable parts for `template`, in editing order."
  @callback parts(Template.t()) :: [Part.t()]

  @doc "Optional kind-specific validation run at boot for every template of this kind."
  @callback validate_template(Template.t()) :: :ok | {:error, String.t()}

  @doc """
  Optional post-processing after all parts have rendered (e.g. email layout
  wrapping, Markdown-to-HTML conversion, HTML sanitization).

  Returns `{rendered_map, fallbacks}` where `fallbacks` is a list of
  `{part_atom, error_code_atom}` tuples recorded on fallback.
  """
  @callback post_render(Template.t(), map(), keyword()) :: {map(), [{atom(), atom()}]}

  @doc """
  Optional `{Module, :function}` Phoenix function component rendering the live
  preview panel on `/admin/templates/:key`. Receives `template`, `preview`,
  `changeset`, and `kind`. When `nil`, the admin UI falls back to a generic
  code-block preview of each rendered part.
  """
  @callback preview_component() :: {module(), atom()} | nil

  @doc """
  Optional `{Module, :function}` Phoenix function component rendered above the
  table on `/admin/templates` when this kind is visible (e.g. the email HTML
  layout panel).
  """
  @callback index_panel_component() :: {module(), atom()} | nil

  @doc """
  Optional test action button in the editor (such as `"Send test to me"` for
  email or a user-configured SMS test sender).
  """
  @callback test_action() :: test_action() | nil

  @callback supports_slot?(Template.t()) :: boolean()

  @optional_callbacks [
    supports_slot?: 1,
    description: 0,
    icon: 0,
    validate_template: 1,
    post_render: 3,
    preview_component: 0,
    index_panel_component: 0,
    test_action: 0
  ]

  defmacro __using__(_opts) do
    quote do
      @behaviour GoodBase.Templates.Kind

      @impl true
      def description, do: ""

      @impl true
      def icon, do: "hero-document-text"

      @impl true
      def validate_template(_template), do: :ok

      @impl true
      def post_render(_template, parts, _opts), do: {parts, []}

      @impl true
      def preview_component, do: nil

      @impl true
      def index_panel_component, do: nil

      @impl true
      def test_action, do: nil

      defoverridable description: 0,
                     icon: 0,
                     validate_template: 1,
                     post_render: 3,
                     preview_component: 0,
                     index_panel_component: 0,
                     test_action: 0
    end
  end
end
