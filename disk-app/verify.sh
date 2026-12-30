#!/bin/bash
# Test the disk report app without the real HOME, jobs, notifications or the network.
# Usage: verify.sh [report|recent|cleanup|orbstack|bundle]. Without an argument, all parts run.
set -euo pipefail
cd "$(dirname "$0")"
part=${1:-all}
case $part in all|report|recent|cleanup|orbstack|bundle) ;; *) echo 'use report, recent, cleanup, orbstack or bundle' >&2; exit 2 ;; esac
realhome=$HOME
tmp=$(cd "$(mktemp -d)" && pwd -P)
server=
trap '[[ -z "$server" ]] || kill "$server" 2>/dev/null || true; rm -rf "$tmp"' EXIT

if [[ $part == all || $part == report ]]; then
  # Two alerts from the real command, with a fake disk binary, app and Docker API in an isolated home.
  fake="$tmp/p"  # Socket paths must stay short.
  mkdir -p "$fake/Applications/Lookout.app/Contents/MacOS"
  cp ../lookout "$fake/lookout"
  cat > "$fake/lookout-disk" <<'SH'
#!/bin/bash
cat "$HOME/sample"
SH
  cat > "$fake/Applications/Lookout.app/Contents/MacOS/Lookout" <<'SH'
#!/bin/bash
[[ $1 != --recent ]] || echo '{"groups":[{"name":"~/new","bytes":5}],"partial":false}'
SH
  chmod 700 "$fake/lookout-disk" "$fake/Applications/Lookout.app/Contents/MacOS/Lookout"
  mkdir -p "$fake/.orbstack/run"
  (cd "$fake" && exec python3 -I -c '
import http.server, json, socketserver, time, urllib.parse
# Images grow, the build cache stays equal, and the first volume reading fails. One container is never measured.
class Api(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        url = urllib.parse.urlsplit(self.path)
        query = urllib.parse.parse_qs(url.query)
        kind, later = query.get("type", [""])[0], open("sample").read().startswith("{\"now\":1800000300")
        parts = url.path.strip("/").split("/")
        if parts[0].startswith("v1."): parts = parts[1:]
        sizes = {"a": 10**9 * (3 if later else 1), "b": 5, "c": 7 * 10**9}
        names = {"a": ("old", 1), "b": ("same", 1), "d": ("stuck", 1)}
        if later: names["c"] = ("new", int(time.time()))
        body = None
        if parts == ["system", "df"]:
            if kind == "image": body = {"ImageUsage": {"TotalSize": 35 * 10**8 if later else 10**9}}
            if kind == "build-cache": body = {"BuildCacheUsage": {"TotalSize": 2 * 10**9}}
            if kind == "volume" and later: body = {"VolumeUsage": {"TotalSize": 4 * 10**9}}
        elif parts == ["containers", "json"] and "size" not in query:
            body = [{"Id": c * 64, "Names": ["/" + n], "Created": t} for c, (n, t) in names.items()]
        elif len(parts) == 3 and parts[0] == "containers" and "size" in query and parts[1][0] in sizes:
            body = {"Id": parts[1], "SizeRw": sizes[parts[1][0]], "SizeRootFs": 9}
        text = json.dumps(body or {"message": "failed"}).encode()
        self.send_response(200 if body else 500)
        self.send_header("Content-Length", str(len(text))); self.end_headers(); self.wfile.write(text)
    def address_string(self): return ""
    def log_message(self, *args): pass
class Server(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True
Server(".orbstack/run/docker.sock", Api).serve_forever()') &
  server=$!
  for (( n = 0; n < 50; n++ )); do [[ ! -S "$fake/.orbstack/run/docker.sock" ]] || break; sleep 0.1; done
  for sample in '1800000000 400000000000' '1800000300 380000000000'; do
    printf '{"now":%s,"scanned":%s,"free":%s,"level":"ok","scan":true,"spike":true,"alerts":["drop"],"items":[{"name":"cache","bytes":9,"status":"ok","reason":"","comparable":true,"growth":4}]}' \
      "${sample% *}" "${sample% *}" "${sample#* }" > "$fake/sample"
    HOME="$fake" "$fake/lookout" scan
    # The first reading is incomplete, so only a container made in a later second is new.
    sleep 1
  done
  kill "$server"
  wait "$server" 2>/dev/null || true
  server=
  swiftc -parse-as-library -warnings-as-errors Report.swift ReportWindow.swift tests/ReportTests.swift -o "$tmp/report"
  TZ=UTC "$tmp/report" "$fake/.local/state/lookout/latest.json" -AppleLocale en_US -AppleLanguages '(en)'
fi
if [[ $part == all || $part == recent ]]; then
  swiftc -parse-as-library -warnings-as-errors Recent.swift tests/RecentTests.swift -o "$tmp/recent"
  "$tmp/recent"
fi
if [[ $part == all || $part == cleanup ]]; then
  swiftc -O -parse-as-library -warnings-as-errors CleanupTypes.swift CleanupPolicy.swift CleanupStore.swift \
    tests/CleanupTests.swift -o "$tmp/cleanup"
  "$tmp/cleanup"
  swiftc -parse-as-library -warnings-as-errors CleanupTypes.swift CleanupWindow.swift Report.swift ReportWindow.swift \
    tests/CleanupWindowTests.swift -o "$tmp/cleanup-window"
  "$tmp/cleanup-window"
  swiftc -parse-as-library -warnings-as-errors CleanupTypes.swift CleanupProbe.swift CleanupEvidence.swift \
    tests/CleanupProbeTests.swift -o "$tmp/cleanup-probe"
  "$tmp/cleanup-probe"
fi
app="$tmp/Lookout.app"
if [[ $part == all || $part == orbstack ]]; then
  ./tests/orbstack.sh rules & rules=$!
  code=0
  ./build.sh "$app" && ./tests/orbstack.sh app "$app" || code=$?
  wait "$rules" || code=$?
  [[ $code == 0 ]] || exit "$code"
fi
[[ $part == all || $part == bundle ]] || exit 0

binary="$app/Contents/MacOS/Lookout"
export HOME="$tmp/home"
mkdir -p "$HOME"
# The app can write only in the test directory. It cannot reach the real home or send a notification.
cat > "$tmp/profile" <<END
(version 1)(allow default)(deny network*)
(deny process-exec (literal "/usr/bin/open") (literal "/usr/bin/osascript") (literal "/bin/launchctl"))
(deny mach-lookup (global-name-prefix "com.apple.usernotifications"))
(deny file-read* (subpath "$realhome"))
(deny file-write*)(allow file-write* (subpath "$tmp") (literal "/dev/null"))
END
# The recent-file search finds the real home through the user database, not HOME. Let it read, never write there.
grep -v '^(deny file-read' "$tmp/profile" > "$tmp/read-only"
failed=0 passed=0
check() { # check LABEL COMMAND...
  local label=$1; shift
  if "$@" >/dev/null 2>&1; then passed=$((passed + 1)); else failed=$((failed + 1)); echo "FAIL: $label" >&2; fi
}
refused() { if "$@"; then return 1; fi; }
# Fails for a crash or a timeout. Any other nonzero status is an orderly refusal.
declined() { local code=0; "$@" || code=$?; (( code > 0 && code < 124 )); }
run() { (cd "$HOME" && timeout -k 1 15 /usr/bin/sandbox-exec -f "$tmp/${profile:-profile}" "$binary" "$@"); }
plist() { plutil -extract "$1" raw -o - "$app/Contents/Info.plist"; }

[[ -d "$app" ]] || ./build.sh "$app"
check 'build: the signature is valid' codesign --verify --strict "$app"
check 'build: the bundle identifier is the one that the menu opens' test "$(plist CFBundleIdentifier)" = local.lookout.diskreport
check 'build: the signed identifier matches' grep -qx 'Identifier=local.lookout.diskreport' <(codesign -dv "$app" 2>&1)
check 'build: Info.plist is part of the signature' grep -q '^Info.plist entries=' <(codesign -dv "$app" 2>&1)
check 'build: the declared program exists' test -x "$app/Contents/MacOS/$(plist CFBundleExecutable)"
before=$(shasum -a 256 "$binary")
check 'build: an existing output is refused' refused ./build.sh "$app"
check 'build: a refusal keeps the existing app' test "$(shasum -a 256 "$binary")" = "$before"
check 'build: an output without .app is refused' refused ./build.sh "$tmp/other"

now=$(date +%s)
search() { profile=read-only run --recent $((now - 300)) "$now" > "$tmp/groups"; }
check 'recent: a read-only search succeeds' search
check 'recent: the output has the shape that lookout accepts' jq -se 'length == 1 and (.[0] |
  (.partial|type=="boolean") and (.groups|type=="array") and all(.groups[]; (.name|type=="string") and (.bytes|type=="number")))' "$tmp/groups"
for args in '--recent' '--recent x y' "--recent $now" '--notify' '--cleanup-scan extra' '--orbstack-check extra' '--unknown'; do
  # Word splitting builds the argument list.
  # shellcheck disable=SC2086
  check "arguments: '$args' is refused" declined run $args
done
id=6F9619FF-8B86-4D01-B42D-00CF4FC964FF
check 'notify: a missing report is refused' declined run --notify "$id"
mkdir -p "$HOME/.local/state/lookout"
echo '{' > "$HOME/.local/state/lookout/latest.json"
check 'notify: a damaged report is refused' declined run --notify "$id"

# The real worktree check, on a made-up clone. No case here is old enough to send a notification.
cleanup="$HOME/.local/state/lookout/cleanup.json"
rows() { jq -e "$1" "$cleanup"; }
tree() { (cd "$HOME/.clove" && find . -exec stat -f '%Sp %z %m %N' {} + | sort && find . -type f -exec shasum {} + | sort); }
check 'cleanup: a scan without Clove succeeds' run --cleanup-scan
check 'cleanup: a scan without Clove finds nothing' rows '.complete and .visibleCount==0 and .incidents==[]'
clone="$HOME/.clove/repos/example/clones/demo"
mkdir -p "$clone"
echo demo-id > "$clone/id"
echo "{\"path\":\"$HOME/volume\",\"created_at\":5}" > "$clone/meta.json"
check 'cleanup: a clone that nobody removes is not listed' run --cleanup-scan
check 'cleanup: it has no record' rows '.complete and .incidents==[]'
echo '{}' > "$clone/remove-when-free.json"
before=$(tree)
check 'cleanup: a scan with a waiting clone succeeds' run --cleanup-scan
check 'cleanup: a scan writes nothing in Clove state' test "$(tree)" = "$before"
check 'cleanup: the waiting clone is recorded, not yet shown' rows '.complete and .visibleCount==0 and (.incidents|length)==1 and
  (.incidents[0] | .seconds==0 and (.notified|not) and .observation.pending and .observation.name=="demo" and .observation.repo=="example")'
check 'cleanup: the report is current' rows "(.now|. >= $now and . <= $(date +%s))"
jq '.now -= 300 | .incidents[0] |= (.seconds=1700 | .snoozedUntil=99999999999) | .incidents[0].id="kept"' "$cleanup" > "$tmp/aged"
cp "$tmp/aged" "$cleanup"
check 'cleanup: a later scan succeeds' run --cleanup-scan
check 'cleanup: a later scan adds the time and keeps the snooze' rows '.visibleCount==1 and (.incidents|length)==1 and
  (.incidents[0] | .id=="kept" and .seconds>=2000 and .snoozedUntil==99999999999 and (.notified|not))'
echo '{' > "$clone/meta.json"
check 'cleanup: a scan with unreadable Clove data succeeds' run --cleanup-scan
check 'cleanup: unreadable Clove data keeps the record' rows '(.complete|not) and .visibleCount==1 and .incidents[0].id=="kept"'
echo "{\"path\":\"$HOME/volume\",\"created_at\":5}" > "$clone/meta.json"
rm -r "$clone"
check 'cleanup: a scan after the removal succeeds' run --cleanup-scan
check 'cleanup: a removed clone leaves the report' rows '.complete and .visibleCount==0 and .incidents==[]'
printf '{' > "$cleanup"
check 'cleanup: a damaged report does not stop future scans' run --cleanup-scan
check 'cleanup: damaged data is preserved beside the new report' test "$(cat "${cleanup%/*}"/cleanup.damaged-*)" = '{'
check 'cleanup: recovery starts with a fresh baseline' rows '.complete and .incidents==[]'
ln -s "$tmp/aged" "$tmp/link"; mv -f "$tmp/link" "$cleanup"
before=$(shasum "$tmp/aged")
check 'cleanup: a linked report is refused' declined run --cleanup-scan
check 'cleanup: the target of the link is unchanged' test "$(shasum "$tmp/aged")" = "$before"
echo "Bundle checks: $passed passed, $failed failed"
[[ $failed == 0 ]]
