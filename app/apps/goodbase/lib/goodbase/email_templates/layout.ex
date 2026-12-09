defmodule GoodBase.EmailTemplates.Layout do
  @moduledoc """
  The HTML layout every HTML email is wrapped in: a Liquid page that outputs
  the template's rendered HTML body with `{{ content }}` (inserted as is)
  and may use `{{ subject }}` (escaped). Superadmins override it at
  `/admin/email-templates/layout`; the override is stored as an
  `GoodBase.EmailTemplates.Override` with key `"layout"`, which no template
  key can be, since template keys hold a `:`.

  The default is `priv/email_templates/layout.html.liquid`.
  """

  alias GoodBase.EmailTemplates.Liquid

  @key "layout"
  @path Path.expand("../../../priv/email_templates/layout.html.liquid", __DIR__)
  @external_resource @path
  @default File.read!(@path)

  @doc "The key of the layout's override row."
  @spec key() :: String.t()
  def key, do: @key

  @doc "The built-in layout source."
  @spec default() :: String.t()
  def default, do: @default

  @doc "The variables a layout gets, besides `content`, with sample values."
  @spec sample() :: map()
  def sample, do: %{"subject" => "Log in instructions"}

  @doc """
  Renders layout `source` around `content` (already rendered HTML) for an
  email with `subject`. Options are those of `Liquid.render/3`.
  """
  @spec render(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, Liquid.code(), String.t()}
  def render(source, content, subject, opts \\ []) do
    opts = Keyword.merge(opts, html: true, raw: %{"content" => content})
    Liquid.render(source, %{"subject" => subject}, opts)
  end

  @doc """
  Why layout `source` cannot be saved, or `nil`: it must render in strict
  mode and output `{{ content }}`.
  """
  @spec error(String.t()) :: String.t() | nil
  def error(source) do
    marker = "email-content-#{System.unique_integer([:positive])}"

    case render(source, marker, sample()["subject"], strict: true) do
      {:ok, output} ->
        if String.contains?(output, marker), do: nil, else: "must output {{ content }}"

      {:error, _code, message} ->
        message
    end
  end
end
