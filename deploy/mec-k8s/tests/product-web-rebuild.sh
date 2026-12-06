#!/usr/bin/env bash
# 2026-11-04 배포 빌드 문맥으로 web 이미지를 「고치기 전 · 고친 뒤」 두 판으로 다시 만들어, 파드와 같은 권한에서 띄워 본다.
#   문맥 = deploy/mec/build-prebuilt.mjs 가 남긴 폴더(Dockerfile · Caddyfile · dist). 제품 화면 산출물이라 이 저장소에는 없다.
#   고친 뒤 = 문맥의 Dockerfile 그대로(4회차 배포에 쓴 것) · 고치기 전 = c6015fb 가 더한 `setcap -r` 줄만 뺀 것(그 전 build-prebuilt.mjs 의 줄들).
#   ① LIVE_URL 을 주면 공개 주소의 index.html · 메인 번들을 GET 해 문맥 dist 와 sha256 으로 대조한다(읽기만).
#   ② 두 판에 tests/web-image-start.sh(파드와 같은 권한 · 시험용 Caddyfile)를 돌린다.
#   ③ KC(예: "k3s kubectl") · CADDY_CM(배포 때 렌더한 00-config.yaml)을 주면, 40-web.yaml 의 파드 · 컨테이너 securityContext ·
#      볼륨을 옮긴 파드를 그 ConfigMap 의 Caddyfile 로 띄워 상태 · 로그 · 응답을 남긴다.
#   BASE 를 주면 두 Dockerfile 의 `FROM caddy:2-alpine` 을 그 이미지(예: 배포 당시 태그의 다이제스트)로 바꾼다. 없으면 실행 시점의 caddy:2-alpine.
#   다시 만든 이미지라 다이제스트는 배포 이미지와 다르다(빌드 시각 · 레이어가 다름).
# 사용: product-web-rebuild.sh 문맥폴더 기록폴더     환경: LIVE_URL · DEPLOY_SHA · BASE · KC · CTR(기본 "k3s ctr") · CADDY_CM
set -uo pipefail
ctx="${1:?문맥 폴더}"; rec="${2:?기록 폴더}"; mkdir -p "$rec"
here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"; trap 'docker rm -f slweb-srv > /dev/null 2>&1; rm -rf "$work"' EXIT
: > "$rec/summary.txt"
log() { echo "$*" | tee -a "$rec/summary.txt"; }
h16() { sha256sum "$1" | cut -c1-16; }
FIX='RUN apk add --no-cache libcap && setcap -r /usr/bin/caddy && apk del libcap'

cp -r "$ctx" "$work/after"
grep -qxF "$FIX" "$work/after/Dockerfile" || { log "FAIL 문맥 Dockerfile 에 setcap -r 줄이 없음"; exit 1; }
cp -r "$work/after" "$work/before"
grep -vxF "$FIX" "$work/after/Dockerfile" > "$work/before/Dockerfile"
base="${BASE:-caddy:2-alpine}"
if [ "$base" != caddy:2-alpine ]; then
  for v in before after; do grep -qx 'FROM caddy:2-alpine' "$work/$v/Dockerfile" || { log "FAIL $v Dockerfile 에 FROM caddy:2-alpine 이 없음"; exit 1; }; sed -i "s|^FROM caddy:2-alpine\$|FROM $base|" "$work/$v/Dockerfile"; done
fi
diff "$work/before/Dockerfile" "$work/after/Dockerfile" > "$rec/dockerfile.diff"
log "# $(date -u +%FT%TZ) web 이미지 다시 빌드 · 같은 권한 기동 검사 · docker $(docker version --format '{{.Server.Version}}')"
log "문맥: dist 파일 $(find "$work/after/dist" -type f | wc -l)개 · dist/index.html $(h16 "$work/after/dist/index.html") · Caddyfile(이미지 안) $(h16 "$work/after/Caddyfile") · 두 Dockerfile 차이는 setcap -r 한 줄(dockerfile.diff)"

if [ -n "${LIVE_URL:-}" ]; then
  js=$(grep -o 'assets/index-[^"]*\.js' "$work/after/dist/index.html" | head -1)
  c1=$(curl -s --max-time 20 -o "$work/live.html" -w '%{http_code}' "$LIVE_URL/")
  c2=$(curl -s --max-time 60 -o "$work/live.js" -w '%{http_code}' "$LIVE_URL/$js")
  same() { [ "$(h16 "$1")" = "$(h16 "$2")" ] && echo 같음 || echo 다름; }
  log "공개 주소 대조(GET $LIVE_URL): / $c1 $(h16 "$work/live.html") ↔ 문맥 $(h16 "$work/after/dist/index.html") → $(same "$work/live.html" "$work/after/dist/index.html") · /$js $c2 $(stat -c %s "$work/live.js")바이트 → $(same "$work/live.js" "$work/after/dist/$js")"
fi

docker pull -q "$base" > /dev/null
getcap_in() { docker run --rm --user 0 --entrypoint sh "$1" -c 'apk add -q --no-cache libcap > /dev/null 2>&1; echo "[$(getcap /usr/bin/caddy)]"'; }
log "베이스 $base → $(docker image inspect "$base" --format '{{index .RepoDigests 0}}') · caddy $(docker run --rm --entrypoint caddy "$base" version | cut -d' ' -f1) · getcap $(getcap_in "$base")"
for v in before after; do
  docker build -q --build-arg GIT_SHA="${DEPLOY_SHA:-}" -t "sl-web-rebuild:$v" "$work/$v" > "$rec/build_$v.txt" 2>&1 || { log "FAIL $v 빌드"; cat "$rec/build_$v.txt"; exit 1; }
  log "$v: 이미지 $(docker image inspect "sl-web-rebuild:$v" --format '{{.Id}}' | cut -c1-19) · getcap $(getcap_in "sl-web-rebuild:$v")"
done

# ② 배포 도구의 기동 검사(시험용 Caddyfile · 파드와 같은 권한)
for v in before after; do
  out=$(bash "$here/web-image-start.sh" "sl-web-rebuild:$v" 2>&1); rc=$?
  echo "$out" > "$rec/web-image-start_$v.txt"
  log "$v: web-image-start 종료 $rc · $(echo "$out" | head -1)$(echo "$out" | grep -m1 -o 'operation not permitted' | sed 's/^/ · 로그: /')"
done

# 고친 판이 제품 화면(dist)을 같은 권한에서 내주는지(시험용 설정: /srv 정적 제공)
mkdir -p "$work/srvcfg"; printf ':8080 {\n\troot * /srv\n\tfile_server\n}\n' > "$work/srvcfg/Caddyfile"; chmod 755 "$work/srvcfg"; chmod 644 "$work/srvcfg/Caddyfile"
docker run -d --name slweb-srv --user 65532:65532 --cap-drop ALL --security-opt no-new-privileges --read-only --tmpfs /data --tmpfs /config \
  -e XDG_DATA_HOME=/data -e XDG_CONFIG_HOME=/config -v "$work/srvcfg:/etc/caddy:ro" -p 127.0.0.1::8080 sl-web-rebuild:after \
  caddy run --config /etc/caddy/Caddyfile --adapter caddyfile > /dev/null
code=000
for _ in $(seq 1 30); do
  port=$(docker port slweb-srv 8080/tcp 2> /dev/null | head -1 | sed 's/.*://')
  [ -n "$port" ] && code=$(curl -s -o "$work/srv.html" -m 2 -w '%{http_code}' "http://127.0.0.1:$port/" || true)
  [ "$code" = 200 ] && break; sleep 0.5
done
log "after: 같은 권한 · /srv 정적 제공 → / $code $( [ "$code" = 200 ] && h16 "$work/srv.html") (dist/index.html $(h16 "$work/after/dist/index.html"))"
docker rm -f slweb-srv > /dev/null 2>&1

# ③ Kubernetes 파드(40-web.yaml 의 securityContext · 볼륨 · 프로브 · 배포 때 ConfigMap 의 Caddyfile)
if [ -n "${KC:-}" ] && [ -n "${CADDY_CM:-}" ]; then
  awk '/name: sl-web-caddy/{s=1} s&&/^  Caddyfile: \|/{f=1;next} f&&/^    /{sub(/^    /,"");print;next} f&&/^[[:space:]]*$/{print "";next} f{exit}' "$CADDY_CM" > "$work/cm.Caddyfile"
  [ -s "$work/cm.Caddyfile" ] || { log "FAIL CADDY_CM 에서 sl-web-caddy Caddyfile 을 못 찾음"; exit 1; }
  ns=web-rebuild
  $KC delete ns "$ns" --ignore-not-found --wait=true > /dev/null 2>&1
  $KC create ns "$ns" > /dev/null
  $KC -n "$ns" create configmap sl-web-caddy --from-file=Caddyfile="$work/cm.Caddyfile" > /dev/null
  log "k8s: $($KC version 2> /dev/null | grep -i server | head -1) · ConfigMap Caddyfile(배포 4회차 렌더본) $(h16 "$work/cm.Caddyfile")"
  for v in before after; do
    docker save "sl-web-rebuild:$v" | ${CTR:-k3s ctr} -n k8s.io images import - > /dev/null
    cat << YAML | $KC apply -f - > /dev/null
apiVersion: v1
kind: Pod
metadata: { name: web-$v, namespace: $ns, labels: { app.kubernetes.io/name: sl-web } }
spec:
  automountServiceAccountToken: false
  securityContext: { runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, fsGroup: 65532, seccompProfile: { type: RuntimeDefault } }
  containers:
    - name: web
      image: docker.io/library/sl-web-rebuild:$v
      imagePullPolicy: Never
      ports: [ { name: http, containerPort: 8080 } ]
      env: [ { name: XDG_DATA_HOME, value: /data }, { name: XDG_CONFIG_HOME, value: /config } ]
      securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: [ ALL ] } }
      readinessProbe: { httpGet: { path: /, port: http }, initialDelaySeconds: 3, periodSeconds: 10, timeoutSeconds: 3, failureThreshold: 3 }
      livenessProbe: { httpGet: { path: /, port: http }, initialDelaySeconds: 10, periodSeconds: 30, timeoutSeconds: 3, failureThreshold: 3 }
      volumeMounts:
        - { name: caddy-config, mountPath: /etc/caddy, readOnly: true }
        - { name: data, mountPath: /data }
        - { name: config, mountPath: /config }
  volumes:
    - { name: caddy-config, configMap: { name: sl-web-caddy } }
    - { name: data, emptyDir: { sizeLimit: 64Mi } }
    - { name: config, emptyDir: { sizeLimit: 16Mi } }
YAML
  done
  $KC -n "$ns" wait --for=condition=Ready pod/web-after --timeout=120s > /dev/null 2>&1
  sleep 25   # 고치기 전 판이 재시작을 몇 번 겪도록
  for v in before after; do
    st=$($KC -n "$ns" get pod "web-$v" -o jsonpath='{.status.phase}|ready={.status.containerStatuses[0].ready}|restarts={.status.containerStatuses[0].restartCount}|waiting={.status.containerStatuses[0].state.waiting.reason}|last={.status.containerStatuses[0].lastState.terminated.reason}:{.status.containerStatuses[0].lastState.terminated.exitCode}')
    $KC -n "$ns" logs "web-$v" --tail 20 > "$rec/pod_${v}_log.txt" 2>&1 || true
    $KC -n "$ns" logs "web-$v" --previous --tail 20 >> "$rec/pod_${v}_log.txt" 2>&1 || true
    $KC -n "$ns" get events --field-selector "involvedObject.name=web-$v" --sort-by=.lastTimestamp -o custom-columns=TIME:.lastTimestamp,REASON:.reason,MSG:.message > "$rec/pod_${v}_events.txt" 2>&1 || true
    log "k8s $v: $st$(grep -m1 -o 'exec /usr/bin/caddy: operation not permitted' "$rec/pod_${v}_log.txt" | sed 's/^/ · 로그: /')"
  done
  ip=$($KC -n "$ns" get pod web-after -o jsonpath='{.status.podIP}')
  hc=$(curl -s -m 5 -D "$work/hdr.txt" -o "$work/pod.html" -w '%{http_code}' "http://$ip:8080/" || true)
  sc=$(curl -s -m 5 -o /dev/null -w '%{http_code}' "http://$ip:8080/some/client/route" || true)
  log "k8s after 응답: / $hc $( [ "$hc" = 200 ] && h16 "$work/pod.html") (dist/index.html $(h16 "$work/after/dist/index.html")) · $(grep -i -m1 '^x-frame-options' "$work/hdr.txt" | tr -d '\r') · 화면 경로 /some/client/route $sc(try_files → index.html)"
  $KC delete ns "$ns" --wait=false > /dev/null 2>&1
fi
log "# 끝 $(date -u +%FT%TZ)"
