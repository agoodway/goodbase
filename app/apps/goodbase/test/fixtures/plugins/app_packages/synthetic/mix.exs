defmodule Proof.MixProject do
  use Mix.Project

  def project do
    [
      app: :compat_proof,
      version: "1.0.0",
      description: "Combined native registration fixture",
      package: [
        licenses: ["MIT"],
        links: %{"Source" => "https://example.invalid"},
        files: ~w(lib mix.exs)
      ],
      deps: [{:goodbase, "~> 0.1.0"}, {:goodbase_web, "~> 0.1.0"}]
    ]
  end
end
