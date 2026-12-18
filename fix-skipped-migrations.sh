#!/bin/bash
# Re-run cluster migrations skipped by a direct pre-bridge (<0.274.0) -> post-bridge upgrade.
# Clones the tsystem-api Deployment pod (SA, env, volumes) into a one-off Job, mounts the
# TinstallerMigrationImage for the installed release, and runs pre+post migrations for
# (FROM, TO]. Mirrors what the upgrade orchestrator does with the load-migrations initContainer.
#
# Usage: curl -sfL https://raw.githubusercontent.com/transpara/transpara/main/fix-skipped-migrations.sh | bash -s -- [--dry-run] [FROM=0.272.0] [TO=<INSTALLER_VERSION>]
set -euo pipefail
NS=${NS:-transpara}
DRY=0; [ "${1:-}" = "--dry-run" ] && { DRY=1; shift; }
FROM=${1:-0.272.0}
TO=${2:-$(kubectl -n $NS get cm tinstaller-state -o jsonpath='{.data.INSTALLER_VERSION}')}
API_IMG=$(kubectl -n $NS get deploy tsystem-api -o jsonpath='{.spec.template.spec.containers[0].image}')
REPO=${API_IMG%%/tsystem-api*}
MIG_IMG="$REPO/tinstaller-migrations:$TO"
JOB=migrations-replay-$(date +%s)
echo "FROM=$FROM TO=$TO DRY_RUN=$DRY"
echo "runner image:     $API_IMG"
echo "migrations image: $MIG_IMG"

PY=$(cat <<EOF
import json, sys, yaml, httpx
from kubernetes import config
config.load_incluster_config()
from app.upgrade.migrations.runner import ClusterMigrationRunner
FROM, TO, NS, DRY = "$FROM", "$TO", "$NS", $DRY
r = ClusterMigrationRunner(); r.load("/shared/migrations")
pending = r.pending_versions(FROM, TO)
print("PENDING", json.dumps(pending), flush=True)
if DRY: sys.exit(0)
url = f"https://github.com/transpara/transpara/releases/download/{TO}/versions.yaml"
raw = yaml.safe_load(httpx.get(url, follow_redirects=True, timeout=30).text)
ctx = {"_raw": raw}
r.run_pre_upgrade(FROM, TO, NS, None, context=ctx); print("PRE_DONE", flush=True)
r.run_post_upgrade(FROM, TO, NS, None, context=ctx); print("POST_DONE", flush=True)
EOF
)

kubectl -n $NS get deploy tsystem-api -o json | jq --arg job "$JOB" --arg mig "$MIG_IMG" --arg py "$PY" '
  .spec.template.spec as $p | ($p.containers[0]) as $c | {
  apiVersion: "batch/v1", kind: "Job",
  metadata: {name: $job, labels: {app: "migrations-replay"}},
  spec: {backoffLimit: 0, ttlSecondsAfterFinished: 86400, template: {spec: {
    serviceAccountName: ($p.serviceAccountName // "tsystem-api"),
    restartPolicy: "Never",
    imagePullSecrets: ($p.imagePullSecrets // []),
    volumes: (($p.volumes // []) + [{name: "migrations", emptyDir: {}}]),
    initContainers: (($p.initContainers // []) + [{
      name: "load-migrations", image: $mig,
      command: ["sh", "-c", "cp -a /migrations/. /shared/migrations/"],
      volumeMounts: [{name: "migrations", mountPath: "/shared/migrations"}]}]),
    containers: [{
      name: "migrate", image: $c.image,
      command: ["python", "-c", $py],
      env: ($c.env // []), envFrom: ($c.envFrom // []),
      volumeMounts: (($c.volumeMounts // []) + [{name: "migrations", mountPath: "/shared/migrations"}])}]
  }}}}' | kubectl apply -f -

echo "waiting for job/$JOB ..."
# The two helpers run standalone. Check the same Job snapshot for failure and
# completion, including in modes that never update the migration marker.
deadline=$((SECONDS + 1200))
result="timed out"
summary=""
while (( SECONDS < deadline )); do
  if ! status=$(kubectl -n "$NS" get job "$JOB" -o json --request-timeout=15s |
    jq -ser '
      if length != 1 then error("expected one Job") else .[0].status end |
      def positive(name): any(.conditions[]?; .type == name and .status == "True");
      (if (.failed // 0) != 0 or positive("Failed") or positive("FailureTarget") then "failed"
       elif positive("Complete") and .succeeded == 1 then "complete"
       elif positive("Complete") then "unconfirmed"
       else "pending" end) as $state |
      [$state, (.succeeded // 0), (.failed // 0)] | @tsv'); then
    result="status unavailable"
    break
  fi
  read -r state succeeded failed <<< "$status"
  summary="Job result: succeeded=$succeeded failed=$failed"
  if (( SECONDS >= deadline )); then break; fi
  if [[ "$state" != pending ]]; then
    result=$state
    break
  fi
  sleep 5
done

kubectl -n "$NS" logs "job/$JOB" -c migrate --tail=-1 --request-timeout=30s ||
  echo "WARN: could not read logs for job/$JOB" >&2
if [[ -n "$summary" ]]; then echo "$summary"; fi
if [[ "$result" != complete ]]; then
  echo "ERROR: job/$JOB $result. Inspect the Job before retrying." >&2
  exit 1
fi
if [[ "$DRY" == 0 ]]; then
  kubectl -n "$NS" patch cm tinstaller-state --type merge -p "{\"data\":{\"MIGRATIONS_APPLIED_THROUGH\":\"$TO\"}}" || {
    rc=$?
    echo "ERROR: job/$JOB completed but the migration marker update failed." >&2
    exit "$rc"
  }
  echo "tinstaller-state MIGRATIONS_APPLIED_THROUGH=$TO"
fi
