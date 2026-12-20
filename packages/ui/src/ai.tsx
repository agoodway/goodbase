import { type ReactNode, useId, useRef, useState } from "react";
import { Field, FormActions, Input, Textarea } from "./forms";
import { Button, Spinner, StatusBadge } from "./primitives";
import { type Surface, classes } from "./shared";

export interface CitationSource {
  citation: number;
  title: string | null;
  source_id: string;
  path: string | null;
  section?: string | null;
}

function citationHref(path: string | null) {
  return path && /^(?:\/(?![\\/])|https?:\/\/)[^\s\\]*$/i.test(path)
    ? path
    : undefined;
}

function citationTitle(source: CitationSource) {
  return source.title?.trim() || source.source_id;
}

export function Citation({ source }: { source: CitationSource }) {
  const label = `Source ${source.citation}: ${citationTitle(source)}`;
  const href = citationHref(source.path);
  return href ? (
    <a className="gb-citation" href={href} aria-label={label} title={label}>
      {source.citation}
    </a>
  ) : (
    <span className="gb-citation" title={label}>
      <span aria-hidden="true">{source.citation}</span>
      <span className="sr-only">{label}</span>
    </span>
  );
}

export function CitationList({
  sources,
  label = "Sources",
}: { sources: readonly CitationSource[]; label?: string }) {
  if (!sources.length) return null;
  return (
    <nav className="gb-citations" aria-label={label}>
      <span>{label}</span>
      <ol>
        {sources.map((source) => {
          const href = citationHref(source.path);
          const title = (
            <>
              <b>{source.citation}</b>
              {citationTitle(source)}
              {source.section && <small>{source.section}</small>}
            </>
          );
          return (
            <li key={source.citation}>
              {href ? <a href={href}>{title}</a> : <span>{title}</span>}
            </li>
          );
        })}
      </ol>
    </nav>
  );
}

export interface BubbleProps extends Surface {
  role?: "user" | "assistant" | "system";
  streaming?: boolean;
  children: ReactNode;
}
export function Bubble({
  role = "assistant",
  streaming,
  className,
  ref,
  children,
}: BubbleProps) {
  return (
    <div
      ref={ref}
      className={classes("gb-ai-bubble", className)}
      data-role={role}
      aria-busy={streaming}
    >
      {children}
    </div>
  );
}

export interface MessageProps extends Surface<HTMLElement> {
  role?: BubbleProps["role"];
  streaming?: boolean;
  author: string;
  timestamp?: string;
  avatar?: ReactNode;
  attachments?: ReactNode;
  footer?: ReactNode;
  children: ReactNode;
}
export function Message({
  role = "assistant",
  author,
  timestamp,
  avatar,
  children,
  attachments,
  footer,
  streaming,
  ref,
  className,
}: MessageProps) {
  return (
    <article
      ref={ref}
      className={classes("gb-ai-message", className)}
      data-role={role}
      aria-label={author}
    >
      {avatar}
      <div>
        <header>
          {author} {timestamp && <span>{timestamp}</span>}
        </header>
        <Bubble role={role} streaming={streaming}>
          {children}
        </Bubble>
        {attachments}
        {footer && <footer>{footer}</footer>}
      </div>
    </article>
  );
}

export interface ComposerProps extends Surface<HTMLFormElement> {
  label?: string;
  placeholder?: string;
  attachments?: ReactNode;
  onAttach?: () => void;
  onSubmit: (message: string) => void;
  streaming?: boolean;
  onStop?: () => void;
  disabled?: boolean;
}
export function Composer({
  label = "Message",
  placeholder = "Write a message…",
  attachments,
  onAttach,
  onSubmit,
  onStop,
  disabled,
  streaming,
  className,
  ref,
}: ComposerProps) {
  const input = useRef<HTMLTextAreaElement>(null);
  const hint = useId();
  function submit() {
    const area = input.current;
    if (!area || streaming || disabled || (!area.value.trim() && !attachments))
      return;
    onSubmit(area.value);
    area.value = "";
    area.style.height = "";
  }
  return (
    <form
      ref={ref}
      className={classes("gb-ai-composer", className)}
      onSubmit={(event) => {
        event.preventDefault();
        submit();
      }}
    >
      {attachments && <div className="gb-ai-attachments">{attachments}</div>}
      <Textarea
        ref={input}
        rows={1}
        aria-label={label}
        aria-describedby={hint}
        placeholder={placeholder}
        disabled={disabled}
        onInput={(event) => {
          const area = event.currentTarget;
          area.style.height = "auto";
          area.style.height = `${area.scrollHeight}px`;
        }}
        onKeyDown={(event) => {
          if (
            event.key === "Enter" &&
            !event.shiftKey &&
            !event.nativeEvent.isComposing
          ) {
            event.preventDefault();
            submit();
          }
        }}
      />
      <FormActions>
        {onAttach && (
          <Button
            size="sm"
            variant="ghost"
            onClick={onAttach}
            disabled={disabled || streaming}
          >
            Attach
          </Button>
        )}
        <span id={hint}>{streaming ? "Generating…" : "Enter to send"}</span>
        {streaming ? (
          <Button onClick={onStop} disabled={!onStop}>
            Stop
          </Button>
        ) : (
          <Button type="submit" variant="primary" disabled={disabled}>
            Send
          </Button>
        )}
      </FormActions>
    </form>
  );
}
export interface ReasoningBlockProps extends Surface<HTMLDetailsElement> {
  state?: "thinking" | "done";
  duration?: string;
  children: ReactNode;
}
export function ReasoningBlock({
  state = "done",
  duration,
  children,
  className,
  ref,
}: ReasoningBlockProps) {
  return (
    <details ref={ref} className={classes("gb-ai-reasoning", className)}>
      <summary>
        {state === "thinking" ? (
          <>
            <Spinner /> Thinking
          </>
        ) : (
          "Reasoning"
        )}{" "}
        {duration}
      </summary>
      {children}
    </details>
  );
}
export interface RunItem {
  id: string;
  label: string;
  status: "pending" | "running" | "done" | "error";
  duration?: string;
  details?: ReactNode;
}
export interface RunListProps extends Surface<HTMLOListElement> {
  items: readonly RunItem[];
}
export function RunList({ items, className, ref }: RunListProps) {
  return (
    <ol ref={ref} className={classes("gb-ai-run-list", className)}>
      {items.map(({ id, status, label, duration, details }) => {
        const heading = (
          <>
            <StatusBadge
              kind={
                status === "error"
                  ? "error"
                  : status === "running"
                    ? "primary"
                    : "neutral"
              }
            >
              {status === "running" && <Spinner />}
              {status}
            </StatusBadge>{" "}
            {label} {duration && <span>{duration}</span>}
          </>
        );
        return (
          <li key={id}>
            {details != null ? (
              <details>
                <summary>{heading}</summary>
                {details}
              </details>
            ) : (
              heading
            )}
          </li>
        );
      })}
    </ol>
  );
}
export interface ApprovalCardProps extends Surface<HTMLElement> {
  title: string;
  summary?: ReactNode;
  risk?: string;
  status?: "pending" | "approved" | "rejected" | "expired";
  onApprove: () => void;
  onReject: () => void;
  destructive?: boolean;
  loading?: boolean;
}
export function ApprovalCard({
  title,
  summary,
  risk,
  status = "pending",
  onApprove,
  onReject,
  destructive,
  loading,
  className,
  ref,
}: ApprovalCardProps) {
  const pending = status === "pending";
  return (
    <section
      ref={ref}
      className={classes("gb-ai-approval-card", className)}
      aria-label={title}
    >
      <header>
        {title}{" "}
        {pending ? (
          risk && <StatusBadge kind="error">{risk} risk</StatusBadge>
        ) : (
          <StatusBadge>{status}</StatusBadge>
        )}
      </header>
      {pending && (
        <>
          {summary}
          <FormActions>
            <Button variant="ghost" disabled={loading} onClick={onReject}>
              Reject
            </Button>
            <Button
              loading={loading}
              variant={destructive ? "danger" : "primary"}
              onClick={onApprove}
            >
              Approve
            </Button>
          </FormActions>
        </>
      )}
    </section>
  );
}

export interface SecretCardProps extends Surface<HTMLElement> {
  label: string;
  hint?: string;
  status?: "pending" | "submitted" | "cancelled" | "expired";
  onSubmit: (secret: string) => void;
  onCancel?: () => void;
  loading?: boolean;
}
export function SecretCard({
  label,
  hint,
  status = "pending",
  onSubmit,
  onCancel,
  loading,
  className,
  ref,
}: SecretCardProps) {
  return (
    <section
      ref={ref}
      className={classes("gb-ai-secret-card", className)}
      aria-label={label}
    >
      {status === "pending" ? (
        <SecretForm
          label={label}
          hint={hint}
          onSubmit={onSubmit}
          onCancel={onCancel}
          loading={loading}
        />
      ) : (
        <header>
          {label} <StatusBadge>{status}</StatusBadge>
        </header>
      )}
    </section>
  );
}

function SecretForm({
  label,
  hint,
  onSubmit,
  onCancel,
  loading,
}: SecretCardProps) {
  const [visible, setVisible] = useState(false);
  const input = useRef<HTMLInputElement>(null);
  function clear() {
    if (input.current) input.current.value = "";
    setVisible(false);
  }
  return (
    <form
      onSubmit={(event) => {
        event.preventDefault();
        const secret = input.current?.value;
        if (!secret || loading) return;
        clear();
        onSubmit(secret);
      }}
    >
      <Field label={label} hint={hint} required>
        <Input
          ref={input}
          type={visible ? "text" : "password"}
          autoComplete="off"
          autoCapitalize="none"
          spellCheck={false}
          disabled={loading}
        />
      </Field>
      <FormActions>
        <Button
          variant="ghost"
          aria-pressed={visible}
          onClick={() => setVisible(!visible)}
        >
          {visible ? "Hide" : "Show"} secret
        </Button>
        {onCancel && (
          <Button
            variant="ghost"
            disabled={loading}
            onClick={() => {
              clear();
              onCancel();
            }}
          >
            Cancel
          </Button>
        )}
        <Button type="submit" variant="primary" loading={loading}>
          Submit
        </Button>
      </FormActions>
    </form>
  );
}

export interface MeterProps extends Surface<HTMLSpanElement> {
  label: string;
  value: number;
  max: number;
  /** Thresholds are percentages. */
  warnAt?: number;
  errorAt?: number;
}
export function Meter({
  label,
  value,
  max,
  warnAt = 75,
  errorAt = 90,
  className,
  ref,
}: MeterProps) {
  const limit = max > 0 ? max : 1;
  const current = max > 0 ? Math.max(0, Math.min(value, limit)) : 0;
  const percent = (current / limit) * 100;
  const state =
    percent >= errorAt ? "error" : percent >= warnAt ? "warning" : "normal";
  return (
    <span
      ref={ref}
      role="meter"
      className={classes("gb-ai-meter", className)}
      data-state={state}
      aria-label={label}
      aria-valuemin={0}
      aria-valuenow={current}
      aria-valuemax={limit}
      aria-valuetext={`${value} of ${max}, ${state}`}
    >
      <svg viewBox="0 0 36 36" aria-hidden="true">
        <circle cx="18" cy="18" r="16" />
        <circle
          cx="18"
          cy="18"
          r="16"
          pathLength="100"
          strokeDasharray={`${percent} 100`}
        />
      </svg>
      {Math.round(percent)}%
    </span>
  );
}
