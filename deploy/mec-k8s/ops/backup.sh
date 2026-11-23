#!/usr/bin/env bash
# DB 백업(파드 안) — deploy/mec/backup.sh 와 같은 판정을 K8s 접속 값으로.
#   pg_dump(DB 전체 · 모든 스키마 = public + mec_ops 마이그레이션 이력) → gzip → gzip -t → COPY ≥ 1 → sha256 → 행 수 스냅숏 → 600.
#   이력 표가 DB 에 있으면 덤프에도 있어야 한다(없으면 FAIL — 복원 뒤 마이그레이션 판단 근거가 사라진다).
#   보존: BACKUP_KEEP_DAYS 일 지난 backup-*.sql.gz(+ .sha256 · .counts.tsv) 삭제 — 방금 만든 파일은 절대 안 지운다.
# 사용: backup.sh [라벨]   출력 끝 줄: PASS 백업 <경로> · <크기> · 표 COPY <n> · sha256 <앞16>
# 종료: 0 PASS · 1 FAIL
source "$(dirname "$0")/lib.sh"
umask 077
label="${1:-manual}"; case "$label" in *[!a-z0-9-]*|'') echo "FAIL 라벨 형식"; exit 1 ;; esac
mkdir -p "$BACKUP_DIR" || { echo "FAIL 백업 폴더 $BACKUP_DIR"; exit 1; }
ts=$(date +%Y%m%d-%H%M%S); base="backup-${label}-${ts}.sql.gz"; f="$BACKUP_DIR/$base"
pg_isready -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME" >/dev/null 2>&1 || { echo "FAIL DB 응답 없음 — 백업 못 함"; exit 1; }
set -o pipefail
# --no-owner --no-privileges = 관리형 DB·다른 사용자로 복원할 때 이식성(compose db-backup 의 --no-owner 와 같은 뜻)
if ! pg_dump -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME" --no-owner --no-privileges | gzip > "$f"; then rm -f "$f"; echo "FAIL pg_dump 실패"; exit 1; fi
gzip -t "$f" || { rm -f "$f"; echo "FAIL gzip 손상"; exit 1; }
lines=$(gzip -dc "$f" | grep -c '^COPY ' || true); [ "$lines" -gt 0 ] || { echo "FAIL 덤프에 COPY 0 — 빈 백업 $f"; exit 1; }
hist=$(pq "$DB_NAME" -c "select count(*) from information_schema.tables where table_schema='mec_ops' and table_name='schema_history'" 2>/dev/null | tr -d '[:space:]')
if [ "$hist" = "1" ]; then
  nh=$(gzip -dc "$f" | grep -c '^COPY mec_ops\.schema_history ' || true); [ "${nh:-0}" -gt 0 ] || { echo "FAIL DB 에 마이그레이션 이력이 있는데 덤프에 mec_ops.schema_history 가 없다 $f"; exit 1; }   # grep -q 는 첫 일치에서 끝나 gzip 이 SIGPIPE → pipefail 로 거짓 FAIL(2026-11-04 MEC 실측) → grep -c 로 끝까지 읽는다
  hinfo=" · 이력 포함"
else hinfo=" · 이력 표 없음(migrate.mjs 이전)"; fi
(cd "$BACKUP_DIR" && sha256sum "$base" > "$base.sha256") || { echo "FAIL sha256"; exit 1; }
pq "$DB_NAME" -F $'\t' -c "select relname, n_live_tup from pg_stat_user_tables order by relname" > "$f.counts.tsv" 2>/dev/null || true
chmod 600 "$f" "$f.sha256" "$f.counts.tsv" || { echo "FAIL 백업 파일 권한(600) 설정 실패 $f"; exit 1; }
# 보존 — 방금 만든 것 제외 · 숫자 아니면 지우지 않는다
keep="${BACKUP_KEEP_DAYS:-14}"; removed=0
if [[ "$keep" =~ ^[0-9]+$ ]] && [ "$keep" -ge 1 ]; then
  while IFS= read -r old; do [ -n "$old" ] || continue; [ "$(basename "$old")" = "$base" ] && continue
    rm -f "$old" "$old.sha256" "$old.counts.tsv" && removed=$((removed+1)); done < <(find "$BACKUP_DIR" -maxdepth 1 -name 'backup-*.sql.gz' -mtime +"$keep" -print)
fi
echo "INFO 보존 ${keep}일 · 지운 옛 백업 $removed"
echo "PASS 백업 $f · $(du -h "$f" | cut -f1) · 표 COPY $lines$hinfo · sha256 $(cut -c1-16 "$f.sha256")"
