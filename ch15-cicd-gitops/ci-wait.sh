#!/bin/bash
# usage: ci-wait.sh REPO SHA
# Commit SHA의 Pipeline이 끝날 때까지 기다린 뒤, 결과와 걸린 시간, 단계별 결과를 찍는다
# Token은 ~/.gitea-token에서 읽는다(화면에 찍지 않는다)
G=http://10.0.1.10:3000/api/v1/repos/short/$1
set +x
set -euo pipefail
[[ $1 == api && $2 =~ ^[0-9a-f]{7,39}$ ]] && set -- api "$(git -C "$HOME/api" rev-parse --verify "$2")"
[[ $1 == api && $2 =~ ^[0-9a-f]{40}$ ]] || exit 2
fetch() {
  printf "Authorization: token %s\n" "$(cat ~/.gitea-token)" |
    curl --max-time 20 -fsS -H @- "$G/$1"
}
limit=$((SECONDS+300))
while :; do
  st=$(fetch "commits/$2/status" | python3 -c 'import sys,json; print(json.load(sys.stdin)["state"])')
  case $st in success|failure|error) break;; esac
  if (( SECONDS >= limit )); then echo "CI timeout" >&2; exit 1; fi
  sleep 3
done
run=$(fetch "actions/runs?head_sha=$2" | python3 -c '
import sys, json, datetime as D
r = next(x for x in json.load(sys.stdin)["workflow_runs"] if x["head_sha"] == sys.argv[1])
t = lambda s: D.datetime.fromisoformat(s.replace("Z", "+00:00"))
print("run #%d %s: %s (%ds)" % (r["run_number"], r["display_title"], r["conclusion"],
      (t(r["completed_at"]) - t(r["started_at"])).seconds), file=sys.stderr)
print(int(r["id"]))' "$2")
job=$(fetch "actions/runs/$run/jobs" | python3 -c '
import sys, json
j = json.load(sys.stdin)["jobs"][0]
for s in j["steps"]:
    print("  %-11s %s" % (s["name"], s["conclusion"]), file=sys.stderr)
print(int(j["id"]))')
fetch "actions/jobs/$job/logs" | grep -Eo 'test: GET /a1b2c3 -> [0-9]{3} [(]want 302[)]'
