import fs from "node:fs";
import path from "node:path";
import { parseArgs } from "node:util";

const { values } = parseArgs({
  options: {
    previous: { type: "string" },
    current: { type: "string" },
    output: { type: "string" }
  }
});
const { previous: previousPath, current: currentPath, output: outputDir } = values;
if (!previousPath || !currentPath || !outputDir) {
  process.stderr.write(JSON.stringify({status: "ERROR", code: "USAGE", message: "Required: --previous <inventory.json> --current <inventory.json> --output <dir>"}) + "\n");
  process.exit(2);
}

function readSnapshot(file) {
  const rows = JSON.parse(fs.readFileSync(file, "utf8").replace(/^\uFEFF/, ""));
  if (!Array.isArray(rows)) throw new Error("A snapshot must be a JSON array.");
  const nodeIds = new Set();
  return rows.map(row => {
    const { node_id, full_name, repository_url } = row;
    const current_stars = row.stars ?? row.current_stars;
    const current_forks = row.forks ?? row.current_forks;
    if (!node_id || nodeIds.has(node_id) || !/^[a-z\d][a-z\d-]*\/[a-z\d_.-]+$/i.test(full_name) ||
        !Number.isSafeInteger(current_stars) || current_stars < 0 ||
        !Number.isSafeInteger(current_forks) || current_forks < 0) {
      throw new Error("Invalid repository identity, duplicate node ID, or invalid counts.");
    }
    nodeIds.add(node_id);
    const star_tier = current_stars >= 100000 ? "100k+" :
      current_stars >= 50000 ? "50k-99,999" :
        current_stars >= 10000 ? "10k-49,999" : "";
    return { node_id, full_name, repository_url, current_stars, current_forks, star_tier };
  });
}
const tierRank = tier => ({"10k-49,999": 1, "50k-99,999": 2, "100k+": 3}[tier] ?? 0);
const csvEscape = value => {
  const text = value == null ? "" : String(value);
  const s = typeof value === "string" && /^(?:[\t\r\n]|\s*[=+@-])/.test(text) ? `'${text}` : text;
  return /[",\r\n]/.test(s) ? `"${s.replaceAll('"', '""')}"` : s;
};

try {
  const previous = readSnapshot(previousPath);
  const current = readSnapshot(currentPath);
  const oldMap = new Map(previous.map(r => [r.node_id, r]));
  const newMap = new Map(current.map(r => [r.node_id, r]));
  const deltas = [];
  for (const row of current) {
    const old = oldMap.get(row.node_id);
    if (!old) {
      deltas.push({...row, delta_type: "new", stars_delta: null, forks_delta: null, previous_tier: "", current_tier: row.star_tier});
      continue;
    }
    const starsDelta = Number(row.current_stars) - Number(old.current_stars);
    const forksDelta = Number(row.current_forks) - Number(old.current_forks);
    const crossed = tierRank(row.star_tier) > tierRank(old.star_tier);
    if (crossed || starsDelta !== 0 || forksDelta !== 0 || row.full_name !== old.full_name) {
      deltas.push({...row, delta_type: crossed ? "tier_crossing" : "metadata_update", stars_delta: starsDelta, forks_delta: forksDelta, previous_tier: old.star_tier, current_tier: row.star_tier});
    }
  }
  for (const old of previous) {
    if (!newMap.has(old.node_id)) deltas.push({...old, delta_type: "missing_from_current", stars_delta: null, forks_delta: null, previous_tier: old.star_tier, current_tier: ""});
  }
  deltas.sort((a, b) => (b.stars_delta ?? -Infinity) - (a.stars_delta ?? -Infinity) || a.full_name.localeCompare(b.full_name));
  const summary = {
    status: "PASS",
    previous_count: previous.length,
    current_count: current.length,
    new_count: deltas.filter(r => r.delta_type === "new").length,
    tier_crossing_count: deltas.filter(r => r.delta_type === "tier_crossing").length,
    missing_count: deltas.filter(r => r.delta_type === "missing_from_current").length,
    changed_count: deltas.length,
    top_star_growth: deltas.filter(r => Number.isFinite(r.stars_delta)).slice(0, 25).map(r => ({node_id: r.node_id, full_name: r.full_name, stars_delta: r.stars_delta, current_stars: r.current_stars})),
    compared_at: new Date().toISOString()
  };
  fs.mkdirSync(outputDir, {recursive: true});
  fs.writeFileSync(path.join(outputDir, "delta_summary.json"), JSON.stringify(summary, null, 2), "utf8");
  fs.writeFileSync(path.join(outputDir, "high_star_deltas.json"), JSON.stringify(deltas, null, 2), "utf8");
  const columns = ["node_id", "full_name", "repository_url", "delta_type", "stars_delta", "forks_delta", "previous_tier", "current_tier", "current_stars", "current_forks"];
  const lines = [columns.join(","), ...deltas.map(r => columns.map(c => csvEscape(r[c])).join(","))];
  fs.writeFileSync(path.join(outputDir, "high_star_deltas.csv"), "\ufeff" + lines.join("\r\n") + "\r\n", "utf8");
  process.stdout.write(JSON.stringify(summary) + "\n");
} catch (error) {
  process.stderr.write(JSON.stringify({status: "ERROR", code: "DELTA_FAILED", message: error.message}) + "\n");
  process.exit(1);
}
