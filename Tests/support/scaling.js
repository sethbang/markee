"use strict";
// Wall-clock budgets flake on a loaded machine. These checks guard against
// super-linear blowups instead: quadrupling the input must cost well under
// the 16x a quadratic would, using the fastest of several runs.
const assert = require("node:assert/strict");

function fastest(fn, runs) {
    let best = Infinity;
    for (let i = 0; i < runs; i++) {
        const t = process.hrtime.bigint();
        fn();
        best = Math.min(best, Number(process.hrtime.bigint() - t) / 1e6);
    }
    return best;
}

/// `make(k)` builds the input at scale k; `run(input)` is timed at k = 1 and 4.
/// Below `floorMs` at the large size the work is too small to matter (and too
/// small to time), so the ratio isn't checked.
function assertNearLinear(make, run, { runs = 3, maxRatio = 8, floorMs = 20 } = {}) {
    const small = make(1);
    const large = make(4);
    run(small); // warm up the JIT
    const a = fastest(() => run(small), runs);
    const b = fastest(() => run(large), runs);
    if (b < floorMs) return;
    assert.ok(b / Math.max(a, 0.5) < maxRatio,
        `4x input took ${(b / Math.max(a, 0.5)).toFixed(1)}x as long (${a.toFixed(1)}ms -> ${b.toFixed(1)}ms)`);
}

module.exports = { assertNearLinear };
