import { matches, plural, refuse, short } from './util.mjs';

const FAMILIES = [
  ['anthropic', /anthropic|claude|opus|sonnet|haiku|fable/i],
  ['openai', /openai|gpt|codex|astra|(?<![a-z0-9])o\d/i],
  ['google', /google|gemini|gemma/i],
  ['xai', /grok|(?<![a-z0-9])xai/i],
  ['meta', /llama/i],
  ['mistral', /mistral/i],
  ['deepseek', /deepseek/i],
  ['alibaba', /alibaba|qwen/i],
  ['moonshot', /moonshot|kimi/i],
  ['zhipu', /zhipu|(?<![a-z0-9])glm/i],
];
const COMPANIES = ['anthropic', 'openai', 'google', 'xai', 'meta', 'mistral', 'deepseek', 'alibaba', 'moonshot', 'zhipu', 'human'];

/** The company behind `company:model`. A router such as `fireworks/auto` names no company, so it is refused. */
export function identity(text) {
  const [name, ...rest] = String(text ?? '').split(':');
  const model = rest.join(':').trim();
  if (name.trim().toLowerCase() === 'human' && model) return { company: 'human', model, text: `human:${model}` };
  const family = FAMILIES.filter(([, pattern]) => pattern.test(model)).map(([company]) => company);
  const claimed = name.trim().toLowerCase();
  if (!model || family.length > 1) return refuse(`Write a model as company:model, for example google:gemini-neon. Got ${JSON.stringify(text ?? '')}.`);
  if (/(?<![a-z0-9])auto(?![a-z0-9])/i.test(model)) return refuse(`${text} does not name the model that did the work, so its company is unknown. Look up the executed model.`);
  const company = family[0] ?? claimed;
  if (!COMPANIES.includes(company)) return refuse(`The company behind ${text} is unknown.`);
  if (family[0] && COMPANIES.includes(claimed) && claimed !== family[0]) return refuse(`${text} names ${claimed}, but that model is from ${family[0]}.`);
  return { company, model, text: `${company}:${model}` };
}

const one = (value, name, allowed) => (allowed.includes(value) ? value : refuse(`The verdict needs ${name}: ${allowed.join(' or ')}.`));
const text = (value, name) => (typeof value === 'string' && value.trim() ? value.trim() : refuse(`The verdict needs text in ${name}.`));
const list = (value, name) => (Array.isArray(value) ? value : refuse(`The verdict needs a list in ${name}.`));

/**
 * Reads the one structured block of a reply. Prose such as "looks good" never counts.
 * `isOptional` says if a saved finding is optional. An unknown one counts as blocking.
 */
export function parseVerdict(reply, isOptional = () => false) {
  const blocks = [...reply.matchAll(/^(`{3,}|~{3,})lookout-verdict[ \t]*\r?\n([\s\S]*?)^\1[ \t]*$/gm)].map((match) => match[2]);
  const source = blocks.length ? blocks : reply.trim().startsWith('{') ? [reply] : [];
  if (source.length === 0) refuse('The reply has no lookout-verdict block. Ask the same reviewer to return it. Do not read a verdict from the text.');
  if (source.length > 1) refuse('The reply has more than one lookout-verdict block, so its verdict is unclear. Ask for one.');
  let value;
  try {
    value = JSON.parse(source[0]);
  } catch {
    refuse('The lookout-verdict block is not valid JSON.');
  }
  const ids = new Set();
  const findings = list(value.findings, 'findings').map((item) => {
    const id = text(item?.id, 'findings.id');
    if (!/^[\w-]{1,32}$/.test(id) || ids.has(id)) refuse('Each finding needs its own short id.');
    ids.add(id);
    return {
      id,
      severity: one(item.severity, `severity of ${id}`, ['blocking', 'optional']),
      topic: text(item.topic, `topic of ${id}`).toLowerCase(),
      title: text(item.title, `title of ${id}`),
      where: text(item.where, `where of ${id}`),
      evidence: text(item.evidence, `evidence of ${id}`),
    };
  });
  const resolved = list(value.resolved, 'resolved').map((item) => ({
    id: text(item?.id, 'resolved.id'),
    status: one(item.status, `status of ${item.id}`, ['fixed', 'withdrawn', 'open']),
    evidence: text(item.evidence, `evidence of ${item.id}`),
  }));
  const twice = resolved.find((item, index) => resolved.findIndex((other) => other.id === item.id) !== index);
  if (twice) refuse(`The verdict answers ${twice.id} more than once, so its state is unclear.`);
  const verdict = one(value.verdict, 'verdict', ['approve', 'changes']);
  const blocking = findings.some((item) => item.severity === 'blocking') || resolved.some((item) => item.status === 'open' && !isOptional(item.id));
  if (verdict === 'approve' && findings.some((item) => item.severity === 'blocking')) refuse('The verdict approves and also has a blocking finding.');
  if (verdict === 'approve' && blocking) refuse('The verdict approves and also leaves a finding open.');
  const needsFull = value.needsFull === undefined || value.needsFull === null ? null : text(value.needsFull, 'needsFull');
  if (verdict === 'approve' && needsFull) refuse('The verdict approves and also asks for a full review.');
  if (verdict === 'changes' && !blocking && !needsFull) refuse('The verdict asks for changes, but it has no blocking finding.');
  return {
    handoff: text(value.handoff, 'handoff'), base: text(value.base, 'base'), head: text(value.head, 'head'), patchSha256: text(value.patchSha256, 'patchSha256'),
    deltaSha256: value.deltaSha256 ?? null, scope: one(value.scope, 'scope', ['full', 'delta', 'partial']), complete: value.complete === true, verdict, needsFull, findings, resolved,
    callers: list(value.callers ?? [], 'callers').map((item) => text(item, 'callers')),
    evidence: list(value.evidence, 'evidence').map((item) => text(item, 'evidence')),
    pending: list(value.pending, 'pending').map((item) => text(item, 'pending')),
  };
}

/** Folds the saved events of one task. */
export function ledgerOf(events) {
  const handoffs = new Map();
  const findings = new Map();
  for (const event of events) {
    if (event.kind === 'handoff') handoffs.set(event.id, { ...event, review: null });
    if (event.kind !== 'verdict') continue;
    const handoff = handoffs.get(event.handoff);
    if (!handoff || handoff.review) continue;
    handoff.review = event;
    // A partial review cannot approve or close anything, but a problem that it found still needs an answer.
    for (const item of event.verdict?.findings ?? []) {
      const id = `${event.handoff}.${item.id}`;
      findings.set(id, { ...item, id, from: event.handoff, head: handoff.head, status: 'open' });
    }
    if (event.status !== 'complete') continue;
    for (const item of event.verdict.resolved) {
      const finding = findings.get(item.id);
      if (finding) Object.assign(finding, { status: item.status, resolution: item.evidence, resolvedBy: event.handoff });
    }
  }
  const all = [...findings.values()];
  return {
    handoffs: [...handoffs.values()],
    open: all.filter((item) => item.severity === 'blocking' && item.status === 'open'),
    optional: all.filter((item) => item.severity === 'optional' && item.status === 'open'),
    findings: all,
    faults: events.filter((event) => event.kind === 'faults'),
  };
}
export const contributorsOf = (handoffs) => [...new Set(handoffs.flatMap((item) => item.contributors))].sort();
const companies = (contributors) => new Set(contributors.map((item) => item.split(':')[0]));
export const isIndependent = (reviewer, contributors) => !companies(contributors).has(reviewer.split(':')[0]);

const doubt = (item, base, facts, first) => {
  if (!item.review) return 'it has no result';
  if (item.review.status !== 'complete') return `it was ${item.review.status}`;
  if (item.base !== base) return 'it used another base';
  const fact = facts(item);
  if (first && !fact.reachable) return 'its revision is not in the history of this candidate';
  if (!fact.patchOk) return 'its diff no longer gives the saved hash';
  if (!fact.independent) return 'its reviewer shares a company with a contributor';
  return null;
};
/**
 * Follows a review back to the full review that it builds on. A review of a change counts only
 * with every link behind it, so one doubt breaks the chain. `facts` adds what Git says about a link:
 * { reachable, inHistory, distance, patchOk, independent }. The same content in another history is reachable.
 */
export function chainOf(handoffs, last, base, facts) {
  const links = [];
  for (let at = last; ; ) {
    const broken = (why) => ({ links, broken: at === last ? why : `it builds on ${at.id}, but ${why}` });
    const why = doubt(at, base, facts, at === last);
    if (why) return broken(why);
    links.push(at);
    if (at.review.verdict.scope === 'full') return { links, broken: null };
    const prior = handoffs.find((item) => item.id === at.prior?.id && item.number < at.number);
    if (!prior || prior.head !== at.prior.head || prior.patchSha256 !== at.prior.patchSha256) return broken('the review behind it is missing or different');
    at = prior;
  }
}
/** The nearest review that a repair can build on, with its chain back to a full review. */
export function choosePrior(handoffs, base, facts) {
  const skipped = [];
  const usable = [];
  for (const item of handoffs) {
    const chain = chainOf(handoffs, item, base, facts);
    const { links } = chain;
    const broken = chain.broken ?? (facts(item).inHistory === false ? 'its revision is not in the history of this candidate' : null);
    if (broken) skipped.push({ id: item.id, head: item.head, why: broken });
    else usable.push({ item, links, distance: facts(item).distance });
  }
  usable.sort((a, b) => a.distance - b.distance || b.item.number - a.item.number);
  return { prior: usable[0]?.item ?? null, links: usable[0]?.links ?? [], skipped };
}

const RISKS = [
  ['permissions', /auth|permission|access|\brole|session|secret|token|credential|denied|forbidden|\b40[13]\b/i],
  ['timing', /cron|schedul|timer|time-?out|interval|deadline|expir|debounce|throttle|delay|clock|trigger|Date\.now/i],
  ['recovery', /retry|retries|recover|rollback|resume|restart|lease|\block|claim|transaction|idempot|fail(ed|ure)|fallback|persist|migrat/i],
];
/** Names the sensitive subjects that a path or its changed lines touch. */
export const risksOf = (path, lines = '') => RISKS.filter(([, pattern]) => pattern.test(path) || pattern.test(lines)).map(([name]) => name);

const WIDE = 12;
/** Files outside the change that use it. The reviewer of a change reads each of them. */
export const callersOf = (delta) => {
  const changed = new Set(delta.map((change) => change.path));
  return [...new Set(delta.flatMap((change) => change.references.map((item) => item.path)))].filter((path) => !changed.has(path)).sort();
};
/**
 * Decides what the next verdict must cover. `delta` means the change since the earlier review, the open
 * findings and the callers. It needs positive evidence for every changed path. Any doubt gives `full`.
 * `coverage` names, for each check, the changed `paths` that are in its known inputs.
 */
export function decideScope({ prior, skipped = [], delta, areas, coverage, open = 0, asked = [] }) {
  if (!prior) {
    const why = skipped.length ? `No earlier review can be used: ${skipped.map((item) => `${item.id}, ${item.why}`).join('; ')}.` : 'This is the first review.';
    return { scope: 'full', reasons: [why], evidence: [] };
  }
  const reasons = asked.map(({ id, why }) => `The reviewer of ${id} asked for a full review: ${why}.`);
  if (!delta.length && !open) reasons.push('Nothing changed since the earlier review, and no finding is open.');
  for (const change of delta) {
    const area = areas.find((item) => item.id === change.area);
    if (change.unusual) reasons.push(`${change.path}: ${change.unusual}.`);
    if (change.shared) reasons.push(`${change.path} is shared (${change.shared}).`);
    if (!area) reasons.push(`${change.path} is in no area with impact evidence.`);
    const strangers = change.references.filter((item) => !item.expected);
    if (strangers.length) reasons.push(`${change.path} is used outside its area, for example in ${strangers[0].path}:${strangers[0].line}.`);
    if (change.unsearchable) reasons.push(`The callers of ${change.path} are unclear: ${change.unsearchable}.`);
    if (change.unproven) reasons.push(`${change.path} has no confirmed impact evidence: ${change.unproven}.`);
    // A check that depends on every file, because its inputs are unclear, can pass without reading this one.
    if (!coverage.some((check) => !check.whole && check.paths.includes(change.path))) reasons.push(`No check is known to read ${change.path}.`);
    // A check cannot change how the product behaves, so only its coverage matters.
    if (area?.kind === 'checks') continue;
    if (change.risks.length) reasons.push(`${change.path} touches ${change.risks.join(', ')}.`);
    const sensitive = change.references.find((item) => item.risks?.length);
    if (sensitive) reasons.push(`${change.path} is used in ${sensitive.path}, which touches ${sensitive.risks.join(', ')}.`);
  }
  const callers = callersOf(delta);
  if (callers.length > WIDE) reasons.push(`The change is used in ${callers.length} other files, so it is shared.`);
  const evidence = delta.length ? [] : ['The content is the same as in the earlier review. Only its findings are open.'];
  for (const area of areas.filter((item) => delta.some((change) => change.area === item.id))) {
    if (area.proof) evidence.push(`${area.id}: ${area.proof}`);
    else reasons.push(`Area ${area.id} has no confirmed impact evidence: ${area.missing}.`);
  }
  for (const check of coverage.filter((item) => item.paths.length)) {
    if (!check.ok) reasons.push(`Check ${check.id} has not passed: ${check.why}.`);
    else if (check.notRun) reasons.push(`Check ${check.id} did not try ${plural(check.notRun, 'fault')} that an earlier run caught.`);
    else if (!check.whole) evidence.push(`Check ${check.id} reads ${check.paths.length === 1 ? check.paths[0] : plural(check.paths.length, 'changed file')} and passed on this content${check.caught ? `, ${plural(check.caught, 'fault')} caught, none lost` : ''}.`);
  }
  return { scope: reasons.length ? 'full' : 'delta', reasons, evidence };
}

/** Topics that keep bringing new blocking findings. Real cases and live tasks use the same rule. */
export function recurringTopics(reviews) {
  const topics = new Map();
  reviews.forEach((review, index) => {
    for (const item of review.findings.filter((finding) => finding.severity === 'blocking')) {
      const entry = topics.get(item.topic) ?? { topic: item.topic, reviews: new Set(), findings: 0, at: [] };
      if (!entry.reviews.has(index)) entry.at.push(review.at);
      entry.reviews.add(index);
      entry.findings += 1;
      topics.set(item.topic, entry);
    }
  });
  return [...topics.values()]
    .map(({ reviews: seen, ...entry }) => ({ ...entry, reviews: seen.size, of: reviews.length }))
    .filter((entry) => entry.reviews >= 3)
    .sort((a, b) => b.reviews - a.reviews || b.findings - a.findings || (a.topic < b.topic ? -1 : 1));
}

/** The reviews of exactly this content. A new commit with the same diff on the same base keeps them. */
export const reviewsOf = (ledger, candidate) => ledger.handoffs.filter((item) => item.base === candidate.base && item.patchSha256 === candidate.patchSha256);

/** Everything that still blocks a candidate. An empty list is the only ready state. */
export function readinessOf({ candidate, ledger, chain, focused, finals, uncleanWhy }) {
  const blockers = [];
  if (uncleanWhy) blockers.push(uncleanWhy);
  const mine = reviewsOf(ledger, candidate);
  const last = mine.at(-1);
  const waiting = mine.filter((item) => !item.review);
  const counts = last?.review?.status === 'complete' && last.review.verdict.verdict === 'approve' && chain?.broken === null;
  // A later review of other content can leave a finding open. Going back to approved content does not close it.
  const approved = counts && !ledger.open.length;
  if (!last) blockers.push(`No review of ${short(candidate.head)} was requested.`);
  else if (!last.review) blockers.push(`Review ${last.id} has no result yet.`);
  else if (last.review.status !== 'complete') blockers.push(`Review ${last.id} was ${last.review.status}: ${last.review.reason}.`);
  else if (last.review.verdict.verdict !== 'approve') blockers.push(`Review ${last.id} asks for changes.`);
  else if (!counts) blockers.push(`Review ${last.id} does not count: ${chain?.broken ?? 'its chain was not checked'}.`);
  for (const item of waiting.filter((handoff) => handoff !== last)) blockers.push(`Review ${item.id} of the same revision has no result yet.`);
  for (const item of ledger.open) blockers.push(`Finding ${item.id} is open: ${item.title}`);
  for (const item of focused.filter((check) => !check.ok)) blockers.push(`Focused check ${item.id}: ${item.state}${item.why ? `, ${item.why}` : ''}.`);
  const beforeFinals = blockers.length;
  for (const item of finals.filter((check) => !check.ok)) blockers.push(`Final check ${item.id}: ${item.state}${item.why ? `, ${item.why}` : ''}.`);
  return {
    reviewable: !uncleanWhy && focused.every((check) => check.ok),
    approved,
    finalsAllowed: beforeFinals === 0,
    ready: blockers.length === 0,
    blockers,
  };
}
export const areaOf = (areas, path) => areas.find((area) => matches(path, area.paths)) ?? null;
