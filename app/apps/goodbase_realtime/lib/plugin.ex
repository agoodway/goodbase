defmodule GoodBase.Realtime.Plugin do
  @moduledoc "Installation-wide account invalidations with a required per-node topic budget."
  alias GoodBase.{Accounts, Realtime}

  @doc "Realtime has no persisted schema or required peer."
  def manifest do
    %{
      "format" => 1,
      "id" => "goodbase.realtime",
      "version" => to_string(Application.spec(:goodbase_realtime, :vsn)),
      "host_api" => "~> 1.0",
      "requires" => [],
      "handlers" => [],
      "services" => [],
      "schema" => nil
    }
  end

  @doc "Phoenix dispatches channel messages."
  def handle(_, _, _, _), do: {:error, :unavailable}

  @doc "Keep limits active on every node independently of worker selection."
  def registrations do
    [
      %{kind: :hook_source, key: "realtime", capability: nil, options: %{module: Realtime}},
      %{
        kind: :runtime,
        key: "limits",
        capability: nil,
        options: %{scope: :node, startup: :required, supervisor: Realtime.Runtime}
      },
      %{
        kind: :channel,
        key: "changes",
        capability: "subscribe",
        owns: true,
        options: %{module: Realtime.ChangesChannel, namespace: "changes", policy: :resource}
      }
    ]
  end

  @doc "Resolve the permission and account independently of client join parameters."
  def authorize("app:changes:" <> path, _socket) do
    with [slug, name] <- String.split(path, ":", parts: 2),
         true <- Accounts.Account.valid_slug?(slug),
         spec when is_list(spec) <- Realtime.resource(name),
         :account <- spec[:audience],
         permission when is_binary(permission) <- spec[:permission],
         %{id: id} <- Accounts.get_active_account_by_slug(slug) do
      {:ok, id, permission}
    else
      _ -> :error
    end
  end

  def authorize(_, _), do: :error
end
