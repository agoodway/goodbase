defmodule GoodBase.Storage.ConfigTest do
  use GoodBase.DataCase, async: false

  alias GoodBase.Storage.Config

  describe "ex_aws_config/1 provider presets" do
    test "resolves Cloudflare R2 endpoint, auto region, and path-style defaults" do
      cfg =
        Config.resolve(
          provider: "r2",
          bucket: "my-r2-bucket",
          region: "auto",
          r2_account_id: "acct123",
          access_key_id: "ak_test",
          secret_access_key: "sk_test"
        )

      assert Config.cloud_provider?(cfg)
      assert Config.path_style?(cfg)
      assert {:ok, ex_aws} = Config.ex_aws_config(cfg)
      assert ex_aws.host == "acct123.r2.cloudflarestorage.com"
      assert ex_aws.scheme == "https://"
      assert ex_aws.region == "auto"
      assert ex_aws.http_client == ExAws.Request.Req
      assert ex_aws.json_codec == Jason
    end

    test "resolves Tigris endpoint with auto region and virtual-host default" do
      cfg =
        Config.resolve(
          provider: "tigris",
          bucket: "my-tigris-bucket",
          region: "auto",
          access_key_id: "ak_test",
          secret_access_key: "sk_test"
        )

      refute Config.path_style?(cfg)
      assert {:ok, ex_aws} = Config.ex_aws_config(cfg)
      assert ex_aws.host == "t3.storage.dev"
      assert ex_aws.scheme == "https://"
      assert ex_aws.region == "auto"
    end

    test "resolves AWS S3 region endpoint and defaults auto region to us-east-1" do
      cfg =
        Config.resolve(
          provider: "s3",
          bucket: "my-s3-bucket",
          region: "auto",
          access_key_id: "ak_test",
          secret_access_key: "sk_test"
        )

      assert {:ok, ex_aws} = Config.ex_aws_config(cfg)
      assert ex_aws.host == "s3.us-east-1.amazonaws.com"
      assert ex_aws.region == "us-east-1"

      eu_cfg =
        Config.resolve(
          provider: "s3",
          bucket: "my-s3-bucket",
          region: "eu-central-1",
          access_key_id: "ak_test",
          secret_access_key: "sk_test"
        )

      assert {:ok, eu_aws} = Config.ex_aws_config(eu_cfg)
      assert eu_aws.host == "s3.eu-central-1.amazonaws.com"
      assert eu_aws.region == "eu-central-1"
    end

    test "parses custom endpoint with scheme and non-default port" do
      cfg =
        Config.resolve(
          provider: "custom",
          bucket: "dev-bucket",
          endpoint: "http://localhost:9000",
          region: "us-east-1",
          path_style: true,
          access_key_id: "minioadmin",
          secret_access_key: "minioadmin"
        )

      assert Config.path_style?(cfg)
      assert {:ok, ex_aws} = Config.ex_aws_config(cfg)
      assert ex_aws.scheme == "http://"
      assert ex_aws.host == "localhost"
      assert ex_aws.port == 9000
    end

    test "reports missing bucket, endpoint, and credentials clearly" do
      assert {:error, :missing_bucket} =
               Config.ex_aws_config(Config.resolve(provider: "s3", bucket: ""))

      assert {:error, :missing_endpoint} =
               Config.ex_aws_config(
                 Config.resolve(
                   provider: "r2",
                   bucket: "b",
                   endpoint: "",
                   r2_account_id: nil,
                   access_key_id: "ak",
                   secret_access_key: "sk"
                 )
               )

      assert {:error, :missing_credentials} =
               Config.ex_aws_config(
                 Config.resolve(
                   provider: "tigris",
                   bucket: "b",
                   access_key_id: nil,
                   secret_access_key: nil
                 )
               )
    end
  end
end
