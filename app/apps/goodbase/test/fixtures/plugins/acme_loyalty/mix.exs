defmodule AcmeLoyalty.MixProject do
  use Mix.Project

  def project do
    [
      app: :acme_loyalty,
      version: "1.1.0",
      description: "Loyalty fixture",
      package: [
        licenses: ["MIT"],
        links: %{"Source" => "https://example.org"},
        files: ~w(lib priv mix.exs)
      ],
      deps: [{:ecto_evolver, "~> 0.1.0"}]
    ]
  end
end
