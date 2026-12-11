import { useEffect, useRef, type ReactNode } from "react";

/** A panel that rises from the bottom over the screen, as a menu or a popover opens on the Mac. Tapping beside it closes it. */
export function Sheet({ label, close, children, className }: { label: string; close: () => void; children: ReactNode; className?: string }) {
  const backdrop = useRef<HTMLDivElement>(null);
  useEffect(() => {
    const onKey = (event: KeyboardEvent) => {
      if (event.key === "Escape") close();
    };
    document.addEventListener("keydown", onKey);
    return () => document.removeEventListener("keydown", onKey);
  }, [close]);
  useEffect(() => {
    const element = backdrop.current;
    if (!element) return;
    let start: { x: number; y: number } | null = null;
    const began = (event: TouchEvent) => {
      const touch = event.touches[0];
      start = touch ? { x: touch.clientX, y: touch.clientY } : null;
    };
    const moved = (event: TouchEvent) => {
      const touch = event.touches[0];
      if (!start || !touch || event.touches.length > 1 || !event.cancelable) return;
      const vertical = Math.abs(touch.clientY - start.y) >= Math.abs(touch.clientX - start.x);
      // A drag over a part of the sheet with nothing to scroll would scroll the screen behind the sheet instead.
      if (!hasMoreToScroll(event.target, element, vertical)) event.preventDefault();
    };
    element.addEventListener("touchstart", began, { passive: true });
    // React listens for touches passively, where a drag cannot be turned down.
    element.addEventListener("touchmove", moved, { passive: false });
    return () => {
      element.removeEventListener("touchstart", began);
      element.removeEventListener("touchmove", moved);
    };
  }, []);
  return (
    <div ref={backdrop} className="sheet-backdrop" onClick={close}>
      <div className={className ? `sheet ${className}` : "sheet"} role="dialog" aria-modal="true" aria-label={label}
        onClick={(event) => event.stopPropagation()}>
        <span className="sheet-grip" aria-hidden="true" />
        {children}
      </div>
    </div>
  );
}

/** Whether what was touched, or something around it inside `within`, holds more than it shows along the drag. */
function hasMoreToScroll(target: EventTarget | null, within: HTMLElement, vertical: boolean) {
  for (let element = target instanceof Element ? target : null; element && element !== within; element = element.parentElement) {
    const style = getComputedStyle(element);
    const scrolls = /auto|scroll/.test(vertical ? style.overflowY : style.overflowX);
    const more = vertical ? element.scrollHeight - element.clientHeight : element.scrollWidth - element.clientWidth;
    if (scrolls && more > 1) return true;
  }
  return false;
}
