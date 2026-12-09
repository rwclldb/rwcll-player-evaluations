import Link from "next/link";
import { ArrowLeft, Award } from "lucide-react";
import { Button } from "@/components/ui/button";
import { redirect } from "next/navigation";
import { createClient } from "@/lib/supabase/server";
import { getMyRoles, onlyEventStaff } from "@/lib/my-roles";
import { DraftReportTable, type DraftReportRow, type ReportNote } from "./draft-report-table";
import type { ScoreIssue } from "./report-flags";
import { fetchAllRows } from "@/lib/supabase/fetch-all";

const CORE = ["hitting", "throwing", "grounders", "fly_balls", "running_awareness"];
type IssueRow = {
  id: number; player_season_id: number; evaluator_user_id: string; evaluator_type: ScoreIssue["evaluator_type"]; status: ScoreIssue["status"];
  ratings: { rating_categories: { code: string } | { code: string }[] | null }[];
};

// Admins: the evaluations behind the draft, Not Evaluated and blank-skill flags, so each flag can link to
// that scorer's View / correct page. Admins read evaluations, ratings and names directly (RLS).
async function loadScoreIssues(supabase: Awaited<ReturnType<typeof createClient>>, sessionId: number): Promise<ScoreIssue[]> {
  const { data } = await fetchAllRows<IssueRow>((from, to) => supabase.from("evaluations")
    .select("id, player_season_id, evaluator_user_id, evaluator_type, status, ratings(rating_categories(code))")
    .eq("evaluation_session_id", sessionId).order("id").range(from, to));
  const issues = data
    .map((e) => ({ ...e, blank: CORE.filter((c) => !e.ratings.some((r) => [r.rating_categories].flat().some((rc) => rc?.code === c))).length }))
    .filter((e) => e.status !== "submitted" || e.blank > 0);
  const ids = [...new Set(issues.map((e) => e.evaluator_user_id))];
  const { data: profiles } = ids.length ? await supabase.from("user_profiles").select("user_id, display_name").in("user_id", ids) : { data: [] };
  const name = new Map((profiles ?? []).map((p) => [p.user_id as string, (p.display_name as string) || "A scorer"]));
  return issues.map((e) => ({
    id: e.id, player_season_id: e.player_season_id, evaluator_type: e.evaluator_type, status: e.status, blank: e.blank,
    scorer: name.get(e.evaluator_user_id) ?? "A scorer",
  }));
}

type ReportSession = {
  session_id: number;
  season_id: number;
  season_name: string;
  league_age: number;
  status: string;
  released: boolean;
};

export default async function DraftReportsPage({
  searchParams,
}: {
  searchParams: Promise<{ sessionId?: string; message?: string; error?: string }>;
}) {
  const params = await searchParams;
  const supabase = await createClient();
  if (onlyEventStaff(await getMyRoles(supabase))) redirect("/protected");
  const { data: isAdmin } = await supabase.rpc("is_admin");
  const administrator = isAdmin === true;

  // The database decides which age groups this person may open (admins: all; coaches: released only).
  const { data: sessionData, error: sessionError } = await supabase.rpc("draft_report_sessions");
  const sessions = (sessionData ?? []) as ReportSession[];
  const seasonId = sessions.find((s) => String(s.session_id) === params.sessionId)?.season_id ?? sessions[0]?.season_id;
  const seasonSessions = sessions.filter((s) => s.season_id === seasonId);
  const selected = seasonSessions.find((s) => String(s.session_id) === params.sessionId) ?? seasonSessions[0];

  let rows: DraftReportRow[] = [];
  let notes: ReportNote[] = [];
  let isCoach = false;
  let reportError: string | null = null;
  let coachKids: number[] = [];
  let waitlisted: number[] = [];
  let exemptions: { player_season_id: number; scope: "attendance" | "evaluation" | "both" }[] = [];
  let stars: number[] = [];
  let scoreIssues: ScoreIssue[] = [];
  let called: number[] | null = null;
  if (selected) {
    const [report, noteResult, roleResult] = await Promise.all([
      supabase.rpc("draft_report", { p_session_id: selected.session_id }),
      supabase.rpc("player_notes", { p_session_id: selected.session_id }),
      supabase.rpc("my_season_roles"),
    ]);
    isCoach = ((roleResult.data ?? []) as { role_name: string; season_id: number }[])
      .some((r) => r.role_name === "coach" && r.season_id === selected.season_id);
    if (report.error) reportError = report.error.message;
    rows = (report.data ?? []) as DraftReportRow[];
    notes = (noteResult.data ?? []) as ReportNote[];
    // Coach's kids (shown to everyone who can open the report) and this viewer's private stars.
    const ids = rows.map((r) => r.player_season_id);
    if (ids.length) {
      const [kidResult, starResult, exemptResult, waitlistResult] = await Promise.all([
        supabase.from("player_seasons").select("id").in("id", ids).eq("is_coach_kid", true),
        supabase.from("player_stars").select("player_season_id").in("player_season_id", ids),
        // Exemptions: who is excused and from what (no reasons), for everyone who can open the report.
        supabase.rpc("session_exemptions", { p_session_id: selected.session_id }),
        // On the waitlist: scored, but not available in the draft.
        supabase.from("player_seasons").select("id").in("id", ids).eq("is_waitlisted", true),
      ]);
      waitlisted = (waitlistResult.data ?? []).map((k) => k.id as number);
      exemptions = (exemptResult.data ?? []) as typeof exemptions;
      coachKids = (kidResult.data ?? []).map((k) => k.id as number);
      stars = (starResult.data ?? []).map((s) => s.player_season_id as number);
    }
    if (administrator) scoreIssues = await loadScoreIssues(supabase, selected.session_id);
    // The announcer's calls (any event): "Not called" flags, only where calling was used in this age group.
    const { data: callData } = await supabase.rpc("session_calls", { p_session_id: selected.session_id });
    const callIds = ((callData ?? []) as { player_season_id: number }[]).map((c) => Number(c.player_season_id));
    called = callIds.length ? [...new Set(callIds)] : null;
  }

  return (
    <div className="space-y-6">
      <div className="flex flex-col gap-3 border-b border-border pb-5 print:hidden">
        <Button asChild variant="ghost" size="sm" className="h-8 w-fit px-2 text-xs text-muted-foreground hover:text-foreground">
          <Link href="/protected"><ArrowLeft className="mr-1 h-4 w-4" /> Home</Link>
        </Button>
        <h1 className="flex items-center gap-2 text-2xl font-bold tracking-tight text-foreground sm:text-3xl">
          <Award className="h-7 w-7 text-emerald-700 dark:text-emerald-400" /> Draft Reports
        </h1>
        <p className="text-sm text-muted-foreground">
          Coach and independent-evaluator averages are kept separate. Each overall is the average of the 5 core skills that were rated; blanks are never counted as zero. Only submitted evaluations count. A number in (parentheses) after a coach average leaves out the highest and lowest coach score for each skill that 3 or more coaches scored.
        </p>
      </div>

      {sessionError && (
        <div role="alert" className="rounded-lg border border-rose-500/30 bg-rose-500/10 p-4 text-sm text-rose-700 dark:text-rose-300">
          Could not load age groups: {sessionError.message}
        </div>
      )}

      {params.message && <div role="status" className="rounded-lg border border-emerald-500/30 bg-emerald-500/10 p-3 text-sm text-emerald-700 dark:text-emerald-300 print:hidden">{params.message}</div>}
      {params.error && <div role="alert" className="rounded-lg border border-rose-500/30 bg-rose-500/10 p-3 text-sm text-rose-700 dark:text-rose-300 print:hidden">{params.error}</div>}

      {!sessionError && sessions.length === 0 && (
        <div className="rounded-lg border border-border bg-card p-6 text-center text-sm text-muted-foreground">
          {administrator
            ? "No age-group sessions exist yet. Create them on the Sessions page."
            : "No draft reports have been released yet. An administrator releases each age group after evaluations are locked."}
        </div>
      )}

      {selected && (
        <>
          <nav aria-label="Age groups" className="flex flex-wrap gap-2 print:hidden">
            {seasonSessions.map((s) => (
              <Link
                key={s.session_id}
                href={`/protected/draft-reports?sessionId=${s.session_id}`}
                aria-current={s.session_id === selected.session_id ? "page" : undefined}
                className={`rounded-md border px-3 py-1.5 text-sm font-medium ${
                  s.session_id === selected.session_id
                    ? "border-emerald-600 bg-emerald-600 text-white"
                    : "border-border bg-card text-foreground hover:bg-accent"
                }`}
              >
                Age {s.league_age}
                {administrator && !s.released && <span className="ml-1 text-[10px] opacity-75">(not released)</span>}
              </Link>
            ))}
          </nav>

          {administrator && !selected.released && (
            <div role="status" className="rounded-lg border border-amber-500/30 bg-amber-500/10 p-3 text-sm text-amber-800 dark:text-amber-200 print:hidden">
              Coaches cannot see this age group yet ({selected.status === "locked" ? "locked, not released" : `session is ${selected.status}`}). Release it on the{" "}
              <Link href="/protected/sessions" className="underline">Sessions page</Link> when you are ready.
            </div>
          )}

          {reportError ? (
            <div role="alert" className="rounded-lg border border-rose-500/30 bg-rose-500/10 p-4 text-sm text-rose-700 dark:text-rose-300">{reportError}</div>
          ) : (
            <DraftReportTable
              rows={rows}
              title={`${selected.season_name} — Age ${selected.league_age} Draft Report`}
              fileName={`draft-report-${selected.season_name.replace(/\s+/g, "-").toLowerCase()}-age-${selected.league_age}.csv`}
              administrator={administrator}
              coachKids={coachKids}
              waitlisted={waitlisted}
              exemptions={exemptions}
              stars={stars}
              notes={notes}
              canWritePrivate={isCoach}
              returnTo={`/protected/draft-reports?sessionId=${selected.session_id}`}
              scoreIssues={scoreIssues}
              called={called}
            />
          )}
        </>
      )}
    </div>
  );
}
