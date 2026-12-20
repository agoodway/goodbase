import {
  type ComponentPropsWithRef,
  type ReactElement,
  type ReactNode,
  cloneElement,
  useId,
  useLayoutEffect,
  useRef,
  useState,
} from "react";
import { Button } from "./primitives";
import { type Surface, anchorPopover, classes } from "./shared";

interface Control {
  id?: string;
  required?: boolean;
  "aria-describedby"?: string;
  "aria-invalid"?: boolean | "true" | "false" | "grammar" | "spelling";
}
export interface FieldProps extends Surface {
  label: ReactNode;
  htmlFor?: string;
  hint?: ReactNode;
  error?: ReactNode;
  required?: boolean;
  children: ReactElement<Control>;
}
export function Field({
  label,
  htmlFor,
  hint,
  error,
  required,
  children,
  className,
  ref,
}: FieldProps) {
  const generated = useId();
  const id = htmlFor ?? children.props.id ?? generated;
  const mandatory = required ?? children.props.required;
  const describedBy = classes(
    children.props["aria-describedby"],
    !!hint && `${id}-hint`,
    !!error && `${id}-error`,
  );
  return (
    <div ref={ref} className={classes("gb-field", className)}>
      <label htmlFor={id}>
        {label}
        {mandatory && <span aria-hidden="true"> *</span>}
      </label>
      {cloneElement(children, {
        id,
        required: mandatory,
        "aria-describedby": describedBy || undefined,
        "aria-invalid": error ? true : children.props["aria-invalid"],
      })}
      {hint && (
        <p id={`${id}-hint`} className="text-muted">
          {hint}
        </p>
      )}
      {error && (
        <p id={`${id}-error`} role="alert">
          {error}
        </p>
      )}
    </div>
  );
}
export function Input({ className, ...props }: ComponentPropsWithRef<"input">) {
  return <input {...props} className={classes("gb-input", className)} />;
}
export function Textarea({
  className,
  ...props
}: ComponentPropsWithRef<"textarea">) {
  return (
    <textarea
      {...props}
      className={classes("gb-input gb-textarea", className)}
    />
  );
}
export function Select({
  className,
  ...props
}: ComponentPropsWithRef<"select">) {
  return (
    <select {...props} className={classes("gb-input gb-select", className)} />
  );
}
export interface ChoiceOption {
  value: string;
  label: string;
  description?: string;
  disabled?: boolean;
}
export interface ChoiceGroupProps
  extends Omit<ComponentPropsWithRef<"fieldset">, "onChange"> {
  legend: ReactNode;
  name: string;
  type?: "radio" | "checkbox";
  layout?: "cards" | "list";
  options: readonly ChoiceOption[];
  value?: readonly string[];
  onChange?: (values: string[]) => void;
}
export function ChoiceGroup({
  legend,
  name,
  type = "checkbox",
  layout = "list",
  options,
  value,
  onChange,
  className,
  ...props
}: ChoiceGroupProps) {
  const [selected, setSelected] = useState<string[]>([]);
  const current = value ?? selected;
  return (
    <fieldset
      {...props}
      className={classes("gb-choice-group", className)}
      data-layout={layout}
    >
      <legend>{legend}</legend>
      {options.map((option) => (
        <label key={option.value}>
          <input
            name={name}
            type={type}
            value={option.value}
            disabled={option.disabled}
            checked={current.includes(option.value)}
            onChange={(event) => {
              const next =
                type === "radio"
                  ? [option.value]
                  : event.target.checked
                    ? [...current, option.value]
                    : current.filter((item) => item !== option.value);
              if (value === undefined) setSelected(next);
              onChange?.(next);
            }}
          />
          <span>
            {option.label}
            {option.description && <small>{option.description}</small>}
          </span>
        </label>
      ))}
    </fieldset>
  );
}
export interface SwitchProps
  extends Omit<ComponentPropsWithRef<"input">, "type"> {
  label: string;
}
export function Switch({ label, className, ...props }: SwitchProps) {
  return (
    <label className="gb-switch">
      {/* biome-ignore lint/a11y/useAriaPropsForRole: Native checkbox checked state supplies aria-checked, including uncontrolled switches. */}
      <input {...props} className={className} type="checkbox" role="switch" />
      {label}
    </label>
  );
}

export interface ComboboxProps extends Surface<HTMLInputElement> {
  label: string;
  options: readonly ChoiceOption[];
  value?: string;
  defaultValue?: string;
  name?: string;
  disabled?: boolean;
  onChange?: (value: string) => void;
}
export function Combobox({
  label,
  options,
  value,
  defaultValue,
  name,
  disabled,
  onChange,
  ref,
  className,
}: ComboboxProps) {
  const id = useId();
  const [selected, setSelected] = useState(defaultValue);
  const [query, setQuery] = useState<string | null>(null);
  const [index, setIndex] = useState(-1);
  const open = !disabled && query !== null;
  const list = useRef<HTMLDivElement>(null);
  useLayoutEffect(() => {
    const node = list.current;
    const input = document.getElementById(id);
    if (open && node && input) return anchorPopover(input, node, true);
  }, [id, open]);
  const chosen = options.find((item) => item.value === (value ?? selected));
  const filtered = options.filter((item) =>
    item.label.toLowerCase().includes(query?.toLowerCase() ?? ""),
  );
  const enabled = filtered.filter((item) => !item.disabled);
  const active = enabled[index];
  function close() {
    setQuery(null);
    setIndex(-1);
  }
  function choose(option: ChoiceOption) {
    if (option.disabled) return;
    if (value === undefined) setSelected(option.value);
    onChange?.(option.value);
    close();
  }
  return (
    <div className={classes("gb-combobox", className)}>
      <label htmlFor={id}>{label}</label>
      {name && (
        <input
          type="hidden"
          name={name}
          disabled={disabled}
          value={chosen?.value ?? ""}
        />
      )}
      <Input
        ref={ref}
        id={id}
        role="combobox"
        disabled={disabled}
        autoComplete="off"
        aria-expanded={open}
        aria-autocomplete="list"
        aria-controls={`${id}-options`}
        aria-activedescendant={
          active ? `${id}-option-${filtered.indexOf(active)}` : undefined
        }
        value={query ?? chosen?.label ?? ""}
        onBlur={close}
        onClick={() => {
          if (!open) setQuery("");
        }}
        onChange={(event) => {
          setQuery(event.target.value);
          setIndex(0);
        }}
        onKeyDown={(event) => {
          if (event.nativeEvent.isComposing) return;
          switch (event.key) {
            case "ArrowUp":
            case "ArrowDown": {
              event.preventDefault();
              if (!open) setQuery("");
              if (!enabled.length) return;
              const next =
                event.key === "ArrowDown"
                  ? (index + 1) % enabled.length
                  : index <= 0
                    ? enabled.length - 1
                    : index - 1;
              setIndex(next);
              return;
            }
            case "Escape":
              if (open) {
                event.preventDefault();
                close();
              }
              return;
            case "Enter":
              if (open) {
                event.preventDefault();
                if (active) choose(active);
              }
              return;
          }
        }}
      />
      <div
        tabIndex={-1}
        ref={list}
        popover="manual"
        hidden={!open}
        // biome-ignore lint/a11y/useSemanticElements: Editable combobox keeps DOM focus on the associated input.
        role="listbox"
        id={`${id}-options`}
        aria-label={label}
      >
        {filtered.map((item, i) => (
          <button
            type="button"
            tabIndex={-1}
            key={item.value}
            id={`${id}-option-${i}`}
            // biome-ignore lint/a11y/useSemanticElements: Native options require a select, incompatible with editable combobox input.
            role="option"
            aria-disabled={item.disabled}
            aria-selected={item === chosen}
            data-active={active === item}
            ref={(node) => {
              if (node && active === item)
                node.scrollIntoView?.({ block: "nearest" });
            }}
            onMouseDown={(event) => event.preventDefault()}
            onClick={() => choose(item)}
          >
            {item.label}
          </button>
        ))}
        {!filtered.length && <span>No matches</span>}
      </div>
    </div>
  );
}

export interface UploadProps extends Surface {
  label: string;
  files: readonly File[];
  onFiles: (files: File[]) => void;
  onRemove?: (file: File) => void;
  accept?: string;
  multiple?: boolean;
  disabled?: boolean;
}
export function Upload({
  label,
  files,
  onFiles,
  onRemove,
  accept,
  multiple,
  disabled,
  className,
  ref,
}: UploadProps) {
  return (
    <div className={classes("gb-upload", className)} ref={ref}>
      <label
        onDragOver={(event) => event.preventDefault()}
        onDrop={(event) => {
          event.preventDefault();
          if (!disabled)
            onFiles(
              Array.from(event.dataTransfer.files).slice(
                0,
                multiple ? undefined : 1,
              ),
            );
        }}
      >
        {label} {accept && <small>({accept})</small>}
        <input
          type="file"
          accept={accept}
          multiple={multiple}
          disabled={disabled}
          onChange={(event) => {
            if (event.target.files?.length)
              onFiles(Array.from(event.target.files));
            event.target.value = "";
          }}
        />
      </label>
      <ul>
        {files.map((file) => (
          <li key={`${file.name}-${file.lastModified}`}>
            {file.name}
            {onRemove && (
              <Button
                disabled={disabled}
                size="sm"
                variant="ghost"
                aria-label={`Remove ${file.name}`}
                onClick={() => onRemove(file)}
              >
                Remove
              </Button>
            )}
          </li>
        ))}
      </ul>
    </div>
  );
}
export function FormActions({
  className,
  ...props
}: ComponentPropsWithRef<"div">) {
  return <div {...props} className={classes("gb-form-actions", className)} />;
}
