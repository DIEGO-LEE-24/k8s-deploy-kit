#!/usr/bin/env bash
# harbor-push.sh 의 web 기동 관문(종료 7)을 실제 docker · 로컬 레지스트리로 시험한다(리눅스 · CI 의 harbor-push-web-gate 작업).
#   web 문맥 2개 — 고치기 전(배포 1회차와 같은 Dockerfile 줄 · setcap -r 없음) · 고친 뒤(4회차와 같은 줄).
#   베이스 = 첫 배포 당시 caddy:2-alpine 이던 2.11.7-alpine 다이제스트(낮은 포트 capability =ep).
#   backend 는 대역(busybox 위 스탬프 jar) · ops 는 실제 docker/Dockerfile.ops · 제품 저장소는 fixtures/make-src-repo.sh 의 시험용.
#   기대: 고치기 전 → 종료 7 · 레지스트리 비어 있음 · images.lock 없음 / 고친 뒤 → 종료 0 · images.lock 의 WEB_DIGEST = 레지스트리 다이제스트
#         · WEB_BASE = 고정한 베이스 / 같은 베이스를 태그로만 적으면 → 빌드 직전 다이제스트로 풀어 그 다이제스트로 빌드 · WEB_BASE 에 남김
# 사용: harbor-push-web-gate.sh [기록 폴더]   종료: 0 = 기대대로 · 1 = 어긋남
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; K8S="$(cd "$HERE/.." && pwd)"; KIT="$(cd "$K8S/../.." && pwd)"
BASE="${BASE:-caddy:2.11.7-alpine@sha256:e70b164da81ef698b3ad19af799ea6086ce6d9e48ed4079eb9fe26f6fbf14ee5}"
REGIMG="registry:2@sha256:46faa9a1ae6813194b53921a370f2f4f8c5e1aae228a89bceafef5847a6a3278"
BBOX="busybox:1.37.0@sha256:66a6306db78bf2dbf3487f293aa8d6990d8e506fdffab9cc43fe422becf886e4"
REC="${1:-}"; PORT="${REG_PORT:-5000}"; T="$(mktemp -d)"
trap 'docker rm -f hp-gate-reg > /dev/null 2>&1; rm -rf "$T"' EXIT
pass=0; bad=0
ok() { if [ "$2" = 1 ]; then echo "  ok  $1"; pass=$((pass + 1)); else echo "  NG  $1 ${3:-}"; bad=$((bad + 1)); fi; }
echo "# $(date -u +%FT%TZ) harbor-push web 기동 관문 · docker $(docker version --format '{{.Server.Version}}') · 베이스 $BASE"
docker rm -f hp-gate-reg > /dev/null 2>&1
docker run -d --name hp-gate-reg -p "127.0.0.1:$PORT:5000" "$REGIMG" > /dev/null || { echo "레지스트리 기동 실패"; exit 1; }
for _ in $(seq 1 20); do curl -sf "http://127.0.0.1:$PORT/v2/" > /dev/null && break; sleep 0.5; done
catalog() { curl -s "http://127.0.0.1:$PORT/v2/_catalog" | tr -d ' \n'; }

SRC="$T/src"; sha=$(bash "$HERE/fixtures/make-src-repo.sh" "$SRC" "$KIT" | tail -1); tag="${sha:0:8}"
sed -e "s|^REGISTRY=.*|REGISTRY=127.0.0.1:$PORT/sl|" -e "s|^ANCHOR_ENABLED=.*|ANCHOR_ENABLED=false|" "$HERE/fixtures/values.test.env" > "$T/values.env"
grep -q "^DEPLOY_SHA=$sha" "$T/values.env" || { echo "시험 저장소 커밋 $sha 가 values.test.env 의 DEPLOY_SHA 와 다름"; exit 1; }
mkdir -p "$T/art/backend/BOOT-INF/classes" "$T/art/web/dist"
printf 'rev=%s\ndirty=false\nbuiltAt=2026-01-01T00:00:00Z\n' "$tag" > "$T/art/backend/BOOT-INF/classes/build-rev.properties"
(cd "$T/art/backend" && zip -q -r app.jar BOOT-INF && rm -rf BOOT-INF)
printf 'FROM %s\nCOPY app.jar /app.jar\nARG GIT_SHA=""\nLABEL org.opencontainers.image.revision=$GIT_SHA\n' "$BBOX" > "$T/art/backend/Dockerfile"
printf '{"rev":"%s"}\n' "$tag" > "$T/art/artifacts.json"
printf ':8080 {\n\troot * /srv\n\tfile_server\n}\n' > "$T/art/web/Caddyfile"
echo '<!doctype html><title>gate</title>' > "$T/art/web/dist/index.html"
web_dockerfile() { # before | after [베이스] — build-prebuilt.mjs 가 쓰는 줄(c6015fb 전 · 후)에서 베이스만 다이제스트로
	{
		echo "FROM ${2:-$BASE}"
		[ "$1" = after ] && echo 'RUN apk add --no-cache libcap && setcap -r /usr/bin/caddy && apk del libcap'
		printf '%s\n' 'COPY Caddyfile /etc/caddy/Caddyfile' 'COPY dist /srv' 'ARG GIT_SHA=""' 'LABEL org.opencontainers.image.revision=$GIT_SHA' 'EXPOSE 80 443'
	} > "$T/art/web/Dockerfile"
}
hp() { # before | after | tag — 그 시험에 넣은 web Dockerfile 을 시험 직전에 따로 남긴다(다음 시험이 같은 파일을 덮어쓰므로)
	cp "$T/art/web/Dockerfile" "$T/web.Dockerfile.$1"
	env SL_K8S_SRC_REPO="$SRC" SL_K8S_VALUES="$T/values.env" SL_K8S_BUILD_DIR="$T/build_$1" SL_K8S_LOCK_OUT="$T/lock_$1" \
		bash "$K8S/harbor-push.sh" --artifacts "$T/art" > "$T/out_$1.txt" 2>&1
	echo $?
}

web_dockerfile before; rc=$(hp before)
ok "고치기 전 web(setcap -r 없음 · 베이스 =ep) → 종료 7" "$([ "$rc" = 7 ] && echo 1 || echo 0)" "rc=$rc"
ok "  ↳ 출력에 operation not permitted" "$(grep -q 'operation not permitted' "$T/out_before.txt" && echo 1 || echo 0)"
ok "  ↳ 레지스트리 비어 있음 · images.lock 없음(푸시 전에 멈춤)" "$([ "$(catalog)" = '{"repositories":[]}' ] && [ ! -e "$T/lock_before" ] && echo 1 || echo 0)" "$(catalog)"

web_dockerfile after; rc=$(hp after)
ok "고친 web(4회차 Dockerfile 줄) → 종료 0" "$([ "$rc" = 0 ] && echo 1 || echo 0)" "rc=$rc $(tail -3 "$T/out_after.txt" | tr '\n' ' ')"
ok "  ↳ 출력에 PASS web 이미지 같은 권한 기동" "$(grep -q 'PASS web 이미지 같은 권한 기동' "$T/out_after.txt" && echo 1 || echo 0)"
wd=$(sed -n 's/^WEB_DIGEST=//p' "$T/lock_after" 2> /dev/null)
rd=$(curl -s -o /dev/null -D - -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json' \
	"http://127.0.0.1:$PORT/v2/sl/safeledger-web/manifests/$tag" | tr -d '\r' | sed -n 's/^[Dd]ocker-[Cc]ontent-[Dd]igest: //p')
ok "  ↳ images.lock WEB_DIGEST = 레지스트리의 $tag 다이제스트" "$([ -n "$wd" ] && [ "$wd" = "$rd" ] && echo 1 || echo 0)" "lock=$wd reg=$rd"
wb=$(sed -n 's/^WEB_BASE=//p' "$T/lock_after" 2> /dev/null)
ok "  ↳ images.lock WEB_BASE = 고정한 베이스(이미 다이제스트라 그대로)" "$([ "$wb" = "$BASE" ] && echo 1 || echo 0)" "lock=$wb"

TAGBASE="${BASE%@*}"   # 같은 베이스를 태그로만(예: caddy:2.11.7-alpine)
web_dockerfile after "$TAGBASE"; rc=$(hp tag)
tb=$(sed -n 's/^WEB_BASE=//p' "$T/lock_tag" 2> /dev/null)
ok "태그 베이스 $TAGBASE → 종료 0 · WEB_BASE = 태그@sha256 · 빌드에 쓴 Dockerfile 의 FROM 도 그 값" "$([ "$rc" = 0 ] && [[ "$tb" =~ ^${TAGBASE}@sha256:[0-9a-f]{64}$ ]] && grep -qxF "FROM $tb" "$T/build_tag/web.Dockerfile" && echo 1 || echo 0)" "rc=$rc base=$tb"
echo "  레지스트리: $(catalog)"
echo "결과: 통과 $pass · 어긋남 $bad"
if [ -n "$REC" ]; then
	mkdir -p "$REC"
	cp "$T/out_before.txt" "$T/out_after.txt" "$REC/" 2> /dev/null
	[ -e "$T/lock_after" ] && cp "$T/lock_after" "$REC/images.lock.after"
	[ -e "$T/lock_tag" ] && cp "$T/lock_tag" "$REC/images.lock.tag"
	[ -e "$T/build_tag/web.Dockerfile" ] && cp "$T/build_tag/web.Dockerfile" "$REC/web.Dockerfile.tag.pinned"
	cp "$T/out_tag.txt" "$REC/" 2> /dev/null
	for k in before after tag; do [ -e "$T/web.Dockerfile.$k" ] && cp "$T/web.Dockerfile.$k" "$REC/"; done
fi
[ "$bad" = 0 ]
