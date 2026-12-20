import {
  type App,
  type AppEventMap,
  McpUiToolMetaSchema,
} from "@modelcontextprotocol/ext-apps";
import { z } from "zod";
import "./board.css";

const rows = z.array(z.object({ id: z.string(), title: z.string() }));
type Result = AppEventMap["toolresult"];

// An account change starts a new host connection and a fresh mount.
export function mount(app: App, root: HTMLElement, toolName: string) {
  const doc = root.ownerDocument;
  const board = doc.createElement("main");
  board.className = "board";
  const header = doc.createElement("header");
  const heading = doc.createElement("h1");
  const action = doc.createElement("button");
  const content = doc.createElement("div");
  const title = doc.createElement("h2");
  title.tabIndex = -1;
  const back = doc.createElement("button");
  back.textContent = "All notes";
  back.onclick = () => select(null);
  const status = doc.createElement("p");
  status.setAttribute("role", "status");
  header.append(heading, action);
  board.append(header, status, content);
  root.replaceChildren(board);

  let notes: z.infer<typeof rows> | undefined;
  let selected: string | null = null;
  let pending: AbortController | undefined;
  let disposed = false;
  let initialFinished = false;
  let message = "";
  const dark = doc.defaultView?.matchMedia("(prefers-color-scheme: dark)");

  function connected() {
    if (disposed) return;
    const context = app.getHostContext();
    const capabilities = app.getHostCapabilities();
    board.dataset.theme = context?.theme ?? (dark?.matches ? "dark" : "light");
    const bounds = context?.containerDimensions;
    const width =
      bounds && ("width" in bounds ? bounds.width : bounds.maxWidth);
    const height =
      bounds && ("height" in bounds ? bounds.height : bounds.maxHeight);
    board.style.maxWidth = width === undefined ? "" : `${width}px`;
    board.style.maxHeight = height === undefined ? "" : `${height}px`;
    const ui = McpUiToolMetaSchema.safeParse(
      context?.toolInfo?.tool._meta?.ui ?? {},
    );
    action.hidden =
      !capabilities?.serverTools ||
      !ui.success ||
      ui.data.visibility?.includes("app") === false;
    action.textContent = notes ? "Refresh" : "Load notes";
    action.setAttribute("aria-disabled", String(!!pending));
    const hint = !capabilities
      ? "Connecting…"
      : action.hidden
        ? "Ask in chat to refresh the board."
        : "";
    const empty = notes?.length === 0 ? "No notes yet." : "";
    const text = [message, empty, hint].filter(Boolean).join(" ");
    if (status.textContent !== text) status.textContent = text;
  }

  function render(navigatingTo?: string) {
    if (!notes) return;
    const note = notes.find((row) => row.id === selected);
    if (note) {
      title.textContent = note.title || "Untitled note";
      if (navigatingTo === undefined && content.contains(title)) return;
      const id = doc.createElement("span");
      id.textContent = note.id;
      heading.replaceChildren("Note / ", id);
      content.replaceChildren(title, back);
      content.scrollTop = 0;
      if (navigatingTo !== undefined) {
        board.scrollTop = 0;
        doc.defaultView?.scrollTo(0, 0);
        title.focus({ preventScroll: true });
      }
      return;
    }

    const focused = content.querySelector<HTMLElement>(":focus");
    const restoreFocus =
      navigatingTo ??
      (doc.hasFocus() && focused
        ? (selected ?? focused.dataset.noteId)
        : undefined);
    content.replaceChildren();
    selected = null;
    heading.textContent = `Notes / ${notes.length}`;
    if (
      restoreFocus !== undefined &&
      !notes.some((row) => row.id === restoreFocus)
    ) {
      action.focus();
    }
    if (!notes.length) return;

    const list = doc.createElement("ul");
    content.append(list);
    for (const { id, title } of notes) {
      const item = doc.createElement("li");
      const button = doc.createElement("button");
      button.dataset.noteId = id;
      const label = doc.createElement("code");
      label.textContent = id;
      button.append(label, title || "Untitled note");
      button.onclick = () => select(id);
      item.append(button);
      list.append(item);
      if (restoreFocus === id) button.focus();
    }
  }

  function select(id: string | null) {
    if (disposed) return;
    const next = notes && !notes.some((row) => row.id === id) ? null : id;
    if (selected === next) return;
    const previous = selected;
    selected = next;
    render(next ?? previous ?? undefined);
  }

  function accept(result: Result | undefined, source: "host" | "manual") {
    const parsed = rows.safeParse(result?.structuredContent?.notes);
    if (result?.isError || !parsed.success) {
      if (pending) return;
      message = notes
        ? "Could not refresh. Showing previous notes."
        : "Could not load notes.";
    } else {
      initialFinished = true;
      message = "";
      if (source === "manual" || pending) {
        const verb = notes ? "Refreshed" : "Loaded";
        const count = parsed.data.length;
        message = count
          ? `${verb} ${count} ${count === 1 ? "note" : "notes"}.`
          : `${verb}.`;
      }
      notes = parsed.data;
      pending?.abort();
      pending = undefined;
      render();
    }
    connected();
  }

  function initial(result: Result) {
    if (initialFinished) return;
    initialFinished = true;
    accept(result, "host");
  }

  function cancelled() {
    if (initialFinished) return;
    initialFinished = true;
    // The notification belongs to the original tool, not a user-initiated call.
    if (pending) return;
    message = "Loading cancelled.";
    connected();
  }

  async function refresh() {
    if (disposed || pending || action.hidden) return;
    pending = new AbortController();
    const { signal } = pending;
    message = notes ? "Refreshing…" : "Loading notes…";
    connected();
    const result = await app
      .callServerTool({ name: toolName, arguments: {} }, { signal })
      .catch(() => undefined);
    if (signal.aborted) return;
    pending = undefined;
    accept(result, "manual");
  }

  heading.textContent = "Notes";
  action.onclick = refresh;
  board.onkeydown = (event) => {
    if (event.key === "Escape") select(null);
  };
  app.addEventListener("toolinput", connected);
  app.addEventListener("toolresult", initial);
  app.addEventListener("toolcancelled", cancelled);
  app.addEventListener("hostcontextchanged", connected);
  dark?.addEventListener("change", connected);
  connected();

  function dispose() {
    if (disposed) return;
    disposed = true;
    app.removeEventListener("toolinput", connected);
    app.removeEventListener("toolresult", initial);
    app.removeEventListener("toolcancelled", cancelled);
    app.removeEventListener("hostcontextchanged", connected);
    dark?.removeEventListener("change", connected);
    pending?.abort();
    notes = undefined;
    selected = null;
    content.replaceChildren();
    board.remove();
  }

  return { select, connected, dispose };
}
