import assert from "node:assert/strict";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import test, { after } from "node:test";
import { fileURLToPath, pathToFileURL } from "node:url";
import { build } from "esbuild";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const outDir = mkdtempSync(join(tmpdir(), "mailflare-cleanup-domain-"));
after(() => rmSync(outDir, { recursive: true, force: true }));

// The Cloudflare API is stubbed; the listed rules and the deleted ids are recorded on globalThis.
const mocks = {
	"@/lib/cloudflare-api": `export async function listEmailRoutingRules(){return globalThis.__rules}
		export async function deleteEmailRoutingRule(env, zoneId, ruleId){ (globalThis.__deleted ??= []).push(ruleId); }`,
};
const names = Object.keys(mocks).map((name) => name.replace(/[/.-]/g, "\\$&")).join("|");
await build({
	entryPoints: [join(root, "src/lib/domains/cloudflare-cleanup.ts")],
	outfile: join(outDir, "cleanup.mjs"),
	bundle: true, platform: "node", format: "esm", target: "node22", logLevel: "silent",
	alias: { "@": join(root, "src") },
	plugins: [{
		name: "mock-deps",
		setup(builder) {
			builder.onResolve({ filter: new RegExp(`^(${names})$`) }, (args) => ({ path: args.path, namespace: "mock" }));
			builder.onLoad({ filter: /.*/, namespace: "mock" }, (args) => ({ contents: mocks[args.path], loader: "js" }));
		},
	}],
});
const { deleteEmailRoutingRulesForDomain } = await import(pathToFileURL(join(outDir, "cleanup.mjs")).href);

// `to` is the literal matcher value; null gives a rule without a literal matcher (for example a catch-all).
const rule = (id, to, actions) => ({ id, matchers: to ? [{ type: "literal", field: "to", value: to }] : [{ type: "all" }], actions });
const worker = (value) => [{ type: "worker", value }];

test("only the app's own worker rules on the domain are deleted; foreign, forward, drop and other-domain rules survive", async () => {
	globalThis.__rules = [
		rule("own", "user@example.com", worker(["mailflare"])),
		rule("subaddress", "tag@example.com", worker(["mailflare"])),
		rule("foreign", "user@example.com", worker(["other-worker"])),
		rule("forward", "user@example.com", [{ type: "forward", value: ["dest@elsewhere.com"] }]),
		rule("drop", "user@example.com", [{ type: "drop" }]),
		rule("other-domain", "user@other.net", worker(["mailflare"])),
		rule("catch-all", null, worker(["mailflare"])),
	];
	globalThis.__deleted = [];
	await deleteEmailRoutingRulesForDomain({}, "zone1", "example.com");
	assert.deepEqual(globalThis.__deleted.sort(), ["own", "subaddress"]);
});

test("the worker name comes from CF_EMAIL_WORKER_NAME", async () => {
	globalThis.__rules = [
		rule("ours", "user@example.com", worker(["custom-mail"])),
		rule("default", "user@example.com", worker(["mailflare"])),
	];
	globalThis.__deleted = [];
	await deleteEmailRoutingRulesForDomain({ CF_EMAIL_WORKER_NAME: "custom-mail" }, "zone1", "example.com");
	assert.deepEqual(globalThis.__deleted, ["ours"]);
});

test("a manual zone is skipped without listing or deleting anything", async () => {
	globalThis.__rules = [rule("own", "user@example.com", worker(["mailflare"]))];
	globalThis.__deleted = [];
	await deleteEmailRoutingRulesForDomain({}, "manual", "example.com");
	assert.deepEqual(globalThis.__deleted, []);
});
