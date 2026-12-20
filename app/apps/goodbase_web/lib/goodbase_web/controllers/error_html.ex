defmodule GoodBaseWeb.ErrorHTML do
  @moduledoc "Branded error pages that do not expose exception details."
  use GoodBaseWeb, :html

  @doc "Renders a status page for common errors and plain status text otherwise."
  def render(template, _assigns) when template in ~w(403.html 404.html 429.html 500.html) do
    assigns = %{message: Phoenix.Controller.status_message_from_template(template)}

    ~H"""
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <title>{@message} · {GoodBaseWeb.Brand.name()}</title>
        <link rel="stylesheet" href={~p"/assets/css/app.css"} />
      </head>
      <body class="bg-base-100 text-base-content">
        <a href="#main" class="skip-link">Skip to main content</a>
        <main id="main" class="mx-auto max-w-2xl space-y-4 p-6">
          <.header>
            {@message}
            <:subtitle>{GoodBaseWeb.Brand.name()}</:subtitle>
          </.header>
          <.button href="/">Return home</.button>
        </main>
      </body>
    </html>
    """
  end

  def render(template, _assigns), do: Phoenix.Controller.status_message_from_template(template)
end
