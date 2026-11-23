#!/usr/bin/env bash
# deploy/mec-k8s 공용(운영자 PC 에서 돈다) — 값 읽기 · kubectl 래퍼 · Job 실행 · 출력. 비밀 값은 절대 echo 하지 않는다.
#   값 파일   SL_K8S_VALUES (기본 deploy/mec-k8s/values.env)
#   이미지 잠금 SL_K8S_LOCK   (기본 deploy/mec-k8s/images.lock — harbor-push.sh 가 만든다)
#   kubectl   KUBECTL       (기본 kubectl — 시험은 tests/shim/kubectl)
#   Job 대기  SL_K8S_POLL_SEC(기본 5) · SL_K8S_JOB_TIMEOUT(기본 3600초) · SL_K8S_ROLLOUT_TIMEOUT(기본 600s)
set -u
K8S_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$K8S_DIR/../.." && pwd)"
VALUES="${SL_K8S_VALUES:-$K8S_DIR/values.env}"
LOCK="${SL_K8S_LOCK:-$K8S_DIR/images.lock}"
KUBECTL="${KUBECTL:-kubectl}"
POLL="${SL_K8S_POLL_SEC:-5}"
JOB_TIMEOUT="${SL_K8S_JOB_TIMEOUT:-3600}"
ROLLOUT_TIMEOUT="${SL_K8S_ROLLOUT_TIMEOUT:-600s}"
say()  { printf '\n== %s\n' "$*"; }
pass() { printf '  PASS %s\n' "$*"; }
info() { printf '  INFO %s\n' "$*"; }
warn() { printf '  WARN %s\n' "$*"; }

# 값 전부를 셸 변수 V_<KEY> 로(eval·source 없이 printf -v). render.mjs 가 lock·형식·비밀 키 검사를 같이 한다.
load_values() {
  [ -f "$VALUES" ] || { echo "값 파일 없음: $VALUES (values.example.env 를 복사해 채울 것)"; return 2; }
  local lockarg=() out line
  [ -f "$LOCK" ] && lockarg=(--lock "$LOCK")
  out=$(node "$K8S_DIR/render.mjs" --values "$VALUES" "${lockarg[@]}" --dump 2>&1) || { echo "$out" | sed 's/^/  /'; echo "값 검사 실패(render.mjs)"; return 3; }
  while IFS= read -r line; do [[ "$line" =~ ^([A-Z][A-Z0-9_]*)=(.*)$ ]] || continue; printf -v "V_${BASH_REMATCH[1]}" '%s' "${BASH_REMATCH[2]}"; done <<< "$out"
  NS="$V_NAMESPACE"; CTX="$V_KUBE_CONTEXT"
}
# kubectl — 언제나 컨텍스트·네임스페이스를 못 박는다(현재 컨텍스트에 기대지 않는다)
K() { "$KUBECTL" --context "$CTX" -n "$NS" "$@"; }

# 렌더 — $1 = 출력 폴더, 나머지 = render.mjs 추가 인자
render_to() { local out="$1"; shift; local lockarg=(); [ -f "$LOCK" ] && lockarg=(--lock "$LOCK")
  node "$K8S_DIR/render.mjs" --values "$VALUES" "${lockarg[@]}" --out "$out" "$@"; }

# Job 하나 실행: run_job <템플릿> <Job 이름> <로그 파일> [render --set …]
#   apply → 끝날 때까지 폴링(성공/실패/시간초과) → 로그 저장 → 컨테이너 종료코드를 JOB_RC 에. 반환 0 = 성공.
JOB_RC=""
run_job() { local tpl="$1" name="$2" logf="$3"; shift 3
  local d; d="$(dirname "$logf")/render-$name"
  render_to "$d" --job "$tpl" --set "JOB_NAME=$name" "$@" > "$d.render.log" 2>&1 || { cat "$d.render.log" | sed 's/^/  /'; JOB_RC=90; return 1; }
  K apply -f "$d/" >> "$logf.kubectl" 2>&1 || { JOB_RC=91; echo "  kubectl apply 실패(Job $name)"; return 1; }
  local t=0 st=""
  while :; do
    st=$(K get job "$name" -o 'jsonpath={.status.succeeded}|{.status.failed}' 2>/dev/null) || st="?"
    case "$st" in 1\|*) break ;; *\|[1-9]*) break ;; esac
    t=$((t + POLL)); if [ "$t" -ge "$JOB_TIMEOUT" ]; then echo "  Job $name 시간 초과(${JOB_TIMEOUT}초)"; break; fi
    sleep "$POLL"
  done
  K logs "job/$name" > "$logf" 2>&1 || true
  JOB_RC=$(K get pods -l "job-name=$name" -o 'jsonpath={.items[0].status.containerStatuses[0].state.terminated.exitCode}' 2>/dev/null)
  case "$st" in 1\|*) JOB_RC="${JOB_RC:-0}"; return 0 ;; esac
  [[ "$JOB_RC" =~ ^[0-9]+$ ]] && [ "$JOB_RC" != "0" ] || JOB_RC=1
  return 1
}

# 동시 배포 잠금 — ConfigMap 만들기(있으면 실패)로. 만든 사람만 지운다.
LOCK_HELD=0
deploy_lock() { local what="$1"
  if K create configmap sl-deploy-lock --from-literal=holder="${USER:-unknown}@$(hostname 2>/dev/null || echo host)" --from-literal=at="$(date -u +%FT%TZ)" --from-literal=what="$what" >/dev/null 2>&1; then
    LOCK_HELD=1; trap 'deploy_unlock' EXIT; return 0; fi
  echo "  다른 배포·되돌리기가 진행 중(ConfigMap sl-deploy-lock 있음):"; K get configmap sl-deploy-lock -o 'jsonpath={.data}' 2>/dev/null | sed 's/^/    /'; echo
  echo "  진행 중인 것이 없음을 확인했으면: kubectl --context $CTX -n $NS delete configmap sl-deploy-lock"
  return 1; }
deploy_unlock() { [ "$LOCK_HELD" = "1" ] && K delete configmap sl-deploy-lock >/dev/null 2>&1; LOCK_HELD=0; }

# env 파일에 키가 있는가(값은 읽지 않는다 — 키 이름만)
env_has_key() { grep -qE "^$2=." "$1"; }
