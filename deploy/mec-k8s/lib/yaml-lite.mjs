// yaml-lite — 의존성 0 YAML 부분집합 파서(deploy/mec-k8s 템플릿 전용).
//   지원: 문서 구분 `---` · 블록 맵 · 블록 시퀀스(`- x` · `- k: v`) · 평문/"큰따옴표"/'작은따옴표' 스칼라 ·
//         블록 스칼라 `|` `|-` · 흐름 `[]` `{}` 와 스칼라만 든 `[a, "b"]` · 주석(줄 머리 또는 공백 뒤 `#`).
//   미지원(만나면 오류): 앵커·별칭·태그·흐름 맵 내용·다중 줄 평문.
//   목적은 «렌더 결과가 우리가 쓴 모양 그대로 구조화되는가» 확인이다 — 범용 YAML 파서가 아니다.
//   실 클러스터에서는 `kubectl apply --dry-run=server` 가 최종 판정이다(k8s-deploy.sh preflight).

function stripComment(line) {
  let q = null;
  for (let i = 0; i < line.length; i++) {
    const c = line[i];
    if (q) { if (c === q) { if (q === "'" && line[i + 1] === "'") { i++; continue; } q = null; } else if (c === '\\' && q === '"') i++; continue; }
    if (c === '"' || c === "'") { if (i === 0 || /[\s:\[\],-]/.test(line[i - 1])) q = c; continue; }
    if (c === '#' && (i === 0 || /\s/.test(line[i - 1]))) return line.slice(0, i).replace(/\s+$/, '');
  }
  return line.replace(/\s+$/, '');
}

export function scalar(raw, where) {
  const s = raw.trim();
  if (s === '') return null;
  if (s.startsWith('"')) {
    if (!s.endsWith('"') || s.length < 2) throw new Error(`${where}: 닫히지 않은 큰따옴표 ${s}`);
    return JSON.parse(s.replace(/\\'/g, "'"));
  }
  if (s.startsWith("'")) {
    if (!s.endsWith("'") || s.length < 2) throw new Error(`${where}: 닫히지 않은 작은따옴표 ${s}`);
    return s.slice(1, -1).replace(/''/g, "'");
  }
  if (s === '[]') return [];
  if (s === '{}') return {};
  if (s.startsWith('[')) {
    if (!s.endsWith(']')) throw new Error(`${where}: 흐름 시퀀스 닫힘 없음 ${s}`);
    const out = []; let cur = ''; let q = null;
    for (const c of s.slice(1, -1)) {
      if (q) { cur += c; if (c === q) q = null; continue; }
      if (c === '"' || c === "'") { q = c; cur += c; continue; }
      if (c === ',') { out.push(scalar(cur, where)); cur = ''; continue; }
      if (c === '[' || c === '{') throw new Error(`${where}: 중첩 흐름 미지원 ${s}`);
      cur += c;
    }
    if (cur.trim()) out.push(scalar(cur, where));
    return out;
  }
  if (s.startsWith('{')) throw new Error(`${where}: 흐름 맵 미지원 ${s}`);
  if (/^[&*!]/.test(s)) throw new Error(`${where}: 앵커·별칭·태그 미지원 ${s}`);
  if (s === 'true') return true;
  if (s === 'false') return false;
  if (s === 'null' || s === '~') return null;
  if (/^-?\d+$/.test(s)) return Number(s);
  return s;
}

/** 텍스트 → 문서 배열(빈 문서 제외). 오류면 throw(줄 번호 포함). */
export function parseAll(text, name = 'yaml') {
  const docs = []; let cur = [];
  const rawLines = text.split(/\r?\n/);
  rawLines.forEach((l, i) => { if (/^---\s*$/.test(l)) { docs.push(cur); cur = []; } else cur.push({ raw: l, no: i + 1 }); });
  docs.push(cur);
  return docs.map((lines) => parseDoc(lines, name)).filter((d) => d !== null);
}

function parseDoc(lines, name) {
  // 블록 스칼라는 원문 줄이 필요하므로 주석 제거 전 줄을 보관
  const L = lines.map((x) => ({ ...x, text: stripComment(x.raw) }));
  let i = 0;
  const skip = () => { while (i < L.length && L[i].text.trim() === '') i++; };
  const ind = (k) => L[k].text.length - L[k].text.trimStart().length;
  const where = (k) => `${name}:${L[k]?.no ?? 'EOF'}`;

  function blockScalar(parentIndent, keep) {
    const out = []; let bi = null;
    while (i < L.length) {
      const raw = L[i].raw;
      if (raw.trim() === '') { out.push(''); i++; continue; }
      const n = raw.length - raw.trimStart().length;
      if (n <= parentIndent) break;
      if (bi === null) bi = n;
      if (n < bi) break;
      out.push(raw.slice(bi)); i++;
    }
    while (out.length && out[out.length - 1] === '') out.pop();
    return out.join('\n') + (keep ? '\n' : '');
  }

  function value(rest, parentIndent, k) {
    const r = rest.trim();
    if (r === '|' || r === '|-' || r === '|+') { i = k + 1; return blockScalar(parentIndent, r !== '|-'); }
    if (r === '>' || r === '>-') throw new Error(`${where(k)}: 접는 블록 스칼라 미지원`);
    if (r !== '') { i = k + 1; return scalar(r, where(k)); }
    i = k + 1; skip();
    if (i >= L.length) return null;
    const n = ind(i);
    const isSeq = L[i].text.trimStart().startsWith('- ') || L[i].text.trim() === '-';
    if (n > parentIndent) return node(n);
    if (n === parentIndent && isSeq) return node(n);   // `key:` 다음 같은 들여쓰기의 `- ` (k8s 관례)
    return null;
  }

  function node(n) {
    skip();
    const t = L[i].text.trimStart();
    if (t.startsWith('- ') || t === '-') return seq(n);
    return map(n);
  }

  function map(n) {
    const obj = {};
    while (true) {
      skip(); if (i >= L.length) break;
      const k = i; const m = ind(k);
      if (m < n) break;
      if (m > n) throw new Error(`${where(k)}: 들여쓰기 어긋남(${m} ≠ ${n})`);
      const t = L[k].text.trimStart();
      if (t.startsWith('- ')) break;
      const mm = /^("[^"]*"|'[^']*'|[^:\s][^:]*?):(\s+(.*))?$/.exec(t);
      if (!mm) throw new Error(`${where(k)}: 맵 줄이 아님 «${t}»`);
      const key = mm[1].startsWith('"') || mm[1].startsWith("'") ? scalar(mm[1], where(k)) : mm[1];
      if (Object.prototype.hasOwnProperty.call(obj, key)) throw new Error(`${where(k)}: 키 중복 ${key}`);
      obj[key] = value(mm[3] ?? '', n, k);
    }
    return obj;
  }

  function seq(n) {
    const arr = [];
    while (true) {
      skip(); if (i >= L.length) break;
      const k = i; const m = ind(k);
      if (m < n) break;
      const t = L[k].text.trimStart();
      if (m > n) throw new Error(`${where(k)}: 시퀀스 들여쓰기 어긋남`);
      if (!(t.startsWith('- ') || t === '-')) break;
      const rest = t === '-' ? '' : t.slice(2);
      const childIndent = m + 2;
      if (rest.trim() === '') { i = k + 1; skip(); arr.push(i < L.length && ind(i) > m ? node(ind(i)) : null); continue; }
      if (/^("[^"]*"|'[^']*'|[^:\s"'\[{][^:]*?):(\s|$)/.test(rest)) {
        // `- key: v` → 이 줄을 child 들여쓰기의 맵 첫 줄로 다시 읽는다
        L[k] = { ...L[k], text: ' '.repeat(childIndent) + rest, raw: ' '.repeat(childIndent) + L[k].raw.trimStart().slice(2) };
        i = k; arr.push(map(childIndent)); continue;
      }
      arr.push(value(rest, m, k));
    }
    return arr;
  }

  skip();
  if (i >= L.length) return null;
  const root = node(ind(i));
  skip();
  if (i < L.length) throw new Error(`${where(i)}: 해석하지 못한 줄 «${L[i].text.trim()}»`);
  return root;
}

/** 경로 읽기 — get(doc, 'spec.template.spec.containers') */
export const get = (o, p) => p.split('.').reduce((a, k) => (a == null ? undefined : a[k]), o);

const isMain = process.argv[1] && import.meta.url.endsWith(process.argv[1].replace(/\\/g, '/').split('/').pop());
if (isMain && process.argv.includes('--selftest')) {
  let pass = 0, fail = 0; const t = (m, c) => { console.log(`  ${c ? 'PASS' : 'FAIL'} ${m}`); c ? pass++ : fail++; };
  const d = parseAll(`a: 1\nb:\n  c: "x # y"\n  d:\n  - e: f\n    g: [1, "two"]\n  - plain\nh: |\n  line1\n    line2\ni: x # comment\n---\nk: v\n`);
  t('두 문서', d.length === 2);
  t('중첩 맵·시퀀스', d[0].b.d[0].e === 'f' && d[0].b.d[0].g[1] === 'two' && d[0].b.d[1] === 'plain');
  t('따옴표 안 # 보존', d[0].b.c === 'x # y');
  t('블록 스칼라 들여쓰기 보존', d[0].h === 'line1\n  line2\n');
  t('줄 끝 주석 제거', d[0].i === 'x');
  let threw = false; try { parseAll('a: 1\n  b: 2\n'); } catch { threw = true; } t('들여쓰기 오류 → throw', threw);
  threw = false; try { parseAll('a: &x 1\n'); } catch { threw = true; } t('앵커 → throw', threw);
  threw = false; try { parseAll('a: 1\na: 2\n'); } catch { threw = true; } t('키 중복 → throw', threw);
  console.log(`yaml-lite selftest: ${pass} pass, ${fail} fail`); process.exit(fail ? 1 : 0);
}
