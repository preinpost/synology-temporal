# synology-temporal

[English](README.md)

> **비공식 커뮤니티 패키지이며 Temporal Technologies, Litestream, Synology와 관련이 없습니다.**
> Synology, SynoCommunity, Temporal Technologies, Litestream 중 어느 쪽에서도 제공하거나 지원하지 않습니다.

[Temporal](https://temporal.io/)(지속 실행 플랫폼: `temporal-server`, 웹 UI `ui-server`, `temporal` CLI, `tdbg`, `temporal-sql-tool`, 선택형 `litestream` SQLite 실시간 백업)을 Synology DSM 7.1 이상에서 **Docker 없이** 네이티브 패키지로 실행하기 위한 **비공식** DSM 패키지(SPK)입니다.

- 소스를 크로스 컴파일하지 않고, upstream GitHub Releases에서 배포하는 **공식 `CGO_ENABLED=0` 정적 Linux 바이너리**를 수정 없이 패키징합니다. 모든 다운로드 파일은 `cross/*/digests`(SHA1/SHA256/MD5)로 검증됩니다.
- 패키징은 [spksrc](https://github.com/SynoCommunity/spksrc) 프레임워크(고정 git submodule + 오버레이 복사 방식)를 사용하며, [synology-rustfs](https://github.com/preinpost/synology-rustfs)의 구조를 따랐습니다.
- 각 upstream 프로젝트의 라이선스 파일이 SPK 내 `/var/packages/temporal/target/share/doc/temporal/`(`LICENSE`, `LICENSE-ui-server`, `LICENSE-cli`, `LICENSE-litestream`)에 함께 포함됩니다.

| 구성 요소 | 버전 | 라이선스 | 포함 바이너리 |
|---|---|---|---|
| [temporalio/temporal](https://github.com/temporalio/temporal) | 1.33.0 | MIT | `temporal-server`, `temporal-sql-tool`, `tdbg` |
| [temporalio/ui-server](https://github.com/temporalio/ui-server) | 2.61.0 | MIT | `ui-server` |
| [temporalio/cli](https://github.com/temporalio/cli) | 1.11.0 | MIT | `temporal` |
| [benbjohnson/litestream](https://github.com/benbjohnson/litestream) | 0.5.21 | Apache-2.0 | `litestream` |

| 항목 | 값 |
|---|---|
| 최소 DSM | 7.1 (`os_min_ver="7.1-42661"`) |
| 지원 아키텍처 | `x64`(Intel/AMD 64비트), `aarch64`(ARMv8: rtd1296, rtd1619b, armada37xx) |
| 서비스 계정 | `sc-temporal` (DSM 7 패키지 전용 사용자) |
| CLI 심볼릭 링크 (`/usr/local/bin`) | `temporal`, `tdbg`, `temporal-sql-tool`, `litestream`, `temporal-litestream-test`, `temporal-token` |

## 아키텍처

단일 POSIX 런처(`bin/temporal-launcher.sh`, `sc-temporal` 계정으로 실행)가 전체 스택을 관리합니다.

1. **업그레이드 안전한 SQLite 스키마 마이그레이션**: 위저드에서 고른 공유 폴더(`${SHARE_PATH}`)에 두 개의 WAL 모드 SQLite 데이터베이스를 분리 저장합니다.
   - `${SHARE_PATH}/temporal.db` (실행 / 기본 저장소)
   - `${SHARE_PATH}/temporal_visibility.db` (가시성 저장소)
   - 최초 실행 시 패키지에 포함된 upstream `schema/sqlite/v3/` 스키마로 두 DB를 초기화하고 `schema_version`을 기록합니다.
   - 재시작 또는 Temporal 업그레이드 시 `temporal-sql-tool update-schema`를 멱등(idempotent)하게 실행하여 버전별 마이그레이션(`versioned/`)을 안전하게 적용합니다(`connectAttributes.setup: true`에만 의존하지 않습니다).
2. **런타임 설정 생성**: `${SYNOPKG_PKGVAR}/environment-variables`와 `SHARE_PATH`로부터 `${SYNOPKG_PKGVAR}/run/temporal.yaml` 및 `ui-server.yaml`을 생성합니다(또는 `TEMPORAL_CUSTOM_CONFIG` / `TEMPORAL_UI_CUSTOM_CONFIG`로 사용자 정의 YAML 사용 가능).
   - Frontend는 `0.0.0.0`(gRPC `7233`, HTTP `7243`)에 바인딩하고, 단일 노드 내부 서비스(`matching`, `history`, `worker`, membership)는 `127.0.0.1`에 유지합니다.
   - `TEMPORAL_AUTH_MODE=jwt`일 때는 `--allow-no-auth` 없이 Temporal 기본(`default`) JWT authorizer/claimMapper로 기동하며, 루프백 전용 `internal-frontend`(`127.0.0.1:7236`, membership `6936`)를 함께 열어 부트스트랩과 웹 UI가 API 키 없이 로컬에서 정상 동작합니다.
3. **`default` 네임스페이스 자동 생성**: `temporal-server` 시작 후 gRPC 준비 상태(`temporal operator cluster health`)를 확인하고 `default` 네임스페이스가 없으면 자동 생성합니다(기본 보존 기간 `72h`, 재시작 시 멱등).
4. **웹 UI**: `ui-server`를 `0.0.0.0:8233`에서 실행해 `127.0.0.1:7233`(또는 `TEMPORAL_AUTH_MODE=jwt` 및 `TEMPORAL_UI_USE_INTERNAL_FRONTEND=true`일 때 `127.0.0.1:7236` 루프백 `internal-frontend`)으로 연결합니다.
5. **선택형 Litestream 백업**: `LITESTREAM_ENABLED=true`일 때만 격리된 서브셸에서 `litestream replicate`를 실행합니다. 자격 증명은 `${SYNOPKG_PKGVAR}/litestream.env`(또는 권한 600 키 파일)에서만 읽어 `temporal-server`나 `ui-server` 환경변수로 노출되지 않습니다.
6. **프로세스 감시 및 정상 종료**: 핵심 자식 프로세스가 예기치 않게 종료되면 나머지도 정리한 뒤 비정상 종료 코드를 반환해 DSM이 중지 상태로 인식합니다. `SIGTERM`/`SIGINT` 수신 시 `ui-server` → `temporal-server` → `litestream` 역순으로 종료해 마지막 SQLite WAL 프레임까지 안전하게 복제합니다.

## 설치 (수동 설치)

> ⚠️ **신뢰 수준 경고**
> 이 SPK는 Synology 패키지 센터 공식 패키지가 아니며 서명되어 있지 않습니다. 저장소의 소스(`spk/temporal/src/service-setup.sh`, `spk/temporal/src/temporal-launcher.sh`, 위저드)를 검토했거나 직접 빌드한 SPK만 설치하세요. 서비스는 root가 아닌 `sc-temporal` 계정으로 실행됩니다.

1. 제어판 → 정보 센터 또는 SSH(`uname -m`)로 NAS 아키텍처를 확인합니다(`x86_64` → `x64`, `aarch64` → `aarch64`).
2. [Releases 페이지](https://github.com/preinpost/synology-temporal/releases)(또는 직접 빌드한 `dist/`)에서 맞는 SPK를 받습니다.
   - `temporal_x64-7.1_<ver>-<rev>.spk`
   - `temporal_aarch64-7.1_<ver>-<rev>.spk`
   - 설치 전 [다운로드 검증](#다운로드-검증)을 권장합니다.
3. DSM **패키지 센터 → 수동 설치**에서 SPK를 선택합니다.
4. 설치 위저드에서 다음을 설정합니다:
   - **데이터 공유 폴더** 이름을 입력합니다(기본값 `temporal`).
     - 공유 폴더가 없으면 패키지 설치 볼륨에 자동 생성되고 `sc-temporal`에 읽기/쓰기 권한이 부여됩니다.
     - 다른 볼륨을 쓰려면 제어판에서 공유 폴더를 먼저 만든 뒤 그 이름을 입력하세요.
   - 선택적으로 **Enable JWT API key authentication for gRPC/HTTP**을 체크하면 SSH 없이 RS256 Bearer JWT 인증을 활성화하고 초기 `temporal-api-key.txt`를 공유 폴더로 바로 발급받을 수 있습니다.
   - 선택적으로 **Enable Litestream continuous S3 backup (optional)** 체크박스를 켜면 S3 호환 저장소(로컬 Synology RustFS, Cloudflare R2, AWS S3 등) 실시간 백업을 설정할 수 있습니다. 체크하지 않은 단계는 자동으로 건너뜁니다.
5. 설치 후 DSM 메인 메뉴의 **Temporal** 아이콘을 클릭하거나 `http://<NAS>:8233/`으로 접속합니다.

## 포트

| 포트 | 용도 | 설정 변수 |
|---|---|---|
| `7233/tcp` | Temporal gRPC Frontend | `TEMPORAL_GRPC_PORT=7233` |
| `7243/tcp` | Temporal HTTP API | `TEMPORAL_HTTP_PORT=7243` |
| `8233/tcp` | Temporal 웹 UI | `TEMPORAL_UI_PORT=8233` |

세 포트 모두 DSM 방화벽 서비스 목록(`spk/temporal/src/temporal.sc`)에 등록됩니다.

동작 확인 예시:

```sh
temporal operator cluster health --address <NAS>:7233
temporal operator namespace list --address <NAS>:7233
curl -s http://<NAS>:7243/api/v1/namespaces/default
```

## 설정

사용자 설정 파일은 `/var/packages/temporal/var/environment-variables`입니다(`KEY=VALUE` 형식, 셸 확장 없음). 수정 후 패키지를 재시작하세요.

- **동적 설정**: `/var/packages/temporal/var/dynamicconfig.yaml` (재시작 없이 10초마다 자동 반영)
- **주의**: `temporal.db` 초기화 이후에는 `TEMPORAL_HISTORY_SHARDS` 값을 변경하지 마세요.
- **재설치 후 권한 문제**: 패키지 재설치로 `sc-temporal` UID가 바뀌어 기존 공유 폴더에 쓰기 실패 시 서비스 로그에 `ERROR:`와 해결 방법(제어판 → 공유 폴더 → 권한 → 시스템 내부 사용자 `sc-temporal` 읽기/쓰기 → 하위 폴더 및 파일에 적용)이 기록됩니다.
- **로그**:
  - 서비스 로그: `/var/packages/temporal/var/temporal.log`
  - 설치 로그: `/var/log/packages/temporal.log`

## 선택형 JWT API 키 인증 (SSH 없이 설정)

JWT 인증은 LAN 환경에서 바로 쓸 수 있도록 **기본 비활성화**(`TEMPORAL_AUTH_MODE=none`)되어 있으며, 설치/업그레이드 위저드를 통해 **SSH 없이** 언제든 활성화, 키 순환(회전), 비활성화할 수 있습니다.

### DSM File Station으로 API 키 발급 및 확인 (SSH 불필요)

1. 최초 설치 시 또는 언제든 **패키지 센터 → 수동 설치**로 같은 SPK를 재설치(업그레이드 위저드)하여 1단계에서 **Enable JWT API key authentication for gRPC/HTTP**을 체크합니다.
2. 2단계(**JWT API key authentication**)에서 옵션을 선택합니다:
   - **API key lifetime**: 기본 `365d` (`<숫자>[dhms]` 형식, 예: `30d`, `365d`, `3650d`, `24h`).
   - **Permission scope**:
     - `Default namespace admin (default:admin)` *(권장)* — `default` 네임스페이스 전체 권한.
     - `Full cluster admin (temporal-system:admin)` — 모든 네임스페이스 및 클러스터 운영 API 전체 권한.
   - **External JWKS URL (optional)**: 비워 두면 NAS의 `/var/packages/temporal/var/jwt/`에 로컬 RSA-2048 서명 키(`private-key.pem` 권한 `0600`, `sc-temporal` 소유, `jwks.json`, `kid`)가 자동 생성됩니다.
3. **DSM File Station**에서 선택한 공유 폴더(기본 `temporal`)를 열어 `temporal-api-key.txt`를 확인합니다.
4. JWT 토큰을 워커/클라이언트의 `TEMPORAL_API_KEY`로 복사한 뒤 **File Station에서 `temporal-api-key.txt`를 삭제**하세요.
   - `temporal-api-key.txt`를 삭제해도 토큰은 폐기되지 않습니다.
   - 이후 일반 업그레이드 시에는 기존 서명 키가 유지되며 삭제한 `temporal-api-key.txt`를 다시 생성하지 않습니다.

### 키 순환(회전) 및 기존 토큰 폐기 (SSH 불필요)

기존 토큰을 모두 폐기하고 새 토큰을 발급하려면:

1. **패키지 센터 → 수동 설치**로 같은 SPK를 재설치(업그레이드 위저드)합니다.
2. **Enable JWT API key authentication**을 체크된 상태로 유지합니다.
3. 2단계에서 **Rotate signing key and issue a new temporal-api-key.txt (revokes all existing tokens)**을 체크합니다.
4. File Station의 새 `temporal-api-key.txt`에서 토큰을 복사하고 파일을 삭제합니다. 이전 키로 서명된 모든 토큰은 즉시 거부(`PermissionDenied` / `403`)됩니다.

업그레이드 시 **Enable JWT API key authentication** 체크를 해제하면 `/var/packages/temporal/var/jwt/`의 키를 삭제하지 않고 `TEMPORAL_AUTH_MODE=none`으로만 전환되므로 나중에 안전하게 다시 켤 수 있습니다.

### 웹 UI 동작 및 외부 노출 시 TLS 권장 사항

- **웹 UI(`8233`)**: `TEMPORAL_AUTH_MODE=jwt` 및 `TEMPORAL_UI_USE_INTERNAL_FRONTEND=true`(기본값)일 때 `temporal-server`가 루프백 전용 `internal-frontend`(`127.0.0.1:7236`, membership `6936`)를 함께 실행하고 `ui-server`가 여기에 연결하므로, 외부 gRPC(`7233`)와 HTTP(`7243`)는 JWT를 강제하면서도 LAN 내 DSM 웹 UI는 별도 토큰 없이 그대로 사용할 수 있습니다.
- **외부 노출 시 반드시 TLS 사용**: JWT는 베어러 토큰(Bearer Token)입니다. 평문 포트 `7233`/`7243`을 인터넷에 직접 열지 말고, **Cloudflare Tunnel(gRPC / HTTP2)** 또는 **DSM 제어판 → 로그인 포털 → 역방향 프록시(HTTPS)** 뒤에서만 노출하세요.

### 워커, SDK 및 CLI 연결 예시

Temporal CLI (외부에서는 TLS 경유 권장; `temporal` CLI는 `--api-key` 사용 시 TLS를 자동 활성화하므로 평문 LAN 테스트 시 `--tls=false` 필요):

```sh
export TEMPORAL_API_KEY="<복사한-JWT-토큰>"
# TLS 경유 (외부 접속 권장):
temporal workflow list --address temporal.example.com:443 --api-key "$TEMPORAL_API_KEY"
# 평문 LAN 테스트:
temporal workflow list --address <NAS>:7233 --tls=false --api-key "$TEMPORAL_API_KEY"
```

Temporal HTTP API (포트 `7243`):

```sh
curl -H "Authorization: Bearer $TEMPORAL_API_KEY" http://<NAS>:7243/api/v1/namespaces/default
```

Temporal SDK (Python / TypeScript — 외부에서는 TLS와 함께 `apiKey` 전달):

```python
from temporalio.client import Client
import os

client = await Client.connect(
    "temporal.example.com:443",
    namespace="default",
    api_key=os.environ["TEMPORAL_API_KEY"],
    tls=True,
)
```

### 외부 JWKS URL (OIDC / IdP 연동)

외부 IdP(Auth0, Keycloak, Dex, Authelia 등)에서 발급한 JWT를 사용하려면 위저드의 **External JWKS URL**에 `https://.../.well-known/jwks.json`을 입력하거나 `environment-variables`의 `TEMPORAL_JWT_JWKS_URIS`에 쉼표로 구분된 URI를 지정하세요. 토큰에는 `sub`와 Temporal 기본 권한 형식(`default:admin`, `<namespace>:write`, `<namespace>:worker`, `<namespace>:read`, `temporal-system:admin`)의 `permissions` 클레임이 포함되어야 합니다.

### 선택형 `temporal-token` SSH CLI

SSH에서 세분화된 권한/만료 기간의 토큰을 직접 발급하거나 키를 회전하려면 내장 순수 POSIX `temporal-token` 명령을 사용할 수 있습니다(`/usr/bin/openssl`만 필요, `xxd`/`jq`/`python3` 불필요):

```sh
# 활성 키 ID, JWKS 경로, 개인 키 권한 확인
sudo -u sc-temporal temporal-token status

# 특정 네임스페이스 워커용 토큰 발급
sudo -u sc-temporal temporal-token create \
  --sub "my-worker" \
  --perm "default:write" \
  --perm "default:worker" \
  --ttl 90d

# 전체 클러스터 관리자 토큰 발급
sudo -u sc-temporal temporal-token create \
  --sub "cluster-admin" \
  --perm "temporal-system:admin" \
  --ttl 30d

# 서명 키 회전 및 새 토큰 출력 (JWKS 갱신 또는 패키지 재시작 후 기존 토큰 폐기)
sudo -u sc-temporal temporal-token rotate --emit --perm "default:admin" --ttl 365d
```

## 선택형 Litestream 실시간 백업 (S3 / R2 / Synology RustFS)

Litestream(`v0.5.21`)은 기본 비활성화(`LITESTREAM_ENABLED=false`) 상태입니다.

### 방법 1: DSM 설치 / 업그레이드 위저드에서 설정 (권장)

최초 설치 시 또는 언제든 **업그레이드 위저드**(패키지 센터 → 수동 설치에서 같은 SPK 재설치)로 Litestream S3 백업을 켜거나 변경/비활성화할 수 있습니다.

1. 1단계(**Temporal configuration**)에서 **Enable Litestream continuous S3 backup (optional)**을 체크합니다.
2. 2단계(**Litestream S3 backup**)에서 S3 정보를 입력합니다:

| 항목 | 로컬 Synology RustFS (`synology-rustfs`) | Cloudflare R2 | AWS S3 |
|---|---|---|---|
| **S3 Endpoint URL** | `http://127.0.0.1:9200` | `https://<account>.r2.cloudflarestorage.com` | *(비워 둠)* |
| **S3 Bucket name** | `temporal-backup` *(사전 생성 필요)* | `my-temporal-backups` | `my-temporal-backups` |
| **Path prefix** | `temporal` *(또는 비워 둠)* | `temporal` | `temporal` |
| **S3 Region** | `us-east-1` | `auto` | `us-east-1` *(사용 리전)* |
| **Path-style S3 URLs** | 체크 (`true`) | 체크 (`true`, 권장) | 체크 해제 (`false`) |
| **S3 Access Key ID / Secret** | RustFS 자격 증명 | R2 API 토큰 키 | IAM 액세스 키 |
| **Test S3 connection during installation** | 체크 (`true`, 기본값) | 체크 (`true`, 기본값) | 체크 (`true`, 기본값) |

- 위저드가 `${SHARE_PATH}/temporal.db`와 `${SHARE_PATH}/temporal_visibility.db` 모두를 복제하는 `/var/packages/temporal/var/litestream.yml`을 생성하고, `environment-variables`의 `LITESTREAM_ENABLED=true`를 갱신하며, 비밀이 아닌 S3 설정만 `litestream-wizard.conf`에 저장해 다음 업그레이드 시 미리 채워 줍니다.
- 자격 증명은 `sc-temporal`만 읽을 수 있는 권한 `600` 파일(`/var/packages/temporal/var/litestream_access_key`, `litestream_secret_key`)에 저장되며 `litestream.yml`, `installer-variables`, `environment-variables`에는 절대 기록되지 않습니다.
- **Test S3 connection during installation**이 체크되어 있으면(기본값), 설치를 마무리하기 전에 `litestream.yml` 문법 검증과 실제 S3 연결 확인(`ListObjectsV2`, Cloudflare R2 / RustFS / MinIO / AWS S3 호환)을 수행합니다. S3에 연결할 수 없거나 버킷/자격 증명이 잘못된 경우 패키지 센터에 원인(비밀 키는 마스킹됨)을 표시하고 설치를 안전하게 중단합니다. 오프라인 환경에서는 체크를 해제해 건너뛸 수 있습니다.
- 업그레이드 시 키 입력란을 비워 두면 기존 키가 그대로 유지됩니다. 백업 체크를 해제하면 `litestream.yml`과 키 파일은 보존한 채 `LITESTREAM_ENABLED=false`로만 전환됩니다.

#### SSH에서 S3 연결 수시 점검

설치 이후 언제든 내장 CLI 명령 `temporal-litestream-test`로 Litestream 설정과 실제 S3 연결을 점검할 수 있습니다:

```sh
sudo -u sc-temporal temporal-litestream-test
```

주요 옵션: `--config <경로>`(별도 `litestream.yml` 지정), `--timeout <초>`(DB당 네트워크 타임아웃, 기본 `25`초), `--quiet`(오류만 출력). `installer-variables`에서 `SHARE_PATH`를 자동 로드하고 `temporal-launcher.sh`와 동일한 우선순위로 `litestream.env` 및 권한 `600` 키 파일을 격리된 서브셸에서 읽어 각 DB의 복제 대상 연결을 검증합니다(비밀 키는 출력하지 않음).

### 방법 2: 수동 / 고급 `litestream.yml` 설정

로컬 NAS 폴더 복제(`type: file`)나 고급 옵션을 직접 관리하려면 `/var/packages/temporal/var/litestream.yml`을 직접 수정하세요(위저드 생성 헤더 `# Managed by Synology Temporal wizard`를 제거).

1. RustFS(또는 AWS S3 / Cloudflare R2)에 버킷(예: `temporal-backup`)을 생성합니다.
2. 자격 증명을 `/var/packages/temporal/var/litestream.env`에 권한 `600`, 소유자 `sc-temporal`로 저장합니다(비밀 키를 `litestream.yml`이나 `environment-variables`에 넣지 마세요).
   ```sh
   sudo install -o sc-temporal -g synocommunity -m 600 /dev/null /var/packages/temporal/var/litestream.env
   sudo tee /var/packages/temporal/var/litestream.env >/dev/null <<'EOF'
   LITESTREAM_ACCESS_KEY_ID=<your-access-key>
   LITESTREAM_SECRET_ACCESS_KEY=<your-secret-key>
   EOF
   ```
   *(참고: 위저드로 생성된 `litestream_access_key`/`litestream_secret_key` 파일이 비어 있지 않으면 `litestream.env`의 키보다 우선 적용됩니다.)*
3. `/var/packages/temporal/var/litestream.yml`에서 `${SHARE_PATH}/temporal.db`와 `${SHARE_PATH}/temporal_visibility.db`의 복제 블록 주석을 해제합니다.
4. `/var/packages/temporal/var/environment-variables`에서 `LITESTREAM_ENABLED=true`로 바꾸고 패키지를 재시작합니다.
   - 수동 편집한 `litestream.yml`이 있는 상태에서 업그레이드 위저드를 실행할 때 버킷 이름을 비워 두면 기존 파일이 유지되며, 새 버킷을 입력하면 기존 파일은 `litestream.yml.bak`으로 백업됩니다.

복구 시에는 패키지를 중지한 뒤 `litestream restore`로 두 DB를 복원합니다.

## 업그레이드 및 삭제

- **업그레이드**: 새 SPK(또는 같은 SPK) 수동 설치 시 기존 공유 폴더와 비밀이 아닌 JWT 및 Litestream S3 설정이 미리 채워진 업그레이드 위저드가 표시됩니다(비밀 키 및 서명 키는 채워지지 않으며, 키 회전 체크박스를 켜지 않으면 기존 JWT 키가 유지되고 `temporal-api-key.txt`를 재생성하지 않습니다). `/var/packages/temporal/var/`의 기존 설정(`environment-variables`, `dynamicconfig.yaml`, `jwt/`, `litestream.yml`, `litestream.env`, 키 파일)은 보존되며, 새 기본값은 `*.new` 파일로 옆에 저장됩니다. 시작 시 `temporal-sql-tool update-schema`가 새 SQLite 마이그레이션을 자동 적용합니다.
- **삭제**:
  - **삭제만 하기**(기본): `/var/packages/temporal/var` 및 `/var/packages/temporal/etc` 유지.
  - **패키지 데이터 모두 삭제**: 위 두 디렉터리(로그, `litestream.env` 포함) 삭제.
  - **어느 쪽을 선택해도 공유 폴더의 SQLite 데이터베이스(`temporal.db`, `temporal_visibility.db`)는 삭제되지 않습니다.**

## 제한사항

- **DSM 7.1 이상, 64비트(`x64`, `aarch64`) 전용**입니다.
- **단일 노드 SQLite**: 홈랩/NAS 및 중소규모 워크로드에 적합합니다. 대규모 멀티노드 클러스터에는 PostgreSQL/MySQL을 권장합니다.
- **내장 TLS 없음 (JWT 인증 선택 가능)**: 기본값은 `--allow-no-auth`입니다. 외부 워커 연동 시 위저드에서 JWT API 키 인증을 켜고, 외부 공개 포트(`7233`/`7243`/`8233`)는 반드시 Cloudflare Tunnel, DSM 역방향 프록시(HTTPS), 또는 Tailscale/WireGuard 뒤에서 사용하세요.
- **패키지 아이콘**: `scripts/make-icon.py`로 생성한 자체 아트워크이며 Temporal 공식 로고가 아닙니다.

## 빌드 방법

```sh
git clone --recurse-submodules https://github.com/preinpost/synology-temporal.git synology-temporal
cd synology-temporal

./scripts/build.sh            # x64 + aarch64
./scripts/build.sh x64        # x64만
ls -l dist/
```

upstream 버전 업데이트:

```sh
./scripts/update-version.sh --temporal 1.34.0
./scripts/update-version.sh --ui-server 2.62.0 --cli 1.12.0 --litestream 0.5.22
```

### 다운로드 검증

```sh
gh attestation verify temporal_x64-7.1_1.33.0-4.spk -R preinpost/synology-temporal
sha256sum -c SHA256SUMS --ignore-missing
```

## 라이선스

- 이 저장소는 [Apache License 2.0](LICENSE)으로 배포됩니다. 상세 저작권 및 출처 표시는 [NOTICE](NOTICE)를 참고하세요.
