// Run with: node --test Tests/docs.test.js
// Keeps the public docs (SECURITY, CONTRIBUTING, README, CLAUDE) in step with
// the code they describe, and pins the reset-sandbox guard that runs before
// any local state is wiped.

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { spawnSync } = require("node:child_process");

const ROOT = path.join(__dirname, "..");
const read = (rel) => fs.readFileSync(path.join(ROOT, rel), "utf8");
const flat = (s) => s.replace(/\s+/g, " ");

test("SECURITY.md names every bridge message BridgeMessage.swift parses", () => {
    const swift = read("Sources/Markee/BridgeMessage.swift");
    const kinds = [...swift.matchAll(/case "([A-Za-z]+)":/g)].map((m) => m[1]);
    assert.ok(kinds.length >= 13, `parsed ${kinds.length} kinds`);
    const header = read("Resources/web/app.js").split("(function")[0];
    for (const k of kinds) assert.match(header, new RegExp(`\\b${k}\\b`), `app.js header lists ${k}`);
    const security = read("SECURITY.md");
    for (const k of kinds) assert.ok(security.includes("`" + k + "`"), `SECURITY.md lists \`${k}\``);
});

test("SECURITY.md describes both write paths through writeBack", () => {
    const s = flat(read("SECURITY.md"));
    assert.doesNotMatch(s, /remaining write path is the task checkbox/);
    assert.match(s, /Quick Edit/);
    assert.match(s, /writeBack/);
    assert.match(s, /re-read/i);
    assert.match(s, /writable/);
});

test("SECURITY.md documents the export CSP as app.js sets it", () => {
    const app = read("Resources/web/app.js");
    const m = /const EXPORT_CSP = ((?:"[^"]*"\s*\+?\s*)+);/.exec(app);
    assert.ok(m, "EXPORT_CSP found");
    const csp = [...m[1].matchAll(/"([^"]*)"/g)].map((x) => x[1]).join("");
    const s = read("SECURITY.md");
    for (const directive of csp.split(";").map((d) => d.trim()).filter(Boolean)) {
        assert.ok(flat(s).includes("`" + directive + "`"), `SECURITY.md quotes \`${directive}\``);
    }
    assert.match(flat(s), /Access-Control-Allow-Origin/);
});

test("SECURITY.md states the export's image caps and refresh stripping as app.js sets them", () => {
    const app = read("Resources/web/app.js");
    const m = /const EXPORT_IMAGE_LIMITS = \{ image: (\d+) \* 1024 \* 1024, total: (\d+) \* 1024 \* 1024 \};/.exec(app);
    assert.ok(m, "EXPORT_IMAGE_LIMITS found");
    const s = flat(read("SECURITY.md"));
    assert.ok(s.includes(`over ${m[1]} MB`), `SECURITY.md names the ${m[1]} MB per-image cap`);
    assert.ok(s.includes(`past ${m[2]} MB`), `SECURITY.md names the ${m[2]} MB total cap`);
    assert.match(app, /meta\[http-equiv\]/);
    assert.ok(s.includes('`<meta http-equiv="refresh">`'), "SECURITY.md says the export drops meta refresh");
});

test("SECURITY.md names the file types revealed in Finder instead of opened", () => {
    const nav = read("Sources/Markee/NavigationPolicy.swift");
    const risky = /let risky: \[UTType\] = \[([^\]]+)\]/.exec(nav);
    assert.ok(risky, "risky list found");
    const s = flat(read("SECURITY.md"));
    const words = {
        svg: /SVG/, executable: /executables?/i, sourceCode: /source code/i,
        playlist: /playlists?/i, m3uPlaylist: /playlists?/i,
        commaSeparatedText: /CSV/, tabSeparatedText: /TSV/
    };
    for (const t of risky[1].split(",").map((x) => x.trim().replace(/^\./, ""))) {
        assert.ok(words[t], `known wording for .${t}`);
        assert.match(s, words[t], `SECURITY.md mentions .${t}`);
    }
});

test("CONTRIBUTING.md states the editing boundary in Quick Edit terms", () => {
    const c = flat(read("CONTRIBUTING.md"));
    assert.doesNotMatch(c, /checkboxes are the ceiling/);
    assert.match(c, /Quick Edit/);
    assert.match(c, /re-read-and-compare/);
});

test("README's license summary names every non-permissive license in the notices", () => {
    const notices = read("THIRD-PARTY-NOTICES.md");
    const readme = flat(read("README.md"));
    assert.doesNotMatch(readme, /under their own permissive licenses/);
    const extra = [];
    if (/MPL-2\.0/.test(notices)) extra.push(/MPL-2\.0/);
    if (/SIL Open Font License/.test(notices)) extra.push(/OFL/);
    assert.ok(extra.length > 0);
    for (const re of extra) assert.match(readme, re);
});

test("docs never hardcode /Applications/Xcode.app as DEVELOPER_DIR", () => {
    for (const f of ["CLAUDE.md", "README.md", "CONTRIBUTING.md"]) {
        assert.doesNotMatch(read(f), /DEVELOPER_DIR=\/Applications\/Xcode\.app/, f);
    }
    assert.match(read("CLAUDE.md"), /ls -d \/Applications\/Xcode\*\.app/);
});

const GUARD = path.join(ROOT, "scripts", "check-sandbox-env.sh");

function runGuard(contents) {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "markee-sandbox-"));
    const file = path.join(dir, ".env.local");
    if (contents !== null) fs.writeFileSync(file, contents);
    const env = { PATH: process.env.PATH, MARKEE_POLAR_BASE_URL: "https://sandbox-api.polar.sh",
                  MARKEE_POLAR_ORG_ID: "ambient" };
    const r = spawnSync("bash", [GUARD, file], { env, encoding: "utf8" });
    fs.rmSync(dir, { recursive: true, force: true });
    return r;
}

test("sandbox guard refuses a missing, production or blank-org env file", () => {
    assert.ok(fs.existsSync(GUARD), "scripts/check-sandbox-env.sh exists");
    assert.ok(fs.statSync(GUARD).mode & 0o111, "guard is executable");
    assert.notEqual(runGuard(null).status, 0, "missing file");
    assert.notEqual(runGuard("MARKEE_POLAR_ORG_ID=abc\n").status, 0, "no base URL");
    assert.notEqual(runGuard("MARKEE_POLAR_BASE_URL=https://api.polar.sh\nMARKEE_POLAR_ORG_ID=abc\n").status, 0,
        "production base URL");
    assert.notEqual(runGuard("MARKEE_POLAR_BASE_URL=https://sandbox-api.polar.sh\nMARKEE_POLAR_ORG_ID=\n").status, 0,
        "blank org (the .env.example default)");
    const ok = runGuard("MARKEE_POLAR_BASE_URL=https://sandbox-api.polar.sh\nMARKEE_POLAR_ORG_ID=abc\n");
    assert.equal(ok.status, 0, ok.stderr);
});

test("reset-sandbox runs the guard before it quits, builds or wipes", () => {
    const just = read("justfile");
    const recipe = /^reset-sandbox:([^\n]*)\n((?:[ \t]+[^\n]*\n|\n)*)/m.exec(just);
    assert.ok(recipe, "reset-sandbox recipe found");
    const deps = recipe[1].trim().split(/\s+/);
    assert.equal(deps[0], "_sandbox-guard", `deps: ${deps.join(" ")}`);
    assert.ok(deps.indexOf("_wipe") > 0);
    const guard = /^_sandbox-guard:[^\n]*\n((?:[ \t]+[^\n]*\n)*)/m.exec(just);
    assert.ok(guard, "_sandbox-guard recipe found");
    assert.match(guard[1], /scripts\/check-sandbox-env\.sh \.env\.local/);
    assert.doesNotMatch(recipe[2], /\[ -f \.env\.local \] &&/);
});
