import type { ComponentChildren } from 'preact';
import { useCallback, useEffect, useId, useLayoutEffect, useRef, useState } from 'preact/hooks';

export function usePopover<T extends HTMLElement = HTMLElement>(options?: {
  onOpen?: () => void;
}) {
  const id = useId();
  const [open, setOpen] = useState(false);
  const anchorRef = useRef<T | null>(null);
  const popoverRef = useRef<HTMLDivElement | null>(null);
  const onOpenRef = useRef(options?.onOpen);
  onOpenRef.current = options?.onOpen;
  const pendingContextRef = useRef<AbortController | null>(null);

  const show = useCallback(() => {
    const el = popoverRef.current;
    if (el?.isConnected && !el.matches(':popover-open')) el.showPopover();
  }, []);

  const onContextMenu = useCallback(
    (event: MouseEvent) => {
      event.preventDefault();
      pendingContextRef.current?.abort();
      if (event.buttons === 0) {
        show();
        return;
      }
      // macOS/Linux では contextmenu が pointerup より先に発火し、
      // 直後の pointerup で popover="auto" の light dismiss が走るため遅延表示する。
      const ac = new AbortController();
      pendingContextRef.current = ac;
      const opts = { capture: true, signal: ac.signal };
      window.addEventListener(
        'pointerup',
        () => {
          ac.abort();
          setTimeout(show, 0);
        },
        opts,
      );
      for (const type of ['pointercancel', 'pointerdown', 'blur'] as const) {
        window.addEventListener(type, () => ac.abort(), opts);
      }
    },
    [show],
  );

  useEffect(() => () => pendingContextRef.current?.abort(), []);

  const hide = useCallback(() => {
    const el = popoverRef.current;
    if (el?.matches(':popover-open')) el.hidePopover();
  }, []);

  const position = useCallback(() => {
    const menu = popoverRef.current;
    const anchor = anchorRef.current;
    if (!menu || !anchor) return;
    const anchorRect = anchor.getBoundingClientRect();
    const menuRect = menu.getBoundingClientRect();
    const top =
      anchorRect.top - menuRect.height - 8 >= 8
        ? anchorRect.top - menuRect.height - 8
        : anchorRect.bottom + 8;
    const left = Math.max(8, Math.min(anchorRect.left, window.innerWidth - menuRect.width - 8));
    menu.style.top = `${top}px`;
    menu.style.left = `${left}px`;
  }, []);

  useEffect(() => {
    const menu = popoverRef.current;
    if (!menu) return;
    const onToggle = (event: ToggleEvent) => {
      const nextOpen = event.newState === 'open';
      setOpen(nextOpen);
      if (nextOpen) onOpenRef.current?.();
    };
    menu.addEventListener('toggle', onToggle);
    return () => menu.removeEventListener('toggle', onToggle);
  }, []);

  useLayoutEffect(() => {
    const menu = popoverRef.current;
    if (!open || !menu) return;
    position();
    const focusTarget =
      menu.querySelector<HTMLElement>('[aria-checked="true"]') ??
      menu.querySelector<HTMLElement>('input, button');
    focusTarget?.focus();

    const ro = new ResizeObserver(position);
    ro.observe(menu);
    return () => ro.disconnect();
  }, [open, position]);

  useEffect(() => {
    if (!open) return;
    const onScroll = (event: Event) => {
      if (event.target !== popoverRef.current) hide();
    };
    window.addEventListener('resize', hide);
    window.addEventListener('scroll', onScroll, true);
    return () => {
      window.removeEventListener('resize', hide);
      window.removeEventListener('scroll', onScroll, true);
    };
  }, [open, hide]);

  return {
    open,
    anchorRef,
    show,
    onContextMenu,
    hide,
    triggerProps: { popoverTarget: id, 'aria-expanded': open },
    menuProps: { ref: popoverRef, id, class: 'device-menu', popover: 'auto' as const },
  };
}

export function AnchoredPopover({
  popover,
  role,
  children,
}: {
  popover: Pick<ReturnType<typeof usePopover>, 'open' | 'menuProps'>;
  role: 'menu' | 'dialog';
  children: ComponentChildren;
}) {
  return (
    <div {...popover.menuProps} role={role}>
      {popover.open && children}
    </div>
  );
}
