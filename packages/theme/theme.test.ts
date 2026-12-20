import { describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";

const TOKENS_PATH = resolve(import.meta.dir, "tokens.css");
const APP_CSS_PATH = resolve(
  import.meta.dir,
  "../../app/apps/goodbase_web/assets/css/app.css",
);

function parseCustomProps(block: string): Record<string, string> {
  const props: Record<string, string> = {};
  for (const match of block.matchAll(/(--[a-z0-9-]+)\s*:\s*([^;]+);/gi)) {
    const name = match[1];
    const value = match[2]
      ?.trim()
      .replace(/\s+/g, " ")
      .replace(/\(\s+/g, "(")
      .replace(/\s+\)/g, ")");
    if (name && value) {
      props[name] = value;
    }
  }
  return props;
}

function extractDaisyThemeBlock(css: string, name: "dark" | "light"): string {
  const pattern = new RegExp(
    `@plugin\\s+"daisyui/packages/bundle/daisyui-theme"\\s*\\{[^}]*name:\\s*"${name}";[^}]*\\}`,
    "s",
  );
  const match = css.match(pattern);
  if (!match) {
    throw new Error(`Could not find daisyUI theme block "${name}" in app.css`);
  }
  return match[0];
}

function extractTokensBlock(css: string, selector: string): string {
  const escaped = selector.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  const pattern = new RegExp(`${escaped}\\s*\\{([^}]*)\\}`, "s");
  const match = css.match(pattern);
  if (!match?.[1]) {
    throw new Error(`Could not find selector "${selector}" in tokens.css`);
  }
  return match[1];
}

describe("@agoodway/goodbase-theme parity with app/apps/goodbase_web/assets/css/app.css", () => {
  const appCss = readFileSync(APP_CSS_PATH, "utf8");
  const tokensCss = readFileSync(TOKENS_PATH, "utf8");

  for (const theme of ["dark", "light"] as const) {
    test(`${theme} theme tokens match app.css exactly`, () => {
      const appTokens = parseCustomProps(extractDaisyThemeBlock(appCss, theme));
      const selector =
        theme === "light"
          ? ':root,\n[data-theme="light"]'
          : '[data-theme="dark"]';
      const packageTokens = parseCustomProps(
        extractTokensBlock(tokensCss, selector),
      );

      expect(Object.keys(appTokens).length).toBeGreaterThan(20);
      for (const [prop, expected] of Object.entries(appTokens)) {
        expect(packageTokens[prop]).toBe(expected);
      }
    });
  }

  test("derived separator and muted text variables match app.css", () => {
    const appRootMatch = appCss.match(/:root\s*\{([^}]*)\}/s);
    expect(appRootMatch?.[1]).toBeDefined();
    const appRootVars = parseCustomProps(appRootMatch?.[1] ?? "");

    const lightVars = parseCustomProps(
      extractTokensBlock(tokensCss, ':root,\n[data-theme="light"]'),
    );
    const darkVars = parseCustomProps(
      extractTokensBlock(tokensCss, '[data-theme="dark"]'),
    );

    for (const key of ["--line", "--line-soft", "--text-muted"]) {
      expect(appRootVars[key]).toBeDefined();
      expect(lightVars[key]).toBe(appRootVars[key]);
      expect(darkVars[key]).toBe(appRootVars[key]);
    }
  });

  test("font family definitions match app.css", () => {
    const appThemeMatch = appCss.match(/@theme\s*\{([^}]*)\}/s);
    const tokensThemeMatch = tokensCss.match(/@theme\s*\{([^}]*)\}/s);
    const appFonts = parseCustomProps(appThemeMatch?.[1] ?? "");
    const tokensFonts = parseCustomProps(tokensThemeMatch?.[1] ?? "");

    expect(tokensFonts["--font-sans"]).toBe(appFonts["--font-sans"]);
    expect(tokensFonts["--font-mono"]).toBe(appFonts["--font-mono"]);
  });
});

describe("@agoodway/goodbase-theme runtime helpers", () => {
  test("nextThemePreference cycles system -> dark -> light -> system", async () => {
    const { nextThemePreference } = await import("./src/index");
    expect(nextThemePreference("system")).toBe("dark");
    expect(nextThemePreference("dark")).toBe("light");
    expect(nextThemePreference("light")).toBe("system");
  });

  test("resolveTheme resolves explicit preferences directly", async () => {
    const { resolveTheme } = await import("./src/index");
    expect(resolveTheme("dark")).toBe("dark");
    expect(resolveTheme("light")).toBe("light");
  });
});
