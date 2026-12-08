defmodule GoodBaseWeb.Oauth.AuthorizeHTML do
  @moduledoc """
  The page that sends the browser back to the OAuth client.

  A plain `302` would be simpler, but it fails when the authorize request is
  itself reached by the redirect after the log in form: the browser applies the
  `form-action 'self'` policy to every hop of that chain and blocks the one
  that leaves this origin. A page that navigates is not part of the chain.
  """
  use GoodBaseWeb, :html

  embed_templates "authorize_html/*"
end
