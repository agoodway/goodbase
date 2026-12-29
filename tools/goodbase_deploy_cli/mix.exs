defmodule GoodBase.Deploy.CLI.MixProject do
  use Mix.Project

  def application, do: [extra_applications: [:inets, :ssl, :public_key]]

  def project do
    [
      app: :goodbase_deploy_cli,
      version: "0.1.0",
      elixir: "~> 1.18",
      deps: [
        {:goodbase_deploy, path: "../goodbase_deploy"},
        {:goodbase_deploy_fly, path: "../goodbase_deploy_fly"},
        {:goodbase_deploy_ssh, path: "../goodbase_deploy_ssh"}
      ]
    ]
  end
end
