import ageChart2027 from "./data/age-chart-2027.json";
import type { ChartEntry } from "./age-chart";

type AgeEntry = { birth_year: number; birth_month: number; league_age: number };
export type PreviewRow = {
  line: number;
  playerId: string;
  firstName: string;
  lastName: string;
  birthDate: string;
  program: string;
  division: string;
  registrationNumber: string;
  paymentStatus: string;
  leagueAge: number | null;
  /** Optional "Coaches Kid" column: true/false, or null when the file has no such column or the cell is blank. */
  coachKid: boolean | null;
  /** Optional "Waitlist" column: true = on the waitlist, false = registered, null = no column or blank cell. */
  waitlist: boolean | null;
  /** The Sports Connect account email ("User Email"). Stays in the browser: only its fingerprint is sent (accountKey). */
  accountEmail: string;
  issues: string[];
};

// The account email column, used only to suggest siblings and coach's kids (as a fingerprint).
export const ACCOUNT_EMAIL_HEADERS = ["User Email", "Account Email", "Account Email Address", "Parent Email", "Primary Email"];

/** SHA-256 hex of the lower-cased email: the same fingerprint the database computes (private.email_key). */
export async function accountKey(email: string): Promise<string | null> {
  const e = email.trim().toLowerCase();
  if (!e || !e.includes("@")) return null;
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(e));
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

// Optional column marking a coach's child. Yes/No style values; anything else is flagged for review.
export const COACH_KID_HEADERS = ["Coaches Kid", "Coach's Kid", "Coach Kid", "Coaches Child", "Coach's Child"];
const headerKey = (h: string) => h.toLowerCase().replace(/[^a-z0-9]/g, "");
// Optional column marking a player on the league's waitlist (scored, but not drafted until taken off). Sports Connect
// has no such column: the league exports the registered and waitlist reports and merges them with this column.
export const WAITLIST_HEADERS = ["Waitlist", "Wait List", "Waitlisted", "On Waitlist", "On Wait List"];
/** Yes/No style values (true/false, y/n, 1/0); blank is null; anything else is "bad". */
export function parseYesNo(value: string): boolean | null | "bad" {
  return parseCoachKid(value);
}
export function parseCoachKid(value: string): boolean | null | "bad" {
  const v = value.trim().toLowerCase();
  if (v === "") return null;
  if (["true", "yes", "y", "1", "x"].includes(v)) return true;
  if (["false", "no", "n", "0"].includes(v)) return false;
  return "bad";
}

export const REQUIRED_HEADERS = [
  "Program Name", "Division Name", "Player Id", "Registration Number",
  "Player First Name", "Player Last Name", "Player Birth Date", "Order Payment Status",
];
export const ACTIVE_DIVISIONS = new Set(["AA", "AAA", "MAJORS", "JUNIORS", "SENIORS"]);
const ALLOWED_PAYMENT_STATUSES = new Set([
  "PAID",
  "PENDING",
  "UNPAID",
  "COMPLETED",
]);
const chartByBirthMonth = new Map<string, number>(
  (ageChart2027 as AgeEntry[]).map((entry) => [`${entry.birth_year}-${entry.birth_month}`, entry.league_age]),
);
/** The built-in 2027 chart (the default when no season chart is given). */
export const BUILT_IN_2027_CHART = ageChart2027 as ChartEntry[];
// A season's chart (uploaded on the Age chart page): undefined = the built-in 2027 chart; null = the season has none.
function chartMap(chart: ChartEntry[] | null | undefined) {
  if (chart === undefined) return chartByBirthMonth;
  return new Map((chart ?? []).map((e) => [`${e.birth_year}-${e.birth_month}`, e.league_age]));
}

export function parseCsv(text: string): string[][] {
  return parseCsvLines(text).map((r) => r.cells);
}

/** Non-blank records with their spreadsheet row number (blank rows are skipped but still counted). */
export function parseCsvLines(text: string): { cells: string[]; line: number }[] {
  const rows: { cells: string[]; line: number }[] = [];
  let line = 0;
  let row: string[] = [];
  let field = "";
  let quoted = false;
  const input = text.replace(/^\uFEFF/, "");
  for (let i = 0; i < input.length; i += 1) {
    const char = input[i];
    if (quoted) {
      if (char === '"' && input[i + 1] === '"') { field += '"'; i += 1; }
      else if (char === '"') quoted = false;
      else field += char;
    } else if (char === '"' && field.length === 0) quoted = true;
    else if (char === ",") { row.push(field); field = ""; }
    else if (char === "\n" || char === "\r") {
      if (char === "\r" && input[i + 1] === "\n") i += 1;
      row.push(field); field = "";
      line += 1;
      if (row.some((value) => value.trim() !== "")) rows.push({ cells: row, line });
      row = [];
    } else field += char;
  }
  if (quoted) throw new Error("The CSV contains an unclosed quoted field.");
  if (field.length > 0 || row.length > 0) {
    row.push(field);
    line += 1;
    if (row.some((value) => value.trim() !== "")) rows.push({ cells: row, line });
  }
  return rows;
}

export function normalizeDate(value: string): { iso: string; year: number; month: number } | null {
  const raw = value.trim();
  let year: number; let month: number; let day: number;
  const us = /^(\d{1,2})\/(\d{1,2})\/(\d{4})$/.exec(raw);
  const iso = /^(\d{4})-(\d{1,2})-(\d{1,2})$/.exec(raw);
  if (us) { month = Number(us[1]); day = Number(us[2]); year = Number(us[3]); }
  else if (iso) { year = Number(iso[1]); month = Number(iso[2]); day = Number(iso[3]); }
  else return null;
  const date = new Date(Date.UTC(year, month - 1, day));
  if (date.getUTCFullYear() !== year || date.getUTCMonth() !== month - 1 || date.getUTCDate() !== day) return null;
  return { iso: `${year.toString().padStart(4, "0")}-${month.toString().padStart(2, "0")}-${day.toString().padStart(2, "0")}`, year, month };
}

// League age from a season's age chart (by birth year and month), or null when the chart has no entry.
export function leagueAgeForBirthDate(value: string | null | undefined, chart?: ChartEntry[] | null): number | null {
  const date = value ? normalizeDate(value) : null;
  return date ? chartMap(chart).get(`${date.year}-${date.month}`) ?? null : null;
}

export function makePreview(text: string, chart?: ChartEntry[] | null): { rows: PreviewRow[]; missingHeaders: string[]; hasWaitlistColumn?: boolean } {
  const ages = chartMap(chart);
  const records = parseCsvLines(text);
  const parsed = records.map((r) => r.cells);
  if (parsed.length < 2) throw new Error("The file must include a header row and at least one registration.");
  const headers = parsed[0].map((header) => header.trim());
  const indexes = new Map(headers.map((header, index) => [header, index]));
  const missingHeaders = REQUIRED_HEADERS.filter((header) => !indexes.has(header));
  if (missingHeaders.length) return { rows: [], missingHeaders };
  const get = (cells: string[], header: string) => (cells[indexes.get(header)!] ?? "").trim();
  const kidHeader = headers.find((h) => COACH_KID_HEADERS.some((k) => headerKey(k) === headerKey(h)));
  const waitlistHeader = headers.find((h) => WAITLIST_HEADERS.some((k) => headerKey(k) === headerKey(h)));
  const emailHeader = ACCOUNT_EMAIL_HEADERS.map((a) => headers.find((h) => headerKey(h) === headerKey(a))).find(Boolean);
  const rows = parsed.slice(1).map((cells, index): PreviewRow => {
    const playerId = get(cells, "Player Id");
    const firstName = get(cells, "Player First Name");
    const lastName = get(cells, "Player Last Name");
    const birthDateRaw = get(cells, "Player Birth Date");
    const date = normalizeDate(birthDateRaw);
    const division = get(cells, "Division Name");
    const paymentStatus = get(cells, "Order Payment Status");
    const registrationNumber = get(cells, "Registration Number");
    const issues: string[] = [];
    if (!playerId) issues.push("Missing Player ID");
    if (!firstName || !lastName) issues.push("Missing player name");
    if (!date) issues.push("Invalid or missing birthdate");
    if (!paymentStatus || !ALLOWED_PAYMENT_STATUSES.has(paymentStatus.toUpperCase())) issues.push("Payment status needs review");
    if (!ACTIVE_DIVISIONS.has(division.toUpperCase())) issues.push("Division needs review");
    const leagueAge = date ? ages.get(`${date.year}-${date.month}`) ?? null : null;
    if (date && leagueAge === null) issues.push(chart === null ? "No age chart for this season (upload it on Age chart)" : "No reviewed age-chart entry");
    const kidRaw = kidHeader ? (cells[indexes.get(kidHeader)!] ?? "").trim() : "";
    const kid = parseCoachKid(kidRaw);
    if (kid === "bad") issues.push(`Coaches Kid value "${kidRaw}" not understood (use Yes or No)`);
    const waitlistRaw = waitlistHeader ? (cells[indexes.get(waitlistHeader)!] ?? "").trim() : "";
    const waitlist = parseYesNo(waitlistRaw);
    if (waitlist === "bad") issues.push(`Waitlist value "${waitlistRaw}" not understood (use true or false)`);
    return {
      line: records[index + 1].line,
      playerId,
      firstName,
      lastName,
      birthDate: date?.iso ?? birthDateRaw,
      program: get(cells, "Program Name"),
      division,
      registrationNumber,
      paymentStatus,
      leagueAge,
      coachKid: kid === "bad" ? null : kid,
      waitlist: waitlist === "bad" ? null : waitlist,
      accountEmail: emailHeader ? (cells[indexes.get(emailHeader)!] ?? "").trim() : "",
      issues,
    };
  });
  const counts = new Map<string, number>();
  for (const row of rows) if (row.playerId) counts.set(row.playerId, (counts.get(row.playerId) ?? 0) + 1);
  const registrationCounts = new Map<string, number>();
  for (const row of rows) if (row.registrationNumber) registrationCounts.set(row.registrationNumber, (registrationCounts.get(row.registrationNumber) ?? 0) + 1);
  for (const row of rows) {
    if (row.playerId && (counts.get(row.playerId) ?? 0) > 1) row.issues.push("Duplicate Player ID in file");
    if (row.registrationNumber && (registrationCounts.get(row.registrationNumber) ?? 0) > 1) row.issues.push("Duplicate Registration Number in file");
  }
  return { rows, missingHeaders, hasWaitlistColumn: Boolean(waitlistHeader) };
}


/** Escape a CSV cell for spreadsheet safety. Values that spreadsheet apps may
 * interpret as formulas are prefixed with an apostrophe before CSV quoting. */
export function safeCsvCell(value: string): string {
  const spreadsheetSafe = /^[\s\u0000-\u001f]*[=+@\-]/.test(value) ? `'${value}` : value;
  return `"${spreadsheetSafe.replaceAll('"', '""')}"`;
}
