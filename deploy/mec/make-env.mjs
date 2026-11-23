#!/usr/bin/env node
// deploy/.env 를 만든다 — 비밀은 이 자리에서 무작위로 생성하고 **화면에 출력하지 않는다**(키 이름·길이만).
// 사용: node deploy/mec/make-env.mjs <출력 .env 경로> <DOMAIN> [--public-url https://...] [--force]
//   MEC 값(도메인·공개 주소)은 인자로만 받는다 — 이 파일에 서버 값을 적지 않는다.
//   이미 있으면 덮어쓰지 않는다(--force 일 때만 · 덮어쓰면 기존 DB 비밀번호와 어긋나 기동이 실패하므로 주의).
// 빈 값 줄은 쓰지 않는다: compose 는 빈 문자열을 «설정됨» 으로 넘겨 yml 기본값을 지운다(docker-compose.yml A-1086 주석).
import fs from 'node:fs';
import crypto from 'node:crypto';
const [out, domain, ...rest] = process.argv.slice(2);
if (!out || !domain) { console.error('사용: make-env.mjs <출력 .env> <DOMAIN> [--public-url URL] [--force]'); process.exit(2); }
if (!/^[a-z0-9.-]+$/i.test(domain)) { console.error('DOMAIN 형식 오류'); process.exit(2); }
const force = rest.includes('--force');
const pi = rest.indexOf('--public-url'); const publicUrl = pi >= 0 ? rest[pi + 1] : `https://${domain}`;
if (!/^https:\/\/[a-z0-9.-]+(:\d+)?$/i.test(publicUrl)) { console.error('공개 주소는 https://호스트[:포트]'); process.exit(2); }
if (fs.existsSync(out) && !force) { console.error(`이미 있음(덮어쓰지 않음): ${out}`); process.exit(3); }
const rnd = (n) => crypto.randomBytes(n).toString('base64url');
const kv = {
  DOMAIN: domain,
  APP_PUBLIC_URL: publicUrl,
  DB_PASSWORD: rnd(24),
  APP_JWT_SECRET: rnd(48),
  ANCHOR_KEY: rnd(24),
  APP_ENC_KEY: crypto.randomBytes(32).toString('base64'),   // SensitiveConverter — Base64 32바이트
  APP_COMM_INVITE_PEPPER: rnd(32),
  APP_SEED_SUPER_PASSWORD: rnd(18),
  APP_SEED_ADMIN_PASSWORD: rnd(18),
  APP_SEED_COMPANY_PASSWORD_PREFIX: rnd(12),
  APP_SEED_FOREMAN_PASSWORD: rnd(18),
  APP_SEED_WORKER_PASSWORD: rnd(18),
};
const body = ['# 생성: deploy/mec/make-env.mjs · ' + new Date().toISOString() + ' · 이 파일은 git 에 넣지 않는다(deploy/.gitignore)',
  '# 기본 OFF 정책 깃발(회신 재사용·웹푸시·익명 링크·참여자 PC 경로)은 적지 않는다 = 꺼짐 그대로',
  ...Object.entries(kv).map(([k, v]) => `${k}=${v}`), ''].join('\n');
fs.writeFileSync(out, body, { mode: 0o600 });
console.log(`작성: ${out}`);
for (const [k, v] of Object.entries(kv)) console.log(`  ${k}: ${['DOMAIN', 'APP_PUBLIC_URL'].includes(k) ? v : `(비밀 · ${v.length}자)`}`);
