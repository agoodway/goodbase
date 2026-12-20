import type { ComponentPropsWithRef } from "react";
import { classes } from "./shared";
export function Table({ className, ...props }: ComponentPropsWithRef<"table">) {
  return <table {...props} className={classes("gb-table", className)} />;
}
export function TableHead({
  className,
  ...props
}: ComponentPropsWithRef<"thead">) {
  return <thead {...props} className={classes("gb-table-head", className)} />;
}
export function TableBody(props: ComponentPropsWithRef<"tbody">) {
  return <tbody {...props} />;
}
export function TableRow(props: ComponentPropsWithRef<"tr">) {
  return <tr {...props} />;
}
export type SortDirection = "ascending" | "descending";
export interface TableHeaderCellProps extends ComponentPropsWithRef<"th"> {
  sortDirection?: SortDirection | "none";
  onSort?: (next: SortDirection) => void;
}
export function TableHeaderCell({
  sortDirection,
  onSort,
  children,
  ...props
}: TableHeaderCellProps) {
  return (
    <th scope="col" {...props} aria-sort={sortDirection}>
      {onSort ? (
        <button
          type="button"
          onClick={() =>
            onSort(sortDirection === "ascending" ? "descending" : "ascending")
          }
        >
          {children}{" "}
          <span aria-hidden="true">
            {sortDirection === "ascending"
              ? "↑"
              : sortDirection === "descending"
                ? "↓"
                : "↕"}
          </span>
        </button>
      ) : (
        children
      )}
    </th>
  );
}
export function TableCell({
  label,
  ...props
}: ComponentPropsWithRef<"td"> & { label?: string }) {
  return <td data-label={label} {...props} />;
}
export function TableEmpty({
  className,
  children = "No results",
  ...props
}: ComponentPropsWithRef<"td">) {
  return (
    <tr>
      <td {...props} className={classes("gb-table-empty", className)}>
        {children}
      </td>
    </tr>
  );
}
