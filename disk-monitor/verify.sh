#!/bin/bash
# Synthetic end-to-end test of `lookout-disk --simulate`.
# Usage: ./verify.sh [--only rules|input|generated] [/absolute/path/to/lookout-disk] [SEED]
# The binary runs in a macOS sandbox: no network, and no writes outside a temporary directory.
here=$(cd "$(dirname "$0")" && pwd)
only=all
if [ "${1:-}" = --only ]; then only=${2:-}; shift 2 || exit 2; fi
case $only in all|rules|input|generated) ;; *) echo 'use --only rules, input or generated' >&2; exit 2 ;; esac
exec python3 -I - "${1:-$here/lookout-disk}" "${2:-20261225}" "$only" <<'PY'
import hashlib, json, os, random, shutil, subprocess, sys, tempfile

BIN, SEED, ONLY = os.path.abspath(sys.argv[1]), int(sys.argv[2]), sys.argv[3]
if not os.access(BIN, os.X_OK):
    sys.exit(f"not executable: {BIN}")
GB, DAY, T0 = 10**9, 86400, 1_800_000_000
ROOT = os.path.realpath(tempfile.mkdtemp(prefix="lookout-disk."))
HOME = os.path.join(ROOT, "home")
os.mkdir(HOME)
SANDBOX = "/usr/bin/sandbox-exec"
PROFILE = f'''(version 1)(allow default)(deny network*)(deny process-exec (literal "/usr/bin/osascript"))
(deny file-write*)(allow file-write* (subpath "{ROOT}") (literal "/dev/null"))'''
passed, failures, runs = 0, [], 0


def check(label, ok, detail=""):
    global passed
    if ok:
        passed += 1
    else:
        failures.append(label)
        print(f"FAIL: {label}{': ' if detail else ''}{detail}", file=sys.stderr)


def path(name, content):
    p = os.path.join(ROOT, name)
    with open(p, "wb") as f:
        f.write(content if isinstance(content, bytes) else json.dumps(content).encode())
    return p


def tree():
    out = {}
    for d, dirs, files in os.walk(ROOT):
        for n in dirs + files:
            p = os.path.join(d, n)
            data = open(p, "rb").read() if os.path.isfile(p) else b""
            out[p] = (hashlib.sha256(data).hexdigest(), os.stat(p).st_mtime_ns)
    return out


def execute(*args):
    """Run the binary once; every run must leave the files unchanged."""
    global runs
    runs += 1
    before = tree()
    cmd = ([SANDBOX, "-p", PROFILE] if os.path.exists(SANDBOX) else []) + [BIN, *args]
    r = subprocess.run(cmd, cwd=HOME, env={"HOME": HOME, "PATH": "/usr/bin:/bin", "TMPDIR": ROOT},
                       stdin=subprocess.DEVNULL, capture_output=True, timeout=10)
    after = tree()
    changed = [os.path.relpath(p, ROOT) for p in before.keys() | after.keys() if before.get(p) != after.get(p)]
    if changed:
        raise AssertionError(f"the run wrote, changed or removed {changed}")
    return r


def is_uint(x):
    return type(x) is int and x >= 0


def shape(r):
    """Return the report, or raise if a required field is absent or has the wrong type."""
    assert r.returncode == 0, f"exit {r.returncode}: {r.stderr[:300]!r}"
    try:
        o = json.loads(r.stdout)
    except ValueError:
        raise AssertionError(f"stdout is not one JSON value: {r.stdout[:300]!r}")
    assert isinstance(o, dict), "report is not an object"
    assert is_uint(o.get("now")) and is_uint(o.get("free")), "now and free must be unsigned integers"
    assert "total" in o and (o["total"] is None or is_uint(o["total"])), "total must be null or an unsigned integer"
    assert o.get("level") in ("ok", "warning", "critical"), f"level {o.get('level')!r}"
    assert type(o.get("scan")) is bool and type(o.get("spike")) is bool, "scan and spike must be booleans"
    assert isinstance(o.get("alerts"), list) and all(isinstance(a, str) and a for a in o["alerts"]), "alerts"
    assert isinstance(o.get("items"), list), "items"
    for i in o["items"]:
        assert isinstance(i, dict) and isinstance(i.get("name"), str) and isinstance(i.get("reason"), str), f"item {i}"
        assert i.get("status") in ("ok", "unavailable", "missing"), f"item status {i}"
        assert is_uint(i.get("bytes")) and is_uint(i.get("growth")), f"item numbers {i}"
        assert type(i.get("comparable")) is bool, f"item comparable {i}"
    return o


def report(now, free, items=(), prev=None, total=None):
    """Without a total, the input has no such field."""
    size = {} if total is None else {"total": total}
    args = [path("input.json", {"now": now, "free": free, **size, "items": list(items)})]
    if prev is not None:
        args.append(path("previous.json", prev))
    return shape(execute("--simulate", *args))


def item(name, size, status="ok", reason=""):
    return {"name": name, "bytes": size, "status": status, "reason": reason}


def limits(free, total):
    """Warning and critical limits: 10% and 5% of a known size, at most 200 GB and 100 GB."""
    if not total or total < free:
        return 200 * GB, 100 * GB
    return min(200 * GB, total // 10), min(100 * GB, total // 20)


def level(free, total=None):
    warning, critical = limits(free, total)
    return "critical" if free < critical else "warning" if free < warning else "ok"


RANK = {"ok": 0, "warning": 1, "critical": 2}


def judge(o, now, free, items, prev, last_scan, total=None):
    """Compare one report with the written rules. `last_scan` is tracked here, not read from the report."""
    def eq(name, got, want):
        assert got == want, f"{name}: want {want!r}, got {got!r}"
    eq("now", o["now"], now)
    eq("free", o["free"], free)
    eq("total", o["total"], total)
    eq("level", o["level"], level(free, total))
    spike = prev is not None and now - prev["now"] <= 900 and prev["free"] - free >= 10 * GB
    old = level(prev["free"], prev.get("total")) if prev else "ok"
    worse = RANK[level(free, total)] > RANK[old]
    scan = prev is None or now - last_scan >= DAY or spike or worse
    eq("spike", o["spike"], spike)
    eq("scan", o["scan"], scan)
    before = {i["name"]: i for i in prev["items"]} if prev else {}
    grown = [i["name"] for i in items if scan and i["status"] == "ok" and i["name"] in before
             and before[i["name"]]["status"] == "ok" and i["bytes"] - before[i["name"]]["bytes"] >= 5 * GB]
    # One alert for each grown item, plus one or two for worse pressure and a new spike.
    events = int(worse) + int(spike and not (prev and prev["spike"]))
    recovered = old != "ok" and level(free, total) == "ok"  # A recovery notice is optional.
    low, high = len(grown) + min(events, 1), len(grown) + events + recovered
    assert low <= len(o["alerts"]) <= high, f"alerts: want {low} to {high}, grown {grown}, got {o['alerts']}"
    if worse:
        gb = -(-limits(free, total)[level(free, total) == "critical"] // GB)
        assert f"Less than {gb} GB free." in o["alerts"], f"no alert names the {gb} GB limit: {o['alerts']}"
    for name in grown:
        eq(f"alerts that name {name!r}", sum(name in a for a in o["alerts"]), 1)
    if not scan:
        eq("kept items", o["items"], prev["items"])
        return False
    eq("item names", sorted(i["name"] for i in o["items"]), sorted(i["name"] for i in items))
    got = {i["name"]: i for i in o["items"]}
    for i in items:
        g, b = got[i["name"]], before.get(i["name"])
        eq(f"{i['name']!r} status", g["status"], i["status"])
        eq(f"{i['name']!r} reason", g["reason"], i["reason"])
        both = i["status"] == "ok" and b is not None and b["status"] == "ok"
        if i["status"] == "ok":
            eq(f"{i['name']!r} bytes", g["bytes"], i["bytes"])
        eq(f"{i['name']!r} comparable", g["comparable"], both)
        eq(f"{i['name']!r} growth", g["growth"], max(0, i["bytes"] - b["bytes"]) if both else 0)
    return True


def replay(steps, start=T0):
    """Feed each full report into the next run. A step is (seconds later, free, items[, total]). Return (reports, error)."""
    now, prev, last, out = start, None, None, []
    for n, (dt, free, items, *size) in enumerate(steps):
        now += dt
        total = size[0] if size else None
        try:
            o = report(now, free, items, prev, total)
            if judge(o, now, free, items, prev, last, total):
                last = now
        except (AssertionError, subprocess.TimeoutExpired) as e:
            return out, f"step {n + 1}: {e}"
        out.append(o)
        prev = o
    return out, None


def story(label, *steps, start=T0):
    out, error = replay(steps, start)
    check(label, error is None, error or "")
    return out


def main():
    if ONLY in ("all", "rules"):
        rules()
    if ONLY in ("all", "input"):
        refused()
        broken_previous(report(T0, 900 * GB, [item("Library", 50 * GB)]))
    if ONLY in ("all", "generated"):
        generated()


def rules():
    a, b = [item("Library", 50 * GB)], [item("Library", 70 * GB)]
    # Pressure limits.
    for free in (0, 100 * GB - 1, 100 * GB, 200 * GB - 1, 200 * GB, 500 * GB, 2**63 - 1):
        story(f"first run at {free} bytes", (0, free, a))
    # Limits that follow the volume size. Free space can be no more than a real size.
    for total in (GB, 128 * GB, 256 * GB, 500 * GB, 994_610_155_520, 2000 * GB - 1, 2000 * GB, 8000 * GB):
        for limit in limits(0, total):
            for free in (limit - 1, limit):
                story(f"{free} bytes free of {total}", (0, free, a, total))
    for total in (0, 1, 150 * GB - 1):
        story(f"an impossible size of {total} bytes keeps the full limits", (0, 150 * GB, a, total))
    story("a small disk warns once at each limit", (0, 100 * GB, a, 256 * GB), *[(3600, 25 * GB, a, 256 * GB)] * 2,
          *[(3600, 12 * GB, a, 256 * GB)] * 2, (3600, 100 * GB, a, 256 * GB))
    # The first run after an upgrade reads a report without a size. Lower limits must not cause an alert.
    for free in (50 * GB, 150 * GB, 300 * GB):
        old = report(T0, free, a)
        del old["total"]
        try:
            judge(report(T0 + 300, free, b, old, 500 * GB), T0 + 300, free, b, old, T0, 500 * GB)
            check(f"upgrade with {free} bytes free", True)
        except AssertionError as e:
            check(f"upgrade with {free} bytes free", False, str(e))
    # Spike limits. Levels stay "ok", so only the drop and the time matter.
    for dt, drop in ((0, 10 * GB), (1, 10 * GB), (900, 10 * GB), (901, 10 * GB), (900, 10 * GB - 1), (60, 50 * GB)):
        story(f"drop of {drop} bytes in {dt} s", (0, 900 * GB, a), (dt, 900 * GB - drop, b))
    story("a large rise is not a spike", (0, 300 * GB, a), (60, 2**63 - 1, b))
    story("small drops do not add up to a spike", *[(300, (900 - 9 * n) * GB, a) for n in range(5)])
    # Scan times. The 24 hours run from the last scan, not from the last report.
    story("no scan 1 s before 24 h", (0, 900 * GB, a), (DAY - 1, 900 * GB, b))
    story("scan at 24 h", (0, 900 * GB, a), (DAY, 900 * GB, b))
    story("frequent reports do not delay the daily scan",
          (0, 900 * GB, a), *[(DAY // 4, 900 * GB, b)] * 9)
    story("an early scan restarts the 24 h",
          (0, 900 * GB, a), (DAY - 60, 900 * GB, a), (30, 880 * GB, b), (DAY - 1, 880 * GB, a), (1, 880 * GB, a))
    story("small clock values", (0, 900 * GB, a), (60, 900 * GB, b), (DAY - 60, 900 * GB, b), start=1000)
    # Pressure that lasts, jumps and recovers. Hourly steps are too slow for a spike.
    story("low pressure alerts once", (0, 300 * GB, a), *[(3600, 150 * GB, b)] * 4, *[(3600, 50 * GB, b)] * 4)
    story("daily scan in lasting pressure has no new alert", (0, 50 * GB, a), (DAY, 50 * GB, b))
    story("jump from ok to critical", (0, 300 * GB, a), (3600, 50 * GB, b), (3600, 50 * GB, b))
    story("recovery, then the same pressure again", (0, 300 * GB, a), (3600, 150 * GB, a), (3600, 50 * GB, a),
          (3600, 150 * GB, b), (3600, 300 * GB, b), (3600, 300 * GB, b), (3600, 150 * GB, b), (3600, 50 * GB, b))
    # Spikes in a row alert once; a spike after a calm report alerts again.
    story("consecutive spikes", (0, 900 * GB, a), *[(300, (900 - 20 * n) * GB, a) for n in range(1, 5)],
          (300, 820 * GB, a), (300, 800 * GB, b))
    story("worse pressure during consecutive spikes still alerts",
          (0, 230 * GB, a), (300, 215 * GB, a), (300, 195 * GB, a), (300, 180 * GB, a))
    # Readings. Each step is a daily scan.
    for gone in ("unavailable", "missing"):
        lost = [item("Library", 0, gone, "no access")]
        story(f"{gone} is never compared with zero", (0, 900 * GB, a), (DAY, 900 * GB, lost), (DAY, 900 * GB, b),
              (DAY, 900 * GB, b))
        story(f"first reading is {gone}", (0, 900 * GB, lost), (DAY, 900 * GB, a))
        story(f"bytes of a reading that is {gone} are ignored", (0, 900 * GB, a),
              (DAY, 900 * GB, [item("Library", 90 * GB, gone, "partial")]), (DAY, 900 * GB, b))
    story("a true zero is a reading", (0, 900 * GB, [item("x", 0)]), (DAY, 900 * GB, [item("x", 5)]),
          (DAY, 900 * GB, [item("x", 0)]))
    story("items match by name", (0, 900 * GB, [item("x", 5), item("y", 50)]),
          (DAY, 900 * GB, [item("new", 9), item("y", 60), item("x", 4)]), (DAY, 900 * GB, [item("x", 6)]))
    story("no items", (0, 900 * GB, []), (DAY, 900 * GB, a), (DAY, 900 * GB, []))
    story("very large growth", (0, 900 * GB, [item("x", 1)]), (DAY, 900 * GB, [item("x", 2**63 - 1)]))
    odd = [item(n, 7, "unavailable", n) for n in ('a "b" \\ c', "two\nlines\t", "$(touch pwned) `x` %s", "审查 é 🧪")]
    story("unusual names and reasons", (0, 900 * GB, odd), (60, 900 * GB, a), (DAY, 900 * GB, odd))

    # A clock that moves back may be refused or accepted, but it must not crash.
    first = report(T0, 900 * GB, a)
    path("previous.json", first)
    path("input.json", {"now": T0 - 3600, "free": 800 * GB, "items": b})
    r = execute("--simulate", os.path.join(ROOT, "input.json"), os.path.join(ROOT, "previous.json"))
    check("clock moves back", 0 <= r.returncode < 128, f"exit {r.returncode}: {r.stderr[:200]!r}")

    # Growth since the last inventory: one alert for each item, only on a scan.
    def sizes(*n):
        return [item(name, size) for name, size in zip(("Library", "Projects", "Movies"), n)]
    story("growth limit of 5 GB", (0, 900 * GB, sizes(GB, GB, GB)), (DAY, 900 * GB, sizes(6 * GB - 1, 6 * GB, 0)))
    story("one alert for each grown item", (0, 900 * GB, sizes(0, 0, 0)), (DAY, 900 * GB, sizes(5 * GB, 9 * GB, 70 * GB)))
    story("growth is not repeated between scans", (0, 900 * GB, sizes(0)), (DAY, 900 * GB, sizes(9 * GB)),
          (3600, 900 * GB, sizes(30 * GB)), (3600, 900 * GB, sizes(30 * GB)), (DAY, 900 * GB, sizes(30 * GB)))
    story("slow growth has no alert", *[(DAY, 900 * GB, sizes(4 * GB * n)) for n in range(4)])
    story("growth, spike and pressure together", (0, 215 * GB, sizes(0, 0)), (300, 95 * GB, sizes(60 * GB, 60 * GB)),
          (300, 80 * GB, sizes(75 * GB, 60 * GB)))
    story("shrinkage has no alert", (0, 900 * GB, sizes(90 * GB)), (DAY, 900 * GB, sizes(1)))


def refuse(label, *args):
    r = execute(*args)
    check(label, 0 < r.returncode < 128 and not r.stdout.strip(),
          f"want a clean refusal, got exit {r.returncode}, stdout {r.stdout[:200]!r}, stderr {r.stderr[:200]!r}")


def refused():
    good = {"now": T0, "free": 900 * GB, "items": [item("x", 5)]}
    whole = json.dumps(good).encode()
    def bad(label, content):
        refuse(f"malformed input: {label}", "--simulate", path("input.json", content))
    for n in range(0, len(whole), 7):
        bad(f"cut at byte {n}", whole[:n])
    for label, content in (("null", b"null"), ("array", [good]), ("trailing text", whole + b" x"), ("not UTF-8", b"\xff\xfe{}")):
        bad(label, content)
    for key in ("now", "free", "items"):
        bad(f"no {key}", {k: v for k, v in good.items() if k != key})
        for value in (None, -1, 1.5, "5", True, {}):
            bad(f"{key} = {value!r}", {**good, key: value})
    for value in (-1, 1.5, "5", True, {}, 2**64):
        bad(f"total = {value!r}", {**good, "total": value})
    bad("free above 64 bits", {**good, "free": 2**64})
    for key in ("name", "bytes", "status"):
        bad(f"item without {key}", {**good, "items": [{k: v for k, v in item("x", 5).items() if k != key}]})
    for key, value in (("name", 5), ("bytes", -1), ("bytes", "5"), ("bytes", 1.5), ("status", "OK"), ("status", ""), ("status", None)):
        bad(f"item {key} = {value!r}", {**good, "items": [{**item("x", 5), key: value}]})
    bad("two items with one name", {**good, "items": [item("x", 5), item("x", 6)]})
    refuse("input file does not exist", "--simulate", os.path.join(ROOT, "absent.json"))
    refuse("input is a directory", "--simulate", HOME)
    refuse("no input path", "--simulate")


def broken_previous(first):
    """A damaged previous report may be refused or treated as a first run. It must never crash or invent a spike."""
    whole = json.dumps(first).encode()
    cases = {"empty": b"", "null": b"null", "array": b"[]", "no fields": b"{}", "free is text": {**first, "free": "x"},
             "unknown item status": {**first, "items": [{**first["items"][0], "status": "?"}]}}
    cases.update({f"cut at byte {n}": whole[:n] for n in range(1, len(whole), 29)})
    inp = path("input.json", {"now": T0 + 60, "free": 800 * GB, "items": [item("Library", 70 * GB)]})
    for label, content in cases.items():
        r = execute("--simulate", inp, path("previous.json", content))
        problem = ""
        if r.returncode == 0 and label != "unknown item status":
            try:
                judge(shape(r), T0 + 60, 800 * GB, [item("Library", 70 * GB)], None, None)
            except AssertionError as e:
                problem = str(e)
        elif not 0 <= r.returncode < 128:
            problem = f"exit {r.returncode}: {r.stderr[:200]!r}"
        check(f"damaged previous report: {label}", not problem, problem)


def generated():
    """Random histories against the written rules. A failure is reduced to a short history."""
    rng = random.Random(SEED)
    for n in range(30):
        steps, free = [], rng.choice((900, 250, 150, 50)) * GB
        total = rng.choice((None, 0, 500 * GB, 1000 * GB, 2000 * GB, 4000 * GB))
        for _ in range(12):
            free = max(0, rng.choice((free, free, free - 10 * GB, free - 10 * GB + 1, free - 40 * GB, free + 60 * GB,
                                      100 * GB, 100 * GB - 1, 200 * GB, 200 * GB - 1, 300 * GB,
                                      50 * GB, 50 * GB - 1, 25 * GB, 25 * GB - 1)))
            items = [item(name, rng.choice((0, 1, 5 * GB, 5 * GB + 1, 30 * GB, 2**53 + 1)), s, "" if s == "ok" else "why")
                     for name in rng.sample(["Library", "Projects", "Movies"], rng.randint(0, 3))
                     for s in [rng.choice(("ok", "ok", "ok", "unavailable", "missing"))]]
            steps.append((rng.choice((0, 60, 899, 900, 901, 3600, 43200, DAY - 1, DAY)), free, items, total))
        error = replay(steps)[1]
        if error:
            i = 0
            while i < len(steps):
                shorter = steps[:i] + steps[i + 1:]
                e = replay(shorter)[1] if shorter else None
                if e:
                    steps, error, i = shorter, e, 0
                else:
                    i += 1
            error += f"\n  seed {SEED}, shortest history [seconds later, free, items, total]: {json.dumps(steps)}"
        check(f"generated history {n + 1}", not error, error or "")
        if error:
            break


try:
    main()
except (AssertionError, subprocess.TimeoutExpired) as e:
    check("run", False, str(e))
finally:
    shutil.rmtree(ROOT, ignore_errors=True)
print(f"{passed} passed, {len(failures)} failed ({runs} runs, seed {SEED})")
sys.exit(1 if failures else 0)
PY
