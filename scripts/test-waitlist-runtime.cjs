// Waitlist: import, re-import ticks, by hand, draft pools, Move player and Make teams against the LOCAL Supabase
// database (Docker container only; rolled back), then the Waitlist column in the Sports Connect file (no database).
const fs = require("node:fs");
const path = require("node:path");
const { spawnSync } = require("node:child_process");

const root = path.resolve(__dirname, "..");
const config = fs.readFileSync(path.join(root, "supabase", "config.toml"), "utf8");
const projectId = config.match(/^project_id\s*=\s*"([^"]+)"/m)?.[1];
if (!projectId) {
  console.error("FAIL: could not read project_id from supabase/config.toml");
  process.exit(1);
}
const container = `supabase_db_${projectId}`;
const sql = fs.readFileSync(path.join(__dirname, "sql", "waitlist-runtime-check.sql"), "utf8");
const result = spawnSync("docker", ["exec", "-i", container, "psql", "-U", "postgres", "-v", "ON_ERROR_STOP=1", "-q", "-At"], { input: sql, encoding: "utf8" });
if (result.error) {
  console.error(`FAIL: could not run docker (${result.error.message}). Is local Supabase running?`);
  process.exit(1);
}
const output = `${result.stdout ?? ""}${result.stderr ?? ""}`;
const notices = output.split(/\r?\n/).filter((line) => /PASS:|FAIL:|ERROR:/.test(line));
notices.forEach((line) => console.log(line.replace(/^.*?(PASS:|FAIL:|ERROR:)/, "$1")));
if (result.status !== 0) {
  console.error(`FAIL: waitlist runtime check exited with status ${result.status}`);
  if (!notices.length) console.error(output);
  process.exit(1);
}
const passes = notices.filter((line) => line.includes("PASS:")).length;
if (passes < 20) {
  console.error(`FAIL: expected 20 PASS lines, saw ${passes}`);
  process.exit(1);
}

// ---------- the Waitlist column in the Sports Connect file ----------
const jiti = require("jiti")(__filename, { alias: { "@": root } });
const { makePreview, REQUIRED_HEADERS } = jiti(path.join(root, "lib/sports-connect-preview.ts"));
const T = jiti(path.join(root, "lib/csv-templates.ts"));
let failed = 0;
const check = (label, ok, detail) => {
  console.log(`${ok ? "PASS" : "FAIL"}: ${label}${ok || detail === undefined ? "" : ` (${JSON.stringify(detail)})`}`);
  if (!ok) failed++;
};
const row = (id, wl) => ["Baseball", "AA", id, "", "Test", `Wl${id}`, "3/1/2018", "Paid", wl];
const csv = (head, rows) => [head.join(","), ...rows.map((r) => r.join(","))].join("\r\n");
const p = makePreview(csv([...REQUIRED_HEADERS, "Waitlist"], [row("1", "true"), row("2", "FALSE"), row("3", ""), row("4", "Yes"), row("5", "maybe")]));
check("Waitlist column: true/false/blank/yes become true/false/blank/true", JSON.stringify(p.rows.map((r) => r.waitlist)) === "[true,false,null,true,null]", p.rows.map((r) => r.waitlist));
check("an unclear Waitlist value is flagged for review", p.rows[4].issues.some((i) => i.includes("Waitlist")) && !p.rows[0].issues.some((i) => i.includes("Waitlist")));
check("the preview says whether the file has a Waitlist column", p.hasWaitlistColumn === true
  && makePreview(csv(REQUIRED_HEADERS, [row("1", "").slice(0, -1)])).hasWaitlistColumn === false);
check("\"Wait List\" and \"Waitlisted\" headings work too",
  makePreview(csv([...REQUIRED_HEADERS, "Wait List"], [row("1", "true")])).rows[0].waitlist === true
  && makePreview(csv([...REQUIRED_HEADERS, "Waitlisted"], [row("1", "false")])).rows[0].waitlist === false);
check("Sports Connect template lists Waitlist", T.SPORTS_CONNECT_TEMPLATE.columns.some((c) => c.name === "Waitlist"));

if (failed) {
  console.error(`FAIL: ${failed} waitlist file check(s) failed`);
  process.exit(1);
}
console.log("PASS: the waitlist holds at runtime (local database) and in the import file");
