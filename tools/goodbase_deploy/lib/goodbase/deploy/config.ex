defmodule GoodBase.Deploy.Config do
  @moduledoc "Allowlisted deployment fields. No provider options are persisted."
  @identity ~w(environment deployment_id generation digest plugin_fingerprint)a
  @artifact ~w(build_id digest plugin_fingerprint migration_plan_digest image revision)a
  def identity, do: @identity
  def artifact, do: @artifact
  def fields, do: Enum.uniq(@identity ++ @artifact)
  def name?(v), do: is_binary(v) and Regex.match?(~r/\A[a-zA-Z0-9][a-zA-Z0-9_.-]{0,127}\z/, v)
  def hash?(v), do: is_binary(v) and Regex.match?(~r/\A[0-9a-f]{64}\z/, v)

  def valid?(%{provider: p, app: a, environment: e, revision: r}) do
    p in [:fly, :ssh] and name?(a) and a != "your-app-name" and name?(e) and name?(r)
  end

  def valid?(_), do: false

  def artifact?(%{
        image: image,
        digest: "sha256:" <> sha = digest,
        build_id: b,
        revision: r,
        plugin_fingerprint: fp,
        migration_plan_digest: plan
      }) do
    name?(b) and name?(r) and hash?(sha) and hash?(fp) and hash?(plan) and is_binary(image) and
      Regex.match?(~r/\A[a-z0-9][a-z0-9.:-]*(?:\/[a-z0-9._-]+)+@sha256:[0-9a-f]{64}\z/, image) and
      String.ends_with?(image, "@" <> digest)
  end

  def artifact?(_), do: false
end
