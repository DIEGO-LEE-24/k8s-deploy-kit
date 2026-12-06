#!/usr/bin/env node
// SafeLedger MEC K8s 렌더러 — 의존성 0. templates/*.yaml 의 자리표시자(달러+중괄호 KEY)를 values.env(+ images.lock + --set)로 채운다.
//   거절(종료 3): ① 채울 값이 없는 자리표시자 ② 쓰이는 값이 UNKNOWN(--allow-unknown = 미리보기 전용 · apply 금지 표식)
//                 ③ 값 형식 오류(다이제스트·이름·크기·열거) ④ 비밀처럼 생긴 키(PASSWORD·TOKEN·…)가 values·lock·--set 에 있음
//                 ⑤ 결과에 kind: Secret · 결과 YAML 이 구조로 안 읽힘 · namespace 어긋남 ⑥ values 에 모르는 키(오타)
//   비밀은 여기로 오지 않는다 — Secret 은 create-secrets.sh 가 env 파일에서 kubectl 로 직접 만든다.
// 사용:
//   node render.mjs --values values.env [--lock images.lock] [--set K=V …] --out DIR [--job NAME] [--allow-unknown] [--templates DIR]
//   node render.mjs --values values.env [--lock images.lock] --get KEY | --dump   (값 하나 / 전부 KEY=VALUE 출력 · 스크립트용)
// 종료: 0 렌더 PASS · 2 사용법 · 3 거절
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { fileURLToPath } from 'node:url';
import { parseAll } from './lib/yaml-lite.mjs';

const HERE = path.dirname(fileURLToPath(import.meta.url));
export const UNKNOWN = 'UNKNOWN';
export const SECRET_KEY_RE = /PASSWORD|TOKEN|PEPPER|JWT|_SECRET$|_KEY$|^SECRET|PRIVATE/;
const PH_RE = /\$\{([A-Za-z0-9_]+)\}/g;

/** deploy/mec/lib.sh load_conf 와 같은 규칙: 줄 머리 # 또는 공백 뒤 # 은 주석 · 값 양끝 따옴표 한 쌍 벗김 · CR 제거 · source 안 함 */
export function parseEnvFile(text) {
  const out = {}; const order = [];
  for (let line of text.split('\n')) {
    line = line.replace(/\r$/, '');
    if (/^\s*#/.test(line) || !line.trim()) continue;
    line = line.replace(/\s+#.*$/, '').replace(/\s+$/, '');
    const m = /^([A-Z][A-Z0-9_]*)=(.*)$/.exec(line);
    if (!m) throw new Error(`형식 오류 줄: ${line.slice(0, 40)}`);
    let v = m[2]; const q = /^"(.*)"$/.exec(v) || /^'(.*)'$/.exec(v); if (q) v = q[1];
    if (m[1] in out) throw new Error(`키 중복: ${m[1]}`);
    out[m[1]] = v; order.push(m[1]);
  }
  return out;
}

const DNS = /^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$/;
const DNSSUB = /^[a-z0-9]([-a-z0-9.]{0,251}[a-z0-9])?$/;
const DIGEST = /^sha256:[0-9a-f]{64}$/;
const REPO_RE = /^[a-z0-9]([a-z0-9.-]*[a-z0-9])?(:\d+)?(\/[a-z0-9]([a-z0-9._-]*[a-z0-9])?)+$/;
const CPU = /^(\d+m|\d+(\.\d+)?)$/;
const MEM = /^\d+(Mi|Gi)$/;
const SIZE = /^\d+(Mi|Gi|Ti)$/;
const INT = (lo, hi) => (v) => /^\d+$/.test(v) && Number(v) >= lo && Number(v) <= hi;
const RE = (r) => (v) => r.test(v);
const ENUM = (...a) => (v) => a.includes(v);
const CIDR_TOKEN = /^(private_ranges|\d{1,3}(\.\d{1,3}){3}\/\d{1,2}|[0-9a-fA-F:]+\/\d{1,3})$/;
const HOST = /^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*$/;
/** Ingress 이름 목록 블록(tls.hosts · rules) — 템플릿은 반복을 못 하므로 여기서 만든다. 들여쓰기는 90-ingress-*.yaml 자리에 맞춤. */
const HOST_BLOCK_KEYS = ['INGRESS_TLS_HOSTS', 'INGRESS_RULES'];
const tlsHostsBlock = (hosts) => hosts.map((h) => `        - ${h}`).join('\n');
const rulesBlock = (hosts) => hosts.map((h) => [
  `    - host: ${h}`, '      http:', '        paths:', '          - path: /', '            pathType: Prefix',
  '            backend:', '              service:', '                name: sl-web', '                port:', '                  number: 80',
].join('\n')).join('\n');

/** 값 형식 — 키마다 하나. 여기 없는 키가 values 에 있으면 오타로 보고 거절. */
export const SCHEMA = {
  NAMESPACE: RE(DNS), KUBE_CONTEXT: RE(/^\S+$/), DEPLOY_SHA: RE(/^[0-9a-f]{40}$/),
  REGISTRY: RE(REPO_RE), IMAGE_PULL_SECRET_NAME: RE(DNSSUB),
  BACKEND_DIGEST: RE(DIGEST), WEB_DIGEST: RE(DIGEST), OPS_DIGEST: RE(DIGEST), ANCHOR_DIGEST: RE(DIGEST),
  DB_IMAGE: RE(REPO_RE), DB_DIGEST: RE(DIGEST), IMAGE_ARCH: ENUM('amd64', 'arm64'),
  STORAGE_CLASS: RE(DNSSUB), DB_PVC_SIZE: RE(SIZE), BACKUP_PVC_SIZE: RE(SIZE), SKILLS_PVC_SIZE: RE(SIZE), ANCHOR_PVC_SIZE: RE(SIZE),
  INGRESS_CLASS: RE(DNSSUB), PUBLIC_HOST: RE(HOST),
  // 같은 Ingress·같은 인증서에 함께 넣을 다른 이름(예: www.<PUBLIC_HOST>) — 공백 구분 · 없으면 none(키 생략 = none)
  PUBLIC_HOST_ALIASES: (v) => v === 'none' || (v.trim() !== '' && v.trim().split(/\s+/).every((t) => HOST.test(t))),
  TLS_MODE: ENUM('center', 'cert-manager', 'none'), TLS_SECRET_NAME: RE(DNSSUB), CERT_ISSUER: RE(DNSSUB),
  SMOKE_TLS: ENUM('verify', 'insecure'),
  INGRESS_TRUSTED_CIDRS: (v) => v.trim() !== '' && v.trim().split(/\s+/).every((t) => CIDR_TOKEN.test(t)),
  INGRESS_BODY_MAX: RE(/^\d+[kmg]$/), INGRESS_READ_TIMEOUT: INT(1, 3600),
  DB_MODE: ENUM('external', 'selfhosted'), DB_SSLMODE: ENUM('disable', 'allow', 'prefer', 'require', 'verify-ca', 'verify-full'),
  BACKEND_CPU_REQ: RE(CPU), BACKEND_CPU_LIM: RE(CPU), BACKEND_MEM_REQ: RE(MEM), BACKEND_MEM_LIM: RE(MEM),
  BACKEND_JAVA_OPTS: RE(/^[-A-Za-z0-9:=.+_ /]+$/), BACKEND_RUN_AS_USER: INT(1, 2147483647),
  WEB_CPU_REQ: RE(CPU), WEB_CPU_LIM: RE(CPU), WEB_MEM_REQ: RE(MEM), WEB_MEM_LIM: RE(MEM), WEB_REPLICAS: INT(0, 10),
  DB_CPU_REQ: RE(CPU), DB_CPU_LIM: RE(CPU), DB_MEM_REQ: RE(MEM), DB_MEM_LIM: RE(MEM),
  OPS_CPU_REQ: RE(CPU), OPS_CPU_LIM: RE(CPU), OPS_MEM_REQ: RE(MEM), OPS_MEM_LIM: RE(MEM),
  ANCHOR_CPU_REQ: RE(CPU), ANCHOR_CPU_LIM: RE(CPU), ANCHOR_MEM_REQ: RE(MEM), ANCHOR_MEM_LIM: RE(MEM),
  GPU_ENABLED: ENUM('false'), OLLAMA_BASE_URL: (v) => v === '' || /^https?:\/\/[A-Za-z0-9.-]+(:\d+)?\/?$/.test(v),
  APP_LLM_PROVIDER: RE(/^[a-z]+$/),
  BACKUP_SCHEDULE: RE(/^(\S+\s+){4}\S+$/), BACKUP_TZ: RE(/^(UTC|[A-Za-z_]+\/[A-Za-z_]+)$/), BACKUP_KEEP_DAYS: INT(1, 3650),
  ANCHOR_ENABLED: ENUM('true', 'false'),
  // Job 전용(--set 으로만)
  JOB_NAME: (v) => DNS.test(v) && v.length <= 63, MIGRATE_MODE: ENUM('fresh', 'existing'), PROBE_ENSURE_VECTOR: ENUM('0', '1'),
  BACKUP_LABEL: RE(/^[a-z0-9-]{1,40}$/), RESTORE_MODE: ENUM('drill', 'replace'),
  RESTORE_FILE: RE(/^backup-[A-Za-z0-9._-]+\.sql\.gz$/), RESTORE_CONFIRM: ENUM('yes', 'no'),
  // 배포 회차 표식(백엔드 파드 주석) — 배포마다 새 파드가 정확히 한 번 뜨게(같은 이미지 재배포도 스키마 판정 줄이 새로 나온다)
  DEPLOY_RUN_ID: RE(/^[a-z0-9-]{1,40}$/),
};
const LOCK_KEYS = ['DEPLOY_SHA', 'REGISTRY', 'IMAGE_ARCH', 'BACKEND_DIGEST', 'WEB_DIGEST', 'OPS_DIGEST', 'ANCHOR_DIGEST', 'DB_IMAGE', 'DB_DIGEST', 'PUSHED_AT', 'PLATFORM', 'WEB_BASE'];
const SELECTORS = ['DB_MODE', 'TLS_MODE', 'ANCHOR_ENABLED', 'GPU_ENABLED'];

class Refuse extends Error {}

/** 값 합치기 + 파생값. 반환 { vals, problems } */
export function buildValues({ values, lock = null, sets = {} }) {
  const problems = [];
  for (const src of [['values', values], ['lock', lock || {}], ['--set', sets]]) {
    for (const k of Object.keys(src[1])) {
      if (SECRET_KEY_RE.test(k) && k !== 'IMAGE_PULL_SECRET_NAME' && k !== 'TLS_SECRET_NAME') problems.push(`비밀처럼 생긴 키 ${k} 가 ${src[0]} 에 있다 — 비밀은 create-secrets.sh 의 env 파일로만`);
    }
  }
  for (const k of Object.keys(values)) if (!(k in SCHEMA)) problems.push(`모르는 키 ${k}(values) — 오타?`);
  for (const k of Object.keys(sets)) if (!(k in SCHEMA)) problems.push(`모르는 키 ${k}(--set)`);
  const vals = { ...values };
  if (lock) {
    for (const k of Object.keys(lock)) if (!LOCK_KEYS.includes(k)) problems.push(`모르는 키 ${k}(lock)`);
    for (const k of LOCK_KEYS) {
      if (!(k in lock) || ['PUSHED_AT', 'PLATFORM', 'WEB_BASE'].includes(k)) continue;
      const v = vals[k];
      if (v !== undefined && v !== UNKNOWN && v !== '' && v !== lock[k]) problems.push(`lock ≠ values: ${k}(values ${v.slice(0, 20)} · lock ${lock[k].slice(0, 20)})`);
      else vals[k] = lock[k];
    }
  }
  Object.assign(vals, sets);
  if (vals.PUBLIC_HOST_ALIASES === undefined) vals.PUBLIC_HOST_ALIASES = 'none';
  for (const [k, v] of Object.entries(vals)) if (SCHEMA[k] && v !== UNKNOWN && !SCHEMA[k](v)) problems.push(`형식 오류 ${k}=${SECRET_KEY_RE.test(k) ? '(숨김)' : v}`);
  if (vals.TLS_MODE === 'cert-manager' && (vals.CERT_ISSUER || 'none') === 'none') problems.push('TLS_MODE=cert-manager 인데 CERT_ISSUER=none');
  // 파생값 — 입력에 UNKNOWN 이 있으면 파생값도 UNKNOWN
  const unk = (...ks) => ks.some((k) => vals[k] === undefined || vals[k] === UNKNOWN);
  const img = (name, dk) => (unk('REGISTRY', dk) ? UNKNOWN : `${vals.REGISTRY}/${name}@${vals[dk]}`);
  if (vals.DEPLOY_RUN_ID === undefined) vals.DEPLOY_RUN_ID = 'manual';
  vals.DEPLOY_SHA8 = unk('DEPLOY_SHA') ? UNKNOWN : vals.DEPLOY_SHA.slice(0, 8);
  vals.IMG_BACKEND = img('safeledger-backend', 'BACKEND_DIGEST');
  vals.IMG_WEB = img('safeledger-web', 'WEB_DIGEST');
  vals.IMG_OPS = img('safeledger-ops', 'OPS_DIGEST');
  vals.IMG_ANCHOR = img('safeledger-anchor', 'ANCHOR_DIGEST');
  vals.IMG_DB = unk('DB_IMAGE', 'DB_DIGEST') ? UNKNOWN : `${vals.DB_IMAGE}@${vals.DB_DIGEST}`;
  // 공개 이름 = PUBLIC_HOST + 별칭 — 전부 tls.hosts 와 rules 에 같이 들어간다(빠진 이름은 인증서 없이 열리거나 아예 안 열림)
  const hosts = unk('PUBLIC_HOST', 'PUBLIC_HOST_ALIASES') ? [UNKNOWN]
    : [vals.PUBLIC_HOST, ...(vals.PUBLIC_HOST_ALIASES === 'none' ? [] : vals.PUBLIC_HOST_ALIASES.trim().split(/\s+/))];
  if (new Set(hosts).size !== hosts.length) problems.push(`공개 이름 중복(PUBLIC_HOST + PUBLIC_HOST_ALIASES): ${hosts.join(' ')}`);
  vals.INGRESS_TLS_HOSTS = tlsHostsBlock(hosts);
  vals.INGRESS_RULES = rulesBlock(hosts);
  vals.ANCHOR_URL = unk('ANCHOR_ENABLED') ? UNKNOWN : (vals.ANCHOR_ENABLED === 'true' ? 'http://sl-anchor:7810' : '');
  return { vals, problems };
}

function templateMeta(text) {
  const when = [...text.matchAll(/^# sl-when: ([A-Z_]+)=(\S+)\s*$/gm)].map((m) => [m[1], m[2]]);
  const job = (/^# sl-job: (\S+)\s*$/m.exec(text) || [])[1] || null;
  return { when, job };
}

/** 렌더(쓰지 않음) — 반환 { files: [{name, text}], problems, unknownUsed } */
export function render({ vals, templatesDir, job = null, allowUnknown = false }) {
  const problems = []; const files = []; const unknownUsed = new Set();
  for (const k of SELECTORS) if (!job && (vals[k] === undefined || vals[k] === UNKNOWN)) unknownUsed.add(k);
  const list = [];
  if (job) {
    const jd = path.join(templatesDir, 'jobs');
    for (const f of fs.readdirSync(jd).filter((x) => x.endsWith('.yaml')).sort()) { const t = fs.readFileSync(path.join(jd, f), 'utf8'); if (templateMeta(t).job === job) list.push([f, t]); }
    if (!list.length) problems.push(`Job 템플릿 없음: ${job}`);
  } else {
    for (const f of fs.readdirSync(templatesDir).filter((x) => x.endsWith('.yaml')).sort()) {
      const t = fs.readFileSync(path.join(templatesDir, f), 'utf8'); const m = templateMeta(t);
      if (m.job) continue;
      if (m.when.every(([k, v]) => vals[k] === v)) list.push([f, t]);
    }
  }
  // web 의 설정 해시(설정이 바뀌면 web 파드가 다시 뜨게) — 00-config 를 먼저 렌더해서 잰다
  const cfg = path.join(templatesDir, '00-config.yaml');
  if (fs.existsSync(cfg)) {
    const t = fs.readFileSync(cfg, 'utf8').replace(PH_RE, (_, k) => (vals[k] ?? `<${k}>`));
    vals = { ...vals, CADDY_CONFIG_SHA: crypto.createHash('sha256').update(t).digest('hex').slice(0, 16) };
  }
  for (const [f, t] of list) {
    const unresolved = new Set();
    let out = t.replace(PH_RE, (all, k) => {
      if (!(k in vals) || vals[k] === undefined) { unresolved.add(k); return all; }
      if (vals[k] === UNKNOWN || (HOST_BLOCK_KEYS.includes(k) && vals[k].includes(UNKNOWN))) unknownUsed.add(k);
      return vals[k];
    });
    for (const k of unresolved) problems.push(`${f}: 채울 값 없는 자리표시자 ${k}`);
    if (unresolved.size) continue;
    if (allowUnknown && /UNKNOWN/.test(out)) out = `# PREVIEW (--allow-unknown) — UNKNOWN 값이 남아 있다. apply 금지\n${out}`;
    let docs = [];
    try { docs = parseAll(out, f); } catch (e) { problems.push(`${f}: YAML 구조 오류 — ${e.message}`); continue; }
    for (const d of docs) {
      if (!d || typeof d !== 'object' || !d.kind || !d.apiVersion || !d.metadata?.name) { problems.push(`${f}: apiVersion·kind·metadata.name 없는 문서`); continue; }
      if (d.kind === 'Secret') problems.push(`${f}: kind: Secret 금지(비밀은 create-secrets.sh 로만)`);
      if (vals.NAMESPACE !== UNKNOWN && d.metadata.namespace !== vals.NAMESPACE) problems.push(`${f}: ${d.kind}/${d.metadata.name} namespace ${d.metadata.namespace} ≠ ${vals.NAMESPACE}`);
    }
    files.push({ name: f, text: out });
  }
  if (unknownUsed.size && !allowUnknown) problems.push(`UNKNOWN 값이 쓰인다(센터 확인 전): ${[...unknownUsed].sort().join(', ')}`);
  return { files, problems, unknownUsed: [...unknownUsed].sort() };
}

export function main(argv) {
  const sets = {}; let valuesF, lockF, outD, job = null, getK = null, allowUnknown = false, tdir = path.join(HERE, 'templates');
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === '--values') valuesF = argv[++i];
    else if (a === '--lock') lockF = argv[++i];
    else if (a === '--out') outD = argv[++i];
    else if (a === '--job') job = argv[++i];
    else if (a === '--get') getK = argv[++i];
    else if (a === '--dump') getK = '*';
    else if (a === '--templates') tdir = argv[++i];
    else if (a === '--allow-unknown') allowUnknown = true;
    else if (a === '--set') { const s = argv[++i] || ''; const j = s.indexOf('='); if (j < 1) { console.error(`--set 형식 K=V: ${s}`); return 2; } sets[s.slice(0, j)] = s.slice(j + 1); }
    else { console.error(`모르는 인자 ${a}`); return 2; }
  }
  if (!valuesF || (!outD && !getK)) { console.error('사용: render.mjs --values F [--lock F] [--set K=V] (--out DIR [--job NAME] [--allow-unknown] | --get KEY | --dump)'); return 2; }
  let values, lock = null;
  try { values = parseEnvFile(fs.readFileSync(valuesF, 'utf8')); if (lockF) lock = parseEnvFile(fs.readFileSync(lockF, 'utf8')); }
  catch (e) { console.log(`REFUSED 값 파일 읽기: ${e.message}`); return 3; }
  const { vals, problems } = buildValues({ values, lock, sets });
  if (getK) {
    if (problems.length) { for (const p of problems) console.error(`  ${p}`); return 3; }
    if (getK === '*') { for (const [k, v] of Object.entries(vals)) process.stdout.write(`${k}=${v}\n`); return 0; }
    if (!(getK in vals)) { console.error(`키 없음 ${getK}`); return 3; }
    process.stdout.write(`${vals[getK]}\n`); return 0;
  }
  const r = render({ vals, templatesDir: tdir, job, allowUnknown });
  const all = [...problems, ...r.problems];
  if (all.length) { console.log(`REFUSED 렌더 거절 ${all.length}건`); for (const p of all.slice(0, 40)) console.log(`  ${p}`); return 3; }
  fs.mkdirSync(outD, { recursive: true });
  for (const f of fs.readdirSync(outD)) if (f.endsWith('.yaml') || f === 'PREVIEW') fs.rmSync(path.join(outD, f));
  for (const f of r.files) fs.writeFileSync(path.join(outD, f.name), f.text);
  if (allowUnknown && r.unknownUsed.length) fs.writeFileSync(path.join(outD, 'PREVIEW'), `UNKNOWN: ${r.unknownUsed.join(', ')}\n`);
  console.log(`${allowUnknown && r.unknownUsed.length ? 'PREVIEW' : 'PASS'} 렌더 ${r.files.length}파일 → ${outD}${job ? ` (job ${job})` : ''}${r.unknownUsed.length ? ` · UNKNOWN ${r.unknownUsed.length}: ${r.unknownUsed.join(', ')}` : ''}`);
  return 0;
}

const isMain = process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (isMain) process.exit(main(process.argv.slice(2)));
