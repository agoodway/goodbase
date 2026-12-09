defmodule GoodBase.Routines do
  @moduledoc """
  Exposes a product's pgflow flows, Jido actions and Jido agents over the
  account MCP endpoint, through nine generic tools.

  Nothing is exposed until the product serves `GoodBase.Routines.MCP.Server`
  (or adds its tool components to its own server) and lists
  `GoodBase.Routines.Permissions` among its features. The "Routines" section
  of the umbrella README covers setup.
  """
end
