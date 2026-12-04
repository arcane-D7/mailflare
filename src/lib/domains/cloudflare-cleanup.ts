import {
	deleteEmailRoutingRule,
	listEmailRoutingRules,
} from "@/lib/cloudflare-api";
import { getEmailWorkerName } from "@/lib/cloudflare-api-utils";

function routesToDomain(ruleValue: string | undefined, hostname: string): boolean {
	if (!ruleValue) return false;

	const normalized = ruleValue.toLowerCase();
	return normalized === hostname || normalized.endsWith(`@${hostname}`);
}

/** Only rules our own worker receives through are ours to remove; forward, drop and foreign-worker rules stay. */
function sendsToOurWorker(ruleActions: { type: string; value?: string[] }[] | undefined, workerName: string): boolean {
	return ruleActions?.some((action) => action.type === "worker" && Array.isArray(action.value) && action.value.includes(workerName)) === true;
}

export async function deleteEmailRoutingRulesForDomain(
	env: CloudflareEnv,
	zoneId: string,
	hostname: string,
): Promise<void> {
	if (zoneId === "manual") return;
	const normalizedHostname = hostname.toLowerCase();
	const workerName = getEmailWorkerName(env);
	const rules = await listEmailRoutingRules(env, zoneId);
	const linkedRules = rules.filter(
		(rule) =>
			rule.matchers?.some(
				(matcher) =>
					matcher.type === "literal" &&
					matcher.field === "to" &&
					routesToDomain(matcher.value, normalizedHostname),
			) === true && sendsToOurWorker(rule.actions, workerName),
	);

	await Promise.all(
		linkedRules.map(async (rule) => {
			const ruleId = rule.id ?? rule.tag;
			if (!ruleId) return;

			await deleteEmailRoutingRule(env, zoneId, ruleId);
		}),
	);
}
