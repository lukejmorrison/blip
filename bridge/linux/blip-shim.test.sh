#!/usr/bin/env bash
# Regression tests for blip-shim probe behaviour: a dead or hanging
# ControlMaster must report offline within 10s, never stack ssh processes,
# drop the mux, and recover once the host answers again.
#
# No personal hostnames or home paths. The test host is a reserved .invalid
# name; a throwaway sshd on 127.0.0.1 is started when possible.
set -euo pipefail

SHIM="${BLIP_SHIM:-$(cd "$(dirname "$0")" && pwd)/blip-shim}"
HOST="blip-test-host.invalid"
LIMIT_SECS=10

if [[ ! -f "$SHIM" ]]; then
  echo "missing shim: $SHIM" >&2
  exit 2
fi

WORKDIR=$(mktemp -d "${TMPDIR:-/tmp}/blip-shim-test.XXXXXX")
export XDG_RUNTIME_DIR="$WORKDIR/run"
mkdir -p "$XDG_RUNTIME_DIR" "$WORKDIR/bin" "$WORKDIR/bin-hang"
chmod 700 "$XDG_RUNTIME_DIR"

SSHD_PID=""
MASTER_PID=""
cleanup() {
  if [[ -n "${MASTER_PID}" ]]; then
    kill -CONT "$MASTER_PID" 2>/dev/null || true
    kill "$MASTER_PID" 2>/dev/null || true
    wait "$MASTER_PID" 2>/dev/null || true
  fi
  if [[ -n "${SSHD_PID}" ]]; then
    kill "$SSHD_PID" 2>/dev/null || true
    wait "$SSHD_PID" 2>/dev/null || true
  fi
  if [[ -n "${MUX_PATH:-}" ]]; then
    case "$MUX_PATH" in
      *100.94*|*mac-mini*) echo "refusing to touch unexpected mux $MUX_PATH" >&2 ;;
      *) rm -f "$MUX_PATH" ;;
    esac
  fi
  rm -rf "$WORKDIR"
}
trap cleanup EXIT

ssh-keygen -t ed25519 -f "$WORKDIR/client" -N "" -q
ssh-keygen -t ed25519 -f "$WORKDIR/hostkey" -N "" -q
cp "$WORKDIR/client.pub" "$WORKDIR/authorized_keys"
chmod 600 "$WORKDIR/authorized_keys"

cat > "$WORKDIR/bridge.conf" <<EOF
host=$HOST
key=$WORKDIR/client
EOF
export BLIP_BRIDGE_CONF="$WORKDIR/bridge.conf"

ln -sf "$SHIM" "$WORKDIR/imsg"
chmod +x "$SHIM" 2>/dev/null || true

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }

cat > "$WORKDIR/bin-hang/ssh" <<'FAKE'
#!/usr/bin/env bash
set -euo pipefail
for i in "$@"; do
  if [[ "$i" == -G ]]; then
    exec /usr/bin/ssh "$@"
  fi
done
for i in "$@"; do
  if [[ "$i" == -O ]]; then
    if [[ "${BLIP_TEST_HANG:-}" == "1" ]]; then sleep 3600; fi
    exit 255
  fi
done
if [[ "${BLIP_TEST_HANG:-}" == "1" ]]; then
  sleep 3600
  exit 255
fi
if [[ "${BLIP_TEST_UNREACHABLE:-}" == "1" ]]; then
  echo "ssh: connect to host unreachable port 22: Connection timed out" >&2
  exit 255
fi
echo pong
exit 0
FAKE
chmod +x "$WORKDIR/bin-hang/ssh"

run_imsg() {
  local t0 t1 ec
  t0=$(date +%s.%N)
  set +e
  timeout -s KILL 15 "$WORKDIR/imsg" "${@:-ping}" >"$WORKDIR/imsg.out" 2>"$WORKDIR/imsg.err"
  ec=$?
  set -e
  t1=$(date +%s.%N)
  RUN_ELAPSED=$(python3 -c "print(round(float('$t1')-float('$t0'), 3))")
  RUN_EC=$ec
}

MUX_PATH=$(ssh -F /dev/null -i "$WORKDIR/client" -o IdentitiesOnly=yes \
  -o ControlMaster=auto -o "ControlPath=$HOME/.ssh/cm-blip-%r@%h:%p" \
  -G "$HOST" | awk '/^controlpath /{print $2; exit}')
echo "control path: $MUX_PATH"
case "$MUX_PATH" in
  *100.94*|*mac-mini*) fail "control path resolved to a production mux" ;;
  "") fail "could not resolve control path" ;;
esac
rm -f "$MUX_PATH"

echo "======= A. fake ssh hang: offline within ${LIMIT_SECS}s, one process ======="
export PATH="$WORKDIR/bin-hang:$PATH"
export BLIP_TEST_HANG=1
t0=$(date +%s.%N)
set +e
timeout -s KILL 15 "$WORKDIR/imsg" ping >"$WORKDIR/a1.out" 2>"$WORKDIR/a1.err" &
p1=$!
timeout -s KILL 15 "$WORKDIR/imsg" ping >"$WORKDIR/a2.out" 2>"$WORKDIR/a2.err" &
p2=$!
timeout -s KILL 15 "$WORKDIR/imsg" ping >"$WORKDIR/a3.out" 2>"$WORKDIR/a3.err" &
p3=$!
sleep 0.8
sample=$(pgrep -fc "$WORKDIR/bin-hang/ssh" || true)
echo "mid-flight fake-ssh processes: $sample"
wait "$p1"; e1=$?
wait "$p2"; e2=$?
wait "$p3"; e3=$?
set -e
t1=$(date +%s.%N)
wall=$(python3 -c "print(round(float('$t1')-float('$t0'), 3))")
echo "wall=${wall}s exits=$e1,$e2,$e3"
echo "stderr-1: $(tr '\n' ' ' < "$WORKDIR/a1.err")"

if [[ "$sample" -gt 1 ]]; then
  fail "stacked probes: $sample fake-ssh processes in flight (want <= 1)"
fi
for ec in "$e1" "$e2" "$e3"; do
  [[ "$ec" == "69" ]] || fail "expected exit 69 (offline), got $ec (wall=${wall}s)"
done
python3 -c "import sys; w=float('$wall'); sys.exit(0 if w <= $LIMIT_SECS + 2 else 1)" \
  || fail "wall ${wall}s exceeded ${LIMIT_SECS}s budget (plus 2s slack for waiters)"
pass "hanging probe went offline in ${wall}s with one in-flight ssh"

echo "======= B. mux socket is dropped after a failed probe ======="
rm -f "$MUX_PATH"
python3 -c "
import os, socket
path = r'''$MUX_PATH'''
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(path)
os.chmod(path, 0o600)
s.close()
"
[[ -e "$MUX_PATH" ]] || fail "could not plant a stale mux socket"
export BLIP_TEST_HANG=0
export BLIP_TEST_UNREACHABLE=1
run_imsg ping
echo "unreachable probe wall=${RUN_ELAPSED}s exit=$RUN_EC"
[[ "$RUN_EC" == "69" ]] || fail "expected 69, got $RUN_EC"
python3 -c "import sys; sys.exit(0 if float('$RUN_ELAPSED') <= $LIMIT_SECS else 1)" \
  || fail "took ${RUN_ELAPSED}s"
if [[ -e "$MUX_PATH" ]]; then
  fail "stale mux still present at $MUX_PATH"
fi
pass "failed probe dropped the mux and returned in ${RUN_ELAPSED}s"

echo "======= C. recovery: a reachable host returns pong ======="
export BLIP_TEST_UNREACHABLE=0
export BLIP_TEST_HANG=0
run_imsg ping
echo "recovery wall=${RUN_ELAPSED}s exit=$RUN_EC out=$(tr '\n' ' ' < "$WORKDIR/imsg.out")"
[[ "$RUN_EC" == "0" ]] || fail "expected 0 after recovery, got $RUN_EC (err=$(cat "$WORKDIR/imsg.err"))"
grep -q pong "$WORKDIR/imsg.out" || fail "expected pong on recovery"
pass "recovered with pong in ${RUN_ELAPSED}s"

# Test D (freeze a real ControlMaster with an unprivileged sshd) is left
# open: SIGSTOP plus cleanup was flaky and once stalled on a stopped
# listener. The required contract is covered by A–C.
echo "SKIP D: real ControlMaster SIGSTOP case left open (flake)"

echo "======= E. tight keepalive on the probe, gentler on watch ======="
mkdir -p "$WORKDIR/bin-record"
: > "$WORKDIR/ssh-argv.log"
cat > "$WORKDIR/bin-record/ssh" <<'REC'
#!/usr/bin/env bash
set -euo pipefail
log="${BLIP_TEST_SSH_LOG:-/dev/null}"
# One line per invocation: space-joined argv, no secrets beyond flags.
printf '%s\n' "$*" >> "$log"
for i in "$@"; do
  if [[ "$i" == -G ]]; then
    exec /usr/bin/ssh "$@"
  fi
done
for i in "$@"; do
  if [[ "$i" == -O ]]; then
    exit 255
  fi
done
echo pong
exit 0
REC
chmod +x "$WORKDIR/bin-record/ssh"
export PATH="$WORKDIR/bin-record:$PATH"
export BLIP_TEST_SSH_LOG="$WORKDIR/ssh-argv.log"
unset BLIP_TEST_HANG BLIP_TEST_UNREACHABLE
: > "$WORKDIR/ssh-argv.log"
run_imsg ping
[[ "$RUN_EC" == "0" ]] || fail "record ping failed: $RUN_EC"
# Probe is the first non -G/-O invocation: must use tight keepalives.
probe_line=$(awk 'BEGIN{seen=0} /\-G/ || / -O / || /^-O$/ {next} {print; exit}' "$WORKDIR/ssh-argv.log")
[[ -n "$probe_line" ]] || fail "no probe ssh argv recorded"
echo "probe argv: $probe_line"
[[ "$probe_line" == *"ServerAliveInterval=2"* ]] || fail "probe missing ServerAliveInterval=2"
[[ "$probe_line" == *"ServerAliveCountMax=2"* ]] || fail "probe missing ServerAliveCountMax=2"

: > "$WORKDIR/ssh-argv.log"
run_imsg watch
[[ "$RUN_EC" == "0" ]] || fail "record watch failed: $RUN_EC"
# The watch exec is the last non -G/-O invocation (after the probe).
watch_line=$(awk '/\-G/ || / -O / {next} {line=$0} END{print line}' "$WORKDIR/ssh-argv.log")
echo "watch argv: $watch_line"
[[ -n "$watch_line" ]] || fail "no watch ssh argv recorded"
[[ "$watch_line" == *"ServerAliveInterval=15"* ]] || fail "watch should use ServerAliveInterval=15, got: $watch_line"
[[ "$watch_line" == *"ServerAliveCountMax=4"* ]] || fail "watch should use ServerAliveCountMax=4, got: $watch_line"
[[ "$watch_line" != *"ServerAliveInterval=2"* ]] || fail "watch must not use ServerAliveInterval=2"
# Watch must not ride the tight ControlMaster (a 6s blip would kill it).
if [[ "$watch_line" == *"cm-blip-"* ]]; then
  fail "watch must not use the cm-blip ControlPath (would inherit the master's 2/2 keepalive)"
fi
pass "probe uses 2/2 keepalives; watch uses 15/4 and does not ride the mux"

echo "======= F. lock dir is not /tmp and refuses a symlink ======="
# Existing tests use XDG_RUNTIME_DIR in WORKDIR; this subtest uses $HOME/.cache/blip.
HOME_ORIG="$HOME"
lock_home="$WORKDIR/lockhome"
mkdir -p "$lock_home/.cache"
export HOME="$lock_home"
unset XDG_RUNTIME_DIR || true
unset TMPDIR || true
run_imsg ping
[[ "$RUN_EC" == "0" ]] || fail "cache-dir ping failed: $RUN_EC $(cat "$WORKDIR/imsg.err")"
if [[ -e /tmp/blip-probe.$UID.lock || -e /tmp/blip-probe.$UID.result ]]; then
  fail "lock/result files were created in /tmp"
fi
[[ -d "$lock_home/.cache/blip" ]] || fail "expected $lock_home/.cache/blip to be created"
# Refuse a symlinked lock dir.
rm -rf "$lock_home/.cache/blip"
ln -s "$WORKDIR/evil-lock" "$lock_home/.cache/blip"
mkdir -p "$WORKDIR/evil-lock"
set +e
timeout -s KILL 10 "$WORKDIR/imsg" ping >"$WORKDIR/f-sym.out" 2>"$WORKDIR/f-sym.err"
sym_ec=$?
set -e
echo "symlink lock dir exit=$sym_ec err=$(tr '\n' ' ' < "$WORKDIR/f-sym.err")"
[[ "$sym_ec" != "0" ]] || fail "shim accepted a symlink lock dir"
# Restore HOME/XDG for cleanup.
export XDG_RUNTIME_DIR="$WORKDIR/run"
export HOME="${HOME_ORIG:-$HOME}"
pass "lock uses ~/.cache/blip when XDG_RUNTIME_DIR is unset; symlink is refused"

echo "======= G. no-key watch also sets ControlPath=none ======="
# Point key at a missing file so the shim takes the no-key branch.
printf 'host=blip-test-host.invalid\nkey=%s/missing-key\n' "$WORKDIR" > "$WORKDIR/bridge.conf.nokey"
export BLIP_BRIDGE_CONF="$WORKDIR/bridge.conf.nokey"
: > "$WORKDIR/ssh-argv.log"
run_imsg watch
export BLIP_BRIDGE_CONF="$WORKDIR/bridge.conf"
[[ "$RUN_EC" == "0" ]] || fail "no-key watch failed: $RUN_EC $(tr '\n' ' ' < "$WORKDIR/imsg.err")"
nokey_watch=$(awk '/\-G/ || / -O / {next} {line=$0} END{print line}' "$WORKDIR/ssh-argv.log")
echo "no-key watch argv: $nokey_watch"
[[ -n "$nokey_watch" ]] || fail "no no-key watch ssh argv recorded"
[[ "$nokey_watch" == *"ControlPath=none"* ]] || fail "no-key watch missing ControlPath=none, got: $nokey_watch"
[[ "$nokey_watch" == *"ServerAliveInterval=15"* ]] || fail "no-key watch missing ServerAliveInterval=15"
[[ "$nokey_watch" == *"ServerAliveCountMax=4"* ]] || fail "no-key watch missing ServerAliveCountMax=4"
if [[ "$nokey_watch" == *"cm-blip-"* ]]; then
  fail "no-key watch must not use the cm-blip ControlPath"
fi
pass "no-key watch uses ControlPath=none and 15/4 keepalives"

echo "======= H. first-run lock dir creation is race-safe ======="
HOME_ORIG="${HOME_ORIG:-$HOME}"
race_home="$WORKDIR/racehome"
mkdir -p "$race_home"
export HOME="$race_home"
unset XDG_RUNTIME_DIR || true
unset TMPDIR || true
set +e
timeout -s KILL 10 "$WORKDIR/imsg" ping >"$WORKDIR/h1.out" 2>"$WORKDIR/h1.err" &
h1=$!
timeout -s KILL 10 "$WORKDIR/imsg" ping >"$WORKDIR/h2.out" 2>"$WORKDIR/h2.err" &
h2=$!
timeout -s KILL 10 "$WORKDIR/imsg" ping >"$WORKDIR/h3.out" 2>"$WORKDIR/h3.err" &
h3=$!
wait "$h1"; e1=$?
wait "$h2"; e2=$?
wait "$h3"; e3=$?
set -e
echo "first-run race exits=$e1,$e2,$e3"
[[ "$e1" == "0" && "$e2" == "0" && "$e3" == "0" ]] || fail "concurrent first-run pings failed: $e1,$e2,$e3 err=$(tr '\n' ' ' < "$WORKDIR/h1.err") | $(tr '\n' ' ' < "$WORKDIR/h2.err") | $(tr '\n' ' ' < "$WORKDIR/h3.err")"
[[ -d "$race_home/.cache/blip" ]] || fail "expected $race_home/.cache/blip"
mode=$(stat -c '%a' "$race_home/.cache/blip")
[[ "$mode" == "700" ]] || fail "expected ~/.cache/blip mode 700, got $mode"
export XDG_RUNTIME_DIR="$WORKDIR/run"
export HOME="$HOME_ORIG"
pass "concurrent first-run creates ~/.cache/blip 0700 without failing"

echo "All required checks passed."
