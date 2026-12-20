import {
  type ComponentPropsWithRef,
  type ReactNode,
  useId,
  useState,
} from "react";
import { Button, Notice, type NoticeKind } from "./primitives";
import { type Surface, classes } from "./shared";

export interface TabsProps extends Surface {
  label: string;
  items: readonly { value: string; label: ReactNode; content: ReactNode }[];
  value?: string;
  defaultValue?: string;
  onChange?: (value: string) => void;
}
export function Tabs({
  label,
  items,
  value,
  defaultValue,
  onChange,
  ref,
  className,
}: TabsProps) {
  const id = useId();
  const [current, setCurrent] = useState(defaultValue);
  const active = Math.max(
    0,
    items.findIndex((item) => item.value === (value ?? current)),
  );
  function select(index: number) {
    const item = items[index];
    if (!item) return;
    if (value === undefined) setCurrent(item.value);
    onChange?.(item.value);
  }
  return (
    <div ref={ref} className={classes("gb-tabs", className)}>
      <div role="tablist" aria-label={label}>
        {items.map((item, i) => (
          <button
            type="button"
            role="tab"
            key={item.value}
            id={`${id}-tab-${i}`}
            aria-selected={active === i}
            tabIndex={active === i ? 0 : -1}
            aria-controls={`${id}-panel-${i}`}
            onClick={() => select(i)}
            onKeyDown={(event) => {
              const keys: Record<string, number> = {
                Home: 0,
                End: items.length - 1,
                ArrowRight: (i + 1) % items.length,
                ArrowLeft: (i + items.length - 1) % items.length,
              };
              const next = keys[event.key];
              if (typeof next !== "number") return;
              event.preventDefault();
              event.currentTarget.parentElement
                ?.querySelectorAll("button")
                [next]?.focus();
              select(next);
            }}
          >
            {item.label}
          </button>
        ))}
      </div>
      {items.map((item, i) => (
        <div
          role="tabpanel"
          key={item.value}
          hidden={active !== i}
          id={`${id}-panel-${i}`}
          aria-labelledby={`${id}-tab-${i}`}
          // biome-ignore lint/a11y/noNoninteractiveTabindex: Tab panels need a keyboard stop for text content.
          tabIndex={0}
        >
          {item.content}
        </div>
      ))}
    </div>
  );
}

export interface BreadcrumbItem {
  label: string;
  href?: string;
}
export interface BreadcrumbsProps<T extends BreadcrumbItem = BreadcrumbItem>
  extends Surface<HTMLElement> {
  items: readonly T[];
  renderItem?: (item: T, index: number) => ReactNode;
}
export function Breadcrumbs<T extends BreadcrumbItem>({
  items,
  renderItem,
  className,
  ref,
}: BreadcrumbsProps<T>) {
  return (
    <nav
      ref={ref}
      className={classes("gb-breadcrumbs", className)}
      aria-label="Breadcrumb"
    >
      <ol>
        {items.map((item, i) => {
          const last = i === items.length - 1;
          return (
            <li key={item.href ?? item.label}>
              {i > 0 && <span aria-hidden="true">/</span>}
              {last ? (
                <span aria-current="page">{item.label}</span>
              ) : renderItem ? (
                renderItem(item, i)
              ) : item.href ? (
                <a href={item.href}>{item.label}</a>
              ) : (
                item.label
              )}
            </li>
          );
        })}
      </ol>
    </nav>
  );
}
export function SkipLink({
  className,
  children = "Skip to main content",
  href = "#main",
  ...props
}: ComponentPropsWithRef<"a">) {
  return (
    <a {...props} href={href} className={classes("gb-skip-link", className)}>
      {children}
    </a>
  );
}
export function Skeleton({
  shape = "line",
  className,
  ref,
}: Surface<HTMLSpanElement> & { shape?: "line" | "block" | "avatar" }) {
  return (
    <span
      ref={ref}
      className={classes("gb-skeleton", className)}
      data-shape={shape}
      aria-hidden="true"
    />
  );
}
export interface ProgressProps extends Surface<HTMLLabelElement> {
  label: string;
  value?: number;
  max?: number;
  kind?: "primary" | "error";
}
export function Progress({
  label,
  value,
  max = 100,
  kind = "primary",
  className,
  ref,
}: ProgressProps) {
  return (
    <label
      ref={ref}
      className={classes("gb-progress", className)}
      data-kind={kind}
    >
      {label} {kind === "error" && "Stopped"}{" "}
      {value !== undefined && (
        <span>
          {value} / {max}
        </span>
      )}
      <progress max={max} value={value} />
    </label>
  );
}
export interface FlashProps extends Surface {
  messages: readonly {
    id: string;
    message: ReactNode;
    kind?: NoticeKind;
    title?: string;
  }[];
  onDismiss: (id: string) => void;
}
export function Flash({ messages, onDismiss, className, ref }: FlashProps) {
  return (
    <div ref={ref} className={classes("gb-flash", className)}>
      {messages.map(({ id, message, title, kind }) => (
        <Notice
          key={id}
          title={title}
          kind={kind}
          actions={
            <Button variant="ghost" size="sm" onClick={() => onDismiss(id)}>
              Dismiss
            </Button>
          }
        >
          {message}
        </Notice>
      ))}
    </div>
  );
}

interface DrawerControls {
  id: string;
  drawerOpen: boolean;
  setDrawerOpen: (open: boolean) => void;
  menuButtonRef: React.Ref<HTMLButtonElement>;
  closeButtonRef: React.Ref<HTMLButtonElement>;
}

export function DrawerTrigger({
  drawer: { id, drawerOpen, setDrawerOpen, menuButtonRef },
}: { drawer: DrawerControls }) {
  return (
    <Button
      ref={menuButtonRef}
      variant="outline"
      size="sm"
      className="shrink-0 lg:hidden"
      aria-expanded={drawerOpen}
      aria-controls={id}
      onClick={() => setDrawerOpen(true)}
    >
      Menu
    </Button>
  );
}

export function SidebarDrawer({
  drawer: { id, drawerOpen, setDrawerOpen, closeButtonRef },
  brand,
  children,
}: { drawer: DrawerControls; brand: ReactNode; children: ReactNode }) {
  return (
    <>
      {drawerOpen ? (
        <button
          type="button"
          aria-label="Close navigation menu"
          className="fixed inset-0 z-30 bg-base-content/30 lg:hidden"
          onClick={() => setDrawerOpen(false)}
        />
      ) : null}

      <aside
        id={id}
        className={`gb-sidebar fixed inset-y-0 left-0 z-40 flex w-60 shrink-0 flex-col transition-[transform,visibility] duration-150 lg:visible lg:static lg:translate-x-0 ${
          drawerOpen ? "visible translate-x-0" : "invisible -translate-x-full"
        }`}
      >
        <div className="relative z-10 flex h-12 items-center justify-between border-b border-[var(--line)] px-3">
          {brand}
          <Button
            ref={closeButtonRef}
            variant="ghost"
            size="sm"
            className="lg:hidden"
            onClick={() => setDrawerOpen(false)}
          >
            Close
          </Button>
        </div>

        {children}
      </aside>
    </>
  );
}
