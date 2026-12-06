# 배포 패키지 상세(설계 결정 · 값 · 한계)

> 이 문서는 원래 저장소에서 쓰던 운영 문서입니다. 본문이 가리키는 Compose 키트(`deploy/mec` 의 `deploy.sh` · `FIRST_DEPLOY.md` 등)와 제품 빌드 스크립트는 이 공개 저장소에 없습니다.
> 상태: 2026-11-02 대역 시험만 통과한 상태로 작성 → 2026-11-04 실제 클러스터 첫 배포(그때 나온 결함 2건은 루트 README).
> 배포 대상 = **네임스페이스 하나 + 이미지 레지스트리 + kubectl(VPN)** — 호스트 docker 가 아니라서 `deploy/mec`(Compose 키트)를 그대로 못 쓴다
> (`deploy/mec/FIRST_DEPLOY.md` 맨 위). 이 폴더는 그 키트의 **안전 순서를 kubectl 로 옮긴 것**이고 `deploy/mec` 는 손대지 않았다
> (`deploy/mec/migrate.mjs`·`smoke.mjs`·`migration-expected-errors.txt` 를 그대로 재사용).

## 0. 무엇이 어디에

| 파일 | 하는 일 |
|---|---|
| `values.example.env` | 환경 값 전부(비밀 없음). `UNKNOWN` = 센터 확인 전. 복사 → `values.env`(gitignore) |
| `render.mjs` | 템플릿 → 매니페스트. **UNKNOWN·미해결 자리표시자·형식 오류·비밀 키·kind Secret 이면 거절(종료 3)**. `--allow-unknown` = 미리보기(PREVIEW 표식 · apply 금지) |
| `templates/` | `00-config`(앱 설정·Caddyfile) · `10-storage`(백업·스킬 PVC) · `20-db-selfhosted`(DB_MODE=selfhosted 일 때만) · `30-backend` · `40-web` · `50-anchor`(ANCHOR_ENABLED=true 일 때만) · `60-backup-cronjob` · `90-ingress-{center,certmanager,none}`(TLS_MODE 로 하나) · `jobs/{probe,migrate,backup,restore}` |
| `check-manifests.mjs` | 렌더 결과 정적 검사(프로브·자원·다이제스트·:latest·비밀·Service 노출·backend 1개 Recreate·비루트) |
| `create-secrets.sh` | env 파일 → `kubectl create secret generic --from-env-file`(Secret `sl-app`·`sl-db`). YAML 에 비밀 0 |
| `harbor-push.sh` | 이미지 빌드·푸시 → 다이제스트 → `images.lock`. jar 스탬프 rev ≠ 6710be01 이면 5 · 데모 흔적이면 6 · web 이미지가 파드 권한(65532 · capability 제거 · no-new-privileges)에서 기동 안 하면 푸시 전 7 · web 베이스 태그는 빌드 직전 다이제스트로 고정 → lock `WEB_BASE` |
| `k8s-deploy.sh` | 배포(아래 2절 순서) |
| `rollback.sh` | `rollout undo`(backend·web). DB 복원은 `SL_CONFIRM_DB_RESTORE=yes` + `--confirm-namespace` 둘 다 있을 때만 |
| `status.sh` | 상태(쓰기 없음) · 배포 이미지 ↔ lock · 공개 헬스 · 로그 명령 |
| `stage-ops-context.mjs` · `docker/Dockerfile.ops` · `ops/*.sh` | ops 이미지(node+bash+psql17 + migrate.mjs + V*.sql + 백업·복원·탐지 스크립트) |
| `tests/` | `k8s-deploy-test.sh`(kubectl 대역 · 순서·멈춤) · `polarity.sh`(틀린 순서를 임시 복사본에 심어 시험이 잡는지) |

## 1. 절차(센터 값이 온 뒤)

```bash
# ① 값: UNKNOWN 을 전부 채운다(3절 표). 미리보기는 언제든:
cp deploy/mec-k8s/values.example.env deploy/mec-k8s/values.env
node deploy/mec-k8s/render.mjs --values deploy/mec-k8s/values.env --out /tmp/sl-preview --allow-unknown
# ② 산출물: 스탬프된 jar(scripts/stamp-and-package.sh · rev=6710be01 dirty=false) + 운영 화면 번들
node deploy/mec/build-prebuilt.mjs --jar <stamped.jar> --frontend <node_modules 있는 frontend>
# ③ Harbor: 사람이 docker login(--password-stdin) → 빌드·푸시·다이제스트 → images.lock
bash deploy/mec-k8s/harbor-push.sh --dry-run          # 검사만
bash deploy/mec-k8s/harbor-push.sh [--mirror-db timescale/timescaledb-ha@sha256:…] [--ops-base node@sha256:…]
# ④ 비밀: 앱 env(= compose 의 deploy/.env 와 같은 파일) → Secret
node deploy/mec/make-env.mjs ~/sl-mec-app.env <PUBLIC_HOST>          # 화면에 값 안 나옴 · 600
bash deploy/mec-k8s/create-secrets.sh --app-env ~/sl-mec-app.env --selfhosted      # 자체 DB
bash deploy/mec-k8s/create-secrets.sh --app-env ~/sl-mec-app.env --db-env ~/sl-mec-db.env   # 관리형 DB
#    + 이미지 받기 Secret(docker-registry)은 사람이 — 출력되는 명령 참고
# ⑤ 배포
SL_K8S_APP_ENV=~/sl-mec-app.env bash deploy/mec-k8s/k8s-deploy.sh
bash deploy/mec-k8s/status.sh
```

종료코드: `0` PASS · `1` 단계 실패 · `2` 값/사용법 · `3` 사전조건 · `4` 잠금(다른 배포·마이그레이션 잠금) · `5` 이력≠파일 · `6` 기준 지문 불일치 · `7` `[schema-parity]` 불일치/못 찾음 · `8` 스모크 · `9` 상태 모순.
실행 기록 = `deploy/mec-k8s/runs/<회차>/`(렌더 결과·Job 로그·deployed-images.txt · gitignore).

## 2. 순서 보장(deploy/mec/deploy.sh 와 같은 뜻)

**0) 사전조건 — 클러스터 쓰기 0**: kubectl·컨텍스트(`--context` 를 모든 호출에 고정)·네임스페이스·`auth can-i` · 렌더(UNKNOWN 0)·정적 검사 · `apply --dry-run=server` · 이미지 전부 `@sha256:` · `DEPLOY_SHA` 앞 8자 = 6710be01 = `images.lock` · TLS_MODE ≠ none · Secret 키 이름(값은 안 읽음) · 동시 배포 잠금(ConfigMap `sl-deploy-lock`).

| 단계 | 기존 DB(public 표 > 0) | 새 DB(public 표 0) |
|---|---|---|
| 1 | 자체 DB 면 StatefulSet 이 **있으면 손대지 않음**(백업 전 DB 재시작 금지) | 없으면 만들고 준비 대기 |
| 2 | 탐지 Job(`probe`) → 모드 결정 | 같음 · 표 0 인데 이력 표 있음/Ingress 있음 = 종료 9 |
| 3 | **백업 Job 먼저**(실패 = 멈춤) | vector 확장 확인(없으면 생성 시도 · 권한 없으면 멈춤) |
| 4 | **마이그레이션 Job(existing)** — 새 backend·설정을 apply 하기 **전**. 실패(1·4·5·6) = 멈춤 · 옛 판 그대로 | 설정·backend apply · **web 은 replicas 0** · **Ingress 없음** → backend 준비 |
| 5 | 설정·backend(새 이미지) → 롤아웃 → `[schema-parity]` 판정 | **마이그레이션 Job(fresh)** |
| 6 | web(새 이미지) | backend 재시작 → `[schema-parity]` 판정 |
| 7 | — | web replicas 를 값으로 늘림 |
| 끝 | **Ingress apply(마지막)** → 스모크(`deploy/mec/smoke.mjs` · 공개 주소 · `--sha` 40자) → 배포 이미지 기록 | 같음 |

- `[schema-parity]` 줄에 ⚠·⛔·«못 잼» 이 있거나 **줄이 없으면** 멈춘다(종료 7). compose 는 «없음» 을 INFO 로 넘겼는데, 여기선 판정 없이 공개하지 않는다.
- 기존 DB 는 재시작을 따로 하지 않는다 — 배포마다 backend 파드 주석(`safeledger.kr/deploy-run`)이 바뀌어 **정확히 한 번** 새 파드가 뜨고, 그 파드의 기동 로그(마이그레이션 뒤)로 판정한다.
- backend 는 replicas 1 · `Recreate` 고정: 앱 안 `@Scheduled`(자정 롤오버·배경 작업·개인정보 파기)와 `ddl-auto:update` 가 두 파드에서 동시에 돌면 안 된다. 재배포 중 서비스 중단이 생긴다(사용자 쪽 중단 시간은 재지 않음).
- 마이그레이션 Job 은 `backoffLimit: 0` — 자동 재시도 없음(원인 확인 전 다시 돌리지 않는다). `migrate.mjs` 의 advisory lock 이 동시 실행을 막는다.
- 실패 시 안내: 앱을 이미 바꿨으면 `rollback.sh`, 기존 DB 면 배포 전 백업 이름과 `--with-db` 명령까지 출력.

## 3. UNKNOWN — 클러스터 운영 쪽에 확인해서 채울 값

| 값 | 왜 필요한가 |
|---|---|
| `NAMESPACE` · `KUBE_CONTEXT` · kubeconfig · VPN 계정 | 어디에 배포하나 |
| `REGISTRY`(Harbor 호스트/프로젝트) · 로봇 계정 · `IMAGE_PULL_SECRET_NAME` | 이미지 받기 |
| Docker Hub 접근 가능 여부 | 안 되면 timescaledb-ha·node·caddy 베이스를 Harbor 로 미러(`--mirror-db`) |
| 노드 아키텍처 | 우리 이미지 = amd64. 클러스터에 ARM 노드가 섞여 있으면 `nodeSelector kubernetes.io/arch` 로 묶음 |
| `STORAGE_CLASS` · `DB_PVC_SIZE` · `BACKUP_PVC_SIZE` · 볼륨 스냅숏 제공 여부 | PVC |
| `INGRESS_CLASS`(ingress-nginx 인가?) · 본문 상한 주석이 먹는가 | 지식베이스 업로드 32MB · 문서 생성 대기 300초 |
| `PUBLIC_HOST` · `PUBLIC_HOST_ALIASES` · 공인 IP/DNS · 외부 공개 신청 | 공개 주소(별칭도 같은 인증서·같은 web) |
| `TLS_MODE`(center / cert-manager / none) · `TLS_SECRET_NAME` · `CERT_ISSUER` · 사설 CA 여부(`SMOKE_TLS`) | TLS 는 Ingress 에서 끝난다 |
| `INGRESS_TRUSTED_CIDRS`(Ingress 컨트롤러 파드 대역) | 틀리면 전 사용자가 한 IP → 로그인 속도 제한이 전원에게 |
| `DB_MODE` — **관리형 PostgreSQL 17 + pgvector 제공 여부**(있으면 우선) · `DB_SSLMODE` · CREATE DATABASE/RENAME 권한 | 관리형이면 백업·HA 를 센터가 · 복원 훈련 방식이 달라짐 |
| 자원(`*_CPU_*`·`*_MEM_*`) · ResourceQuota/LimitRange | 지금은 자리 표시 |
| K8s 버전(CronJob `timeZone` = 1.27+) · PodSecurity 수준(restricted?) | 거절되면 템플릿 수정 |
| GPU | **범위 밖**(`GPU_ENABLED=false` 만 허용) — 사진 AI 보조판정 503(fail-closed) · 의미검색 키워드 폴백 |
| `ANCHOR_ENABLED` | 앵커 사이드카(분리 저장소) 쓸지 |
| 외부 감시·알림 | compose 의 cron 감시(ops-tick)는 옮기지 않았다 |

## 4. 설계 결정

- **관리형 우선**: DB = 센터 관리형 PostgreSQL(17+pgvector)이 있으면 `DB_MODE=external`(백업·HA·패치를 센터가). 없을 때만 `selfhosted` StatefulSet(compose 와 같은 `timescale/timescaledb-ha:pg17` · 다이제스트 고정 · initdb 로 vector 확장). 인증서·입구·모니터링도 센터 것을 쓴다.
- **TLS = Ingress**. web(Caddy)은 HTTP 전용 `:8080`(비루트 실행 — 지시의 `DOMAIN=":80"` 대신 8080 을 쓴 이유: 80 은 비루트로 못 연다). Caddyfile 은 이미지에 구운 것(자동 HTTPS)을 쓰지 않고 ConfigMap `sl-web-caddy` 로 덮는다 — 보안 헤더 5종·`/api` 32MB·SPA 폴백·`sw.js` no-cache 는 `deploy/Caddyfile` 과 같다(시험 S9 가 대조). 다른 점은 클라이언트 IP: Ingress 가 준 `X-Forwarded-For` 를 `INGRESS_TRUSTED_CIDRS` 에서만 믿는다(`trusted_proxies_strict`).
- **비밀**: YAML·values·lock 에 없음(render 가 비밀 이름 키를 거절 · 정적 검사가 `kind: Secret`·리터럴 비밀 env 를 거절). Secret 은 `create-secrets.sh` 가 env 파일에서 직접. **빈 값 줄은 거절**(빈 문자열도 «설정» — `APP_LLM_ROUTE=` 면 서버가 안 뜬다 · A-1086). `--from-env-file` 은 따옴표를 벗기지 않는다 — 값을 따옴표로 감싸지 말 것(make-env.mjs 는 안 감싼다).
- **이미지 = 다이제스트만**. 태그(앞 8자)는 사람이 읽는 이름일 뿐. `images.lock` 이 유일한 출처이고 값 파일과 어긋나면 렌더 거절.
- **ops 이미지 하나**로 탐지·마이그레이션·백업·복원(Job). `migrate.mjs` 는 고치지 않고 `--psql 'psql -h "$DB_HOST" …'` + `PGPASSWORD`(Secret) 로 실행 — 접속 값이 YAML·출력에 안 남는다.
- **백업**: CronJob(KST 03:00 · `concurrencyPolicy: Forbid`) + 배포 전·되돌리기 전 일회 Job. `pg_dump --no-owner --no-privileges`(모든 스키마 = `mec_ops.schema_history` 포함 · 이력 표가 DB 에 있는데 덤프에 없으면 FAIL) → gzip → `gzip -t` → COPY ≥ 1 → sha256(상대 이름) → 600 → 보존 일수 지난 것 삭제(방금 것 제외).

## 5. compose 감사 수리(F-1 ~ F-20) ↔ K8s

| F | compose 수리 | K8s 에서 |
|---|---|---|
| F-1 TLS internal 이 Caddy 에 안 감 | Caddyfile 스니펫 | **해당 없음** — TLS 는 Ingress(`TLS_MODE`). Caddy 는 HTTP 전용 ConfigMap |
| F-2 빌드 rev = 체크아웃 HEAD | 스탬프 rev=DEPLOY_SHA · dirty 멈춤 | `harbor-push.sh`: jar 스탬프 rev=6710be01·dirty=false · 이미지 라벨 revision=DEPLOY_SHA · `stage-ops-context` 가 마이그레이션 = DEPLOY_SHA 확인 · 스모크 `--sha` |
| F-3 ss 포트 검사 | — | **해당 없음** — 호스트 포트 없음(Service = ClusterIP · 정적 검사가 NodePort/LoadBalancer 거절) |
| F-4 cron PATH · F-16 crontab 환경 번짐 | 틱 줄 안 PATH | 백업 = CronJob(K8s 스케줄러) · 호스트 cron 없음 |
| F-5 감시 조용한 사망 | cron.log · last-tick | **옮기지 않음** — `status.sh` 는 손으로. 백업 Job 실패 알림·외부 감시 = 센터 모니터링(UNKNOWN) |
| F-6 status 무한 대기 | timeout | `status.sh` 공개 헬스 20초 상한 · Job 대기 `SL_K8S_JOB_TIMEOUT` · 롤아웃 `SL_K8S_ROLLOUT_TIMEOUT` |
| F-7 재배포 RAM 게이트 | MemAvailable+사용량 | requests/limits + 스케줄러(쿼터 부족이면 롤아웃 시간 초과로 멈춤) |
| F-8 :prev 덮어쓰기 | :good/:prev | Deployment 리비전(`revisionHistoryLimit 5`) + `rollout undo` · 다이제스트 기록(`images.lock` · `runs/*/deployed-images.txt`) |
| F-9 env 전용 스위치 | mec.conf 에만 | `values.env` 한 곳 · 모르는 키 거절. `SL_K8S_*` 환경변수는 경로·시험 대역뿐(배포 내용은 안 바꿈) |
| F-10 node INFO | node ≥ 18 FAIL | node·kubectl 없으면 종료 3 |
| F-11 DB 정지 시 백업 생략 | 볼륨 있으면 띄워 백업 | 탐지 Job 이 늘 DB 에 붙어 본다 · 자체 DB StatefulSet 은 재적용 안 함 · 기존 DB 면 백업 실패 = 멈춤 |
| F-12 마이그레이션 매번 재실행 | migrate.mjs(이력) | **같은 migrate.mjs** 를 Job 으로 · 종료 4/5/6 그대로 배포 종료코드 |
| F-13 덤프 권한 | umask 077 · 600 | `ops/backup.sh` 같음 · PVC 는 네임스페이스 안에서만 |
| F-14 schema-parity 미판정 | ⚠/⛔/못 잼 멈춤 | 같음 + **줄이 없어도 멈춤** |
| F-15 `#` 잘림 | 공백 뒤 `#` 만 주석 | `render.mjs parseEnvFile` 같은 규칙 |
| F-17 디스크 | DockerRootDir df | PVC 크기 · StorageClass 쿼터(UNKNOWN) |
| F-18 배포 중 거짓 알림 | maintenance 표식 | ConfigMap `sl-deploy-lock`(동시 배포 거절 겸 · 성공·실패 모두 해제) |
| F-19 일회성 컨테이너 | 라벨 필터 | `status.sh` 라벨 셀렉터 · Job 파드(Succeeded)는 준비 판정에서 제외 |
| F-20 경로 공백 | 처음에 FAIL | 파드 안 경로 고정(`/opt/sl`) · 운영자 PC 쪽 인자는 따옴표 |

## 6. 옮기지 않은 것 · 한계

- **doc(HWPX·PDF)·MCP 4종·ollama** 사이드카 — compose 축소 프로필과 같이 비활성(`APP_DOC_URL`·`APP_MCP_SERVERS` 빈 값). 필요하면 별도 작업.
- **앵커·스킬 볼륨 백업(compose vol-backup)** — 미구현. 앵커 PVC 는 RWO 라 백업 Job 이 같은 노드에 붙어야 한다 → 센터 볼륨 스냅숏으로 할지 결정 필요. ⚠ 앵커를 앱 DB 로 되만들지 말 것(분리 저장소라서 의미가 있다).
- **이 PC 에서 안 해 본 것**: 실제 클러스터 apply·이미지 빌드(apk `postgresql17-client` 이름 포함)·Caddy `trusted_proxies_strict` 구문 검증(`caddy validate`)·backend 비루트(uid 10001) 기동·timescaledb-ha 비루트(uid 1000) + PVC 하위 PGDATA·CronJob `timeZone`·관리형 DB 의 CREATE DATABASE 권한. 첫 배포에서 하나씩 확인.
- 프로브: 공개(permitAll)인 `/api/actuator/health` 만 쓴다(`/liveness` 하위 경로는 인증에 막힘). health 에 DB 상태가 들어 있어 DB 장애가 2분 넘으면 liveness 가 backend 를 재시작한다.

## 7. 로그

```bash
kubectl --context <ctx> -n <ns> logs deploy/sl-backend --since=1h | tail -200
kubectl --context <ctx> -n <ns> logs deploy/sl-backend | grep schema-parity
kubectl --context <ctx> -n <ns> logs deploy/sl-web --since=1h
kubectl --context <ctx> -n <ns> get jobs -l app.kubernetes.io/part-of=safeledger
kubectl --context <ctx> -n <ns> logs job/<sl-migrate-…|sl-backup-…|sl-restore-…|sl-probe-…>
kubectl --context <ctx> -n <ns> get events --sort-by=.lastTimestamp | tail -30
```
복원 훈련(운영 DB 무변경 · 새 DB 에 복원 · 표·행 수·이력 대조): `render.mjs --job restore --set RESTORE_MODE=drill --set RESTORE_FILE=<backup-….sql.gz> --set RESTORE_CONFIRM=no --set JOB_NAME=sl-restore-drill-<날짜>` → `kubectl apply -f` → 로그.

## 8. 시험

```bash
bash deploy/mec-k8s/tests/k8s-deploy-test.sh      # 순서·멈춤·렌더·비밀·다이제스트·되돌리기·ops·harbor-push·create-secrets (약 4분)
bash deploy/mec-k8s/tests/polarity.sh             # 변이 15개를 임시 복사본에 하나씩 → 해당 묶음이 FAIL 해야 PASS
node deploy/mec-k8s/lib/yaml-lite.mjs --selftest
```
