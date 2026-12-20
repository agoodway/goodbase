import { useId } from "react";
import { type Surface, classes } from "./shared";
export interface AccountSummary {
  id: string;
  name: string;
  slug: string;
}

export interface AccountSwitcherProps extends Surface {
  accounts: AccountSummary[];
  currentSlug: string;
  onSelect: (slug: string) => void;
}

export function AccountSwitcher({
  accounts,
  currentSlug,
  onSelect,
  className,
  ref,
}: AccountSwitcherProps) {
  const id = useId();
  return (
    <div
      ref={ref}
      className={classes("border-t border-[var(--line)] p-3", className)}
    >
      <label
        htmlFor={id}
        className="mb-1.5 block font-mono text-[11px] font-semibold uppercase tracking-[0.06em] text-muted"
      >
        Account
      </label>
      <select
        id={id}
        className="gb-input font-mono text-xs"
        value={currentSlug}
        onChange={(event) => onSelect(event.target.value)}
      >
        {accounts.map((account) => (
          <option key={account.id} value={account.slug}>
            {account.name} ({account.slug})
          </option>
        ))}
      </select>
    </div>
  );
}
