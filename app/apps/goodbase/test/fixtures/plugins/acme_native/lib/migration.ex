defmodule AcmeNative.Migrations.V01 do
  @moduledoc false
  use EctoEvolver.Version, otp_app: :acme_native, version: "01", sql_path: "plugin/sql/versions"
end

defmodule AcmeNative.Migration do
  @moduledoc false
  use EctoEvolver,
    otp_app: :acme_native,
    default_prefix: "acme_native",
    versions: [AcmeNative.Migrations.V01],
    tracking_object: {:table, "schema_version"}
end
