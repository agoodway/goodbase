[
  import_deps: [:ecto, :ecto_sql],
  locals_without_parens: [access: 2],
  export: [locals_without_parens: [access: 2]],
  subdirectories: ["priv/*/migrations"],
  plugins: [Phoenix.LiveView.HTMLFormatter],
  inputs: ["*.{heex,ex,exs}", "{bench,config,lib,test}/**/*.{heex,ex,exs}", "priv/*/seeds.exs"]
]
