defmodule AcmeLoyalty.Migrations.V01 do
  @moduledoc false
  use EctoEvolver.Version, otp_app: :acme_loyalty, version: "01", sql_path: "plugin/sql/versions"
end

defmodule AcmeLoyalty.Migrations.V02 do
  @moduledoc false
  use EctoEvolver.Version, otp_app: :acme_loyalty, version: "02", sql_path: "plugin/sql/versions"
end

defmodule AcmeLoyalty.Migration do
  @moduledoc false
  use EctoEvolver,
    otp_app: :acme_loyalty,
    default_prefix: "acme_loyalty",
    versions: [AcmeLoyalty.Migrations.V01, AcmeLoyalty.Migrations.V02],
    tracking_object: {:table, "schema_version"}
end
