# Gaut Disk Map 배포

## 다운로드 검증

[Releases](https://github.com/ga-ut/disk-map/releases)에서 ZIP과 같은 이름의 `.sha256` 파일을 받습니다.
두 파일이 있는 폴더에서 버전에 맞게 다음 명령을 실행합니다. 자동화 도입 후 배포된 버전은 GitHub CLI로 빌드 출처도 확인할 수 있습니다.

```sh
file=Gaut-Disk-Map-0.10.1-macOS-arm64.zip
shasum -a 256 -c "$file.sha256"
gh attestation verify "$file" --repo ga-ut/disk-map --signer-workflow ga-ut/disk-map/.github/workflows/release.yml
```

## 관리자가 새 버전을 배포할 때

1. 아래 환경 설정을 마치고 [Release Gaut Disk Map](https://github.com/ga-ut/disk-map/actions/workflows/release.yml)의 **Run workflow**에서 `main`을 선택합니다. 기본 실행은 빌드와 ZIP 검증까지 진행합니다. `sign`을 선택하면 Developer ID 서명까지 확인합니다. `notarize`를 선택하면 실제 Apple 공증과 Gatekeeper 검사까지 수행합니다. 수동 실행은 태그와 릴리스를 만들지 않습니다. 인증서를 교체할 때마다 이 절차로 확인하세요.
   Apple Silicon 실행기 배정이 지연되면 기존 작업이 중단됐는지 확인한 뒤 수동 실행에서 `intel_host`를 선택할 수 있습니다. GitHub 호스팅 Intel Mac에서 테스트를 실행하고 앱은 arm64로 교차 빌드합니다. 서명 전 검증, 인증서 보호, Apple 공증과 Gatekeeper 검사는 동일하게 유지됩니다. 태그로 시작하는 배포는 기존대로 Apple Silicon에서 진행합니다.

2. `main`의 테스트와 변경 사항을 확인합니다. 버전은 현재 공개된 버전보다 높아야 합니다. 예를 들어 다음 명령으로 원격 `main`의 최신 커밋에 새 태그 하나를 올립니다.

```sh
git fetch origin main
git tag v0.10.1 origin/main
git push origin refs/tags/v0.10.1
```

3. [Actions](https://github.com/ga-ut/disk-map/actions)에서 요청과 배포 두 실행을 확인합니다. 배포가 끝날 때까지 `main`을 변경하지 마세요. 버전은 `vMAJOR.MINOR.PATCH` 형식이며 각 값의 상한은 9999, 99, 99입니다. 선행 0과 시험판 접미사는 허용하지 않습니다. 앱 빌드 번호는 `major × 10000 + minor × 100 + patch`입니다.

## 최초 설정과 키 교체

두 GitHub Environment 모두 배포 허용 대상을 **branch 유형의 main 한 개**로 제한합니다. 비밀값은 저장소 또는 조직 공통 영역에 두지 마세요.

| Environment | 등록할 Secret | 설명 |
| --- | --- | --- |
| `macos-signing` | `DEVELOPER_ID_P12` | 전용 [Developer ID Application](https://developer.apple.com/help/account/certificates/create-developer-id-certificates/) 인증서와 개인 키 한 쌍을 암호화한 PKCS#12의 한 줄 Base64 |
| `macos-signing` | `P12_PASSWORD` | 해당 PKCS#12 암호 |
| `macos-signing` | `DEVELOPER_ID_SHA1` | codesign이 사용할 인증서 지문 40자, 대문자, 구분 기호 제외 |
| `macos-notarization` | `APPLE_ID`, `APPLE_APP_PASSWORD` | Apple 계정 이메일과 공증 전용 [앱 암호](https://support.apple.com/102654) |
| 양쪽 각각 | `APPLE_TEAM_ID` | 인증서와 일치하는 Apple Developer Team ID |

Apple 계정 로그인 암호나 개인 GitHub 토큰을 등록하지 마세요. GitHub 릴리스 작성자와 첨부 파일 업로더는 `github-actions[bot]`입니다. Git 태그를 올린 계정과 Apple 인증서의 실명 또는 법인명은 그대로 표시될 수 있습니다.

## 배포 경계와 복구

- 관리자만 `main` 변경과 `v*` 태그 생성을 할 수 있게 하고, 강제 푸시 및 태그 이동·삭제를 차단합니다. 저장소에서 [릴리스 불변성](https://docs.github.com/en/code-security/concepts/supply-chain-security/immutable-releases)과 액션의 전체 커밋 SHA 고정을 유지합니다. 액션을 갱신할 때 배포 코드와 허용 목록을 함께 검토합니다.
- 태그에서 실행하는 단계는 버전 형식만 검사합니다. 기본 브랜치에서 시작하는 별도의 워크플로가 원본 저장소, 요청 경로, 커밋, 태그, 기존 릴리스를 검증합니다. 앞 실행의 코드, 캐시, 산출물을 가져오지 않습니다. 배포 빌드는 Swift GUI와 시스템 라이브러리만 사용합니다.
- 별도 GitHub 호스팅 Mac에서 ZIP의 SHA-256, 파일 구조, 앱 정보, 서명을 확인합니다. 가져온 앱을 실행하지 않습니다. 인증서 가져오기는 특정 커밋에 고정한 `apple-actions/import-codesign-certs`에만 맡깁니다. 새 Mac에서 공증과 티켓 첨부 후 실제 배포 ZIP을 다시 풀어 검증합니다.
- 출처 증명과 게시 작업을 분리합니다. 마지막 작업만 `contents: write`를 가지며, 초안 작성자와 두 파일의 업로더 및 SHA-256을 검증한 후 공개합니다.
- 일시적 장애가 발생했다면 동일한 커밋의 실행을 다시 시도할 수 있습니다. 임시 산출물의 보존 기간은 하루입니다. 같은 태그의 초안이 있으면 중단하므로 실패 원인과 초안을 먼저 확인하세요. 소스 수정이 필요하면 새 버전을 사용하세요. 이미 배포된 파일은 덮어쓰지 않습니다.
