#!/usr/bin/env bash
# ops 이미지 공용(파드 안에서 돈다) — 접속 값은 Secret sl-db 의 env(DB_HOST·DB_PORT·DB_NAME·DB_USER) + PGPASSWORD.
#   비밀 값은 출력하지 않는다. psql 접속 명령도 출력하지 않는다.
set -u
: "${DB_HOST:?DB_HOST}" "${DB_PORT:?DB_PORT}" "${DB_NAME:?DB_NAME}" "${DB_USER:?DB_USER}"
# 관리용 DB(CREATE/ALTER DATABASE 를 낼 자리) — 관리형 DB 에서 postgres 가 막혀 있으면 OPS_ADMIN_DB 로 바꾼다
ADMIN_DB="${OPS_ADMIN_DB:-postgres}"
BACKUP_DIR="${BACKUP_DIR:-/backups}"
# psql 한 번 — $1 = DB 이름, 나머지 = psql 인자
pq() { local db="$1"; shift; psql -X -q -tA -v ON_ERROR_STOP=1 -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$db" "$@"; }
# 백업 파일 사전 검사(deploy/mec/lib.sh check_backup 과 같은 판정) — DB 를 건드리기 전에
check_backup() { local f="$1"
  [ -f "$f" ] || { echo "FAIL 백업 없음 $f"; return 1; }
  gzip -t "$f" 2>/dev/null || { echo "FAIL gzip 손상 $f"; return 1; }
  if [ -f "$f.sha256" ]; then (cd "$(dirname "$f")" && sha256sum -c "$(basename "$f").sha256" >/dev/null 2>&1) || { echo "FAIL sha256 불일치 $f"; return 1; }
  else echo "FAIL sha256 파일 없음 $f.sha256"; return 1; fi
  [ "$(gzip -dc "$f" | grep -c '^COPY ' || true)" -gt 0 ] || { echo "FAIL 덤프에 COPY 0(빈 백업) $f"; return 1; }
  echo "PASS 백업 사전 검사 $(basename "$f")"; }
# 마이그레이션 이력 지문(줄 수:md5) — 없으면 빈 문자열
hist_fp() { pq "$1" -c "select count(*)||':'||coalesce(md5(string_agg(file||sha256||mode, ',' order by file)),'-') from mec_ops.schema_history" 2>/dev/null | tr -d '[:space:]'; }
public_tables() { pq "$1" -c "select table_name from information_schema.tables where table_schema='public' and table_type='BASE TABLE' order by 1"; }
