import { expect, test } from "bun:test";
import {
  ApprovalCard,
  Bubble,
  Citation,
  CitationList,
  Composer,
  Message,
  Meter,
  ReasoningBlock,
  RunList,
  SecretCard,
} from "./index";
import { click, clickButton, find, key, setup } from "./test_dom";
const render = setup();

test("linked citation links to its path and announces number and title", () => {
  render(
    <Citation
      source={{
        citation: 1,
        title: "Billing",
        source_id: "doc1",
        path: "/billing",
      }}
    />,
  );
  const link = find('a[href="/billing"]');
  expect(link.getAttribute("aria-label")).toBe("Source 1: Billing");
  expect(link.textContent).toBe("1");
});

test("unlinked untitled citation falls back to source_id without rendering a link", () => {
  render(
    <Citation
      source={{ citation: 2, title: "  ", source_id: "doc2", path: null }}
    />,
  );
  expect(document.querySelector("a")).toBeNull();
  expect(document.body.textContent).toContain("Source 2: doc2");
});

test("citation list links sources with paths and falls back to source_id for untitled items", () => {
  render(
    <CitationList
      sources={[
        { citation: 1, title: "Billing", source_id: "doc1", path: "/billing" },
        { citation: 2, title: "  ", source_id: "doc2", path: null },
      ]}
    />,
  );
  const items = Array.from(
    document.querySelectorAll('nav[aria-label="Sources"] li'),
  );
  expect(items).toHaveLength(2);
  expect(items[0]?.querySelector('a[href="/billing"]')?.textContent).toContain(
    "Billing",
  );
  expect(items[1]?.querySelector("a")).toBeNull();
  expect(items[1]?.textContent).toContain("doc2");
});

test("messages render author, streaming state and attachments", () => {
  render(
    <>
      {/* biome-ignore lint/a11y/useValidAriaRole: Conversation role maps to data-role. */}
      <Bubble role="user">Question</Bubble>
      <Message author="Assistant" streaming attachments="File">
        Answer
      </Message>
    </>,
  );
  expect(find('[data-role="user"]').textContent).toBe("Question");
  expect(find('article [aria-busy="true"]').textContent).toContain("Answer");
  expect(find("article").textContent).toContain("File");
});
test("composer distinguishes newline, send and stop", () => {
  const actions: string[] = [];
  const props = {
    onSubmit: (text: string) => actions.push(text),
    onStop: () => actions.push("stop"),
  };
  render(<Composer {...props} />);
  const area = find("textarea") as HTMLTextAreaElement;
  area.value = "Hello";
  key("textarea", "Enter", true);
  expect(actions).toEqual([]);
  key("textarea", "Enter");
  render(<Composer {...props} streaming />);
  key("textarea", "Enter");
  click("button");
  expect(actions).toEqual(["Hello", "stop"]);
});
test("reasoning block exposes its duration and body inside expandable details", () => {
  render(<ReasoningBlock duration="2s">Context</ReasoningBlock>);
  expect(find("details summary").textContent).toContain("2s");
  expect(find("details").textContent).toContain("Context");
});

test("run list wraps items with details in expandable details and leaves plain items inline", () => {
  render(
    <RunList
      items={[
        { id: "1", label: "Fetch", status: "running", details: "Payload" },
        { id: "2", label: "Parse", status: "done" },
      ]}
    />,
  );
  const items = Array.from(document.querySelectorAll("ol > li"));
  expect(items[0]?.querySelector("details summary")?.textContent).toContain(
    "running",
  );
  expect(items[0]?.querySelector("details")?.textContent).toContain("Payload");
  expect(items[1]?.querySelector("details")).toBeNull();
  expect(items[1]?.textContent).toContain("done");
});

test("approval only offers decisions while pending", () => {
  let decision = "";
  const props = {
    title: "Publish",
    risk: "High",
    onApprove: () => {
      decision = "yes";
    },
    onReject: () => {
      decision = "no";
    },
  };
  render(<ApprovalCard {...props} />);
  clickButton("Approve");
  expect(decision).toBe("yes");
  render(<ApprovalCard {...props} status="approved" />);
  expect(document.querySelector("button")).toBeNull();
});
test("secret remains out of markup, clears on submission and disappears on resolution", () => {
  let submitted = "";
  const props = {
    label: "Token",
    onSubmit: (value: string) => {
      submitted = value;
    },
  };
  render(<SecretCard {...props} />);
  const input = find('input[type="password"]') as HTMLInputElement;
  input.value = "private-key";
  click('button[type="button"]');
  expect(input.type).toBe("text");
  expect(document.body.innerHTML).not.toContain("private-key");
  click('button[type="submit"]');
  expect(submitted).toBe("private-key");
  expect(input.value).toBe("");
  render(<SecretCard {...props} status="submitted" />);
  expect(document.querySelector("input")).toBeNull();
  expect(document.body.innerHTML).not.toContain("private-key");
});
test("meter describes thresholds in words", () => {
  render(<Meter label="Quota" value={95} max={100} warnAt={75} errorAt={90} />);
  expect(find('[role="meter"]').getAttribute("aria-valuetext")).toContain(
    "error",
  );
});
