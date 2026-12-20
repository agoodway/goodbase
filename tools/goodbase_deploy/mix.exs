defmodule GoodBase.Deploy.MixProject do
  use Mix.Project

  def project,
    do: [
      app: :goodbase_deploy,
      version: "0.1.0",
      elixir: "~> 1.18",
      deps: [],
      test_ignore_filters: [~r{test/support/}]
    ]

  def application, do: [extra_applications: [:crypto]]
end
