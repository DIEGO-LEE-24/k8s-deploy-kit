#!/usr/bin/env node
/* SafeLedger 마이그레이션 실행기(F-12 · 2026-11-02 사용자 승인) — backend/db-migration/V*.sql 을 **이력과 함께** 정확히 한 번 적용한다.
 *   제품 코드·SQL 파일은 바꾸지 않는다. 이력 = DB 안 mec_ops.schema_history(배포 도구 소유 · public 밖 스키마) → 백업·복원·rollback --with-db 와 함께 움직인다.
 *
 * 사용: node deploy/mec/migrate.mjs --repo <저장소> --psql "<psql 접속 명령>" --mode fresh|existing --deploy-sha <40자>
 *          [--allow <허용 오류 목록>] [--fingerprint-dir <폴더>] [--write-fingerprint <파일>] [--plan] [--hold-lock-ms N(시험용)]
 *   fresh    = 배포 전 public 표가 0개였던 새 DB(백엔드가 막 표를 만들었다) → 이력 표를 만들고 79 개 전부 적용(허용 오류 = «이 DB 엔 해당 없음» 으로 기록)
 *   existing = 데이터가 있던 DB → ① 이력 있음: 파일 sha256 전부 대조 · 남은 파일만 적용 ② 이력 없음: 스키마 지문이 같은 DEPLOY_SHA 의 기준 지문과
 *              **같을 때만** 기준 이력(baseline) 생성 — 다르면 멈춤(적용 여부 불명확한 파일을 실행하거나 적용 완료로 표시하지 않는다)
 * 안전 규칙
 *   · 한 실행 = 세션 잠금 pg_try_advisory_lock(전용 키) — 다른 배포가 잡고 있으면 즉시 종료 4(기다리지 않는다)
 *   · 파일 하나 = 한 트랜잭션: [파일 잠금 → «이미 기록됨» 이면 예외 → 파일 본문 → 이력 INSERT] COMMIT. 실패하면 파일·이력 모두 되돌려진다.
 *     파일 안의 단독 줄 BEGIN;/COMMIT;(V12·V13·V15·V16·V27·V28·V30·V31·V32) 는 실행 본문에서만 주석으로 바꾼다(파일 전체가 이미 한 트랜잭션 · sha 는 원본 기준).
 *     그 밖의 트랜잭션 밖 문장(ROLLBACK·END 단독 줄 · CONCURRENTLY · VACUUM · CREATE DATABASE · ALTER SYSTEM · ALTER TYPE … ADD VALUE · REINDEX)이 있으면 실행 전에 멈춘다.
 *   · 이력에 있는 파일의 sha256 이 바뀌었거나 파일이 없어졌거나 · 적용된 것보다 앞 번호의 미적용 파일이 있으면 멈춘다(종료 5).
 *   · 적용 전후 스냅숏: 표가 사라지거나 · 행 수가 줄거나 · 제약·인덱스가 사라지면 FAIL. 남은 파일이 0 이면 표·제약·인덱스·행 수가 전부 같아야 한다.
 * 종료: 0 PASS · 1 FAIL(적용 오류·검증 실패) · 2 사용법 · 4 다른 배포가 잠금 보유 · 5 이력/파일 불일치 · 6 기준 지문 불일치(baseline 거절)
 * 출력에 비밀 없음(psql 접속 명령은 출력하지 않는다). */
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { spawn, spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const LOCK_KEY = 'safeledger-mec-migrate';
const sha = (b) => crypto.createHash('sha256').update(b).digest('hex');
const q = (s) => `'${String(s).replace(/'/g, "''")}'`;
export const vnum = (f) => Number((/^V(\d+)__/.exec(f) || [])[1] ?? NaN);

/** 실행 본문 만들기 — 단독 줄 BEGIN;/COMMIT; 만 주석으로(달러 인용 밖) · 트랜잭션 밖 문장이면 {error}. */
export function prepareSql(text, name) {
  const lines = text.split(/\r?\n/); let dollar = null; const out = []; const bad = [];
  for (const raw of lines) {
    const code = raw.replace(/--.*$/, '');
    if (!dollar) {
      if (/^\s*(BEGIN|COMMIT|START\s+TRANSACTION)\s*;\s*$/i.test(code)) { out.push(`-- [mec migrate] 파일 자체 트랜잭션 줄 제거(바깥 한 트랜잭션): ${raw.trim()}`); continue; }
      if (/^\s*(ROLLBACK|END|ABORT|SAVEPOINT|RELEASE)\b[^;]*;\s*$/i.test(code)) bad.push(raw.trim());
      if (/\bCONCURRENTLY\b|\bVACUUM\b|\bCREATE\s+DATABASE\b|\bALTER\s+SYSTEM\b|\bADD\s+VALUE\b|\bREINDEX\b/i.test(code)) bad.push(raw.trim());
    }
    for (const m of code.matchAll(/\$[A-Za-z_]*\$/g)) dollar = dollar === null ? m[0] : (dollar === m[0] ? null : dollar);
    out.push(raw);
  }
  if (dollar) bad.push(`닫히지 않은 달러 인용 ${dollar}`);
  return bad.length ? { error: `${name}: 한 트랜잭션으로 묶을 수 없는 문장 — ${bad.slice(0, 3).join(' | ')}` } : { sql: out.join('\n') };
}

const HISTORY_DDL = `CREATE SCHEMA IF NOT EXISTS mec_ops;
CREATE TABLE IF NOT EXISTS mec_ops.schema_history(
  file text PRIMARY KEY, version int NOT NULL, sha256 char(64) NOT NULL,
  mode text NOT NULL CHECK (mode IN ('applied','not_applicable','baseline')),
  deploy_sha text NOT NULL, note text, applied_at timestamptz NOT NULL DEFAULT now());`;

/** 스키마 지문(public · 이력 스키마 제외): 칸(타입·길이·널) · 제약(이름·종류·값 집합 정규화) · 인덱스(이름·정의). */
export const FINGERPRINT_SQL = `
select 'C '||table_name||'.'||column_name||' '||data_type||coalesce('('||character_maximum_length||')','')||' '||is_nullable
  from information_schema.columns where table_schema='public'
union all
select 'K '||rel.relname||'.'||c.conname||' '||c.contype::text||' '||
       regexp_replace(regexp_replace(pg_get_constraintdef(c.oid), '::(text|character varying)(\\[\\])?', '', 'g'), '[()\\[\\] ]|ARRAY', '', 'g')
  from pg_constraint c join pg_class rel on rel.oid=c.conrelid join pg_namespace n on n.oid=rel.relnamespace where n.nspname='public'
union all
select 'I '||tablename||'.'||indexname||' '||regexp_replace(indexdef, '\\s+', ' ', 'g') from pg_indexes where schemaname='public'
order by 1;`;
/** 제약 정의의 값 집합은 순서와 무관하게(정규화된 정의를 다시 정렬하지는 않는다 — 같은 파일 순서면 같다). */

function run(psql, sql, { tuples = true } = {}) {
  const r = spawnSync('bash', ['-c', `${psql} -X -q ${tuples ? '-tA' : ''} -v ON_ERROR_STOP=1`], { input: sql, encoding: 'utf8', maxBuffer: 1 << 28 });
  return { rc: r.status, out: (r.stdout || '').trim(), err: (r.stderr || '').trim() };
}
const errLine = (r) => (r.err.split('\n').find((l) => /ERROR/.test(l)) || r.err.split('\n')[0] || `rc ${r.rc}`).slice(0, 300);

function snapshot(psql) {
  const tables = run(psql, `select table_name from information_schema.tables where table_schema='public' and table_type='BASE TABLE' order by 1;`);
  if (tables.rc !== 0) throw new Error(`스냅숏 실패: ${errLine(tables)}`);
  const names = tables.out ? tables.out.split('\n') : [];
  const counts = {};
  if (names.length) {
    const r = run(psql, names.map((t) => `select ${q(t)}, count(*) from public."${t.replace(/"/g, '""')}";`).join('\n'));
    if (r.rc !== 0) throw new Error(`행 수 실패: ${errLine(r)}`);
    for (const l of r.out.split('\n').filter(Boolean)) { const [t, n] = l.split('|'); counts[t] = Number(n); }
  }
  const fp = run(psql, FINGERPRINT_SQL);
  if (fp.rc !== 0) throw new Error(`지문 실패: ${errLine(fp)}`);
  const lines = fp.out ? fp.out.split('\n') : [];
  return { counts, cons: lines.filter((l) => l.startsWith('K ')), idx: lines.filter((l) => l.startsWith('I ')), cols: lines.filter((l) => l.startsWith('C ')), fp: lines.join('\n') };
}
export function compareSnap(a, b, strict) {
  const p = [];
  for (const t of Object.keys(a.counts)) { if (!(t in b.counts)) p.push(`표 사라짐 ${t}`); else if (b.counts[t] < a.counts[t]) p.push(`행 수 줄어듦 ${t} ${a.counts[t]}→${b.counts[t]}`); else if (strict && b.counts[t] !== a.counts[t]) p.push(`행 수 바뀜 ${t} ${a.counts[t]}→${b.counts[t]}`); }
  const gone = (x, y, what) => { const s = new Set(y.map((l) => l.split(' ')[1])); for (const l of x) if (!s.has(l.split(' ')[1])) p.push(`${what} 사라짐 ${l.split(' ')[1]}`); };
  gone(a.cons, b.cons, '제약'); gone(a.idx, b.idx, '인덱스');
  if (strict) { if (a.fp !== b.fp) p.push(`스키마 지문 다름(남은 파일 0 인데 바뀜)`); if (Object.keys(b.counts).length !== Object.keys(a.counts).length) p.push('표 수 바뀜'); }
  return p;
}

/** 세션 잠금 보유자 — 실행 내내 열어 둔다. 잡으면 true · 남이 잡고 있으면 false. */
function holdLock(psql) {
  return new Promise((resolve) => {
    const ch = spawn('bash', ['-c', `${psql} -X -q -tA`], { stdio: ['pipe', 'pipe', 'pipe'] });
    let buf = ''; let done = false;
    const finish = (v) => { if (!done) { done = true; resolve(v); } };
    ch.stdout.on('data', (d) => { buf += d; const m = /^(t|f)$/m.exec(buf); if (m) finish({ ok: m[1] === 't', ch }); });
    ch.on('exit', () => finish({ ok: false, ch: null, why: 'psql 종료' }));
    ch.stdin.write(`select pg_try_advisory_lock(hashtext(${q(LOCK_KEY)}));\n`);
    setTimeout(() => finish({ ok: false, ch, why: '잠금 응답 없음(30초)' }), 30000);
  });
}
const releaseLock = (ch) => { if (ch) { try { ch.stdin.write(`select pg_advisory_unlock(hashtext(${q(LOCK_KEY)}));\n\\q\n`); ch.stdin.end(); } catch { /* 이미 닫힘 */ } } };

export async function main(argv) {
  const arg = (k) => { const i = argv.indexOf(k); return i >= 0 ? argv[i + 1] : undefined; };
  const REPO = arg('--repo'), PSQL = arg('--psql'), MODE = arg('--mode'), DSHA = arg('--deploy-sha');
  const ALLOW = arg('--allow') || path.join(path.dirname(fileURLToPath(import.meta.url)), 'migration-expected-errors.txt');
  const FPDIR = arg('--fingerprint-dir') || path.join(path.dirname(fileURLToPath(import.meta.url)), 'schema-fingerprint');
  const PLAN = argv.includes('--plan'); const HOLD = Number(arg('--hold-lock-ms') || 0);
  if (argv.includes('--write-fingerprint')) {   // 기준 지문 만들기(새 DB 에 막 배포한 직후에만 쓸 것)
    const out = arg('--write-fingerprint'); const s = snapshot(PSQL); fs.mkdirSync(path.dirname(out), { recursive: true }); fs.writeFileSync(out, s.fp + '\n');
    console.log(`지문 기록 ${out} · 줄 ${s.fp.split('\n').length} · sha256 ${sha(s.fp + '\n').slice(0, 16)}`); return 0;
  }
  if (!REPO || !PSQL || !['fresh', 'existing'].includes(MODE) || !/^[0-9a-f]{40}$/.test(DSHA || '')) { console.error('사용: migrate.mjs --repo R --psql "<cmd>" --mode fresh|existing --deploy-sha <40자>'); return 2; }
  const dir = path.join(REPO, 'backend', 'db-migration');
  const files = fs.readdirSync(dir).filter((f) => /^V\d+__.+\.sql$/.test(f)).sort((a, b) => vnum(a) - vnum(b));
  if (new Set(files.map(vnum)).size !== files.length) { console.log('FAIL 같은 번호의 마이그레이션 파일이 둘 이상'); return 1; }
  const meta = files.map((f) => { const b = fs.readFileSync(path.join(dir, f)); return { f, v: vnum(f), sha: sha(b), text: b.toString('utf8') }; });
  for (const m of meta) { const p = prepareSql(m.text, m.f); if (p.error) { console.log(`FAIL ${p.error} — 실행 전 멈춤`); return 1; } m.sql = p.sql; }
  const allow = fs.existsSync(ALLOW) ? fs.readFileSync(ALLOW, 'utf8').split(/\r?\n/).filter((l) => l && !l.startsWith('#')).map((l) => { const i = l.indexOf('|'); return [l.slice(0, i), l.slice(i + 1)]; }) : [];

  const lock = await holdLock(PSQL);
  if (!lock.ok) { console.log(`LOCKED 다른 배포가 마이그레이션 잠금을 쥐고 있다(${lock.why || 'pg_try_advisory_lock = f'}) — 아무것도 하지 않고 멈춤`); releaseLock(lock.ch); return 4; }
  try {
    if (HOLD) await new Promise((r) => setTimeout(r, HOLD));
    const hasHist = run(PSQL, `select count(*) from information_schema.tables where table_schema='mec_ops' and table_name='schema_history';`);
    if (hasHist.rc !== 0) { console.log(`FAIL DB 조회: ${errLine(hasHist)}`); return 1; }
    let hist = new Map();
    if (hasHist.out === '1') {
      const h = run(PSQL, `select file, sha256, mode from mec_ops.schema_history order by version;`);
      for (const l of h.out.split('\n').filter(Boolean)) { const [f, s, m] = l.split('|'); hist.set(f, { sha: s.trim(), mode: m }); }
    }
    if (MODE === 'fresh' && hasHist.out === '1') { console.log('FAIL --mode fresh 인데 이력 표가 이미 있다(새 DB 가 아니다) — 멈춤'); return 5; }
    if (MODE === 'existing' && hasHist.out !== '1') {
      // 기준 이력(baseline): 같은 DEPLOY_SHA 의 기준 지문과 같을 때만
      const ref = path.join(FPDIR, `${DSHA.slice(0, 8)}.txt`);
      if (!fs.existsSync(ref)) { console.log(`BASELINE_REFUSED 이력 없는 기존 DB 인데 기준 지문 ${path.basename(ref)} 이 없다 — 적용 여부를 판단할 근거가 없어 멈춤`); return 6; }
      const want = fs.readFileSync(ref, 'utf8').trim(); const got = snapshot(PSQL).fp.trim();
      if (want !== got) {
        const W = new Set(want.split('\n')), G = new Set(got.split('\n'));
        const miss = [...W].filter((l) => !G.has(l)), extra = [...G].filter((l) => !W.has(l));
        console.log(`BASELINE_REFUSED 스키마 지문이 기준(${path.basename(ref)})과 다르다 — 기준에만 ${miss.length}줄 · DB 에만 ${extra.length}줄 · 이력을 만들지 않고 멈춤`);
        for (const l of miss.slice(0, 10)) console.log(`  기준에만: ${l}`);
        for (const l of extra.slice(0, 10)) console.log(`  DB 에만:  ${l}`);
        return 6;
      }
      if (PLAN) { console.log(`PLAN baseline — 지문 일치 · ${meta.length} 개를 baseline 으로 기록할 예정`); return 0; }
      const ins = meta.map((m) => `INSERT INTO mec_ops.schema_history(file,version,sha256,mode,deploy_sha,note) VALUES (${q(m.f)},${m.v},${q(m.sha)},'baseline',${q(DSHA)},${q('기준 지문 일치로 기록(실행 안 함)')});`).join('\n');
      const r = run(PSQL, `BEGIN;\n${HISTORY_DDL}\n${ins}\nCOMMIT;`);
      if (r.rc !== 0) { console.log(`FAIL baseline 기록: ${errLine(r)}`); return 1; }
      console.log(`BASELINE 기준 지문 일치 · ${meta.length} 개 baseline 기록(한 트랜잭션) · 실행한 파일 0`);
      hist = new Map(meta.map((m) => [m.f, { sha: m.sha, mode: 'baseline' }]));
    }
    // 이력 ↔ 파일 대조
    const bad = [];
    for (const [f, h] of hist) { const m = meta.find((x) => x.f === f); if (!m) bad.push(`이력에 있는 ${f} 가 저장소에 없다`); else if (m.sha !== h.sha) bad.push(`${f} sha256 바뀜(이력 ${h.sha.slice(0, 12)} ≠ 파일 ${m.sha.slice(0, 12)})`); }
    const pending = meta.filter((m) => !hist.has(m.f));
    const maxDone = Math.max(-1, ...[...hist.keys()].map(vnum));
    for (const m of pending) if (m.v < maxDone) bad.push(`${m.f} 가 적용된 V${maxDone} 보다 앞 번호인데 미적용(순서 불명확)`);
    if (bad.length) { console.log(`MISMATCH 이력과 파일이 맞지 않는다 — 아무것도 실행하지 않고 멈춤`); for (const b of bad.slice(0, 20)) console.log(`  ${b}`); return 5; }
    console.log(`상태: 모드 ${MODE} · 파일 ${meta.length} · 기록 ${hist.size} · 남은 ${pending.length}${pending.length ? ` (${pending[0].f} …)` : ''}`);
    if (PLAN) { console.log(`PLAN 남은 파일 ${pending.length} 개 적용 예정`); return 0; }
    const before = MODE === 'existing' ? snapshot(PSQL) : null;
    if (MODE === 'fresh') { const r = run(PSQL, `BEGIN;\n${HISTORY_DDL}\nCOMMIT;`); if (r.rc !== 0) { console.log(`FAIL 이력 표 만들기: ${errLine(r)}`); return 1; } }
    let applied = 0, na = 0;
    for (const m of pending) {
      const rec = (mode, note) => `INSERT INTO mec_ops.schema_history(file,version,sha256,mode,deploy_sha,note) VALUES (${q(m.f)},${m.v},${q(m.sha)},'${mode}',${q(DSHA)},${note == null ? 'NULL' : q(note)});`;
      const guard = `SELECT pg_advisory_xact_lock(hashtext(${q(LOCK_KEY + ':file')}));\nDO $mecg$ BEGIN IF EXISTS (SELECT 1 FROM mec_ops.schema_history WHERE file = ${q(m.f)}) THEN RAISE EXCEPTION 'MEC_ALREADY_RECORDED %', ${q(m.f)}; END IF; END $mecg$;`;
      const r = run(PSQL, `BEGIN;\n${guard}\n${m.sql}\n;\n${rec('applied', null)}\nCOMMIT;\n`, { tuples: false });
      if (r.rc === 0) { applied++; continue; }
      const e = errLine(r);
      const ok = MODE === 'fresh' && allow.some(([pre, msg]) => m.f.startsWith(pre) && e.includes(msg));
      if (ok) {
        const r2 = run(PSQL, `BEGIN;\n${guard}\n${rec('not_applicable', `허용 목록 오류(파일 전체 되돌림): ${e}`)}\nCOMMIT;`);
        if (r2.rc !== 0) { console.log(`FAIL ${m.f} 해당 없음 기록 실패: ${errLine(r2)}`); return 1; }
        na++; console.log(`해당 없음(허용 목록 · 파일 전체 되돌림) ${m.f} :: ${e}`); continue;
      }
      console.log(`FAIL ${m.f} :: ${e}`);
      console.log(`판정 FAIL — 이 파일은 이력과 함께 되돌려졌다(적용 0) · 뒤 파일 실행 안 함 · 원인 확인 전 진행 금지`);
      return 1;
    }
    // 끝 검증 — 저장소 파일 전부 기록됐는가 · 기존 DB 면 데이터·스키마 보존
    const h2 = run(PSQL, `select count(*) from mec_ops.schema_history;`);
    if (Number(h2.out) !== meta.length) { console.log(`FAIL 이력 ${h2.out} 줄 ≠ 파일 ${meta.length}`); return 1; }
    if (before) {
      const after = snapshot(PSQL); const probs = compareSnap(before, after, pending.length === 0);
      if (probs.length) { console.log(`FAIL 적용 전후 검증 — ${probs.length}건`); for (const p of probs.slice(0, 20)) console.log(`  ${p}`); return 1; }
      console.log(`검증 PASS — 표 ${Object.keys(after.counts).length} · 행 수 줄어든 표 0 · 사라진 제약·인덱스 0${pending.length === 0 ? ' · 남은 파일 0 → 스키마·행 수 동일' : ''}`);
    }
    console.log(`판정 PASS — 적용 ${applied} · 해당 없음 ${na} · 이미 기록 ${hist.size} · 이력 ${h2.out}/${meta.length}`);
    return 0;
  } finally { releaseLock(lock.ch); }
}

const isMain = process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (isMain && process.argv.includes('--selftest')) {
  let pass = 0, fail = 0; const t = (m, c) => { console.log(`  ${c ? 'PASS' : 'FAIL'} ${m}`); c ? pass++ : fail++; };
  const p1 = prepareSql('-- x\nBEGIN;\nALTER TABLE a ADD b int;\nCOMMIT;\n', 'V1');
  t('단독 BEGIN;/COMMIT; 줄은 주석으로 · 본문 유지', !p1.error && !/^BEGIN;$/m.test(p1.sql) && !/^COMMIT;$/m.test(p1.sql) && p1.sql.includes('ALTER TABLE a ADD b int;'));
  const p2 = prepareSql('CREATE FUNCTION f() RETURNS trigger AS $$\nBEGIN\n  RETURN NEW;\nEND;\n$$ LANGUAGE plpgsql;', 'V2');
  t('달러 인용 안 END; 는 건드리지 않음', !p2.error && p2.sql.includes('END;'));
  t('CONCURRENTLY → 멈춤', !!prepareSql('CREATE INDEX CONCURRENTLY i ON a(b);', 'V3').error);
  t('단독 ROLLBACK; → 멈춤', !!prepareSql('ROLLBACK;', 'V4').error);
  t('ADD VALUE → 멈춤', !!prepareSql("ALTER TYPE k ADD VALUE 'x';", 'V5').error);
  t('주석 속 CONCURRENTLY 는 무시', !prepareSql('-- CREATE INDEX CONCURRENTLY 는 쓰지 않는다\nSELECT 1;', 'V6').error);
  t('번호 정렬 = 숫자(V9 < V10)', ['V10__a.sql', 'V9__b.sql', 'V2__c.sql'].sort((a, b) => vnum(a) - vnum(b)).join(',') === 'V2__c.sql,V9__b.sql,V10__a.sql');
  const s = (c, k, i) => ({ counts: c, cons: k, idx: i, cols: [], fp: JSON.stringify([c, k, i]) });
  t('비교: 행 수 감소 → 문제', compareSnap(s({ a: 3 }, [], []), s({ a: 2 }, [], []), false).length === 1);
  t('비교: 표 사라짐 · 제약 사라짐 · 인덱스 사라짐', compareSnap(s({ a: 1 }, ['K a.c1 c x'], ['I a.i1 x']), s({}, [], []), false).length === 3);
  t('비교: 남은 파일 0 이면 행 수 증가도 문제(엄격)', compareSnap(s({ a: 1 }, [], []), s({ a: 2 }, [], []), true).length >= 1 && compareSnap(s({ a: 1 }, [], []), s({ a: 2 }, [], []), false).length === 0);
  // 실제 저장소 79 개 전부 준비 통과(실행 전 멈춤 없음)
  const R = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..', '..', 'backend', 'db-migration');
  if (fs.existsSync(R)) { const fs2 = fs.readdirSync(R).filter((f) => /^V\d+__.+\.sql$/.test(f)); const errs = fs2.map((f) => prepareSql(fs.readFileSync(path.join(R, f), 'utf8'), f)).filter((p) => p.error); const strip = fs2.filter((f) => /^\s*(BEGIN|COMMIT)\s*;\s*$/im.test(fs.readFileSync(path.join(R, f), 'utf8').replace(/--.*$/gm, ''))); t(`저장소 ${fs2.length} 개 전부 한 트랜잭션 가능 · 자체 BEGIN/COMMIT 파일 ${strip.length}개(V12…V32)`, errs.length === 0 && fs2.length > 0, errs.map((e) => e.error).join(' / ')); }
  console.log(`migrate selftest: ${pass} pass, ${fail} fail`); process.exit(fail ? 1 : 0);
} else if (isMain) {
  main(process.argv.slice(2)).then((rc) => process.exit(rc), (e) => { console.log(`FAIL ${e.message}`); process.exit(1); });
}
