#!/bin/bash
# Exercise install.sh and package.sh with a fake launchctl and a new HOME for each case.
# Usage: verify-install.sh [source|package]. Without an argument, both parts run.
# The source part uses fake compilers. The package part builds a real archive and installs it without compilers.
# The sandbox blocks the real home, the real launchctl, app launches, Keychain access and the network.
set -euo pipefail
cd "$(dirname "$0")"
part=${1:-all}
case $part in all|source|package) ;; *) echo 'use source or package' >&2; exit 2 ;; esac
root=$PWD
realhome=$HOME
testroot=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$testroot"' EXIT
cat > "$testroot/profile" <<PROFILE
(version 1)(allow default)(deny network*)
(deny process-exec (literal "/bin/launchctl") (literal "/usr/bin/open") (literal "/usr/bin/osascript")
  (literal "/usr/bin/security") (literal "/usr/bin/swiftc") (literal "/usr/bin/clang"))
(deny mach-lookup (global-name-prefix "com.apple.usernotifications"))
(deny file-read* (subpath "$realhome"))
(deny file-write*)(allow file-write* (subpath "$testroot") (literal "/dev/null"))
PROFILE
/usr/bin/sandbox-exec -f "$testroot/profile" /usr/bin/true || { echo 'These checks require a working sandbox-exec.' >&2; exit 1; }

passed=0 failed=0
check() { # check LABEL COMMAND...
  local name=$1; shift
  if "$@" >/dev/null 2>&1; then passed=$((passed + 1)); else failed=$((failed + 1)); echo "FAIL: $name" >&2; fi
}
refused() { if "$@"; then return 1; fi; }
absent() { [[ ! -e $1 && ! -L $1 ]]; }
box() { (cd "$HOME" && PATH="$HOME/tools:/usr/bin:/bin" /usr/bin/sandbox-exec -f "$testroot/profile" "$@"); }
setup() { box "$HOME/src/install.sh" "$@"; }
says() { local want=$1; shift; "$@" > "$testroot/out" 2>&1 || true; grep -F -- "$want" "$testroot/out"; }
exits() { local want=$1 code=0; shift; "$@" || code=$?; [[ $code == "$want" ]]; }
# Every path, mode, time and content in HOME, apart from the calls that the fakes record.
tree() { (cd "$HOME" && find . ! -name '*.log' ! -path . -exec stat -f '%Sp %m %N %Y' {} + | sort && find . -type f ! -name '*.log' -exec shasum {} + | sort); }
only_reads() { ! grep -v '^print ' "$HOME/launchd.log" && absent "$HOME/tools.log"; }
unchanged() { local before; before=$(tree); "$@" || true; [[ $(tree) == "$before" ]]; }
loaded() { [[ -e "$HOME/jobs/$1" ]]; }
argument() { plutil -extract "ProgramArguments.$2" raw -o - "$HOME/Library/LaunchAgents/$1.plist"; }
profiles() { [[ $(cd "$HOME" && cat .zshrc .zprofile .bash_profile .profile) == $'mine\nmine\nmine\nmine' ]]; }
worker=local.t3-worker-monitor menu=local.lookout.menu disk=local.lookout.disk

redirect() { # Points the copied scripts at the fakes.
  local file
  for file in install.sh service.sh disk-app/install.sh menu-bar/service.sh worker-monitor/service.sh "$@"; do
    sed -i '' -E "s@(/bin/)?launchctl@$HOME/tools/launchctl@g; s@/usr/bin/open@$HOME/tools/open@g
      s@(/usr/bin/)?swiftc@$HOME/tools/swiftc@g; s@xcode-select -p@$HOME/tools/xcode-select -p@g" "$HOME/src/$file"
  done
}
new_home() {
  export HOME="$testroot/$1"
  mkdir -p "$HOME/tools" "$HOME/jobs" "$HOME/src"
  for file in .zshrc .zprofile .bash_profile .profile; do echo mine > "$HOME/$file"; done
  # A file in jobs holds the program of a loaded job.
  cat > "$HOME/tools/launchctl" <<'SH'
#!/bin/bash
echo "$*" >> "$HOME/launchd.log"
domain=gui/$(id -u)
case $1 in
  print)
    [[ ! -e "$HOME/no-desktop" ]] || exit 125
    [[ $2 != "$domain" ]] || exit 0
    job="$HOME/jobs/${2#"$domain/"}"
    [[ -e "$job" ]] || exit 113
    printf '%s = {\n\tprogram = %s\n\tpid = 42\n}\n' "$2" "$(cat "$job")" ;;
  bootstrap)
    label=$(plutil -extract Label raw -o - "$3")
    [[ $2 == "$domain" && ! -e "$HOME/jobs/$label" && ! -e "$HOME/broken-$label" ]] || exit 5
    plutil -extract ProgramArguments.0 raw -o "$HOME/jobs/$label" "$3" ;;
  bootout) rm "$HOME/jobs/${2#"$domain/"}" ;;
  *) exit 64 ;;
esac
SH
  cat > "$HOME/tools/open" <<'SH'
#!/bin/bash
echo "$*" >> "$HOME/open.log"
SH
  # Any use of a compiler or its lookup is recorded.
  cat > "$HOME/tools/swiftc" <<'SH'
#!/bin/bash
echo "$*" >> "$HOME/tools.log"
[[ ! -e "$HOME/no-build" ]] || exit 1
cp /usr/bin/true "${!#}"
SH
  cat > "$HOME/tools/blood" <<'SH'
#!/bin/bash
if [[ $1 == --version ]]; then cat "$HOME/blood-version"; exit; fi
exec "$HOME/tools/swiftc" blood "$@"
SH
  echo 'blood 0.0.23 (#0, store vintage #0)' > "$HOME/blood-version"
  cat > "$HOME/tools/xcode-select" <<'SH'
#!/bin/bash
[[ ! -e "$HOME/no-xcode" ]]
SH
  chmod 700 "$HOME"/tools/*
}
source_home() {
  new_home "$1"
  (cd "$root" && cp install.sh package.sh service.sh lookout "$HOME/src/"
    mkdir "$HOME/src/disk-monitor" && cp disk-monitor/main.blood "$HOME/src/disk-monitor/"
    cp -R disk-app menu-bar "$HOME/src/"
    mkdir "$HOME/src/worker-monitor" && cp worker-monitor/*.swift worker-monitor/service.sh "$HOME/src/worker-monitor/")
  redirect disk-app/build.sh
}

if [[ $part != package ]]; then
source_home arguments
for args in '' 'worker disk' '--dry-run' 'drex' '--force all'; do
  # Word splitting builds the argument list.
  # shellcheck disable=SC2086
  check "arguments: '$args' prints the usage and exits 2" exits 2 setup $args
done
check 'arguments: --help succeeds' says 'worker|disk|all' setup --help
check 'arguments: none of these reach launchd' absent "$HOME/launchd.log"

for choice in worker disk all; do
  source_home "dry-$choice"
  check "dry run: $choice changes no file" unchanged setup --dry-run "$choice"
  check "dry run: $choice is ready" setup --dry-run "$choice"
  check "dry run: $choice builds and loads nothing" only_reads
done

source_home worker
check 'worker: a fresh install succeeds' setup worker
check 'worker: the worker job is loaded' loaded $worker
check 'worker: the menu job is loaded' loaded $menu
check 'worker: the job uses local rules' test "$(argument $worker 3)" = local
check 'worker: the job sends no guidance' test "$(argument $worker 0)" = "$HOME/.local/bin/t3-worker-monitor"
check 'worker: no disk job is loaded' refused loaded $disk
check 'worker: no app is installed or opened' absent "$HOME/Applications"
check 'worker: shell profiles are unchanged' profiles
rm "$HOME/tools.log"
check 'again: a second install changes no file' unchanged setup worker
check 'again: a second install succeeds' setup worker
check 'again: nothing is built' absent "$HOME/tools.log"
check 'later: the disk part can be added' setup all
check 'later: the disk job is loaded' loaded $disk
check 'later: only the disk monitor is built with Blood' test "$(grep -c '^blood' "$HOME/tools.log")" = 1

source_home disk
check 'disk: a fresh install succeeds' setup disk
check 'disk: the disk job is loaded' loaded $disk
check 'disk: the app is signed' codesign --verify --strict "$HOME/Applications/Lookout.app"
check 'disk: the app opens once for setup' test "$(cat "$HOME/open.log")" = "-n $HOME/Applications/Lookout.app --args --setup"
check 'disk: the command is installed' cmp "$HOME/src/lookout" "$HOME/.local/bin/lookout"
check 'disk: no other job is loaded' test "$(ls "$HOME/jobs")" = $disk
check 'disk: shell profiles are unchanged' profiles

source_home existing
mkdir -p "$HOME/Library/LaunchAgents"
echo 'steer drex' > "$HOME/Library/LaunchAgents/$worker.plist"
echo /bin/bash > "$HOME/jobs/$worker"
before=$(shasum "$HOME/Library/LaunchAgents/$worker.plist" "$HOME/jobs/$worker")
check 'existing: the other parts install' setup all
check 'existing: a loaded worker job keeps its settings' test "$(shasum "$HOME/Library/LaunchAgents/$worker.plist" "$HOME/jobs/$worker")" = "$before"
check 'existing: launchd is only asked about the worker job' refused grep "^boot.*$worker" "$HOME/launchd.log"

# Each problem stops the whole install before any change, and says how to continue.
blocked() { # blocked LABEL CHOICE MESSAGE
  rm -f "$HOME/launchd.log"
  check "$1: the reason is shown" says "$3" setup "$2"
  check "$1: a dry run fails too" exits 1 setup --dry-run "$2"
  check "$1: no file changes" unchanged setup "$2"
  check "$1: nothing is built or loaded" only_reads
}
source_home no-xcode; touch "$HOME/no-xcode"
blocked 'missing command line tools' all 'xcode-select --install'
source_home no-blood; rm "$HOME/tools/blood"
blocked 'missing Blood' all 'Blood is missing'
source_home no-desktop; touch "$HOME/no-desktop"
blocked 'no desktop login' all 'Log in at the desktop'
for label in $worker $disk; do
  source_home "unloaded-$label"; mkdir -p "$HOME/Library/LaunchAgents"; echo keep > "$HOME/Library/LaunchAgents/$label.plist"
  blocked "an unloaded $label" all "a job file exists at $HOME/Library/LaunchAgents/$label.plist"
done
# An unloaded menu job file is never replaced, even when its label and program match.
for kind in unknown custom linked dangling; do
  source_home "menu-$kind"
  plist="$HOME/Library/LaunchAgents/$menu.plist"
  mkdir -p "${plist%/*}"
  file=$plist
  if [[ $kind == linked || $kind == dangling ]]; then file="$HOME/target.plist"; ln -s "$file" "$plist"; fi
  case $kind in
    unknown) echo keep > "$file" ;;
    custom|linked)
      plutil -create xml1 "$file"
      plutil -insert Label -string $menu "$file"
      plutil -insert ProgramArguments -array "$file"
      plutil -insert ProgramArguments.0 -string "$HOME/.local/bin/lookout-menu" "$file"
      plutil -insert EnvironmentVariables -dictionary "$file"
      plutil -insert EnvironmentVariables.CUSTOM -string mine "$file" ;;
  esac
  for choice in worker all; do
    blocked "$choice with an unloaded $kind menu job file" $choice "a job file exists at $plist"
    check "$choice with an unloaded $kind menu job file: nothing suggests loading it" refused grep bootstrap "$testroot/out"
  done
  check "disk with an unloaded $kind menu job file: it does not matter" setup --dry-run disk
done
source_home command; mkdir -p "$HOME/.local/bin"; echo mine > "$HOME/.local/bin/lookout"
blocked 'another lookout command' all 'A different program exists'
source_home menu; mkdir -p "$HOME/.local/bin"; echo mine > "$HOME/.local/bin/lookout-menu"
blocked 'another menu program' worker 'A different program exists'
source_home app; mkdir -p "$HOME/Applications/Lookout.app"
blocked 'another Lookout.app' disk 'was not installed by Lookout'
source_home link; mkdir -p "$HOME/.local/state" "$HOME/else"; ln -s "$HOME/else" "$HOME/.local/state/lookout"
blocked 'a linked state folder' disk 'is a link'

source_home monitor; mkdir -p "$HOME/.local/bin"; echo mine > "$HOME/.local/bin/t3-worker-monitor"
check 'another monitor: it is found after the build' says 'Nothing was installed.' setup all
check 'another monitor: it is unchanged' grep -Fx mine "$HOME/.local/bin/t3-worker-monitor"
check 'another monitor: nothing is loaded' test -z "$(ls "$HOME/jobs")"
check 'another monitor: a dry run defers the comparison' says 'Not checked yet' setup --dry-run worker
check 'another monitor: a dry run does not say ready' refused grep Ready "$testroot/out"
check 'another monitor: a dry run names the file' grep -F "$HOME/.local/bin/t3-worker-monitor already exists" "$testroot/out"
check 'another monitor: the disk part alone has nothing to defer' says 'Ready.' setup --dry-run disk
echo mine > "$HOME/.local/bin/lookout-disk"
check 'another monitor: a dry run names both files' says "lookout-disk and $HOME/.local/bin/t3-worker-monitor already" setup --dry-run all
mkdir -p "$HOME/.local/state/t3-worker-monitor"; touch "$HOME/.local/state/t3-worker-monitor/disabled.plist"
check 'another monitor: a stopped worker job needs no comparison' says 'Ready.' setup --dry-run worker
source_home build; touch "$HOME/no-build"
check 'failed build: the step is named' says 'Stopped at: Building the worker monitor' setup all
check 'failed build: nothing is installed' absent "$HOME/.local"
source_home recover; touch "$HOME/broken-$menu"
check 'failed job: the step is named' says 'Stopped at: Starting the menu bar icon' setup all
check 'failed job: the earlier part stays' loaded $worker
rm "$HOME/broken-$menu"
check 'failed job: the same command finishes the install' setup all
check 'failed job: all jobs are loaded' test "$(ls "$HOME/jobs" | wc -l)" -eq 3

# A failed start keeps the settings that an earlier stop saved, and the same command can run again.
for part_label in "worker $worker t3-worker-monitor worker-monitor/service.sh" "disk $disk lookout service.sh"; do
  read -r choice label folder script <<< "$part_label"
  source_home "first-$choice"
  saved="$HOME/.local/state/$folder/disabled.plist" plist="$HOME/Library/LaunchAgents/$label.plist"
  touch "$HOME/broken-$label"
  check "first start of $choice fails: it is reported" exits 1 setup $choice
  check "first start of $choice fails: no job file is left" absent "$plist"
  check "first start of $choice fails: the new job file is saved" test "$(plutil -extract Label raw -o - "$saved")" = "$label"
  rm "$HOME/broken-$label"
  check "first start of $choice fails: a retry succeeds" setup $choice
  for kind in file link folder dangling; do
    source_home "saved-$choice-$kind"
    saved="$HOME/.local/state/$folder/disabled.plist" plist="$HOME/Library/LaunchAgents/$label.plist"
    name="$choice restart with a saved $kind"
    check "$name: the first install succeeds" setup $choice
    check "$name: a stop saves the job file" box "$HOME/src/$script" stop
    check "$name: the saved file is the stopped job" test "$(plutil -extract Label raw -o - "$saved")" = "$label"
    mkdir "$HOME/else"
    echo mine > "$HOME/else/target"
    case $kind in
      file) plutil -insert EnvironmentVariables -json '{"CUSTOM":"mine"}' "$saved" ;;
      link) ln -sf "$HOME/else/target" "$saved" ;;
      folder) ln -sf "$HOME/else" "$saved" ;;
      dangling) ln -sf "$HOME/nowhere" "$saved" ;;
    esac
    kept() { stat -f '%Sp %m %l %i %Y' "$saved"; { shasum < "$saved"; } 2>/dev/null || true; ls "$HOME/else" "$HOME/nowhere" 2>/dev/null || true; cat "$HOME/else/target"; }
    before=$(kept)
    touch "$HOME/broken-$label"
    check "$name: a failed start is reported" exits 1 setup $choice
    check "$name: a failed start changes no saved settings" test "$(kept)" = "$before"
    check "$name: a failed start leaves no job file" absent "$plist"
    check "$name: a second failure is the same" exits 1 setup $choice
    rm "$HOME/broken-$label"
    check "$name: a retry succeeds" setup $choice
    check "$name: the job is loaded" loaded "$label"
    check "$name: the retry changes no saved settings" test "$(kept)" = "$before"
  done
done

source_home archive
pack() { box "$HOME/src/package.sh" "$@"; }
check 'package: another file type is refused' exits 2 pack out.zip
for version in 0.0.22 0.0.230 0.0.24; do
  echo "blood $version (#0)" > "$HOME/blood-version"
  check "package: Blood $version is refused" says "The license notices in this archive cover Blood 0.0.23, but" pack "$HOME/out.tar.gz"
  check "package: Blood $version builds nothing" absent "$HOME/tools.log"
done
check 'install: another Blood version is no new limit for a source install' setup --dry-run all
echo 'blood 0.0.23 (#0, store vintage #0)' > "$HOME/blood-version"
check 'package: missing licenses are refused' says 'Missing or empty: LICENSE' pack "$HOME/out.tar.gz"
check 'package: a refusal leaves no archive' absent "$HOME/out.tar.gz"
mkdir -p "$HOME/src/licenses/blood" "$HOME/src/investigation"
for file in LICENSE THIRD-PARTY-NOTICES.md README.md worker-monitor/README.md \
  licenses/blood/LICENSE licenses/blood/UNICODE-LICENSE.txt licenses/blood/THIRD-PARTY-NOTICES.md; do
  cp "$root/$file" "$HOME/src/$file"
done
check 'package: the linked investigation guide is required' says 'Missing or empty: investigation/README.md' pack "$HOME/out.tar.gz"
check 'package: a refusal leaves no archive' absent "$HOME/out.tar.gz"
echo keep > "$HOME/out.tar.gz"
check 'package: an existing file is refused' says 'Refusing to overwrite' pack "$HOME/out.tar.gz"
check 'package: the existing file is unchanged' grep -Fx keep "$HOME/out.tar.gz"
fi

if [[ $part != source ]]; then
archive="$testroot/lookout.tar.gz"
"$root/package.sh" "$archive"
cat > "$testroot/expected" <<'LIST'
LICENSE
README.md
THIRD-PARTY-NOTICES.md
disk-app/Lookout.app/Contents/Info.plist
disk-app/Lookout.app/Contents/MacOS/Lookout
disk-app/Lookout.app/Contents/_CodeSignature/CodeResources
disk-app/install.sh
disk-app/upgrade-command.sh
disk-monitor/lookout-disk
install.sh
investigation/README.md
licenses/blood/LICENSE
licenses/blood/THIRD-PARTY-NOTICES.md
licenses/blood/UNICODE-LICENSE.txt
lookout
menu-bar/lookout-menu
menu-bar/service.sh
service.sh
worker-monitor/README.md
worker-monitor/lookout-steer
worker-monitor/monitor
worker-monitor/service.sh
LIST
unpack() {
  new_home "$1"
  tar -xzf "$archive" -C "$HOME/src" --strip-components 1
  # No compiler may be needed.
  touch "$HOME/no-xcode" "$HOME/no-build"
  rm "$HOME/tools/blood"
  redirect
}
new_home contents
tar -xzf "$archive" -C "$HOME/src"
src="$HOME/src/lookout-macos-arm64"
check 'archive: it holds exactly the expected files' diff "$testroot/expected" <(cd "$src" && find . -type f | sed 's@^\./@@' | LC_ALL=C sort)
check 'archive: licenses match the source' diff -r "$root/licenses" "$src/licenses"
check 'archive: no private path is in any file' refused env LC_ALL=C grep -rF -e "$realhome" -e "$root" -e /Users/ -e /var/folders/ "$src"
check 'archive: the listing names no user' refused grep -Fw "$(id -un)" <(tar -tvzf "$archive")

unpack package
check 'archive: a dry run changes no file' unchanged setup --dry-run all
check 'archive: a dry run loads nothing' only_reads
check 'archive: a fresh install succeeds' setup all
check 'archive: all jobs are loaded' test "$(ls "$HOME/jobs" | wc -l)" -eq 3
check 'archive: no compiler is used' absent "$HOME/tools.log"
check 'archive: the packaged programs are installed' eval 'cd "$HOME/src" &&
  cmp worker-monitor/monitor "$HOME/.local/bin/t3-worker-monitor" && cmp menu-bar/lookout-menu "$HOME/.local/bin/lookout-menu" &&
  cmp disk-monitor/lookout-disk "$HOME/.local/bin/lookout-disk" && diff -r disk-app/Lookout.app "$HOME/Applications/Lookout.app"'
check 'archive: the installed app is signed' codesign --verify --strict "$HOME/Applications/Lookout.app"
check 'archive: the installed worker monitor runs' says 'Cannot read T3 activity' box "$HOME/.local/bin/t3-worker-monitor"
check 'archive: shell profiles are unchanged' profiles
check 'archive: a second install changes no file' unchanged setup all
for script in worker-monitor/service.sh menu-bar/service.sh service.sh; do
  check "archive: $script stops its job" box "$HOME/src/$script" stop
done
check 'archive: no job is left' test -z "$(ls "$HOME/jobs")"
check 'archive: it installs again after a stop' setup all
box "$HOME/src/worker-monitor/service.sh" stop
check 'archive: optional guidance needs no compiler' box "$HOME/src/worker-monitor/service.sh" start --steer local
check 'archive: the packaged helper is installed' cmp "$HOME/src/worker-monitor/lookout-steer" "$HOME/.local/state/t3-worker-monitor/lookout-steer"

unpack quarantine
xattr -w com.apple.quarantine '0081;00000000;Safari;' "$HOME/src/worker-monitor/monitor"
check 'download: a blocked archive is refused' exits 1 setup worker
check 'download: the source install is recommended' says 'install Lookout from its source' setup worker
check 'download: nothing suggests removing the protection' refused grep -E 'xattr|spctl|Privacy' "$testroot/out"
check 'download: nothing is installed' absent "$HOME/.local"
unpack damaged
echo extra >> "$HOME/src/menu-bar/lookout-menu"
check 'damage: a changed program is refused' says 'missing or damaged' setup worker
check 'damage: nothing is installed' absent "$HOME/.local"
fi

echo "Install checks: $passed passed, $failed failed"
[[ $failed == 0 ]]
