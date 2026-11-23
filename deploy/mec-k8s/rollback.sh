#!/usr/bin/env bash
# 되돌리기 — 앱: `kubectl rollout undo`(backend·web 의 직전 ReplicaSet). DB 복원은 **명시 확인이 있을 때만**.
# 사용: SL_K8S_APP_ENV=<앱 env> bash deploy/mec-k8s/rollback.sh
#       SL_CONFIRM_DB_RESTORE=yes SL_K8S_APP_ENV=<앱 env> bash deploy/mec-k8s/rollback.sh --with-db <backup-….sql.gz> --confirm-namespace <네임스페이스>
#         → ① 현재 DB 다시 백업(rollback-pre) ② backend 0 ③ backend·web 이미지 되돌림 ④ 복원 Job(replace: 운영 DB 를 비켜 두고 새로 복원 · 지우지 않음)
#           ⑤ backend 다시 1 → 준비 ⑥ 스모크(--any-sha)
#   ⚠ 앱만 되돌릴 때: 기존 DB 마이그레이션은 앞으로만 간다(확장형) — 옛 판이 새 스키마에서 도는 것은 compose rollback 과 같은 전제다.
#   ⚠ 첫 배포(직전 판 없음)면 rollout undo 가 할 것이 없다 → INFO 로 알리고 넘어간다.
# 종료: 0 PASS · 1 FAIL · 2 사용법/확인 없음 · 4 다른 배포 진행 중
source "$(dirname "$0")/lib.sh"
WITHDB=""; CONFIRM_NS=""
while [ $# -gt 0 ]; do case "$1" in --with-db) WITHDB="$2"; shift 2 ;; --confirm-namespace) CONFIRM_NS="$2"; shift 2 ;; *) echo "모르는 인자 $1"; exit 2 ;; esac; done
load_values || exit 2
APP_ENV="${SL_K8S_APP_ENV:-}"; SMOKE="${SL_K8S_SMOKE:-node $REPO/deploy/mec/smoke.mjs}"
RUN_ID="rb$(date +%Y%m%d-%H%M%S)"; RUN="${SL_K8S_RUNS_DIR:-$K8S_DIR/runs}/$RUN_ID"; mkdir -p "$RUN"
if [ -n "$WITHDB" ]; then
  [ "${SL_CONFIRM_DB_RESTORE:-}" = "yes" ] || { echo "DB 복원은 SL_CONFIRM_DB_RESTORE=yes 가 있어야 한다(데이터가 백업 시점으로 돌아간다)"; exit 2; }
  [ "$CONFIRM_NS" = "$NS" ] || { echo "--confirm-namespace 가 values NAMESPACE($NS)와 같아야 한다(엉뚱한 회사 DB 를 되돌리지 않게)"; exit 2; }
  [[ "$WITHDB" =~ ^backup-[A-Za-z0-9._-]+\.sql\.gz$ ]] || { echo "백업 이름은 백업 PVC 안 파일 이름(backup-….sql.gz)"; exit 2; }
fi
deploy_lock "rollback $RUN_ID" || exit 4
undo() { local d="$1"
  local n; n=$(K rollout history "deployment/$d" 2>/dev/null | grep -cE '^[0-9]+ ' || true)
  if [ "${n:-0}" -lt 2 ]; then echo "  INFO $d 직전 판 없음(첫 배포) — 그대로"; return 0; fi
  K rollout undo "deployment/$d" > "$RUN/undo-$d.log" 2>&1 || { echo "FAIL rollout undo $d"; exit 1; }
  echo "  PASS $d ← 직전 판"; }
if [ -n "$WITHDB" ]; then
  say "1) 현재 DB 다시 백업(되돌리기 전)"
  run_job backup "sl-backup-$RUN_ID" "$RUN/backup.log" --set BACKUP_LABEL=rollback-pre || { tail -3 "$RUN/backup.log"; echo "FAIL 현재 DB 백업 실패 — 복원하지 않는다"; exit 1; }
  tail -1 "$RUN/backup.log" | sed 's/^/  /'
  say "2) backend 0 → 이미지 되돌림"
  K scale deployment/sl-backend --replicas=0 > "$RUN/scale0.log" 2>&1 || { echo "FAIL backend 0"; exit 1; }
  undo sl-backend; undo sl-web
  say "3) DB 복원(운영 DB 는 비켜 두고 지우지 않음)"
  if ! run_job restore "sl-restore-$RUN_ID" "$RUN/restore.log" --set RESTORE_MODE=replace --set "RESTORE_FILE=$WITHDB" --set RESTORE_CONFIRM=yes; then
    tail -4 "$RUN/restore.log" | sed 's/^/  /'; echo "FAIL 복원(rc $JOB_RC) — restore.sh 가 비켜 둔 DB 를 제자리로 돌렸는지 로그 확인 · backend 다시 1"
    K scale deployment/sl-backend --replicas=1 >/dev/null 2>&1; exit 1; fi
  tail -2 "$RUN/restore.log" | sed 's/^/  /'
  K scale deployment/sl-backend --replicas=1 > "$RUN/scale1.log" 2>&1 || { echo "FAIL backend 1"; exit 1; }
else
  say "1) 이미지 되돌림(DB 무변경)"
  undo sl-backend; undo sl-web
fi
say "4) 준비 확인"
K rollout status deployment/sl-backend --timeout="$ROLLOUT_TIMEOUT" > "$RUN/rollout.log" 2>&1 || { echo "FAIL backend 준비 안 됨"; exit 1; }
K rollout status deployment/sl-web --timeout="$ROLLOUT_TIMEOUT" >> "$RUN/rollout.log" 2>&1 || { echo "FAIL web 준비 안 됨"; exit 1; }
echo "  PASS backend·web 준비"
if [ -n "$APP_ENV" ] && [ -f "$APP_ENV" ]; then
  tls=(); [ "$V_SMOKE_TLS" = "insecure" ] && tls=(--tls internal)
  $SMOKE --url "https://$V_PUBLIC_HOST" --env "$APP_ENV" --any-sha "${tls[@]}" > "$RUN/smoke.log" 2>&1 || { tail -8 "$RUN/smoke.log"; echo "FAIL 되돌린 뒤 스모크"; exit 1; }
  echo "  PASS 스모크"
else echo "  INFO SL_K8S_APP_ENV 없음 — 스모크 생략(사람이 확인할 것)"; fi
echo "PASS 되돌리기 · 기록 $RUN"
