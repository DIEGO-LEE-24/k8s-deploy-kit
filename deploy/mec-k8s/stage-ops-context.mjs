#!/usr/bin/env node
// ops 이미지 빌드 문맥 만들기 — 저장소 전체가 아니라 필요한 파일만 복사하고 파일별 sha256 목록(MANIFEST.txt)을 남긴다.
//   거절(종료 1): ① --deploy-sha 커밋이 없음 ② backend/db-migration 이 그 커밋과 다름(커밋 안 된 변경 포함)
//                ③ migrate.mjs·허용 오류 목록이 작업트리에서 변경됨(추적 파일 미커밋)
// 사용: node deploy/mec-k8s/stage-ops-context.mjs --deploy-sha <40자> --out <폴더>   (폴더는 비워서 새로 만든다)
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
const HERE = path.dirname(fileURLToPath(import.meta.url));
// SL_K8S_SRC_REPO = 시험(극성 복사본)에서만 — 저장소 밖 복사본이 원본 저장소의 git·마이그레이션을 보게
const REPO = process.env.SL_K8S_SRC_REPO || path.resolve(HERE, '..', '..');
const a = process.argv.slice(2); const arg = (k) => { const i = a.indexOf(k); return i >= 0 ? a[i + 1] : undefined; };
const DSHA = arg('--deploy-sha'); const OUT = arg('--out');
if (!/^[0-9a-f]{40}$/.test(DSHA || '') || !OUT) { console.error('사용: stage-ops-context.mjs --deploy-sha <40자> --out <폴더>'); process.exit(2); }
const fail = (m) => { console.log(`FAIL ${m}`); process.exit(1); };
const git = (...x) => execFileSync('git', ['-C', REPO, ...x], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] });
try { git('cat-file', '-e', `${DSHA}^{commit}`); } catch { fail(`DEPLOY_SHA ${DSHA.slice(0, 8)} 커밋이 이 저장소에 없다`); }
try { git('diff', '--quiet', DSHA, '--', 'backend/db-migration'); } catch { fail(`backend/db-migration 이 DEPLOY_SHA ${DSHA.slice(0, 8)} 와 다르다(작업트리 포함) — 다른 마이그레이션을 싣게 된다`); }
const dirtyKit = git('status', '--porcelain', '--untracked-files=no', '--', 'deploy/mec/migrate.mjs', 'deploy/mec/migration-expected-errors.txt', 'deploy/mec-k8s/ops').trim();
if (dirtyKit) fail(`배포 도구 파일에 커밋 안 된 변경 — 무엇을 싣는지 특정 불가:\n${dirtyKit}`);
const untrackedSql = git('ls-files', '--others', '--exclude-standard', '--', 'backend/db-migration').trim();
if (untrackedSql) fail(`backend/db-migration 에 추적 안 된 파일:\n${untrackedSql}`);
fs.rmSync(OUT, { recursive: true, force: true });
const copies = [];
const cp = (src, dst) => { fs.mkdirSync(path.dirname(path.join(OUT, dst)), { recursive: true }); fs.copyFileSync(path.join(REPO, src), path.join(OUT, dst)); copies.push(dst); };
cp('deploy/mec/migrate.mjs', 'deploy/mec/migrate.mjs');
cp('deploy/mec/migration-expected-errors.txt', 'deploy/mec/migration-expected-errors.txt');
const fpd = path.join(REPO, 'deploy/mec/schema-fingerprint');
fs.mkdirSync(path.join(OUT, 'deploy/mec/schema-fingerprint'), { recursive: true });
if (fs.existsSync(fpd)) for (const f of fs.readdirSync(fpd)) cp(`deploy/mec/schema-fingerprint/${f}`, `deploy/mec/schema-fingerprint/${f}`);
else fs.writeFileSync(path.join(OUT, 'deploy/mec/schema-fingerprint/.keep'), '');
const sqls = fs.readdirSync(path.join(REPO, 'backend/db-migration')).filter((f) => /^V\d+__.+\.sql$/.test(f));
for (const f of sqls) cp(`backend/db-migration/${f}`, `backend/db-migration/${f}`);
for (const f of fs.readdirSync(path.join(HERE, 'ops')).filter((x) => x.endsWith('.sh'))) cp(`deploy/mec-k8s/ops/${f}`, `k8s-ops/${f}`);
fs.copyFileSync(path.join(HERE, 'docker', 'Dockerfile.ops'), path.join(OUT, 'Dockerfile'));
const sha = (p) => crypto.createHash('sha256').update(fs.readFileSync(path.join(OUT, p))).digest('hex');
const man = [`deploy_sha=${DSHA}`, `migrations=${sqls.length}`, ...copies.sort().map((p) => `${sha(p)}  ${p}`)].join('\n') + '\n';
fs.writeFileSync(path.join(OUT, 'MANIFEST.txt'), man);
console.log(`PASS ops 빌드 문맥 → ${OUT} · 마이그레이션 ${sqls.length} · 파일 ${copies.length} · 기준 지문 ${fs.existsSync(fpd) ? fs.readdirSync(fpd).length : 0}개`);
