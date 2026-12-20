import { expect, test } from "bun:test";
import { useState } from "react";
import {
  Breadcrumbs,
  DrawerTrigger,
  SidebarDrawer,
  SkipLink,
  Tabs,
} from "./index";
import { click, find, key, setup } from "./test_dom";
const render = setup();
test("tabs wrap and keep just one stop", () => {
  render(
    <Tabs
      label="View"
      items={[
        { value: "1", label: "Raw", content: "One" },
        { value: "2", label: "Preview", content: "Two" },
      ]}
    />,
  );
  key('[role="tab"]', "ArrowLeft");
  expect(document.activeElement?.textContent).toBe("Preview");
  expect(document.querySelectorAll('[role="tab"][tabindex="0"]')).toHaveLength(
    1,
  );
  expect(find('[role="tabpanel"]:not([hidden])').textContent).toBe("Two");
});
test("skip link and custom breadcrumb links", () => {
  render(
    <>
      <SkipLink />
      <Breadcrumbs
        items={[{ label: "Start", href: "/" }, { label: "Here" }]}
        renderItem={(item) => (
          <a href={item.href} data-link>
            {item.label}
          </a>
        )}
      />
    </>,
  );
  expect(find("a").getAttribute("href")).toBe("#main");
  expect(find("[data-link]").textContent).toBe("Start");
  expect(find('[aria-current="page"]').textContent).toBe("Here");
});

test("drawer trigger, backdrop and close button share expanded state", () => {
  function Shell() {
    const [drawerOpen, setDrawerOpen] = useState(false);
    const drawer = {
      drawerOpen,
      setDrawerOpen,
      id: "projects",
      menuButtonRef: null,
      closeButtonRef: null,
    };
    return (
      <>
        <DrawerTrigger drawer={drawer} />
        <SidebarDrawer drawer={drawer} brand="Team">
          Projects
        </SidebarDrawer>
      </>
    );
  }
  render(<Shell />);
  const trigger = '[aria-controls="projects"]';
  expect(find(trigger).getAttribute("aria-expanded")).toBe("false");
  click(trigger);
  expect(find(trigger).getAttribute("aria-expanded")).toBe("true");
  expect(find("#projects").textContent).toContain("Projects");
  click('[aria-label="Close navigation menu"]');
  expect(find(trigger).getAttribute("aria-expanded")).toBe("false");
  click(trigger);
  click("#projects button");
  expect(
    document.querySelector('[aria-label="Close navigation menu"]'),
  ).toBeNull();
});
