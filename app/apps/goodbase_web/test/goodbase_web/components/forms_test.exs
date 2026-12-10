defmodule GoodBaseWeb.Components.FormsTest.UploadLive do
  use Phoenix.LiveView

  import GoodBaseWeb.Components.Forms

  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(cancelled: nil)
     |> allow_upload(:avatar, accept: ~w(.png .jpg), max_file_size: 2_000_000)}
  end

  def render(assigns) do
    ~H"""
    <form id="upload-form" phx-change="validate">
      <.upload upload={@uploads.avatar} label="Avatar" />
    </form>
    <p :if={@cancelled} id="cancelled">{@cancelled}</p>
    """
  end

  def handle_event("validate", _params, socket), do: {:noreply, socket}

  def handle_event("cancel-upload", %{"ref" => ref, "name" => name}, socket) do
    name = String.to_existing_atom(name)
    {:noreply, socket |> cancel_upload(name, ref) |> assign(cancelled: "#{name}")}
  end
end

defmodule GoodBaseWeb.Components.FormsTest do
  use GoodBaseWeb.ConnCase, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest
  import GoodBaseWeb.Components.Forms

  alias GoodBaseWeb.Components.FormsTest.UploadLive

  defp png(name), do: %{name: name, content: String.duplicate("x", 1_000), type: "image/png"}

  describe "upload/1" do
    test "states its limits, shows each file's progress and cancels it", %{conn: conn} do
      {:ok, view, _html} = live_isolated(conn, UploadLive)

      assert view |> element(".ui-upload-drop") |> render() =~ ".png, .jpg · up to 2 MB"

      input = file_input(view, "#upload-form", :avatar, [png("me.png")])
      render_upload(input, "me.png", 40)

      assert view |> element(".ui-upload-entry progress") |> render() =~ ~s(value="40")
      assert has_element?(view, ".ui-upload-entry", "me.png")

      view |> element(".ui-upload-cancel") |> render_click()
      assert has_element?(view, "#cancelled", "avatar")
      refute has_element?(view, ".ui-upload-entry")
    end

    test "says why a file is refused, under that file", %{conn: conn} do
      {:ok, view, _html} = live_isolated(conn, UploadLive)

      input =
        file_input(view, "#upload-form", :avatar, [
          %{name: "notes.txt", content: "hi", type: "text/plain"}
        ])

      assert {:error, [[_ref, :not_accepted]]} = render_upload(input, "notes.txt")

      assert has_element?(
               view,
               ".ui-upload-entry .ui-field-error",
               "This type of file is not accepted."
             )
    end
  end

  test "a radio choice group submits one value under its name and checks the picked one" do
    assigns = %{}

    html =
      ~H"""
      <.choice_group
        type="radio"
        legend="Plan"
        name="plan"
        selected="pro"
        options={[
          %{id: "plan-free", value: "free", label: "Free"},
          %{id: "plan-pro", value: "pro", label: "Pro"},
          %{id: "plan-team", value: "team", label: "Team"}
        ]}
      />
      """
      |> rendered_to_string()
      |> LazyHTML.from_fragment()

    radios = LazyHTML.query(html, "input[type=radio]")
    assert LazyHTML.attribute(radios, "name") == ["plan", "plan", "plan"]
    assert html |> LazyHTML.query("input[checked]") |> LazyHTML.attribute("id") == ["plan-pro"]
    assert html |> LazyHTML.query("input[type=checkbox]") |> Enum.count() == 0
  end

  test "an inline form switch submits false when unchecked and keeps On/Off state text" do
    form = to_form(%{"enabled" => "true"}, as: :settings)
    assigns = %{form: form}

    html =
      ~H"""
      <.switch field={@form[:enabled]} label="Enable cache" inline aria-describedby="cache-desc" />
      """
      |> rendered_to_string()
      |> LazyHTML.from_fragment()

    assert html |> LazyHTML.query("input[type=hidden][value=false]") |> Enum.count() == 1
    switch = LazyHTML.query(html, "input[role=switch]")
    assert LazyHTML.attribute(switch, "name") == ["settings[enabled]"]
    assert LazyHTML.attribute(switch, "aria-label") == ["Enable cache"]
    assert LazyHTML.attribute(switch, "aria-describedby") == ["cache-desc"]
    assert html |> LazyHTML.query(".ui-switch-state-on") |> LazyHTML.text() == "On"
    assert html |> LazyHTML.query(".ui-switch-state-off") |> LazyHTML.text() == "Off"
  end
end
