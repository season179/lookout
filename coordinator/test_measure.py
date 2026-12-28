"""Synthetic T3 databases only. Run: python3 -m unittest test_measure -v"""
import contextlib, hashlib, io, json, random, sqlite3, tempfile, unittest
from pathlib import Path
import measure as m

T0 = m.when('2026-03-10T00:00:00Z')
DAY = 86400
SECRET = 'PRIVATE-CONTENT'
P = m.P


class T3:
    """Builds the few T3 tables the report reads."""

    def __init__(self, folder):
        self.path = Path(folder) / 'state.sqlite'
        self.db = sqlite3.connect(self.path)
        self.n = 0
        self.db.executescript(f'''
            create table projection_projects(project_id, title, workspace_root);
            create table {P}threads(thread_id, project_id, title, provider_instance_id, created_at, payload_json);
            create table {P}subagents(subagent_id, thread_id, run_id, child_thread_id, origin, status,
                provider_instance_id, started_at, completed_at, completion_delivery_state, payload_json,
                updated_at, driver);
            create table {P}runs(run_id, thread_id, requested_at, payload_json);
            create table {P}messages(message_id, thread_id, run_id, role, created_at, payload_json);
            create table {P}run_attempts(attempt_id, run_id);
            create table {P}provider_turns(thread_id, run_attempt_id, started_at, completed_at, payload_json);''')
        self.project('app', '/work/app')
        self.project('scratch', '/Users/x/.t3/scratch')

    def add(self, table, *row):
        self.db.execute(f'insert into {table} values({",".join("?" * len(row))})', row)

    def id(self, kind):
        self.n += 1
        return f'{kind}-{self.n}'

    def project(self, key, root):
        self.add('projection_projects', key, SECRET, root)

    def thread(self, at, parent=None, provider='codex', project='app', title=SECRET):
        t = self.id('thread')
        self.add(P + 'threads', t, project, title, provider, m.iso(at), json.dumps(
            {'lineage': {'parentThreadId': parent, 'relationshipToParent': 'subagent' if parent else None}}))
        return t

    def job(self, thread, run, a, b=None, status='completed', provider='claudeAgent', child=None, kind='delegate-task',
            origin='app_owned', delivery='acknowledged', updated=None, linked=None):
        """linked = thread id on another machine: T3 leaves child_thread_id empty and fills remoteChild."""
        j = self.id(kind)
        body = {'prompt': SECRET, 'result': SECRET}
        if linked:
            body['remoteChild'] = {'environmentId': 'wsl', 'threadId': linked, 'label': SECRET, 'title': SECRET}
        else:
            child = child or self.thread(a, thread, provider)
        self.add(P + 'subagents', j, thread, run, child, origin, status if b else 'running', provider, m.iso(a),
                 m.iso(b) if b else None, delivery if b else None, json.dumps(body),
                 m.iso(updated or b or a), 'remote' if linked else provider)
        return j, child

    def notice(self, thread, run, at, *jobs, opens=False, usage=None, sender=None, ends=None):
        msg = self.id('message')
        body = {'text': SECRET, **({'senderThreadId': sender} if sender else {'delegatedCompletion': {'taskIds': jobs}})}
        self.add(P + 'messages', msg, thread, run, 'user', m.iso(at), json.dumps(body))
        if opens:
            self.add(P + 'runs', run, thread, m.iso(at), json.dumps({'userMessageId': msg, 'startedAt': m.iso(at)}))
            self.add(P + 'run_attempts', run + ':1', run)
            self.add(P + 'provider_turns', thread, run + ':1', m.iso(at), m.iso(ends or at + 1),
                     json.dumps({'turnTokenUsage': usage}))

    def model(self, lead, run, model='astra', at=T0 - 5000):
        self.add(P + 'runs', run, lead, m.iso(at), json.dumps({'modelSelection': {'model': model}}))

    def direct(self, lead, run, at, lengths, delay=0, linked=0):
        out = [self.job(lead, run, at + i, at + n, linked=f'{run}-far-{i}' if i < linked else None)
               for i, n in enumerate(lengths)]
        for (j, _), n in zip(out, lengths):
            self.notice(lead, run, at + n + delay, j)
        return out

    def coordinated(self, lead, run, at, lengths, delay=5, statuses=None, usage=None):
        """Workers start 2 s after the lead's assignment."""
        end = at + 2 + max(lengths)
        row, child = self.job(lead, run, at, end + delay, provider=m.COORDINATOR)
        for i, n in enumerate(lengths):
            j, _ = self.job(child, 'coordinator-run', at + 2, at + 2 + n, (statuses or {}).get(i, 'completed'))
            self.notice(child, 'coordinator-run', at + 2 + n, j)
        self.notice(lead, run + ':done', end + delay, row, opens=True, usage=usage)
        return row, child

    def window(self, start=T0, end=T0 + DAY):
        self.db.commit()
        with contextlib.closing(m.connect(self.path)) as db:
            return m.Window(db, start, end)

    def report(self, start=T0, end=T0 + DAY, **k):
        self.db.commit()
        return m.report(self.path, start, end, **k)


class Case(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.t3 = T3(folder.name)
        self.addCleanup(self.t3.db.close)
        self.lead = self.t3.thread(T0 + 1)


class Direct(Case):
    def test_notices_in_one_run_are_one_lead_turn(self):
        self.t3.direct(self.lead, 'r1', T0 + 10, [60, 90, 120])
        batch, = self.t3.window().multi('direct')
        self.assertEqual((batch['wakeups'], batch['lead_turns'], batch['lead_turns_opened']), (3, 1, 0))
        r = self.t3.report()['trial']
        self.assertEqual(r['lead_wakeups']['direct']['notices'], 3)
        self.assertEqual(r['lead_wakeups']['direct']['lead_turns'], 1)
        self.assertEqual(r['lead_wakeups']['direct']['lead_turns_opened'], 0)
        self.assertEqual(r['multi_worker']['direct']['batches_by_size'], {'3': 1})

    def test_one_notice_for_two_jobs_counts_once_and_delivers_both(self):
        a, _ = self.t3.job(self.lead, 'r1', T0, T0 + 50)
        b, _ = self.t3.job(self.lead, 'r1', T0 + 1, T0 + 60)
        self.t3.notice(self.lead, 'r2', T0 + 63, a, b, opens=True)
        w = self.t3.window()
        batch, = w.multi('direct')
        self.assertEqual((batch['notices'], batch['lead_turns_opened'], batch['missing']), (1, 1, 0))
        self.assertAlmostEqual(batch['elapsed_s'], 63, 2)
        self.assertAlmostEqual(batch['delivery_delay_s'], 3, 2)
        self.assertAlmostEqual(batch['first_result_wait_s'], 13, 2)

    def test_job_started_after_a_result_or_in_another_run_is_not_the_same_batch(self):
        self.t3.direct(self.lead, 'r1', T0, [60, 300])
        self.t3.direct(self.lead, 'r1', T0 + 61, [20])
        self.t3.direct(self.lead, 'r2', T0 + 3, [400])
        r = self.t3.report()
        self.assertEqual(r['trial']['multi_worker']['direct']['jobs'], 2)
        self.assertEqual(r['trial_direct_bypass']['single_job_batches']['direct'], 2)

    def test_random_batches_partition_jobs_and_fully_overlap(self):
        for seed in range(60):
            rng = random.Random(seed)
            with self.subTest(seed=seed), tempfile.TemporaryDirectory() as folder:
                t3, jobs = T3(folder), {}
                leads = [t3.thread(T0) for _ in range(2)]
                for _ in range(rng.randint(1, 25)):
                    a, run = T0 + rng.randint(0, 500), f'r{rng.randint(1, 2)}'
                    b = rng.choice([None, a + rng.randint(1, 300)])
                    lead = rng.choice(leads)
                    jobs[t3.job(lead, run, a, b)[0]] = (lead, run, a, b or float('inf'))
                w = t3.window()
                self.assertEqual(sorted(j for b in w.batches for j in b['sent']), sorted(jobs))
                for b in w.batches:
                    members = [jobs[j] for j in b['sent']]
                    self.assertEqual(len({x[:2] for x in members}), 1)
                    if len(members) > 1:
                        self.assertLessEqual(max(x[2] for x in members) - min(x[2] for x in members), m.SPREAD)
                        self.assertLess(max(x[2] for x in members), min(x[3] for x in members))
                t3.db.close()


class Coordinator(Case):
    def test_batch_wakes_lead_once_and_timings_are_exact(self):
        self.t3.coordinated(self.lead, 'r1', T0, [40, 100, 70])
        w = self.t3.window()
        b, = w.multi('coordinator')
        self.assertEqual((b['jobs'], b['notices'], b['lead_turns'], b['lead_turns_opened']), (3, 1, 1, 1))
        for name, want in dict(elapsed_s=107, delivery_delay_s=5, coordination_overhead_s=7, first_result_wait_s=65).items():
            self.assertAlmostEqual(b[name], want, 2, name)
        r = self.t3.report()
        self.assertEqual(r['trial']['lead_wakeups']['all_routes']['notices'], 1)
        self.assertEqual(r['trial_concerns'], {})

    def test_mixed_routes_and_bypass_denominators(self):
        self.t3.coordinated(self.lead, 'r1', T0, [40, 50])
        self.t3.direct(self.lead, 'r1', T0 + 5, [30, 30, 30])
        self.t3.job(self.lead, 'r1', T0 + 300, T0 + 310, origin='provider_native')
        old = self.t3.thread(T0 - 100)
        self.t3.direct(old, 'r9', T0 + 5, [30])
        b = self.t3.report()['trial_direct_bypass']
        self.assertEqual(b['all_leads']['multi_worker_batches'], {'count': 1, 'of': 2, 'rate': None})
        self.assertEqual(b['all_leads']['new_jobs'], {'count': 4, 'of': 6, 'rate': round(4 / 6, 4)})
        self.assertEqual(b['leads_created_before_trial']['new_jobs']['of'], 1)
        self.assertEqual(b['lead_turns_using_both_routes']['count'], 1)
        self.assertEqual(b['provider_native_jobs'], 1)

    def test_reused_coordinator_splits_workers_by_assignment(self):
        _, child = self.t3.coordinated(self.lead, 'r1', T0, [40, 50])
        row, _ = self.t3.job(self.lead, 'r2', T0 + 200, T0 + 260, provider=m.COORDINATOR, child=child, kind='thread-send')
        for _ in range(3):
            self.t3.job(child, 'c2', T0 + 202, T0 + 250)
        self.t3.notice(self.lead, 'r2', T0 + 260, row)
        r = self.t3.report()['trial']['multi_worker']['coordinator']
        self.assertEqual(r['batches_by_size'], {'2': 1, '3': 1})

    def test_direct_contact_and_early_messages_are_flagged(self):
        _, child = self.t3.coordinated(self.lead, 'r1', T0, [40, 50])
        worker = self.t3.db.execute(f'select child_thread_id from {P}subagents where thread_id=?', (child,)).fetchone()[0]
        self.t3.notice(self.lead, 'r1', T0 + 20, sender=child)
        self.t3.job(self.lead, 'r3', T0 + 90, T0 + 95, child=worker, kind='thread-send')
        r = self.t3.report()
        self.assertEqual(set(r['trial_concerns']), {'early_messages_to_lead', 'lead_contacted_coordinator_worker_directly'})
        self.assertEqual(r['trial']['lead_wakeups']['coordinator']['early_messages'], 1)
        self.assertEqual(r['trial']['multi_worker']['coordinator']['followed_up_within_1h']['count'], 1)


def used(i, o, c, status='complete'):
    return {'usageStatus': status, 'inputTokens': i, 'outputTokens': o, 'cachedInputTokens': c}


class Wakeups(Case):
    def test_early_message_counts_as_a_wake_and_opens_a_turn(self):
        _, child = self.t3.coordinated(self.lead, 'r1', T0, [40, 50], usage=used(1000, 10, 900))
        self.t3.notice(self.lead, 'alert', T0 + 20, sender=child, opens=True, usage=used(500, 5, 400))
        batch, = self.t3.window().multi('coordinator')
        self.assertEqual([batch[k] for k in ('wakeups', 'notices', 'early_messages', 'lead_turns', 'lead_turns_opened')],
                         [2, 1, 1, 2, 2])
        w = self.t3.report()['trial']['lead_wakeups']
        for route in ('coordinator', 'all_routes'):
            self.assertEqual((w[route]['wakeups'], w[route]['lead_turns_opened']), (2, 2))
            # Cached input is a subset, so input stays 1500.
            self.assertEqual(w[route]['opened_turn_tokens']['total_of_complete_turns'],
                             {'input': 1500, 'cached_input': 1300, 'output': 15})
        self.assertEqual(w['direct']['wakeups'], 0)
        self.assertEqual((batch['opened_input_tokens'], batch['opened_cached_input_tokens'],
                          batch['opened_output_tokens']), (1500, 1300, 15))

    def test_incomplete_usage_or_missing_notice_is_not_zero_tokens(self):
        self.t3.coordinated(self.lead, 'r1', T0, [40, 50], usage=used(1000, 10, 900, 'partial'))
        self.t3.job(self.lead, 'r2', T0, T0 + 50, delivery=None)
        self.t3.job(self.lead, 'r2', T0, T0 + 60, delivery=None)
        self.t3.direct(self.lead, 'r3', T0 + 100, [10, 20])
        w = self.t3.window()
        self.assertIsNone(w.multi('coordinator')[0]['opened_input_tokens'])
        self.assertEqual([b['opened_input_tokens'] for b in w.multi('direct')], [None, 0])

    def test_one_run_is_counted_once_and_joined_turns_are_not_opened(self):
        (a, _), (b, _) = (self.t3.job(self.lead, 'r1', T0 + i, T0 + 50) for i in range(2))
        self.t3.notice(self.lead, 'r2', T0 + 50, a, opens=True, usage=used(100, 1, 0))
        self.t3.notice(self.lead, 'r2', T0 + 51, b)
        w = self.t3.report()['trial']['lead_wakeups']['direct']
        self.assertEqual((w['wakeups'], w['lead_turns'], w['lead_turns_opened']), (2, 1, 1))
        self.assertEqual(w['opened_turn_tokens']['total_of_complete_turns']['input'], 100)

    def test_only_complete_usage_is_summed_and_coverage_is_stated(self):
        cases = [used(100, 10, 50), used(9, 9, 9, 'partial'), {'usageStatus': 'unavailable'}, None,
                 {'usageStatus': 'complete', 'inputTokens': 7}, used(8, 8, 8)]
        for i, usage in enumerate(cases):
            j, _ = self.t3.job(self.lead, f'r{i}', T0 + i, T0 + 50)
            self.t3.notice(self.lead, f'o{i}', T0 + 50, j, opens=True, usage=usage, ends=T0 + 2 * DAY if i == 5 else None)
        t = self.t3.report()['trial']['lead_wakeups']['direct']['opened_turn_tokens']
        self.assertEqual(t['usage_status'], {'complete': 1, 'incomplete_fields': 1, 'not_recorded': 1, 'partial': 1,
                                             'unavailable': 1, 'unfinished': 1})
        self.assertEqual(t['coverage'], {'count': 1, 'of': 6, 'rate': round(1 / 6, 4)})
        self.assertEqual(t['total_of_complete_turns'], {'input': 100, 'cached_input': 50, 'output': 10})
        self.assertNotIn('median', t['per_complete_turn']['input'])

    def test_messages_from_unrelated_threads_stay_apart(self):
        self.t3.direct(self.lead, 'r1', T0, [5])
        self.t3.notice(self.lead, 'r1', T0 + 9, sender=self.t3.thread(T0))
        w = self.t3.report()['trial']['lead_wakeups']['all_routes']
        self.assertEqual((w['wakeups'], w['early_messages'], w['messages_from_other_threads']), (1, 0, 1))


class Failures(Case):
    def arm(self, route='coordinator', **k):
        r = self.t3.report(**k)
        return r['trial']['multi_worker'][route], r['trial_concerns']

    def test_failed_worker_keeps_its_denominator(self):
        self.t3.coordinated(self.lead, 'r1', T0, [40, 50, 60, 70, 80], statuses={1: 'failed'})
        arm, flags = self.arm()
        self.assertEqual(arm['failed_jobs'], {'count': 1, 'of': 5, 'rate': .2})
        self.assertEqual(flags['batch_with_failed_worker']['lead_threads'], [self.lead])

    def test_crashed_coordinator_strands_finished_results(self):
        _, child = self.t3.job(self.lead, 'r1', T0, T0 + 30, 'failed', m.COORDINATOR, delivery=None)
        for _ in range(2):
            self.t3.job(child, 'c', T0 + 2, T0 + 60)
        arm, flags = self.arm()
        self.assertEqual((arm['delivery']['missing'], arm['delivery']['stranded_results']), (1, 2))
        self.assertEqual(arm['timed_batches']['count'], 0)
        self.assertLessEqual({'coordinator_failed_or_stopped', 'worker_results_never_delivered', 'missing_notice'}, set(flags))

    def test_grace_starts_when_batch_is_ready(self):
        row, child = self.t3.job(self.lead, 'r1', T0, T0 + 997, provider=m.COORDINATOR)
        self.t3.job(child, 'c', T0 + 2, T0 + 100)
        self.t3.job(child, 'c', T0 + 2, T0 + 995)
        self.t3.notice(self.lead, 'r2', T0 + 1001, row)
        for cutoff in (996, 1000, 1002):
            arm, flags = self.arm(end=T0 + cutoff)
            self.assertEqual((arm['delivery']['missing'], arm['delivery']['stranded_results']), (0, 0))
            self.assertNotIn('worker_results_never_delivered', flags)

    def test_overdue_batch_still_counts_every_held_result(self):
        _, child = self.t3.job(self.lead, 'r1', T0, provider=m.COORDINATOR)
        self.t3.job(child, 'c', T0 + 2, T0 + 100)
        self.t3.job(child, 'c', T0 + 2, T0 + 995)
        arm, flags = self.arm(end=T0 + 995 + m.GRACE + 1)
        self.assertEqual(arm['delivery']['stranded_results'], 2)
        self.assertIn('worker_results_never_delivered', flags)

    def test_notice_before_last_worker_is_premature_and_untimed(self):
        row, child = self.t3.job(self.lead, 'r1', T0, T0 + 30, provider=m.COORDINATOR)
        self.t3.job(child, 'c', T0 + 2, T0 + 20)
        self.t3.job(child, 'c', T0 + 2, T0 + 90)
        self.t3.notice(self.lead, 'r1', T0 + 30, row)
        arm, flags = self.arm()
        self.assertEqual((arm['delivery']['premature_batches'], arm['timed_batches']['count']), (1, 0))
        self.assertIn('notice_before_all_workers_finished', flags)

    def test_duplicate_missing_and_read_in_turn_stay_distinct(self):
        twice, _ = self.t3.job(self.lead, 'r1', T0, T0 + 30)
        self.t3.job(self.lead, 'r1', T0 + 1, T0 + 30, delivery=None)
        self.t3.job(self.lead, 'r1', T0 + 2, T0 + 30)
        self.t3.job(self.lead, 'r1', T0 + 3, T0 + 30, 'interrupted', delivery='disposed')
        self.t3.notice(self.lead, 'r1', T0 + 30, twice)
        self.t3.notice(self.lead, 'r1', T0 + 40, twice)
        d = self.arm('direct')[0]['delivery']
        self.assertEqual((d['duplicate'], d['missing'], d['read_in_turn']), (1, 1, 1))

    def test_window_end_hides_later_results(self):
        self.t3.direct(self.lead, 'r1', T0, [60, 600])
        early = self.arm('direct', end=T0 + 300)[0]
        self.assertEqual(early['job_outcomes'], {'completed': 1, 'unfinished': 1})
        self.assertEqual((early['timed_batches']['count'], early['delivery']['missing']), (0, 0))
        self.assertEqual(self.arm('direct')[0]['timed_batches']['count'], 1)

    def test_coordinator_that_launched_nobody(self):
        row, _ = self.t3.job(self.lead, 'r1', T0, T0 + 30, provider=m.COORDINATOR)
        self.t3.notice(self.lead, 'r1', T0 + 30, row)
        arm, flags = self.arm()
        self.assertEqual(arm, {'batches': 0})
        self.assertEqual(set(flags), {'coordinator_without_workers'})


class AsOf(Case):
    """Evidence recorded after a window ends must not repair that window."""

    def delivery(self, end=T0 + 300):
        batch = self.t3.report(end=end)['trial']['multi_worker']['direct']
        return {k: batch['delivery'][k] for k in ('missing', 'unknown', 'read_in_turn')}, batch['untimed_by_reason']

    def pair(self, **k):
        return [self.t3.job(self.lead, 'r1', T0 + i, T0 + 30, **k)[0] for i in range(2)]

    def test_notice_after_the_window_leaves_the_result_missing(self):
        for j in self.pair(updated=T0 + 900):
            self.t3.notice(self.lead, 'r2', T0 + 900, j)
        self.assertEqual(self.delivery(), ({'missing': 2, 'unknown': 0, 'read_in_turn': 0}, {'missing_notice': 1}))
        self.assertEqual(self.delivery(T0 + DAY), ({'missing': 0, 'unknown': 0, 'read_in_turn': 0}, {}))

    def test_later_acknowledgement_without_notice_is_unknown(self):
        self.pair(updated=T0 + 900)
        self.assertEqual(self.delivery(), ({'missing': 0, 'unknown': 2, 'read_in_turn': 0}, {'unknown_delivery': 1}))
        self.assertEqual(self.delivery(T0 + DAY), ({'missing': 0, 'unknown': 0, 'read_in_turn': 2}, {'read_in_turn': 1}))

    def test_never_delivered_is_missing_even_if_the_record_changed_later(self):
        self.pair(updated=T0 + 900, delivery=None)
        self.assertEqual(self.delivery()[0], {'missing': 2, 'unknown': 0, 'read_in_turn': 0})

    def test_delivered_state_without_a_notice_is_unknown(self):
        self.pair(delivery='delivered')
        self.assertEqual(self.delivery()[0], {'missing': 0, 'unknown': 2, 'read_in_turn': 0})

    def test_baseline_gap_survives_a_notice_in_the_trial(self):
        for i in range(2):
            j, _ = self.t3.job(self.lead, 'r1', T0 - 500 + i, T0 - 400, updated=T0 + 50)
            self.t3.notice(self.lead, 'r2', T0 + 50, j)
        self.assertEqual(self.t3.report()['baseline']['multi_worker']['direct']['delivery']['missing'], 2)


class Retry(Case):
    def test_status_check_does_not_hide_a_later_alert(self):
        _, child = self.t3.coordinated(self.lead, 'r1', T0, [40, 193], usage=used(100, 1, 0))
        self.t3.job(self.lead, 'r2', T0 + 80, T0 + 81, provider=m.COORDINATOR, child=child, kind='thread-send')
        self.t3.notice(self.lead, 'alert', T0 + 120, sender=child, opens=True, usage=used(50, 1, 0))
        window = self.t3.window()
        b, = window.multi('coordinator')
        self.assertEqual(window.coordinator_followups, 1)
        self.assertEqual((b['early_messages'], b['wakeups'], b['lead_turns'], b['lead_turns_opened']), (1, 2, 2, 2))
        self.assertEqual(b['opened_input_tokens'], 150)

    def test_failure_notice_is_not_delivery(self):
        for state in ('failed', 'cancelled', 'interrupted'):
            with self.subTest(state=state):
                lead = self.t3.thread(T0)
                row, child = self.t3.job(lead, 'r1', T0, T0 + 90, state, m.COORDINATOR)
                for _ in range(2):
                    self.t3.job(child, 'c', T0 + 2, T0 + 60)
                self.t3.notice(lead, 'r2', T0 + 90, row, opens=True, usage=used(100, 1, 0))
                b, = (b for b in self.t3.window().multi('coordinator') if b['lead'] == lead)
                self.assertEqual((b['stranded'], b['untimed'], b['notices'], b['premature']), (2, 'coordinator_failed', 1, False))
                for k in ('elapsed_s', 'delivery_delay_s', 'first_result_wait_s', 'opened_input_tokens'):
                    self.assertIsNone(b[k], k)
        r = self.t3.report()
        arm = r['trial']['multi_worker']['coordinator']
        self.assertEqual((arm['delivery']['stranded_results'], arm['delivery']['failed_coordinator_batches']), (6, 3))
        self.assertEqual(arm['timed_batches']['count'], 0)
        self.assertEqual(r['trial_concerns']['worker_results_at_risk_after_coordinator_failure']['count'], 3)
        self.assertNotIn('worker_results_never_delivered', r['trial_concerns'])

    def test_early_messages_belong_to_one_assignment(self):
        for state, b in (('interrupted', T0 + 100), ('running', None)):
            with self.subTest(state=state):
                lead = self.t3.thread(T0)
                _, child = self.t3.job(lead, 'r1', T0, b, state, m.COORDINATOR)
                for _ in range(2):
                    self.t3.job(child, 'c', T0 + 2, T0 + 400)
                self.t3.notice(lead, 'r1', T0 + 50, sender=child)
                self.t3.job(lead, 'r2', T0 + 120, T0 + 500, provider=m.COORDINATOR, child=child, kind='thread-send')
                for _ in range(2):
                    self.t3.job(child, 'c2', T0 + 122, T0 + 400)
                self.t3.notice(lead, 'r2', T0 + 120, sender=child)  # exactly at the retry
                self.t3.notice(lead, 'r2', T0 + 130, sender=child)
                self.assertEqual([b['early_messages'] for b in self.t3.window().multi('coordinator') if b['lead'] == lead], [1, 2])


class Linked(Case):
    """Workers on another T3 machine have no child_thread_id."""

    def coordinated(self, at=T0):
        row, child = self.t3.job(self.lead, 'r1', at, at + 100, provider=m.COORDINATOR)
        self.t3.job(child, 'c', at + 2, at + 80, linked='far-1')
        self.t3.job(child, 'c', at + 2, at + 90)
        self.t3.notice(self.lead, 'r2', at + 100, row)

    def test_followup_and_direct_contact_are_seen(self):
        self.coordinated()
        self.t3.job(self.lead, 'r3', T0 + 200, T0 + 210, linked='far-1', kind='remote-followup')
        r = self.t3.report()
        arm = r['trial']['multi_worker']['coordinator']
        self.assertEqual(arm['followed_up_within_1h']['count'], 1)
        self.assertEqual(arm['batches_by_worker_location'], {'mixed': 1})
        self.assertEqual(arm['early_messages_lower_bound_batches'], 1)
        self.assertEqual(r['trial']['linked_workers'], {'assignments': 2, 'without_thread_id': 0})
        self.assertEqual(r['trial']['jobs']['direct_followups'], 1)
        self.assertEqual(r['trial_concerns']['lead_contacted_coordinator_worker_directly']['count'], 1)

    def test_contact_with_a_worker_from_before_the_trial_is_seen(self):
        self.coordinated(T0 - 1000)
        self.t3.job(self.lead, 'r3', T0 + 200, T0 + 210, linked='far-1', kind='remote-followup')
        self.assertIn('lead_contacted_coordinator_worker_directly', self.t3.report()['trial_concerns'])

    def test_contact_with_an_unrelated_linked_worker_is_not_flagged(self):
        self.coordinated()
        self.t3.job(self.lead, 'r3', T0 + 200, T0 + 210, linked='far-2', kind='remote-followup')
        self.assertEqual(self.t3.report()['trial_concerns'], {})

    def test_message_is_matched_when_t3_records_its_sender(self):
        self.t3.direct(self.lead, 'r1', T0, [60, 90], linked=2)
        self.t3.notice(self.lead, 'r1', T0 + 20, sender='r1-far-0')
        r = self.t3.report()['trial']
        self.assertEqual(r['lead_wakeups']['direct']['early_messages'], 1)
        self.assertEqual(r['lead_wakeups']['all_routes']['messages_from_other_threads'], 0)
        self.assertEqual(self.t3.window().multi('direct')[0]['early_messages'], 1)

    def test_worker_without_any_thread_id_is_qualified_not_guessed(self):
        self.t3.direct(self.lead, 'r1', T0, [60, 90], linked=2)
        self.t3.db.execute(f"update {P}subagents set payload_json='{{}}' where payload_json like '%far-0%'")
        r = self.t3.report()['trial']
        self.assertEqual(r['linked_workers'], {'assignments': 2, 'without_thread_id': 1})
        self.assertEqual(r['multi_worker']['direct']['batches_by_worker_location'], {'linked': 1})
        self.assertEqual(r['multi_worker']['direct']['followed_up_within_1h']['of'], 0)


class Comparison(Case):
    def test_only_groups_of_the_same_size_model_and_location_are_alike(self):
        def baseline(n, model, linked):
            for _ in range(3):
                lead, run = self.t3.thread(T0 - 5000), self.t3.id('run')
                if model:
                    self.t3.model(lead, run, model)
                self.t3.direct(lead, run, T0 - 4000, [100] * n, linked=linked)
        self.t3.model(self.lead, 'r1')
        self.t3.coordinated(self.lead, 'r1', T0, [100] * 6)
        alike = lambda: self.t3.report()['matched']['against_baseline_direct']['like_for_like']['matched']
        for n, model, linked in [(5, 'astra', 0), (7, 'astra', 0), (6, 'opus', 0), (6, None, 0), (6, 'astra', 6), (6, 'astra', 1)]:
            baseline(n, model, linked)
            self.assertEqual(alike(), 0, (n, model, linked))
        baseline(6, 'astra', 0)
        self.assertEqual(alike(), 1)

    def test_unknown_model_never_matches_itself(self):
        for i in range(3):
            self.t3.direct(self.t3.thread(T0 - 5000), f'b{i}', T0 - 4000, [100, 100])
        self.t3.coordinated(self.lead, 'r1', T0, [100, 100])
        tiers = self.t3.report()['matched']['against_baseline_direct']
        self.assertEqual((tiers['like_for_like']['matched'], tiers['same_size']['matched']), (0, 1))

    def test_jobs_far_apart_in_a_long_run_are_split(self):
        for at in (0, m.SPREAD, m.SPREAD + 1, m.SPREAD + 20):
            self.t3.job(self.lead, 'r1', T0 + at, T0 + 3000)
        self.assertEqual([len(b['sent']) for b in self.t3.window().multi('direct')], [2, 2])

    def test_groups_over_eight_are_counted_but_not_compared(self):
        self.t3.direct(self.lead, 'r1', T0, [60] * 8)
        self.t3.direct(self.lead, 'r2', T0, [60] * 9)
        arm = self.t3.report()['trial']['multi_worker']['direct']
        self.assertEqual((arm['batches_by_size'], arm['larger_groups_excluded']), ({'8': 1}, 1))

    def test_groups_the_lead_waited_for_are_disclosed_as_untimed(self):
        self.t3.direct(self.lead, 'r1', T0, [60, 70])
        for i in range(2):
            self.t3.job(self.lead, 'r2', T0 + i, T0 + 50)
        arm = self.t3.report()['trial']['multi_worker']['direct']
        self.assertEqual((arm['timed_batches']['count'], arm['untimed_by_reason']), (1, {'read_in_turn': 1}))

    def test_selection_is_per_dispatch_even_when_the_same_lead_switches_models(self):
        for run, model in [('one', 'astra'), ('two', 'neon'), ('three', 'opus')]:
            self.t3.add(P + 'runs', run, self.lead, m.iso(T0 - 10),
                        json.dumps({'modelSelection': {'model': model}}))
        self.t3.coordinated(self.lead, 'one', T0 + 10, [10, 20])
        self.t3.direct(self.lead, 'two', T0 + 50, [10, 20])
        self.t3.direct(self.lead, 'three', T0 + 100, [10])
        self.t3.direct(self.lead, 'three', T0 + 200, [30] * 9)
        self.assertEqual(self.t3.report()['trial_direct_bypass']['by_lead_model'],
                         {'astra': {'direct': 0, 'coordinator': 1}, 'neon': {'direct': 1, 'coordinator': 0}})

    def fill(self, trials):
        for i in range(6):
            lead = self.t3.thread(T0 - 5000)
            self.t3.model(lead, f'b{i}')
            self.t3.direct(lead, f'b{i}', T0 - 4000 + i, [100, 200])
        for i in range(trials):
            lead = self.t3.thread(T0)
            self.t3.model(lead, f't{i}')
            self.t3.coordinated(lead, f't{i}', T0 + 100 * i, [100, 200])

    def test_matched_difference(self):
        self.fill(6)
        r = self.t3.report()
        self.assertEqual(r['verdict'], {'status': 'descriptive_only', 'reasons': [], 'warnings': []})
        tiers = r['matched']['against_baseline_direct']
        self.assertEqual(tiers['same_lead_and_size'], {'matched': 0, 'of_coordinator_batches': 6})
        d = tiers['same_project_and_size']['difference']
        self.assertEqual(d['notices']['median'], -1)
        self.assertAlmostEqual(d['elapsed_s']['median'], 7, 2)

    def test_sparse_trial_abstains_with_no_numbers(self):
        self.fill(4)
        r = self.t3.report()
        self.assertEqual(r['verdict']['status'], 'abstain')
        d = r['matched']['against_baseline_direct']['same_size']['difference']
        self.assertTrue(all(v['status'] == 'insufficient' and 'median' not in v for v in d.values()))
        self.assertEqual(r['billed_cost'], {'status': 'unavailable'})

    def test_seven_day_boundary(self):
        self.t3.direct(self.lead, 'old', T0 - 7 * DAY - 1, [5])
        self.t3.direct(self.lead, 'in', T0 - 7 * DAY, [5])
        self.t3.direct(self.lead, 'trial', T0, [5])
        r = self.t3.report()
        self.assertEqual([r[k]['jobs']['direct_new'] for k in ('baseline', 'trial')], [1, 1])


class Safety(Case):
    def test_pause_excludes_direct_launches_but_keeps_prior_work(self):
        file = self.t3.path.with_name("trial.json")
        file.write_text(json.dumps(dict(activated_at=m.iso(T0), pauses=[
            dict(paused_at=m.iso(T0 + 10), resumed_at=m.iso(T0 + 80))])))
        self.t3.coordinated(self.lead, 'r1', T0, [30, 50])
        self.t3.direct(self.lead, 'r2', T0 + 10, [20, 30])
        self.t3.direct(self.lead, 'r3', T0 + 80, [10, 20])
        trial = self.t3.report(pauses=m.pause_windows(file, T0))['trial']
        self.assertEqual(trial['excluded']['new_direct_jobs_during_pause'], 2)
        self.assertEqual(trial['jobs']['direct_new'], 2)
        self.assertEqual(trial['multi_worker']['coordinator']['timed_batches']['count'], 1)
        with self.assertRaises(m.Bad):
            m.pause_windows(file, T0 + 1)

    def test_exclusions_are_counted(self):
        for t in (self.t3.thread(T0, project='scratch'), self.t3.thread(T0, title='Routing check opus'), self.lead):
            self.t3.coordinated(t, 'r', T0, [10, 20])
        r = self.t3.report()['trial']
        self.assertEqual(r['multi_worker']['coordinator']['batches'], 1)
        self.assertEqual(r['excluded'], {'coordinator_jobs': 2, 'jobs': 2, 'leads_scratch': 1, 'leads_synthetic_title': 1})
        self.assertEqual(self.t3.report(skip=[self.lead])['trial']['multi_worker']['coordinator'], {'batches': 0})

    def test_cli_is_private_repeatable_and_read_only(self):
        self.t3.coordinated(self.lead, 'r1', T0, [10, 20], statuses={0: 'failed'})
        self.t3.db.commit()
        digest = lambda: hashlib.sha256(self.t3.path.read_bytes()).hexdigest()
        before, outs = digest(), []
        for _ in range(2):
            with contextlib.redirect_stdout(io.StringIO()) as out:
                self.assertEqual(m.main(['--start', m.iso(T0), '--end', m.iso(T0 + DAY), '--db', str(self.t3.path)]), 0)
            outs.append(out.getvalue())
        self.assertEqual(outs[0], outs[1])
        self.assertEqual(json.loads(outs[0])['trial']['multi_worker']['coordinator']['batches'], 1)
        self.assertNotIn(SECRET, outs[0])
        self.assertEqual(before, digest())
        with contextlib.closing(m.connect(self.t3.path)) as db, self.assertRaises(sqlite3.OperationalError):
            db.execute(f'delete from {P}runs')

    def test_bad_input_exits_2(self):
        good = ['--db', str(self.t3.path)]
        for args in (['--start', '2026-03-10T00:00:00', *good], ['--start', 'soon', *good],
                     ['--start', '2026-03-10T00:00:00Z', '--end', '2026-03-09T00:00:00Z', *good],
                     ['--start', '2026-03-10T00:00:00Z', '--end', '2999-01-01T00:00:00Z', *good],
                     ['--start', '2026-03-10T00:00:00Z', '--db', '/nonexistent.sqlite']):
            with self.subTest(args=args), contextlib.redirect_stderr(io.StringIO()) as err:
                self.assertEqual(m.main(args), 2)
                self.assertIn('measure:', err.getvalue())


if __name__ == '__main__':
    unittest.main()
