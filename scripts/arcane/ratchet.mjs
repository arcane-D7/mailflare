#!/usr/bin/env node
// Ratchet gate: fails only on lint errors or failing tests that are not in a
// committed baseline. Upstream main is red on both (verified on df2bcf41), so
// the fork measures "no new failures" instead of trusting a broken gate.
//
//   node scripts/arcane/ratchet.mjs lint  lint.log
//   node scripts/arcane/ratchet.mjs test  test.log
//   node scripts/arcane/ratchet.mjs test  test.log --update   (rewrite the baseline)
//   node scripts/arcane/ratchet.mjs test  test.log --list     (print every key)
//
// Baselines live in .github/arcane/<kind>-baseline.txt, one key per line.
// Keys: lint  -> <file>|<rule>          (file paths relative to the repo)
//       test  -> <file>::<test name>    (file relative, from tests/ onwards)
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "..", "..");
const [, , kind, logPath, ...flags] = process.argv;
if ((kind !== "lint" && kind !== "test") || !logPath) {
	console.error("usage: ratchet.mjs <lint|test> <log-file> [--update]");
	process.exit(2);
}
const update = flags.includes("--update");
const list = flags.includes("--list");
const baselinePath = resolve(root, ".github", "arcane", `${kind}-baseline.txt`);
const text = readFileSync(resolve(logPath), "utf8");

function relative(path) {
	const normalized = path.replace(/\\/g, "/");
	const at = normalized.lastIndexOf("tests/");
	return at >= 0 ? normalized.slice(at) : normalized.replace(/^\.\//, "");
}

function lintKeys(body) {
	const keys = new Set();
	for (const line of body.split(/\r?\n/)) {
		const match = /^(.+?):\d+:\d+: error (\S+?)(?:\s|$)/.exec(line);
		if (match) keys.add(`${relative(match[1])}|${match[2].replace(/:$/, "")}`);
	}
	return keys;
}

function testKeys(body) {
	const lines = body.split(/\r?\n/);
	const keys = new Set();
	const filesFailing = new Set();
	const filesWithCases = new Set();
	let currentFile = null;
	// The TAP reporter lists a file as one top-level unit, but a file with a
	// single failing test can surface that test at top level too; the YAML
	// block after the line carries the real file in `location:`.
	const addCase = (index, name) => {
		if (/\s# (SKIP|TODO)\s*$/.test(name)) return;
		let file = currentFile;
		for (let j = index + 1; j < Math.min(index + 40, lines.length); j += 1) {
			const next = lines[j];
			if (/^(ok|not ok|# Subtest)/.test(next)) break;
			const location = /^\s+location: '?(.+?):\d+:\d+'?$/.exec(next);
			if (location) {
				file = relative(location[1]);
				break;
			}
		}
		file ??= "(unknown)";
		keys.add(`${file}::${name.trim()}`);
		filesWithCases.add(file);
	};
	for (let i = 0; i < lines.length; i += 1) {
		const line = lines[i];
		const top = /^(ok|not ok) \d+ - (.+)$/.exec(line);
		if (top) {
			const name = top[2].trim();
			if (/\.(mjs|cjs|js|ts|tsx|cts|mts)$/.test(name)) {
				currentFile = relative(name);
				if (top[1] === "not ok") filesFailing.add(currentFile);
			} else if (top[1] === "not ok") {
				addCase(i, name);
			}
			continue;
		}
		const sub = /^\s+not ok \d+ - (.+)$/.exec(line);
		if (sub) addCase(i, sub[1]);
	}
	// A file that fails as a whole (import, syntax or bundling error) has no failing case of its own.
	for (const failing of filesFailing) if (!filesWithCases.has(failing)) keys.add(`${failing}::(file)`);
	return keys;
}

const current = kind === "lint" ? lintKeys(text) : testKeys(text);
const baseline = new Set(
	existsSync(baselinePath)
		? readFileSync(baselinePath, "utf8").split(/\r?\n/).map((line) => line.trim()).filter((line) => line && !line.startsWith("#"))
		: [],
);

if (list) {
	for (const key of [...current].sort()) console.log(key);
	process.exit(0);
}

if (update) {
	writeFileSync(baselinePath, `# ${kind} baseline: known failures inherited from upstream. Never add a failure caused by an arcane patch.\n`);
	writeFileSync(baselinePath, [...current].sort().map((key) => `${key}\n`).join(""), { flag: "a" });
	console.log(`ratchet: wrote ${current.size} ${kind} key(s) to ${kind}-baseline.txt`);
	process.exit(0);
}

const fresh = [...current].filter((key) => !baseline.has(key)).sort();
const gone = [...baseline].filter((key) => !current.has(key)).sort();
console.log(`ratchet (${kind}): ${current.size} now, ${baseline.size} in baseline, ${fresh.length} new, ${gone.length} fixed`);
for (const key of fresh) console.log(`  NEW      ${key}`);
for (const key of gone) console.log(`  FIXED    ${key}  (remove it from the baseline)`);
if (gone.length) console.log("ratchet: the baseline can shrink; run the gate with --update after reviewing the log");
if (fresh.length) {
	console.error(`ratchet: ${fresh.length} new ${kind} failure(s); not deploying`);
	process.exit(1);
}
