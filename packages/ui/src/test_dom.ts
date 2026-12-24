import { afterEach, beforeEach } from "bun:test";
import { Window } from "happy-dom";
import { type ReactNode, act } from "react";
import type { Root } from "react-dom/client";

export function setup() {
  let root: Root;
  let restore: () => void;
  beforeEach(async () => {
    const browser = new Window({ url: "http://localhost/" });
    const globals = {
      window: browser,
      document: browser.document,
      HTMLElement: browser.HTMLElement,
      IS_REACT_ACT_ENVIRONMENT: true,
    };
    const previous = Object.entries(globals).map(([key]) => [
      key,
      Reflect.get(globalThis, key),
    ]);
    Object.assign(globalThis, globals);
    restore = () => {
      Object.assign(globalThis, Object.fromEntries(previous));
      browser.close();
    };
    const { createRoot } = await import("react-dom/client");
    root = createRoot(document.body.appendChild(document.createElement("div")));
  });
  afterEach(() => {
    act(() => root.unmount());
    restore();
  });
  return (element: ReactNode) => {
    act(() => root.render(element));
  };
}
export function find(selector: string) {
  const node = document.querySelector<HTMLElement>(selector);
  if (!node) throw new Error(`Missing ${selector}`);
  return node;
}
export function click(selector: string) {
  act(() => find(selector).click());
}
export function clickButton(label: string) {
  const button = Array.from(document.querySelectorAll("button")).find(
    (node) =>
      node.textContent?.trim() === label ||
      node.getAttribute("aria-label") === label,
  );
  if (!button) throw new Error(`Missing button "${label}"`);
  act(() => button.click());
}
export function key(selector: string, key: string, shiftKey = false) {
  act(() => {
    find(selector).dispatchEvent(
      new window.KeyboardEvent("keydown", {
        key,
        shiftKey,
        bubbles: true,
        cancelable: true,
      }),
    );
  });
}
