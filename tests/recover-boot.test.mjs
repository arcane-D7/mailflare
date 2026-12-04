import assert from "node:assert/strict";
import test from "node:test";
import { loadApp } from "./helpers/real-db.mjs";

const { app, newDatabase } = await loadApp("recover-boot", `
	export { recoverOrphanedInbound, recoverScheduledSends } from "./server/runtime/recover.ts";
`);

const SEED = `
	INSERT INTO users (id, email, password_hash, name, role, created_at) VALUES
		('user', 'owner@example.com', 'hash', 'Owner', 'admin', 1);
	INSERT INTO domains (id, user_id, hostname, zone_id, status, created_at) VALUES ('domain', 'user', 'example.com', 'zone', 'active', 1);
	INSERT INTO mailboxes (id, user_id, domain_id, local_part, type, created_at) VALUES ('mb', 'user', 'domain', 'owner', 'personal', 1);
`;

function bucket(objects) {
	const store = new Map(objects);
	return {
		store,
		async list({ prefix, cursor, limit = 100 }) {
			const keys = [...store.keys()].filter((key) => key.startsWith(prefix) && (!cursor || key > cursor)).sort();
			const page = keys.slice(0, limit);
			return { objects: page.map((key) => ({ key, uploaded: store.get(key).uploaded })), truncated: keys.length > page.length, cursor: page.at(-1) };
		},
		async head(key) {
			const object = store.get(key);
			return object ? { key, uploaded: object.uploaded, customMetadata: object.metadata ?? {} } : null;
		},
		async delete(keys) { for (const key of [].concat(keys)) store.delete(key); },
	};
}

function queue() {
	const sent = [];
	return { sent, async send(body, options) { sent.push({ body, options }); } };
}

test("boot reprocesses orphaned inbound raws and skips referenced, fresh and metadata-less ones", async (t) => {
	const { env } = await newDatabase(t, `${SEED}
		INSERT INTO messages (id, user_id, mailbox_id, direction, from_addr, to_addr, subject, snippet, status, raw_r2_key, created_at)
			VALUES ('msg', 'user', 'mb', 'inbound', 'a@b.test', 'owner@example.com', 'S', 's', 'received', 'inbound/referenced.eml', 1);
	`);
	const now = new Date("2026-12-04T12:00:00Z");
	const tenMinutes = 10 * 60 * 1000;
	const files = bucket([
		["inbound/referenced.eml", { uploaded: new Date(now.getTime() - 24 * 60 * 60 * 1000), metadata: { from: "a@b.test", to: "owner@example.com" } }],
		["inbound/orphan.eml", { uploaded: new Date(now.getTime() - 2 * tenMinutes), metadata: { from: "a@b.test", to: "owner@example.com" } }],
		["inbound/fresh.eml", { uploaded: new Date(now.getTime() - tenMinutes / 2), metadata: { from: "a@b.test", to: "owner@example.com" } }],
		["inbound/nometa.eml", { uploaded: new Date(now.getTime() - 2 * tenMinutes) }],
	]);
	const inbound = queue();
	const outbound = queue();
	const count = await app.recoverOrphanedInbound({ ...env, BUCKET: files, INBOUND_QUEUE: inbound, OUTBOUND_QUEUE: outbound }, now);
	assert.equal(count, 1);
	assert.deepEqual(inbound.sent, [{ body: { from: "a@b.test", to: "owner@example.com", rawR2Key: "inbound/orphan.eml" }, options: undefined }]);
	assert.deepEqual(outbound.sent, []);
});

test("boot recovery is a no-op on an empty bucket and empty job table", async (t) => {
	const { env } = await newDatabase(t, SEED);
	const files = bucket([]);
	const queues = [queue(), queue()];
	assert.equal(await app.recoverOrphanedInbound({ ...env, BUCKET: files, INBOUND_QUEUE: queues[0], OUTBOUND_QUEUE: queues[1] }), 0);
	assert.deepEqual(queues[0].sent, []);
});

test("boot re-enqueues only queued scheduled sends, with the delay to their send time", async (t) => {
	const { env, sqlite } = await newDatabase(t, SEED);
	const now = new Date("2026-12-04T12:00:00Z");
	for (let index = 1; index <= 6; index += 1) {
		sqlite.prepare(`INSERT INTO messages (id, user_id, mailbox_id, direction, from_addr, to_addr, subject, snippet, status, raw_r2_key, created_at) VALUES (?, 'user', 'mb', 'outbound', 'owner@example.com', 'x@y.test', 'S', 's', 'queued', ?, ?)`)
			.run(`m${index}`, `inbound/m${index}.eml`, index);
	}
	const jobs = sqlite.prepare(`
		INSERT INTO outbound_jobs (id, user_id, message_id, status, payload, created_at, updated_at, scheduled_at)
		VALUES (?, 'user', ?, ?, '{}', 1, 1, ?)
	`);
	// `outbound_jobs.scheduled_at` is a drizzle sqlite timestamp: seconds.
	const seconds = Math.floor(now.getTime() / 1000);
	jobs.run("job-past", "m1", "queued", seconds - 60);
	jobs.run("job-future", "m2", "queued", seconds + 5 * 60);
	jobs.run("job-sent", "m3", "sent", seconds - 60);
	jobs.run("job-failed", "m4", "failed", seconds - 60);
	jobs.run("job-sending", "m5", "sending", seconds - 60);
	jobs.run("job-unscheduled", "m6", "queued", null);
	const files = bucket([]);
	const inbound = queue();
	const outbound = queue();
	const count = await app.recoverScheduledSends({ ...env, BUCKET: files, INBOUND_QUEUE: inbound, OUTBOUND_QUEUE: outbound }, now);
	assert.equal(count, 2);
	assert.deepEqual(outbound.sent, [
		{ body: { kind: "email.scheduled", jobId: "job-past", messageId: "m1", scheduledAt: new Date(now.getTime() - 60_000).toISOString() }, options: { delaySeconds: 0 } },
		{ body: { kind: "email.scheduled", jobId: "job-future", messageId: "m2", scheduledAt: new Date(now.getTime() + 5 * 60_000).toISOString() }, options: { delaySeconds: 300 } },
	]);
	assert.deepEqual(inbound.sent, []);
});

test("scheduled send recovery is a no-op with no queued jobs", async (t) => {
	const { env } = await newDatabase(t, SEED);
	const files = bucket([]);
	const queues = [queue(), queue()];
	assert.equal(await app.recoverScheduledSends({ ...env, BUCKET: files, INBOUND_QUEUE: queues[0], OUTBOUND_QUEUE: queues[1] }), 0);
	assert.deepEqual(queues[1].sent, []);
});
