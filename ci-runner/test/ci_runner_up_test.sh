#!/usr/bin/env bash
# Regression test for `ci-runner <app> up`: scaling up must add pairs without killing
# existing ones (VEN-1613). Fakes the docker CLI, so no daemon or network is needed.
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
exit 0
SHIM
chmod +x "$fake_bin/docker"

fail() { echo "FAIL  $*" >&2; exit 1; }

log="$tmp/docker.log"
: > "$log"
PATH="$fake_bin:$PATH" FAKE_DOCKER_LOG="$log" GITHUB_PAT=fake-token \
  "$CLI" kyra up 2 >"$tmp/out" 2>"$tmp/err" || {
    echo "FAIL  ci-runner kyra up 2 exited non-zero" >&2
    cat "$tmp/out" "$tmp/err" >&2
    exit 1
  }

grep -q '^build -t harness-runner:base ' "$log" || fail "up did not build the base image first"
for i in 1 2; do
  grep -Fqx -- "compose -p kyra-runner-$i -f $COMPOSE up -d --no-recreate" "$log" \
    || fail "pair $i was not started with --no-recreate (docker calls: $(tr '\n' ';' < "$log"))"
done

# Any compose up without --no-recreate would let Compose recreate a busy pair on image/config
# drift and kill its job; `up` must also never run `down` or `--force-recreate`.
bad="$(grep -E '^compose ' "$log" | grep -v -- '--no-recreate' || true)"
[ -z "$bad" ] || fail "compose invocation without --no-recreate: $bad"
if grep -Eq '(^| )(down|--force-recreate)( |$)' "$log"; then
  fail "up ran a destructive compose command: $(grep -E '(^| )(down|--force-recreate)( |$)' "$log")"
fi

# Negative self-test: the same assertion must reject a CLI that dropped --no-recreate,
# so a future edit cannot silently turn this green while restoring the old behaviour.
mutant="$tmp/mutant"
mkdir -p "$mutant/bin"
sed 's/ up -d --no-recreate/ up -d/' "$CLI" > "$mutant/bin/ci-runner"
chmod +x "$mutant/bin/ci-runner"
ln -s "$ROOT/ci-runner/apps" "$mutant/apps"
ln -s "$ROOT/ci-runner/compose.yaml" "$mutant/compose.yaml"
ln -s "$ROOT/ci-runner/images" "$mutant/images"
log2="$tmp/mutant-docker.log"
: > "$log2"
PATH="$fake_bin:$PATH" FAKE_DOCKER_LOG="$log2" GITHUB_PAT=fake-token \
  "$mutant/bin/ci-runner" kyra up 2 >/dev/null 2>&1 || true
bad2="$(grep -E '^compose ' "$log2" | grep -v -- '--no-recreate' || true)"
[ -n "$bad2" ] || fail "negative self-test could not detect a CLI missing --no-recreate"

echo "ci-runner up scale test: OK (additive --no-recreate checked, negative self-test caught no-flag mutant)"
