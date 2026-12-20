defmodule GoodBase.SearchExample.Router do
  @moduledoc false
  use GoodBaseWeb.BrowserRouter

  account_scope GoodBase.SearchExample do
    live("/search-example/customers", CustomersLive, :saved)
    live("/search-example/unsaved-customers", CustomersLive, :unsaved)
    live("/search-example/form", FormLive, :index)
  end
end
