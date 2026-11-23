#!/usr/bin/env bash
# 극성 시험 — 시험이 «틀린 순서·빠진 관문» 을 정말 잡는가. 각 변이를 **임시 복사본**에 하나씩 적용하고
#   해당 묶음(TEST_ONLY)만 돌려 FAIL 이 나와야 PASS. 원본(추적 파일)은 읽기만 한다.
#   먼저 변이 없는 복사본으로 같은 묶음이 전부 PASS 인지 본다(기준선) — 기준선이 빨가면 극성은 의미 없음.
# 사용: bash deploy/mec-k8s/tests/polarity.sh [변이 id …]   종료: 0 전부 잡힘 · 1 놓친 변이 있음/기준선 실패 · 9 변이 자리 없음
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; SRC="$(cd "$HERE/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
copy() { rm -rf "$T/c"; mkdir -p "$T/c/deploy"; cp -r "$SRC" "$T/c/deploy/mec-k8s"; rm -rf "$T/c/deploy/mec-k8s/runs" "$T/c/deploy/mec-k8s/build"; }
ids=("$@"); [ ${#ids[@]} -gt 0 ] || mapfile -t ids < <(node "$HERE/polarity-mutations.mjs" --list | cut -f1)
groups=$(node "$HERE/polarity-mutations.mjs" --list | awk -F'\t' -v w=" ${ids[*]} " 'index(w, " "$1" ") {print $2}' | tr ',' '\n' | sort -u | paste -sd, -)
copy
echo "기준선(변이 없음) · 묶음 $groups"
K8S_UNDER_TEST="$T/c/deploy/mec-k8s" TEST_ONLY="$groups" bash "$HERE/k8s-deploy-test.sh" > "$T/base.log" 2>&1; br=$?
tail -1 "$T/base.log"
[ "$br" = 0 ] || { grep FAIL "$T/base.log" | head; echo "기준선 FAIL — 극성 판정 불가"; exit 1; }
caught=0; missed=0
for id in "${ids[@]}"; do
  g=$(node "$HERE/polarity-mutations.mjs" --list | awk -F'\t' -v i="$id" '$1==i {print $2}')
  copy; node "$HERE/polarity-mutations.mjs" "$T/c/deploy/mec-k8s" "$id" > "$T/mut.log" 2>&1 || { cat "$T/mut.log"; exit 9; }
  K8S_UNDER_TEST="$T/c/deploy/mec-k8s" TEST_ONLY="$g" bash "$HERE/k8s-deploy-test.sh" > "$T/$id.log" 2>&1; r=$?
  nf=$(grep -c '^  FAIL' "$T/$id.log")
  if [ "$r" != 0 ] && [ "$nf" -gt 0 ]; then caught=$((caught+1)); echo "  잡힘 $id — 묶음 $g 에서 FAIL $nf: $(grep '^  FAIL' "$T/$id.log" | head -2 | sed 's/^  FAIL //' | cut -c1-70 | paste -sd'|' -)"
  else missed=$((missed+1)); echo "  놓침 $id — 묶음 $g 가 전부 PASS"; fi
done
echo "polarity: 변이 ${#ids[@]} · 잡힘 $caught · 놓침 $missed"
[ "$missed" = 0 ]
