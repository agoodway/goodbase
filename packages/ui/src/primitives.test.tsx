import { expect, test } from "bun:test";
import {
  Button,
  Notice,
  Table,
  TableHead,
  TableHeaderCell,
  TableRow,
} from "./index";
import { click, find, setup } from "./test_dom";
const render = setup();

test("button defaults to type button", () => {
  render(<Button>Save</Button>);
  expect(find("button").getAttribute("type")).toBe("button");
});

test("loading button disables clicks, announces busy state and hides decorative spinner", () => {
  let clicked = false;
  render(
    <Button
      variant="soft"
      loading
      onClick={() => {
        clicked = true;
      }}
    >
      Save
    </Button>,
  );
  const button = find("button") as HTMLButtonElement;
  expect(button.disabled).toBe(true);
  expect(button.getAttribute("aria-busy")).toBe("true");
  expect(find('button [aria-hidden="true"]')).toBeDefined();
  click("button");
  expect(clicked).toBe(false);
});

test("button with render prop preserves the link element without button-only attributes", () => {
  render(<Button render={<a href="/next">Next</a>} />);
  const link = find('a[href="/next"]');
  expect(link.textContent).toBe("Next");
  expect(link.getAttribute("type")).toBeNull();
});

test("notice uses alert role for errors and status role for non-errors", () => {
  render(
    <>
      <Notice kind="error" title="Failed">
        Try again
      </Notice>
      <Notice kind="info" title="Saved">
        All changes synced
      </Notice>
    </>,
  );
  expect(find('[role="alert"]').textContent).toContain("Failed");
  expect(find('[role="alert"]').textContent).toContain("Try again");
  expect(find('[role="status"]').textContent).toContain("Saved");
  expect(find('[role="status"]').textContent).toContain("All changes synced");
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
