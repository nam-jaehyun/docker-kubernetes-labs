#!/bin/bash
# usage: vulns.sh scan.json   (trivy image --format json의 결과)
# 대상의 종류(debian 같은 OS Package, python-pkg 같은 언어 Package)마다 취약점 수를 심각도별로 세고, 고친 버전이 있는 HIGH·CRITICAL Package를 찍는다
jq -r '.Results[] | "\(.Type): \(.Vulnerabilities // [] | length)개, HIGH·CRITICAL \([.Vulnerabilities[]? | select(.Severity == "HIGH" or .Severity == "CRITICAL")] | length)개, 그중 고친 버전 있음 \([.Vulnerabilities[]? | select((.Severity == "HIGH" or .Severity == "CRITICAL") and .Status == "fixed")] | length)개"' $1
echo "고친 버전이 있는 HIGH·CRITICAL: $(jq -r '[.Results[].Vulnerabilities[]? | select((.Severity == "HIGH" or .Severity == "CRITICAL") and .Status == "fixed") | "\(.PkgName) \(.InstalledVersion)"] | unique | join(", ")' $1)"
