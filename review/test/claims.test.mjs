import assert from 'node:assert/strict';
import test from 'node:test';
import { acquire, lastTurn } from '../lib/jobs.mjs';

/**
 * Tries every order of file operations for several workers on the real claim code.
 * A worker claims, runs, saves and ends. One worker can die at any point after its claim.
 */
function explore({ workers, crashes, claimCode = acquire, limit = 400_000 }) {
  const seen = new Set();
  const ends = { orders: 0, ran: new Set(), crashed: 0 };
  const build = (path) => {
    const files = new Map();
    const store = {
      list: () => [...files.keys()].map((name) => `${name}.json`),
      read: (name) => files.get(name) ?? null,
      create: (name, value) => !files.has(name) && Boolean(files.set(name, value)),
      alive: (claim) => (actors[claim.id].phase === 'gone' ? 'dead' : 'alive'),
    };
    const actors = Array.from({ length: workers }, (_, id) => ({ id, phase: 'claiming', trace: [], steps: claimCode({ id }, () => ({ state: 'reused' })) }));
    for (const actor of actors) actor.next = actor.steps.next();
    const model = { files, actors, crashes: 0, runs: 0 };
    for (const move of path) apply(model, store, move);
    return model;
  };
  const apply = (model, store, [id, move]) => {
    const actor = model.actors[id];
    if (move === 'die') {
      actor.phase = 'gone';
      model.crashes += 1;
    } else if (actor.phase === 'claiming') {
      const value = store[actor.next.value[0]](...actor.next.value.slice(1));
      actor.trace.push(JSON.stringify(value));
      actor.next = actor.steps.next(value);
      if (actor.next.done) {
        actor.outcome = actor.next.value.state;
        actor.turn = actor.next.value.turn;
        actor.phase = actor.outcome === 'claimed' ? 'running' : 'gone';
        if (actor.phase === 'running') {
          model.runs += 1;
          assert.equal(model.actors.filter((other) => other.phase === 'running').length, 1, 'two workers run the same check');
          assert.equal([...model.files.keys()].some((name) => name.endsWith('.result')), false, 'a finished check runs again');
        }
      }
    } else if (actor.phase === 'running') {
      assert.equal(store.create(`${actor.turn}.result`, { by: id }), true, 'two workers save one result');
      actor.phase = 'saved';
    } else actor.phase = 'gone';
  };
  const queue = [[]];
  while (queue.length) {
    const path = queue.pop();
    const model = build(path);
    const state = JSON.stringify([[...model.files], model.crashes, model.actors.map(({ phase, trace, outcome }) => [phase, trace, outcome])]);
    if (seen.has(state)) continue;
    seen.add(state);
    assert.ok(seen.size < limit, 'the model is larger than its limit');
    const active = model.actors.filter((actor) => actor.phase !== 'gone');
    if (!active.length) {
      ends.orders += 1;
      ends.ran.add(model.runs);
      ends.crashed += model.crashes;
      const finished = [...model.files.keys()].some((name) => name.endsWith('.result'));
      assert.ok(finished || model.crashes > 0, 'nobody ran the check');
      continue;
    }
    for (const actor of active) {
      queue.push([...path, [actor.id, 'go']]);
      if (model.crashes < crashes && actor.phase === 'running') queue.push([...path, [actor.id, 'die']]);
    }
  }
  return { ...ends, states: seen.size };
}

test('no order of two or three workers runs a check twice at once, or again after a result', () => {
  for (const [workers, crashes] of [[2, 0], [2, 1], [3, 0], [3, 1]]) {
    const result = explore({ workers, crashes });
    assert.ok(result.orders > 0);
    if (!crashes) assert.deepEqual([...result.ran], [1]);
    else assert.ok(result.ran.has(2), 'after a crash, another worker can take over');
  }
});

/**
 * One machine reserves work for another. Its answer, a release and a new worker can come in any order.
 * Each party reads first and writes later, as separate commands do. Returns every end state.
 */
function reserve({ endOf = (store, turn, kind) => store.create(`${turn}.result`, { state: kind }), readState = lastTurn }) {
  const seen = new Set();
  const ends = new Set();
  const build = (path) => {
    const files = new Map([['1.claim', { worker: 'wsl' }]]);
    const store = { list: () => [...files.keys()].map((name) => `${name}.json`), read: (name) => files.get(name) ?? null, create: (name, value) => !files.has(name) && Boolean(files.set(name, value)), alive: () => 'reported elsewhere' };
    const parties = {
      finish: { steps: ['read', 'write'] }, release: { steps: ['read', 'write'] },
      worker: { code: acquire({ worker: 'mac' }, () => ({ state: 'reused' })) },
    };
    parties.worker.next = parties.worker.code.next();
    for (const name of path) {
      const party = parties[name];
      if (party.code) party.next = party.code.next(store[party.next.value[0]](...party.next.value.slice(1)));
      else if (party.steps.shift() === 'read') party.stop = Boolean(store.read('1.result'));
      else if (!party.stop) party.won = endOf(store, 1, name === 'finish' ? 'finished' : 'released');
    }
    return { files, store, parties };
  };
  const queue = [[]];
  while (queue.length) {
    const path = queue.pop();
    const { files, store, parties } = build(path);
    const state = JSON.stringify([[...files], parties.finish, parties.release, path.filter((name) => name === 'worker').length, parties.worker.next]);
    if (seen.has(state)) continue;
    seen.add(state);
    const open = [...['finish', 'release'].filter((name) => parties[name].steps.length), ...(parties.worker.next.done ? [] : ['worker'])];
    for (const name of open) queue.push([...path, name]);
    if (open.length) continue;
    assert.equal([parties.finish, parties.release].filter((party) => party.won).length, 1, `one end for one turn: ${path}`);
    // What a person reads and what the next worker does must agree.
    const shown = readState(store);
    const again = acquire({ worker: 'next' }, () => ({ state: 'reused' }));
    let step = again.next();
    while (!step.done) step = again.next(store[step.value[0]](...step.value.slice(1)));
    assert.equal(step.value.state, !shown ? 'claimed' : shown.result ? 'reused' : 'running', `status and run agree: ${path}`);
    ends.add(`${parties.finish.won ? 'finished' : 'released'}, ${parties.worker.next.value.state}`);
  }
  return ends;
}

test('an answer and a release of the same reservation have one winner, and every reader agrees on it', () => {
  assert.deepEqual([...reserve({})].sort(), ['finished, reused', 'finished, running', 'released, claimed', 'released, running']);
  // Two files for two ends let both win.
  const twoFiles = { endOf: (store, turn, kind) => store.create(`${turn}.${kind === 'finished' ? 'result' : 'released'}`, { state: kind }) };
  assert.throws(() => reserve(twoFiles), /one end for one turn/);
  assert.throws(() => reserve({ readState: (store) => ({ result: store.read('1.result') }) }), /status and run agree/, 'a reader that ignores the release disagrees');
});

test('the model finds the faults that it is there to find', () => {
  // Without the second read, a worker repeats a check whose owner finished in between.
  function* noSecondRead(claim, reuse) {
    const steps = acquire(claim, reuse);
    let step = steps.next();
    let dead = false;
    while (!step.done) {
      const value = dead && step.value[0] === 'read' ? null : yield step.value;
      dead = step.value[0] === 'alive' && value === 'dead';
      step = steps.next(value);
    }
    return step.value;
  }
  assert.throws(() => explore({ workers: 2, crashes: 0, claimCode: noSecondRead }), /finished check runs again/);
  // Without an exclusive create, two workers own one turn.
  function* noExclusive(claim, reuse) {
    const steps = acquire(claim, reuse);
    let step = steps.next();
    while (!step.done) {
      const value = yield step.value;
      step = steps.next(step.value[0] === 'create' ? true : value);
    }
    return step.value;
  }
  assert.throws(() => explore({ workers: 2, crashes: 0, claimCode: noExclusive }), /two workers|runs again/);
});
