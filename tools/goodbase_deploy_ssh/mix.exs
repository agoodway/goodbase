defmodule GoodBase.Deploy.SSH.MixProject do
  use Mix.Project

  def project,
    do: [
      app: :goodbase_deploy_ssh,
      version: "0.1.0",
      elixir: "~> 1.18",
      deps: [{:goodbase_deploy, path: "../goodbase_deploy"}],
      test_ignore_filters: [~r{test/support/}]
    ]

  def application, do: [extra_applications: [:crypto]]
end
