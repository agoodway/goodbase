import {
  type SimilarRequest,
  searchTermLength,
  useSimilar,
} from "@agoodway/goodbase-react";
import { Button, Notice, SearchResultList } from "@agoodway/goodbase-ui";
import { useEffect, useState } from "react";

export type RelatedRecordsProps = Omit<SimilarRequest, "source_id" | "q"> & {
  accountSlug: string;
} & (
    | { sourceId: string; query?: never }
    | { query: string; sourceId?: never; minChars?: number; debounce?: number }
  );

/** Debouncing only enables the button. Typing never sends a query. */
export function RelatedRecords(props: RelatedRecordsProps) {
  const { accountSlug, resource, strategy, filters, limit } = props;
  const related = useSimilar({ accountSlug });
  const draft = props.query;
  const min = "minChars" in props ? (props.minChars ?? 30) : 30;
  const delay = "debounce" in props ? (props.debounce ?? 750) : 750;
  const [settled, setSettled] = useState(draft);
  useEffect(() => {
    const timer = setTimeout(() => setSettled(draft), delay);
    return () => clearTimeout(timer);
  }, [draft, delay]);
  const length = searchTermLength(draft);
  const short = draft !== undefined && length < min;
  const long = length > 8000;
  const body: SimilarRequest = {
    resource,
    strategy,
    filters,
    limit,
    ...(props.query !== undefined
      ? { q: props.query }
      : { source_id: props.sourceId }),
  };
  const current = JSON.stringify(related.variables) === JSON.stringify(body);
  const duplicate = draft !== undefined;
  return (
    <div aria-live="polite" className="gb-search-results">
      <div>
        <Button
          size="sm"
          loading={related.isPending}
          disabled={short || long || (duplicate && settled !== draft)}
          onClick={() => related.mutate(body)}
        >
          {duplicate ? "Check for duplicates" : "Find related records"}
        </Button>
      </div>
      {long ? (
        <small>Shorten the draft to 8,000 characters or fewer.</small>
      ) : short ? (
        <small>Enter at least {min} characters.</small>
      ) : null}
      {current && related.data?.partial && (
        <Notice kind="warning">Some matches may be missing.</Notice>
      )}
      {current && (
        <SearchResultList
          label={duplicate ? "Potential duplicates" : "Related records"}
          loading={related.isPending}
          error={
            related.isError ? "Could not check matches. Try again." : undefined
          }
          empty="No matches found"
          emptyDescription=""
          items={(related.data?.data ?? []).map((row) => ({
            value: row.id,
            label: row.title?.trim() || row.id,
            href: row.path,
          }))}
        />
      )}
    </div>
  );
}
