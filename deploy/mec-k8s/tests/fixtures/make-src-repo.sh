#!/usr/bin/env bash
# 시험용 «제품 저장소» 만들기 — harbor-push.sh(stage-ops-context.mjs)는 DEPLOY_SHA 커밋이 저장소에 있고
#   backend/db-migration 이 그 커밋과 같은지 확인한다. 공개 저장소에는 제품 코드가 없으므로,
#   내용·작성자·시각을 고정한 커밋 하나짜리 저장소를 임시 폴더에 만든다(같은 입력 → 같은 커밋 해시).
# 사용: bash make-src-repo.sh <새 폴더> <배포 도구가 든 저장소 루트>   출력: 커밋 해시 40자
set -eu
OUT="$1"; KIT="$2"
mkdir -p "$OUT/backend/db-migration"
printf 'CREATE TABLE IF NOT EXISTS example_item (id bigint PRIMARY KEY, title text NOT NULL);\n' > "$OUT/backend/db-migration/V1__init.sql"
g() { git -C "$OUT" -c core.autocrlf=false -c commit.gpgsign=false -c user.name=fixture -c user.email=fixture@example.invalid "$@"; }
g init -q
export GIT_AUTHOR_DATE='2026-01-01T00:00:00Z' GIT_COMMITTER_DATE='2026-01-01T00:00:00Z'
g add backend/db-migration/V1__init.sql
g commit -q -m 'fixture: example product commit'
# 배포 도구는 커밋 밖(추적 안 함)으로 복사 — stage-ops-context 가 여기서 읽는다
mkdir -p "$OUT/deploy/mec-k8s"
cp -r "$KIT/deploy/mec" "$OUT/deploy/mec"
cp -r "$KIT/deploy/mec-k8s/ops" "$OUT/deploy/mec-k8s/ops"
g rev-parse HEAD
