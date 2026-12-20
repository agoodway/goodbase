#!/usr/bin/env bun
import {
  removeWebPlugin,
  syncWebAppContract,
  syncWebPluginBundle,
} from "../codegen/web-sync";

const [command, arg1, arg2 = "."] = Bun.argv.slice(2);

if (command === "app" && arg1) {
  await syncWebAppContract(arg1, arg2);
} else if (command === "plugin" && arg1) {
  await syncWebPluginBundle(arg1, arg2);
} else if (command === "plugin-remove" && arg1) {
  await removeWebPlugin(arg1, arg2);
} else {
  console.error(
    "Usage:\n  goodbase-codegen-web app <contract-dir> [client-root]\n  goodbase-codegen-web plugin <bundle-dir> [client-root]\n  goodbase-codegen-web plugin-remove <plugin-id> [client-root]",
  );
  process.exit(1);
}
