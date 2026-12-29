"""Read-only T3 report: coordinator batches in a trial against direct batches in the prior seven days.

python3 measure.py --start 2026-12-28T04:00:00Z [--end ISO] [--db PATH] [--exclude-lead THREAD_ID]

Prints JSON. Emits counts, timings and opaque ids only, never titles, prompts, results or messages.
Definitions are in DEFINITIONS and LIMITS below and are repeated in the output.
"""
import argparse, collections, datetime as dt, json, math, re, sqlite3, statistics, sys
from pathlib import Path

COORDINATOR = 'lookout-coordinator'
MIN_N = 5            # fewer observations than this: no median, no difference
MIN_COMPARATORS = 3  # direct batches needed in a project/size or size group
GRACE = 60           # seconds a finished job may lack a notice before it counts as missing
TOKENS = {'input': 'inputTokens', 'cached_input': 'cachedInputTokens', 'output': 'outputTokens'}
MAX_JOBS = 8         # largest group the coordinator accepts; larger direct groups are not compared
SPREAD = 120         # seconds after the first dispatch in which jobs still count as one direct group
FOLLOWUP = 3600      # a lead follow-up this soon after a batch counts; both windows get equal exposure
P = 'orchestration_v2_projection_'
SCRATCH = re.compile(r'/\.t3/scratch(/|$)|^(/private)?/tmp(/|$)|/(live-test|sandbox|fixtures?)(/|$)')
SYNTHETIC = re.compile(r'\b(synthetic|fixture|canary|dry[- ]run|smoke[- ]?test|routing (check|test|probe)'
                       r'|coordinator (test|check|probe|trial|smoke))\b', re.I)

DEFINITIONS = {
    'lead': 'Top-level T3 thread that is not a subagent. Scratch, temp and obviously synthetic leads are excluded.',
    'job': 'New app-owned T3 assignment. Follow-up sends to an existing worker are counted separately.',
    'coordinator_batch': 'One lead assignment to the coordinator plus the workers the coordinator then launched.',
    'direct_batch': f'New jobs from one lead turn, all launched within {SPREAD} s of the first and before any of them finished.',
    'multi_worker': f'Groups of 2 to {MAX_JOBS} jobs. Larger direct groups are counted in larger_groups_excluded and not compared.',
    'notices': 'Completion notices recorded in the lead thread. One notice can cover several jobs.',
    'lead_turns': 'Distinct lead runs that received a wake-up. Several wake-ups can land in one run.',
    'early_messages': 'Messages a worker or the coordinator sent into the lead thread, such as a blocker alert.',
    'wakeups': 'Notices plus early messages, so an alert does not look like a saved wake-up.',
    'delivery': 'As of the window end, for assignments finished over a minute earlier. missing: no notice by then and no sign of a read. '
                'read_in_turn: no notice, and T3 had marked the result read by then. '
                'unknown: T3 marks it read or closed, but only in a record changed after the window end, or marks it delivered without a notice.',
    'stranded_results': 'Finished worker results at risk: the coordinator failed or was stopped, or it ended with no delivery. '
                        'A failure notice wakes the lead but is not delivery of the results. The lead may still have recovered them.',
    'untimed_by_reason': 'Why batches have no timing or token figures, first matching reason. read_in_turn means the lead waited for a result.',
    'worker_location': 'local, linked (another T3 environment such as WSL) or mixed, from the workers in a batch.',
    'linked_workers': 'without_thread_id: T3 recorded no thread for the job, so follow-ups and messages cannot be tied to it.',
    'early_messages_lower_bound_batches': 'Batches with a linked worker. T3 has not been seen to record who sent a message from a linked worker, '
                                          'so early_messages, wakeups and lead turns can be too low.',
    'followed_up_within_1h': 'Batches where the lead sent more work to the same threads. A rework proxy, often legitimate.',
    'lead_turns_opened': 'Lead runs started by a wake-up, as opposed to wake-ups added to a run already in progress.',
    'opened_turn_tokens': 'Usage T3 measured for lead_turns_opened, whole turn, main agent. Only turns marked complete are '
                          'summed. cached_input is part of input, not extra.',
    'elapsed_s': 'First dispatch by the lead to last delivery. Only batches fully finished and delivered by notice, without a failed coordinator.',
    'delivery_delay_s': 'Last worker finished to last delivery. Same batches as elapsed_s.',
    'coordination_overhead_s': 'elapsed_s minus the span from first worker start to last worker finish.',
    'first_result_wait_s': 'First worker finished to first completion notice. Separate alerts are excluded from this delay.',
    'opened_tokens': 'Tokens from wake-up turns per batch. Omitted for incomplete usage, a missing notice or an unfinished batch. A joined wake-up opens no turn.',
    'direct_bypass': 'Share of multi-worker batches, or of new jobs, that a lead launched without the coordinator.',
    'by_lead_model': 'Groups of 2 to 8 overlapping assignments by the model selected on the dispatch run. Some direct groups may be dependent or require a direct route.',
    'matched': 'Median of (coordinator batch minus median of its matched direct batches). Negative means lower. All tiers use the exact '
               'group size. Prefer the like_for_like tiers, which also need the same known lead model and worker location. '
               'The other tiers can mix models and locations and are context only.',
}
LIMITS = [
    'Observational. Task mix, day, model and lead behavior differ, so differences are not effects of the coordinator.',
    'Both windows are read as of their own end. Jobs still open then count as unfinished, and slow batches drop out of timings, which weighs more on a short trial.',
    'Delivery is when T3 recorded the notice, or started the run it opened. When the lead model read it is not recorded.',
    'Results read inside a waiting turn produce no notice. They are counted, but have no delivery time, so timings cover only groups the lead did not wait for. '
    'Waiting also lowers wake-up counts. Compare untimed_by_reason between routes before reading a difference.',
    'T3 keeps only the latest delivery state, not its history. A result marked read after the window end is unknown, not delivered.',
    'Matching covers size, lead model and location, not reasoning effort, worker model, task difficulty, time of day or why the lead chose a route.',
    f'Direct groups are inferred from dispatch times. Jobs over {SPREAD} s apart are split, and unrelated jobs launched together still look like one group.',
    'Early messages stop counting for an assignment when the same coordinator gets its next one. Later ones count only in lead_wakeups.',
    'Work done on a linked machine, such as contact with its workers there, is not in this database.',
    'Lead polling through status or wait tools is not counted as a wake-up.',
    'Tokens are usage, not billed cost. An opened turn includes all work the lead then did, not just reading the result.',
    'A wake-up added to a running turn also uses tokens, but T3 does not separate them, so opened_turn_tokens omits them.',
    'Whether a combined result was complete or correct needs a content review. Failures, follow-ups and gaps are only signals.',
    'Separate T3 threads launched without a delegated job are invisible here, as are jobs in deleted or external databases.',
]


class Bad(Exception):
    pass


def when(text):
    try:
        t = dt.datetime.fromisoformat(text.replace('Z', '+00:00'))
    except ValueError:
        raise Bad(f'not an ISO timestamp: {text}')
    if t.tzinfo is None:
        raise Bad(f'timestamp needs a UTC offset or Z: {text}')
    return t.timestamp()


def iso(ts):
    return dt.datetime.fromtimestamp(ts, dt.timezone.utc).isoformat(timespec='milliseconds').replace('+00:00', 'Z')


def stats(values):
    v = sorted(x for x in values if x is not None)
    if len(v) < MIN_N:
        return {'n': len(v), 'status': 'insufficient'}
    return {'n': len(v), 'median': round(statistics.median(v), 3), 'p90': round(v[math.ceil(.9 * len(v)) - 1], 3)}


def rate(part, whole):
    return {'count': part, 'of': whole, 'rate': round(part / whole, 4) if whole >= MIN_N else None}


def location(jobs):
    """local, linked or mixed; unknown when any job lacks evidence."""
    places = {j['place'] for j in jobs}
    return 'unknown' if not places or 'unknown' in places else places.pop() if len(places) == 1 else 'mixed'


def undelivered(job, seen, later, end):
    """What T3 can show, as of end, about a finished job. Only the latest delivery state is stored."""
    if seen:
        return 'notice'
    if later or job['delivery'] not in ('acknowledged', 'disposed', 'delivered'):
        return 'missing'  # nothing had arrived by end, whatever happened afterwards
    if job['delivery'] == 'delivered' or not job['updated'] or when(job['updated']) > end:
        return 'unknown'
    return 'read_in_turn' if job['delivery'] == 'acknowledged' else 'disposed'


def connect(path):
    path = Path(path).expanduser().resolve()
    if not path.is_file():
        raise Bad(f'database not found: {path}')
    db = sqlite3.connect(path.as_uri() + '?mode=ro', uri=True, timeout=10, isolation_level=None)
    db.row_factory = sqlite3.Row
    db.execute('pragma query_only=on')
    db.execute('begin')  # one consistent snapshot while T3 keeps writing
    return db


class Window:
    """Everything one period needs, read as of the end of that period."""

    def __init__(self, db, start, end, skip=(), pauses=()):
        self.start, self.end = start, end
        self.threads = {r['id']: r for r in db.execute(f'''
            select t.thread_id id, t.project_id project, t.title title, t.provider_instance_id provider,
                   t.created_at created, coalesce(p.workspace_root,'') root,
                   json_extract(t.payload_json,'$.lineage.parentThreadId') parent,
                   json_extract(t.payload_json,'$.lineage.relationshipToParent') relation
            from {P}threads t left join projection_projects p on p.project_id=t.project_id''')}
        remote = "json_extract(payload_json,'$.remoteChild.environmentId')||'/'||json_extract(payload_json,'$.remoteChild.threadId')"
        # Every worker a coordinator ever launched, including those on linked machines that have no local thread.
        self.coordinated = {r['child'] for r in db.execute(f'''
            select coalesce(child_thread_id, {remote}) child from {P}subagents
            where started_at<? and thread_id in (select thread_id from {P}threads where provider_instance_id=?)''',
                                                          (iso(end), COORDINATOR)) if r['child']}
        self.linked = collections.defaultdict(set)  # linked thread id -> identities, normally one
        self.excluded = collections.Counter()
        reasons, self.nested = {}, 0
        self.lead_jobs, by_parent = [], collections.defaultdict(list)
        for r in db.execute(f'''
                select subagent_id id, thread_id thread, run_id run, child_thread_id child, status, origin,
                       {remote} remote, json_extract(payload_json,'$.remoteChild.threadId') remote_thread, driver,
                       provider_instance_id provider, started_at a, completed_at b, updated_at updated,
                       completion_delivery_state delivery
                from {P}subagents where started_at>=? and started_at<? order by started_at, subagent_id''',
                            (iso(start), iso(end))):
            j = dict(r)
            j['a'] = when(j['a'])
            j['b'] = when(j['b']) if j['b'] else None
            j['done'] = j['b'] is not None and j['b'] <= end
            j['state'] = j['status'] if j['done'] else 'unfinished'
            child = self.threads.get(j['child'])
            j['place'] = 'linked' if j['remote'] or j['driver'] == 'remote' else 'local' if j['child'] else 'unknown'
            if not j['child'] and j['remote']:
                j['child'] = j['remote']
                self.linked[j['remote_thread']].add(j['remote'])
            j['coordinator'] = COORDINATOR in (j['provider'], child['provider'] if child else None)
            j['followup'] = 'thread-send' in j['id'] or 'remote-followup' in j['id']
            j['native'] = j['origin'] != 'app_owned'
            thread = self.threads.get(j['thread'])
            if not thread or thread['relation'] == 'subagent' or thread['provider'] == COORDINATOR:
                by_parent[j['thread']].append(j)
                continue
            why = ('requested' if thread['id'] in skip else 'scratch' if SCRATCH.search(thread['root'])
                   else 'synthetic_title' if SYNTHETIC.search(thread['title']) else None)
            if why:
                reasons[thread['id']] = why
                self.excluded['jobs'] += 1
                self.excluded['coordinator_jobs'] += j['coordinator']
            elif not (j['coordinator'] or j['followup']) and any(a <= j['a'] < b for a, b in pauses):
                # Direct launches during a pause are expected. Keep follow-ups, refused
                # coordinator attempts and results draining from already accepted work.
                self.excluded['new_direct_jobs_during_pause'] += 1
            else:
                self.lead_jobs.append(j)
        self.excluded.update({'leads_' + k: n for k, n in collections.Counter(reasons.values()).items()})
        self.leads = sorted({j['thread'] for j in self.lead_jobs})
        self.nested = sum(len(v) for t, v in by_parent.items()
                          if not (self.threads.get(t) and self.threads[t]['provider'] == COORDINATOR))
        self.coordinator_jobs = [j for t in {j['child'] for j in self.lead_jobs if j['coordinator']} for j in by_parent.get(t, ())]
        self.read_wakes(db)
        self.build(by_parent)

    def read_wakes(self, db):
        self.notices, self.sent = collections.defaultdict(list), collections.defaultdict(list)
        self.usage = collections.defaultdict(list)
        self.lead_model = {}
        for lead in self.leads:
            opened = {}
            for r in db.execute(f'''
                select json_extract(payload_json,'$.userMessageId') message, requested_at,
                       run_id, json_extract(payload_json,'$.modelSelection.model') model,
                       json_extract(payload_json,'$.startedAt') started
                from {P}runs where thread_id=? and (requested_at>=? or run_id in (
                    select run_id from {P}subagents where thread_id=? and started_at>=? and started_at<?))''',
                                (lead, iso(self.start), lead, iso(self.start), iso(self.end))):
                opened[r['message']] = when(r['started'] or r['requested_at'])
                self.lead_model[lead, r['run_id']] = r['model'] or 'unknown'
            for r in db.execute(f'''
                    select message_id id, run_id run, created_at at,
                           json_extract(payload_json,'$.delegatedCompletion.taskIds') tasks,
                           json_extract(payload_json,'$.senderThreadId') sender
                    from {P}messages where thread_id=? and role='user' and created_at>=?
                    and (json_extract(payload_json,'$.delegatedCompletion') is not null
                         or json_extract(payload_json,'$.senderThreadId') is not null)''', (lead, iso(self.start))):
                n = {'id': r['id'], 'run': r['run'], 'opened': r['id'] in opened,
                     'at': max(when(r['at']), opened.get(r['id'], 0))}
                n['seen'] = n['at'] <= self.end
                for task in dict.fromkeys(json.loads(r['tasks'] or '[]')):
                    self.notices[task].append(n)
                if r['sender'] and not r['tasks']:
                    known = self.linked.get(r['sender'], ())
                    sender = next(iter(known)) if len(known) == 1 and r['sender'] not in self.threads else r['sender']
                    self.sent[lead, sender].append(n)
            for r in db.execute(f'''
                    select a.run_id run, t.completed_at ended, json_extract(t.payload_json,'$.turnTokenUsage') usage
                    from {P}provider_turns t join {P}run_attempts a on a.attempt_id=t.run_attempt_id
                    where t.thread_id=? and t.started_at>=?''', (lead, iso(self.start))):
                ended = r['ended'] and when(r['ended']) <= self.end
                self.usage[r['run']].append(json.loads(r['usage'] or '{}') if ended else {'usageStatus': 'unfinished'})

    def tokens(self, runs):
        """Measured usage for a set of lead runs, each counted once."""
        states, complete = collections.Counter(), []
        for run in sorted(runs):
            turns = self.usage.get(run) or [{}]
            bad = [t.get('usageStatus') or 'not_recorded' for t in turns
                   if t.get('usageStatus') != 'complete' or any(t.get(k) is None for k in TOKENS.values())]
            states[('incomplete_fields' if bad[0] == 'complete' else bad[0]) if bad else 'complete'] += 1
            if not bad:
                complete.append({name: sum(t[k] for t in turns) for name, k in TOKENS.items()})
        return {'turns': len(runs), 'usage_status': dict(sorted(states.items())), 'coverage': rate(len(complete), len(runs)),
                'total_of_complete_turns': {k: sum(t[k] for t in complete) for k in TOKENS} if complete else None,
                'per_complete_turn': {k: stats(t[k] for t in complete) for k in TOKENS}}

    def build(self, by_parent):
        self.batches, self.coordinator_followups = [], 0
        rows = collections.defaultdict(list)
        direct = collections.defaultdict(list)
        for j in self.lead_jobs:
            if j['coordinator']:
                rows[j['child'] or j['id']].append(j)
            elif not j['followup'] and not j['native']:
                direct[j['thread'], j['run']].append(j)
        # A reused coordinator thread: each worker belongs to the latest assignment before it.
        for child, sent in rows.items():
            assignments = []
            for i, row in enumerate(sent):
                until = sent[i + 1]['a'] if i + 1 < len(sent) else math.inf
                since = row['a'] if i else -math.inf
                workers = [w for w in by_parent.get(child, []) if since <= w['a'] < until and not w['native']]
                if row['followup'] and not workers:
                    self.coordinator_followups += 1
                else:
                    assignments.append((row, workers))
            # A status request does not end the current batch's alert window.
            for i, (row, workers) in enumerate(assignments):
                until = assignments[i + 1][0]['a'] if i + 1 < len(assignments) else math.inf
                fresh = [w for w in workers if not w['followup']]
                self.batches.append(self.measure('coordinator', [row], fresh, workers, until))
        for jobs in direct.values():
            group, first_done = [], math.inf
            for j in jobs + [None]:
                if j and (not group or j['a'] < first_done and j['a'] - group[0]['a'] <= SPREAD):
                    group.append(j)
                    first_done = min(first_done, j['b'] or math.inf)
                    continue
                self.batches.append(self.measure('direct', group, group, group))
                if j:
                    group, first_done = [j], j['b'] or math.inf

    def measure(self, route, sent, jobs, workers, until=math.inf):
        """sent = assignments that wake the lead. workers also includes coordinator follow-ups.
        until = next dispatch to the same coordinator, which owns every later message."""
        lead = sent[0]['thread']
        mine = {n['id']: n for j in sent for n in self.notices[j['id']] if n['seen']}
        extra = {n['id']: n for t in {w['child'] for w in workers} | {j['child'] for j in sent} if t
                 for n in self.sent[lead, t] if n['seen'] and sent[0]['a'] <= n['at'] < until}
        closed = max((j['b'] for j in sent), default=None) if all(j['done'] for j in sent) else None
        if closed:  # later messages belong to later work
            extra = {k: n for k, n in extra.items() if n['at'] <= closed + GRACE}
        b = dict(route=route, lead=lead, project=self.threads[lead]['project'], run=sent[0]['run'], jobs=len(jobs),
                 sent=[j['id'] for j in sent], start=sent[0]['a'], closed=closed, states=[w['state'] for w in jobs],
                 children={x['child'] for x in [*sent, *workers] if x['child']},
                 identified=all(x['child'] for x in [*sent, *workers]), location=location(jobs),
                 linked=any(w['place'] == 'linked' for w in workers),
                 model=self.lead_model.get((lead, sent[0]['run']), 'unknown'),
                 notices=len(mine), early_messages=len(extra))
        wakes = {**mine, **extra}
        b.update(wakeups=len(wakes), lead_turns=len({n['run'] for n in wakes.values()}),
                 lead_turns_opened=len({n['run'] for n in wakes.values() if n['opened']}))
        ended = [w['b'] for w in workers if w['done']]
        last = max(ended) if workers and len(ended) == len(workers) else None
        settled = [j for j in sent if j['state'] in ('completed', 'failed') and self.end - j['b'] > GRACE]
        proof = collections.Counter(undelivered(j, any(n['seen'] for n in self.notices[j['id']]), self.notices[j['id']],
                                                self.end) for j in settled)
        b.update({k: proof[k] for k in ('read_in_turn', 'missing', 'unknown')})
        b['duplicate'] = sum(sum(n['seen'] for n in self.notices[j['id']]) > 1 for j in sent)
        failed = b['coordinator_failed'] = route == 'coordinator' and sent[0]['state'] in ('failed', 'cancelled', 'interrupted')
        b['premature'] = bool(route == 'coordinator' and not failed and workers and mine
                              and (last is None or min(n['at'] for n in mine.values()) < last))
        # A failure notice carries no worker results, so it never counts as delivering them.
        finished = [w for w in jobs if w['state'] in ('completed', 'failed')]
        b['stranded'] = 0
        ready = closed if closed is not None else last
        if failed:
            b['stranded'] = len(finished)
        elif (route == 'coordinator' and not (mine or b['read_in_turn'] or b['unknown'])
              and ready is not None and self.end - ready > GRACE):
            b['stranded'] = len(finished)
        b.update(dict.fromkeys(('elapsed_s', 'delivery_delay_s', 'coordination_overhead_s', 'first_result_wait_s')))
        delivered = all(any(n['seen'] for n in self.notices[j['id']]) for j in sent)
        b['untimed'] = next((name for name, hit in (
            ('coordinator_failed', failed), ('unfinished', last is None or closed is None),
            ('stopped_worker', not set(b['states']) <= {'completed', 'failed'}), ('premature_notice', b['premature']),
            ('missing_notice', b['missing']), ('unknown_delivery', b['unknown']), ('read_in_turn', b['read_in_turn']),
            ('no_notice_yet', not delivered)) if hit), None)
        if not b['untimed']:
            at = [n['at'] for n in mine.values()]
            b['elapsed_s'] = max(at) - b['start']
            b['delivery_delay_s'] = max(at) - last
            b['coordination_overhead_s'] = b['elapsed_s'] - (last - min(w['a'] for w in workers))
            b['first_result_wait_s'] = min(at) - min(ended)
        opened = {n['run'] for n in wakes.values() if n['opened']}
        usage = self.tokens(opened)
        complete = b['elapsed_s'] is not None and usage['coverage']['count'] == len(opened)
        totals = usage['total_of_complete_turns'] or {}
        for name in TOKENS:
            b['opened_' + name + '_tokens'] = totals.get(name, 0) if complete else None
        return b

    def multi(self, route):
        return [b for b in self.batches if b['route'] == route and 2 <= b['jobs'] <= MAX_JOBS]


METRICS = ('wakeups', 'notices', 'early_messages', 'lead_turns', 'lead_turns_opened', 'elapsed_s', 'delivery_delay_s',
           'coordination_overhead_s', 'first_result_wait_s', 'opened_input_tokens',
           'opened_cached_input_tokens', 'opened_output_tokens')


def arm(window, route):
    """Multi-worker batches only, with every denominator."""
    bs = window.multi(route)
    states = collections.Counter(s for b in bs for s in b['states'])
    jobs, leads = sum(states.values()), collections.Counter(b['lead'] for b in bs)
    larger = sum(b['route'] == route and b['jobs'] > MAX_JOBS for b in window.batches)
    if not bs:
        return {'batches': 0, **({'larger_groups_excluded': larger} if larger else {})}
    exposed = [b for b in bs if b['identified'] and b['closed'] and b['closed'] + FOLLOWUP <= window.end]
    contacted = sum(any(j['followup'] and j['thread'] == b['lead'] and j['child'] in b['children']
                        and b['closed'] <= j['a'] <= b['closed'] + FOLLOWUP for j in window.lead_jobs) for b in exposed)
    return {
        'batches': len(bs), 'leads': len(leads), 'most_batches_from_one_lead': max(leads.values(), default=0),
        'jobs': jobs, 'batches_by_size': dict(sorted(collections.Counter(str(b['jobs']) for b in bs).items())),
        'larger_groups_excluded': larger,
        'batches_by_lead_model': dict(sorted(collections.Counter(b['model'] for b in bs).items())),
        'batches_by_worker_location': dict(sorted(collections.Counter(b['location'] for b in bs).items())),
        'job_outcomes': dict(sorted(states.items())),
        'failed_jobs': rate(states['failed'], jobs), 'unfinished_jobs': rate(states['unfinished'], jobs),
        'timed_batches': rate(sum(b['elapsed_s'] is not None for b in bs), len(bs)),
        'untimed_by_reason': dict(sorted(collections.Counter(b['untimed'] for b in bs if b['untimed']).items())),
        'early_messages_lower_bound_batches': sum(b['linked'] for b in bs),
        'per_batch': {m: stats(b[m] for b in bs) for m in METRICS},
        'delivery': {'missing': sum(b['missing'] for b in bs), 'duplicate': sum(b['duplicate'] for b in bs),
                     'read_in_turn': sum(b['read_in_turn'] for b in bs), 'unknown': sum(b['unknown'] for b in bs),
                     'failed_coordinator_batches': sum(b['coordinator_failed'] for b in bs),
                     'premature_batches': sum(b['premature'] for b in bs),
                     'stranded_results': sum(b['stranded'] for b in bs)},
        'followed_up_within_1h': rate(contacted, len(exposed)),
    }


def summary(window):
    fresh = [j for j in window.lead_jobs if not (j['followup'] or j['native'] or j['coordinator'])]
    coordinated = [b for b in window.batches if b['route'] == 'coordinator']
    workers = len(fresh) + sum(b['jobs'] for b in coordinated)
    out = {'from': iso(window.start), 'to': iso(window.end), 'leads_with_jobs': len(window.leads),
           'excluded': dict(sorted(window.excluded.items())),
           'jobs': {'direct_new': len(fresh), 'coordinator_workers': workers - len(fresh),
                    'direct_followups': sum(j['followup'] and not j['coordinator'] and not j['native'] for j in window.lead_jobs),
                    'coordinator_followups': window.coordinator_followups,
                    'provider_native': sum(j['native'] for j in window.lead_jobs), 'nested_not_counted': window.nested}}
    linked = [j for j in window.lead_jobs + window.coordinator_jobs if j['place'] == 'linked']
    out['linked_workers'] = {'assignments': len(linked), 'without_thread_id': sum(not j['child'] for j in linked)}
    senders = collections.defaultdict(set)  # threads whose messages to a lead belong to each route
    for j in window.lead_jobs:
        senders['coordinator' if j['coordinator'] else 'direct'].add((j['thread'], j['child']))
    for b in coordinated:
        senders['coordinator'] |= {(b['lead'], c) for c in b['children']}
    senders['direct'] -= senders['coordinator']

    def wakes(notices, messages):
        seen = notices | messages
        opened = {n['run'] for n in seen.values() if n['opened']}
        return {'wakeups': len(seen), 'notices': len(notices), 'early_messages': len(messages),
                'lead_turns': len({n['run'] for n in seen.values()}), 'lead_turns_opened': len(opened),
                'opened_turn_tokens': window.tokens(opened)}

    groups = {route: ({n['id']: n for j in window.lead_jobs if j['coordinator'] == (route == 'coordinator')
                       for n in window.notices[j['id']] if n['seen']},
                      {n['id']: n for key in senders[route] for n in window.sent.get(key, ()) if n['seen']})
              for route in ('direct', 'coordinator')}
    totals = {route: wakes(*g) for route, g in groups.items()}
    totals['all_routes'] = both = wakes(groups['direct'][0] | groups['coordinator'][0],
                                        groups['direct'][1] | groups['coordinator'][1])
    # Follow-ups wake the lead too, so the denominator is every assignment that produced work.
    work = workers + out['jobs']['direct_followups']
    both['worker_assignments'] = work
    for k in ('wakeups', 'lead_turns', 'lead_turns_opened'):
        both[k + '_per_assignment'] = round(both[k] / work, 3) if work >= MIN_N else None
    known = {n['id'] for _, messages in groups.values() for n in messages.values()}
    both['messages_from_other_threads'] = len(
        {n['id'] for sent in window.sent.values() for n in sent if n['seen']} - known)
    out['lead_wakeups'] = totals
    out['multi_worker'] = {r: arm(window, r) for r in ('direct', 'coordinator')}
    return out


def bypass(window):
    def share(keep):
        bs = [b for b in window.batches if keep(b['lead'])]
        count = lambda route, what: sum(what(b) for b in bs if b['route'] == route)
        multi, jobs = (lambda b: 2 <= b['jobs'] <= MAX_JOBS), (lambda b: b['jobs'])
        return {'multi_worker_batches': rate(count('direct', multi), count('direct', multi) + count('coordinator', multi)),
                'new_jobs': rate(count('direct', jobs), count('direct', jobs) + count('coordinator', jobs))}
    created = {t: when(window.threads[t]['created']) for t in window.leads}
    routes = collections.defaultdict(set)
    by_model = {}
    for b in window.batches:
        routes[b['lead'], b['run']].add(b['route'])
        if 2 <= b['jobs'] <= MAX_JOBS:
            by_model.setdefault(b['model'], {'direct': 0, 'coordinator': 0})[b['route']] += 1
    return {'by_lead_model': by_model,
            'all_leads': share(lambda t: True), 'leads_created_in_trial': share(lambda t: created[t] >= window.start),
            'leads_created_before_trial': share(lambda t: created[t] < window.start),
            'single_job_batches': {r: sum(b['route'] == r and b['jobs'] == 1 for b in window.batches)
                                   for r in ('direct', 'coordinator')},
            'lead_turns_using_both_routes': rate(sum(len(v) == 2 for v in routes.values()), len(routes)),
            'provider_native_jobs': sum(j['native'] for j in window.lead_jobs)}


def matched(treated, pool):
    def like(b, *more):
        """Unknown model or location never counts as alike."""
        return None if 'unknown' in (b['model'], b['location']) else (b['jobs'], b['model'], b['location'], *more)

    tiers = {'like_for_like_same_project': (lambda b: like(b, b['project']), MIN_COMPARATORS),
             'like_for_like': (like, MIN_COMPARATORS),
             'same_lead_and_size': (lambda b: (b['lead'], b['jobs']), 1),
             'same_project_and_size': (lambda b: (b['project'], b['jobs']), MIN_COMPARATORS),
             'same_size': (lambda b: b['jobs'], MIN_COMPARATORS)}
    out = {}
    for name, (key, need) in tiers.items():
        groups = collections.defaultdict(list)
        for b in pool:
            groups[key(b)].append(b)
        groups.pop(None, None)
        pairs = [(b, groups[key(b)]) for b in treated if len(groups.get(key(b), ())) >= need]
        out[name] = {'matched': len(pairs), 'of_coordinator_batches': len(treated)}
        if not pairs:
            continue
        deltas = {}
        for m in METRICS:
            values = []
            for b, others in pairs:
                known = [o[m] for o in others if o[m] is not None]
                if b[m] is not None and len(known) >= need:
                    values.append(b[m] - statistics.median(known))
            deltas[m] = stats(values)
        used = {id(o): o for _, g in pairs for o in g}.values()
        out[name] |= {'direct_batches_used': len(used), 'direct_batches_timed': sum(not o['untimed'] for o in used),
                      'coordinator_batches_timed': sum(not b['untimed'] for b, _ in pairs), 'difference': deltas}
    return out


def concerns(window):
    found = collections.defaultdict(list)
    for b in window.batches:
        if b['route'] == 'coordinator':
            checks = {'coordinator_without_workers': not b['jobs'], 'coordinator_failed_or_stopped': b['coordinator_failed'],
                      'notice_before_all_workers_finished': b['premature'], 'worker_results_never_delivered': b['stranded'] and not b['notices'],
                      'worker_results_at_risk_after_coordinator_failure': b['stranded'] and b['coordinator_failed'],
                      'delivery_unknown': b['unknown'],
                      'batch_with_failed_worker': 'failed' in b['states'], 'early_messages_to_lead': b['early_messages'],
                      'missing_notice': b['missing'], 'duplicate_notice': b['duplicate']}
            for name in (k for k, v in checks.items() if v):
                found[name].append(b['lead'])
    for j in window.lead_jobs:
        if j['followup'] and not j['coordinator'] and j['child'] in window.coordinated:
            found['lead_contacted_coordinator_worker_directly'].append(j['thread'])
    return {k: {'count': len(v), 'lead_threads': sorted(set(v))[:10]} for k, v in sorted(found.items())}


def pause_windows(path, start):
    try:
        meta = json.loads(Path(path).expanduser().read_text())
        if when(meta['activated_at']) != start:
            raise Bad('trial start differs from --start')
        pauses = meta.get('pauses', [])
        if not pauses and meta.get('stopped_at'):
            pauses = [{'paused_at': meta['stopped_at']}]
        windows = []
        for pause in pauses:
            a = when(pause['paused_at'])
            b = when(pause['resumed_at']) if 'resumed_at' in pause else math.inf
            if a < (windows[-1][1] if windows else start) or b < a:
                raise Bad('invalid trial pause order')
            windows.append((a, b))
        return windows
    except (OSError, ValueError, TypeError, AttributeError, KeyError) as e:
        raise Bad(f'cannot read trial pauses: {e}')


def report(path, start, end, skip=(), pauses=()):
    if end <= start:
        raise Bad('--end must be after --start')
    db = connect(path)
    try:
        before = Window(db, start - 7 * 86400, start, skip)
        trial = Window(db, start, end, skip, pauses)
    except (sqlite3.Error, KeyError, IndexError) as e:
        raise Bad(f'T3 database read failed, the schema may have changed: {e}')
    finally:
        db.close()
    warnings = ['baseline contains coordinator batches; only its direct batches are compared'] * any(
        b['route'] == 'coordinator' for b in before.batches)
    treated, base, inside = trial.multi('coordinator'), before.multi('direct'), trial.multi('direct')
    comparison = matched(treated, base)
    alike = comparison['like_for_like']['matched']
    reasons = [text for bad, text in (
        (len(treated) < MIN_N, f'{len(treated)} multi-worker coordinator batches in the trial, {MIN_N} needed'),
        (len({b["lead"] for b in treated}) < 2, 'coordinator batches come from fewer than two leads'),
        (len(base) < MIN_N, f'{len(base)} multi-worker direct batches in the baseline, {MIN_N} needed'),
        (alike < MIN_N, f'{alike} coordinator batches have enough like-for-like baseline groups, {MIN_N} needed'),
    ) if bad]
    return {'schema': 1, 'coordinator': COORDINATOR,
            'verdict': {'status': 'abstain' if reasons else 'descriptive_only', 'reasons': reasons, 'warnings': warnings},
            'baseline': summary(before), 'trial': summary(trial), 'trial_direct_bypass': bypass(trial),
            'matched': {'against_baseline_direct': comparison, 'against_trial_direct': matched(treated, inside)},
            'trial_concerns': concerns(trial), 'billed_cost': {'status': 'unavailable'},
            'minimum_n': MIN_N, 'definitions': DEFINITIONS, 'limits': LIMITS}


def main(argv=None):
    ap = argparse.ArgumentParser(description='Read-only coordinator trial report (JSON).')
    ap.add_argument('--start', required=True, help='trial activation, ISO with Z or offset')
    ap.add_argument('--end', help='ISO with Z or offset, default now')
    ap.add_argument('--db', default='~/.t3/userdata/statev2.sqlite')
    ap.add_argument('--exclude-lead', action='append', default=[], metavar='THREAD_ID')
    ap.add_argument('--trial-state', help='trial.json containing pause times to exclude from direct launches')
    a = ap.parse_args(argv)
    now = dt.datetime.now(dt.timezone.utc).timestamp()
    try:
        end = when(a.end) if a.end else now
        if end > now + 1:
            raise Bad('--end is in the future')
        start = when(a.start)
        pauses = pause_windows(a.trial_state, start) if a.trial_state else ()
        print(json.dumps(report(a.db, start, end, a.exclude_lead, pauses), indent=2))
    except Bad as e:
        print(f'measure: {e}', file=sys.stderr)
        return 2
    return 0


if __name__ == '__main__':
    sys.exit(main())
