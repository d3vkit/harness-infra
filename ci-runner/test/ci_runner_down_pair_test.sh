#!/usr/bin/env bash
# Regression test for `ci-runner <app> down-pair N`: autoscaling's scale-down must refuse
# when GitHub reports the runner busy or unavailable, and stop only the requested pair
# (VEN-1614). Fakes docker/curl, so no daemon or network is needed.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CLI="$ROOT/ci-runner/bin/ci-runner"
COMPOSE="$ROOT/ci-runner/compose.yaml"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fake_bin="$tmp/bin"
mkdir -p "$fake_bin"
cat > "$fake_bin/docker" <<'SHIM'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_DOCKER_LOG"
if [ "${1:-}" = "ps" ]; then
  case "$*" in
    *" -q "*) printf '%s\n' "${FAKE_RUNNER_CID:-}" ;;
    *) printf '%s\n' "$FAKE_PROJECTS" ;;
  esac
  exit 0
fi
if [ "${1:-}" = "exec" ]; then
  [ "${FAKE_WORKER_RUNNING:-0}" = "1" ] && exit 0
  exit 1
fi
exit 0
SHIM
cat > "$fake_bin/curl" <<'SHIM'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_CURL_LOG"
if [ "${FAKE_CURL_FAIL:-0}" = "1" ]; then
  echo "curl: (7) Failed to connect" >&2
  exit 7
fi
printf '%s\n%s\n' "$FAKE_RUNNERS_JSON" "${FAKE_HTTP_CODE:-200}"
SHIM
chmod +x "$fake_bin/docker" "$fake_bin/curl"

fail() { echo "FAIL  $*" >&2; exit 1; }

idle_json='{"runners":[{"id":1,"name":"kyra-mac-runner-1","busy":false},{"id":2,"name":"kyra-mac-runner-2","busy":false}]}'
busy_json='{"runners":[{"id":2,"name":"kyra-mac-runner-2","busy":true}]}'
projects=$'kyra-runner-1\nkyra-runner-2'

run_down_pair() {
  PATH="$fake_bin:$PATH" GITHUB_PAT=fake-token \
    FAKE_DOCKER_LOG="$dlog" FAKE_CURL_LOG="$clog" FAKE_PROJECTS="$projects" \
    FAKE_RUNNERS_JSON="${1:-$idle_json}" FAKE_CURL_FAIL="${2:-0}" FAKE_HTTP_CODE="${3:-200}" \
    FAKE_RUNNER_CID="${5:-}" FAKE_WORKER_RUNNING="${6:-0}" \
    "$CLI" kyra down-pair "$4"
}

# Idle pair: stops exactly the requested project.
dlog="$tmp/idle.docker.log"; clog="$tmp/idle.curl.log"; : > "$dlog"; : > "$clog"
run_down_pair "$idle_json" 0 200 2 >/dev/null 2>"$tmp/idle.err" || fail "idle down-pair 2 exited non-zero: $(cat "$tmp/idle.err")"
grep -Fqx -- "compose -p kyra-runner-2 -f $COMPOSE down" "$dlog" || fail "did not stop kyra-runner-2: $(tr '\n' ';' < "$dlog")"
if grep -q 'kyra-runner-1' "$dlog"; then fail "down-pair 2 touched kyra-runner-1"; fi

# Busy pair: refuses before touching docker.
dlog="$tmp/busy.docker.log"; clog="$tmp/busy.curl.log"; : > "$dlog"; : > "$clog"
if run_down_pair "$busy_json" 0 200 2 >/dev/null 2>"$tmp/busy.err"; then
  fail "down-pair should have refused a busy runner"
fi
grep -q 'busy' "$tmp/busy.err" || fail "busy refusal did not explain itself: $(cat "$tmp/busy.err")"
if grep -q 'compose ' "$dlog"; then fail "busy down-pair still called compose: $(tr '\n' ';' < "$dlog")"; fi

# GitHub API failure: refuses rather than stopping blind.
dlog="$tmp/api.docker.log"; clog="$tmp/api.curl.log"; : > "$dlog"; : > "$clog"
if run_down_pair "$idle_json" 1 200 2 >/dev/null 2>"$tmp/api.err"; then
  fail "down-pair should have refused when GitHub was unreachable"
fi
if grep -q 'compose ' "$dlog"; then fail "API-error down-pair still called compose: $(tr '\n' ';' < "$dlog")"; fi

# Missing pair: no-op exit 0, no compose down.
dlog="$tmp/missing.docker.log"; clog="$tmp/missing.curl.log"; : > "$dlog"; : > "$clog"
run_down_pair "$idle_json" 0 200 9 >/dev/null 2>"$tmp/missing.err" || fail "missing pair should be a no-op: $(cat "$tmp/missing.err")"
if grep -q 'compose ' "$dlog"; then fail "missing pair still called compose: $(tr '\n' ';' < "$dlog")"; fi

# Runner absent from GitHub's list: fail closed, do not stop the local pair.
dlog="$tmp/absent.docker.log"; clog="$tmp/absent.curl.log"; : > "$dlog"; : > "$clog"
absent_json='{"runners":[{"id":1,"name":"kyra-mac-runner-1","busy":false}]}'
if run_down_pair "$absent_json" 0 200 2 >/dev/null 2>"$tmp/absent.err"; then
  fail "down-pair should refuse when the runner is absent from GitHub's list"
fi
if grep -q 'compose ' "$dlog"; then fail "absent-runner down-pair still called compose: $(tr '\n' ';' < "$dlog")"; fi

# Local Runner.Worker process: refuse even when GitHub reports idle.
dlog="$tmp/worker.docker.log"; clog="$tmp/worker.curl.log"; : > "$dlog"; : > "$clog"
if run_down_pair "$idle_json" 0 200 2 cid2 1 >/dev/null 2>"$tmp/worker.err"; then
  fail "down-pair should refuse while a local Runner.Worker is running"
fi
grep -q 'Runner.Worker' "$tmp/worker.err" || fail "worker refusal did not explain itself: $(cat "$tmp/worker.err")"
if grep -q 'compose ' "$dlog"; then fail "local-busy down-pair still called compose: $(tr '\n' ';' < "$dlog")"; fi

# Invalid index is rejected before any network/docker call.
dlog="$tmp/bad.docker.log"; clog="$tmp/bad.curl.log"; : > "$dlog"; : > "$clog"
if run_down_pair "$idle_json" 0 200 '../x' >/dev/null 2>"$tmp/bad.err"; then
  fail "down-pair should reject a non-numeric index"
fi
[ ! -s "$dlog" ] && [ ! -s "$clog" ] || fail "invalid index still reached docker/curl"

echo "ci-runner down-pair test: OK (idle stops only pair, busy/absent/local-worker/API-error refuse, missing no-op, bad index rejected)"
