[
  import_deps: [:ecto, :ecto_sql, :goodbase],
  subdirectories: ["priv/*/migrations"],
  inputs: ["*.{ex,exs}", "{config,lib,test}/**/*.{ex,exs}"]
]
