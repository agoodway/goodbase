import {
  type SearchFilters,
  type SearchHit,
  type SearchResourceFor,
  type SearchResourceName,
  searchTermLength,
  useResolvedRecords,
  useSuggestions,
} from "@agoodway/goodbase-react";
import { AsyncCombobox, type SearchOption } from "@agoodway/goodbase-ui";
import { useEffect, useRef, useState } from "react";

interface Common<R extends SearchResourceName> {
  accountSlug: string;
  resource: R;
  label: string;
  /** A declared profile, shared by suggestions and resolution; `typeahead` by default. */
  profile?: string;
  filters?: SearchFilters<R>;
  disabled?: boolean;
  placeholder?: string;
  name?: string;
  limit?: number;
  debounce?: number;
  minChars?: number;
  className?: string;
}
export interface SingleResourceAutocompleteProps<R extends SearchResourceName>
  extends Common<R> {
  multiple?: false;
  value: string | null;
  onChange: (value: string | null) => void;
}
export interface MultipleResourceAutocompleteProps<R extends SearchResourceName>
  extends Common<R> {
  multiple: true;
  value: readonly string[];
  onChange: (value: string[]) => void;
}
export type ResourceAutocompleteProps<R extends SearchResourceName> =
  | SingleResourceAutocompleteProps<R>
  | MultipleResourceAutocompleteProps<R>;

const option = (hit: SearchHit): SearchOption => ({
  value: hit.id,
  label: hit.title?.trim() ? hit.title : hit.id,
  description: hit.subtitle,
  highlights: hit.highlights,
});

/**
 * A picker over one search resource. Suggestions and resolution share the
 * profile and filters. A selected ID is removed only after every resolution
 * batch for the current scope, filters and selection confirms it is gone, and
 * then with one `onChange`. Errors and partial results never clear it.
 */
export function ResourceAutocomplete<
  R extends SearchResourceFor<"suggest"> & SearchResourceFor<"resolve">,
>(props: ResourceAutocompleteProps<R>) {
  const {
    accountSlug,
    resource,
    label,
    profile,
    filters,
    disabled,
    placeholder,
    name,
    limit,
    debounce,
    minChars,
    className,
  } = props;
  const [input, setInput] = useState("");
  const [chosen, setChosen] = useState<ReadonlyMap<string, SearchOption>>(
    new Map(),
  );
  const ids: readonly string[] = props.multiple
    ? props.value
    : props.value
      ? [props.value]
      : [];
  const suggestions = useSuggestions({
    accountSlug,
    resource,
    q: input,
    profile,
    filters,
    limit,
    debounce,
    minChars,
    enabled: !disabled,
  });
  const resolved = useResolvedRecords({
    accountSlug,
    resource,
    ids,
    profile,
    filters,
    enabled: ids.length > 0,
  });

  const selection = JSON.stringify([
    accountSlug,
    resource,
    profile,
    filters,
    ids,
  ]);
  const notified = useRef({ selection, missing: "" });
  const { missing, confirmed } = resolved;
  const { multiple, onChange } = props;
  useEffect(() => {
    if (
      notified.current.selection !== selection ||
      (confirmed && !missing.length)
    ) {
      notified.current = { selection, missing: "" };
    }
    if (!missing.length) return;
    const removal = JSON.stringify(missing);
    if (notified.current.missing === removal) return;
    notified.current.missing = removal;
    if (multiple) onChange(ids.filter((id) => !missing.includes(id)));
    else onChange(null);
  }, [selection, confirmed, missing, ids, multiple, onChange]);

  const options = suggestions.isDebouncing
    ? []
    : (suggestions.data?.map(option) ?? []);
  const selected = ids.flatMap((id) => {
    const record = resolved.records.get(id);
    const known = record ? option(record) : chosen.get(id);
    return known ? [known] : [];
  });
  const remember = (values: readonly string[]) =>
    setChosen((prior) => {
      const next = new Map(prior);
      for (const value of values) {
        const match = options.find((item) => item.value === value);
        if (match) next.set(value, match);
      }
      return next;
    });
  const short =
    searchTermLength(input) < (minChars ?? 2)
      ? `Type ${minChars ?? 2} or more characters`
      : undefined;
  const common = {
    label,
    options: short ? [] : options,
    selected,
    inputValue: input,
    onInputChange: setInput,
    loading: !short && (suggestions.isFetching || suggestions.isDebouncing),
    error: resolved.isError
      ? "Couldn't confirm the selection."
      : suggestions.isError
        ? "Couldn't load suggestions."
        : undefined,
    onRetry: resolved.isError
      ? resolved.retry
      : suggestions.isError
        ? () => void suggestions.refetch()
        : undefined,
    hint: short,
    placeholder,
    disabled,
    name,
    className,
  };
  return props.multiple ? (
    <AsyncCombobox
      {...common}
      multiple
      value={props.value}
      onChange={(value) => {
        remember(value);
        props.onChange(value);
      }}
    />
  ) : (
    <AsyncCombobox
      {...common}
      value={props.value}
      onChange={(value) => {
        if (value) remember([value]);
        props.onChange(value);
      }}
    />
  );
}
