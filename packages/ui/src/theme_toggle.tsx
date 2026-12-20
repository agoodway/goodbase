import {
  type ThemePreference,
  getThemePreference,
  initTheme,
  nextThemePreference,
  setTheme,
  subscribeTheme,
} from "@agoodway/goodbase-theme";
import { useEffect, useState } from "react";
import { Button } from "./primitives";
import type { Surface } from "./shared";

const LABELS: Record<ThemePreference, string> = {
  system: "Theme: auto",
  dark: "Theme: dark",
  light: "Theme: light",
};

function ThemeIcon({ pref }: { pref: ThemePreference }) {
  return (
    <svg
      aria-hidden="true"
      width="18"
      height="18"
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.8"
      strokeLinecap="round"
      strokeLinejoin="round"
    >
      {pref === "system" ? (
        <>
          <rect x="2" y="4" width="20" height="14" rx="2" />
          <path d="M12 18v3m-4 0h8" />
        </>
      ) : pref === "light" ? (
        <>
          <circle cx="12" cy="12" r="4" />
          <path d="M12 2v2m0 16v2M2 12h2m16 0h2M5 5l1.5 1.5m11 11L19 19M5 19l1.5-1.5m11-11L19 5" />
        </>
      ) : (
        <path d="M21 13a9 9 0 1 1-10-10 7.5 7.5 0 0 0 10 10Z" />
      )}
    </svg>
  );
}

export function ThemeToggle({
  iconOnly,
  ...props
}: Surface<HTMLButtonElement> & { iconOnly?: boolean } = {}) {
  const [pref, setPref] = useState<ThemePreference>(() => getThemePreference());

  useEffect(() => {
    const cleanup = initTheme();
    const unsubscribe = subscribeTheme(setPref);
    return () => {
      cleanup();
      unsubscribe();
    };
  }, []);
  const handleCycle = () => setTheme(nextThemePreference(pref));
  return (
    <Button
      {...props}
      title={iconOnly ? `Switch theme (${LABELS[pref]})` : undefined}
      variant="ghost"
      size="sm"
      onClick={handleCycle}
      aria-label={`Switch theme (${LABELS[pref]})`}
    >
      {iconOnly ? <ThemeIcon pref={pref} /> : LABELS[pref]}
    </Button>
  );
}
