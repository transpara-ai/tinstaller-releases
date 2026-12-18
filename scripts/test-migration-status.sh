#!/usr/bin/env bash
# Exercise both standalone helpers offline. No real kubectl or cluster is needed.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export NS=transpara

# Advance Bash's clock instead of spending 20 minutes on a timeout.
sleep() {
  echo poll >> "$tmp/calls"
  if [[ "$scenario" != delayed ]]; then SECONDS=$((SECONDS + 1200)); fi
}

# A kubectl stub runs in a subshell. Advance the caller's clock when it reads
# the returned status to simulate a successful request crossing the deadline.
read() {
  # Forward the helper's own read options, including -r.
  # shellcheck disable=SC2162
  builtin read "$@" || return
  if [[ "$scenario" == late ]]; then SECONDS=$((SECONDS + 1200)); fi
}

kubectl() {
  local success='{"status":{"succeeded":1,"conditions":[{"type":"Complete","status":"True"}]}}'
  case " $* " in
    *" get deploy "*" jsonpath="*) echo example.invalid/tsystem-api:0.274.0 ;;
    *" get deploy "*) echo '{"spec":{"template":{"spec":{"containers":[{"image":"example.invalid/tsystem-api:0.274.0"}]}}}}' ;;
    *" get jobs "*) return 0 ;;
    *" apply "*) cat > "$tmp/job" ;;
    *" get job "*)
      if [[ "$scenario" == delayed ]] && ! grep -qx poll "$tmp/calls"; then
        echo '{"status":{"active":1}}'
        return 0
      fi
      case "$scenario" in
        failed) echo '{"status":{"failed":1,"conditions":[{"type":"Failed","status":"True"}]}}' ;;
        counter) echo '{"status":{"failed":1}}' ;;
        failure-target) echo '{"status":{"conditions":[{"type":"FailureTarget","status":"True"}]}}' ;;
        conflict) echo '{"status":{"succeeded":1,"failed":1,"conditions":[{"type":"Complete","status":"True"}]}}' ;;
        condition) echo '{"status":{"conditions":[{"type":"Failed","status":"True"}]}}' ;;
        incomplete) echo '{"status":{"conditions":[{"type":"Complete","status":"True"}]}}' ;;
        pending) echo '{"status":{"active":1}}' ;;
        unconfirmed) echo '{"status":{"succeeded":1,"conditions":[{"type":"Complete","status":"False"}]}}' ;;
        unreadable) echo "$success"; return 1 ;;
        invalid) echo '{' ;;
        multiple) echo "$success"; echo "$success" ;;
        empty) return 0 ;;
        *) echo "$success" ;;
      esac ;;
    *" logs "*)
      echo logs >> "$tmp/calls"
      if [[ "$scenario" == no-logs || "$scenario" == failure-target ]]; then return 1; fi
      echo 'simulated Job logs' ;;
    *" patch cm tinstaller-state "*)
      echo "$*" >> "$tmp/patch"
      if [[ "$scenario" == patch-error ]]; then return 17; fi ;;
    *) echo "Unexpected kubectl call: $*" >&2; return 1 ;;
  esac
}

fail() {
  echo "FAIL: $script $scenario $mode ($1)" >&2
  cat "$tmp/output" >&2
  exit 1
}

check() {
  local scenario=$1 mode=$2 expected=$3 patch=$4 rc
  shift 4
  : > "$tmp/calls"; : > "$tmp/patch"; : > "$tmp/job"
  # Keep errexit active inside the script, even when testing an expected failure.
  set +e
  # shellcheck disable=SC1090
  ( source "$root/$script" "$@" 0.272.0 0.274.0 ) > "$tmp/output" 2>&1
  rc=$?
  set -e
  [[ $rc == "$expected" ]] || fail "exit $rc, expected $expected"
  [[ -s "$tmp/job" ]] || fail 'missing Job'
  jq -e '.kind == "Job"' "$tmp/job" >/dev/null || fail 'invalid Job'
  grep -qx logs "$tmp/calls" || fail 'no log attempt'
  if [[ "$patch" == yes ]]; then
    [[ $(wc -l < "$tmp/patch") -eq 1 ]] || fail 'expected one marker update'
    grep -Fq '"MIGRATIONS_APPLIED_THROUGH":"0.274.0"' "$tmp/patch" || fail 'wrong marker'
  else
    [[ ! -s "$tmp/patch" ]] || fail 'unexpected marker update'
  fi
  case "$scenario" in
    failed|condition|counter|conflict|failure-target) grep -q 'ERROR: job/.* failed' "$tmp/output" || fail 'missing failure diagnostic' ;;
    incomplete) grep -q 'unconfirmed' "$tmp/output" || fail 'missing unconfirmed diagnostic' ;;
    pending|unconfirmed|late) grep -q 'timed out' "$tmp/output" || fail 'missing timeout diagnostic' ;;
    unreadable|empty|invalid|multiple) grep -q 'status unavailable' "$tmp/output" || fail 'missing read diagnostic' ;;
    delayed) grep -qx poll "$tmp/calls" || fail 'did not wait' ;;
    patch-error) grep -q 'marker update failed' "$tmp/output" || fail 'missing marker diagnostic' ;;
    no-logs) grep -q 'WARN' "$tmp/output" || fail 'missing log warning' ;;
  esac
  echo "PASS $script $scenario $mode"
}

for script in migration.sh fix-skipped-migrations.sh; do
  check complete full 0 yes
  check delayed full 0 yes
  check no-logs full 0 yes
  check patch-error full 17 yes
  for outcome in failed condition counter failure-target conflict incomplete pending unconfirmed late unreadable empty invalid multiple; do
    check "$outcome" full 1 no
  done
  check complete dry 0 no --dry-run
  check failed dry 1 no --dry-run
done
script=migration.sh
check complete only 0 no --only enable_tcache_auth
check failed only 1 no --only enable_tcache_auth
