import { expect, test } from "bun:test";
import {
  getTheme,
  initTheme,
  setTheme,
  setThemeStorageKey,
  subscribeTheme,
} from "./index";

test("theme sync respects the selected storage key, system preference and cleanup", () => {
  const storage = new Map<string, string>();
  const media = Object.assign(new EventTarget(), { matches: false });
  const browser = Object.assign(new EventTarget(), {
    matchMedia: () => media,
    localStorage: {
      getItem: (key: string) => storage.get(key),
      setItem: (key: string, value: string) => storage.set(key, value),
    },
  });
  const attrs = new Map<string, string>();
  const original = { window: globalThis.window, document: globalThis.document };
  Object.assign(globalThis, {
    window: browser,
    document: {
      documentElement: {
        setAttribute: (name: string, value: string) => attrs.set(name, value),
      },
    },
  });
  try {
    setThemeStorageKey("product");
    const cleanup = initTheme();
    const events: string[] = [];
    const off = subscribeTheme((pref) => events.push(pref));
    setTheme("light", { storageKey: "other" });
    expect(getTheme()).toBe("system");
    setTheme("dark");
    expect(storage.get("product")).toBe("dark");
    media.dispatchEvent(new Event("change"));
    expect(events).toEqual(["dark"]);
    browser.dispatchEvent(
      Object.assign(new Event("storage"), { key: "other", newValue: "dark" }),
    );
    browser.dispatchEvent(
      Object.assign(new Event("storage"), { key: "product", newValue: null }),
    );
    expect(attrs.get("data-theme")).toBe("light");
    media.matches = true;
    media.dispatchEvent(new Event("change"));
    expect(attrs.get("data-theme")).toBe("dark");
    expect(events).toEqual(["dark", "system", "system"]);
    off();
    cleanup();
    setTheme("light");
    expect(events).toHaveLength(3);
  } finally {
    Object.assign(globalThis, original);
    setThemeStorageKey("goodbase:theme");
  }
});
