export type ThemePreference = "system" | "light" | "dark";
export type Theme = ThemePreference;
export type ResolvedTheme = "light" | "dark";
export interface ThemeOptions {
  storageKey?: string;
}

let defaultKey = "goodbase:theme";
const darkQuery = "(prefers-color-scheme: dark)";
const updates = new Set<(key: string, pref: Theme) => void>();

/** Configure before initializing the theme or mounting subscribers. */
export function setThemeStorageKey(key: string) {
  defaultKey = key;
}

function preference(value: string | null): Theme {
  return value === "dark" || value === "light" ? value : "system";
}

export function resolveTheme(pref: Theme): ResolvedTheme {
  if (pref !== "system") return pref;
  return typeof window !== "undefined" && window.matchMedia?.(darkQuery).matches
    ? "dark"
    : "light";
}

export function getTheme({
  storageKey = defaultKey,
}: ThemeOptions = {}): Theme {
  if (typeof window !== "undefined") {
    try {
      return preference(window.localStorage.getItem(storageKey));
    } catch {}
  }
  return "system";
}

function display(pref: Theme) {
  const resolved = resolveTheme(pref);
  if (typeof document !== "undefined") {
    document.documentElement.setAttribute("data-theme", resolved);
    document.documentElement.setAttribute("data-theme-preference", pref);
  }
  return resolved;
}

export function setTheme(
  pref: Theme,
  { storageKey = defaultKey }: ThemeOptions = {},
): ResolvedTheme {
  const resolved = display(pref);
  if (typeof window !== "undefined") {
    try {
      window.localStorage.setItem(storageKey, pref);
    } catch {}
    for (const update of updates) update(storageKey, pref);
  }
  return resolved;
}

export { getTheme as getThemePreference, setTheme as applyThemePreference };

export function subscribeTheme(
  listener: (theme: Theme) => void,
  { storageKey = defaultKey }: ThemeOptions = {},
) {
  if (typeof window === "undefined") return () => {};
  let current = getTheme({ storageKey });
  const media = window.matchMedia?.(darkQuery);
  function update(key: string, pref: Theme) {
    if (key !== storageKey) return;
    current = pref;
    listener(pref);
  }
  function onStorage(event: StorageEvent) {
    if (event.key === storageKey || event.key === null)
      update(storageKey, preference(event.newValue));
  }
  function onMedia() {
    if (current === "system") listener(current);
  }
  updates.add(update);
  window.addEventListener("storage", onStorage);
  media?.addEventListener("change", onMedia);
  return () => {
    updates.delete(update);
    window.removeEventListener("storage", onStorage);
    media?.removeEventListener("change", onMedia);
  };
}

export function initTheme(options?: ThemeOptions) {
  display(getTheme(options));
  return subscribeTheme(display, options);
}

export function nextThemePreference(current: ThemePreference): ThemePreference {
  if (current === "system") return "dark";
  if (current === "dark") return "light";
  return "system";
}
