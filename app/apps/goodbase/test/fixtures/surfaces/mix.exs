defmodule SurfaceFixture.MixProject do
  use Mix.Project

  def project do
    [
      app: :surface_fixture,
      version: "1.1.0",
      description: "Surface fixture",
      package: [
        licenses: ["MIT"],
        links: %{"Source" => "https://example.org"},
        files: ~w(lib mix.exs)
      ],
      deps: []
    ]
  end
end
