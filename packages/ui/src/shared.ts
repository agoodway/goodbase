import type { Ref } from "react";

export interface Surface<T = HTMLDivElement> {
  className?: string;
  ref?: Ref<T>;
}

export function classes(...names: (string | false | undefined)[]) {
  return names.filter(Boolean).join(" ");
}

/** Keep manual popovers in the top layer so panels and sheets cannot clip them. */
export function anchorPopover(
  anchor: HTMLElement,
  panel: HTMLElement,
  matchWidth = false,
) {
  function place() {
    const rect = anchor.getBoundingClientRect();
    if (matchWidth) panel.style.width = `${rect.width}px`;
    const x = Math.min(rect.left, window.innerWidth - panel.offsetWidth - 8);
    const below = rect.bottom + 4;
    const y =
      below + panel.offsetHeight + 8 > window.innerHeight
        ? rect.top - panel.offsetHeight - 4
        : below;
    panel.style.left = `${Math.max(8, x)}px`;
    panel.style.top = `${Math.max(8, y)}px`;
  }
  panel.showPopover?.();
  place();
  const observer =
    typeof ResizeObserver === "undefined" ? null : new ResizeObserver(place);
  observer?.observe(panel);
  observer?.observe(anchor);
  window.addEventListener("resize", place);
  window.addEventListener("scroll", place, true);
  return () => {
    observer?.disconnect();
    window.removeEventListener("resize", place);
    window.removeEventListener("scroll", place, true);
    if (panel.isConnected) panel.hidePopover?.();
  };
}
