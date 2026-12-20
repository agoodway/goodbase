defmodule GoodBase.SupportWeb.Helpers do
  @moduledoc """
  Shared display and upload helpers for `GoodBase.SupportWeb` LiveViews.
  """
  use Phoenix.Component

  import GoodBaseWeb.CoreComponents, only: [icon: 1]

  alias GoodBase.Storage
  alias GoodBase.Storage.Catalog, as: StorageCatalog
  alias GoodBase.Support.Storage.{Attachments, Screenshots}
  alias GoodBaseWeb.Format

  @doc "Maps a ticket or session status atom to a `status_badge/1` kind."
  @spec status_badge_kind(atom()) :: String.t()
  def status_badge_kind(:open), do: "primary"
  def status_badge_kind(:in_progress), do: "primary"
  def status_badge_kind(:waiting_on_support), do: "error"
  def status_badge_kind(:waiting_on_customer), do: "neutral"
  def status_badge_kind(:resolved), do: "neutral"
  def status_badge_kind(:closed), do: "neutral"
  def status_badge_kind(_), do: "neutral"

  @doc "Maps a ticket priority atom to a `status_badge/1` kind."
  @spec priority_badge_kind(atom()) :: String.t()
  def priority_badge_kind(:urgent), do: "error"
  def priority_badge_kind(:high), do: "primary"
  def priority_badge_kind(_), do: "neutral"

  @doc "Turns an enum atom into a sentence-case display label."
  @spec humanize_enum(atom() | String.t() | nil) :: String.t()
  def humanize_enum(nil), do: "-"

  def humanize_enum(val) do
    val
    |> to_string()
    |> String.replace("_", " ")
    |> String.capitalize()
  end

  @doc """
  Returns the active support attachment uploader module (`Attachments`, falling
  back to `Screenshots`), or `nil` when storage is disabled or unregistered.
  """
  @spec resolve_support_uploader() :: module() | nil
  def resolve_support_uploader do
    if Storage.enabled?() do
      Enum.find([Attachments, Screenshots], &(StorageCatalog.fetch(&1) == {:ok, &1}))
    else
      nil
    end
  end

  @doc """
  Renders a flex strip of presented support attachments (raster thumbnails and
  compact high-contrast file chips) inside a chat bubble, ticket reply, or
  description panel.
  """
  attr :attachments, :list, required: true
  attr :size, :atom, default: :md, values: [:sm, :md]
  attr :class, :string, default: nil

  @spec attachment_list(map()) :: Phoenix.LiveView.Rendered.t()
  def attachment_list(assigns) do
    ~H"""
    <div
      :if={@attachments != []}
      class={[
        "mt-2 flex flex-wrap items-start",
        if(@size == :sm, do: "gap-1.5", else: "gap-2"),
        @class
      ]}
    >
      <a
        :for={att <- @attachments}
        :if={att.url}
        href={att.url}
        target="_blank"
        rel="noopener noreferrer"
        class="group block overflow-hidden rounded border border-base-300 bg-base-100 text-base-content"
      >
        <img
          :if={att.image?}
          src={att.url}
          alt={att.filename}
          class={
            if(@size == :sm,
              do: "max-h-24 max-w-36 object-cover",
              else: "max-h-32 max-w-44 object-cover"
            )
          }
        />
        <span
          :if={!att.image?}
          class={[
            "inline-flex items-center gap-1.5 py-1.5 text-xs",
            if(@size == :sm, do: "max-w-48 px-2", else: "max-w-56 px-2.5")
          ]}
        >
          <.icon name="hero-document-mini" class="size-4 shrink-0 text-muted" />
          <span class={[
            "truncate font-mono group-hover:underline",
            if(@size == :sm, do: "text-[11px]", else: "text-xs")
          ]}>
            {att.filename}
          </span>
          <span
            :if={att.byte_size && att.byte_size > 0}
            class="shrink-0 font-mono text-[10px] text-muted"
          >
            {Format.bytes(att.byte_size, empty: "")}
          </span>
        </span>
      </a>
    </div>
    """
  end
end
