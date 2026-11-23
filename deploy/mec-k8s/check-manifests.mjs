#!/usr/bin/env node
// 렌더된 매니페스트 정적 검사 — 의존성 0 · 클러스터 없음.
//   ① kind: Secret · stringData 없음  ② 이미지 = 다이제스트(@sha256:64자) · :latest 없음
//   ③ 모든 컨테이너 resources.requests/limits(cpu·memory)  ④ Deployment·StatefulSet 컨테이너 readiness·liveness 프로브
//   ⑤ 비밀 이름 env(PASSWORD·TOKEN·…)는 secretKeyRef 로만 · ConfigMap 에 비밀 이름 키·APP_LLM_ROUTE 없음
//   ⑥ Service = ClusterIP 만(외부 노출은 Ingress 하나)  ⑦ sl-backend = replicas 1 · Recreate
//   ⑧ 파드 runAsNonRoot · 컨테이너 allowPrivilegeEscalation false  ⑨ UNKNOWN·PREVIEW 흔적 없음
//   ⑩ --secrets-env F[,F2]: 그 파일들의 비밀 값(8자 이상)이 렌더 결과 어디에도 없음
//   ⑪ TLS 있는 Ingress: rules 의 모든 host 가 tls.hosts 안에(www 만 인증서에서 빠지는 실수 방지)
// 사용: node check-manifests.mjs <렌더 폴더> [--secrets-env f1,f2]   종료: 0 PASS · 1 FAIL · 2 사용법
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { parseAll } from './lib/yaml-lite.mjs';
import { parseEnvFile, SECRET_KEY_RE } from './render.mjs';

const isSecretName = (k) => SECRET_KEY_RE.test(k) && !/_SECRET_NAME$/.test(k);

export function checkDir(dir, { secretsEnv = [] } = {}) {
  const fails = []; const notes = [];
  const files = fs.readdirSync(dir).filter((f) => f.endsWith('.yaml')).sort();
  if (!files.length) fails.push('렌더 결과 없음');
  if (fs.existsSync(path.join(dir, 'PREVIEW'))) fails.push('PREVIEW 표식 — --allow-unknown 렌더는 apply 금지');
  const secretVals = [];
  for (const f of secretsEnv) { const e = parseEnvFile(fs.readFileSync(f, 'utf8')); for (const [k, v] of Object.entries(e)) if (isSecretName(k) && v.length >= 8) secretVals.push(v); }
  let workloads = 0, containers = 0, ingress = 0;
  for (const f of files) {
    const text = fs.readFileSync(path.join(dir, f), 'utf8');
    if (/\bUNKNOWN\b/.test(text.replace(/^#.*$/gm, ''))) fails.push(`${f}: UNKNOWN 값`);
    if (/^[^#]*image:\s*\S+:latest\b/m.test(text)) fails.push(`${f}: :latest 이미지`);
    if (secretVals.some((v) => text.includes(v))) fails.push(`${f}: 비밀 env 파일의 값이 렌더 결과에 들어 있다`);
    let docs; try { docs = parseAll(text, f); } catch (e) { fails.push(`${f}: YAML 오류 ${e.message}`); continue; }
    for (const d of docs) {
      const id = `${f}:${d.kind}/${d.metadata?.name}`;
      if (d.kind === 'Secret') fails.push(`${id}: kind Secret`);
      if ('stringData' in d) fails.push(`${id}: stringData`);
      if (d.kind === 'ConfigMap') for (const k of Object.keys(d.data || {})) {
        if (isSecretName(k)) fails.push(`${id}: ConfigMap 에 비밀 이름 키 ${k}`);
        if (k === 'APP_LLM_ROUTE') fails.push(`${id}: APP_LLM_ROUTE(빈 값이면 서버가 안 뜬다 · A-1086)`);
      }
      if (d.kind === 'Service' && (d.spec?.type || 'ClusterIP') !== 'ClusterIP') fails.push(`${id}: Service type ${d.spec.type}(외부 노출은 Ingress 만)`);
      if (d.kind === 'Ingress') {
        ingress++;
        if (!d.spec?.tls) notes.push(`${id}: tls 없음(TLS_MODE=none 미리보기)`);
        else {
          const tlsHosts = new Set(d.spec.tls.flatMap((t) => t.hosts || []));
          for (const r of d.spec.rules || []) if (r.host && !tlsHosts.has(r.host)) fails.push(`${id}: rules 의 ${r.host} 가 tls.hosts 에 없다(그 이름은 인증서 없이 열린다)`);
        }
      }
      let pod = null; let longRunning = false;
      if (d.kind === 'Deployment' || d.kind === 'StatefulSet') { pod = d.spec?.template?.spec; longRunning = true; }
      else if (d.kind === 'Job') pod = d.spec?.template?.spec;
      else if (d.kind === 'CronJob') pod = d.spec?.jobTemplate?.spec?.template?.spec;
      if (d.kind === 'Deployment' && d.metadata?.name === 'sl-backend') {
        if (d.spec?.replicas !== 1) fails.push(`${id}: replicas ${d.spec?.replicas} ≠ 1(@Scheduled·ddl-auto 중복)`);
        if (d.spec?.strategy?.type !== 'Recreate') fails.push(`${id}: strategy ≠ Recreate`);
      }
      if (!pod) continue;
      workloads++;
      if (pod.securityContext?.runAsNonRoot !== true) fails.push(`${id}: 파드 runAsNonRoot 아님`);
      if (pod.automountServiceAccountToken !== false) fails.push(`${id}: automountServiceAccountToken ≠ false`);
      for (const c of [...(pod.initContainers || []), ...(pod.containers || [])]) {
        containers++; const cid = `${id}/${c.name}`;
        if (!/@sha256:[0-9a-f]{64}$/.test(c.image || '')) fails.push(`${cid}: 이미지가 다이제스트 아님 «${c.image}»`);
        for (const k of ['requests', 'limits']) for (const r of ['cpu', 'memory']) if (!c.resources?.[k]?.[r]) fails.push(`${cid}: resources.${k}.${r} 없음`);
        if (c.securityContext?.allowPrivilegeEscalation !== false) fails.push(`${cid}: allowPrivilegeEscalation ≠ false`);
        if (longRunning) { if (!c.readinessProbe) fails.push(`${cid}: readinessProbe 없음`); if (!c.livenessProbe) fails.push(`${cid}: livenessProbe 없음`); }
        for (const e of c.env || []) if (isSecretName(e.name) && !e.valueFrom?.secretKeyRef) fails.push(`${cid}: env ${e.name} 이 secretKeyRef 가 아니다`);
      }
    }
  }
  return { fails, notes, stats: { files: files.length, workloads, containers, ingress } };
}

const isMain = process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (isMain) {
  const a = process.argv.slice(2); const dir = a[0]; const i = a.indexOf('--secrets-env');
  if (!dir || !fs.existsSync(dir)) { console.error('사용: check-manifests.mjs <렌더 폴더> [--secrets-env f1,f2]'); process.exit(2); }
  const r = checkDir(dir, { secretsEnv: i >= 0 ? a[i + 1].split(',') : [] });
  for (const n of r.notes) console.log(`  INFO ${n}`);
  for (const f of r.fails) console.log(`  FAIL ${f}`);
  console.log(`${r.fails.length ? 'FAIL' : 'PASS'} 매니페스트 정적 검사 — 파일 ${r.stats.files} · 워크로드 ${r.stats.workloads} · 컨테이너 ${r.stats.containers} · Ingress ${r.stats.ingress} · 문제 ${r.fails.length}`);
  process.exit(r.fails.length ? 1 : 0);
}
