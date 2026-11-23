#!/usr/bin/env bash
# 상태 — 쓰기 없음. 워크로드·파드·PVC·Ingress·최근 Job, 배포된 이미지 ↔ images.lock, 공개 헬스.
# 사용: bash deploy/mec-k8s/status.sh [--describe]   종료: 0 정상 · 1 이상 있음 · 2 값 오류
source "$(dirname "$0")/lib.sh"
load_values || exit 2
bad=0; sel=app.kubernetes.io/part-of=safeledger
say "워크로드($NS · $CTX)"
K get deployment,statefulset,cronjob -l "$sel" -o wide 2>&1 | sed 's/^/  /'
say "파드"
K get pods -l "$sel" -o wide 2>&1 | sed 's/^/  /'
nr=$(K get pods -l "$sel" -o 'jsonpath={range .items[*]}{.metadata.name} {.status.phase} {range .status.containerStatuses[*]}{.ready}{end}{"\n"}{end}' 2>/dev/null | awk '$2=="Running" && $3 !~ /true/ {c++} $2!="Running" && $2!="Succeeded" {c++} END {print c+0}')
[ "${nr:-0}" = "0" ] || { echo "  FAIL 준비 안 된 파드 $nr"; bad=1; }
say "PVC · Ingress · 최근 Job"
K get pvc -l "$sel" 2>&1 | sed 's/^/  /'
K get ingress 2>&1 | sed 's/^/  /'
K get jobs -l "$sel" --sort-by=.metadata.creationTimestamp 2>&1 | tail -8 | sed 's/^/  /'
lastbk=$(K get jobs -l app.kubernetes.io/name=sl-db-backup --sort-by=.metadata.creationTimestamp -o 'jsonpath={range .items[*]}{.metadata.name} {.status.succeeded}{.status.failed}{"\n"}{end}' 2>/dev/null | tail -1)
echo "  마지막 백업 Job: ${lastbk:-없음}(성공 1 · 실패 숫자 뒤)"
say "배포된 이미지 ↔ images.lock"
if [ -f "$LOCK" ]; then
  K get deployment -l "$sel" -o 'jsonpath={range .items[*]}{.metadata.name} {.spec.template.spec.containers[0].image}{"\n"}{end}' 2>/dev/null | while read -r d img; do
    dg="${img##*@}"; grep -q "=$dg$" "$LOCK" && echo "  PASS $d $dg(lock 과 같음)" || echo "  WARN $d $img(lock 에 없는 다이제스트)"; done
else echo "  INFO images.lock 없음"; fi
[ "${1:-}" = "--describe" ] && { say "describe(준비 안 된 파드)"; K get pods -l "$sel" -o name | while read -r p; do K describe "$p" | tail -25; done; }
say "공개 헬스 https://$V_PUBLIC_HOST/api/actuator/health"
h=$(node -e "fetch(process.argv[1],{signal:AbortSignal.timeout(20000)}).then(async r=>{const j=await r.json().catch(()=>({}));console.log(r.status+' '+(j.status||'?'))}).catch(e=>console.log('ERR '+e.message))" "https://$V_PUBLIC_HOST/api/actuator/health")
echo "  $h"; [ "$h" = "200 UP" ] || bad=1
echo "  로그: kubectl --context $CTX -n $NS logs deploy/sl-backend --since=1h | tail -200"
echo "        kubectl --context $CTX -n $NS logs deploy/sl-backend | grep schema-parity"
echo "        kubectl --context $CTX -n $NS logs deploy/sl-web --since=1h"
echo "        kubectl --context $CTX -n $NS logs job/<Job 이름>     (마이그레이션·백업·복원)"
[ "$bad" = "0" ] && echo "상태 정상" || echo "상태 이상 있음"
exit $bad
