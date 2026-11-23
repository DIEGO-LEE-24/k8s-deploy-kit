#!/usr/bin/env node
// 배포 후 스모크 — 화면 번들·HTTPS·버전·헬스·운영사 로그인·회사 목록·데모 흔적 0. 비밀 값은 출력하지 않는다.
// 사용: node deploy/mec/smoke.mjs --url https://host[:port] --env deploy/.env [--sha <40자> | --any-sha] [--tls internal|auto] [--http http://host:port]
import fs from 'node:fs';
const a = process.argv.slice(2); const arg = (k) => { const i = a.indexOf(k); return i >= 0 ? a[i + 1] : undefined; };
const URL0 = (arg('--url') || '').replace(/\/+$/, ''); const SHA = arg('--sha'); const ENV = arg('--env'); const TLS = arg('--tls') || 'auto'; const HTTP = arg('--http');
if (!/^https?:\/\//.test(URL0) || !ENV || (!SHA && !a.includes('--any-sha'))) { console.error('사용: smoke.mjs --url URL --env .env (--sha SHA | --any-sha) [--tls internal] [--http URL]'); process.exit(2); }
// 내부 인증서(검증·사설 MEC)일 때만 인증서 검사를 끈다 — 공개(auto)에서는 켠 채로(실제 인증서가 유효해야 PASS)
if (TLS === 'internal') process.env.NODE_TLS_REJECT_UNAUTHORIZED = '0';
const env = Object.fromEntries(fs.readFileSync(ENV, 'utf8').split('\n').filter((l) => /^[A-Z_]+=/.test(l)).map((l) => [l.slice(0, l.indexOf('=')), l.slice(l.indexOf('=') + 1)]));
let fails = 0; const ok = (c, m, d = '') => { console.log(`  ${c ? 'PASS' : 'FAIL'} ${m}${d ? ' — ' + d : ''}`); if (!c) fails++; };
const get = async (p, o = {}) => { const r = await fetch(URL0 + p, { redirect: 'manual', ...o }); return r; };
try {
  const h = await get('/');
  ok(h.status === 200, '화면 / 200', String(h.status));
  if (URL0.startsWith('https://')) {
    ok(/max-age=\d+/.test(h.headers.get('strict-transport-security') || ''), 'HSTS 헤더');
    ok(h.headers.get('x-frame-options') === 'DENY', 'X-Frame-Options DENY');
    ok(h.headers.get('x-content-type-options') === 'nosniff', 'X-Content-Type-Options nosniff');
  } else ok(false, 'HTTPS 주소 아님', URL0);
  if (HTTP) { const r = await fetch(HTTP + '/', { redirect: 'manual' }); ok([301, 302, 307, 308].includes(r.status) && /^https:/.test(r.headers.get('location') || ''), 'HTTP → HTTPS 리다이렉트', `${r.status} ${r.headers.get('location') || ''}`); }
  const html = await h.text();
  const js = [...html.matchAll(/<script[^>]+src="([^"]+\.js)"/g)].map((m) => m[1]);
  let bundle = ''; for (const s of js) bundle += await (await get(s.startsWith('/') ? s : '/' + s)).text();
  ok(js.length > 0 && bundle.length > 1000, '화면 번들 받음', `${js.length}개 · ${bundle.length}B`);
  const demoMarks = ['데모 계정 선택', 'demo-super', 'demo-user', 'VITE_DEMO_SUPER_PW'];
  const found = demoMarks.filter((m) => bundle.includes(m));
  ok(found.length === 0, '운영 번들에 데모 입장·데모 비밀번호 흔적 없음', found.join(',') || '0');
  const seedVals = ['APP_SEED_SUPER_PASSWORD', 'APP_SEED_ADMIN_PASSWORD', 'APP_JWT_SECRET', 'DB_PASSWORD'].map((k) => env[k]).filter(Boolean);
  ok(!seedVals.some((v) => bundle.includes(v) || html.includes(v)), '번들·HTML 에 비밀 값 없음');
  const b = await (await get('/api/build')).json();
  if (SHA) ok(b.rev === SHA.slice(0, 8) && b.dirty === false, '/api/build rev = 배포 SHA · dirty false', `${b.rev} dirty=${b.dirty}`);
  else console.log(`  INFO /api/build rev ${b.rev}`);
  const hl = await get('/api/actuator/health'); const hj = await hl.json().catch(() => ({}));
  ok(hl.status === 200 && hj.status === 'UP', 'actuator health UP', `${hl.status} ${hj.status}`);
  const lg = await get('/api/auth/login', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ email: 'super@example.com', pw: env.APP_SEED_SUPER_PASSWORD }) });
  const lj = await lg.json().catch(() => ({}));
  ok(lg.status === 200 && !!lj.token, '운영사 계정 로그인(시드 비밀번호 = .env)', String(lg.status));
  const bad = await get('/api/auth/login', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ email: 'super@example.com', pw: 'demo-super' }) });
  ok(bad.status !== 200, '로컬 데모 공개 비밀번호로는 로그인 안 됨', String(bad.status));
  if (lj.token) { const c = await get('/api/companies', { headers: { Authorization: 'Bearer ' + lj.token } }); const cj = await c.json().catch(() => null); ok(c.status === 200 && Array.isArray(cj), '회사 목록(운영사) 200', `${c.status} · ${Array.isArray(cj) ? cj.length : '?'}개`); }
  const noAuth = await get('/api/companies'); ok([401, 403].includes(noAuth.status), '인증 없는 회사 목록 거절', String(noAuth.status));
} catch (e) { ok(false, '스모크 실행 오류', e.message); }
console.log(fails === 0 ? '스모크 PASS' : `스모크 FAIL ${fails}`); process.exit(fails ? 1 : 0);
