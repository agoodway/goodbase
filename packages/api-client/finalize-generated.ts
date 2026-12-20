import { generateAccountMatchers, generateWeb } from "./generate-web";
import spec from "./openapi.json";

// Hey API supports per-operation mutation metadata, but not retry or networkMode.
// Fail generation if its output changes rather than silently allowing replays.
const queries = Bun.file("src/generated/@tanstack/react-query.gen.ts");
let source = await queries.text();
for (const action of ["Retrieve", "Similar"]) {
  if (!(`/api/v1/search/${action.toLowerCase()}` in spec.paths)) continue;
  const operation = `goodBaseSearchWebApiSearchController${action}`;
  const target = `mutationFn: async (fnOptions) => {
            const { data } = await ${operation}(`;
  if (source.split(target).length !== 2) {
    throw new Error(`Expected exactly one generated mutation for ${operation}`);
  }
  source = source.replace(
    target,
    `retry: false,
        networkMode: 'always',
        ${target}`,
  );
}
for (const operation of ["getAccountUsage", "getAccountProfile"]) {
  const start = source.indexOf(`export const ${operation}InfiniteOptions =`);
  const end = source.indexOf("\n};", start);
  if (start === -1 || end === -1)
    throw new Error(`Missing ${operation} infinite query`);
  const original = source.slice(start, end);
  const updated = original.replace(/^[ ]*\/\/ @ts-ignore\n/gm, "").replace(
    "        queryFn:",
    `        initialPageParam: options?.query?.page ?? 1,
        getNextPageParam: (last, _, param) => {
            const page = typeof param === 'number' ? param : param.query?.page ?? 1;
            return page * (options?.query?.page_size ?? 50) < last.total ? page + 1 : undefined;
        },
        queryFn:`,
  );
  if (!updated.includes("getNextPageParam:"))
    throw new Error(`Unexpected ${operation} query`);
  source = source.slice(0, start) + updated + source.slice(end);
}
await Bun.write(queries, source);
await generateWeb(spec, "src/generated");
await Bun.write(
  "src/generated/account-scope.gen.ts",
  generateAccountMatchers(spec),
);

const types = Bun.file("src/generated/types.gen.ts");
await Bun.write(
  types,
  (await types.text())
    .replace(
      /\/\*\*\n \* (RetrievalResponse|SimilarRequest|RetrievalRequest|AccountProfileResult|AccountProfilePage|AccountProfilePreview)\n \*\/\n(?=export type \1 =)/g,
      "",
    )
    .replace(
      / {4}\/\*\*\n {5}\* Result\n {5}\*\/\n(?= {4}200: AccountProfile(?:Result|Page|Preview);)/g,
      "",
    ),
);
