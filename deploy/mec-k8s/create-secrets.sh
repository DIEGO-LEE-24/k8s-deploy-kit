#!/usr/bin/env bash
# Secret 만들기 — env 파일 → `kubectl create secret generic --from-env-file`. 비밀은 YAML·화면·저장소 어디에도 남기지 않는다.
#   sl-app = 앱 비밀 env(compose 의 deploy/.env 와 같은 파일 · 만들기: node deploy/mec/make-env.mjs <파일> <DOMAIN>)
#            → backend 가 envFrom 으로 통째로 받는다(compose env_file: .env 와 같은 뜻).
#   sl-db  = DB 접속(DB_HOST·DB_PORT·DB_NAME·DB_USER·DB_PASSWORD) — backend·마이그레이션·백업·복원 Job 이 쓴다.
#            --db-env 로 주거나(외부 관리형 DB · 센터가 준 값), 자체 DB 면 --selfhosted 로 앱 env 의 DB_PASSWORD 에서 만든다
#            (호스트 sl-db · 5432 · safeledger_db · safeledger_user — compose 와 같은 이름).
# 사용: bash deploy/mec-k8s/create-secrets.sh --app-env <파일> (--db-env <파일> | --selfhosted) [--replace]
#   이미 있으면 거절(--replace 일 때만 바꿈 · ⚠ 자체 DB 의 DB_PASSWORD 를 바꾸면 이미 초기화된 DB 와 어긋나 접속 실패).
# 종료: 0 · 1 kubectl 실패 · 2 사용법/파일 검사 실패 · 3 이미 있음
source "$(dirname "$0")/lib.sh"
APP=""; DBENV=""; SELF=0; REPLACE=0
while [ $# -gt 0 ]; do case "$1" in --app-env) APP="$2"; shift 2 ;; --db-env) DBENV="$2"; shift 2 ;; --selfhosted) SELF=1; shift ;; --replace) REPLACE=1; shift ;; *) echo "모르는 인자 $1"; exit 2 ;; esac; done
[ -n "$APP" ] && [ -f "$APP" ] || { echo "사용: create-secrets.sh --app-env <파일> (--db-env <파일> | --selfhosted) [--replace]"; exit 2; }
{ [ -n "$DBENV" ] && [ "$SELF" = "0" ]; } || { [ -z "$DBENV" ] && [ "$SELF" = "1" ]; } || { echo "--db-env 와 --selfhosted 중 하나만"; exit 2; }
load_values || exit 2
# 파일 검사 — 키 이름만 본다(값은 출력하지 않는다)
#   ① KEY=VALUE 줄만(주석·빈 줄 제외) ② 빈 값 줄 거절 — 빈 문자열도 «설정» 이라 yml 기본값을 지운다(A-1086: APP_LLM_ROUTE 가 비면 서버가 안 뜬다)
#   ③ 필수 키
check_env() { local f="$1"; shift; local bad=0 k
  while IFS= read -r line || [ -n "$line" ]; do line="${line%$'\r'}"
    [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
    if [[ "$line" =~ ^([A-Z][A-Z0-9_]*)=(.*)$ ]]; then [ -n "${BASH_REMATCH[2]}" ] || { echo "  빈 값 줄 ${BASH_REMATCH[1]}= — 지울 것(빈 값도 «설정» 이다)"; bad=1; }
    else echo "  KEY=VALUE 가 아닌 줄(${#line}자) — kubectl --from-env-file 이 거절하거나 다르게 읽는다"; bad=1; fi
  done < "$f"
  for k in "$@"; do grep -qE "^$k=." "$f" || { echo "  필수 키 없음 $k"; bad=1; }; done
  return $bad; }
check_env "$APP" APP_JWT_SECRET APP_ENC_KEY APP_SEED_SUPER_PASSWORD APP_SEED_ADMIN_PASSWORD APP_COMM_INVITE_PEPPER APP_PUBLIC_URL DB_PASSWORD || { echo "앱 env 검사 실패: $APP"; exit 2; }
[ "$V_ANCHOR_ENABLED" = "true" ] && { grep -qE '^ANCHOR_KEY=.' "$APP" || { echo "ANCHOR_ENABLED=true 인데 앱 env 에 ANCHOR_KEY 없음"; exit 2; }; }
grep -qE "^APP_PUBLIC_URL=https://$V_PUBLIC_HOST/?$" "$APP" || echo "  WARN 앱 env 의 APP_PUBLIC_URL 이 https://$V_PUBLIC_HOST 와 다르다(QR·링크 주소가 어긋남)"
TMP=""; cleanup() { [ -n "$TMP" ] && rm -rf "$TMP"; }; trap cleanup EXIT
if [ "$SELF" = "1" ]; then
  [ "$V_DB_MODE" = "selfhosted" ] || { echo "values DB_MODE=$V_DB_MODE 인데 --selfhosted"; exit 2; }
  TMP=$(mktemp -d); chmod 700 "$TMP"; DBENV="$TMP/db.env"; ( umask 077
    printf 'DB_HOST=sl-db\nDB_PORT=5432\nDB_NAME=safeledger_db\nDB_USER=safeledger_user\n' > "$DBENV"
    grep -E '^DB_PASSWORD=.' "$APP" | head -1 >> "$DBENV" )
else
  [ "$V_DB_MODE" = "external" ] || { echo "values DB_MODE=$V_DB_MODE 인데 --db-env(외부 DB)"; exit 2; }
fi
check_env "$DBENV" DB_HOST DB_PORT DB_NAME DB_USER DB_PASSWORD || { echo "DB env 검사 실패"; exit 2; }
mk() { local name="$1" file="$2"
  if K get secret "$name" -o name >/dev/null 2>&1; then
    [ "$REPLACE" = "1" ] || { echo "Secret $name 이미 있음 — 바꾸려면 --replace(자체 DB 비밀번호 변경 주의)"; exit 3; }
    K delete secret "$name" >/dev/null || { echo "FAIL $name 지우기"; exit 1; }
  fi
  K create secret generic "$name" --from-env-file="$file" >/dev/null || { echo "FAIL Secret $name 만들기"; exit 1; }
  K label secret "$name" app.kubernetes.io/part-of=safeledger --overwrite >/dev/null 2>&1 || true
  echo "PASS Secret $name · 키 $(grep -cE '^[A-Z][A-Z0-9_]*=' "$file")개(값 미표시)"; }
mk sl-app "$APP"
mk sl-db "$DBENV"
echo "이미지 받기 Secret($V_IMAGE_PULL_SECRET_NAME)은 사람이 만든다(레지스트리 로봇 계정)."
echo "  비밀번호를 명령줄 인자로 주지 않는다(--docker-password 는 프로세스 목록·셸 기록에 남는다). 로그인으로 만든 설정 파일을 그대로 쓴다:"
echo "    docker --config <빈 임시 폴더> login <레지스트리 호스트> --username <로봇 계정> --password-stdin < <비밀번호 파일>"
echo "    kubectl --context $CTX -n $NS create secret generic $V_IMAGE_PULL_SECRET_NAME --type=kubernetes.io/dockerconfigjson --from-file=.dockerconfigjson=<빈 임시 폴더>/config.json"
echo "    (끝나면 임시 폴더를 지운다)"
