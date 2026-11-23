#!/usr/bin/env bash
# DB 탐지 — k8s-deploy.sh 가 새 DB(fresh)/기존 DB(existing)를 가르는 근거(deploy/mec/deploy.sh 3단계의 «public 표 수» 와 같은 질의).
#   출력: PROBE public_tables=<n> history=<0|1> vector=<0|1> vector_available=<0|1>
#   PROBE_ENSURE_VECTOR=1 이면 vector 확장이 없을 때 CREATE EXTENSION 시도(새 DB 첫 배포에서만 k8s-deploy.sh 가 켠다).
# 종료: 0 · 1 접속/질의 실패 · 3 vector 확장을 만들 수 없음
source "$(dirname "$0")/lib.sh"
pub=$(pq "$DB_NAME" -c "select count(*) from information_schema.tables where table_schema='public'") || { echo "PROBE_FAIL DB 접속·질의 실패"; exit 1; }
hist=$(pq "$DB_NAME" -c "select count(*) from information_schema.tables where table_schema='mec_ops' and table_name='schema_history'") || { echo "PROBE_FAIL 이력 표 질의"; exit 1; }
vec=$(pq "$DB_NAME" -c "select count(*) from pg_extension where extname='vector'") || { echo "PROBE_FAIL 확장 질의"; exit 1; }
avail=$(pq "$DB_NAME" -c "select count(*) from pg_available_extensions where name='vector'") || avail=0
if [ "${PROBE_ENSURE_VECTOR:-0}" = "1" ] && [ "$vec" = "0" ]; then
  if pq "$DB_NAME" -c "CREATE EXTENSION IF NOT EXISTS vector" >/dev/null 2>&1; then vec=1; echo "INFO vector 확장 생성"
  else echo "PROBE public_tables=$pub history=$hist vector=0 vector_available=$avail"; echo "PROBE_FAIL vector 확장을 만들 수 없다(권한 또는 미설치) — 센터에 pgvector 설치·확장 생성 요청"; exit 3; fi
fi
echo "PROBE public_tables=$pub history=$hist vector=$vec vector_available=$avail"
