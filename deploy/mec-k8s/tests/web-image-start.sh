#!/usr/bin/env bash
# web 이미지 기동 검사 — 40-web.yaml 파드와 같은 권한으로 실제 Caddy 를 띄워 8080 응답을 본다.
#   권한 = 사용자 65532 · 권한 상승 금지(no-new-privileges) · capability 전부 제거 · 읽기 전용 루트(쓰기는 /data · /config tmpfs).
#   2026-11-04 첫 배포의 web CrashLoop(exec /usr/bin/caddy: operation not permitted)은 kubectl 대역 시험 밖이었다.
#   그 결함은 이 검사로 배포 전에 잡을 수 있다 — 배포 후보 이미지에 먼저 돌린다.
#   Caddy 설정은 시험용 한 줄(:8080 · 200 응답)로 덮는다. 제품 화면 · /api 프록시 동작은 보지 않는다.
# 사용: web-image-start.sh IMAGE   종료: 0 = 8080 응답 200 · 1 = 기동 실패 또는 응답 없음(로그 출력) · 2 = 사용법 · docker 없음
set -u
img="${1:-}"; [ -n "$img" ] || { echo "사용: $0 IMAGE"; exit 2; }
command -v docker > /dev/null || { echo "docker 없음"; exit 2; }
cfg="$(mktemp -d)"; name="webstart-$$"
trap 'docker rm -f "$name" > /dev/null 2>&1; rm -rf "$cfg"' EXIT
printf ':8080 {\n\trespond "ok" 200\n}\n' > "$cfg/Caddyfile"; chmod 755 "$cfg"; chmod 644 "$cfg/Caddyfile"
if ! err=$(docker run -d --name "$name" \
    --user 65532:65532 --cap-drop ALL --security-opt no-new-privileges \
    --read-only --tmpfs /data --tmpfs /config -e XDG_DATA_HOME=/data -e XDG_CONFIG_HOME=/config \
    -v "$cfg:/etc/caddy:ro" -p 127.0.0.1::8080 \
    "$img" caddy run --config /etc/caddy/Caddyfile --adapter caddyfile 2>&1); then
  echo "FAIL $img · 컨테이너 시작 실패"; echo "$err" | tail -3; exit 1
fi
code=000
for _ in $(seq 1 30); do
  if [ "$(docker inspect -f '{{.State.Running}}' "$name" 2> /dev/null)" != true ]; then break; fi
  port=$(docker port "$name" 8080/tcp 2> /dev/null | head -1 | sed 's/.*://')
  [ -n "$port" ] && code=$(curl -s -o /dev/null -m 2 -w '%{http_code}' "http://127.0.0.1:$port/" || true)
  [ "$code" = 200 ] && break
  sleep 0.5
done
if [ "$code" = 200 ]; then echo "PASS $img · 같은 권한으로 기동 · 8080 응답 200"; exit 0; fi
echo "FAIL $img · 응답 $code · 상태 $(docker inspect -f '{{.State.Status}} 종료 {{.State.ExitCode}}' "$name" 2> /dev/null)"
docker logs "$name" 2>&1 | tail -5
exit 1
