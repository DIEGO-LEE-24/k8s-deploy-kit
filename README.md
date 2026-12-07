# k8s-deploy-kit

| 역할 | 누가 |
|---|---|
| 기능 · 판정 기준(배포 순서 · 멈출 조건) | 저 |
| 실제 클러스터 배포(2026-11-04) | 저 |

상태를 가진 웹 서비스(백엔드 + PostgreSQL + 정적 웹)를 Kubernetes 네임스페이스 하나에 올릴 때 쓰는 배포 도구입니다.
`kubectl` 과 Bash, Node 스크립트로 되어 있고, **순서가 틀리거나 확인이 빠지면 배포가 멈추도록** 만들었습니다.

제가 만든 안전관리 SaaS(SafeLedger)를 외부 기관이 운영하는 Kubernetes(네임스페이스 1개를 배정받아 VPN 으로 접속)에 올리려고 썼고,
2026-11-04 에 이 도구로 첫 배포를 했습니다. 2026-11-26 에 <https://safeledger.kr> 의 `/api/build` 를 조회했을 때 backend 의 `bootedAt` 은 그날(11-04)이었습니다. 2026-12-07 05:15~11:10 에는 5분마다 공개 주소 · www · `/api/build` · 상태 확인을 GET 으로 조회했고 288건 모두 200, `bootedAt` 은 계속 11-04 였습니다(그 사이 backend 재시작 없음 · 이 6시간 말고 전체 기간의 가용률은 재지 않음 · [기록](deploy/mec-k8s/tests/기록/public-watch_20261207_0515/요약.txt)). 2026-12-07 부터는 같은 네 주소를 GitHub Actions 예약 실행(`.github/workflows/public-watch.yml` · 30분마다 · GET 만)으로 계속 확인합니다. 200 아님 · 상태 UP 아님 · 응답 없음이면 실행이 실패로 끝나 GitHub 가 저장소 주인에게 메일로 알리고, backend `bootedAt` 이 바뀌면 요약에 적습니다.

이 저장소에는 배포 도구와 그 시험만 있습니다. 제품 코드와 이미지, 운영 환경의 값(네임스페이스, 레지스트리 주소, 인증서 이름)은 없습니다.
그래서 **실제 클러스터에 그대로 배포해 볼 수는 없고, 시험은 클러스터 없이 돕니다**(아래 "돌려 보기").

## 왜 만들었나

처음 배포 도구는 Docker Compose 용이었습니다. 그런데 배정받은 환경은 호스트 Docker 가 아니라 네임스페이스와 `kubectl` 이었습니다.
Compose 에서 지키던 순서(백업 → 마이그레이션 → 새 판 → 공개)를 Kubernetes 로 옮기면서 세 가지를 정했습니다.

1. **모르는 값으로는 렌더하지 않는다.** 클러스터 운영 쪽이 정해 줄 값은 `UNKNOWN` 으로 두고, 하나라도 남으면 배포용 매니페스트를 만들지 않습니다(`--allow-unknown` 은 미리보기 전용이고, 결과에 적용 금지 표식이 붙습니다).
2. **판정 없이 공개하지 않는다.** Ingress 는 맨 마지막에 붙입니다. 스키마 판정 줄이 없거나 어긋나면 그 전에 멈춥니다.
3. **시험은 클러스터 없이 돈다.** `kubectl` 을 흉내 내는 대역(shim)이 호출 순서를 기록하고, 시험은 그 기록을 봅니다.

## 배포 순서

`deploy/mec-k8s/k8s-deploy.sh` 가 하는 일입니다. 먼저 DB 를 들여다보고(탐지 Job) 새 DB 인지 기존 DB 인지에 따라 순서를 바꿉니다.

```
사전조건(클러스터 쓰기 0): 컨텍스트·권한 확인 → 렌더 → 정적 검사 → server dry-run → 이미지가 전부 @sha256 인지 → Secret 키 이름 → 동시 배포 잠금

기존 DB (표가 있음)                          새 DB (표가 없음)
  백업 Job            실패하면 멈춤             vector 확장 확인
  마이그레이션 Job    옛 판이 도는 동안         backend 올림 · web 은 replicas 0 · Ingress 없음
  backend(새 이미지)                            마이그레이션 Job
  스키마 판정         어긋나면 종료 7           backend 재시작 → 스키마 판정
  web(새 이미지)                                web replicas 늘림

마지막: Ingress → 공개 주소 스모크(실패하면 종료 8) → 배포 이미지 기록
```

- 기존 DB 에서는 **백업이 실패하면 마이그레이션과 backend · web 교체를 시작하지 않습니다.** 마이그레이션이 실패하면 backend 이미지와 설정은 옛 것 그대로입니다.
- 새 DB 에서는 빈 DB 가 공개되지 않도록, 마이그레이션과 스키마 판정이 끝나기 전에는 web 이 0 이고 Ingress 가 없습니다.
- 스모크는 Ingress 를 붙인 뒤에 돕니다. **스모크가 실패해도 자동으로 되돌리지 않습니다.** 종료 8 로 멈추고 `rollback.sh` 명령을 안내합니다.
- 종료코드 9종으로 원인을 나눕니다(`k8s-deploy.sh` 머리말과 같음): `1` 단계 실패(apply · 준비 대기 · Job), `2` 값 · 사용법, `3` 사전조건, `4` 잠금(다른 배포), `5` 마이그레이션 이력 불일치, `6` 기준 지문 불일치, `7` 스키마 판정, `8` 스모크, `9` 상태 모순.

## 무엇이 들어 있나

| 경로 | 하는 일 |
|---|---|
| `deploy/mec-k8s/render.mjs` | 템플릿 + 값 파일 → 매니페스트. `UNKNOWN`, 풀리지 않은 자리표시자, 비밀처럼 생긴 키, `kind: Secret` 이 있으면 거절 |
| `deploy/mec-k8s/templates/` | 설정, PVC, 자체 DB(StatefulSet), backend, web, 백업 CronJob, Ingress 3종(센터 인증서 / cert-manager / 없음), 일회성 Job 4종(탐지, 마이그레이션, 백업, 복원) |
| `deploy/mec-k8s/check-manifests.mjs` | 렌더 결과 정적 검사: 프로브, 자원 상한, 다이제스트, `:latest`, 비밀 리터럴, NodePort/LoadBalancer, 비루트 실행 |
| `deploy/mec-k8s/k8s-deploy.sh` | 위 순서대로 배포 |
| `deploy/mec-k8s/rollback.sh` | `rollout undo`. DB 복원은 확인 값 두 개를 모두 줘야 실행 |
| `deploy/mec-k8s/harbor-push.sh` | 이미지 빌드·푸시 → 다이제스트를 `images.lock` 에 기록. 빌드 산출물의 커밋 표식이 배포할 커밋과 다르면 거절 · web 이미지가 파드 권한에서 기동하지 않으면 푸시 전 거절(종료 7) · web 빌드 베이스 태그는 빌드 직전 다이제스트로 고정해 `WEB_BASE` 로 기록 |
| `deploy/mec-k8s/create-secrets.sh` | env 파일에서 Secret 을 직접 만듦. YAML 에는 비밀이 없음. 빈 값 줄은 거절 |
| `deploy/mec-k8s/ops/` | 파드 안에서 도는 백업, 복원, 탐지 스크립트 |
| `deploy/mec/migrate.mjs` | 마이그레이션 실행기. 적용 이력(파일 sha256, 순서)을 DB 에 남기고 어긋나면 멈춤 |
| `deploy/mec/smoke.mjs` | 배포 뒤 공개 주소 점검 |
| `deploy/mec-k8s/tests/` | 시험(아래) |

더 자세한 설계 결정과 Compose 판에서 고친 결함 20건이 Kubernetes 에서 어떻게 됐는지는 [`deploy/mec-k8s/README.md`](deploy/mec-k8s/README.md) 에 있습니다.

## 돌려 보기

Node 18 이상, Bash, git 이 있으면 됩니다. 클러스터, Docker, 네트워크는 쓰지 않습니다.

```bash
bash deploy/mec-k8s/tests/k8s-deploy-test.sh     # 113개: 순서, 멈춤, 렌더, 비밀, 다이제스트, 되돌리기, 백업·복원, 이미지 푸시, Secret
bash deploy/mec-k8s/tests/polarity.sh            # 변이 15개를 복사본에 하나씩 심고, 시험이 실제로 빨개지는지 확인
node deploy/mec-k8s/lib/yaml-lite.mjs --selftest
```

매니페스트를 미리 보려면(값이 `UNKNOWN` 이라 `--allow-unknown` 이 필요하고, 결과에는 적용 금지 표식이 붙습니다):

```bash
node deploy/mec-k8s/render.mjs --values deploy/mec-k8s/values.example.env --out /tmp/preview --allow-unknown
```

**극성 시험**을 따로 둔 까닭은, 순서를 확인하는 시험은 틀린 순서를 넣어도 통과해 버리기 쉽기 때문입니다.
`polarity.sh` 는 "web 을 먼저 올린다", "마이그레이션 실패를 무시한다" 같은 변이를 임시 복사본에 넣고 해당 시험 묶음이 실패하는지 봅니다.

`harbor-push.sh` 는 배포할 커밋이 저장소에 있는지 확인합니다. 이 저장소에는 제품 커밋이 없어서,
시험은 내용과 시각을 고정한 커밋 하나짜리 저장소를 임시로 만들어 씁니다(`tests/fixtures/make-src-repo.sh`). 값 파일의 `DEPLOY_SHA` 는 그 커밋입니다.

## 실제 배포에서 나온 것

시험이 모두 통과한 상태에서 2026-11-04 첫 배포를 했고, 두 가지가 첫 배포에서 드러났습니다.

1. **web 파드가 CrashLoop.** 11월 4일 배포에 쓴 web 이미지(공식 `caddy:2-alpine` 기반)의 Caddy 실행 파일에는 낮은 포트를 여는 capability 가 붙어 있었습니다(`cap_net_bind_service` · 11월 4일 고친 커밋 c6015fb 의 기술. 그날 빌드가 받은 베이스 다이제스트 기록은 남아 있지 않아, 아래 12월 7일 재현은 당시 태그가 가리키던 2.11.7 로 재구성했습니다).
   `allowPrivilegeEscalation: false` 와 `drop: ALL` 을 건 파드에서는 이 파일 실행 자체가 EPERM 으로 막혔습니다.
   8080 을 비루트로 여니 필요 없는 권한이어서 이미지에서 떼어 냈습니다.
2. **백업이 성공했는데 실패로 보고됨.** 검사 줄 `gzip -dc | grep -q` 에서 grep 이 첫 일치에 끝나면 gzip 이 SIGPIPE 를 받고,
   `pipefail` 이 이를 실패로 올렸습니다. 끝까지 읽는 `grep -c` 로 바꿨습니다.

당시 시험은 `kubectl` 대역으로 배포 순서와 멈춤만 보았습니다. 이미지를 파드와 같은 권한으로 띄워 보거나, 큰 정상 덤프로 백업 검사를 돌려 보는 단계는 없었습니다.
둘 다 배포 전에 잡을 수 있었던 결함입니다.

2026-12-06 두 검사가 추가됐습니다.

- **`O11`** — 이력 표 뒤에 약 3MB 표가 붙은 정상 덤프로 `backup.sh` 를 돌려 PASS 를 요구합니다.
  변이 `M15`(이력 검사를 첫 배포 때의 `grep -q` 로 되돌림)는 O11 에서만 잡히고, 원래 있던 O6(짧은 덤프)으로는 잡히지 않습니다.
- **`tests/web-image-start.sh`** — 이미지를 `40-web.yaml` 과 같은 권한(사용자 65532 · no-new-privileges · capability 전부 제거 · 읽기 전용 루트)으로 띄워
  8080 응답 200 을 요구합니다. 제품 이미지는 이 저장소에 없어서, CI 의 `web-image-start` 작업은 공개 `caddy:2-alpine` 에
  파일 capability 를 붙인 판(기동 실패여야 함)과 뗀 판(200 이어야 함)으로 검사 자체를 확인합니다.

2026-12-07 실제 배포 빌드 문맥으로 다시 확인했습니다(`tests/product-web-rebuild.sh` · 기록 `tests/기록/product-web-rebuild_20261207_062238_base2117/`).

- 문맥: 11월 4일 배포에 쓴 web 빌드 폴더(dist 264개 · 이미지 안 Caddyfile · Dockerfile · DEPLOY_SHA 855b7408). 공개 주소 https://safeledger.kr 에서 dist 264개를 모두 GET 해 sha256(64자 전체)이 하나도 빠짐없이 같음을 확인했습니다(같음 264 · 다름 0 · `live_dist_compare.txt`). 다시 빌드한 이미지의 다이제스트는 배포 이미지와 다릅니다(아래). 제품 파일은 이 저장소에 넣지 않습니다.
- 베이스(재구성): 11월 4일 빌드의 베이스 다이제스트는 기록이 없습니다. Docker Hub 의 푸시 시각으로 그날 `caddy:2-alpine` 이 가리키던 판은 2.11.7-alpine(10월 30일 푸시 · 다음 2.11.8 은 11월 5일)이고, 이 다이제스트로 고정했습니다(`sha256:e70b164d…` · `cap_net_bind_service=ep`). 2.11.8 부터 공식 이미지는 `+p` 로 바뀌었고, 오늘 태그(2.11.9)로는 고치기 전 판도 기동합니다.
- 고치기 전 판(배포 1회차 Dockerfile = `setcap -r` 줄 없음): 컨테이너는 종료 255(`operation not permitted`)로 끝나고 `web-image-start.sh` 는 FAIL(종료 1). k3s v1.37.3 단일 노드에 `40-web.yaml` 의 securityContext · 볼륨 · 프로브와 4회차에 렌더한 ConfigMap 의 Caddyfile 로 띄운 파드는 관찰 시점에 재시작 3회 · 마지막 종료 Error 255 · 로그 `exec /usr/bin/caddy: operation not permitted`(첫 배포 때 파드 로그와 같은 문구).
- 고친 판(4회차 배포 Dockerfile): 검사 PASS · 파드 Ready · 재시작 0 · `/` 응답 200 · 본문 sha256 앞 16자리가 공개 주소 index.html 과 같음(스크립트 `h16` 대조) · 응답 헤더 `X-Frame-Options: DENY`(배포 설정) · 화면 경로도 200(index.html 로 돌림).
- 같은 일을 지금의 `caddy:2-alpine`(2.11.9 · `=p`)으로 하면 고치기 전 판도 기동합니다(기록 `…_062003_base2119/`). 베이스를 태그로 두면 같은 Dockerfile 의 검사 결과가 바뀌므로, 검사는 배포 후보 이미지 자체에 돌려야 합니다. 화면 이미지 Dockerfile(`deploy/mec/build-prebuilt.mjs`)의 베이스는 아직 태그입니다.
- 다시 만든 이미지라 다이제스트는 배포 이미지(비공개 레지스트리)와 다릅니다. 재배포는 하지 않았습니다.

같은 날 이 검사를 배포 절차에 넣었습니다. `harbor-push.sh` 는 web 이미지를 빌드한 뒤 푸시 전에 `web-image-start.sh` 를 돌리고, 실패면 종료 7 로 아무것도 올리지 않습니다.
`tests/harbor-push-web-gate.sh`(실제 docker · 로컬 레지스트리 · 당시 베이스 2.11.7 다이제스트)가 고치기 전 판 → 검사 종료 1을 받은 `harbor-push.sh` 종료 7 · 레지스트리 비어 있음 · images.lock 없음, 고친 판 → 종료 0 · images.lock 의 WEB_DIGEST = 레지스트리 다이제스트를 확인합니다(기록 `tests/기록/harbor-push-web-gate_20261207_062944/` · CI `harbor-push-web-gate` 작업). 실제 센터 배포에서 이 관문을 지난 적은 아직 없습니다.

재현이 베이스 판에 따라 갈린 것(2.11.7 실패 · 2.11.9 기동)은 web 빌드 베이스를 태그(`caddy:2-alpine`)로 받은 탓이기도 합니다. 그래서 `harbor-push.sh` 가 web Dockerfile 의 첫 FROM 이 태그면 빌드 직전에 받아 다이제스트로 풀고, 그 다이제스트로 쓴 사본 Dockerfile 로 빌드한 뒤 `images.lock` 에 `WEB_BASE=<태그>@sha256:…` 로 남기게 했습니다(이미 다이제스트면 그대로 기록). 관문 시험에 두 경우를 더해 8개 모두 통과했습니다(기록 `tests/기록/harbor-push-web-gate_20261207_073228/` · `images.lock.tag` · `web.Dockerfile.tag.pinned`). 이것도 실제 센터 배포에서 쓴 적은 아직 없습니다.

## 한계

- **Terraform 과 ArgoCD 를 쓰지 않았습니다.** 네임스페이스 하나를 배정받는 환경이라 클러스터 밖 자원을 만들 일이 없었고,
  배포는 사람이 VPN 안에서 스크립트를 실행하는 방식입니다. Git 변경이 자동으로 클러스터에 반영되는 구조(GitOps)는 아닙니다.
- 템플릿은 Helm 이나 Kustomize 가 아니라 자체 치환기(`render.mjs`)입니다. 거절 규칙을 넣으려고 그렇게 했는데,
  같은 일을 표준 도구로 할 수 있는지는 비교해 보지 않았습니다.
- backend 는 `replicas: 1` 에 `Recreate` 입니다. 앱 안의 예약 작업이 두 파드에서 동시에 돌면 안 돼서 그렇고, 재배포 중에는 서비스가 끊깁니다(사용자 쪽에서 본 중단 시간은 재지 않았습니다).
- 스모크 실패 뒤 자동 롤백이 없습니다. 감시와 알림도 이 도구 범위 밖입니다(클러스터 운영 쪽 모니터링에 맡겼습니다).
- GPU 워크로드는 다루지 않습니다(`GPU_ENABLED=false` 만 허용). 자체 DB 의 고가용성도 없습니다.
- 운영 클러스터는 하나에서만 써 봤습니다(ingress-nginx, cert-manager). 다른 Ingress 컨트롤러나 PodSecurity 수준에서는 확인하지 않았습니다.

## 표기

스크립트와 주석은 한국어입니다. 디렉터리 이름 `mec` 는 원래 저장소에서 쓰던 이름이고,
원래 저장소의 경로를 그대로 둬서 스크립트 사이의 상대 경로가 바뀌지 않게 했습니다. 자원 이름의 `sl-` 은 제품 이름의 줄임입니다.
