// Mirrors GoodBase.SearchWeb.Api.SearchJSON. A downstream SDK generated
// without the optional Search app has none of these response types.
export interface SearchHighlightRange {
  start: number;
  end: number;
}
export interface SearchResult {
  resource: string;
  id: string;
  title: string | null;
  subtitle?: string | null;
  description?: string | null;
  icon?: string | null;
  image?: string | null;
  badge?: string | null;
  path?: string | null;
  metadata: Record<string, unknown>;
  /** Half-open UTF-16 ranges per presented field. */
  highlights: Record<string, SearchHighlightRange[]>;
}
export interface SearchGroup {
  resource: string;
  label: string;
  status: "ok" | "failed";
  next_after?: string | null;
  reason?: "timeout" | "resource_failed";
  retry_after?: string;
}
export interface GroupedSearchResponse {
  data: SearchResult[];
  groups: SearchGroup[];
  partial: boolean;
  warnings: { resource: string; reason: string }[];
}
export interface FlatSearchResponse {
  data: SearchResult[];
  next_after: string | null;
}
export interface SearchLimits {
  suggest_default: number;
  suggest_max: number;
  search_default: number;
  search_max: number;
  resolve_max: number;
  term_max: number;
}
export interface SearchResourceInfo {
  name: string;
  label: string;
  operations: ("search" | "suggest" | "resolve" | "retrieve" | "similar")[];
  filters: Record<
    string,
    { type: string; values: string[] | null; operators: "eq"[] }
  >;
  metadata: Record<string, { type: string; nullable: boolean }>;
}
export interface SearchResourceList {
  data: SearchResourceInfo[];
  limits: SearchLimits;
}

export interface RelatedRecord {
  resource: string;
  id: string;
  source_id: string;
  title: string | null;
  path: string | null;
  version: number;
  score: number;
}

export interface Passage extends RelatedRecord {
  citation: number;
  section: string | null;
  position: number;
  start: number | null;
  end: number | null;
  content: string;
}

export interface SimilarResponse {
  data: RelatedRecord[];
  strategy: "keyword" | "hybrid" | "semantic";
  partial: boolean;
  warnings: { reason: string }[];
  coverage: { embedded: number; total: number } | null;
}

export interface RetrievalResponse extends SimilarResponse {
  data: Passage[];
  format: "text" | "markdown" | "structured";
  context: string;
  token_count: number;
  token_count_estimated: boolean;
  omitted_count: number;
  omission_reason: "max_tokens" | null;
}
