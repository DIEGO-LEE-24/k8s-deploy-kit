#!/usr/bin/env node
// 극성 시험용 변이 — **임시 복사본에만** 적용한다(추적 파일을 고쳤다 되돌리지 않는다).
//   각 변이 = 「틀린 순서·빠진 관문」 하나. 적용 자리는 고칠 곳마다 정확히 1곳이어야 한다(0·2곳 이상이면 변이 무효 = 종료 9).
//   사용: node polarity-mutations.mjs <복사본 deploy/mec-k8s 폴더> <변이 id>   ·   --list = id·기대 실패 묶음 출력
import fs from 'node:fs';
import path from 'node:path';

export const MUTATIONS = [
  { id: 'M1-web-up-early', groups: 'A', why: '새 DB 인데 web 을 처음부터 replicas>0 으로 apply',
    file: 'k8s-deploy.sh', from: 'K apply -f "$OUT_FRESH/40-web.yaml"', to: 'K apply -f "$OUT/40-web.yaml"' },
  { id: 'M2-ingress-early', groups: 'A', why: '새 DB 에서 Ingress 를 마이그레이션 전에 apply',
    file: 'k8s-deploy.sh', from: '  say "5) 마이그레이션(새 DB · backend 가 만든 표 위에 전부)"',
    to: '  K apply -f "$(ls "$OUT"/90-ingress-*.yaml | head -1)" > /dev/null\n  say "5) 마이그레이션(새 DB · backend 가 만든 표 위에 전부)"' },
  { id: 'M3-backend-before-migrate', groups: 'B', why: '기존 DB 에서 새 backend 를 마이그레이션 전에 apply',
    file: 'k8s-deploy.sh',
    from: '  migrate existing\n  say "5) 설정·backend(새 판)"; since=$(date -u +%Y-%m-%dT%H:%M:%SZ); apply_app',
    to: '  say "5) 설정·backend(새 판)"; since=$(date -u +%Y-%m-%dT%H:%M:%SZ); apply_app\n  migrate existing' },
  { id: 'M4-ignore-migrate-rc', groups: 'B,C', why: '마이그레이션 실패를 무시',
    file: 'k8s-deploy.sh', from: '[ "$ok" = "0" ] && [ "$JOB_RC" = "0" ] && {', to: 'true && {' },
  { id: 'M5-no-parity-gate', groups: 'H', why: '[schema-parity] ⚠/⛔/못 잼 을 판정하지 않음',
    file: 'k8s-deploy.sh', from: "grep -qE '⚠|⛔|못 잼' && stop 7", to: "grep -qE 'NEVER-MATCHES' && stop 7" },
  // 백업 관문은 두 겹이다(Job 실패 · 백업 파일 이름을 못 읽음). 한 겹만 지우면 다른 겹이 멈추므로 둘 다 지운다.
  { id: 'M15-backup-hist-grep-q', groups: 'O', why: '백업 이력 검사를 첫 배포(2026-11-04) 방식 gzip -dc | grep -q 로 되돌림 — 큰 정상 덤프를 거짓 FAIL',
    file: 'ops/backup.sh', from: 'nh=$(gzip -dc "$f" | grep -c \'^COPY mec_ops\\.schema_history \' || true); [ "${nh:-0}" -gt 0 ] ||',
    to: 'gzip -dc "$f" | grep -q \'^COPY mec_ops\\.schema_history \' ||' },
  { id: 'M6-skip-backup', groups: 'B', why: '기존 DB 백업 실패를 무시(두 관문 모두)',
    file: 'k8s-deploy.sh', from: '|| { tail -3 "$RUN/backup.log"; stop 1 "백업 실패 — 백업 없이 진행하지 않는다"; }', to: '|| true',
    more: [{ from: '[ -n "$BK" ] || stop 1 "백업 파일 이름을 못 읽었다"', to: 'true' }] },
  { id: 'M7-render-allows-unknown', groups: 'D', why: '렌더가 UNKNOWN 을 통과',
    file: 'render.mjs', from: 'if (unknownUsed.size && !allowUnknown)', to: 'if (false)' },
  { id: 'M8-render-allows-unresolved', groups: 'D', why: '렌더가 미해결 자리표시자를 통과',
    file: 'render.mjs', from: "for (const k of unresolved) problems.push(`${f}: 채울 값 없는 자리표시자 ${k}`);\n    if (unresolved.size) continue;", to: '' },
  { id: 'M9-check-allows-tags', groups: 'F', why: '정적 검사가 다이제스트 아닌 이미지를 통과',
    file: 'check-manifests.mjs', from: "if (!/@sha256:[0-9a-f]{64}$/.test(c.image || ''))", to: 'if (false)' },
  { id: 'M10-render-allows-secret-keys', groups: 'E', why: '렌더가 비밀 키를 받아들임',
    file: 'render.mjs', from: "problems.push(`비밀처럼 생긴 키 ${k} 가 ${src[0]} 에 있다 — 비밀은 create-secrets.sh 의 env 파일로만`);", to: '' },
  { id: 'M11-no-fresh-ingress-guard', groups: 'A', why: '새 DB 인데 Ingress 가 이미 있어도 진행',
    file: 'k8s-deploy.sh', from: '[ "$MODE" = "fresh" ] && [ "$ING_NOW" = "1" ] && stop 9', to: 'false && stop 9' },
  { id: 'M12-rollback-no-confirm', groups: 'R', why: '되돌리기가 DB 복원 확인을 안 봄',
    file: 'rollback.sh', from: '[ "${SL_CONFIRM_DB_RESTORE:-}" = "yes" ] || {', to: 'true || {' },
  { id: 'M13-lock-ignored', groups: 'C', why: '동시 배포 잠금 실패를 무시',
    file: 'k8s-deploy.sh', from: 'deploy_lock "deploy $RUN_ID ${V_DEPLOY_SHA:0:8}" || stop 4 "동시 배포 거절"', to: 'deploy_lock "deploy $RUN_ID ${V_DEPLOY_SHA:0:8}" || true' },
  { id: 'M14-harbor-skips-demo-marks', groups: 'P', why: 'harbor-push 가 데모 흔적을 안 봄',
    file: 'harbor-push.sh', from: '[ "$hits" = "0" ] || fail 6', to: 'true || fail 6' },
];

const a = process.argv.slice(2);
if (a[0] === '--list') { for (const m of MUTATIONS) console.log(`${m.id}\t${m.groups}\t${m.why}`); process.exit(0); }
const [dir, id] = a; const m = MUTATIONS.find((x) => x.id === id);
if (!dir || !m) { console.error('사용: polarity-mutations.mjs <복사본 폴더> <id> | --list'); process.exit(2); }
const f = path.join(dir, m.file); let s = fs.readFileSync(f, 'utf8');
for (const e of [{ from: m.from, to: m.to }, ...(m.more || [])]) {
  const n = s.split(e.from).length - 1;
  if (n !== 1) { console.error(`변이 무효 ${id}: 자리 ${n}곳(1곳이어야 함)`); process.exit(9); }
  s = s.split(e.from).join(e.to);
}
fs.writeFileSync(f, s);
console.log(`변이 ${id} 적용(${m.file})`);
