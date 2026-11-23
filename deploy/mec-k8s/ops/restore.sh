#!/usr/bin/env bash
# 복원(파드 안) — deploy/mec/restore-drill.sh(drill) · deploy/mec/rollback.sh --with-db(replace) 와 같은 판정.
# 사용: restore.sh drill   /backups/backup-….sql.gz   → 새 DB restore_drill_<시각> 에 복원 · 운영 DB 와 표 수·행 수·이력 대조 · 훈련 DB 는 남김
#       restore.sh replace /backups/backup-….sql.gz   → RESTORE_CONFIRM=yes 일 때만. 운영 DB 를 <이름>_before_rollback_<시각> 로 비켜 두고 새로 복원
#         (k8s 쪽에서 backend 를 0 으로 내린 뒤에만 부른다 — rollback.sh). 실패하면 비켜 둔 DB 를 제자리로.
# 종료: 0 PASS · 1 FAIL · 2 사용법/확인 없음
source "$(dirname "$0")/lib.sh"
mode="${1:-}"; bk="${2:-}"
case "$mode" in drill|replace) ;; *) echo "사용: restore.sh drill|replace <백업>"; exit 2 ;; esac
case "$bk" in "$BACKUP_DIR"/backup-*.sql.gz) ;; *) echo "FAIL 백업 경로는 $BACKUP_DIR/backup-*.sql.gz 만"; exit 2 ;; esac
check_backup "$bk" || exit 1
set -o pipefail
stamp=$(date +%Y%m%d%H%M%S)
restore_into() { local db="$1"
  pq "$ADMIN_DB" -c "CREATE DATABASE \"$db\"" >/dev/null || { echo "FAIL 새 DB 생성 $db(권한?)"; return 1; }
  pq "$db" -c "CREATE EXTENSION IF NOT EXISTS vector" >/dev/null || { echo "FAIL vector 확장 $db"; return 1; }
  # ON_ERROR_STOP=1 + 종료코드 확인 — 빼면 실패가 성공처럼 보인다(RUNBOOK 283·284차)
  gzip -dc "$bk" | psql -X -q -v ON_ERROR_STOP=1 -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$db" >/dev/null || { echo "FAIL 복원 오류($db)"; return 1; }
}
if [ "$mode" = "drill" ]; then
  db="restore_drill_${stamp}"
  restore_into "$db" || exit 1
  echo "PASS 복원 종료코드 0 → $db"
  diff=0; n=0
  tables=$(public_tables "$db"); live_n=$(public_tables "$DB_NAME" | grep -c . || true)
  for t in $tables; do n=$((n+1))
    a=$(pq "$DB_NAME" -c "select count(*) from public.\"$t\"" 2>/dev/null || echo "?"); b=$(pq "$db" -c "select count(*) from public.\"$t\"" 2>/dev/null || echo "?")
    [ "$a" = "$b" ] || { diff=$((diff+1)); echo "  다름 $t 운영 $a · 복원 $b"; }
  done
  [ "$n" -gt 0 ] && [ "$n" -eq "$live_n" ] || { echo "FAIL 복원 표 $n 개 ≠ 운영 표 $live_n 개"; diff=$((diff+1)); }
  echo "표 $n 개 · 행 수 다름 $diff 개(백업 뒤 새로 쓰인 행이 있으면 다를 수 있다 — 쓰기를 멈추고 재면 0 이어야 한다)"
  ext=$(pq "$db" -c "select count(*) from pg_extension where extname='vector'")
  [ "$ext" = "1" ] && echo "PASS vector 확장 있음" || { echo "FAIL vector 확장 없음"; diff=$((diff+1)); }
  hl=$(hist_fp "$DB_NAME"); hr=$(hist_fp "$db")
  if [ -z "$hl" ]; then echo "INFO 운영 DB 에 마이그레이션 이력 표 없음(migrate.mjs 이전)"
  elif [ "$hl" = "$hr" ]; then echo "PASS 마이그레이션 이력 복원 ${hl%%:*} 줄 · 내용 같음"
  else echo "FAIL 마이그레이션 이력 다름(운영 ${hl%%:*} · 복원 ${hr%%:*})"; diff=$((diff+1)); fi
  [ "$diff" -eq 0 ] && { echo "판정 PASS(훈련 DB $db 는 남겨 둠 — 확인 뒤 사람이 지운다)"; exit 0; } || { echo "판정 FAIL(훈련 DB $db)"; exit 1; }
fi
# replace — 되돌리기
[ "${RESTORE_CONFIRM:-}" = "yes" ] || { echo "FAIL DB 교체는 RESTORE_CONFIRM=yes 가 있어야 한다(데이터가 백업 시점으로 돌아간다)"; exit 2; }
aside="${DB_NAME}_before_rollback_${stamp}"
pq "$ADMIN_DB" -c "select pg_terminate_backend(pid) from pg_stat_activity where datname='${DB_NAME}' and pid<>pg_backend_pid()" >/dev/null || true
pq "$ADMIN_DB" -c "ALTER DATABASE \"${DB_NAME}\" RENAME TO \"$aside\"" >/dev/null || { echo "FAIL 운영 DB 비켜 두기(권한?) — 운영 DB 무변경"; exit 1; }
if restore_into "$DB_NAME" && [ "$(public_tables "$DB_NAME" | grep -c . || true)" -gt 0 ]; then
  echo "PASS 복원 · 이전 DB 는 $aside 로 남김(확인 뒤 사람이 지운다)"; exit 0
fi
echo "FAIL 복원 — 비켜 둔 DB($aside)를 제자리로"
pq "$ADMIN_DB" -c "DROP DATABASE IF EXISTS \"${DB_NAME}\"" >/dev/null; pq "$ADMIN_DB" -c "ALTER DATABASE \"$aside\" RENAME TO \"${DB_NAME}\"" >/dev/null && echo "INFO 운영 DB 원위치" || echo "FAIL 원위치 실패 — 사람 조치: $aside → ${DB_NAME}"
exit 1
