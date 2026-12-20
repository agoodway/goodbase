defmodule GoodBase.Deploy.Fly.MixProject do
  use Mix.Project

  def project,
    do: [
      app: :goodbase_deploy_fly,
      version: "0.1.0",
      elixir: "~> 1.18",
      deps: [{:goodbase_deploy, path: "../goodbase_deploy"}]
    ]
end
