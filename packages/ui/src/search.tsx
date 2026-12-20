import {
  type ReactNode,
  useId,
  useLayoutEffect,
  useRef,
  useState,
} from "react";
import { Input } from "./forms";
import { EmptyState, LoadMore, Notice, Spinner } from "./primitives";
import { type Surface, anchorPopover, classes } from "./shared";

export interface HighlightRange {
  start: number;
  end: number;
}
export interface HighlightProps {
  text: string | null | undefined;
  /** Half-open UTF-16 ranges, as the search API returns them. */
  ranges?: readonly HighlightRange[];
}
/** Marks matched ranges. Text, including any markup, renders literally. */
export function Highlight({ text, ranges = [] }: HighlightProps) {
  if (!text) return null;
  const parts: ReactNode[] = [];
  let at = 0;
  for (const { start, end } of [...ranges].sort((a, b) => a.start - b.start)) {
    const from = Math.max(start, at);
    const to = Math.min(end, text.length);
    if (from >= to) continue;
    if (from > at) parts.push(text.slice(at, from));
    parts.push(<mark key={from}>{text.slice(from, to)}</mark>);
    at = to;
  }
  if (at < text.length) parts.push(text.slice(at));
  return <span className="gb-highlight">{parts}</span>;
}

export interface SearchOption {
  value: string;
  label: string;
  description?: string | null;
  highlights?: Partial<Record<"title" | "subtitle", HighlightRange[]>>;
}

export interface SearchInputProps extends Surface<HTMLInputElement> {
  label: string;
  value: string;
  onInputChange: (value: string) => void;
  loading?: boolean;
  placeholder?: string;
  name?: string;
}
export function SearchInput({
  label,
  value,
  onInputChange,
  loading,
  placeholder,
  name,
  ref,
  className,
}: SearchInputProps) {
  const id = useId();
  return (
    <div className={classes("gb-search-input", className)}>
      <label htmlFor={id}>{label}</label>
      <span>
        <Input
          ref={ref}
          id={id}
          type="search"
          name={name}
          value={value}
          placeholder={placeholder}
          autoComplete="off"
          onChange={(event) => onInputChange(event.target.value)}
        />
        {loading && <Spinner label="Searching" />}
      </span>
    </div>
  );
}

export interface SearchResultItem extends SearchOption {
  href?: string | null;
}
export interface SearchResultListProps extends Surface {
  label?: string;
  items: readonly SearchResultItem[];
  loading?: boolean;
  error?: ReactNode;
  empty?: string;
  emptyDescription?: string;
  hasMore?: boolean;
  loadingMore?: boolean;
  onLoadMore?: () => void;
  onRetry?: () => void;
  /** Routers supply their link component. Defaults to an anchor. */
  renderLink?: (item: SearchResultItem, children: ReactNode) => ReactNode;
}
export function SearchResultList({
  label,
  items,
  loading,
  error,
  empty = "No results",
  emptyDescription = "Try another term or fewer filters.",
  hasMore,
  loadingMore,
  onLoadMore,
  onRetry,
  renderLink,
  ref,
  className,
}: SearchResultListProps) {
  const link = (item: SearchResultItem, children: ReactNode) =>
    renderLink ? (
      renderLink(item, children)
    ) : item.href ? (
      <a href={item.href}>{children}</a>
    ) : (
      children
    );
  return (
    <section
      ref={ref}
      className={classes("gb-search-results", className)}
      aria-label={label}
      aria-busy={loading || loadingMore || undefined}
    >
      {label && <h3>{label}</h3>}
      {items.length > 0 && (
        <ul>
          {items.map((item) => (
            <li key={item.value}>
              {link(
                item,
                <>
                  <strong>
                    <Highlight
                      text={item.label}
                      ranges={item.highlights?.title}
                    />
                  </strong>
                  {item.description && (
                    <small>
                      <Highlight
                        text={item.description}
                        ranges={item.highlights?.subtitle}
                      />
                    </small>
                  )}
                </>,
              )}
            </li>
          ))}
        </ul>
      )}
      {error ? (
        <Notice
          kind="error"
          actions={
            onRetry && (
              <button
                type="button"
                className="gb-search-retry"
                onClick={onRetry}
              >
                Retry
              </button>
            )
          }
        >
          {error}
        </Notice>
      ) : (
        !loading &&
        items.length === 0 && (
          <EmptyState title={empty} description={emptyDescription} />
        )
      )}
      {loading && items.length === 0 && <Spinner label="Searching" />}
      {onLoadMore && (
        <LoadMore
          variant="soft"
          size="sm"
          hasMore={hasMore}
          disabled={loadingMore}
          onClick={onLoadMore}
        >
          {loadingMore ? "Loading" : "Load more"}
        </LoadMore>
      )}
    </section>
  );
}

interface AsyncComboboxBase extends Surface<HTMLInputElement> {
  label: string;
  options: readonly SearchOption[];
  /** Labels for selected values that are not among the current options. */
  selected?: readonly SearchOption[];
  inputValue: string;
  onInputChange: (value: string) => void;
  loading?: boolean;
  error?: ReactNode;
  onRetry?: () => void;
  /** Shown instead of "No matches" while the term is too short. */
  hint?: ReactNode;
  placeholder?: string;
  disabled?: boolean;
  name?: string;
}
export interface SingleAsyncComboboxProps extends AsyncComboboxBase {
  multiple?: false;
  value: string | null;
  onChange: (value: string | null) => void;
}
export interface MultipleAsyncComboboxProps extends AsyncComboboxBase {
  multiple: true;
  value: readonly string[];
  onChange: (value: string[]) => void;
}
export type AsyncComboboxProps =
  | SingleAsyncComboboxProps
  | MultipleAsyncComboboxProps;

/**
 * A combobox whose options come from the caller, such as server suggestions.
 * It never filters options itself. Arrow keys move, Enter chooses, Escape
 * closes and Backspace in an empty input removes the last chip.
 */
export function AsyncCombobox(props: AsyncComboboxProps) {
  const {
    label,
    options,
    selected = [],
    inputValue,
    onInputChange,
    loading,
    error,
    onRetry,
    hint,
    placeholder,
    disabled,
    name,
    ref,
    className,
  } = props;
  const id = useId();
  const [open, setOpen] = useState(false);
  const [index, setIndex] = useState(-1);
  const control = useRef<HTMLDivElement>(null);
  const list = useRef<HTMLDivElement>(null);
  const shown = open && !disabled;
  const expanded = shown && !loading && options.length > 0;
  const values = props.multiple
    ? props.value
    : props.value
      ? [props.value]
      : [];
  useLayoutEffect(() => {
    if (expanded && control.current && list.current)
      return anchorPopover(control.current, list.current, true);
  }, [expanded]);
  const known = new Map(
    [...selected, ...options].map((option) => [option.value, option]),
  );
  const active = expanded ? options[index] : undefined;
  function choose(option: SearchOption) {
    if (props.multiple) {
      if (!props.value.includes(option.value))
        props.onChange([...props.value, option.value]);
      return;
    }
    props.onChange(option.value);
    onInputChange("");
    setOpen(false);
    setIndex(-1);
  }
  function remove(value: string) {
    control.current?.querySelector("input")?.focus();
    if (props.multiple)
      props.onChange(props.value.filter((item) => item !== value));
    else props.onChange(null);
  }
  const single = props.multiple ? null : props.value;
  return (
    <div
      className={classes("gb-combobox gb-async-combobox", className)}
      data-disabled={disabled || undefined}
    >
      <label htmlFor={id}>{label}</label>
      {name &&
        values.map((value) => (
          <input
            key={value}
            type="hidden"
            name={name}
            value={value}
            disabled={disabled}
          />
        ))}
      <div ref={control} className="relative grid gap-1.5">
        {props.multiple && values.length > 0 && (
          <ul className="gb-chips" aria-label={`Selected ${label}`}>
            {values.map((value) => (
              <li key={value}>
                {known.get(value)?.label ?? value}
                <button
                  type="button"
                  disabled={disabled}
                  aria-label={`Remove ${known.get(value)?.label ?? value}`}
                  onClick={() => remove(value)}
                >
                  ×
                </button>
              </li>
            ))}
          </ul>
        )}
        <Input
          ref={ref}
          id={id}
          role="combobox"
          disabled={disabled}
          autoComplete="off"
          placeholder={placeholder}
          aria-expanded={expanded}
          aria-autocomplete="list"
          aria-controls={`${id}-options`}
          aria-busy={loading || undefined}
          aria-activedescendant={active ? `${id}-option-${index}` : undefined}
          value={
            shown || !single ? inputValue : (known.get(single)?.label ?? single)
          }
          onFocus={() => setOpen(true)}
          onClick={() => setOpen(true)}
          onBlur={() => {
            setOpen(false);
            setIndex(-1);
          }}
          onChange={(event) => {
            setOpen(true);
            setIndex(0);
            onInputChange(event.target.value);
          }}
          onKeyDown={(event) => {
            if (event.nativeEvent.isComposing) return;
            switch (event.key) {
              case "ArrowDown":
              case "ArrowUp": {
                event.preventDefault();
                setOpen(true);
                if (!options.length) return;
                setIndex((current) =>
                  event.key === "ArrowDown"
                    ? (current + 1) % options.length
                    : current <= 0
                      ? options.length - 1
                      : current - 1,
                );
                return;
              }
              case "Enter":
                if (shown) {
                  event.preventDefault();
                  if (active) choose(active);
                }
                return;
              case "Escape":
                if (shown) {
                  event.preventDefault();
                  setOpen(false);
                  setIndex(-1);
                }
                return;
              case "Backspace":
                if (inputValue === "" && values.length) {
                  const last = values[values.length - 1];
                  if (props.multiple && last) remove(last);
                }
                return;
            }
          }}
        />
        {single && !disabled && (
          <button
            type="button"
            className="gb-combobox-clear"
            aria-label={`Clear ${label}`}
            onClick={() => remove(single)}
          >
            ×
          </button>
        )}
      </div>
      <div
        tabIndex={-1}
        ref={list}
        popover="manual"
        hidden={!expanded}
        // biome-ignore lint/a11y/useSemanticElements: A select would take focus from the editable input.
        role="listbox"
        id={`${id}-options`}
        aria-label={label}
        aria-multiselectable={props.multiple || undefined}
      >
        {options.map((option, i) => (
          <button
            type="button"
            tabIndex={-1}
            key={option.value}
            id={`${id}-option-${i}`}
            // biome-ignore lint/a11y/useSemanticElements: Native options require a select or datalist.
            role="option"
            aria-selected={values.includes(option.value)}
            data-active={active === option}
            ref={(node) => {
              if (node && active === option)
                node.scrollIntoView?.({ block: "nearest" });
            }}
            onMouseDown={(event) => event.preventDefault()}
            onClick={() => choose(option)}
          >
            <Highlight text={option.label} ranges={option.highlights?.title} />
            {option.description && (
              <small>
                <Highlight
                  text={option.description}
                  ranges={option.highlights?.subtitle}
                />
              </small>
            )}
          </button>
        ))}
      </div>
      <output htmlFor={id} className="empty:hidden">
        {shown &&
          (loading
            ? "Searching"
            : !options.length && !error && (hint ?? "No matches"))}
      </output>
      {error && (
        <p role="alert" className="gb-combobox-error">
          {error}{" "}
          {onRetry && (
            <button type="button" className="gb-search-retry" onClick={onRetry}>
              Retry
            </button>
          )}
        </p>
      )}
    </div>
  );
}
