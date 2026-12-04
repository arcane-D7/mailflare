import { and, eq, inArray, isNotNull } from "drizzle-orm";
import { getDb } from "@/db";
import { messages, outboundJobs } from "@/db/schema";
import type { InboundQueueMessage } from "@/lib/email/inbound";
import type { OutboundQueueMessage } from "@/lib/email/send";

/**
 * Boot-time recovery for the Node runtime, where queue messages live in
 * memory and are lost on a restart. Both passes re-enqueue what a restart
 * dropped: inbound raws whose queue message is gone (the same objects the
 * raw-mail sweeper would later treat as unreferenced), and scheduled sends
 * whose queue message never fired. The inbound consumer dedupes by
 * `(mailboxId, rawR2Key)`, so a re-sent message cannot be stored twice, and
 * the outbound consumer re-checks the job row, so nothing is sent twice.
 */

const PREFIX = "inbound/";
const PAGE = 100;
const MAX_PAGES = 20;
/** D1 allows 100 bound parameters per statement. */
const LOOKUP_BATCH = 50;
/**
 * A raw younger than this may still have its queue message in flight, so
 * re-sending it could parse it twice in parallel. The nightly sweeper waits a
 * full day before deleting anything; recovery only needs the queue's own
 * delivery window (three retries, ten seconds apart) plus margin.
 */
const PROCESSING_WINDOW_MS = 10 * 60 * 1000;

/**
 * Re-sends inbound queue messages for raws under `inbound/` that no stored
 * message refers to, using the same listing and orphan predicate as
 * `sweepOrphanedRawMail` (a reference check against `messages.rawR2Key`), so
 * anything the sweeper keeps is never reprocessed. Raws still inside the
 * normal processing window are skipped. The envelope `from`/`to` recorded as
 * the object's custom metadata route the reprocessed message to the same
 * mailbox the consumer resolved originally; the raw key is unchanged.
 */
export async function recoverOrphanedInbound(env: CloudflareEnv, now = new Date()): Promise<number> {
	const db = getDb(env);
	const keys: string[] = [];
	let cursor: string | undefined;
	for (let page = 0; page < MAX_PAGES; page += 1) {
		const listing = await env.BUCKET.list({ prefix: PREFIX, cursor, limit: PAGE });
		keys.push(...listing.objects
			.filter((object) => now.getTime() - object.uploaded.getTime() >= PROCESSING_WINDOW_MS)
			.map((object) => object.key));
		if (!listing.truncated || !listing.cursor) break;
		cursor = listing.cursor;
	}
	let recovered = 0;
	for (let index = 0; index < keys.length; index += LOOKUP_BATCH) {
		const batch = keys.slice(index, index + LOOKUP_BATCH);
		const referenced = await db.select({ key: messages.rawR2Key }).from(messages).where(inArray(messages.rawR2Key, batch));
		const kept = new Set(referenced.map((row) => row.key));
		for (const key of batch.filter((candidate) => !kept.has(candidate))) {
			const object = await env.BUCKET.head(key);
			const from = object?.customMetadata?.from;
			const to = object?.customMetadata?.to;
			// Without the recorded envelope there is nothing to route the message with.
			if (!from || !to) continue;
			const payload: InboundQueueMessage = { from, to, rawR2Key: key };
			await env.INBOUND_QUEUE.send(payload);
			recovered += 1;
		}
	}
	if (recovered) console.log(`Recovered ${recovered} orphaned inbound message(s) at boot`);
	return recovered;
}

/**
 * Re-sends the outbound queue message of every job still queued with a send
 * time, with the same payload shape `enqueueOutboundJob` uses and a delay of
 * the remaining time until `scheduled_at`. Rows in any other state, and jobs
 * without a scheduled time, are left alone: their queue message either already
 * fired or was never meant to exist.
 */
export async function recoverScheduledSends(env: CloudflareEnv, now = new Date()): Promise<number> {
	const db = getDb(env);
	const jobs = await db
		.select({ id: outboundJobs.id, messageId: outboundJobs.messageId, scheduledAt: outboundJobs.scheduledAt })
		.from(outboundJobs)
		.where(and(eq(outboundJobs.status, "queued"), isNotNull(outboundJobs.scheduledAt)));
	let recovered = 0;
	for (const job of jobs) {
		const scheduledAt = job.scheduledAt;
		// A job whose message row is gone has nothing to deliver; it stays queued for inspection.
		if (!scheduledAt || !job.messageId) continue;
		const payload: OutboundQueueMessage = {
			kind: "email.scheduled",
			jobId: job.id,
			messageId: job.messageId,
			scheduledAt: scheduledAt.toISOString(),
		};
		await env.OUTBOUND_QUEUE.send(payload, { delaySeconds: Math.max(0, Math.ceil((scheduledAt.getTime() - now.getTime()) / 1000)) });
		recovered += 1;
	}
	if (recovered) console.log(`Recovered ${recovered} scheduled send(s) at boot`);
	return recovered;
}
