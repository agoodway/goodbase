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
import { click, find, key, setup } from "./test_dom";
const render = setup();
test("linked and static citations announce their number and identify untitled sources", () => {
  const linked = {
    citation: 1,
    title: "Billing",
    source_id: "doc1",
    path: "/billing",
  };
  const plain = { citation: 2, title: "  ", source_id: "doc2", path: null };
  render(
    <>
      <Citation source={linked} />
      <Citation source={plain} />
      <CitationList sources={[linked, plain]} />
    </>,
  );
  expect(find("a.gb-citation").getAttribute("aria-label")).toBe(
    "Source 1: Billing",
  );
  expect(find("span.gb-citation .sr-only").textContent).toBe("Source 2: doc2");
  expect(find("nav li > span").textContent).toContain("doc2");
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
test("reasoning and runs expose status and expandable details", () => {
  render(
    <>
      <ReasoningBlock duration="2s">Context</ReasoningBlock>
      <RunList
        items={[
          { id: "1", label: "Fetch", status: "running", details: "Payload" },
        ]}
      />
    </>,
  );
  expect(find("summary").textContent).toContain("2s");
  expect(find("li summary").textContent).toContain("running");
  click("li summary");
  expect(find("li details").hasAttribute("open")).toBe(true);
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
  click(".gb-btn-primary");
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
