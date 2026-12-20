defmodule GoodBase.Settings.Sources.Storage do
  @moduledoc """
  Installation-wide non-secret settings for `GoodBase.Storage`.

  Provider credentials (`STORAGE_ACCESS_KEY_ID`, `STORAGE_SECRET_ACCESS_KEY`,
  `STORAGE_R2_ACCOUNT_ID`) stay in environment variables read by `runtime.exs`.
  """
  @behaviour GoodBase.Settings.Source

  alias GoodBase.Settings.Setting
  alias GoodBase.Storage.Config

  @provider_options [
    {"Local disk", "local"},
    {"Amazon S3", "s3"},
    {"Cloudflare R2", "r2"},
    {"Tigris", "tigris"},
    {"Custom S3-compatible", "custom"}
  ]

  @impl true
  def header_action_component, do: {GoodBaseWeb.Admin.SettingsLive, :storage_action}

  @impl true
  def key, do: "storage"

  @impl true
  def name, do: "Storage"

  @impl true
  def description,
    do:
      "File storage provider routing, upload size caps, and signed URL expiry. Access keys stay in environment variables."

  @impl true
  def settings do
    [
      %Setting{
        key: "storage:enabled",
        group: "General",
        label: "Enable file uploads",
        description:
          "Allow new file uploads across the application. Existing files stay readable.",
        type: :boolean,
        default: true,
        config: [:goodbase, GoodBase.Storage, :enabled],
        env: "STORAGE_ENABLED"
      },
      %Setting{
        key: "storage:provider",
        group: "General",
        label: "Storage provider",
        description: "Backend used for new uploads. Existing files keep their recorded provider.",
        type: :string,
        default: "local",
        options: @provider_options ++ Enum.sort(Map.keys(Config.custom_backends())),
        config: [:goodbase, GoodBase.Storage, :provider],
        env: "STORAGE_PROVIDER"
      },
      %Setting{
        key: "storage:direct_uploads",
        group: "General",
        label: "Direct-to-cloud uploads",
        description:
          "Upload directly from the browser via presigned PUT on S3, R2, and Tigris. Falls back to server uploads on local disk or for uploaders with transforms.",
        type: :boolean,
        default: true,
        config: [:goodbase, GoodBase.Storage, :direct_uploads],
        env: "STORAGE_DIRECT_UPLOADS"
      },
      %Setting{
        key: "storage:bucket",
        group: "Destination",
        label: "Bucket name",
        description: "Target bucket for S3, R2, Tigris, or custom S3-compatible storage.",
        type: :string,
        default: "",
        allow_blank: true,
        max_length: 255,
        config: [:goodbase, GoodBase.Storage, :bucket],
        env: "STORAGE_BUCKET"
      },
      %Setting{
        key: "storage:region",
        group: "Destination",
        label: "Region",
        description:
          "Use \"auto\" for Cloudflare R2 and Tigris, or an AWS region like \"us-east-1\".",
        type: :string,
        default: "auto",
        max_length: 64,
        config: [:goodbase, GoodBase.Storage, :region],
        env: "STORAGE_REGION"
      },
      %Setting{
        key: "storage:endpoint",
        group: "Destination",
        label: "Custom endpoint",
        description:
          "Optional endpoint URL or host (for example https://t3.storage.dev or http://localhost:9000). Overrides the provider preset host.",
        type: :string,
        default: "",
        allow_blank: true,
        max_length: 255,
        config: [:goodbase, GoodBase.Storage, :endpoint],
        env: "STORAGE_ENDPOINT"
      },
      %Setting{
        key: "storage:public_url",
        group: "Destination",
        label: "Public asset URL",
        description:
          "Optional public CDN, custom domain, or r2.dev base URL used for public files.",
        type: :string,
        default: "",
        allow_blank: true,
        max_length: 255,
        config: [:goodbase, GoodBase.Storage, :public_url],
        env: "STORAGE_PUBLIC_URL"
      },
      %Setting{
        key: "storage:key_prefix",
        group: "Destination",
        label: "Key prefix",
        description: "Optional prefix prepended to every newly generated object key.",
        type: :string,
        default: "",
        allow_blank: true,
        max_length: 120,
        config: [:goodbase, GoodBase.Storage, :key_prefix],
        env: "STORAGE_KEY_PREFIX"
      },
      %Setting{
        key: "storage:path_style",
        group: "Destination",
        label: "Force path-style URLs",
        description:
          "Use host/bucket/key instead of bucket.host/key. Required for MinIO and used automatically for Cloudflare R2.",
        type: :boolean,
        default: false,
        config: [:goodbase, GoodBase.Storage, :path_style],
        env: "STORAGE_PATH_STYLE"
      },
      %Setting{
        key: "storage:max_file_size_mb",
        group: "Limits & expiry",
        label: "Default max file size (MB)",
        description: "Default per-file size limit when an uploader does not set its own.",
        type: :integer,
        default: 25,
        min: 1,
        max: 500,
        config: [:goodbase, GoodBase.Storage, :max_file_size_mb],
        env: "STORAGE_MAX_FILE_SIZE_MB"
      },
      %Setting{
        key: "storage:signed_url_ttl_seconds",
        group: "Limits & expiry",
        label: "Signed download URL TTL (seconds)",
        description:
          "How long private download URLs remain valid. Maximum 7 days (604800 seconds).",
        type: :integer,
        default: 300,
        min: 30,
        max: 604_800,
        config: [:goodbase, GoodBase.Storage, :signed_url_ttl_seconds],
        env: "STORAGE_SIGNED_URL_TTL_SECONDS"
      },
      %Setting{
        key: "storage:upload_url_ttl_seconds",
        group: "Limits & expiry",
        label: "Signed upload URL TTL (seconds)",
        description: "How long browser direct-upload PUT URLs remain valid.",
        type: :integer,
        default: 300,
        min: 30,
        max: 3_600,
        config: [:goodbase, GoodBase.Storage, :upload_url_ttl_seconds],
        env: "STORAGE_UPLOAD_URL_TTL_SECONDS"
      },
      %Setting{
        key: "storage:pending_ttl_hours",
        group: "Limits & expiry",
        label: "Pending upload expiry (hours)",
        description: "Hours before unconfirmed direct uploads are deleted by the cleanup job.",
        type: :integer,
        default: 24,
        min: 1,
        max: 168,
        config: [:goodbase, GoodBase.Storage, :pending_ttl_hours]
      },
      %Setting{
        key: "storage:deleted_retention_days",
        group: "Limits & expiry",
        label: "Deleted file retention (days)",
        description:
          "Grace period before soft-deleted files and their cloud objects are permanently purged. Set to 0 to purge on the next pass.",
        type: :integer,
        default: 7,
        min: 0,
        max: 365,
        config: [:goodbase, GoodBase.Storage, :deleted_retention_days]
      }
    ]
  end
end
