defmodule GoodBase.SupportWeb.Admin.ReportedContextPanel do
  @moduledoc """
  Shared admin sidebar panel rendering structured triage context (`Reported context`)
  for support chats (`/admin/support/chats/:id`) and tickets
  (`/admin/support/tickets/:id`): sanitized page routes and labels, requester
  account role at submission, browser/OS family, copyable diagnostic ID linked
  to `/admin/debug-log`, explicitly attached screenshots, and any extra
  `VisitorContext` analytics fields.
  """
  use GoodBase.SupportWeb, :html

  alias GoodBase.Support.ReportedContext
  alias GoodBaseWeb.Format

  @doc "Renders the Reported context panel when any context or screenshot is present."
  attr :id, :string, required: true
  attr :kind, :atom, required: true, values: [:chat, :ticket]
  attr :context, :map, default: %{}
  attr :extra_context, :map, default: %{}
  attr :attachments, :list, default: []

  @spec show(map()) :: Phoenix.LiveView.Rendered.t()
  def show(assigns) do
    ctx = if is_map(assigns.context), do: assigns.context, else: %{}
    extra_source = if is_map(assigns.extra_context), do: assigns.extra_context, else: %{}

    page_rows = build_page_rows(assigns.kind, ctx)
    roles = extract_roles(ctx)
    client_label = ReportedContext.format_client(ctx)
    diagnostic_id = blank_to_nil(ctx["diagnostic_id"])
    extra_items = extract_extra_items(ctx, extra_source)
    attachments = assigns.attachments || []

    has_list_items? =
      page_rows != [] or roles != [] or not is_nil(client_label) or not is_nil(diagnostic_id) or
        extra_items != []

    has_any? = has_list_items? or attachments != []

    assigns =
      assign(assigns,
        has_any?: has_any?,
        has_list_items?: has_list_items?,
        page_rows: page_rows,
        roles: roles,
        client_label: client_label,
        diagnostic_id: diagnostic_id,
        extra_items: extra_items,
        attachments: attachments
      )

    ~H"""
    <.panel :if={@has_any?} id={@id} title="Reported context" icon="hero-globe-alt">
      <.list :if={@has_list_items?}>
        <:item :for={row <- @page_rows} title={row.title}>
          <div :if={row.label} class="font-medium text-base-content">{row.label}</div>
          <code :if={row.path} class="block font-mono text-xs text-muted">{row.path}</code>
        </:item>

        <:item :if={@roles != []} title="Role at submission">
          <div class="flex flex-wrap gap-1">
            <.tag :for={role <- @roles}>{role}</.tag>
          </div>
        </:item>

        <:item :if={@client_label} title="Browser / OS">
          {@client_label}
        </:item>

        <:item :if={@diagnostic_id} title="Diagnostic ID">
          <span class="inline-flex max-w-full items-center gap-1.5">
            <.link
              id={"#{@id}-diagnostic-link"}
              navigate={~p"/admin/debug-log?#{[correlation: "eq." <> @diagnostic_id]}"}
              class="truncate font-mono text-xs text-primary hover:underline"
              title={@diagnostic_id}
            >
              {@diagnostic_id}
            </.link>
            <.copy_button
              id={"#{@id}-copy-diagnostic-id"}
              value={@diagnostic_id}
              label="Copy diagnostic ID"
            />
          </span>
        </:item>

        <:item :for={{k, v} <- @extra_items} title={humanize_enum(k)}>
          <span class="break-all">{to_string(v)}</span>
        </:item>
      </.list>

      <div
        :if={@attachments != []}
        id={"#{@id}-screenshots"}
        class={[@has_list_items? && "mt-4 border-t border-base-300 pt-3"]}
      >
        <span class="block font-mono text-[11px] uppercase tracking-wider text-muted">
          Attachments
        </span>
        <div class="mt-2 grid grid-cols-2 gap-2">
          <a
            :for={att <- @attachments}
            :if={att.url}
            href={att.url}
            target="_blank"
            rel="noopener noreferrer"
            class="group block overflow-hidden rounded border border-base-300 bg-base-200/40"
          >
            <img
              :if={att.image?}
              src={att.url}
              alt={att.filename}
              class="h-24 w-full object-cover"
            />
            <div
              :if={!att.image?}
              class="flex h-16 w-full items-center justify-center bg-base-200 text-muted"
            >
              <.icon name="hero-document-text" class="size-6" />
            </div>
            <div class="px-2 py-1">
              <span class="block truncate font-mono text-[11px] text-primary group-hover:underline">
                {att.filename}
              </span>
              <span :if={att.byte_size} class="block font-mono text-[10px] text-muted">
                {Format.bytes(att.byte_size, empty: "")}
              </span>
            </div>
          </a>
        </div>
      </div>
    </.panel>
    """
  end

  defp build_page_rows(:chat, ctx) do
    latest_path = blank_to_nil(ctx["latest_path"])
    latest_label = blank_to_nil(ctx["latest_page_label"])
    start_path = blank_to_nil(ctx["start_path"])
    start_label = blank_to_nil(ctx["start_page_label"])

    cond do
      latest_path || latest_label ->
        rows = [%{title: "Latest page", label: latest_label, path: latest_path}]

        if not is_nil(start_path || start_label) and start_path != latest_path do
          rows ++ [%{title: "Chat started on", label: start_label, path: start_path}]
        else
          rows
        end

      start_path || start_label ->
        [%{title: "Chat started on", label: start_label, path: start_path}]

      true ->
        []
    end
  end

  defp build_page_rows(:ticket, ctx) do
    page_path = blank_to_nil(ctx["page_path"])
    page_label = blank_to_nil(ctx["page_label"])

    submitted_page_row(blank_to_nil(ctx["submission_source"]), page_path, page_label) ++
      location_page_row(blank_to_nil(ctx["reported_location"])) ++
      chat_start_page_row(
        blank_to_nil(ctx["chat_start_path"]),
        blank_to_nil(ctx["chat_start_page_label"]),
        page_path
      )
  end

  defp submitted_page_row("dashboard_support", page_path, _page_label) do
    [
      %{
        title: "Submitted from",
        label: "Support portal",
        path: page_path || "/dashboard/accounts/:account_slug/support"
      }
    ]
  end

  defp submitted_page_row(_source, page_path, page_label)
       when not is_nil(page_path) or not is_nil(page_label) do
    [%{title: "Submitted from", label: page_label, path: page_path}]
  end

  defp submitted_page_row(_source, _page_path, _page_label), do: []

  defp location_page_row(nil), do: []

  defp location_page_row(location),
    do: [%{title: "Where it happened", label: nil, path: location}]

  defp chat_start_page_row(start_path, start_label, page_path)
       when (not is_nil(start_path) or not is_nil(start_label)) and start_path != page_path do
    [%{title: "Chat started on", label: start_label, path: start_path}]
  end

  defp chat_start_page_row(_start_path, _start_label, _page_path), do: []

  defp extract_roles(%{"account_roles" => roles}) when is_list(roles) do
    Enum.filter(roles, &(is_binary(&1) and &1 != ""))
  end

  defp extract_roles(_ctx), do: []

  defp extract_extra_items(ctx, extra_source) do
    structured = ReportedContext.structured_keys()
    hidden = MapSet.put(structured, "user_agent")

    extra_source
    |> Map.merge(ctx)
    |> Enum.reject(fn {k, v} ->
      MapSet.member?(hidden, k) or is_nil(v) or v == "" or is_list(v) or is_map(v)
    end)
    |> Enum.sort_by(&elem(&1, 0))
  end

  defp blank_to_nil(val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_other), do: nil
end
