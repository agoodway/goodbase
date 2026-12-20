import { expect, test } from "bun:test";
import { Combobox, Field, Input } from "./index";
import { find, key, setup } from "./test_dom";
const render = setup();
test("field binds the visible label, hint and validation message", () => {
  render(
    <Field label="Name" hint="Visible to others" error="Too short" required>
      <Input id="name" />
    </Field>,
  );
  expect(find("label").getAttribute("for")).toBe("name");
  expect(find("input").getAttribute("aria-invalid")).toBe("true");
  expect(
    find("input")
      .getAttribute("aria-describedby")
      ?.split(" ")
      .map((id) => document.getElementById(id)?.textContent),
  ).toEqual(["Visible to others", "Too short"]);
});
test("combobox keyboard navigation selects and closes", () => {
  let selected = "";
  render(
    <Combobox
      label="City"
      options={[
        { value: "ny", label: "New York" },
        { value: "la", label: "Los Angeles" },
      ]}
      onChange={(value) => {
        selected = value;
      }}
    />,
  );
  key("input", "ArrowDown");
  key("input", "ArrowDown");
  key("input", "Enter");
  expect(selected).toBe("la");
  expect(find("input").getAttribute("aria-expanded")).toBe("false");
});
