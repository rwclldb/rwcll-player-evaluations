"use client";

import { Button } from "@/components/ui/button";

// Ticks (or unticks) every waiting change for one field in the surrounding form, e.g. all waitlist changes at once.
// The changes are still applied only when "Apply ticked changes" is pressed.
export function TickAllButton({ field, label }: { field: string; label: string }) {
  const set = (button: HTMLButtonElement, checked: boolean) => {
    const boxes = button.form?.querySelectorAll<HTMLInputElement>(`input[name="change"][value$=":${field}"]`) ?? [];
    boxes.forEach((b) => { b.checked = checked; });
  };
  return (
    <span className="flex flex-wrap gap-2">
      <Button type="button" variant="outline" size="sm" onClick={(e) => set(e.currentTarget, true)}>{label}</Button>
      <Button type="button" variant="ghost" size="sm" onClick={(e) => set(e.currentTarget, false)}>Untick them</Button>
    </span>
  );
}
