defmodule AcmeSettings.MixProject do
  use Mix.Project

  def project do
    [
      app: :acme_settings,
      version: "1.1.0",
      description: "Settings fixture",
      package: [
        licenses: ["MIT"],
        links: %{"Source" => "https://example.org"},
        files: ~w(lib mix.exs)
      ],
      deps: []
    ]
  end
end
