#!/bin/bash
# Test the disk report app without the real HOME, jobs, notifications or the network.
# Usage: verify.sh [report|recent|bundle]. Without an argument, all parts run.
set -euo pipefail
cd "$(dirname "$0")"
part=${1:-all}
case $part in all|report|recent|bundle) ;; *) echo 'use report, recent or bundle' >&2; exit 2 ;; esac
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
import http.server, json, socketserver, time
class Api(http.server.BaseHTTPRequestHandler):
    calls = 0
    def do_GET(self):
        Api.calls += 1
        def box(c, name, created, size):
            return {"Id": c * 64, "Names": ["/" + name], "Created": created, "SizeRw": size, "SizeRootFs": size + 1}
        found = [box("a", "old", 1, 10**9 * (1 if Api.calls == 1 else 3)), box("b", "same", 1, 5)]
        if Api.calls > 1: found.append(box("c", "new", int(time.time()), 7 * 10**9))
        body = json.dumps(found).encode()
        self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def address_string(self): return ""
    def log_message(self, *args): pass
socketserver.UnixStreamServer(".orbstack/run/docker.sock", Api).serve_forever()') &
  server=$!
  for (( n = 0; n < 50; n++ )); do [[ ! -S "$fake/.orbstack/run/docker.sock" ]] || break; sleep 0.1; done
  for sample in '1800000000 400000000000' '1800000300 380000000000'; do
    printf '{"now":%s,"scanned":%s,"free":%s,"level":"ok","scan":true,"spike":true,"alerts":["drop"],"items":[{"name":"cache","bytes":9,"status":"ok","reason":"","comparable":true,"growth":4}]}' \
      "${sample% *}" "${sample% *}" "${sample#* }" > "$fake/sample"
    HOME="$fake" "$fake/lookout" scan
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
[[ $part == all || $part == bundle ]] || exit 0

app="$tmp/Lookout.app"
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

./build.sh "$app"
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
for args in '--recent' '--recent x y' "--recent $now" '--notify' '--unknown'; do
  # Word splitting builds the argument list.
  # shellcheck disable=SC2086
  check "arguments: '$args' is refused" declined run $args
done
id=6F9619FF-8B86-4D01-B42D-00CF4FC964FF
check 'notify: a missing report is refused' declined run --notify "$id"
mkdir -p "$HOME/.local/state/lookout"
echo '{' > "$HOME/.local/state/lookout/latest.json"
check 'notify: a damaged report is refused' declined run --notify "$id"
echo "Bundle checks: $passed passed, $failed failed"
[[ $failed == 0 ]]
