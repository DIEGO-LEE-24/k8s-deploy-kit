#!/usr/bin/env bash
# Harbor 로 이미지 올리기 → 다이제스트를 읽어 images.lock 에 적는다(render.mjs --lock 이 그 다이제스트로만 렌더한다).
#   이미지 4종(+ 선택 DB 미러):
#     safeledger-backend = deploy/mec/artifacts/backend(build-prebuilt.mjs 의 얇은 이미지 · 스탬프된 jar)
#     safeledger-web     = deploy/mec/artifacts/web(운영 번들 · 데모 흔적 0)
#     safeledger-ops     = stage-ops-context.mjs 문맥 + docker/Dockerfile.ops(마이그레이션·백업·복원)
#     safeledger-anchor  = deploy/Dockerfile.node(SERVICE_DIR=anchor-server) — ANCHOR_ENABLED=true 일 때만
#     timescaledb-ha     = --mirror-db <원본@sha256:…> 를 주면 받아서 Harbor 로 옮김(센터가 Docker Hub 를 못 볼 때)
#   거절: 5 = jar 스탬프 rev ≠ DEPLOY_SHA 앞 8자 · dirty ≠ false · artifacts.json rev 불일치 · 이미지 라벨 ≠ DEPLOY_SHA
#         6 = web 번들에 데모 입장·데모 비밀번호 흔적(build-prebuilt.mjs·smoke.mjs 와 같은 표식)
#         7 = web 이미지가 파드와 같은 권한(사용자 65532 · capability 전부 제거 · no-new-privileges · 읽기 전용 루트)에서 기동하지 않음
#             (tests/web-image-start.sh · 2026-11-04 첫 배포의 web CrashLoop 재발 방지 · 푸시 전에 멈춘다)
#         2 = 사용법·값 · 1 = docker 실패
#   태그 = DEPLOY_SHA 앞 8자(사람이 읽는 이름) · 배포는 언제나 다이제스트로(태그는 움직일 수 있다).
#   web 빌드 베이스도 같은 이유로 고정: web/Dockerfile 첫 FROM 이 태그면 빌드 직전에 받아 다이제스트로 풀고, 그 다이제스트로 쓴
#   사본 Dockerfile(빌드 폴더/web.Dockerfile)로 빌드한 뒤 images.lock 에 WEB_BASE 로 남긴다(2026-11-04 첫 배포는 caddy:2-alpine 태그로
#   빌드해 그날 받은 베이스를 나중에 알 수 없었고, 같은 Dockerfile 이 베이스 판에 따라 기동 · 기동 실패로 갈렸다 — README 12월 7일).
# 사용: bash deploy/mec-k8s/harbor-push.sh [--artifacts deploy/mec/artifacts] [--mirror-db timescale/timescaledb-ha@sha256:…] [--ops-base node@sha256:…] [--dry-run]
#   사전: docker login <harbor 호스트>(사람이 · 비밀번호는 --password-stdin) · node deploy/mec/build-prebuilt.mjs --jar … --frontend …
source "$(dirname "$0")/lib.sh"
DOCKER="${DOCKER:-docker}"
ART="$REPO/deploy/mec/artifacts"; MIRROR=""; OPSBASE=""; DRY=0
while [ $# -gt 0 ]; do case "$1" in --artifacts) ART="$2"; shift 2 ;; --mirror-db) MIRROR="$2"; shift 2 ;; --ops-base) OPSBASE="$2"; shift 2 ;; --dry-run) DRY=1; shift ;; *) echo "모르는 인자 $1"; exit 2 ;; esac; done
# images.lock 이 있어도 values 만으로 읽는다(이번에 새로 쓴다)
SL_K8S_LOCK=/nonexistent LOCK=/nonexistent load_values || exit 2
for k in REGISTRY DEPLOY_SHA IMAGE_ARCH ANCHOR_ENABLED; do v="V_$k"; [ "${!v:-UNKNOWN}" != "UNKNOWN" ] || { echo "값 $k 가 UNKNOWN"; exit 2; }; done
SHA="$V_DEPLOY_SHA"; TAG="${SHA:0:8}"; REG="$V_REGISTRY"; PLAT="linux/$V_IMAGE_ARCH"
LOCK_OUT="${SL_K8S_LOCK_OUT:-$K8S_DIR/images.lock}"
fail() { echo "FAIL $2" >&2; exit "$1"; }   # stderr — $(push …) 안에서도 보이게
say "1) 산출물 검사(빌드·푸시 전)"
[ -f "$ART/artifacts.json" ] || fail 2 "artifacts.json 없음 — node deploy/mec/build-prebuilt.mjs --jar <스탬프된 jar> --frontend <폴더> 먼저"
jrev=$(node -e "console.log(require(process.argv[1]).rev||'')" "$ART/artifacts.json")
[ "$jrev" = "$TAG" ] || fail 5 "artifacts.json rev «$jrev» ≠ DEPLOY_SHA $TAG"
command -v unzip >/dev/null || fail 2 "unzip 없음(jar 스탬프 확인에 필요)"
stamp=$(unzip -p "$ART/backend/app.jar" BOOT-INF/classes/build-rev.properties 2>/dev/null) || fail 5 "jar 안 build-rev.properties 없음"
srev=$(printf '%s\n' "$stamp" | sed -n 's/^rev=//p' | tr -d '\r'); sdirty=$(printf '%s\n' "$stamp" | sed -n 's/^dirty=//p' | tr -d '\r')
[ "$srev" = "$TAG" ] || fail 5 "jar 스탬프 rev «$srev» ≠ DEPLOY_SHA $TAG"
[ "$sdirty" = "false" ] || fail 5 "jar 스탬프 dirty=«$sdirty»(false 여야 함)"
echo "  PASS jar 스탬프 rev=$srev dirty=false"
[ -d "$ART/web/dist" ] || fail 2 "web/dist 없음"
# 표식 = build-prebuilt.mjs(데모 계정 선택·demo-super·demo-user) ∪ smoke.mjs(+ VITE_DEMO_SUPER_PW) — tests 가 두 파일과 같은지 대조한다
MARKS=('데모 계정 선택' 'demo-super' 'demo-user' 'VITE_DEMO_SUPER_PW')
hits=0; for m in "${MARKS[@]}"; do n=$(grep -rlF --include='*.js' --include='*.html' -- "$m" "$ART/web/dist" 2>/dev/null | wc -l); [ "$n" -gt 0 ] && { echo "  데모 흔적 «$m» $n파일"; hits=$((hits+n)); }; done
[ "$hits" = "0" ] || fail 6 "web 번들에 데모 입장·데모 비밀번호 흔적"
echo "  PASS web 번들 데모 흔적 0"
OPSCTX="${SL_K8S_BUILD_DIR:-$K8S_DIR/build}/ops-context"
node "$K8S_DIR/stage-ops-context.mjs" --deploy-sha "$SHA" --out "$OPSCTX" || fail 5 "ops 빌드 문맥 거절"
[ "$DRY" = "1" ] && { echo "DRY-RUN 검사 PASS — 빌드·푸시 안 함"; exit 0; }
say "2) 빌드(--platform $PLAT · 라벨 revision=$SHA)"
build() { local name="$1"; shift; local ref="$REG/$name:$TAG"
  "$DOCKER" build --platform "$PLAT" --build-arg "GIT_SHA=$SHA" -t "$ref" "$@" || fail 1 "빌드 실패 $name"
  local lab; lab=$("$DOCKER" image inspect --format '{{ index .Config.Labels "org.opencontainers.image.revision" }}' "$ref" 2>/dev/null)
  [ "$lab" = "$SHA" ] || fail 5 "$name 라벨 revision «$lab» ≠ $SHA"
  echo "  PASS 빌드 $ref"; }
build safeledger-backend "$ART/backend"
# web 베이스 고정(위 머리말) — 이미 @sha256 이면 그대로 쓴다
WEBDF="${SL_K8S_BUILD_DIR:-$K8S_DIR/build}/web.Dockerfile"
wfrom=$(awk '$1 == "FROM" { for (i = 2; i <= NF; i++) if ($i !~ /^--/) { print $i; exit } }' "$ART/web/Dockerfile")
[ -n "$wfrom" ] || fail 2 "web/Dockerfile 에 FROM 이 없음"
if [[ "$wfrom" =~ @sha256:[0-9a-f]{64}$ ]]; then WBASE="$wfrom"
else
  "$DOCKER" pull --platform "$PLAT" "$wfrom" > /dev/null || fail 1 "web 베이스 받기 실패 $wfrom"
  wrepo=$(printf '%s' "$wfrom" | sed 's/:[^/:]*$//')
  wdigs=$("$DOCKER" image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$wfrom" 2>/dev/null)
  wd=$( { printf '%s\n' "$wdigs" | grep -E "^(${wrepo}|${wrepo##*/})@"; printf '%s\n' "$wdigs"; } | grep -oE '@sha256:[0-9a-f]{64}' | head -1)
  [ -n "$wd" ] || fail 1 "web 베이스 다이제스트를 못 읽었다 $wfrom"
  WBASE="$wfrom$wd"
fi
mkdir -p "$(dirname "$WEBDF")"
awk -v b="$WBASE" '!d && $1 == "FROM" { for (i = 2; i <= NF; i++) if ($i !~ /^--/) { $i = b; break }; d = 1 } { print }' "$ART/web/Dockerfile" > "$WEBDF"
echo "  web 베이스 $WBASE"
build safeledger-web -f "$WEBDF" "$ART/web"
# 올리기 전에 web 후보 이미지를 40-web.yaml 과 같은 권한으로 띄워 본다 — 실패면 아무것도 푸시하지 않는다(종료 7)
ws=$(bash "$K8S_DIR/tests/web-image-start.sh" "$REG/safeledger-web:$TAG" 2>&1) || { printf '%s\n' "$ws" | sed 's/^/  /' >&2; fail 7 "web 이미지가 파드와 같은 권한에서 기동하지 않음 — 푸시 안 함"; }
echo "  PASS web 이미지 같은 권한 기동(8080 응답 200)"
opsargs=(); [ -n "$OPSBASE" ] && opsargs=(--build-arg "OPS_BASE=$OPSBASE")
build safeledger-ops "${opsargs[@]}" "$OPSCTX"
[ "$V_ANCHOR_ENABLED" = "true" ] && build safeledger-anchor -f "$REPO/deploy/Dockerfile.node" --build-arg SERVICE_DIR=anchor-server "$REPO"
say "3) 푸시 → 다이제스트"
digest_of() { "$DOCKER" image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$1" 2>/dev/null | grep "^${1%:*}@sha256:" | head -1 | sed 's/.*@//'; }
push() { local name="$1" ref="$REG/$1:$TAG"
  "$DOCKER" push "$ref" > /dev/null || fail 1 "푸시 실패 $ref"
  local d; d=$(digest_of "$ref"); [[ "$d" =~ ^sha256:[0-9a-f]{64}$ ]] || fail 1 "다이제스트를 못 읽었다 $ref"
  printf '%s' "$d"; }
B=$(push safeledger-backend) || exit $?; W=$(push safeledger-web) || exit $?; O=$(push safeledger-ops) || exit $?
A=""; [ "$V_ANCHOR_ENABLED" = "true" ] && { A=$(push safeledger-anchor) || exit $?; }
DBI=""; DBD=""
if [ -n "$MIRROR" ]; then
  [[ "$MIRROR" =~ @sha256:[0-9a-f]{64}$ ]] || fail 2 "--mirror-db 는 다이제스트로(예: timescale/timescaledb-ha@sha256:…)"
  "$DOCKER" pull --platform "$PLAT" "$MIRROR" >/dev/null || fail 1 "DB 이미지 받기 실패"
  DBI="$REG/timescaledb-ha"; "$DOCKER" tag "$MIRROR" "$DBI:pg17-$TAG" && "$DOCKER" push "$DBI:pg17-$TAG" >/dev/null || fail 1 "DB 이미지 푸시 실패"
  DBD=$(digest_of "$DBI:pg17-$TAG"); [[ "$DBD" =~ ^sha256:[0-9a-f]{64}$ ]] || fail 1 "DB 다이제스트 못 읽음"
fi
umask 022
{ echo "# harbor-push.sh $(date -u +%FT%TZ) — 이 다이제스트로만 렌더한다(render.mjs --lock)"
  echo "DEPLOY_SHA=$SHA"; echo "REGISTRY=$REG"; echo "IMAGE_ARCH=$V_IMAGE_ARCH"; echo "PLATFORM=$PLAT"
  echo "BACKEND_DIGEST=$B"; echo "WEB_DIGEST=$W"; echo "WEB_BASE=$WBASE"; echo "OPS_DIGEST=$O"
  [ -n "$A" ] && echo "ANCHOR_DIGEST=$A"
  [ -n "$DBD" ] && { echo "DB_IMAGE=$DBI"; echo "DB_DIGEST=$DBD"; }
  echo "PUSHED_AT=$(date -u +%FT%TZ)"; } > "$LOCK_OUT"
echo "PASS images.lock → $LOCK_OUT"; sed 's/^/  /' "$LOCK_OUT"
