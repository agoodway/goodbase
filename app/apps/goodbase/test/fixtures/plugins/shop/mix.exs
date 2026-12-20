defmodule Shop.MixProject do
  use Mix.Project

  def project do
    [
      app: :shop,
      elixirc_paths: if(Mix.env() == :test, do: ["lib"], else: ["lib", "support"]),
      version: "0.1.0",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      deps: [
        {:goodbase, in_umbrella: true},
        {:acme_loyalty, path: "../../vendor/acme_loyalty"},
        {:acme_settings, path: "../../vendor/acme_settings"}
      ]
    ]
  end
end
