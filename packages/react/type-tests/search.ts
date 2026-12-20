// Compile-only checks for generated search definitions. `bun run typecheck`
// fails when an expected error disappears.
import {
  useResolvedRecords,
  useSearch,
  useSuggestions,
} from "@agoodway/goodbase-react";

export function checks(accountSlug: string) {
  const products = useSuggestions({
    accountSlug,
    resource: "products",
    q: "",
    filters: { id: 1, status: true },
  });
  const price: number | null | undefined = products.data?.[0]?.metadata.price;
  // @ts-expect-error Internal metadata is not exposed to API clients.
  products.data?.[0]?.metadata.internal;
  // @ts-expect-error Hidden resources are not in the catalog.
  useSuggestions({ accountSlug, resource: "hidden", q: "" });
  // @ts-expect-error A typo is not a resource.
  useSuggestions({ accountSlug, resource: "custmoers", q: "" });
  useSuggestions({
    accountSlug,
    resource: "customers",
    q: "",
    // @ts-expect-error Undeclared filters are rejected.
    filters: { plan: "pro" },
  });
  useSuggestions({
    accountSlug,
    resource: "products",
    q: "",
    // @ts-expect-error Filter values keep their declared type.
    filters: { status: "true" },
  });
  useResolvedRecords({
    accountSlug,
    resource: "cities",
    ids: [],
    filters: { status: "active" },
  });
  // @ts-expect-error Products do not grant resolve.
  useResolvedRecords({ accountSlug, resource: "products", ids: [] });
  useSearch({ accountSlug, q: "", resources: ["customers", "products"] });
  // @ts-expect-error A picker-only resource cannot be searched.
  useSearch({ accountSlug, q: "", resource: "cities" });
  return price;
}
