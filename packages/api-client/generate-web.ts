import { utils } from "@hey-api/openapi-ts";
import { noAccountRoutes, operations } from "./codegen/contract";

/** Only the upstream client owns the default account-header policy. */
export function generateAccountMatchers(spec: unknown) {
  const entries = noAccountRoutes(spec).map(({ method, path }) => {
    const pattern = path
      .split(/\{[^/{}]+\}/)
      .map((literal) => literal.replace(/[.*+?^${}()|[\]\\]/g, "\\$&"))
      .join("[^/]+");
    return `  ['${method}', ${new RegExp(`^${pattern}/?$`)}],`;
  });
  return `// Generated from upstream OpenAPI access rules; do not edit.
export const noAccountRoutes: ReadonlyArray<[string, RegExp]> = [
${entries.join("\n")}
];
`;
}

/** Run after Hey API's clean generation, for both core and product specs. */
export async function generateWeb(spec: unknown, path: string) {
  const annotated = operations(spec);
  if (!annotated.length) return;
  const sdk = await Bun.file(`${path}/sdk.gen.ts`).text();
  const exports = sdk.split(/^export const /m).slice(1);
  const entries = annotated.map((operation) => {
    const name = utils.stringCase({ case: "camelCase", value: operation.id });
    const method = exports.find((entry) => entry.startsWith(`${name} = `));
    if (
      !method?.includes(`).${operation.method}<`) ||
      !method.includes(`url: '${operation.path}'`)
    ) {
      throw new Error(`Cannot match ${operation.id} to a Hey API SDK function`);
    }
    const { kind } = operation.policy;
    const pagination = kind === "query" && operation.policy.pagination;
    const factory = pagination
      ? "cursorQuery"
      : kind === "query"
        ? "query"
        : "mutation";
    const next = pagination ? `, page => page.${pagination.next}` : "";
    return `  ${name}: options.${factory}(${JSON.stringify(operation)}, sdk.${name}<true>${next}),`;
  });
  await Bun.write(
    `${path}/goodbase.gen.ts`,
    `// Generated from x-goodbase; do not edit.
import * as options from '@agoodway/goodbase-api-client/operation-options';
import * as sdk from './sdk.gen';

export const goodbase = {
${entries.join("\n")}
};
`,
  );
  const queries = Bun.file(`${path}/@tanstack/react-query.gen.ts`);
  await Bun.write(
    queries,
    `${await queries.text()}\nexport { goodbase } from '../goodbase.gen';\n`,
  );
}
