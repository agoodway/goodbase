defmodule GoodBase.SearchExample.CustomersPage do
  @moduledoc false
  use GoodBase.Views.Page

  @impl true
  def key, do: "search_example_customers"
  @impl true
  def permission, do: nil

  @impl true
  def filters do
    [
      {"status", {:pattern, ~r/\Aeq\.(?:open|closed)\z/}},
      {"tier", {:pattern, ~r/\Aeq\.(?:enterprise|standard)\z/}}
    ]
  end

  @impl true
  def columns, do: ~w(name email status tier)
  @impl true
  def default_columns, do: ~w(name email status tier)
  @impl true
  def required_columns, do: ["name"]
  @impl true
  def sorts, do: ~w(name.asc name.desc newest.desc relevance.desc)
  @impl true
  def text_params, do: [{"q", {:text, 500}}]
  @impl true
  def save_text?, do: true
end
