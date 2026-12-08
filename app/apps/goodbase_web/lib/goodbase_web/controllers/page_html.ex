defmodule GoodBaseWeb.PageHTML do
  @moduledoc """
  Pages rendered by PageController.

  See the `page_html` directory for all templates available.
  """
  use GoodBaseWeb, :html

  embed_templates "page_html/*"
end
