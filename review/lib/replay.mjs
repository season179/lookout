import { compareFaults, knownFaults } from './jobs.mjs';
import { callersOf, choosePrior, contributorsOf, decideScope, isIndependent, recurringTopics } from './review.mjs';
import { plural, refuse } from './util.mjs';

const minutes = (seconds) => Math.round(seconds / 6) / 10;
/** Joins overlapping intervals, so parallel work counts once. */
export function union(intervals) {
  const joined = [];
  for (const [from, to] of intervals.map((item) => [...item]).sort((a, b) => a[0] - b[0] || a[1] - b[1])) {
    const last = joined.at(-1);
    if (last && from <= last[1]) last[1] = Math.max(last[1], to);
    else joined.push([from, to]);
  }
  return joined;
}
const length = (intervals) => intervals.reduce((total, [from, to]) => total + to - from, 0);

function check(source) {
  if (source.schema !== 1 || !Array.isArray(source.events) || !Array.isArray(source.revisions)) refuse('A case needs "schema": 1, "revisions" and "events".');
  const revisions = new Map(source.revisions.map((item) => [item.id, item]));
  const ids = new Set();
  for (const event of source.events) {
    if (!event.at || ids.has(event.at)) refuse(`Each event needs its own position "at". Got ${event.at}.`);
    ids.add(event.at);
    if (!['author', 'review', 'check', 'other'].includes(event.kind)) refuse(`Event ${event.at} has an unknown kind.`);
    if (event.from !== null && !(Number.isFinite(event.from) && Number.isFinite(event.to) && event.to >= event.from)) refuse(`Event ${event.at} has unclear times.`);
    if (event.kind === 'review' && event.outcome !== 'cancelled' && !['full', 'delta'].includes(event.scope)) refuse(`Review ${event.at} does not say what it covered.`);
    for (const name of [event.revision, event.delivers]) if (name && name !== source.base && !revisions.has(name)) refuse(`Event ${event.at} names the unknown revision ${name}.`);
  }
  for (const { id } of source.revisions) {
    const seen = new Set();
    for (let at = id; at !== source.base; at = revisions.get(at).parent) {
      if (!revisions.has(at)) refuse(`The history of revision ${id} names the unknown revision ${at}.`);
      if (seen.has(at)) refuse(`The history of revision ${id} goes in a circle at ${at}.`);
      seen.add(at);
    }
  }
  return revisions;
}

/** Measures a saved case and shows what the live rules decide at each review. */
export function replay(source) {
  const revisions = check(source);
  const timed = source.events.filter((event) => event.from !== null).sort((a, b) => a.from - b.from || a.to - b.to);
  const of = (test) => timed.filter(test).map((event) => [event.from, event.to]);
  const start = timed[0].from;
  const end = Math.max(...timed.map((event) => event.to));
  const measure = (test) => ({ minutes: minutes(length(union(of(test)))), summed: minutes(length(of(test))) });
  const delivered = new Map(timed.filter((event) => event.delivers).map((event) => [event.delivers, event.to]));
  const chain = (id) => {
    const path = [];
    for (let at = id; at && at !== source.base; at = revisions.get(at).parent) path.push(at);
    return path;
  };

  const runs = source.events.flatMap((event) => (event.runs ?? []).map((run) => ({ ...run, revision: run.revision ?? event.revision ?? event.delivers, at: event.at, by: event.by, started: event.from, done: event.from === null ? null : event.to, doneBy: event.endedBefore ?? event.to })))
    .sort((a, b) => a.doneBy - b.doneBy);
  const reviews = timed.filter((event) => event.kind === 'review');
  const asHandoff = (event, number) => ({
    id: event.at, number, base: source.base, head: event.revision, contributors: source.contributors,
    review: event.outcome === 'cancelled' ? { status: 'cancelled' } : { status: 'complete', executed: event.reviewer, verdict: { verdict: event.outcome, scope: event.scope, findings: event.findings ?? [] } },
  });
  /** What the live rules decide for the review `event` with the evidence that existed at `now`. */
  const decide = (event, now) => {
    const earlier = reviews.filter((item) => item !== event && item.to <= now).map(asHandoff);
    const path = chain(event.revision);
    const { prior, skipped } = choosePrior(earlier, source.base, (item) => ({
      reachable: path.includes(item.head), distance: path.indexOf(item.head), patchOk: true,
      independent: isIndependent(item.review.executed, contributorsOf(earlier)),
    }));
    const delta = prior ? path.slice(0, path.indexOf(prior.head)).reverse().flatMap((id) => revisions.get(id).delta) : [];
    const merged = [...new Map(delta.map((item) => [item.path, { ...item, risks: [...new Set(delta.filter((other) => other.path === item.path).flatMap((other) => other.risks))] }])).values()];
    const coverage = source.areas.flatMap((area) => area.checks.map((id) => {
      const done = runs.filter((run) => run.check === id && run.doneBy <= now);
      const mine = done.filter((run) => run.revision === event.revision).at(-1);
      if (!mine) return { id, area: area.id, ok: false, why: 'no result is recorded for that time' };
      const before = knownFaults(done.filter((run) => run !== mine && run.faults).map((run) => ({ cases: run.faults })));
      const { lost, gaps, notRun } = compareFaults(before, mine.faults ?? {}, { full: !mine.targeted });
      const why = lost.length ? `lost coverage of ${lost.join(', ')}` : gaps.length ? `not caught: ${gaps.join(', ')}` : mine.result !== 'passed' ? mine.result : null;
      return { id, area: area.id, ok: !why, why, caught: Object.values(mine.faults ?? {}).filter((outcome) => outcome === 'killed').length, notRun };
    }));
    const open = prior ? (prior.review.verdict.findings ?? []).filter((item) => item.severity === 'blocking').length : 0;
    return { ...decideScope({ prior, skipped, delta: merged, areas: source.areas, coverage, open }), prior: prior?.id ?? null, skipped, files: merged.map((item) => item.path), callers: callersOf(merged) };
  };
  const decisions = reviews.map((event) => {
    // A reviewer can get a newer revision while it works. The decision belongs to the time of that revision.
    const now = Math.max(event.from, delivered.get(event.revision) ?? 0);
    const decision = decide(event, now);
    // Evidence that came during the review could have made a smaller scope enough.
    const later = decision.scope === 'delta' ? null : runs.find((run) => run.revision === event.revision && run.doneBy > now && run.doneBy < event.to && decide(event, run.doneBy).scope === 'delta');
    return { at: event.at, revision: event.revision, outcome: event.outcome, recordedScope: event.scope ?? null, steered: now > event.from, ...decision, deltaAfter: later ? { at: later.at, minutes: minutes(later.doneBy - now) } : null };
  });

  const repeats = [];
  for (const [index, run] of runs.entries()) {
    const first = runs.slice(0, index).findLast((other) => other.check === run.check && other.revision === run.revision);
    if (!first) continue;
    const needed = first.result !== 'passed' ? `the other run ${first.result === 'crashed' ? 'crashed' : `was ${first.result}`}` : first.partial ? `the other run covered only a part: ${first.partial}` : run.reason;
    repeats.push({ check: run.check, revision: run.revision, at: [first.at, run.at], needed: needed ?? null, orderKnown: first.done !== null && run.done !== null });
  }
  const candidates = repeats.filter((item) => !item.needed);
  const topics = recurringTopics(reviews.filter((event) => event.outcome !== 'cancelled').map((event) => ({ at: event.at, findings: event.findings ?? [] })));
  const early = reviews.filter((event) => event.outcome === 'cancelled').flatMap((event) => {
    const found = runs.find((run) => run.revision === event.revision && run.at !== event.at && !(run.done <= event.from && run.done !== null) && Object.values(run.faults ?? {}).some((outcome) => !['killed', 'uncovered'].includes(outcome)));
    return found ? [{ at: event.at, revision: event.revision, minutes: minutes(event.to - event.from), check: found.check, foundAt: found.at, startKnown: found.done !== null }] : [];
  });

  const ready = [...revisions.keys()].flatMap((id) => {
    const approval = reviews.find((event) => event.revision === id && event.outcome === 'approve');
    // A run of some faults or some tests never stands for the complete check.
    const finals = source.finals.map((name) => runs.find((run) => run.check === name && run.revision === id && run.result === 'passed' && !run.targeted && !run.partial));
    return approval && finals.every((run) => run?.done != null) ? [{ revision: id, minutes: minutes(Math.max(approval.to, ...finals.map((run) => run.done)) - start) }] : [];
  });
  const preview = Math.min(...delivered.values());
  const busy = union(of(() => true));
  const last = [...delivered.entries()].sort((a, b) => a[1] - b[1]).at(-1)?.[0];
  return {
    name: source.name, clock: source.clock, selection: source.selection,
    time: {
      recorded: minutes(end - start),
      firstPreview: { minutes: Number.isFinite(preview) ? minutes(preview - start) : null, atLeast: !source.startKnown },
      review: measure((event) => event.kind === 'review'),
      cancelledReview: measure((event) => event.kind === 'review' && event.outcome === 'cancelled').minutes,
      rework: measure((event) => event.kind === 'author' && event.cause === 'repair'),
      checks: measure((event) => event.kind === 'check'),
      parallel: minutes(length(of(() => true)) - length(busy)),
      noRecordedWork: minutes(end - start - length(busy)),
      waits: source.waits ?? null,
      ready, lastRevision: last ?? null, lastRevisionReady: ready.some((item) => item.revision === last),
    },
    decisions, repeats, topics, early,
    unknown: [...(source.unknown ?? []), ...source.events.filter((event) => event.from === null).map((event) => `Event ${event.at} has no recorded start or end.`)],
    recommendation: recommend({ topics, early, candidates }),
  };
}

/** One recommendation, always chosen in the same order, with the positions that support it. */
export function recommend({ topics, early, candidates }) {
  const [topic] = topics;
  if (topic) return {
    id: 'cover-the-whole-topic',
    action: `Before the next review, list every state of "${topic.topic}" in one table, and turn the table into one generated test. Fix all failing states in one revision.`,
    because: `${topic.reviews} of ${topic.of} completed reviews found a new blocking problem in this topic, ${topic.findings} in total.`,
    evidence: [...topic.at].sort(),
  };
  const [first] = early;
  if (first) return {
    id: 'check-before-review',
    action: `Wait for a green result of the focused check "${first.check}" on the exact revision, then start its review.`,
    because: `When the review of ${first.revision} started, no result of that check was recorded. The check found a fault that nothing caught, and the review was cancelled after ${first.minutes} minutes.${first.startKnown ? '' : ' The start of the check is not recorded, so the exact order is unknown.'}`,
    evidence: [first.at, first.foundAt],
  };
  if (candidates.length) return {
    id: 'share-check-results',
    action: 'Give the reviewer the saved check results, and ask for different checks.',
    because: `${plural(candidates.length, 'check')} passed more than once on the same revision, without a recorded reason. The case does not record their inputs and environments, so they are only candidates.`,
    evidence: [...new Set(candidates.flatMap((item) => item.at))].sort(),
  };
  return { id: 'none', action: 'Change nothing.', because: 'This case shows no repeated pattern.', evidence: [] };
}

export function replayText(result) {
  const { time } = result;
  const both = (item) => `${item.minutes} min${item.summed !== item.minutes ? ` (${item.summed} min if parallel work counts twice)` : ''}`;
  return [
    `# ${result.name}`, '',
    `Recommendation: ${result.recommendation.action}`, `Why: ${result.recommendation.because}${result.recommendation.evidence.length ? ` Evidence: ${result.recommendation.evidence.join(', ')}.` : ''}`, '',
    `Recorded time: ${time.recorded} min. ${result.clock}`, ...(result.selection ? [result.selection] : []),
    `First revision to look at: ${time.firstPreview.minutes === null ? 'not in this case' : `after ${time.firstPreview.atLeast ? 'at least ' : ''}${time.firstPreview.minutes} min`}`,
    `Review: ${both(time.review)}, ${time.cancelledReview} min of it cancelled`, `Repairs: ${both(time.rework)}`, `Separate checks and QA: ${both(time.checks)}`,
    `Work in parallel: ${time.parallel} min. No recorded work: ${time.noRecordedWork} min`,
    `Waits: ${time.waits ?? 'not recorded, so unknown. Time without recorded work can be a wait or missing data'}`,
    `Approval and every listed final check: ${time.ready.length ? time.ready.map((item) => `${item.revision} after ${item.minutes} min`).join(', ') : 'never in this case'}. Last revision ${time.lastRevision}: ${time.lastRevisionReady ? 'complete' : 'not complete'}. This is no proof of a merge clearance`, '',
    'What the helper decides at each review:',
    ...result.decisions.map((item) => {
      const change = `only the change since ${item.prior} (${plural(item.files.length, 'file')}, ${plural(item.callers.length, 'caller')})`;
      const later = item.deltaAfter ? ` After ${item.deltaAfter.at}, ${item.deltaAfter.minutes} min later, ${change} is enough.` : '';
      return `- ${item.at}, ${item.revision}${item.steered ? ' (the revision changed while the reviewer worked)' : ''}: ${item.scope === 'delta' ? `${change}. ${item.evidence.join(' ')}` : `full diff. ${item.reasons.slice(0, 2).join(' ')}${later}`}`;
    }), '',
    'Checks with more than one run on the same revision:',
    ...(result.repeats.length ? result.repeats.map((item) => `- ${item.check} on ${item.revision} (${item.at.join(' and ')}${item.orderKnown ? '' : ', order not recorded'}): ${item.needed ? `needed, because ${item.needed}` : 'a candidate only. The case does not record the inputs and environments'}`) : ['- none']), '',
    'Recurring topics:', ...(result.topics.length ? result.topics.map((item) => `- ${item.topic}: ${item.reviews} of ${item.of} reviews, ${item.findings} blocking findings`) : ['- none']), '',
    'Unknown:', ...(result.unknown.length ? result.unknown.map((item) => `- ${item}`) : ['- nothing noted']),
  ].join('\n');
}
