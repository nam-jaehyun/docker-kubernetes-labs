#!/bin/bash
# usage: ci-wait.sh REPO SHA
# Commit SHA의 Pipeline이 끝날 때까지 기다린 뒤, 결과, 걸린 시간, 단계별 결과, 시험·Scan·서명 줄을 찍는다
# Token은 ~/.gitea-token에서 읽는다(화면에 찍지 않는다)
G=http://10.0.1.10:3000/api/v1/repos/short/$1
A="Authorization: token $(cat ~/.gitea-token)"
while :; do
  st=$(curl -s $G/commits/$2/status | python3 -c 'import sys,json; print(json.load(sys.stdin)["state"])')
  case $st in success|failure|error) break;; esac
  sleep 3
done
curl -s -H "$A" "$G/actions/runs?head_sha=$(git -C ~/$1 rev-parse $2)" | python3 -c '
import sys, json, datetime as D
r = json.load(sys.stdin)["workflow_runs"][0]
t = lambda s: D.datetime.fromisoformat(s.replace("Z", "+00:00"))
print("run #%d %s: %s (%ds)" % (r["run_number"], r["display_title"], r["conclusion"],
      (t(r["completed_at"]) - t(r["started_at"])).seconds))
print(r["id"], file=open("/tmp/ci-run", "w"))'
curl -s -H "$A" $G/actions/runs/$(cat /tmp/ci-run)/jobs | python3 -c '
import sys, json
j = json.load(sys.stdin)["jobs"][0]
print("  " + " ".join("%s=%s" % (s["name"], s["conclusion"]) for s in j["steps"]))
print(j["id"], file=open("/tmp/ci-job", "w"))'
curl -s -H "$A" $G/actions/jobs/$(cat /tmp/ci-job)/logs | grep -oE '(test: |Total: |signed: sha256).*'
