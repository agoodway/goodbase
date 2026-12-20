import { expect, test } from "bun:test";
import { useState } from "react";
import { AsyncCombobox, Highlight } from "./index";
import { click, find, key, setup } from "./test_dom";
const render = setup();

const marks = () =>
  Array.from(document.querySelectorAll("mark"), (node) => node.textContent);

test("highlights slice UTF-16 ranges after emoji and combining marks", () => {
  render(<Highlight text="😀Acme" ranges={[{ start: 2, end: 6 }]} />);
  expect(marks()).toEqual(["Acme"]);
  render(
    <Highlight
      text={"Cafe\u0301 acme ACME"}
      ranges={[
        { start: 11, end: 15 },
        { start: 6, end: 10 },
      ]}
    />,
  );
  expect(marks()).toEqual(["acme", "ACME"]);
  expect(document.querySelector(".gb-highlight")?.textContent).toBe(
    "Cafe\u0301 acme ACME",
  );
});

test("markup in result text renders literally", () => {
  render(<Highlight text="<b>Acme</b>" ranges={[{ start: 3, end: 7 }]} />);
  expect(document.querySelector("b")).toBeNull();
  expect(marks()).toEqual(["Acme"]);
  expect(document.querySelector(".gb-highlight")?.textContent).toBe(
    "<b>Acme</b>",
  );
});

test("Enter waits for suggestions but allows submission after Escape", () => {
  render(
    <form>
      <AsyncCombobox
        label="City"
        loading
        options={[]}
        inputValue="port"
        onInputChange={() => {}}
        value={null}
        onChange={() => {}}
      />
    </form>,
  );
  const enter = () =>
    find("input").dispatchEvent(
      new window.KeyboardEvent("keydown", {
        key: "Enter",
        bubbles: true,
        cancelable: true,
      }),
    );
  key("input", "ArrowDown");
  expect(enter()).toBe(false);
  expect(find("output").textContent).toBe("Searching");
  expect(find("output").closest('[role="listbox"]')).toBeNull();
  key("input", "Escape");
  expect(enter()).toBe(true);
});

test("an unresolved single ID remains visible and clearable", () => {
  const changes: (string | null)[] = [];
  render(
    <AsyncCombobox
      label="City"
      value="42"
      options={[]}
      error="Couldn't confirm the selection."
      inputValue=""
      onInputChange={() => {}}
      onChange={(value) => changes.push(value)}
    />,
  );
  expect((find("input") as HTMLInputElement).value).toBe("42");
  click('[aria-label="Clear City"]');
  expect(changes).toEqual([null]);
  expect(document.activeElement).toBe(find("input"));
});

test("removing a focused chip returns focus to the input", () => {
  function Cities() {
    const [value, setValue] = useState(["1", "2"]);
    return (
      <AsyncCombobox
        label="Cities"
        multiple
        value={value}
        options={[]}
        inputValue=""
        onInputChange={() => {}}
        onChange={setValue}
      />
    );
  }
  render(<Cities />);
  const remove = '[aria-label="Remove 1"]';
  find(remove).focus();
  click(remove);
  expect(document.querySelector(remove)).toBeNull();
  expect(document.activeElement).toBe(find("input"));
});

test("a multiple pick keeps the term and the panel open for more picks", () => {
  const picks: string[][] = [];
  const terms: string[] = [];
  const options = [
    { value: "1", label: "Portland" },
    { value: "2", label: "Portsmouth" },
  ];
  const view = (value: string[]) => (
    <AsyncCombobox
      label="Cities"
      multiple
      options={options}
      inputValue="port"
      onInputChange={(term) => terms.push(term)}
      value={value}
      onChange={(next) => picks.push(next)}
    />
  );
  render(view([]));
  key("input", "ArrowDown");
  key("input", "Enter");
  render(view(["1"]));
  key("input", "ArrowDown");
  key("input", "Enter");
  expect(picks).toEqual([["1"], ["1", "2"]]);
  expect(terms).toEqual([]);
  expect(find("input").getAttribute("aria-expanded")).toBe("true");
  expect(
    find("input").getAttribute("value") ??
      (find("input") as HTMLInputElement).value,
  ).toBe("port");
});
