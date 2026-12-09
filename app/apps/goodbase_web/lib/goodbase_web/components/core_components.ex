defmodule GoodBaseWeb.CoreComponents do
  @moduledoc """
  The base pieces every pattern module builds on: `icon/1`, the `show/2` and
  `hide/2` transitions, and error translation.

  The UI components themselves live in pattern modules under
  `GoodBaseWeb.Components` (`Actions`, `Forms`, `Dialogs`, `Data`, `Status`,
  `Page`), all imported in `GoodBaseWeb.html_helpers/0`. `DESIGN.md` at the
  repository root says where a new component goes.
  """
  use Phoenix.Component

  alias Phoenix.LiveView.JS

  @doc """
  Renders a [Heroicon](https://heroicons.com). This is the only way to
  render an icon.

  Heroicons come in three styles – outline, solid, and mini.
  By default, the outline style is used, but solid and mini may
  be applied by using the `-solid` and `-mini` suffix.

  ## Examples

      <.icon name="hero-x-mark" />
      <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
  """
  attr :name, :string, required: true
  attr :class, :any, default: "size-4"

  def icon(%{name: "hero-" <> _} = assigns) do
    ~H"""
    <span class={[@name, @class]} aria-hidden="true" />
    """
  end

  @doc """
  Shows the element matching `selector` with a fade/scale-in transition.
  It is shown as `display: block`; use `show/3` for an element laid out
  another way, such as a flash (`"flex"`).
  """
  def show(js \\ %JS{}, selector), do: show(js, selector, "block")

  @doc "Shows the element matching `selector` as `display` with a fade/scale-in transition."
  def show(js, selector, display) do
    JS.show(js,
      to: selector,
      display: display,
      time: 150,
      transition:
        {"transition-all ease-out duration-150",
         "opacity-0 translate-y-4 sm:translate-y-0 sm:scale-95",
         "opacity-100 translate-y-0 sm:scale-100"}
    )
  end

  @doc "Hides the element matching `selector` with a fade/scale-out transition."
  def hide(js \\ %JS{}, selector) do
    JS.hide(js,
      to: selector,
      time: 100,
      transition:
        {"transition-all ease-in duration-100", "opacity-100 translate-y-0 sm:scale-100",
         "opacity-0 translate-y-4 sm:translate-y-0 sm:scale-95"}
    )
  end

  @doc """
  Translates an error message using gettext.
  """
  def translate_error({msg, opts}) do
    # When using gettext, we typically pass the strings we want
    # to translate as a static argument:
    #
    #     # Translate the number of files with plural rules
    #     dngettext("errors", "1 file", "%{count} files", count)
    #
    # However the error messages in our forms and APIs are generated
    # dynamically, so we need to translate them by calling Gettext
    # with our gettext backend as first argument. Translations are
    # available in the errors.po file (as we use the "errors" domain).
    if count = opts[:count] do
      Gettext.dngettext(GoodBaseWeb.Gettext, "errors", msg, msg, count, opts)
    else
      Gettext.dgettext(GoodBaseWeb.Gettext, "errors", msg, opts)
    end
  end

  @doc """
  Translates the errors for a field from a keyword list of errors.
  """
  def translate_errors(errors, field) when is_list(errors) do
    for {^field, {msg, opts}} <- errors, do: translate_error({msg, opts})
  end
end
