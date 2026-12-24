import { expect, test } from "bun:test";
import { ConfirmDialog, Dialog, Menu, SplitButton } from "./index";
import { click, clickButton, find, key, setup } from "./test_dom";
const render = setup();
test("dialog escape requests close and restores focus on unmount", () => {
  let closed = false;
  render(<button type="button">Open</button>);
  find("button").focus();
  render(
    <>
      <button type="button">Open</button>
      <Dialog
        title="Settings"
        open
        onClose={() => {
          closed = true;
        }}
      >
        <input />
      </Dialog>
    </>,
  );
  expect(document.activeElement).toBe(find("input"));
  key("input", "Escape");
  expect(closed).toBe(true);
  render(<button type="button">Open</button>);
  expect(document.activeElement).toBe(find("button"));
});
test("confirm requires an explicit choice", () => {
  let answer = "";
  render(
    <ConfirmDialog
      title="Delete"
      open
      onClose={() => {
        answer = "cancel";
      }}
      onConfirm={() => {
        answer = "confirmed";
      }}
      confirmLabel="Delete"
      destructive
    />,
  );
  key("dialog", "Escape");
  expect(answer).toBe("cancel");
  clickButton("Delete");
  expect(answer).toBe("confirmed");
});
test("menu moves focus between choices and Escape returns to trigger", () => {
  render(
    <Menu
      trigger="More"
      items={[
        { label: "Copy", onSelect: () => {} },
        { label: "Move", onSelect: () => {} },
      ]}
    />,
  );
  click("button");
  key('[role="menuitem"]', "ArrowDown");
  expect(document.activeElement?.textContent).toBe("Move");
  key('[role="menuitem"]', "Escape");
  expect(document.activeElement).toBe(find("button"));
  expect(document.querySelector('[role="menu"]')).toBeNull();
});

test("split button keeps its primary action separate from the menu", () => {
  const actions: string[] = [];
  render(
    <SplitButton
      menuLabel="More actions"
      onClick={() => actions.push("save")}
      items={[{ label: "Publish", onSelect: () => actions.push("publish") }]}
    >
      Save
    </SplitButton>,
  );
  click("button");
  click('[aria-haspopup="menu"]');
  click('[role="menuitem"]');
  expect(actions).toEqual(["save", "publish"]);
});
