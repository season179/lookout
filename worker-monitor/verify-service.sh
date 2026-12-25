#!/bin/bash
# Exercise the installed job's actual argument list, with launchd and both binaries replaced.
set -euo pipefail
cd "$(dirname "$0")"
home=$(mktemp -d)
trap 'rm -rf "$home"' EXIT
export HOME="$home"
mkdir "$home/bin"
cp service.sh "$home"
cd "$home"
export PATH="$home/bin:/usr/bin:/bin"
cat > bin/launchctl <<'SH'
#!/bin/bash
case "$1" in print) [[ -e "$HOME/loaded" ]];; bootstrap) touch "$HOME/loaded";; bootout) unlink "$HOME/loaded";; *) exit 2;; esac
SH
cat > bin/swiftc <<'SH'
#!/bin/bash
cp "$HOME/helper" "${!#}"
chmod +x "${!#}"
SH
cat > helper <<'SH'
#!/bin/bash
echo "$1" >> "$HOME/log"
SH
cat > monitor <<'SH'
#!/bin/bash
echo scan >> "$HOME/log"
[[ "$1" == --record && "$2" == --provider && "$4" == --model ]] || exit 1
if [[ "$3" != local ]]; then [[ "$3" == "$HOME/adapter x" && "$5" == '$(touch injected)' ]] || exit 1; fi
[[ ! -e "$HOME/fail" ]]
SH
chmod +x bin/* monitor
cp monitor 'adapter x'
job() {
  local plist="$HOME/Library/LaunchAgents/local.t3-worker-monitor.plist" index=0 part
  local args=()
  while part=$(plutil -extract "ProgramArguments.$index" raw -o - "$plist" 2>/dev/null); do
    args+=("$part"); index=$((index+1))
  done
  "${args[@]}"
}
./service.sh start local
job
[[ $(cat log) == scan ]]
if ./service.sh start --steer local 2>/dev/null; then exit 1; fi
./service.sh stop
echo '# upgrade' >> monitor
./service.sh login
./service.sh start --steer "$home/adapter x" '$(touch injected)'
touch fail
if job; then exit 1; fi
[[ $(cat log) == $'scan\nlogin\nscan' ]]
unlink fail
job
[[ $(cat log) == $'scan\nlogin\nscan\nscan\ndeliver' && ! -e injected ]]
./service.sh stop
echo 'Worker service checks passed'
