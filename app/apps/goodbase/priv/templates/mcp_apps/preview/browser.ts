import { PostMessageTransport } from "@modelcontextprotocol/ext-apps/app-bridge";
import { type View, previewBridge } from "./bridge";

function element<K extends keyof HTMLElementTagNameMap>(tag: K) {
  const node = document.querySelector(tag);
  if (!node) throw new Error(`Missing preview ${tag}`);
  return node;
}

const frame = element("iframe");
const button = element("button");
const status = element("output");

async function post(path: string, body?: string) {
  const response = await fetch(path, { method: "POST", body });
  if (!response.ok) throw new Error("Preview request denied or unavailable.");
  return response.json();
}

async function preview() {
  const view: View & { proxy: string; mode: string } = await post("/open");
  element("code").textContent = view.modelTools.join(", ");
  const proxy = frame.contentWindow;
  if (!proxy) throw new Error("Missing sandbox window");
  const dark = matchMedia("(prefers-color-scheme: dark)");
  const theme = () => (dark.matches ? "dark" : "light");
  const { bridge, close } = previewBridge(view, theme(), (name) =>
    post("/call", name),
  );
  const onTheme = () =>
    bridge.setHostContext({ theme: theme(), toolInfo: { tool: view.tool } });
  function onInitialized() {
    if (!bridge.getAppVersion()) return;
    clearTimeout(timer);
    dark.addEventListener("change", onTheme);
    status.textContent = `${view.mode} / ${view.tool.name}`;
  }
  // The host sets the available width. Feeding the app's viewport width back
  // into the frame can shrink it on every resize at different pixel scales.
  bridge.onsizechange = ({ height }) => {
    if (height !== undefined)
      frame.height = String(Math.max(1, Math.ceil(height)));
  };

  function onPageHide(event: PageTransitionEvent) {
    if (!event.persisted) void stop();
  }

  async function stop(message = "Preview closed. Reload to start again.") {
    if (button.disabled) return;
    button.disabled = true;
    button.onclick = null;
    clearTimeout(timer);
    bridge.removeEventListener("initialized", onInitialized);
    window.removeEventListener("pagehide", onPageHide);
    dark.removeEventListener("change", onTheme);
    try {
      await close();
      status.textContent = message;
    } catch {
      status.textContent = "Preview disconnected without a teardown reply.";
    }
    frame.remove();
  }
  const timer = window.setTimeout(() => {
    void stop(
      "The view did not start. Check its script, rebuild, then reload.",
    );
  }, 10_000);
  bridge.addEventListener("initialized", onInitialized);
  bridge.onrequestteardown = () => stop();
  button.onclick = () => stop();
  button.disabled = false;
  window.addEventListener("pagehide", onPageHide);
  try {
    await bridge.connect(new PostMessageTransport(proxy, proxy));
    if (button.disabled) return;
    frame.src = view.proxy;
    frame.hidden = false;
  } catch {
    await stop("Cannot connect to the preview sandbox. Reload to try again.");
  }
}

preview().catch(() => {
  frame.remove();
  status.textContent =
    "Cannot open the view. Check tool access and the build, then reload.";
});
