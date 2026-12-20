import {
  type SearchGroupState,
  type SearchHit,
  type SearchParams,
  searchTermLength,
  useInfiniteSearch,
} from "@agoodway/goodbase-react";
import {
  Notice,
  SearchInput,
  type SearchResultItem,
  SearchResultList,
} from "@agoodway/goodbase-ui";
import { type ReactNode, useEffect, useState } from "react";

export interface ResourceSearchProps extends Omit<SearchParams, "q"> {
  label?: string;
  /** Controlled term, such as a validated router search param. */
  q?: string;
  onQChange?: (q: string) => void;
  debounce?: number;
  placeholder?: string;
  renderLink?: (item: SearchResultItem, children: ReactNode) => ReactNode;
  className?: string;
}

const item = (hit: SearchHit): SearchResultItem => ({
  value: `${hit.resource}:${hit.id}`,
  label: hit.title?.trim() ? hit.title : hit.id,
  description: hit.subtitle,
  highlights: hit.highlights,
  href: hit.path,
});

const failure = (error: unknown) =>
  error ? "Search is unavailable. Try again." : undefined;

/**
 * A search box with grouped or single-resource results. Each group loads
 * more, or retries after a failure, on its own.
 */
export function ResourceSearch({
  label = "Search",
  q,
  onQChange,
  debounce = 250,
  placeholder,
  renderLink,
  className,
  ...params
}: ResourceSearchProps) {
  const [draft, setDraft] = useState(q ?? "");
  const [term, setTerm] = useState(q ?? "");
  useEffect(() => {
    if (q !== undefined) {
      setDraft(q);
      setTerm(q);
    }
  }, [q]);
  useEffect(() => {
    const timer = setTimeout(() => {
      setTerm(draft);
      if (draft !== q) onQChange?.(draft);
    }, debounce);
    return () => clearTimeout(timer);
  }, [draft, debounce, q, onQChange]);
  const search = useInfiniteSearch({ ...params, q: term });
  const length = searchTermLength(draft);
  const short = length < (params.minChars ?? 1);
  const searching = search.isEnabled && length > 0 && !short;
  const shown = search.groups.filter(
    (state) =>
      state.results.length > 0 ||
      state.hasMore ||
      state.status === "failed" ||
      state.error,
  );
  const group = (state: SearchGroupState) => (
    <SearchResultList
      key={state.resource}
      label={state.label}
      items={state.results.map(item)}
      empty="Matches available"
      emptyDescription="Load more to see matches in this group."
      error={state.status === "failed" ? failure(true) : failure(state.error)}
      onRetry={
        state.status === "failed" || state.error ? state.loadMore : undefined
      }
      hasMore={state.status === "ok" && state.hasMore}
      loadingMore={state.isFetching}
      onLoadMore={state.loadMore}
      renderLink={renderLink}
    />
  );
  return (
    <div
      className={["gb-resource-search grid gap-4", className]
        .filter(Boolean)
        .join(" ")}
    >
      <SearchInput
        label={label}
        value={draft}
        onInputChange={setDraft}
        placeholder={placeholder}
        loading={searching && (search.isFetching || draft !== term)}
      />
      {params.enabled !== false && length > 0 && short && (
        <p>Type {params.minChars} or more characters</p>
      )}
      {searching &&
        (search.isError ? (
          <Notice kind="error">{failure(search.error)}</Notice>
        ) : search.grouped ? (
          <>
            {search.partial && (
              <Notice kind="warning">Some results could not be loaded.</Notice>
            )}
            {shown.map(group)}
            {!search.isPending && shown.length === 0 && (
              <SearchResultList items={[]} />
            )}
          </>
        ) : (
          <SearchResultList
            items={search.results.map(item)}
            loading={search.isPending}
            error={failure(search.moreError)}
            onRetry={search.moreError ? search.loadMore : undefined}
            hasMore={search.hasMore}
            loadingMore={search.isFetchingMore}
            onLoadMore={search.loadMore}
            renderLink={renderLink}
          />
        ))}
    </div>
  );
}
