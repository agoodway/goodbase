import { describe, expect, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import { AccountSwitcher, ThemeToggle } from "./index";

describe("@agoodway/goodbase-ui components", () => {
  test("renders AccountSwitcher options and ThemeToggle button", () => {
    const html = renderToStaticMarkup(
      <>
        <AccountSwitcher
          accounts={[
            { id: "1", name: "Acme", slug: "acme" },
            { id: "2", name: "Beta", slug: "beta" },
          ]}
          currentSlug="acme"
          onSelect={() => {}}
        />
        <ThemeToggle />
      </>,
    );

    expect(html).toContain("Acme (acme)");
    expect(html).toContain("Beta (beta)");
    expect(html).toContain("Theme: auto");
  });
});
