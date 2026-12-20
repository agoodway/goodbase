defmodule Proof.Page do
  @moduledoc false
  use GoodBaseWeb, :live_view
  def render(assigns), do: ~H"<span>Proof</span>"
end

defmodule Proof.Public do
  @moduledoc false
  use GoodBaseWeb.BrowserRouter

  public_scope nil do
    live("/proof-open", Proof.Page, :show)
  end

  authenticated_user_scope nil do
    live("/proof-member", Proof.Page, :show)
  end
end

defmodule Proof.Admin do
  @moduledoc false
  use GoodBaseWeb.BrowserRouter

  admin_scope nil do
    live("/proof", Proof.Page, :show)
  end
end

defmodule Proof.Socket do
  @moduledoc false
  use Phoenix.Socket
  def connect(_, _, _), do: :error
  def id(_), do: nil
end

defmodule Proof.Job do
  @moduledoc false
  use PgFlow.Job
  use GoodBase.PgFlow.PluginGroup
  @job queue: :proof_job
  perform do
    &__MODULE__.execute_authorized/2
  end

  defp execute(:job, input, _), do: input
end

defmodule Proof.Upload do
  @moduledoc false
  use GoodBase.Storage.Uploader
  @impl true
  def key, do: "compat_proof"
end

defmodule Proof.Entry do
  @moduledoc false
  use Agent
  import Phoenix.Component, only: [sigil_H: 2]

  def manifest,
    do: %{
      "id" => "compat.proof",
      "version" => "1.0.0",
      "format" => 1,
      "host_api" => "~> 1.0",
      "requires" => [],
      "services" => [],
      "schema" => nil,
      "handlers" => []
    }

  def handle(_, _, _, _), do: :ok

  def registrations do
    for {kind, options} <- [
          public_router: %{module: Proof.Public, prefixes: ["/proof-open", "/proof-member"]},
          admin_router: %{module: Proof.Admin, prefix: "/admin/proof"},
          admin_navigation: %{item: :proof, group: :system, path: "/admin/proof", label: "Proof"},
          user_menu: %{path: "/proof-member", label: "Proof", hide_while_impersonating: true},
          pre_parser_plug: %{module: __MODULE__, prefix: "/proof-body"},
          browser_plug: %{module: __MODULE__},
          account_on_mount: %{module: __MODULE__},
          socket: %{module: Proof.Socket, profile: :guest, path: "/proof-socket"},
          root_head: %{module: __MODULE__, function: :marker},
          root_body: %{module: __MODULE__, function: :marker},
          hook_provider: %{module: __MODULE__},
          hook_source: %{module: __MODULE__},
          rule_provider: %{module: __MODULE__},
          command_palette_provider: %{hook: "proof.palette"},
          notification_source: %{module: __MODULE__},
          settings_source: %{module: __MODULE__},
          feature_flag_source: %{module: __MODULE__},
          email_template_source: %{module: __MODULE__},
          storage_uploader: %{module: Proof.Upload},
          workload_source: %{module: __MODULE__},
          pgflow_group: %{module: __MODULE__, workload: :compat_proof},
          runtime: %{
            supervisor: __MODULE__,
            scope: :node,
            startup: :required,
            workload: :compat_proof
          }
        ],
        do: %{kind: kind, key: "proof", capability: nil, options: options}
  end

  def start_link(_), do: Agent.start_link(fn -> :online end, name: __MODULE__)
  def definitions, do: %{jobs: [{Proof.Job, [scope: :installation]}], flows: [], dynamic: []}
  def workloads, do: [:compat_proof]
  def init(opts), do: opts
  def call(conn, _), do: conn
  def on_mount(:default, _, _, socket), do: {:cont, socket}
  def marker(assigns), do: ~H|<meta name="proof" />|
  def hooks, do: []
  def choices, do: []

  def handlers,
    do: [GoodBaseWeb.CommandPalette.named_provider_handler(__MODULE__, "proof.palette")]

  def search(_, _), do: []
  def key, do: "compat_proof"
  def name, do: "Proof"
  def flags, do: []
  def templates, do: []
  def settings, do: []
  def kinds, do: []
  def render(_, _), do: %{title: "Proof"}
end
