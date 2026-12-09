defmodule GoodBaseWeb.Components.Conversation do
  @moduledoc """
  The conversation pattern: messages exchanged between people, or between a
  person and an assistant. `message/1` lays out one row (avatar, name, time,
  footer) and `bubble/1` is the framed text inside it.

  One of the pattern modules described in `DESIGN.md`, all imported in
  `GoodBaseWeb.html_helpers/0`. Components here take generic attributes and
  slots and know nothing about any feature; a page maps its records to them.
  """
  use Phoenix.Component

  import GoodBaseWeb.Components.Data, only: [avatar: 1]

  @doc """
  Renders a message bubble: framed conversational text.

  Variants:

    * `primary` - the current person's own messages
    * `neutral` - the default, for other people's messages
    * `outline` - quoted or rich content
    * `ghost` - unframed, full-width content such as an assistant's answer
    * `error` - a message that failed; say so in the text too

  A bubble is as wide as its text, up to 80% of the row (`ghost` takes the
  whole row). `:reactions` overlaps the bubble's lower edge; give it an
  `aria-label` that reads the reactions as one phrase, since it is announced
  as one image.

  ## Examples

      <.bubble variant="primary" align="end">Can you share the exact error?</.bubble>

      <.bubble>
        The build failed while installing dependencies.
        <:reactions aria-label="Reactions: thumbs up, 2 more">👍 +2</:reactions>
      </.bubble>
  """
  attr :variant, :string, default: "neutral", values: ~w(primary neutral outline ghost error)
  attr :align, :string, default: "start", values: ~w(start end)
  attr :class, :any, default: nil
  attr :rest, :global

  slot :reactions do
    attr :"aria-label", :string, required: true
  end

  slot :inner_block, required: true

  def bubble(assigns) do
    ~H"""
    <div class={["ui-bubble", "ui-bubble-#{@variant}", "ui-bubble-#{@align}", @class]} {@rest}>
      <div class="ui-bubble-content">{render_slot(@inner_block)}</div>
      <div
        :for={reactions <- @reactions}
        role="img"
        aria-label={reactions[:"aria-label"]}
        class="ui-bubble-reactions"
      >
        {render_slot(reactions)}
      </div>
    </div>
    """
  end

  @doc """
  Stacks consecutive `bubble/1`s from one sender closer together.
  """
  attr :class, :any, default: nil
  slot :inner_block, required: true

  def bubble_group(assigns) do
    ~H"""
    <div class={["ui-bubble-group", @class]}>{render_slot(@inner_block)}</div>
    """
  end

  @doc """
  Renders one message in a conversation: an avatar, a header with the
  sender and time, the message surface (usually a `bubble/1`) and a footer
  for status and actions.

  `align="end"` puts the row on the right, for the current person's own
  messages. `avatar` is the sender's name, shown as an `avatar/1` (with
  `avatar_src` for an image); leave it nil for no avatar, or set
  `avatar=""` on the earlier messages of a `message_group/1` to keep them
  aligned with the last one. Name
  icon-only footer actions after what they act on.

  ## Examples

      <.message avatar="Grace Hopper">
        <:header>Grace Hopper <time>2026-12-09 14:02 UTC</time></:header>
        <.bubble>The build failed while installing dependencies.</.bubble>
        <:footer>Read</:footer>
      </.message>
  """
  attr :align, :string, default: "start", values: ~w(start end)

  attr :avatar, :string,
    default: nil,
    doc: "the sender's name; \"\" keeps the avatar's space empty"

  attr :avatar_src, :string, default: nil, doc: "the sender's image"
  attr :class, :any, default: nil
  attr :rest, :global
  slot :header
  slot :footer
  slot :inner_block, required: true

  def message(assigns) do
    ~H"""
    <div class={["ui-message", "ui-message-#{@align}", @class]} {@rest}>
      <div :if={@avatar} aria-hidden="true" class="ui-message-avatar">
        <.avatar :if={@avatar != ""} name={@avatar} src={@avatar_src} />
      </div>
      <div class="ui-message-content">
        <div :if={@header != []} class="ui-message-header">{render_slot(@header)}</div>
        {render_slot(@inner_block)}
        <div :if={@footer != []} class="ui-message-footer">{render_slot(@footer)}</div>
      </div>
    </div>
    """
  end

  @doc """
  Stacks consecutive `message/1`s from one sender closer together.
  """
  attr :class, :any, default: nil
  slot :inner_block, required: true

  def message_group(assigns) do
    ~H"""
    <div class={["ui-message-group", @class]}>{render_slot(@inner_block)}</div>
    """
  end
end
