import { expect, test } from "bun:test";
import {
  AccountSwitcher,
  Button,
  Notice,
  Table,
  TableHead,
  TableHeaderCell,
  TableRow,
  Tag,
  ThemeToggle,
} from "./index";
import { click, find, setup } from "./test_dom";
const render = setup();
test("button styling, polymorphic link and disabled loading state", () => {
  render(
    <>
      <Button variant="soft" loading>
        Save
      </Button>
      <Button render={<a href="/next">Next</a>} />
    </>,
  );
  expect(find("button.gb-btn-soft").hasAttribute("disabled")).toBe(true);
  expect(find("button .gb-spinner").getAttribute("aria-hidden")).toBe("true");
  expect(find("button").getAttribute("aria-busy")).toBe("true");
  expect(find("a.gb-btn").textContent).toBe("Next");
});
test("components forward class names", () => {
  render(
    <>
      <AccountSwitcher
        accounts={[]}
        currentSlug=""
        onSelect={() => {}}
        className="custom"
      />
      <ThemeToggle className="custom" />
      <Tag className="custom">Code</Tag>
      <Notice className="custom">Done</Notice>
    </>,
  );
  expect(document.querySelectorAll(".custom")).toHaveLength(4);
});
test("header announces the current sort and requests its inverse", () => {
  let sort = "";
  render(
    <Table>
      <TableHead>
        <TableRow>
          <TableHeaderCell
            sortDirection="ascending"
            onSort={(direction) => {
              sort = direction;
            }}
          >
            Name
          </TableHeaderCell>
        </TableRow>
      </TableHead>
    </Table>,
  );
  click('th[aria-sort="ascending"] button');
  expect(sort).toBe("descending");
});
