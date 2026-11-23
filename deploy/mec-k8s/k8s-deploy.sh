#!/usr/bin/env bash
# SafeLedger MEC K8s 배포 — deploy/mec/deploy.sh 의 안전 순서를 kubectl 로 그대로 옮겼다.
#   0) 사전조건(클러스터 쓰기 0): kubectl·컨텍스트·네임스페이스 · 값·렌더·정적 검사 · server dry-run · 이미지 = 다이제스트 · DEPLOY_SHA · Secret 키
#   1) 자체 DB 면 없을 때만 StatefulSet 생성(있으면 손대지 않는다 — 백업 전에 DB 재시작 금지)
#   2) DB 탐지 Job → public 표 0 = 새 DB(fresh) · 아니면 기존 DB(existing)
#   ── 기존 DB ──  3) 백업 Job(먼저) → 4) 마이그레이션 Job(existing) — **새 판 backend 를 건드리기 전에**. 실패하면 옛 판이 그대로 돈다
#                  5) 설정·backend(새 이미지) → 롤아웃 → [schema-parity] 판정 → 6) web(새 이미지) → 7) Ingress(마지막) → 8) 스모크
#   ── 새 DB ──    3) vector 확장 확인 → 4) 설정·backend · web 은 replicas 0 · **Ingress 없음** → backend 준비
#                  5) 마이그레이션 Job(fresh) → 6) backend 재시작 → [schema-parity] 판정 → 7) web 늘림 → 8) Ingress(마지막) → 9) 스모크
#   어느 단계든 실패하면 그 자리에서 멈추고(더 apply 하지 않음) 되돌리기 안내를 낸다.
# 사용: SL_K8S_APP_ENV=<앱 비밀 env 파일> bash deploy/mec-k8s/k8s-deploy.sh
#   (값 = SL_K8S_VALUES · 이미지 = SL_K8S_LOCK · 스모크 명령 바꾸기 = SL_K8S_SMOKE(시험용))
# 종료: 0 PASS · 1 단계 실패 · 2 값/사용법 · 3 사전조건 · 4 잠금(다른 배포) · 5 이력≠파일 · 6 기준 지문 불일치
#       7 [schema-parity] 불일치/못 찾음 · 8 스모크 FAIL · 9 상태 모순(새 DB 인데 Ingress 있음 등)
source "$(dirname "$0")/lib.sh"
EXPECT_SHA8="${SL_K8S_EXPECT_SHA:-6710be01}"
APP_ENV="${SL_K8S_APP_ENV:-}"
SMOKE="${SL_K8S_SMOKE:-node $REPO/deploy/mec/smoke.mjs}"
RUN_ID="r$(date +%Y%m%d-%H%M%S)"; RUN_ID="${RUN_ID,,}"
RUN="${SL_K8S_RUNS_DIR:-$K8S_DIR/runs}/$RUN_ID"; mkdir -p "$RUN"
STAGE="사전조건"; CHANGED=0; BK=""
stop() { local rc="$1"; shift
  echo; echo "배포 중단(종료 $rc · 단계: $STAGE): $*"
  if [ "$CHANGED" = "0" ]; then echo "  운영 무변경 — backend·web·Ingress 는 이 실행에서 바뀌지 않았다."
  else echo "  되돌리기(앱): bash deploy/mec-k8s/rollback.sh"; fi
  [ -n "$BK" ] && echo "  DB 를 배포 전으로(명시 확인 필요): SL_CONFIRM_DB_RESTORE=yes bash deploy/mec-k8s/rollback.sh --with-db $BK --confirm-namespace $NS"
  echo "  기록: $RUN"; exit "$rc"; }

say "0) 사전조건(클러스터 쓰기 없음)"
load_values > "$RUN/values.log" 2>&1 || { cat "$RUN/values.log"; echo "값 검사 실패"; exit 2; }
command -v node >/dev/null || { echo "node 없음"; exit 3; }
command -v "$KUBECTL" >/dev/null || { echo "kubectl 없음($KUBECTL)"; exit 3; }
for k in NAMESPACE KUBE_CONTEXT DEPLOY_SHA PUBLIC_HOST TLS_MODE DB_MODE ANCHOR_ENABLED SMOKE_TLS; do
  v="V_$k"; [ "${!v:-UNKNOWN}" != "UNKNOWN" ] || stop 3 "값 $k 가 UNKNOWN — 센터 확인 뒤 values.env 를 채울 것"; done
[ "${V_DEPLOY_SHA:0:8}" = "$EXPECT_SHA8" ] || stop 3 "DEPLOY_SHA ${V_DEPLOY_SHA:0:8} ≠ 기대 $EXPECT_SHA8(SL_K8S_EXPECT_SHA)"
[ -f "$LOCK" ] || stop 3 "이미지 잠금 파일 없음($LOCK) — harbor-push.sh 먼저"
grep -qx "DEPLOY_SHA=$V_DEPLOY_SHA" "$LOCK" || stop 3 "images.lock 의 DEPLOY_SHA 가 values 와 다르다"
[ "$V_TLS_MODE" != "none" ] || stop 3 "TLS_MODE=none — 카메라·GPS·PWA 는 HTTPS(secure context)가 필요하다. 배포 거절"
[ -n "$APP_ENV" ] && [ -f "$APP_ENV" ] || stop 3 "SL_K8S_APP_ENV(앱 비밀 env 파일 — 스모크 로그인에 씀) 없음"
env_has_key "$APP_ENV" APP_SEED_SUPER_PASSWORD || stop 3 "앱 env 파일에 APP_SEED_SUPER_PASSWORD 없음(스모크 로그인 불가)"
cur=$("$KUBECTL" config current-context 2>/dev/null)
[ "$cur" = "$CTX" ] || info "현재 컨텍스트 «$cur» ≠ 값 KUBE_CONTEXT «$CTX» — 모든 호출에 --context $CTX 를 붙이므로 그대로 진행"
"$KUBECTL" --context "$CTX" get namespace "$NS" -o name > /dev/null 2>"$RUN/ns.err" || K get configmaps -o name >/dev/null 2>>"$RUN/ns.err" || stop 3 "네임스페이스 $NS 에 접근 불가(VPN·kubeconfig·권한 — $RUN/ns.err)"
for verb in "create jobs" "create deployments" "create configmaps" "patch deployments" "create ingresses"; do
  [ "$(K auth can-i $verb 2>/dev/null)" = "yes" ] || stop 3 "권한 없음: kubectl auth can-i $verb -n $NS"; done
OUT="$RUN/manifests"; OUT_FRESH="$RUN/manifests-web0"
render_to "$OUT" --set "DEPLOY_RUN_ID=$RUN_ID" > "$RUN/render.log" 2>&1 || { cat "$RUN/render.log"; stop 3 "렌더 거절"; }
render_to "$OUT_FRESH" --set "DEPLOY_RUN_ID=$RUN_ID" --set WEB_REPLICAS=0 > "$RUN/render-web0.log" 2>&1 || { cat "$RUN/render-web0.log"; stop 3 "렌더 거절(web 0)"; }
node "$K8S_DIR/check-manifests.mjs" "$OUT" --secrets-env "$APP_ENV" > "$RUN/check.log" 2>&1 || { tail -15 "$RUN/check.log"; stop 3 "매니페스트 정적 검사 FAIL"; }
pass "렌더·정적 검사($(tail -1 "$RUN/check.log" | sed 's/^PASS //'))"
grep -h '^ *image:' "$OUT"/*.yaml | grep -v '@sha256:' && stop 3 "다이제스트가 아닌 이미지 참조"
pass "이미지 = 다이제스트 · DEPLOY_SHA ${V_DEPLOY_SHA:0:8}"
K apply --dry-run=server -f "$OUT/" > "$RUN/dry-run.log" 2>&1 || { tail -10 "$RUN/dry-run.log"; stop 3 "server dry-run 거절"; }
pass "server dry-run"
keys() { K get secret "$1" -o 'go-template={{range $k, $v := .data}}{{$k}}{{"\n"}}{{end}}' 2>/dev/null; }
dbk=$(keys sl-db); for k in DB_HOST DB_PORT DB_NAME DB_USER DB_PASSWORD; do grep -qx "$k" <<< "$dbk" || stop 3 "Secret sl-db 에 $k 없음(create-secrets.sh)"; done
apk=$(keys sl-app); for k in APP_JWT_SECRET APP_ENC_KEY APP_SEED_SUPER_PASSWORD APP_SEED_ADMIN_PASSWORD APP_COMM_INVITE_PEPPER APP_PUBLIC_URL; do grep -qx "$k" <<< "$apk" || stop 3 "Secret sl-app 에 $k 없음(create-secrets.sh)"; done
grep -qx APP_LLM_ROUTE <<< "$apk" && info "sl-app 에 APP_LLM_ROUTE 있음 — 빈 값이면 서버가 안 뜬다(create-secrets.sh 가 빈 값은 거절)"
[ "$V_ANCHOR_ENABLED" = "true" ] && { grep -qx ANCHOR_KEY <<< "$apk" || stop 3 "ANCHOR_ENABLED=true 인데 sl-app 에 ANCHOR_KEY 없음"; }
K get secret "$V_IMAGE_PULL_SECRET_NAME" -o name >/dev/null 2>&1 || stop 3 "이미지 받기 Secret $V_IMAGE_PULL_SECRET_NAME 없음"
[ "$V_TLS_MODE" = "center" ] && { K get secret "$V_TLS_SECRET_NAME" -o name >/dev/null 2>&1 || stop 3 "TLS Secret $V_TLS_SECRET_NAME 없음(센터 인증서)"; }
pass "Secret 키 이름 확인(값은 읽지 않음)"
deploy_lock "deploy $RUN_ID ${V_DEPLOY_SHA:0:8}" || stop 4 "동시 배포 거절"
cp "$LOCK" "$RUN/images.lock"

STAGE="DB 준비"
if [ "$V_DB_MODE" = "selfhosted" ]; then
  say "1) 자체 DB(StatefulSet)"
  if K get statefulset sl-db -o name >/dev/null 2>&1; then
    have=$(K get statefulset sl-db -o 'jsonpath={.spec.template.spec.containers[0].image}' 2>/dev/null)
    [ "$have" = "$V_IMG_DB" ] && info "sl-db 있음 · 같은 이미지 — 손대지 않음" || warn "sl-db 이미지 «$have» ≠ 값 «$V_IMG_DB» — 이 스크립트는 DB 를 바꾸지 않는다(별도 절차)"
  else
    K apply -f "$OUT/20-db-selfhosted.yaml" > "$RUN/db-apply.log" 2>&1 || stop 1 "DB apply 실패"
    info "sl-db 새로 만듦"
  fi
  K rollout status statefulset/sl-db --timeout="$ROLLOUT_TIMEOUT" > "$RUN/db-rollout.log" 2>&1 || stop 1 "DB 준비 안 됨"
  pass "DB 준비"
else info "1) 외부 관리형 DB — 이 네임스페이스에 DB 를 만들지 않는다"; fi

STAGE="DB 탐지"; say "2) DB 탐지(새 DB / 기존 DB)"
run_job probe "sl-probe-$RUN_ID" "$RUN/probe.log" --set PROBE_ENSURE_VECTOR=0 || { tail -3 "$RUN/probe.log"; stop 1 "DB 탐지 Job 실패(rc $JOB_RC)"; }
pl=$(grep '^PROBE ' "$RUN/probe.log" | tail -1); echo "  $pl"
[[ "$pl" =~ public_tables=([0-9]+)\ history=([01]) ]] || stop 1 "탐지 결과를 못 읽었다 — 새 DB 인지 기존 DB 인지 판단 불가"
PUB="${BASH_REMATCH[1]}"; HIST="${BASH_REMATCH[2]}"
if [ "$PUB" = "0" ]; then MODE=fresh; else MODE=existing; fi
ING_NOW=0; K get ingress sl-ingress -o name >/dev/null 2>&1 && ING_NOW=1
[ "$MODE" = "fresh" ] && [ "$HIST" = "1" ] && stop 9 "public 표 0 인데 마이그레이션 이력 표가 있다 — 상태 모순(사람 확인)"
[ "$MODE" = "fresh" ] && [ "$ING_NOW" = "1" ] && stop 9 "새 DB(표 0)인데 공개 입구(Ingress sl-ingress)가 이미 있다 — 빈 DB 를 공개하게 된다(사람 확인)"
info "모드 $MODE(public 표 $PUB · 이력 $HIST)"
STAGE="저장소"; K apply -f "$OUT/10-storage.yaml" -f "$OUT/60-backup-cronjob.yaml" > "$RUN/storage.log" 2>&1 || stop 1 "PVC·백업 CronJob apply 실패"
pass "PVC·정기 백업 CronJob"

migrate() {   # $1 = fresh|existing
  STAGE="마이그레이션($1)"
  run_job migrate "sl-migrate-$1-$RUN_ID" "$RUN/migrate-$1.log" --set "MIGRATE_MODE=$1"; local ok=$?
  grep -vE '^\s*$' "$RUN/migrate-$1.log" | tail -4 | sed 's/^/  /'
  [ "$ok" = "0" ] && [ "$JOB_RC" = "0" ] && { pass "마이그레이션($1)"; return 0; }
  case "$JOB_RC" in
    4) stop 4 "마이그레이션 잠금 — 다른 배포가 진행 중(동시 배포 거절)" ;;
    5) stop 5 "마이그레이션 이력 ≠ 파일(sha256·순서) — 원인 확인 전 진행 금지($RUN/migrate-$1.log)" ;;
    6) stop 6 "이력 없는 기존 DB 의 스키마가 기준 지문과 다르다 — 기준 이력을 만들지 않았다" ;;
    *) stop 1 "마이그레이션 FAIL(rc $JOB_RC · $RUN/migrate-$1.log)" ;;
  esac; }
apply_app() {   # $1 = web 매니페스트 폴더(새 DB 면 replicas 0 판)
  local files=("$OUT/00-config.yaml" "$OUT/30-backend.yaml")
  [ "$V_ANCHOR_ENABLED" = "true" ] && files=("$OUT/50-anchor.yaml" "${files[@]}")
  local a=(); for f in "${files[@]}"; do a+=(-f "$f"); done
  CHANGED=1
  K apply "${a[@]}" > "$RUN/app-apply.log" 2>&1 || stop 1 "설정·backend apply 실패"
  K rollout status deployment/sl-backend --timeout="$ROLLOUT_TIMEOUT" > "$RUN/backend-rollout.log" 2>&1 || stop 1 "backend 준비 안 됨(kubectl -n $NS logs deploy/sl-backend)"
  pass "backend 준비"; }
parity() {   # $1 = 기준 시각(그 뒤 로그만)
  STAGE="스키마 판정"; local sp="" i
  for i in $(seq 1 12); do sp=$(K logs deployment/sl-backend --since-time="$1" 2>/dev/null | grep '\[schema-parity\]' || true); [ -n "$sp" ] && break; sleep "$POLL"; done
  [ -n "$sp" ] || stop 7 "[schema-parity] 줄을 못 찾았다 — 스키마 판정 없이 공개하지 않는다(kubectl -n $NS logs deploy/sl-backend | grep schema-parity)"
  printf '%s\n' "$sp" | head -4 | sed -E 's/^.*(\[schema-parity\])/  \1/'
  printf '%s\n' "$sp" | grep -qE '⚠|⛔|못 잼' && stop 7 "[schema-parity] 불일치 — backend/db-migration 적용 확인(GET /api/build/schema · super)"
  pass "[schema-parity] 불일치 0"; }

if [ "$MODE" = "existing" ]; then
  STAGE="백업"; say "3) 백업(기존 DB · 바꾸기 전)"
  run_job backup "sl-backup-$RUN_ID" "$RUN/backup.log" --set BACKUP_LABEL=pre-deploy || { tail -3 "$RUN/backup.log"; stop 1 "백업 실패 — 백업 없이 진행하지 않는다"; }
  BK=$(sed -nE 's#^PASS 백업 /backups/([^ ]+) .*#\1#p' "$RUN/backup.log" | tail -1)
  [ -n "$BK" ] || stop 1 "백업 파일 이름을 못 읽었다"
  pass "백업 $BK"
  say "4) 마이그레이션(기존 DB · 새 판 backend 를 건드리기 전 · 옛 판은 계속 돈다)"
  migrate existing
  say "5) 설정·backend(새 판)"; since=$(date -u +%Y-%m-%dT%H:%M:%SZ); apply_app
  parity "$since"
  say "6) web(새 판)"; STAGE="web"
  K apply -f "$OUT/40-web.yaml" > "$RUN/web-apply.log" 2>&1 || stop 1 "web apply 실패"
else
  STAGE="vector 확장"; say "3) vector 확장(새 DB)"
  run_job probe "sl-probe-vec-$RUN_ID" "$RUN/probe-vec.log" --set PROBE_ENSURE_VECTOR=1 || { tail -2 "$RUN/probe-vec.log"; stop 1 "vector 확장 없음 — 센터에 pgvector 확장 요청"; }
  pass "vector 확장"
  say "4) 설정·backend · web 은 0 · Ingress 없음(새 DB)"
  CHANGED=1; K apply -f "$OUT_FRESH/40-web.yaml" > "$RUN/web0-apply.log" 2>&1 || stop 1 "web(0) apply 실패"
  apply_app
  say "5) 마이그레이션(새 DB · backend 가 만든 표 위에 전부)"
  migrate fresh
  say "6) backend 재시작 → 스키마 판정"; STAGE="재시작"
  since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  K rollout restart deployment/sl-backend > "$RUN/restart.log" 2>&1 || stop 1 "backend 재시작"
  K rollout status deployment/sl-backend --timeout="$ROLLOUT_TIMEOUT" >> "$RUN/restart.log" 2>&1 || stop 1 "재시작 뒤 준비 안 됨"
  parity "$since"
  say "7) web 늘림 — 마이그레이션·스키마 판정 뒤"; STAGE="web"
  K scale deployment/sl-web --replicas="$V_WEB_REPLICAS" > "$RUN/web-scale.log" 2>&1 || stop 1 "web scale"
fi
K rollout status deployment/sl-web --timeout="$ROLLOUT_TIMEOUT" > "$RUN/web-rollout.log" 2>&1 || stop 1 "web 준비 안 됨"
pass "web 준비"
STAGE="Ingress"; say "공개 입구(Ingress) — 마지막"
ingf=$(ls "$OUT"/90-ingress-*.yaml 2>/dev/null | head -1); [ -n "$ingf" ] || stop 1 "Ingress 매니페스트 없음"
K apply -f "$ingf" > "$RUN/ingress.log" 2>&1 || stop 1 "Ingress apply 실패"
pass "Ingress"
STAGE="스모크"; say "스모크 https://$V_PUBLIC_HOST"
tls=(); [ "$V_SMOKE_TLS" = "insecure" ] && tls=(--tls internal)
$SMOKE --url "https://$V_PUBLIC_HOST" --sha "$V_DEPLOY_SHA" --env "$APP_ENV" "${tls[@]}" > "$RUN/smoke.log" 2>&1; src=$?
tail -14 "$RUN/smoke.log" | sed 's/^/  /'
[ "$src" = "0" ] || stop 8 "스모크 FAIL"
STAGE="기록"
K get deployment -l app.kubernetes.io/part-of=safeledger -o 'jsonpath={range .items[*]}{.metadata.name}={.spec.template.spec.containers[0].image}{"\n"}{end}' > "$RUN/deployed-images.txt" 2>/dev/null || true
printf 'deploy_sha=%s\nmode=%s\nrun=%s\nbackup=%s\nnamespace=%s\ncontext=%s\n' "$V_DEPLOY_SHA" "$MODE" "$RUN_ID" "$BK" "$NS" "$CTX" > "$RUN/deployed.txt"
echo; echo "배포 PASS — ${V_DEPLOY_SHA:0:8} · https://$V_PUBLIC_HOST · 모드 $MODE${BK:+ · 배포 전 백업 $BK} · 기록 $RUN"
