#!/usr/bin/env bun
import { swift } from "../codegen/swift";
import {
  removeSwiftPlugin,
  syncSwiftAppContract,
  syncSwiftPluginBundle,
} from "../codegen/swift-sync";

const [first, second, third = ".", fourth] = Bun.argv.slice(2);

if (!first) {
  console.error(
    "Usage:\n  goodbase-codegen-swift <target-dir>\n  goodbase-codegen-swift app <contract-dir> [ios-root]\n  goodbase-codegen-swift plugin <bundle-dir> [ios-root] [package-name]\n  goodbase-codegen-swift plugin-remove <plugin-id> [ios-root] [package-name]",
  );
  process.exit(1);
}

if (first === "app" && second) {
  await syncSwiftAppContract(second, third);
} else if (first === "plugin" && second) {
  await syncSwiftPluginBundle(second, third, fourth);
} else if (first === "plugin-remove" && second) {
  await removeSwiftPlugin(second, third, fourth);
} else {
  const { config, source } = swift(
    await Bun.file(`${first}/openapi.json`).json(),
  );
  await Bun.write(
    `${first}/openapi-generator-config.yaml`,
    `${JSON.stringify(config, null, 2)}\n`,
  );
  await Bun.write(`${first}/Operations.generated.swift`, source);
}
