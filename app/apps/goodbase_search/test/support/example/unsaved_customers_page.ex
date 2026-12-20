defmodule GoodBase.SearchExample.UnsavedCustomersPage do
  @moduledoc false
  use GoodBase.Views.Page

  alias GoodBase.SearchExample.CustomersPage

  @impl true
  def key, do: "search_example_customers_unsaved"
  @impl true
  def permission, do: nil
  @impl true
  defdelegate filters, to: CustomersPage
  @impl true
  defdelegate columns, to: CustomersPage
  @impl true
  defdelegate default_columns, to: CustomersPage
  @impl true
  defdelegate required_columns, to: CustomersPage
  @impl true
  defdelegate sorts, to: CustomersPage
  @impl true
  def text_params, do: [{"q", {:text, 500}}]
end
