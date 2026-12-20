import {
  type ComponentPropsWithRef,
  type ElementType,
  type MouseEvent,
  type ReactElement,
  type ReactNode,
  cloneElement,
  useState,
} from "react";
import { type Surface, classes } from "./shared";

export interface PageHeaderProps extends Surface {
  title: string;
  subtitle?: ReactNode;
  actions?: ReactNode;
}

export function PageHeader({
  title,
  subtitle,
  actions,
  className,
  ref,
}: PageHeaderProps) {
  return (
    <div
      ref={ref}
      className={classes(
        "mb-6 flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between",
        className,
      )}
    >
      <div className="min-w-0">
        <h1 className="text-base font-semibold tracking-tight text-base-content sm:text-lg">
          {title}
        </h1>
        {subtitle ? (
          <p className="mt-1 text-sm text-muted">{subtitle}</p>
        ) : null}
      </div>
      {actions ? (
        <div className="flex shrink-0 flex-wrap items-center gap-2">
          {actions}
        </div>
      ) : null}
    </div>
  );
}

export interface PanelProps extends Surface<HTMLElement> {
  title?: string;
  actions?: ReactNode;
  padded?: boolean;
  className?: string;
  children: ReactNode;
}

export function Panel({
  title,
  actions,
  padded = true,
  ref,
  className = "",
  children,
}: PanelProps) {
  return (
    <section ref={ref} className={`gb-panel ${className}`.trim()}>
      {title || actions ? (
        <div className="gb-panel-header">
          {title ? <h2 className="gb-panel-title">{title}</h2> : <span />}
          {actions ? (
            <div className="flex items-center gap-2">{actions}</div>
          ) : null}
        </div>
      ) : null}
      <div className={padded ? "p-4" : ""}>{children}</div>
    </section>
  );
}

export function Spinner({
  label,
  className,
  ref,
}: Surface<HTMLSpanElement> & { label?: string }) {
  return (
    <span
      ref={ref}
      className={classes("gb-spinner", className)}
      role={label ? "status" : undefined}
      aria-label={label}
      aria-hidden={label ? undefined : true}
    />
  );
}

export type ButtonVariant = "primary" | "soft" | "outline" | "ghost" | "danger";
export type ButtonSize = "md" | "sm";

interface ButtonOptions {
  variant?: ButtonVariant;
  size?: ButtonSize;
  icon?: ReactNode;
  iconPosition?: "start" | "end";
  loading?: boolean;
  disabled?: boolean;
  render?: ReactElement;
}
export type ButtonProps<T extends ElementType = "button"> = ButtonOptions & {
  as?: T;
} & Omit<ComponentPropsWithRef<T>, keyof ButtonOptions | "as">;

export function Button<T extends ElementType = "button">({
  as,
  variant = "outline",
  size = "md",
  className,
  render,
  icon,
  iconPosition = "start",
  loading,
  disabled,
  children,
  ...props
}: ButtonProps<T>) {
  const Component: ElementType = as ?? "button";
  const native = (render?.type ?? Component) === "button";
  const original = render?.props as ComponentPropsWithRef<"button"> | undefined;
  const blocked = loading || disabled || original?.disabled;
  const attrs = {
    ...(native ? { type: original?.type ?? "button", disabled: blocked } : {}),
    ...props,
    className: classes(
      "gb-btn",
      `gb-btn-${variant}`,
      `gb-btn-${size}`,
      original?.className,
      className,
    ),
    ...(loading && { "aria-busy": true }),
    ...(!native &&
      blocked && {
        "aria-disabled": true,
        tabIndex: -1,
        onClick: (event: MouseEvent) => {
          event.preventDefault();
          event.stopPropagation();
        },
      }),
  };
  const mark = loading ? (
    <Spinner />
  ) : icon ? (
    <span aria-hidden="true">{icon}</span>
  ) : null;
  const content = (
    <>
      {iconPosition === "start" && mark}
      {children ?? original?.children}
      {iconPosition === "end" && mark}
    </>
  );
  return render ? (
    cloneElement(render, attrs, content)
  ) : (
    <Component {...attrs}>{content}</Component>
  );
}

export type StatusBadgeKind = "neutral" | "primary" | "error";

export interface StatusBadgeProps extends Surface<HTMLSpanElement> {
  kind?: StatusBadgeKind;
  dot?: boolean;
  className?: string;
  children: ReactNode;
}

export function StatusBadge({
  kind = "neutral",
  dot = false,
  ref,
  className = "",
  children,
}: StatusBadgeProps) {
  return (
    <span ref={ref} className={`gb-badge gb-badge-${kind} ${className}`.trim()}>
      {dot ? (
        <span
          aria-hidden="true"
          className="inline-block h-1.5 w-1.5 rounded-full bg-current"
        />
      ) : null}
      {children}
    </span>
  );
}

export function Tag({ className, ...props }: ComponentPropsWithRef<"code">) {
  return <code {...props} className={classes("gb-tag", className)} />;
}

export type NoticeKind = "neutral" | "info" | "warning" | "error";

export interface NoticeProps extends Surface {
  kind?: NoticeKind;
  title?: string;
  actions?: ReactNode;
  children: ReactNode;
}

export function Notice({
  kind = "neutral",
  className,
  ref,
  title,
  actions,
  children,
}: NoticeProps) {
  return (
    <div
      ref={ref}
      role={kind === "error" ? "alert" : "status"}
      className={classes(
        `gb-notice gb-notice-${kind} flex flex-col gap-2 sm:flex-row sm:items-start sm:justify-between`,
        className,
      )}
    >
      <div className="min-w-0">
        {title ? <p className="font-medium">{title}</p> : null}
        <div>{children}</div>
      </div>
      {actions ? <div className="shrink-0">{actions}</div> : null}
    </div>
  );
}

export interface DetailRow {
  label: string;
  value: ReactNode;
}

export function DetailList({
  rows,
  className,
  ref,
}: Surface<HTMLDListElement> & { rows: DetailRow[] }) {
  return (
    <dl
      ref={ref}
      className={classes(
        "divide-y divide-[var(--line-soft)] text-xs",
        className,
      )}
    >
      {rows.map((row) => (
        <div
          key={row.label}
          className="flex flex-col gap-1 py-2.5 sm:flex-row sm:items-center sm:justify-between sm:gap-4"
        >
          <dt className="shrink-0 text-muted">{row.label}</dt>
          <dd className="min-w-0 break-words font-medium text-base-content sm:text-right">
            {row.value}
          </dd>
        </div>
      ))}
    </dl>
  );
}

export interface EmptyStateProps extends Surface {
  title: string;
  description: string;
  action?: ReactNode;
}

export function EmptyState({
  title,
  description,
  action,
  className,
  ref,
}: EmptyStateProps) {
  return (
    <div
      ref={ref}
      className={classes(
        "flex flex-col items-center justify-center gap-2 px-4 py-10 text-center",
        className,
      )}
    >
      <p className="text-sm font-medium text-base-content">{title}</p>
      <p className="max-w-md text-xs text-muted">{description}</p>
      {action ? <div className="mt-2">{action}</div> : null}
    </div>
  );
}

export interface ButtonGroupProps extends ComponentPropsWithRef<"div"> {
  orientation?: "horizontal" | "vertical";
}
export function ButtonGroup({
  className,
  orientation = "horizontal",
  ...props
}: ButtonGroupProps) {
  return (
    <div
      {...props}
      role="group"
      className={classes("gb-btn-group", className)}
      data-orientation={orientation}
    />
  );
}
export function TextLink({ className, ...props }: ComponentPropsWithRef<"a">) {
  return <a {...props} className={classes("gb-text-link", className)} />;
}
export interface CopyButtonProps extends Omit<ButtonProps, "onClick"> {
  value: string;
}
export function CopyButton({
  value,
  children = "Copy",
  ...props
}: CopyButtonProps) {
  const [result, setResult] = useState("");
  async function copy() {
    try {
      await navigator.clipboard.writeText(value);
      setResult("Copied");
    } catch {
      setResult("Copy failed");
    }
  }
  return (
    <Button
      variant="ghost"
      size="sm"
      {...props}
      onClick={copy}
      onBlur={() => setResult("")}
    >
      <span aria-live="polite">{result || children}</span>
    </Button>
  );
}
export interface CodeBlockProps extends Surface {
  children: string;
  title?: string;
  language?: string;
  copy?: boolean;
}
export function CodeBlock({
  title,
  language,
  copy,
  children,
  className,
  ref,
}: CodeBlockProps) {
  return (
    <div ref={ref} className={classes("gb-code-block", className)}>
      {(title || language || copy) && (
        <div className="gb-panel-header">
          <span>{title ?? language}</span>
          {copy && <CopyButton value={children} />}
        </div>
      )}
      <pre>
        <code data-language={language}>{children}</code>
      </pre>
    </div>
  );
}
export interface AvatarProps extends Surface<HTMLSpanElement> {
  name: string;
  src?: string;
  size?: "sm" | "md";
}
export function Avatar({
  name,
  src,
  size = "md",
  className,
  ref,
}: AvatarProps) {
  return (
    <span
      ref={ref}
      className={classes("gb-avatar", className)}
      data-size={size}
      role="img"
      aria-label={name}
    >
      {src ? (
        <img src={src} alt="" />
      ) : (
        Array.from(name.trim())[0]?.toUpperCase()
      )}
    </span>
  );
}
export function LoadMore({
  hasMore = true,
  className,
  children = "Load more",
  ...props
}: ButtonProps & { hasMore?: boolean }) {
  return hasMore ? (
    <Button className={classes("gb-load-more", className)} {...props}>
      {children}
    </Button>
  ) : null;
}
