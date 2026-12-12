// Run with: node --test Tests/ci-config.test.js
// Structural checks on the CI/release workflows and release scripts. The
// workflows can't run locally, so these pin the hardening that keeps a
// release reproducible and the signing job free of unpinned third-party code.

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { spawnSync } = require("node:child_process");

const ROOT = path.join(__dirname, "..");
const read = (rel) => fs.readFileSync(path.join(ROOT, rel), "utf8");
const ci = read(".github/workflows/ci.yml");
const release = read(".github/workflows/release.yml");
const RELEASE_XCODE = "/Applications/Xcode_16.4.app";

function jobs(workflow) {
    const lines = workflow.split("\n");
    const start = lines.indexOf("jobs:");
    assert.ok(start >= 0, "workflow has a jobs: section");
    const out = {};
    let name = null;
    for (const line of lines.slice(start + 1)) {
        if (/^\S/.test(line)) break;
        const m = /^ {2}([A-Za-z0-9_-]+):\s*$/.exec(line);
        if (m) { name = m[1]; out[name] = ""; continue; }
        if (name) out[name] += line + "\n";
    }
    return out;
}

function steps(jobText) {
    return jobText.split(/\n(?= {6}- )/).filter((s) => /^ {6}- /m.test(s));
}

const stepIndex = (list, re) => list.findIndex((s) => re.test(s));

test("every job in both workflows has a timeout", () => {
    for (const [file, wf] of [["ci.yml", ci], ["release.yml", release]]) {
        for (const [name, body] of Object.entries(jobs(wf))) {
            assert.match(body, /^ {4}timeout-minutes: \d+$/m, `${file}:${name} lacks timeout-minutes`);
        }
    }
});

test("the lldb backtrace step has its own timeout", () => {
    const step = steps(jobs(ci)["build-test"]).find((s) => /lldb --batch/.test(s));
    assert.ok(step, "backtrace step exists");
    assert.match(step, /timeout-minutes: \d+/);
});

test("ci.yml grants a read-only token", () => {
    assert.match(ci, /^permissions:\n {2}contents: read$/m);
});

test("every checkout drops the persisted token", () => {
    for (const [file, wf] of [["ci.yml", ci], ["release.yml", release]]) {
        for (const [name, body] of Object.entries(jobs(wf))) {
            for (const s of steps(body).filter((s) => /actions\/checkout@/.test(s))) {
                assert.match(s, /persist-credentials: false/, `${file}:${name} checkout persists credentials`);
            }
        }
    }
});

test("release toolchain is pinned and logged", () => {
    const j = jobs(release);
    for (const name of ["verify", "release"]) {
        assert.ok(j[name], `release.yml has a ${name} job`);
        assert.ok(j[name].includes(RELEASE_XCODE), `${name} pins ${RELEASE_XCODE}`);
        assert.match(j[name], /xcodebuild -version/);
        assert.match(j[name], /swift --version/);
    }
    const leg = /- os: macos-15\n(?:\s+(?!- )\w+: .*\n)*?\s+xcode: (\S+)/.exec(ci);
    assert.ok(leg, "ci.yml macos-15 leg names its Xcode");
    assert.equal(leg[1], RELEASE_XCODE, "ci.yml macos-15 leg matches the release Xcode");
    assert.match(jobs(ci)["build-test"], /xcodebuild -version/);
});

test("release is split: unprivileged verify, gated release", () => {
    const j = jobs(release);
    assert.match(release, /^permissions:\n {2}contents: read$/m);
    assert.doesNotMatch(j.verify, /environment:/);
    assert.doesNotMatch(j.verify, /contents: write/);
    assert.match(j.release, /^ {4}needs: verify$/m);
    assert.match(j.release, /^ {4}environment: release$/m);
    assert.match(j.release, /^ {4}permissions:\n {6}contents: write\b/m);
});

test("the signing job runs no Homebrew or just binaries", () => {
    const body = jobs(release).release;
    assert.doesNotMatch(body, /\bbrew\b/);
    assert.doesNotMatch(body, /(^|\s)just\s/m);
});

test("on-main stays first in both release jobs; version checks precede any build", () => {
    const j = jobs(release);
    for (const name of ["verify", "release"]) {
        const list = steps(j[name]);
        const onMain = stepIndex(list, /merge-base --is-ancestor/);
        assert.ok(onMain >= 0, `${name} keeps the on-main check`);
        const heavy = stepIndex(list, /swiftlint lint|run: just |fetch-vendor|swift build|swift test|build-app\.sh/);
        assert.ok(heavy > onMain, `${name}: on-main precedes any lint/build/test`);
    }
    const list = steps(j.verify);
    const onMain = stepIndex(list, /merge-base --is-ancestor/);
    const tag = stepIndex(list, /check-plist-versions\.sh --tag/);
    const heavy = stepIndex(list, /swiftlint lint|run: just |fetch-vendor|swift build|swift test/);
    assert.ok(tag === onMain + 1, "tag-vs-plist check runs right after on-main");
    assert.ok(tag < heavy, "tag-vs-plist check precedes lint/build/test");
});

test("release checks the updater's requirement after signing and again after stapling", () => {
    const list = steps(jobs(release).release);
    const verify = /run: \.\/scripts\/verify-update-requirement\.sh Markee\.app/;
    const checks = list.map((s, i) => (verify.test(s) ? i : -1)).filter((i) => i >= 0);
    const signed = stepIndex(list, /codesign -dvv Markee\.app/);
    const notarize = stepIndex(list, /notarize-app\.sh Markee\.app/);
    const zip = stepIndex(list, /ditto -c -k[^\n]*Markee\.app\.zip/);
    assert.ok(signed >= 0 && notarize > signed && zip > notarize, "sign, notarize, zip steps exist in order");
    assert.ok(checks.some((i) => i > signed && i < notarize), "requirement checked between signing and notarizing");
    assert.ok(checks.some((i) => i > notarize && i < zip), "requirement re-checked on the stapled bundle before zipping");
});

test("verify-update-requirement.sh enforces the pinned requirement file exactly", () => {
    const script = read("scripts/verify-update-requirement.sh");
    assert.match(script, /update-requirement\.txt/);
    assert.match(script, /codesign --verify[^\n]*--strict/);
    assert.match(script, /-R "=\$REQUIREMENT"/);
});

test("ci.yml checks the plist versions", () => {
    assert.match(ci, /scripts\/check-plist-versions\.sh/);
});

test("notarytool wait is bounded", () => {
    assert.match(read("scripts/notarize-app.sh"), /notarytool submit[^\n]*--wait[^\n]*--timeout \d+m/);
});

const CHECK = path.join(ROOT, "scripts", "check-plist-versions.sh");
const PLISTS = ["Info.plist", "QuickLookPreview-Info.plist", "QuickLookThumbnail-Info.plist"];

function plistCopy(t) {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "markee-plists-"));
    t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
    for (const p of PLISTS) fs.copyFileSync(path.join(ROOT, "Resources", p), path.join(dir, p));
    return dir;
}

const run = (...args) => spawnSync(CHECK, args, { encoding: "utf8" });
const plutil = (...args) => spawnSync("/usr/bin/plutil", args, { encoding: "utf8" });

test("plist version check passes on the repo", () => {
    const r = run();
    assert.equal(r.status, 0, r.stderr);
});

for (const key of ["CFBundleShortVersionString", "CFBundleVersion"]) {
    test(`plist version check fails on a mismatched ${key}`, (t) => {
        const dir = plistCopy(t);
        plutil("-replace", key, "-string", "0.0.1", path.join(dir, "QuickLookThumbnail-Info.plist"));
        const r = run(dir);
        assert.notEqual(r.status, 0);
        assert.match(r.stderr, new RegExp(key));
    });
}

test("plist version check compares a tag, ignoring a pre-release suffix", (t) => {
    const dir = plistCopy(t);
    const version = plutil("-extract", "CFBundleShortVersionString", "raw", path.join(dir, "Info.plist")).stdout.trim();
    assert.equal(run("--tag", `v${version}`, dir).status, 0);
    assert.equal(run("--tag", `v${version}-rc.1`, dir).status, 0);
    const bad = run("--tag", "v0.0.0", dir);
    assert.notEqual(bad.status, 0);
    assert.match(bad.stderr, /does not match/);
});

test("the lint job shellchecks the scripts and actionlints the workflows", () => {
    const body = jobs(ci).lint;
    assert.match(body, /shellcheck scripts\/\*\.sh Resources\/cli\/markee/);
    assert.match(body, /^\s+run: actionlint\b/m);
});

for (const [tool, args] of [["shellcheck", ["scripts/*.sh", "Resources/cli/markee"]], ["actionlint", []]]) {
    const probe = spawnSync("/bin/sh", ["-c", `command -v ${tool}`]);
    test(`${tool} is clean on the repo`, { skip: probe.status !== 0 && `${tool} not installed` }, () => {
        const r = spawnSync("/bin/sh", ["-c", [tool, ...args].join(" ")], { cwd: ROOT, encoding: "utf8" });
        assert.equal(r.status, 0, r.stdout + r.stderr);
    });
}

test("fetch-vendor's curl retries, stays on HTTPS and never leaves a partial file", () => {
    const script = read("scripts/fetch-vendor.sh");
    const curl = /^\s*(?:if ! )?curl .*$/m.exec(script.replace(/\\\n\s*/g, " "));
    assert.ok(curl, "fetch-vendor.sh calls curl");
    for (const flag of ["-fsSL", "--proto '=https'", "--proto-redir '=https'", "--tlsv1.2", "--retry 3", "--retry-all-errors"]) {
        assert.ok(curl[0].includes(flag), `curl lacks ${flag}`);
    }
    assert.match(script, /rm -f "\$tmp"/, "a failed download's temp file is removed");
});

test("test-js runs every Tests/*.test.js by glob", () => {
    const recipe = /^test-js:\n((?: {4}.*\n)+)/m.exec(read("justfile"));
    assert.ok(recipe, "justfile has a test-js recipe");
    assert.match(recipe[1], /node --test Tests\/\*\.test\.js/);
});

test(".gitignore keeps signing keys and certificates out of git", () => {
    const names = ["markee.p12", "key.p8", "AuthKey_ABC123.p8", "dev.cer", "build.keychain-db", "Markee.mobileprovision"];
    const r = spawnSync("git", ["check-ignore", "--no-index", ...names], { cwd: ROOT, encoding: "utf8" });
    const ignored = r.stdout.split("\n").filter(Boolean);
    assert.deepEqual(names.filter((n) => !ignored.includes(n)), []);
});
