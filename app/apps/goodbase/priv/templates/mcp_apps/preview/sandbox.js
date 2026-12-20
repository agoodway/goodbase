const frame = document.querySelector("iframe");
const host = new URL(document.referrer).origin;
window.addEventListener("message", ({ source, origin, data }) => {
  if (data?.jsonrpc !== "2.0") return;
  const reserved = data.method?.startsWith("ui/notifications/sandbox-");
  if (source === parent && origin === host) {
    if (
      data.method === "ui/notifications/sandbox-resource-ready" &&
      !frame.srcdoc
    ) {
      frame.srcdoc = data.params.html;
    } else if (!reserved) {
      frame.contentWindow.postMessage(data, "*");
    }
  } else if (source === frame.contentWindow && !reserved) {
    parent.postMessage(data, host);
  }
});
parent.postMessage(
  {
    jsonrpc: "2.0",
    method: "ui/notifications/sandbox-proxy-ready",
    params: {},
  },
  host,
);
