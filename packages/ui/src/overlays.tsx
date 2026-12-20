import {
  type ReactNode,
  useEffect,
  useId,
  useImperativeHandle,
  useRef,
  useState,
} from "react";
import { Button, ButtonGroup, type ButtonProps } from "./primitives";
import { type Surface, anchorPopover, classes } from "./shared";

export interface DialogProps extends Surface<HTMLDialogElement> {
  open: boolean;
  onClose: () => void;
  title: string;
  children?: ReactNode;
  footer?: ReactNode;
}
export function Dialog({
  open,
  onClose,
  title,
  children,
  footer,
  className,
  ref,
}: DialogProps) {
  const id = useId();
  const dialog = useRef<HTMLDialogElement>(null);
  useImperativeHandle(ref, () => dialog.current as HTMLDialogElement, []);
  useEffect(() => {
    const node = dialog.current;
    if (!node || !open) return;
    const trigger = document.activeElement;
    node.showModal();
    node
      .querySelector<HTMLElement>(
        '.gb-dialog-body :is(input:not([type="hidden"]),textarea,button,select,a[href],[tabindex="0"]):not(:disabled)',
      )
      ?.focus();
    return () => {
      node.close();
      if (trigger instanceof HTMLElement) trigger.focus();
    };
  }, [open]);
  return (
    <dialog
      ref={dialog}
      aria-labelledby={id}
      className={classes("gb-dialog", className)}
      onCancel={(event) => {
        event.preventDefault();
        onClose();
      }}
      onKeyDown={(event) => {
        if (event.key === "Escape" && !event.defaultPrevented) {
          event.preventDefault();
          onClose();
        }
      }}
      onPointerDown={(event) => {
        if (event.target === event.currentTarget) onClose();
      }}
    >
      <div className="gb-dialog-panel">
        <header className="gb-panel-header">
          <h2 id={id} className="gb-panel-title">
            {title}
          </h2>
          <Button
            size="sm"
            variant="ghost"
            onClick={onClose}
            aria-label="Close"
          >
            Esc
          </Button>
        </header>
        <div className="gb-dialog-body">{children}</div>
        {footer && <footer>{footer}</footer>}
      </div>
    </dialog>
  );
}
export interface ConfirmDialogProps extends Omit<DialogProps, "footer"> {
  onConfirm: () => void;
  confirmLabel: string;
  destructive?: boolean;
  loading?: boolean;
}
export function ConfirmDialog({
  onConfirm,
  confirmLabel,
  destructive,
  loading,
  ...props
}: ConfirmDialogProps) {
  return (
    <Dialog
      {...props}
      footer={
        <>
          <Button variant="ghost" onClick={props.onClose}>
            Cancel
          </Button>
          <Button
            variant={destructive ? "danger" : "primary"}
            loading={loading}
            onClick={onConfirm}
          >
            {confirmLabel}
          </Button>
        </>
      }
    />
  );
}
export interface SheetProps extends DialogProps {
  side?: "top" | "left" | "bottom" | "right";
}
export function Sheet({ side = "right", className, ...props }: SheetProps) {
  return (
    <Dialog
      {...props}
      className={classes("gb-sheet", `gb-sheet-${side}`, className)}
    />
  );
}

export interface PopoverProps extends Surface {
  trigger: ReactNode;
  label?: string;
  children: ReactNode;
}
export interface MenuItem {
  label: string;
  disabled?: boolean;
  onSelect: () => void;
}
export interface MenuProps extends Omit<PopoverProps, "children"> {
  items: readonly MenuItem[];
}
export function Menu(props: MenuProps) {
  return <Floating {...props} />;
}
export function Popover(props: PopoverProps) {
  return <Floating {...props} />;
}

function Floating({
  trigger,
  label,
  children,
  items,
  ref,
  className,
}:
  | (PopoverProps & { items?: readonly MenuItem[] })
  | (MenuProps & { children?: never })) {
  const id = useId();
  const [open, setOpen] = useState(false);
  const anchor = useRef<HTMLButtonElement>(null);
  const panel = useRef<HTMLDivElement>(null);
  const startAtEnd = useRef(false);
  const search = useRef({ text: "", time: 0 });
  function close() {
    setOpen(false);
    anchor.current?.focus();
  }
  const menu = !!items;
  useEffect(() => {
    const box = panel.current;
    const button = anchor.current;
    if (!open || !box || !button) return;
    function dismiss(event: Event) {
      if (
        !box?.contains(event.target as Node) &&
        !button?.contains(event.target as Node)
      )
        setOpen(false);
    }
    const cleanup = anchorPopover(button, box);
    if (menu)
      choices(box)
        .at(startAtEnd.current ? -1 : 0)
        ?.focus();
    else box.focus();
    document.addEventListener("pointerdown", dismiss);
    document.addEventListener("focusin", dismiss);

    return () => {
      document.removeEventListener("pointerdown", dismiss);
      document.removeEventListener("focusin", dismiss);
      cleanup();
    };
  }, [open, menu]);
  return (
    <div
      ref={ref}
      className={classes("gb-overlay", className)}
      onKeyDown={(event) => {
        if (event.key === "Escape" && open && !event.defaultPrevented) {
          event.preventDefault();
          close();
          return;
        }
        if (!items) return;
        if (!open) {
          if (event.key === "ArrowDown" || event.key === "ArrowUp") {
            event.preventDefault();
            startAtEnd.current = event.key === "ArrowUp";
            setOpen(true);
          }
          return;
        }
        const buttons = choices(panel.current);
        const index = buttons.findIndex(
          (button) => button === document.activeElement,
        );
        const steps: Record<string, number> = {
          Home: 0,
          End: buttons.length - 1,
          ArrowDown: (index + 1) % buttons.length,
          ArrowUp: (index + buttons.length - 1) % buttons.length,
        };
        const next = steps[event.key];
        if (typeof next === "number") {
          event.preventDefault();
          buttons[next]?.focus();
        } else if (
          event.key.length === 1 &&
          event.key !== " " &&
          !event.metaKey &&
          !event.ctrlKey &&
          !event.altKey
        ) {
          const now = Date.now();
          const text =
            (now - search.current.time < 500 ? search.current.text : "") +
            event.key.toLowerCase();
          search.current = { time: now, text };
          buttons
            .find((button) =>
              button.textContent?.toLowerCase().startsWith(text),
            )
            ?.focus();
        }
      }}
    >
      <Button
        ref={anchor}
        aria-label={label}
        aria-haspopup={items ? "menu" : undefined}
        aria-expanded={open}
        aria-controls={open ? id : undefined}
        size="sm"
        onClick={() => {
          startAtEnd.current = false;
          setOpen(!open);
        }}
      >
        {trigger}
      </Button>
      {open && (
        <div
          ref={panel}
          id={id}
          popover="manual"
          className={items ? "gb-menu" : "gb-popover"}
          role={items ? "menu" : undefined}
          aria-label={
            label ?? (typeof trigger === "string" ? trigger : undefined)
          }
          tabIndex={-1}
        >
          {items
            ? items.map((item) => (
                <button
                  type="button"
                  key={item.label}
                  role="menuitem"
                  tabIndex={-1}
                  disabled={item.disabled}
                  onClick={() => {
                    close();
                    item.onSelect();
                  }}
                >
                  {item.label}
                </button>
              ))
            : children}
        </div>
      )}
    </div>
  );
}

function choices(node: HTMLDivElement | null) {
  return Array.from(
    node?.querySelectorAll<HTMLButtonElement>(
      'button[role="menuitem"]:not([disabled])',
    ) ?? [],
  );
}

export interface SplitButtonProps extends ButtonProps {
  items: MenuProps["items"];
  menuLabel: string;
}
export function SplitButton({ items, menuLabel, ...props }: SplitButtonProps) {
  return (
    <ButtonGroup className="gb-split-button">
      <Button size="sm" {...props} />
      <Menu label={menuLabel} trigger="…" items={items} />
    </ButtonGroup>
  );
}
