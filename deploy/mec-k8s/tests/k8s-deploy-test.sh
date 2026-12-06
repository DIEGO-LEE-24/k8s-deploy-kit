#!/usr/bin/env bash
# deploy/mec-k8s 순서·멈춤 시험 — 클러스터·도커·네트워크 없이(kubectl·docker·unzip·psql 대역).
#   A 새 DB: Ingress 없음 + web 0 이 마이그레이션(fresh) 성공·스키마 판정 뒤까지 · Ingress 가 마지막
#   B 기존 DB: 백업 → 마이그레이션(existing) → backend 이미지 · 마이그레이션 실패면 backend 이미지·Ingress 그대로 · 종료 ≠ 0
#   C 마이그레이션 잠금 4 · 불일치 5·6 → 같은 종료코드로 멈춤 · 동시 배포 잠금
#   D 렌더가 미해결 자리표시자·UNKNOWN 을 거절   E 렌더 결과에 비밀 값 없음   F 이미지는 다이제스트로만
#   G 사전조건(DEPLOY_SHA·TLS none·Secret 키)  H 스키마 판정·스모크 실패  R 되돌리기  S 정적 검사  P harbor-push  O ops 스크립트  X create-secrets
# 사용: bash deploy/mec-k8s/tests/k8s-deploy-test.sh   (TEST_ONLY=A,B 로 묶음만 · K8S_UNDER_TEST=<복사본> 으로 극성 시험)
# 종료: 0 전부 PASS · 1 FAIL 있음
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
K8S="${K8S_UNDER_TEST:-$(cd "$HERE/.." && pwd)}"
SRC_REPO="$(cd "$HERE/../../.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
P=0; F=0
ok() { if [ "$2" = "1" ]; then echo "  PASS $1"; P=$((P+1)); else echo "  FAIL $1${3:+ — $3}"; F=$((F+1)); fi; }
want() { [ -z "${TEST_ONLY:-}" ] || [[ ",$TEST_ONLY," == *",$1,"* ]]; }
b() { if eval "$1" >/dev/null 2>&1; then echo 1; else echo 0; fi; }
# 가짜 비밀(실행할 때만 무작위로 만든다 — 저장소에 비밀처럼 생긴 문자열을 두지 않는다)
node -e "const c=require('crypto');const r=n=>c.randomBytes(n).toString('base64url');const kv={APP_PUBLIC_URL:'https://sl.test.local',DB_PASSWORD:r(24),APP_JWT_SECRET:r(48),ANCHOR_KEY:r(24),APP_ENC_KEY:c.randomBytes(32).toString('base64'),APP_COMM_INVITE_PEPPER:r(32),APP_SEED_SUPER_PASSWORD:r(18),APP_SEED_ADMIN_PASSWORD:r(18)};require('fs').writeFileSync(process.argv[1],Object.entries(kv).map(([k,v])=>k+'='+v).join('\n')+'\n')" "$T/app.env"
printf '#!/usr/bin/env bash\necho "SMOKE $*" >> "$SHIM_LOG"; echo "스모크 대역"; exit ${SHIM_RC_SMOKE:-0}\n' > "$T/smoke.sh"
VAL="$HERE/fixtures/values.test.env"; LCK="$HERE/fixtures/images.test.lock"
OLD_IMG="harbor.test.local/safeledger/safeledger-backend@sha256:$(printf '0%.0s' $(seq 1 64))"
N=0
# 배포 한 번 — 결과: RC · LOG(기록) · ST(상태) · OUT(출력)
deploy() { N=$((N+1)); LOG="$T/log$N"; ST="$T/st$N"; OUT="$T/out$N"; : > "$LOG"; mkdir -p "$ST"
  [ -n "${PRE_BACKEND:-}" ] && { echo "$PRE_BACKEND" > "$ST/deploy-sl-backend.image"; echo x > "$ST/deploy-sl-backend.revs"; }
  [ -n "${PRE_INGRESS:-}" ] && touch "$ST/ingress-sl-ingress"
  [ -n "${PRE_LOCK:-}" ] && echo held > "$ST/lock"
  [ -n "${PRE_STS:-}" ] && echo "$PRE_STS" > "$ST/sts-sl-db"
  env SHIM_LOG="$LOG" SHIM_STATE="$ST" KUBECTL="$HERE/shim/kubectl" SL_K8S_VALUES="${VALUES_OVR:-$VAL}" SL_K8S_LOCK="${LOCK_OVR:-$LCK}" \
    SL_K8S_APP_ENV="$T/app.env" SL_K8S_SMOKE="bash $T/smoke.sh" SL_K8S_POLL_SEC=0 SL_K8S_RUNS_DIR="$T/runs" "$@" bash "$K8S/k8s-deploy.sh" > "$OUT" 2>&1
  RC=$?; }
ln1() { grep -n -m1 -E "$1" "$LOG" | cut -d: -f1; }
lnL() { grep -n -E "$1" "$LOG" | tail -1 | cut -d: -f1; }
cnt() { grep -cE "$1" "$LOG"; }
lt() { [ -n "$1" ] && [ -n "$2" ] && [ "$1" -lt "$2" ]; }
MUT='^(APPLY (Deployment|StatefulSet|Ingress|ConfigMap|Service|PersistentVolumeClaim|CronJob)|SCALE|RESTART|UNDO)'

if want A; then echo "A 새 DB — 공개 입구는 마이그레이션·스키마 판정 뒤, Ingress 는 마지막"
  deploy SHIM_PUBLIC_TABLES=0
  ok "A1 성공 종료 0" "$([ "$RC" = 0 ] && echo 1 || echo 0)" "rc=$RC $(tail -2 "$OUT" | tr '\n' ' ')"
  mf=$(ln1 '^JOB sl-migrate-fresh-.* rc=0'); par=$(lnL '^PARITYLOG'); sc=$(ln1 '^SCALE sl-web [1-9]'); ing=$(ln1 '^APPLY Ingress/'); w0=$(ln1 '^APPLY Deployment/sl-web .*replicas=0')
  ok "A2 web 은 replicas 0 으로 먼저 만든다(마이그레이션 전)" "$(b "lt '$w0' '$mf'")" "web0=$w0 migrate=$mf"
  ok "A3 web replicas>0 인 apply 가 한 번도 없다(늘림은 scale 로만)" "$([ "$(cnt '^APPLY Deployment/sl-web .*replicas=[1-9]')" = 0 ] && echo 1 || echo 0)"
  ok "A4 web 늘림 = 마이그레이션(fresh) 성공 뒤 · 스키마 판정 뒤" "$(b "lt '$mf' '$sc' && lt '$par' '$sc'")" "migrate=$mf parity=$par scale=$sc"
  ok "A5 backend 재시작이 마이그레이션 뒤 · 판정 앞" "$(b "lt '$mf' '$(ln1 '^RESTART deployment/sl-backend')' && lt '$(ln1 '^RESTART deployment/sl-backend')' '$par'")"
  ok "A6 Ingress 는 web 늘림·판정 뒤" "$(b "lt '$sc' '$ing' && lt '$par' '$ing'")" "scale=$sc ingress=$ing"
  ok "A7 Ingress 가 마지막 변경(뒤에 apply·scale·restart 없음)" "$([ -n "$ing" ] && [ "$(lnL "$MUT")" = "$ing" ] && echo 1 || echo 0)" "last=$(lnL "$MUT") ingress=$ing"
  ok "A8 스모크는 Ingress 뒤 · 배포 SHA 40자로" "$(b "lt '$ing' '$(ln1 '^SMOKE ')' && grep -q -- '--sha 6710be014332a6d6fcfba56e0c3a175462fb797b' '$LOG'")"
  ok "A9 마이그레이션 Job 인자 --mode fresh" "$(b "grep -qE '^APPLY Job/sl-migrate-fresh-.* mode=fresh' '$LOG'")"
  ok "A10 잠금 잡고 끝에 풂" "$(b "[ \"\$(ln1 '^LOCK$')\" -lt \"\$(ln1 '^DRYRUN')\" ] || true; grep -qx LOCK '$LOG' && grep -qx UNLOCK '$LOG'")"
  deploy SHIM_PUBLIC_TABLES=0 SHIM_RC_MIGRATE_FRESH=1
  ok "A11 마이그레이션(fresh) 실패 → 종료 1 · Ingress 없음 · web 늘림 없음 · web 상태 0" "$([ "$RC" = 1 ] && [ "$(cnt '^APPLY Ingress/')" = 0 ] && [ "$(cnt '^SCALE sl-web')" = 0 ] && [ "$(cat "$ST/deploy-sl-web.replicas" 2>/dev/null)" = 0 ] && echo 1 || echo 0)" "rc=$RC"
  ok "A12 실패 안내에 되돌리기 명령" "$(b "grep -q 'rollback.sh' '$OUT'")"
  PRE_INGRESS=1 deploy SHIM_PUBLIC_TABLES=0
  ok "A13 새 DB 인데 Ingress 가 이미 있음 → 종료 9 · 앱 apply 0" "$([ "$RC" = 9 ] && [ "$(cnt '^APPLY (Deployment|ConfigMap)/sl-(backend|web)')" = 0 ] && echo 1 || echo 0)" "rc=$RC"
  deploy SHIM_PUBLIC_TABLES=0 SHIM_HISTORY=1
  ok "A14 표 0 인데 이력 표 있음 → 종료 9" "$([ "$RC" = 9 ] && echo 1 || echo 0)" "rc=$RC"
  PRE_STS="harbor.test.local/other@sha256:$(printf '1%.0s' $(seq 1 64))" deploy SHIM_PUBLIC_TABLES=0
  ok "A15 자체 DB 가 이미 있으면 StatefulSet 을 다시 apply 하지 않는다(다른 이미지여도 WARN 만)" "$([ "$RC" = 0 ] && [ "$(cnt '^APPLY StatefulSet/')" = 0 ] && grep -q 'WARN sl-db 이미지' "$OUT" && echo 1 || echo 0)" "rc=$RC"
fi

if want B; then echo "B 기존 DB — 백업 → 마이그레이션(existing) → backend"
  PRE_BACKEND="$OLD_IMG" deploy SHIM_PUBLIC_TABLES=80 SHIM_HISTORY=1
  bk=$(ln1 '^JOB sl-backup-.* rc=0'); me=$(ln1 '^JOB sl-migrate-existing-.* rc=0'); be=$(ln1 '^APPLY Deployment/sl-backend '); cfg=$(ln1 '^APPLY ConfigMap/sl-backend-config'); ing=$(ln1 '^APPLY Ingress/')
  ok "B1 성공 종료 0" "$([ "$RC" = 0 ] && echo 1 || echo 0)" "rc=$RC $(tail -2 "$OUT" | tr '\n' ' ')"
  ok "B2 백업 → 마이그레이션(existing) → backend 이미지 순서" "$(b "lt '$bk' '$me' && lt '$me' '$be'")" "backup=$bk migrate=$me backend=$be"
  ok "B3 새 설정(ConfigMap)도 마이그레이션 뒤" "$(b "lt '$me' '$cfg'")"
  ok "B4 Ingress 가 마지막 변경" "$([ -n "$ing" ] && [ "$(lnL "$MUT")" = "$ing" ] && echo 1 || echo 0)"
  ok "B5 기존 DB 는 web 을 0 으로 만들지 않는다(무중단 화면)" "$([ "$(cnt '^APPLY Deployment/sl-web .*replicas=0')" = 0 ] && echo 1 || echo 0)"
  ok "B6 마이그레이션 Job 인자 --mode existing · fresh Job 없음" "$(b "grep -qE '^APPLY Job/sl-migrate-existing-.* mode=existing' '$LOG' && ! grep -q 'sl-migrate-fresh' '$LOG'")"
  ok "B7 배포 기록에 백업 이름" "$(b "grep -q 'backup-pre-deploy-20261102-000000.sql.gz' '$OUT'")"
  PRE_BACKEND="$OLD_IMG" deploy SHIM_PUBLIC_TABLES=80 SHIM_HISTORY=1 SHIM_RC_MIGRATE_EXISTING=1
  ok "B8 마이그레이션 실패 → 종료 ≠ 0" "$([ "$RC" != 0 ] && echo 1 || echo 0)" "rc=$RC"
  ok "B9 마이그레이션 실패 → backend·설정 apply 0 · 상태 이미지 = 옛 것" "$([ "$(cnt '^APPLY (Deployment/sl-backend|ConfigMap/sl-backend-config)')" = 0 ] && [ "$(cat "$ST/deploy-sl-backend.image")" = "$OLD_IMG" ] && echo 1 || echo 0)"
  ok "B10 마이그레이션 실패 → Ingress·web 변경 0" "$([ "$(cnt '^APPLY (Ingress|Deployment/sl-web)')" = 0 ] && [ "$(cnt '^SCALE')" = 0 ] && echo 1 || echo 0)"
  ok "B11 실패 안내 = «운영 무변경» + DB 되돌리기 명령(백업 이름)" "$(b "grep -q '운영 무변경' '$OUT' && grep -q -- '--with-db backup-pre-deploy-' '$OUT'")"
  PRE_BACKEND="$OLD_IMG" deploy SHIM_PUBLIC_TABLES=80 SHIM_HISTORY=1 SHIM_RC_BACKUP=1
  ok "B12 백업 실패 → 종료 1 · 마이그레이션 Job 없음 · backend apply 0" "$([ "$RC" = 1 ] && [ "$(cnt 'sl-migrate-')" = 0 ] && [ "$(cnt '^APPLY Deployment/sl-backend')" = 0 ] && echo 1 || echo 0)" "rc=$RC"
fi

if want C; then echo "C 마이그레이션 종료코드 4·5·6 · 동시 배포"
  for rc in 4 5 6; do
    PRE_BACKEND="$OLD_IMG" deploy SHIM_PUBLIC_TABLES=80 SHIM_HISTORY=1 SHIM_RC_MIGRATE_EXISTING=$rc
    ok "C$rc 기존 DB · migrate.mjs 종료 $rc → 배포 종료 $rc · backend·Ingress 변경 0" "$([ "$RC" = "$rc" ] && [ "$(cnt '^APPLY (Deployment|Ingress|ConfigMap/sl-backend)')" = 0 ] && echo 1 || echo 0)" "rc=$RC"
  done
  deploy SHIM_PUBLIC_TABLES=0 SHIM_RC_MIGRATE_FRESH=5
  ok "C7 새 DB · 마이그레이션 종료 5 → 배포 종료 5 · Ingress 0 · web 늘림 0" "$([ "$RC" = 5 ] && [ "$(cnt '^APPLY Ingress/')" = 0 ] && [ "$(cnt '^SCALE sl-web')" = 0 ] && echo 1 || echo 0)" "rc=$RC"
  PRE_LOCK=1 deploy SHIM_PUBLIC_TABLES=80 SHIM_HISTORY=1
  ok "C8 다른 배포가 잠금 보유 → 종료 4 · 아무 apply·Job 없음 · 남의 잠금을 지우지 않음" "$([ "$RC" = 4 ] && [ "$(cnt '^(APPLY|JOB|SCALE|RESTART)')" = 0 ] && [ -f "$ST/lock" ] && echo 1 || echo 0)" "rc=$RC"
fi

if want D; then echo "D 렌더 거절(미해결 자리표시자 · UNKNOWN)"
  node "$K8S/render.mjs" --values "$K8S/values.example.env" --out "$T/d1" > "$T/d1.log" 2>&1; r=$?
  ok "D1 예시 값(UNKNOWN) → 렌더 거절 종료 3 · 파일 0" "$([ "$r" = 3 ] && [ ! -d "$T/d1" -o -z "$(ls "$T/d1" 2>/dev/null)" ] && grep -q 'UNKNOWN 값이 쓰인다' "$T/d1.log" && echo 1 || echo 0)" "rc=$r"
  node "$K8S/render.mjs" --values "$K8S/values.example.env" --out "$T/d2" --allow-unknown > /dev/null 2>&1; r=$?
  ok "D2 --allow-unknown = 미리보기(종료 0 · PREVIEW 표식 · 파일 머리 경고)" "$([ "$r" = 0 ] && [ -f "$T/d2/PREVIEW" ] && grep -q '^# PREVIEW' "$T/d2/30-backend.yaml" && echo 1 || echo 0)"
  node "$K8S/check-manifests.mjs" "$T/d2" > /dev/null 2>&1; r=$?
  ok "D3 미리보기 결과는 정적 검사 FAIL(apply 금지)" "$([ "$r" = 1 ] && echo 1 || echo 0)"
  mkdir -p "$T/tpl/jobs"; cp "$K8S"/templates/*.yaml "$T/tpl/"; cp "$K8S"/templates/jobs/*.yaml "$T/tpl/jobs/"
  printf '  extraLabel: "${NOT_A_KEY}"\n' >> "$T/tpl/10-storage.yaml"
  node "$K8S/render.mjs" --values "$VAL" --lock "$LCK" --templates "$T/tpl" --out "$T/d4" > "$T/d4.log" 2>&1; r=$?
  ok "D4 채울 값 없는 자리표시자 → 거절 종료 3(이름 표시)" "$([ "$r" = 3 ] && grep -q 'NOT_A_KEY' "$T/d4.log" && echo 1 || echo 0)" "rc=$r"
  node "$K8S/render.mjs" --values "$VAL" --lock "$LCK" --out "$T/d5" --job migrate --set JOB_NAME=sl-x > "$T/d5.log" 2>&1; r=$?
  ok "D5 Job 변수(MIGRATE_MODE) 빠지면 거절" "$([ "$r" = 3 ] && grep -q 'MIGRATE_MODE' "$T/d5.log" && echo 1 || echo 0)"
  sed 's/^PUBLIC_HOST=.*/PUBLIC_HOST=UNKNOWN/' "$VAL" > "$T/v-unk.env"
  VALUES_OVR="$T/v-unk.env" deploy SHIM_PUBLIC_TABLES=0
  ok "D6 값 하나가 UNKNOWN → 배포 종료 2·3 · 클러스터 변경 0" "$([[ "$RC" =~ ^[23]$ ]] && [ "$(cnt '^(APPLY|JOB|SCALE|LOCK)')" = 0 ] && echo 1 || echo 0)" "rc=$RC"
  printf 'NAMESPCE=x\n' >> "$T/v-typo.env"; cat "$VAL" >> "$T/v-typo.env"
  node "$K8S/render.mjs" --values "$T/v-typo.env" --lock "$LCK" --out "$T/d7" > "$T/d7.log" 2>&1; r=$?
  ok "D7 모르는 키(오타) → 거절" "$([ "$r" = 3 ] && grep -q 'NAMESPCE' "$T/d7.log" && echo 1 || echo 0)"
  sed 's/^DB_MODE=.*/DB_MODE=external/; s/^DB_PVC_SIZE=.*/DB_PVC_SIZE=UNKNOWN/' "$VAL" > "$T/v-ext.env"
  node "$K8S/render.mjs" --values "$T/v-ext.env" --lock "$LCK" --out "$T/d8" > /dev/null 2>&1; r=$?
  ok "D8 외부 DB 면 쓰이지 않는 DB_PVC_SIZE=UNKNOWN 은 허용 · StatefulSet 안 나옴" "$([ "$r" = 0 ] && [ ! -f "$T/d8/20-db-selfhosted.yaml" ] && echo 1 || echo 0)" "rc=$r"
  # 공개 이름 별칭(www) — 실제 배포에서 확인: 재배포 Ingress 에 issuer 어노테이션 · 이름 2 · tls hosts 2 + secretName 이 빠지면 센터 설정이 지워진다
  node "$K8S/render.mjs" --values "$VAL" --lock "$LCK" --out "$T/d9" --set TLS_MODE=cert-manager --set CERT_ISSUER=letsencrypt-test --set TLS_SECRET_NAME=sl-test-tls --set PUBLIC_HOST_ALIASES=www.sl.test.local > "$T/d9.log" 2>&1; r=$?
  tr -d '\r' < "$T/d9/90-ingress-certmanager.yaml" > "$T/d9.ing" 2>/dev/null
  ok "D9 별칭 → tls.hosts 2 · rules 2 · issuer 어노테이션 · Secret 이름 · 정적 검사 PASS" "$([ "$r" = 0 ] && [ "$(grep -cxE '        - (www\.)?sl\.test\.local' "$T/d9.ing")" = 2 ] && [ "$(grep -cxE '    - host: (www\.)?sl\.test\.local' "$T/d9.ing")" = 2 ] && grep -qxF '    cert-manager.io/cluster-issuer: "letsencrypt-test"' "$T/d9.ing" && grep -qxF '      secretName: sl-test-tls' "$T/d9.ing" && node "$K8S/check-manifests.mjs" "$T/d9" > /dev/null 2>&1 && echo 1 || echo 0)" "rc=$r"
  node "$K8S/render.mjs" --values "$VAL" --lock "$LCK" --out "$T/d10" > /dev/null 2>&1; r=$?
  tr -d '\r' < "$T/d10/90-ingress-center.yaml" > "$T/d10.ing" 2>/dev/null
  ok "D10 별칭 키 없음 = none → 이름 1개(예전과 같음)" "$([ "$r" = 0 ] && [ "$(grep -cE '^        - ' "$T/d10.ing")" = 1 ] && [ "$(grep -cE '^    - host: ' "$T/d10.ing")" = 1 ] && grep -qxF '    - host: sl.test.local' "$T/d10.ing" && echo 1 || echo 0)" "rc=$r"
  node "$K8S/render.mjs" --values "$VAL" --lock "$LCK" --out "$T/d11" --set PUBLIC_HOST_ALIASES=sl.test.local > "$T/d11.log" 2>&1; r=$?
  ok "D11 별칭 = PUBLIC_HOST(중복) → 거절" "$([ "$r" = 3 ] && grep -q '공개 이름 중복' "$T/d11.log" && echo 1 || echo 0)" "rc=$r"
  node "$K8S/render.mjs" --values "$VAL" --lock "$LCK" --out "$T/d12" --set 'PUBLIC_HOST_ALIASES=WWW_x.test' > "$T/d12.log" 2>&1; r=$?
  ok "D12 별칭 형식 오류 → 거절" "$([ "$r" = 3 ] && grep -q '형식 오류 PUBLIC_HOST_ALIASES' "$T/d12.log" && echo 1 || echo 0)" "rc=$r"
  rm -rf "$T/d13"; cp -r "$T/d9" "$T/d13"; sed -i '/^        - www\.sl\.test\.local/d' "$T/d13/90-ingress-certmanager.yaml"
  node "$K8S/check-manifests.mjs" "$T/d13" > "$T/d13.log" 2>&1; r=$?
  ok "D13 www 가 rules 에만 있고 tls.hosts 에 없음 → 정적 검사 FAIL" "$([ "$r" = 1 ] && grep -q 'tls.hosts 에 없다' "$T/d13.log" && echo 1 || echo 0)" "rc=$r"
fi

if want E; then echo "E 비밀 값이 렌더 결과에 없다"
  node "$K8S/render.mjs" --values "$VAL" --lock "$LCK" --out "$T/e1" > /dev/null 2>&1
  leaks=0; while IFS='=' read -r k v; do [ -n "$v" ] && [[ "$k" != APP_PUBLIC_URL ]] && grep -rqF -- "$v" "$T/e1" && leaks=$((leaks+1)); done < "$T/app.env"
  ok "E1 앱 비밀 env 의 값 0건이 렌더 결과에 있다" "$([ "$leaks" = 0 ] && echo 1 || echo 0)" "leaks=$leaks"
  ok "E2 kind: Secret · stringData 없음" "$([ "$(grep -rlE '^kind: Secret|stringData' "$T/e1" | wc -l)" = 0 ] && echo 1 || echo 0)"
  ok "E3 정적 검사 --secrets-env PASS" "$(b "node '$K8S/check-manifests.mjs' '$T/e1' --secrets-env '$T/app.env'")"
  cp "$VAL" "$T/v-sec.env"; echo "APP_JWT_SECRET=abcdefgh12345678" >> "$T/v-sec.env"
  node "$K8S/render.mjs" --values "$T/v-sec.env" --lock "$LCK" --out "$T/e4" > "$T/e4.log" 2>&1; r=$?
  ok "E4 values 에 비밀 키 → 거절 · 값은 출력 안 함" "$([ "$r" = 3 ] && grep -q '비밀처럼 생긴 키 APP_JWT_SECRET' "$T/e4.log" && ! grep -q abcdefgh12345678 "$T/e4.log" && echo 1 || echo 0)"
  node "$K8S/render.mjs" --values "$VAL" --lock "$LCK" --out "$T/e5" --set DB_PASSWORD=zzzzzzzz > "$T/e5.log" 2>&1; r=$?
  ok "E5 --set DB_PASSWORD → 거절" "$([ "$r" = 3 ] && echo 1 || echo 0)"
  cp -r "$T/e1" "$T/e6"; sed -i 's#^            - name: APP_ANCHOR_KEY#            - name: APP_JWT_SECRET\n              value: "literal-not-allowed"\n            - name: APP_ANCHOR_KEY#' "$T/e6/30-backend.yaml"
  ok "E6 env 에 비밀 이름 + value 리터럴 → 정적 검사 FAIL" "$(b "! node '$K8S/check-manifests.mjs' '$T/e6' && node '$K8S/check-manifests.mjs' '$T/e6' | grep -q 'APP_JWT_SECRET 이 secretKeyRef'")"
  cp -r "$T/e1" "$T/e7"; printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: x\n  namespace: sl-test\nstringData:\n  a: b\n' > "$T/e7/99-secret.yaml"
  ok "E7 kind: Secret 문서 → 정적 검사 FAIL" "$(b "! node '$K8S/check-manifests.mjs' '$T/e7'")"
  ok "E8 ConfigMap 에 APP_LLM_ROUTE 없음(빈 값 = 서버 기동 실패 · A-1086)" "$(b "! grep -qE '^ +APP_LLM_ROUTE:' '$T/e1/00-config.yaml'")"
fi

if want F; then echo "F 이미지 = 다이제스트로만"
  node "$K8S/render.mjs" --values "$VAL" --lock "$LCK" --out "$T/f1" > /dev/null 2>&1
  n=$(grep -h '^ *image:' "$T/f1"/*.yaml | wc -l); nd=$(grep -h '^ *image:' "$T/f1"/*.yaml | grep -cE '@sha256:[0-9a-f]{64}$')
  ok "F1 렌더 결과 image 줄 전부 @sha256:64자($nd/$n)" "$([ "$n" -gt 0 ] && [ "$n" = "$nd" ] && echo 1 || echo 0)"
  sed 's/^BACKEND_DIGEST=.*/BACKEND_DIGEST=latest/' "$LCK" > "$T/l-tag.lock"
  node "$K8S/render.mjs" --values "$VAL" --lock "$T/l-tag.lock" --out "$T/f2" > "$T/f2.log" 2>&1; r=$?
  ok "F2 다이제스트 대신 태그(latest) → 렌더 거절" "$([ "$r" = 3 ] && grep -q 'BACKEND_DIGEST' "$T/f2.log" && echo 1 || echo 0)"
  cp -r "$T/f1" "$T/f3"; sed -i -E 's#(image: harbor.test.local/safeledger/safeledger-web)@sha256:[0-9a-f]+#\1:latest#' "$T/f3/40-web.yaml"
  ok "F3 :latest 이미지 → 정적 검사 FAIL" "$(b "! node '$K8S/check-manifests.mjs' '$T/f3'")"
  cp -r "$T/f1" "$T/f3b"; sed -i -E 's#(image: harbor.test.local/safeledger/safeledger-web)@sha256:[0-9a-f]+#\1:v1.2#' "$T/f3b/40-web.yaml"
  node "$K8S/check-manifests.mjs" "$T/f3b" > "$T/f3b.log" 2>&1; r=$?
  ok "F3b :latest 가 아닌 일반 태그(:v1.2) → 정적 검사 FAIL «다이제스트 아님»" "$([ "$r" != 0 ] && grep -q '다이제스트 아님' "$T/f3b.log" && echo 1 || echo 0)" "rc=$r"
  sed 's/^REGISTRY=.*/REGISTRY=harbor.other.local\/x/' "$LCK" > "$T/l-reg.lock"
  node "$K8S/render.mjs" --values "$VAL" --lock "$T/l-reg.lock" --out "$T/f4" > "$T/f4.log" 2>&1; r=$?
  ok "F4 lock 의 REGISTRY ≠ values → 거절" "$([ "$r" = 3 ] && grep -q 'lock ≠ values: REGISTRY' "$T/f4.log" && echo 1 || echo 0)"
  deploy SHIM_PUBLIC_TABLES=0
  ok "F5 배포가 apply 한 모든 image= 가 다이제스트" "$([ "$(grep -c ' image=' "$LOG")" -gt 0 ] && [ "$(grep ' image=' "$LOG" | grep -vcE 'image=[^ ]+@sha256:[0-9a-f]{64}( |$)')" = 0 ] && echo 1 || echo 0)"
  LOCK_OVR="$T/none.lock" deploy SHIM_PUBLIC_TABLES=0
  ok "F6 images.lock 없음 → 종료 3·클러스터 변경 0" "$([[ "$RC" =~ ^[23]$ ]] && [ "$(cnt '^(APPLY|JOB|LOCK)')" = 0 ] && echo 1 || echo 0)" "rc=$RC"
fi

if want G; then echo "G 사전조건"
  deploy SHIM_PUBLIC_TABLES=0 SL_K8S_EXPECT_SHA=deadbeef
  ok "G1 DEPLOY_SHA ≠ 기대(6710be01) → 종료 3 · 변경 0" "$([ "$RC" = 3 ] && [ "$(cnt '^(APPLY|JOB|LOCK)')" = 0 ] && echo 1 || echo 0)" "rc=$RC"
  sed 's/^TLS_MODE=.*/TLS_MODE=none/' "$VAL" > "$T/v-none.env"
  VALUES_OVR="$T/v-none.env" deploy SHIM_PUBLIC_TABLES=0
  ok "G2 TLS_MODE=none → 종료 3 · 변경 0" "$([ "$RC" = 3 ] && [ "$(cnt '^(APPLY|JOB|LOCK)')" = 0 ] && echo 1 || echo 0)" "rc=$RC"
  deploy SHIM_PUBLIC_TABLES=0 "SHIM_SECRET_KEYS_sl_app=APP_JWT_SECRET APP_ENC_KEY"
  ok "G3 Secret 필수 키 없음 → 종료 3 · 변경 0" "$([ "$RC" = 3 ] && [ "$(cnt '^(APPLY|JOB|LOCK)')" = 0 ] && grep -q 'APP_SEED_SUPER_PASSWORD 없음' "$OUT" && echo 1 || echo 0)" "rc=$RC"
  deploy SHIM_PUBLIC_TABLES=0 SHIM_RC_DRYRUN=1
  ok "G4 server dry-run 거절 → 종료 3 · 변경 0" "$([ "$RC" = 3 ] && [ "$(cnt '^(APPLY|JOB|LOCK)')" = 0 ] && echo 1 || echo 0)" "rc=$RC"
  deploy SHIM_PUBLIC_TABLES=0 SHIM_NO_SECRET=sl-tls
  ok "G5 센터 TLS Secret 없음 → 종료 3" "$([ "$RC" = 3 ] && echo 1 || echo 0)" "rc=$RC"
  ok "G6 출력에 비밀 값 없음(배포 전 과정)" "$(b "! grep -qF -- \"\$(sed -n 's/^APP_JWT_SECRET=//p' '$T/app.env')\" '$T'/out*")"
fi

if want H; then echo "H 스키마 판정·스모크"
  deploy SHIM_PUBLIC_TABLES=0 "SHIM_PARITY=[schema-parity] ⚠ 타입 불일치 1"
  ok "H1 ⚠ → 종료 7 · web 늘림 0 · Ingress 0" "$([ "$RC" = 7 ] && [ "$(cnt '^SCALE sl-web')" = 0 ] && [ "$(cnt '^APPLY Ingress/')" = 0 ] && echo 1 || echo 0)" "rc=$RC"
  deploy SHIM_PUBLIC_TABLES=0 "SHIM_PARITY=[schema-parity] 못 잼 — DB 질의 실패"
  ok "H2 «못 잼» → 종료 7" "$([ "$RC" = 7 ] && echo 1 || echo 0)" "rc=$RC"
  deploy SHIM_PUBLIC_TABLES=0 SHIM_PARITY=
  ok "H3 [schema-parity] 줄 없음 → 종료 7(판정 없이 공개 안 함)" "$([ "$RC" = 7 ] && [ "$(cnt '^APPLY Ingress/')" = 0 ] && echo 1 || echo 0)" "rc=$RC"
  PRE_BACKEND="$OLD_IMG" deploy SHIM_PUBLIC_TABLES=80 SHIM_HISTORY=1 "SHIM_PARITY=[schema-parity] ⛔ 없는 칸 2"
  ok "H4 기존 DB · ⛔ → 종료 7 · web·Ingress 변경 0 · 앱 되돌리기 안내" "$([ "$RC" = 7 ] && [ "$(cnt '^APPLY (Ingress|Deployment/sl-web)')" = 0 ] && grep -q 'bash deploy/mec-k8s/rollback.sh$' "$OUT" && echo 1 || echo 0)" "rc=$RC"
  deploy SHIM_PUBLIC_TABLES=0 SHIM_RC_SMOKE=1
  ok "H5 스모크 FAIL → 종료 8" "$([ "$RC" = 8 ] && echo 1 || echo 0)" "rc=$RC"
  deploy SHIM_PUBLIC_TABLES=0 SHIM_RC_ROLLOUT=1
  ok "H6 롤아웃 실패(DB) → 종료 1 · 앱 apply 0" "$([ "$RC" = 1 ] && [ "$(cnt '^APPLY Deployment/sl-backend')" = 0 ] && echo 1 || echo 0)" "rc=$RC"
fi

if want R; then echo "R 되돌리기"
  rb() { N=$((N+1)); LOG="$T/log$N"; ST="$T/st$N"; OUT="$T/out$N"; : > "$LOG"; mkdir -p "$ST"; printf 'x\nx\n' > "$ST/deploy-sl-backend.revs"; printf 'x\nx\n' > "$ST/deploy-sl-web.revs"
    env SHIM_LOG="$LOG" SHIM_STATE="$ST" KUBECTL="$HERE/shim/kubectl" SL_K8S_VALUES="$VAL" SL_K8S_LOCK="$LCK" SL_K8S_APP_ENV="$T/app.env" SL_K8S_SMOKE="bash $T/smoke.sh" SL_K8S_POLL_SEC=0 SL_K8S_RUNS_DIR="$T/runs" "$@" > "$OUT" 2>&1; RC=$?; }
  rb bash "$K8S/rollback.sh" --with-db backup-pre-deploy-20261102-000000.sql.gz --confirm-namespace sl-test
  ok "R1 DB 복원은 SL_CONFIRM_DB_RESTORE=yes 없으면 거절(종료 2 · 아무 변경 없음)" "$([ "$RC" = 2 ] && [ "$(cnt '^(JOB|SCALE|UNDO|LOCK)')" = 0 ] && echo 1 || echo 0)" "rc=$RC"
  rb env SL_CONFIRM_DB_RESTORE=yes bash "$K8S/rollback.sh" --with-db backup-pre-deploy-20261102-000000.sql.gz --confirm-namespace other-ns
  ok "R2 네임스페이스 확인 불일치 → 거절" "$([ "$RC" = 2 ] && [ "$(cnt '^(JOB|SCALE|UNDO)')" = 0 ] && echo 1 || echo 0)" "rc=$RC"
  rb env SL_CONFIRM_DB_RESTORE=yes bash "$K8S/rollback.sh" --with-db backup-pre-deploy-20261102-000000.sql.gz --confirm-namespace sl-test
  bk=$(ln1 '^JOB sl-backup-'); s0=$(ln1 '^SCALE sl-backend 0'); un=$(ln1 '^UNDO deployment/sl-backend'); rs=$(ln1 '^JOB sl-restore-'); s1=$(ln1 '^SCALE sl-backend 1')
  ok "R3 순서 = 현재 DB 백업 → backend 0 → 이미지 되돌림 → 복원 → backend 1" "$(b "lt '$bk' '$s0' && lt '$s0' '$un' && lt '$un' '$rs' && lt '$rs' '$s1' && [ '$RC' = 0 ]")" "rc=$RC bk=$bk s0=$s0 undo=$un restore=$rs s1=$s1"
  ok "R4 복원 Job = replace · RESTORE_CONFIRM=yes" "$(b "grep -q 'restore-mode: \"replace\"' '$T'/runs/rb*/render-sl-restore-*/restore.yaml && grep -A1 'name: RESTORE_CONFIRM' '$T'/runs/rb*/render-sl-restore-*/restore.yaml | grep -q '\"yes\"'")"
  rb env SL_CONFIRM_DB_RESTORE=yes SHIM_RC_RESTORE=1 bash "$K8S/rollback.sh" --with-db backup-pre-deploy-20261102-000000.sql.gz --confirm-namespace sl-test
  ok "R5 복원 실패 → 종료 1 · backend 다시 1" "$([ "$RC" = 1 ] && grep -q '^SCALE sl-backend 1' "$LOG" && echo 1 || echo 0)" "rc=$RC"
  rb bash "$K8S/rollback.sh"
  ok "R6 앱만 되돌리기 → UNDO backend·web · DB Job 0" "$([ "$RC" = 0 ] && [ "$(cnt '^UNDO')" = 2 ] && [ "$(cnt '^JOB')" = 0 ] && echo 1 || echo 0)" "rc=$RC"
  rb env SL_CONFIRM_DB_RESTORE=yes bash "$K8S/rollback.sh" --with-db '../etc/passwd' --confirm-namespace sl-test
  ok "R7 백업 이름에 경로 → 거절" "$([ "$RC" = 2 ] && echo 1 || echo 0)"
fi

if want S; then echo "S 정적 검사"
  node "$K8S/render.mjs" --values "$VAL" --lock "$LCK" --out "$T/s1" > /dev/null 2>&1
  for j in migrate probe backup restore; do node "$K8S/render.mjs" --values "$VAL" --lock "$LCK" --out "$T/sj" --job $j --set JOB_NAME=sl-x --set MIGRATE_MODE=fresh --set PROBE_ENSURE_VECTOR=0 --set BACKUP_LABEL=x --set RESTORE_MODE=drill --set RESTORE_FILE=backup-a.sql.gz --set RESTORE_CONFIRM=no >/dev/null 2>&1 && cp "$T/sj/$j.yaml" "$T/s1/job-$j.yaml"; done
  ok "S1 전 매니페스트(+Job 4) 정적 검사 PASS" "$(b "node '$K8S/check-manifests.mjs' '$T/s1'")"
  mut() { local name="$1" file="$2" from="$3" to="$4"; rm -rf "$T/sm"; cp -r "$T/s1" "$T/sm"
    node -e "const fs=require('fs');const f=process.argv[1];const s=fs.readFileSync(f,'utf8');const n=s.split(process.argv[2]).length-1;if(n<1){console.error('anchor 0');process.exit(9)}fs.writeFileSync(f,s.split(process.argv[2]).join(process.argv[3]))" "$T/sm/$file" "$from" "$to" || { ok "$name(변이 자리 없음)" 0; return; }
    ok "$name" "$(b "! node '$K8S/check-manifests.mjs' '$T/sm'")"; }
  mut "S2 readinessProbe 없음 → FAIL" 40-web.yaml "readinessProbe:" "xReadiness:"
  mut "S3 livenessProbe 없음 → FAIL" 30-backend.yaml "livenessProbe:" "xLiveness:"
  mut "S4 resources.limits 없음 → FAIL" 30-backend.yaml "            limits:" "            xlimits:"
  mut "S5 Service NodePort → FAIL" 30-backend.yaml "  type: ClusterIP" "  type: NodePort"
  mut "S6 backend replicas 2 → FAIL" 30-backend.yaml "  replicas: 1" "  replicas: 2"
  mut "S7 runAsNonRoot 없음 → FAIL" job-migrate.yaml "runAsNonRoot: true" "runAsNonRoot: false"
  mut "S8 ConfigMap 에 APP_LLM_ROUTE → FAIL" 00-config.yaml "  APP_DOC_URL: \"\"" "  APP_DOC_URL: \"\"
  APP_LLM_ROUTE: \"\""
  ok "S9 Caddy 설정이 deploy/Caddyfile 의 보안 헤더 5개·본문 상한·SPA 폴백을 모두 가짐" "$(b "for l in 'Strict-Transport-Security \"max-age=15552000; includeSubDomains\"' 'X-Frame-Options \"DENY\"' 'X-Content-Type-Options \"nosniff\"' 'Referrer-Policy \"strict-origin-when-cross-origin\"' 'Permissions-Policy \"camera=(self), geolocation=(self), microphone=(self)\"' 'max_size 32MB' 'try_files {path} /index.html' 'Cache-Control \"no-cache\"'; do grep -qF \"\$l\" '$SRC_REPO/deploy/Caddyfile' && grep -qF \"\$l\" '$T/s1/00-config.yaml' || exit 1; done")"
  ok "S10 자체 DB initdb SQL = deploy/init-pgvector.sql 의 문장" "$(b "grep -q 'CREATE EXTENSION IF NOT EXISTS vector;' '$SRC_REPO/deploy/init-pgvector.sql' && grep -q 'CREATE EXTENSION IF NOT EXISTS vector;' '$T/s1/20-db-selfhosted.yaml'")"
  ok "S11 yaml-lite 자체 시험" "$(b "node '$K8S/lib/yaml-lite.mjs' --selftest")"
fi

if want P; then echo "P harbor-push(대역 docker·unzip)"
  mkdir -p "$T/pbin" "$T/art/backend" "$T/art/web/dist"
  printf '#!/usr/bin/env bash\n[ "$1" = "-p" ] && cat "$2.props" && exit 0; exit 1\n' > "$T/pbin/unzip"
  printf '#!/usr/bin/env bash\necho "docker $*" >> "$T_DLOG"; exit 0\n' > "$T/pbin/docker"; chmod +x "$T/pbin/unzip" "$T/pbin/docker"
  echo jar > "$T/art/backend/app.jar"; echo '<html><script src="/a.js"></script></html>' > "$T/art/web/dist/index.html"; echo 'console.log(1)' > "$T/art/web/dist/a.js"
  SRCFIX="$T/srcfix"; bash "$HERE/fixtures/make-src-repo.sh" "$SRCFIX" "$SRC_REPO" > "$T/srcfix.sha" 2>&1
  hp() { N=$((N+1)); OUT="$T/out$N"; env SL_K8S_SRC_REPO="$SRCFIX" PATH="$T/pbin:$PATH" T_DLOG="$T/dlog$N" SL_K8S_VALUES="$VAL" SL_K8S_BUILD_DIR="$T/build" SL_K8S_LOCK_OUT="$T/p.lock" "$@" bash "$K8S/harbor-push.sh" --artifacts "$T/art" --dry-run > "$OUT" 2>&1; RC=$?; }
  echo '{"rev":"6710be01"}' > "$T/art/artifacts.json"; printf 'rev=6710be01\ndirty=false\n' > "$T/art/backend/app.jar.props"
  hp; ok "P1 스탬프 6710be01·dirty false·데모 흔적 0 → 검사 PASS(종료 0)" "$([ "$RC" = 0 ] && echo 1 || echo 0)" "rc=$RC $(tail -2 "$OUT" | tr '\n' ' ')"
  printf 'rev=02bd4880\ndirty=false\n' > "$T/art/backend/app.jar.props"
  hp; ok "P2 jar 스탬프 rev ≠ 6710be01 → 종료 5" "$([ "$RC" = 5 ] && echo 1 || echo 0)" "rc=$RC"
  printf 'rev=6710be01\ndirty=true\n' > "$T/art/backend/app.jar.props"
  hp; ok "P3 jar dirty=true → 종료 5" "$([ "$RC" = 5 ] && echo 1 || echo 0)" "rc=$RC"
  printf 'rev=6710be01\ndirty=false\n' > "$T/art/backend/app.jar.props"; echo 'x="demo-super"' > "$T/art/web/dist/b.js"
  hp; ok "P4 web 번들에 데모 비밀번호 흔적 → 종료 6" "$([ "$RC" = 6 ] && echo 1 || echo 0)" "rc=$RC"
  rm "$T/art/web/dist/b.js"; echo '{"rev":"aaaaaaaa"}' > "$T/art/artifacts.json"
  hp; ok "P5 artifacts.json rev 불일치 → 종료 5" "$([ "$RC" = 5 ] && echo 1 || echo 0)" "rc=$RC"
  ok "P6 dry-run 은 docker 를 부르지 않는다" "$(b "[ ! -s '$T/dlog$((N-4))' ]")"
  bpm=$(node -e "const s=require('fs').readFileSync(process.argv[1],'utf8');const m=/const marks = \[([^\]]*)\]/.exec(s);console.log(m?m[1]:'')" "$SRC_REPO/deploy/mec/build-prebuilt.mjs")
  smm=$(node -e "const s=require('fs').readFileSync(process.argv[1],'utf8');const m=/const demoMarks = \[([^\]]*)\]/.exec(s);console.log(m?m[1]:'')" "$SRC_REPO/deploy/mec/smoke.mjs")
  miss=0; for m in $(printf '%s,%s' "$bpm" "$smm" | tr ',' '\n' | sed -E "s/^ *'//; s/' *$//" | tr ' ' '#'); do m="${m//#/ }"; [ -n "$m" ] && ! grep -qF "'$m'" "$K8S/harbor-push.sh" && { echo "    빠진 표식 $m"; miss=$((miss+1)); }; done
  ok "P7 데모 표식 = build-prebuilt.mjs ∪ smoke.mjs 전부 harbor-push 에 있음" "$([ -n "$bpm" ] && [ -n "$smm" ] && [ "$miss" = 0 ] && echo 1 || echo 0)"
fi

if want O; then echo "O ops 스크립트(파드 안 · 대역 psql·pg_dump)"
  mkdir -p "$T/obin" "$T/bk"
  # psql 대역: 이력 표 질의 → $O_HIST · 그 밖 → 1 ; pg_dump 대역: COPY 줄
  printf '#!/usr/bin/env bash\nq="$*"; [[ "$q" == *mec_ops* ]] && { echo "${O_HIST:-0}"; exit 0; }; [[ "$q" == *pg_stat_user_tables* ]] && { printf "a\\t1\\n"; exit 0; }; echo 1\n' > "$T/obin/psql"
  printf '#!/usr/bin/env bash\necho "CREATE TABLE public.a (x int);"; echo "COPY public.a (x) FROM stdin;"; echo 1; echo "\\\\."; [ "${O_DUMP_HIST:-0}" = 1 ] && { echo "COPY mec_ops.schema_history (file) FROM stdin;"; echo V1; echo "\\\\."; }; [ "${O_DUMP_BIG:-0}" = 1 ] && { echo "COPY public.big (x) FROM stdin;"; seq 1 500000; echo "\\\\."; }; exit 0\n' > "$T/obin/pg_dump"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$T/obin/pg_isready"
  printf '#!/usr/bin/env bash\necho "chmod $*" >> "$O_CHLOG"; exec /usr/bin/chmod "$@"\n' > "$T/obin/chmod"
  chmod +x "$T/obin/"*
  ob() { N=$((N+1)); OUT="$T/out$N"; env PATH="$T/obin:$PATH" O_CHLOG="$T/chlog" DB_HOST=h DB_PORT=5432 DB_NAME=d DB_USER=u BACKUP_DIR="$T/bk" "$@" > "$OUT" 2>&1; RC=$?; }
  touch -d '30 days ago' "$T/bk/backup-scheduled-20200101-000000.sql.gz"; touch -d '30 days ago' "$T/bk/backup-scheduled-20200101-000000.sql.gz.sha256"
  ob env BACKUP_KEEP_DAYS=14 bash "$K8S/ops/backup.sh" pre-deploy
  f=$(ls "$T/bk"/backup-pre-deploy-*.sql.gz 2>/dev/null | head -1)
  ok "O1 백업 PASS · gzip·sha256 파일 생성" "$([ "$RC" = 0 ] && [ -f "$f" ] && [ -f "$f.sha256" ] && gzip -t "$f" && echo 1 || echo 0)" "rc=$RC $(tail -1 "$OUT")"
  ok "O2 백업·sha256·counts 에 chmod 600" "$(b "grep -q 'chmod 600 .*backup-pre-deploy-.*sql.gz .*sha256 .*counts.tsv' '$T/chlog'")"
  ok "O3 보존 14일 — 30일 된 옛 백업 삭제 · 새 백업 유지" "$([ ! -f "$T/bk/backup-scheduled-20200101-000000.sql.gz" ] && [ -f "$f" ] && echo 1 || echo 0)"
  ok "O4 sha256 파일 = 상대 이름(PVC 다른 경로에서도 sha256sum -c)" "$(b "(cd '$T/bk' && sha256sum -c \"\$(basename '$f').sha256\")")"
  ob env O_HIST=1 O_DUMP_HIST=0 bash "$K8S/ops/backup.sh" x
  ok "O5 DB 에 이력 표가 있는데 덤프에 없으면 FAIL" "$([ "$RC" = 1 ] && grep -q 'mec_ops.schema_history 가 없다' "$OUT" && echo 1 || echo 0)" "rc=$RC"
  ob env O_HIST=1 O_DUMP_HIST=1 bash "$K8S/ops/backup.sh" y
  ok "O6 이력 표 포함 덤프 → PASS «이력 포함»" "$([ "$RC" = 0 ] && grep -q '이력 포함' "$OUT" && echo 1 || echo 0)" "rc=$RC"
  # O11 = 2026-11-04 첫 배포의 거짓 FAIL 회귀: 이력 표 COPY 뒤에 파이프 버퍼보다 훨씬 큰 표가 붙은 정상 덤프.
  #   검사가 grep -q(첫 일치에서 끝남)면 gzip -dc 가 SIGPIPE 를 받고 pipefail 이 FAIL 로 올린다. O6 의 짧은 덤프로는 못 잡는다(변이 M15).
  ob env O_HIST=1 O_DUMP_HIST=1 O_DUMP_BIG=1 bash "$K8S/ops/backup.sh" z
  ok "O11 이력 표 뒤에 큰 표(약 3MB)가 붙은 정상 덤프 → PASS «이력 포함»(첫 배포 거짓 FAIL 회귀)" "$([ "$RC" = 0 ] && grep -q '이력 포함' "$OUT" && echo 1 || echo 0)" "rc=$RC $(tail -1 "$OUT" | cut -c1-80)"
  ob bash "$K8S/ops/restore.sh" replace "$f"
  ok "O7 restore replace · RESTORE_CONFIRM 없음 → 종료 2" "$([ "$RC" = 2 ] && echo 1 || echo 0)" "rc=$RC"
  ob bash "$K8S/ops/restore.sh" drill /etc/passwd
  ok "O8 restore 경로가 백업 폴더 밖 → 종료 2" "$([ "$RC" = 2 ] && echo 1 || echo 0)" "rc=$RC"
  printf 'garbage' > "$T/bk/backup-bad-1.sql.gz"
  ob bash "$K8S/ops/restore.sh" drill "$T/bk/backup-bad-1.sql.gz"
  ok "O9 손상 백업 → DB 건드리기 전 FAIL" "$([ "$RC" = 1 ] && grep -q 'gzip 손상' "$OUT" && echo 1 || echo 0)" "rc=$RC"
  ob env PROBE_ENSURE_VECTOR=0 bash "$K8S/ops/probe.sh"
  ok "O10 탐지 출력 형식(k8s-deploy.sh 가 읽는 꼴)" "$(b "grep -qE '^PROBE public_tables=[0-9]+ history=[01] vector=[01] vector_available=[01]$' '$OUT'")"
fi

if want X; then echo "X create-secrets"
  cs() { N=$((N+1)); LOG="$T/log$N"; ST="$T/st$N"; OUT="$T/out$N"; : > "$LOG"; mkdir -p "$ST"
    env SHIM_LOG="$LOG" SHIM_STATE="$ST" SHIM_NO_SECRET="${CS_NOSEC:-}" KUBECTL="$HERE/shim/kubectl" SL_K8S_VALUES="$VAL" SL_K8S_LOCK="$LCK" bash "$K8S/create-secrets.sh" "$@" > "$OUT" 2>&1; RC=$?; }
  cp "$T/app.env" "$T/app-empty.env"; echo "APP_LLM_ROUTE=" >> "$T/app-empty.env"
  CS_NOSEC=sl-app cs --app-env "$T/app-empty.env" --selfhosted
  ok "X1 빈 값 줄(APP_LLM_ROUTE=) → 거절 종료 2 · Secret 안 만듦" "$([ "$RC" = 2 ] && [ "$(cnt CREATE_SECRET)" = 0 ] && grep -q 'APP_LLM_ROUTE=' "$OUT" && echo 1 || echo 0)" "rc=$RC"
  grep -v '^APP_ENC_KEY=' "$T/app.env" > "$T/app-miss.env"
  CS_NOSEC=sl-app cs --app-env "$T/app-miss.env" --selfhosted
  ok "X2 필수 키(APP_ENC_KEY) 없음 → 거절" "$([ "$RC" = 2 ] && grep -q 'APP_ENC_KEY' "$OUT" && echo 1 || echo 0)" "rc=$RC"
  cs --app-env "$T/app.env" --selfhosted
  ok "X3 이미 있으면 거절(종료 3 · --replace 없이)" "$([ "$RC" = 3 ] && echo 1 || echo 0)" "rc=$RC"
  cs --app-env "$T/app.env" --selfhosted --replace
  ok "X4 --selfhosted --replace → sl-app·sl-db 생성 · 출력에 비밀 값 없음" "$([ "$RC" = 0 ] && [ "$(cnt '^CREATE_SECRET')" = 2 ] && ! grep -qF -- "$(sed -n 's/^DB_PASSWORD=//p' "$T/app.env")" "$OUT" && echo 1 || echo 0)" "rc=$RC"
  cs --app-env "$T/app.env" --db-env "$T/app.env" --replace
  ok "X5 values DB_MODE=selfhosted 인데 --db-env → 거절" "$([ "$RC" = 2 ] && echo 1 || echo 0)" "rc=$RC"
fi

echo; echo "k8s-deploy-test: $P pass, $F fail"
[ "$F" = 0 ]
