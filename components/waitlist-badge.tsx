// Marks a registration on the league's waitlist: scored as usual, but not in any draft pool until taken off.
export function WaitlistBadge({ short = false }: { short?: boolean }) {
  return (
    <span title="On the waitlist: scored as usual, but can't be drafted or placed on a team until taken off the waitlist"
      className="inline-flex shrink-0 items-center rounded bg-violet-500/15 px-1.5 py-0.5 text-[10px] font-bold uppercase tracking-wide text-violet-800 dark:text-violet-300 print:border print:border-black print:bg-transparent print:text-black">
      {short ? "WL" : "Waitlist"}
    </span>
  );
}
