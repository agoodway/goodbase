import type { McpUiResourceCsp } from "@modelcontextprotocol/ext-apps/app-bridge";

// Only accept origins, never raw CSP expressions or additional directives.
function domains(values: string[] = []) {
  for (const value of values) {
    if (!/^(?:https?|wss?):\/\/(?:\*\.)?[a-z0-9.-]+(?::\d+)?$/i.test(value)) {
      throw new Error("Invalid preview CSP origin");
    }
  }
  return values.join(" ");
}

export function policy(csp: McpUiResourceCsp = {}) {
  const assets = domains(csp.resourceDomains);
  return [
    "default-src 'none'",
    "object-src 'none'",
    "form-action 'none'",
    `script-src 'self' 'unsafe-inline' ${assets}`,
    `style-src 'unsafe-inline' ${assets}`,
    `img-src data: ${assets}`,
    `media-src data: ${assets}`,
    `font-src ${assets || "'none'"}`,
    `connect-src ${domains(csp.connectDomains) || "'none'"}`,
    `frame-src ${domains(csp.frameDomains) || "'none'"}`,
    `base-uri ${domains(csp.baseUriDomains) || "'none'"}`,
  ].join("; ");
}
