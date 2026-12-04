#!/usr/bin/env node
// Ratchet gate: fails only on lint errors or failing tests that are not in a
// committed baseline. Upstream main is red on both (verified on df2bcf41), so
// the fork measures "no new failures" instead of trusting a broken gate.
//
//   node scripts/arcane/ratchet.mjs lint  lint.log
//   node scripts/arcane/ratchet.mjs test  test.log
//   node scripts/arcane/ratchet.mjs test  test.log --update         (rewrite the baseline)
//   node scripts/arcane/ratchet.mjs test  test.log --list           (print every key)
//   node scripts/arcane/ratchet.mjs test  test.log --list-files     (print the failing files)
//   node scripts/arcane/ratchet.mjs test  test.log --retest retest.log
//
// --retest takes a second TAP log that re-ran only the failing files once; a
// key that passes there is reported as FLAKY and does not block the gate.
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
	console.error("usage: ratchet.mjs <lint|test> <log-file> [--update] [--list] [--list-files] [--retest <log>]");
	process.exit(2);
}
const update = flags.includes("--update");
const list = flags.includes("--list");
const listFiles = flags.includes("--list-files");
const retestFlag = flags.indexOf("--retest");
const retestPath = retestFlag >= 0 ? flags[retestFlag + 1] : undefined;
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

function parseTaps(body) {
	const lines = body.split(/\r?\n/);
	const fail = new Set();
	const pass = new Set();
	const filesFailing = new Set();
	const filesWithCases = new Set();
	let currentFile = null;
	// The TAP reporter lists a file as one top-level unit, but a file with a
	// single failing test can surface that test at top level too; the YAML
	// block after the line carries the real file in `location:`.
	const addCase = (index, name, status) => {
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
		(status === "ok" ? pass : fail).add(`${file}::${name.trim()}`);
		// Only a failing case counts here: passing cases inside a file that
		// failed as a whole must not hide the file-level failure.
		if (status !== "ok") filesWithCases.add(file);
	};
	for (let i = 0; i < lines.length; i += 1) {
		const line = lines[i];
		const top = /^(ok|not ok) \d+ - (.+)$/.exec(line);
		if (top) {
			const name = top[2].trim();
			if (/\.(mjs|cjs|js|ts|tsx|cts|mts)$/.test(name)) {
				currentFile = relative(name);
				if (top[1] === "not ok") filesFailing.add(currentFile);
				else pass.add(`${currentFile}::(file)`);
			} else if (top[1] === "not ok") {
				addCase(i, name, "not ok");
			} else {
				addCase(i, name, "ok");
			}
			continue;
		}
		const sub = /^\s+(ok|not ok) \d+ - (.+)$/.exec(line);
		if (sub) addCase(i, sub[2], sub[1]);
	}
	// A file that fails as a whole (import, syntax or bundling error) has no failing case of its own.
	for (const failing of filesFailing) if (!filesWithCases.has(failing)) fail.add(`${failing}::(file)`);
	return { fail, pass };
}

const current = kind === "lint" ? lintKeys(text) : parseTaps(text).fail;

if (listFiles) {
	for (const file of [...new Set([...current].map((key) => key.split("::")[0]))].sort()) console.log(file);
	process.exit(0);
}

const flaky = [];
if (retestPath) {
	const retest = parseTaps(readFileSync(resolve(retestPath), "utf8"));
	// Passing tests carry no `location:` in their YAML block, so a passing
	// case is matched by name; a name that fails anywhere in the retest run
	// still counts as failing. Whole-file keys need the exact file.
	const nameOf = (key) => key.slice(key.indexOf("::") + 2);
	const retestFailNames = new Set([...retest.fail].map(nameOf));
	const retestPassNames = new Set([...retest.pass].map(nameOf));
	for (const key of [...current].sort()) {
		const name = nameOf(key);
		const passedAgain = name === "(file)" ? retest.pass.has(key) : retestPassNames.has(name);
		if (passedAgain && !retestFailNames.has(name)) {
			current.delete(key);
			flaky.push(key);
		}
	}
}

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
const gone = [...baseline].filter((key) => !current.has(key) && !flaky.includes(key)).sort();
console.log(`ratchet (${kind}): ${current.size} now, ${baseline.size} in baseline, ${fresh.length} new, ${gone.length} fixed, ${flaky.length} flaky`);
for (const key of fresh) console.log(`  NEW      ${key}`);
for (const key of gone) console.log(`  FIXED    ${key}  (remove it from the baseline)`);
for (const key of flaky) console.log(`  FLAKY    ${key}  (failed, passed when its file ran again)`);
if (gone.length) console.log("ratchet: the baseline can shrink; run the gate with --update after reviewing the log");
if (fresh.length) {
	console.error(`ratchet: ${fresh.length} new ${kind} failure(s); not deploying`);
	process.exit(1);
}
