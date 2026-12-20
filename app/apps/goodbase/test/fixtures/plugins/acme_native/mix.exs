defmodule AcmeNative.MixProject do
  use Mix.Project

  def project do
    [
      app: :acme_native,
      version: "1.0.0",
      description: "Native fixture",
      package: [
        licenses: ["MIT"],
        links: %{"Source" => "https://example.org"},
        files: ~w(lib assets priv mix.exs)
      ],
      deps: [{:goodbase, "~> 0.1.0"}, {:goodbase_web, "~> 0.1.0"}, {:ecto_evolver, "~> 0.1.0"}]
    ]
  end
end
