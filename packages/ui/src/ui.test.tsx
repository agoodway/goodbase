import { describe, expect, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import { AccountSwitcher } from "./account_switcher";
import { Button, Notice, Panel, StatusBadge, Tag } from "./primitives";
import { ThemeToggle } from "./theme_toggle";

describe("@agoodway/goodbase-ui components", () => {
  test("renders Panel, Button, StatusBadge, Tag, and Notice with expected structure and semantics", () => {
    const html = renderToStaticMarkup(
      <Panel title="Status" actions={<Button variant="primary">Save</Button>}>
        <StatusBadge kind="primary" dot>
          Active
        </StatusBadge>
        <Tag>api:read</Tag>
        <Notice kind="error" title="Failed">
          Try again
        </Notice>
        <Notice kind="info" title="Saved">
          All changes synced
        </Notice>
      </Panel>,
    );

    expect(html).toContain("<section");
    expect(html).toContain("<h2");
    expect(html).toContain(">Status</h2>");
    expect(html).toMatch(/<button[^>]*type="button"[^>]*>Save<\/button>/);
    expect(html).toContain('aria-hidden="true"');
    expect(html).toContain("Active");
    expect(html).toMatch(/<code[^>]*>api:read<\/code>/);
    expect(html).toMatch(/role="alert"[^>]*>.*Failed.*Try again/s);
    expect(html).toMatch(/role="status"[^>]*>.*Saved.*All changes synced/s);
  });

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
