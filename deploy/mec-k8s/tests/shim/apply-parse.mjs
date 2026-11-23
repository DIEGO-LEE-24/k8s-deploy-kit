#!/usr/bin/env node
// kubectl 대역 보조 — apply 대상 파일·폴더의 문서를 «Kind|이름|이미지|replicas|마이그레이션 모드» 줄로 낸다(yaml-lite 로 실제 구조를 읽는다).
import fs from 'node:fs';
import path from 'node:path';
import { parseAll } from '../../lib/yaml-lite.mjs';
const files = [];
for (const p of process.argv.slice(2)) {
  if (fs.statSync(p).isDirectory()) for (const f of fs.readdirSync(p).filter((x) => x.endsWith('.yaml')).sort()) files.push(path.join(p, f));
  else files.push(p);
}
for (const f of files) {
  for (const d of parseAll(fs.readFileSync(f, 'utf8'), f)) {
    const pod = d.spec?.template?.spec || d.spec?.jobTemplate?.spec?.template?.spec;
    const c = pod?.containers?.[0];
    const args = c?.args || [];
    const mi = args.indexOf('--mode');
    const mode = mi >= 0 ? args[mi + 1] : '';
    const rep = d.kind === 'Deployment' || d.kind === 'StatefulSet' ? String(d.spec?.replicas ?? '') : '';
    console.log([d.kind, d.metadata.name, c?.image || '', rep, mode].join('|'));
  }
}
