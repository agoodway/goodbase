import { z } from "zod";
import view from "./view.json";

const name = z.string().regex(/^[a-z][a-z0-9_]*$/);
const { app, tool } = z
  .object({ app: name, tool: name, uri: z.url().startsWith("ui://").min(6) })
  .parse(view);

const { outputs, metafile } = await Bun.build({
  entrypoints: ["./index.html"],
  files: {
    "./index.html": `<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>${tool}</title>
</head>
<body>
  <div id="root"></div>
  <script type="module" src="./src/entry.ts"></script>
</body>
</html>`,
  },
  target: "browser",
  compile: true,
  minify: true,
  metafile: true,
});

const [html] = outputs;
if (!html || outputs.length !== 1 || html.loader !== "html" || !metafile) {
  throw new Error("Expected a single self-contained HTML document");
}
for (const input of Object.values(metafile.inputs)) {
  for (const dependency of input.imports) {
    if (dependency.external && !dependency.path.startsWith("data:")) {
      throw new Error(
        `Bundle the external dependency locally: ${dependency.path}`,
      );
    }
  }
}

const path = `../../../../app/apps/${app}/priv/mcp_apps/${tool}.html`;
await Bun.write(path, html);
console.log(`Built ${path}`);
