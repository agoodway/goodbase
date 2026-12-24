defmodule Mix.Tasks.Goodbase.Payments.Stripe.Listen do
  @shortdoc "Forwards Stripe CLI events to the local Stripe inbound endpoint"
  @moduledoc """
  Forwards Stripe events to this installation's Stripe inbound webhook
  endpoint through the Stripe CLI, so local development never needs the CLI's
  `whsec_` secret pasted into `/admin/inbound-webhooks`.

      mix goodbase.payments.stripe.listen [--as EMAIL]

  The task:

    1. Checks the receiver plug and reads the CLI secret with `stripe listen --print-secret`.
    2. Finds the enabled installation-wide inbound endpoint with handler
       `"stripe"`, or creates one named "Stripe".
    3. Stores that secret on the endpoint, with no overlap for the old one,
       only when it differs from the stored secret.
    4. Runs `stripe listen --forward-thin-to <endpoint URL> --thin-events "*"`
       in the foreground until you stop it.

  Changes run as the superadmin named by `--as`. Without `--as`, the task uses
  the installation's only superadmin and refuses when there are several.
  Requires Stripe CLI v1.51.0 or newer, logged in with `stripe login`.
  """
  use Mix.Task

  import Ecto.Query

  alias GoodBase.Accounts
  alias GoodBase.Accounts.{Scope, User}
  alias GoodBase.Repo
  alias GoodBase.Webhooks.Inbound
  alias GoodBase.Webhooks.Inbound.Endpoint

  @requirements ["app.start"]
  @min_version "1.51.0"

  @impl Mix.Task
  def run(args) do
    {opts, _rest} = OptionParser.parse!(args, strict: [as: :string])
    runner = Application.get_env(:goodbase_payments, __MODULE__, [])[:runner] || (&System.cmd/3)

    check_cli!(runner)
    scope = superadmin_scope!(opts[:as])

    unless GoodBaseWeb.WebhookReceiver.plug() do
      Mix.raise(
        "Configure :goodbase_web, :webhook_receiver_plug before forwarding Stripe events."
      )
    end

    secret = print_secret!(runner)
    endpoint = find_or_create_endpoint!(scope)
    sync_secret!(scope, endpoint, secret)

    url = Inbound.endpoint_url(endpoint)
    Mix.shell().info("Forwarding Stripe events to #{url}")

    case runner.("stripe", ["listen", "--forward-thin-to", url, "--thin-events", "*"],
           into: %GoodBase.Payments.Stripe.ListenOutput{},
           stderr_to_stdout: true
         ) do
      {_output, 0} -> :ok
      {_output, status} -> Mix.raise("stripe listen exited with status #{status}")
    end
  end

  defp check_cli!(runner) do
    {output, status} = cmd(runner, ["version"])
    version = Regex.run(~r/\d+\.\d+\.\d+/, output)

    cond do
      status != 0 or version == nil ->
        Mix.raise("Could not read the Stripe CLI version from `stripe version`: #{output}")

      Version.compare(hd(version), @min_version) == :lt ->
        Mix.raise(
          "Stripe CLI v#{hd(version)} is too old; this task needs v#{@min_version} or newer " <>
            "for --forward-thin-to. Upgrade it: https://docs.stripe.com/stripe-cli"
        )

      true ->
        :ok
    end
  end

  defp print_secret!(runner) do
    case cmd(runner, ["listen", "--print-secret"]) do
      {output, 0} ->
        case Regex.run(~r/whsec_\S+/, output) do
          [secret] -> secret
          nil -> Mix.raise("`stripe listen --print-secret` printed no signing secret.")
        end

      {_output, status} ->
        Mix.raise(
          "`stripe listen --print-secret` failed with status #{status}. " <>
            "Run `stripe login` first."
        )
    end
  end

  defp cmd(runner, args) do
    runner.("stripe", args, stderr_to_stdout: true)
  rescue
    error in ErlangError ->
      if error.original == :enoent do
        Mix.raise(
          "The Stripe CLI (`stripe`) is not installed or not on PATH. " <>
            "Install v#{@min_version} or newer: https://docs.stripe.com/stripe-cli"
        )
      else
        reraise error, __STACKTRACE__
      end
  end

  defp superadmin_scope!(nil) do
    case Repo.all(from(u in User, where: u.superadmin, limit: 2)) do
      [user] ->
        Scope.for_user(user)

      [] ->
        Mix.raise("No superadmin exists. Create one, then rerun this task.")

      _several ->
        Mix.raise("Several superadmins exist. Pick one with --as EMAIL.")
    end
  end

  defp superadmin_scope!(email) do
    scope = email |> Accounts.get_user_by_email() |> Scope.for_user()

    if Scope.superadmin?(scope),
      do: scope,
      else: Mix.raise("#{email} is not a superadmin.")
  end

  defp find_or_create_endpoint!(scope) do
    existing =
      from(ep in Endpoint,
        where: ep.handler == "stripe" and is_nil(ep.account_id) and ep.enabled,
        order_by: [asc: ep.inserted_at],
        limit: 1
      )
      |> Repo.one()

    if existing do
      existing
    else
      case Inbound.create_endpoint(scope, %{"name" => "Stripe", "handler" => "stripe"}) do
        {:ok, endpoint} ->
          Mix.shell().info("Created the Stripe inbound webhook endpoint.")
          endpoint

        {:error, reason} ->
          Mix.raise("Could not create the Stripe inbound endpoint: #{inspect(reason)}")
      end
    end
  end

  defp sync_secret!(scope, endpoint, cli_secret) do
    case Inbound.reveal_secret(scope, endpoint.id) do
      {:ok, %{secret: ^cli_secret}} ->
        Mix.shell().info("The endpoint already has the Stripe CLI signing secret.")

      {:ok, _other} ->
        store_secret!(scope, endpoint, cli_secret)

      {:error, reason} ->
        Mix.raise("Could not read the endpoint secret: #{inspect(reason)}")
    end
  end

  defp store_secret!(scope, endpoint, cli_secret) do
    case Inbound.rotate_secret(scope, endpoint.id, %{
           "secret" => cli_secret,
           "overlap_hours" => 0
         }) do
      {:ok, _endpoint} ->
        Mix.shell().info("Stored the Stripe CLI signing secret on the endpoint.")

      {:error, reason} ->
        Mix.raise("Could not store the Stripe CLI signing secret: #{inspect(reason)}")
    end
  end
end
