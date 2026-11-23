#!/usr/bin/env node
// 저메모리 빌드 경로 — 컨테이너 안 Maven·npm 없이, 미리 만든 산출물로 얇은 이미지를 만든다.
//   ① 백엔드: 이미 스탬프된 jar 를 받는다(안의 build-rev.properties 가 rev·dirty=false 여야 함 — 아니면 거절)
//   ② 화면: 운영 설정(VITE_API_BASE=/api · 데모 값 빈칸 · VITE_SL_DEMO_UI 없음)으로 vite build — **메모리 감시**:
//      호스트 여유 메모리가 --min-free-mb 아래로 내려가면 빌드 프로세스 트리를 즉시 끊고 실패(기존 프로그램 보호)
//   ③ 산출물에 데모 입장·데모 비밀번호 흔적이 있으면 실패
//   ④ deploy/mec/artifacts/{backend,web} 에 얇은 Dockerfile 과 함께 둔다(compose.prebuilt.yml 이 빌드 문맥으로 씀)
// 사용: node deploy/mec/build-prebuilt.mjs --jar <stamped.jar> --frontend <node_modules 있는 frontend 폴더> [--min-free-mb 500] [--heap-mb 1024]
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import crypto from 'node:crypto';
import { spawn, spawnSync, execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
const a = process.argv.slice(2); const arg = (k, d) => { const i = a.indexOf(k); return i >= 0 ? a[i + 1] : d; };
const JAR = arg('--jar'); const FE = arg('--frontend'); const MINFREE = Number(arg('--min-free-mb', 500)); const HEAP = Number(arg('--heap-mb', 1024));
if (!JAR || !FE) { console.error('사용: build-prebuilt.mjs --jar <jar> --frontend <dir> [--min-free-mb 500] [--heap-mb 1024]'); process.exit(2); }
const HERE = path.dirname(fileURLToPath(import.meta.url)); const REPO = path.resolve(HERE, '..', '..');
const OUT = path.join(HERE, 'artifacts'); const mb = () => Math.round(os.freemem() / 1048576);
const fail = (m) => { console.log(`FAIL ${m}`); process.exit(1); };
// ① jar 스탬프
let stamp = '';
try { stamp = execFileSync('unzip', ['-p', JAR, 'BOOT-INF/classes/build-rev.properties'], { encoding: 'utf8' }); } catch { fail('jar 안 build-rev.properties 없음 — scripts/stamp-and-package.sh 로 만든 jar 만 받는다'); }
const prop = Object.fromEntries(stamp.split(/\r?\n/).filter((l) => l.includes('=')).map((l) => [l.slice(0, l.indexOf('=')), l.slice(l.indexOf('=') + 1)]));
if (!/^[0-9a-f]{8}$/.test(prop.rev || '') || prop.dirty !== 'false') fail(`jar 스탬프 부적합 rev=${prop.rev} dirty=${prop.dirty}`);
console.log(`PASS jar 스탬프 rev=${prop.rev} dirty=false builtAt=${prop.builtAt}`);
// ② 화면 운영 빌드(메모리 감시)
const dist = path.join(OUT, 'web', 'dist');
fs.rmSync(path.join(OUT, 'web'), { recursive: true, force: true }); fs.mkdirSync(path.join(OUT, 'web'), { recursive: true });
const env = { ...process.env, VITE_API_BASE: '/api', VITE_DEMO_SUPER_PW: '', VITE_DEMO_COMPANY_PW_PREFIX: '', NODE_OPTIONS: `--max-old-space-size=${HEAP}` };
delete env.VITE_SL_DEMO_UI;
const free0 = mb(); if (free0 < MINFREE + 300) fail(`시작 전 여유 ${free0}MB < ${MINFREE + 300}MB — 빌드하지 않음`);
const vite = path.join(FE, 'node_modules', 'vite', 'bin', 'vite.js'); if (!fs.existsSync(vite)) fail(`vite 없음 ${vite}(npm ci 먼저)`);
const t0 = Date.now(); let minFree = free0; let killed = false;
const child = spawn(process.execPath, [vite, 'build', '--outDir', dist, '--emptyOutDir'], { cwd: FE, env, stdio: ['ignore', 'pipe', 'pipe'] });
let log = ''; child.stdout.on('data', (d) => { log += d; }); child.stderr.on('data', (d) => { log += d; });
const killTree = () => { killed = true; if (process.platform === 'win32') spawnSync('taskkill', ['/PID', String(child.pid), '/T', '/F']); else child.kill('SIGKILL'); };
const timer = setInterval(() => { const f = mb(); if (f < minFree) minFree = f; if (f < MINFREE && !killed) { console.log(`ABORT 여유 메모리 ${f}MB < ${MINFREE}MB — 빌드 중단(기존 프로그램 보호)`); killTree(); } }, 500);
const rc = await new Promise((r) => child.on('close', r)); clearInterval(timer);
fs.writeFileSync(path.join(OUT, 'web-build.log'), log);
console.log(`INFO 화면 빌드 ${Math.round((Date.now() - t0) / 1000)}초 · 시작 여유 ${free0}MB · 최저 여유 ${minFree}MB(소비 약 ${free0 - minFree}MB) · 힙 상한 ${HEAP}MB`);
if (killed) fail('메모리 감시로 중단'); if (rc !== 0) fail(`vite build rc=${rc}(artifacts/web-build.log)`);
// ③ 데모 흔적
const files = []; const walk = (d) => { for (const e of fs.readdirSync(d, { withFileTypes: true })) { const p = path.join(d, e.name); e.isDirectory() ? walk(p) : files.push(p); } }; walk(dist);
const marks = ['데모 계정 선택', 'demo-super', 'demo-user'];
const hit = files.filter((f) => /\.(js|html)$/.test(f)).flatMap((f) => { const t = fs.readFileSync(f, 'utf8'); return marks.filter((m) => t.includes(m)).map((m) => `${path.basename(f)}:${m}`); });
if (hit.length) fail(`운영 번들에 데모 흔적 ${hit.join(', ')}`);
console.log(`PASS 화면 운영 번들 ${files.length}파일 · 데모 흔적 0`);
// ④ 얇은 이미지 문맥
fs.mkdirSync(path.join(OUT, 'backend'), { recursive: true });
fs.copyFileSync(JAR, path.join(OUT, 'backend', 'app.jar'));
fs.writeFileSync(path.join(OUT, 'backend', 'Dockerfile'), [
  '# 얇은 백엔드 이미지 — deploy/Dockerfile.backend 의 실행 단계와 같다(빌드 단계만 밖에서 함)',
  'FROM eclipse-temurin:17-jre', 'WORKDIR /app',
  'RUN apt-get update && apt-get install -y --no-install-recommends curl && rm -rf /var/lib/apt/lists/*',
  'COPY app.jar app.jar', 'ARG GIT_SHA=""', 'LABEL org.opencontainers.image.revision=$GIT_SHA', 'EXPOSE 8081',
  'ENTRYPOINT ["java", "-jar", "app.jar"]', ''].join('\n'));
fs.copyFileSync(path.join(REPO, 'deploy', 'Caddyfile'), path.join(OUT, 'web', 'Caddyfile'));
fs.writeFileSync(path.join(OUT, 'web', 'Dockerfile'), [
  '# 얇은 화면 이미지 — deploy/Dockerfile.web 의 실행 단계와 같다(npm build 는 밖에서 · 운영 설정 · 데모 빈칸)',
  'FROM caddy:2-alpine', 'RUN apk add --no-cache libcap && setcap -r /usr/bin/caddy && apk del libcap', 'COPY Caddyfile /etc/caddy/Caddyfile', 'COPY dist /srv', 'ARG GIT_SHA=""',
  'LABEL org.opencontainers.image.revision=$GIT_SHA', 'EXPOSE 80 443', ''].join('\n'));
const sha = crypto.createHash('sha256').update(fs.readFileSync(JAR)).digest('hex');
fs.writeFileSync(path.join(OUT, 'artifacts.json'), JSON.stringify({ rev: prop.rev, builtAt: prop.builtAt, jarSha256: sha, webFiles: files.length, at: new Date().toISOString() }, null, 2));
console.log(`PASS 산출물 → ${OUT} · jar sha256 ${sha.slice(0, 16)} · rev ${prop.rev}`);
