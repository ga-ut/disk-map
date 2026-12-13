# Gaut Disk Map

A native macOS disk usage map. Search saved indexes, preview files, find duplicates and track folder growth. Includes the Swift `gaut-fsq` CLI and MCP server.

[**Download for Apple Silicon**](https://github.com/ga-ut/disk-map/releases/latest) · [Release notes](https://github.com/ga-ut/disk-map/releases) · [MIT license](LICENSE)

**macOS 13 이상 · Apple Silicon · 한국어 UI**

ZIP을 풀고 **Gaut Disk Map.app**을 응용 프로그램 폴더에 옮겨 여세요. 터미널, Homebrew, DuckDB 설치 없이 사용할 수 있습니다.

![합성 예제 폴더의 용량을 사각형 면적으로 표시하는 Gaut Disk Map](docs/disk-map.png)

## 용량 지도 사용법

아래는 현재 소스 기준입니다. 검색, 탐색 기록, 훑어보기, 휴지통, 중복 검사와 날짜별 기록은 0.4.0에서 추가한 기능입니다.

| 작업 | 방법 |
|---|---|
| 폴더 열기 | ⌘O로 폴더를 선택합니다. 저장된 지도가 있으면 바로 엽니다. |
| 탐색 | 사각형을 눌러 크기와 경로를 확인합니다. 폴더를 두 번 클릭하면 들어가고 ⌘↑로 돌아옵니다. |
| 이전·다음 위치 | ⌘[ 와 ⌘] 로 같은 색인 안에서 이동합니다. 폴더를 다시 방문하면 이전 선택을 복원합니다. |
| 검색 | ⌘F로 열려 있는 색인 전체에서 이름을 검색합니다. 처음 200개까지 표시합니다. 방향키와 Return으로 폴더를 열거나 파일 위치를 선택합니다. |
| 훑어보기와 Finder | 항목을 선택하고 스페이스바로 미리 보거나 ⇧⌘R로 Finder에서 확인합니다. 지도와 목록에서 우클릭해도 됩니다. |
| 휴지통 | ⌘⌫로 선택한 원본의 경로를 확인하고 승인하면 휴지통으로 옮긴 뒤 해당 범위만 갱신합니다. 심볼릭 링크와 시작 폴더는 대상에서 제외합니다. 이전 색인의 폴더는 이동 전에 한 번 갱신해야 할 수 있습니다. |
| 중복 파일 | 도구 막대에서 겹친 문서 아이콘을 누르고 현재 폴더의 검사 범위를 확인한 뒤 시작합니다. 결과의 ‘지도에서 보기’로 해당 파일을 선택합니다. |
| 선택한 범위만 갱신 | 파일이나 폴더를 선택하고 ⌘R을 누릅니다. 선택한 항목이 없으면 현재 폴더 전체를 갱신합니다. 작업 중에도 기존 지도를 탐색할 수 있습니다. |
| 변경 감지 | 지도를 연 동안 macOS가 알려 준 변경을 주황색 점으로 표시합니다. ‘변경 감지’에서 원하는 항목을 갱신합니다. 앱이 닫혀 있던 기간이나 누락된 알림은 수동으로 확인하세요. |
| 용량 변화 | 직전 갱신 전후의 대상과 바로 아래 폴더를 비교합니다. 변화량이 큰 순서로 최대 100개까지 표시합니다. 첫 색인에선 다음 갱신부터 비교할 수 있습니다. |
| 날짜별 기록 | 시작 폴더에서 ‘용량 변화 → 날짜별 기록’을 엽니다. 오늘과 어제·7일 전·30일 전에 모두 기록이 있는 폴더의 변화를 표시합니다. 갱신이 없던 날의 용량은 추정하지 않습니다. |
| 저장된 색인 | 도구 막대의 디스크 아이콘에서 경로, 크기, 갱신 시각을 봅니다. 사용하지 않는 색인은 확인을 거쳐 삭제할 수 있습니다. 원본 파일은 유지됩니다. |

- **기준 시각** · 하단의 ‘이 폴더 확인’은 이 폴더 전체를 마지막으로 스캔한 시각입니다. 시각에 포인터를 두면 전체 스캔과 최근 부분 갱신 범위를 확인할 수 있습니다. 구버전에서 기록하지 않은 시각이나 경로는 다음 갱신 때부터 표시합니다.
- **진행률** · 항목 수는 저장된 범위의 건수와 현재 탐색 결과를 이용해 추정합니다. 남은 시간은 스캔부터 색인 저장과 마무리까지 포함한 예상치입니다. 처음에는 추정에 시간이 걸리고 파일 구성이나 시스템 부하에 따라 달라질 수 있습니다.
- **중복 검사** · 저장된 색인에서 일반 파일 최대 30,000개를 대상으로, 실제 크기가 같은 후보의 내용을 로컬에서 SHA-256으로 비교합니다. 빈 파일, 하드 링크, 심볼릭 링크, 내려받아야 하는 클라우드 파일, 읽을 수 없는 파일은 제외합니다. 결과는 최대 1,000개 그룹이며 자동으로 삭제하지 않습니다. 같은 내용이라도 APFS의 실제 회수 용량은 다를 수 있습니다.
- **용량 기록** · 별도 예약 스캔 없이 갱신에 성공할 때만 기록합니다. 하루에 시작 폴더와 바로 아래 폴더 최대 100개의 마지막 용량을 400일간 보관합니다. 부분 갱신은 시작 폴더와 해당 최상위 폴더의 색인 합계만 반영합니다. 날짜별 목록에는 최근 31건이 표시됩니다.
- **측정 범위** · 면적은 할당 용량에 비례합니다. 하드 링크는 한 번 집계하며 심볼릭 링크를 따라가지 않습니다. 시동 디스크를 열면 별도 마운트와 `/System/Volumes`, `/dev`를 건너뜁니다. 다른 디스크는 직접 선택해 스캔하세요. 접근할 수 없는 경로와 APFS 공유 블록, 스냅샷 때문에 전체 디스크 사용량이나 삭제 시 확보되는 공간과 차이가 날 수 있습니다.
- **로컬 데이터** · GUI는 경로, 파일 크기, 식별자, 비교 결과 등을 `~/Library/Caches/com.ga-ut.fsq.diskmap/`에 저장합니다. 마지막으로 본 위치는 앱 설정에 남습니다. 파일 내용을 외부로 전송하지 않습니다. macOS가 캐시를 정리하면 재생성이 필요할 수 있습니다.

## GUI 개발과 빌드

macOS와 Swift 5.10 이상이 필요합니다. GUI 빌드에는 Xcode 명령줄 도구와 macOS SDK를 사용합니다.

```sh
git clone https://github.com/ga-ut/disk-map.git
cd disk-map
make dev
```

개발판은 기본으로 이 저장소의 `Sources` 폴더를 엽니다. 설정과 색인은 배포판과 분리됩니다. ⌘Q로 닫고 코드를 수정한 뒤 `make dev`를 다시 실행하면 변경된 부분을 빌드합니다. GUI 개발에는 Homebrew와 DuckDB가 필요 없습니다.

| 작업 | 명령 |
| --- | --- |
| 특정 폴더로 개발판 실행 | `make dev FOLDER="$HOME/Downloads"` |
| GUI 테스트만 실행 | `make test-gui` |
| 로컬 배포용 ZIP 만들기 | `make gui` |

`make gui`는 `dist/`에 임시 서명한 앱을 ZIP으로 저장합니다. Apple 공증을 받은 배포본은 GitHub Releases에서 받을 수 있습니다. [릴리스 자동화 및 다운로드 검증](docs/releases.md)에서 배포 절차를 확인하세요.

## Gaut fsq CLI 및 MCP

Mac에서 파일을 찾거나 빌드 캐시의 용량을 확인할 때 쓰는 도구입니다. 프로젝트 하나는 디스크에서 바로 읽고, 홈 전체의 경로와 폴더별 합계는 미리 만든 인덱스에서 조회합니다.

```sh
gaut-fsq tree . -L 2
gaut-fsq grep 'class \w+Service' .
gaut-fsq index
gaut-fsq big ~ --limit 10
gaut-fsq locate -n '^Package\.swift$' -t f --limit 5
```

### CLI 설치

GUI 릴리스에는 CLI가 들어 있지 않습니다. CLI만 설치하려면 아래 소스 빌드 절차를 따르세요. 별도로 `make package`로 구성한 Apple Silicon용 CLI 배포본은 DuckDB와 ripgrep을 포함하며 다음 두 가지 형태로 만들 수 있습니다.

- **포터블** · `fsq-v0.1.0-macos-arm64.tar.gz`를 원하는 폴더에 풀고 아래 명령을 실행하세요. `bin`과 `libexec`가 같은 상위 폴더에 있어야 합니다. 터미널이나 MCP 설정에서는 이 바이너리의 경로를 사용합니다.
- **설치 패키지** · `fsq-v0.1.0-macos-arm64.pkg`를 열면 macOS 설치 프로그램이 CLI를 `/usr/local/bin/gaut-fsq`에, 전용 의존성을 `/usr/local/libexec/gaut-fsq`에 설치합니다. 설치 후 인덱스 생성과 자동 갱신은 사용자가 직접 실행합니다.

```sh
tar -xzf fsq-v0.1.0-macos-arm64.tar.gz
./fsq-v0.1.0-macos-arm64/bin/gaut-fsq --version
./fsq-v0.1.0-macos-arm64/bin/gaut-fsq tree . -L 2
```

### CLI 소스 빌드

macOS 13 이상, Swift 5.10 이상, DuckDB C 라이브러리와 ripgrep이 필요합니다. 아래 스크립트는 Homebrew에서 빠진 의존성을 설치하고 소스를 릴리스 모드로 빌드합니다.

```sh
git clone https://github.com/ga-ut/disk-map.git
cd disk-map
./install.sh
~/.local/bin/gaut-fsq --version
```

`~/.local/bin`을 PATH에 추가하면 `gaut-fsq`로 실행할 수 있습니다. 소스 릴리스 압축을 받은 경우에도 압축을 풀고 같은 디렉터리에서 `./install.sh`를 실행하세요. `--prefix DIR`는 설치 위치를 바꿉니다. DuckDB와 ripgrep을 이미 준비했다면 `--no-deps`를 사용할 수 있습니다. DuckDB를 표준 Homebrew 경로 밖에 설치했다면 `FSQ_DUCKDB_PREFIX`를 헤더와 라이브러리를 담은 디렉터리로 지정하세요. 실행할 때도 동적 라이브러리가 필요합니다.

초기 개발판의 실행 이름은 `fsq`였습니다. 기존 MCP 설정의 실행 경로를 `gaut-fsq`로 바꾸세요. `fsq_*` 도구 이름과 캐시 경로는 그대로 사용할 수 있습니다. 초기 개발판 인덱스로 시작하면 첫 부분 갱신 때 한 번 전체 재생성합니다.

### CLI 명령

| 명령 | 동작 |
|---|---|
| `tree [PATH] [-L 3] [-p REGEX] [-d] [-a]` | 크기를 곁들인 파일 트리. 기본은 gitignore를 반영하며 숨김 파일을 생략합니다. |
| `find [REGEX] [PATH] [-t f\|d] [-e EXT] [-a]` | 이름 검색. 기본 목록은 ripgrep이 반환한 파일과 그 상위 폴더로 구성됩니다. 빈 폴더까지 보려면 `-a`를 씁니다. |
| `grep REGEX [PATH] [-l] [-c] [-t TYPE] [-g GLOB] [-F]` | ripgrep으로 내용 검색. |
| `du [PATH] [-d DEPTH] [-F] [--count-links]` | 실시간 할당 용량. `-F`는 파일 단위로 정렬합니다. |
| `locate [REGEX] [-u PATH] [-n] [-t f\|d\|l] [--min 1G] [-s size\|mtime\|path]` | 인덱스의 경로 검색. `-n`은 이름만 비교합니다. |
| `big [PATH] [-f\|-d]` | 인덱스에서 바로 아래 항목을 용량순으로 보거나 하위의 큰 파일·폴더를 찾습니다. |
| `index`, `index PATH…`, `index --full PATH…` | 각각 설정된 루트 전체 재생성, 부분 갱신, 명시한 루트로 인덱스 교체. |
| `status`, `mcp`, `schedule install [--every 3h] \| remove \| status` | 인덱스 상태 확인, MCP 서버 실행, 사용자 launchd 스케줄 관리. |

목록 명령에서 `--limit N`으로 출력을 제한하고 `--json`으로 줄마다 JSON을 받을 수 있습니다. 파일명에 줄바꿈이 있을 때도 JSON 안에서는 이스케이프됩니다. 정규식에 대문자가 있으면 대소문자를 구분합니다. `grep`의 검색 문법과 JSON 매치 이벤트는 ripgrep을 따릅니다.

### CLI 인덱스와 용량을 읽는 법

- 기본 루트는 홈 폴더입니다. `FSQ_ROOTS`에 콜론으로 구분한 디렉터리를 지정할 수 있습니다. `FSQ_CACHE`는 기본적으로 `~/.cache/fsq`이며, 인덱싱할 때 이 캐시 트리를 제외합니다. 인덱스에는 파일명·경로·크기·수정 시각이 들어갑니다. 파일 내용 검색은 `grep` 실행 시 이뤄집니다.
- 스캐너는 `getattrlistbulk`로 메타데이터를 묶어 읽고, 파일 행을 임시 CSV에 쓰며, 디렉터리 합계를 역순으로 계산합니다. DuckDB가 결과를 Zstandard 압축 Parquet으로 저장합니다. `FSQ_MEMORY_LIMIT`는 인덱스 생성 시 DuckDB에 적용하는 메모리 한도이며 기본값은 1GB입니다. Swift와 OS를 포함하는 전체 프로세스 RSS는 더 클 수 있습니다.
- 부분 갱신은 디렉터리를 다시 읽어 그 조상의 합계를 보정하고 Parquet을 새 파일로 교체합니다. 파일 하나나 삭제된 경로를 지정하면 해당 변경을 포함하는 디렉터리를 스캔합니다. 같은 시점의 결과를 비교하려면 파일 변경이 멈춘 상태에서 실행하세요. 인덱스 나이는 마지막 갱신 시점 기준이며, 부분 갱신 밖의 경로는 이전 스냅샷을 반영합니다.
- `du`는 동일한 장치·inode를 가리키는 하드 링크의 블록을 한 번 셉니다. 여러 이름 중 사전순으로 첫 경로에 용량을 배정합니다. `big`과 `tree`는 경로별 합계를 표시하므로 하드 링크 이름마다 용량을 셉니다. 같은 방식을 실시간으로 비교하려면 `du --count-links`를 사용하세요. APFS에서 공유하는 블록과 스냅샷 때문에 표시 용량과 삭제 후 확보되는 공간은 다를 수 있습니다.
- 권한으로 읽을 수 없는 항목은 건너뛰며 인덱스 생성 결과의 `unreadable`에 기록합니다. `schedule install`은 최초 한 번 즉시 실행한 뒤 지정한 간격으로 갱신합니다. 예약을 해제하려면 `gaut-fsq schedule remove`를 실행하세요.

### 에이전트 연결

Claude Code에서 다음 명령으로 stdio 서버를 등록할 수 있습니다.

```sh
claude mcp add --scope user gaut-fsq -- "$HOME/.local/bin/gaut-fsq" mcp
```

Codex나 Cursor에서 MCP 서버의 실행 파일을 설치한 바이너리의 **절대경로**로, 인수를 `["mcp"]`로 지정하세요. 서버는 `fsq_locate`, `fsq_big`, `fsq_tree`, `fsq_find`, `fsq_grep`, `fsq_du`, `fsq_index`, `fsq_status`를 제공합니다. 반환된 경로와 검색 결과는 연결한 클라이언트가 읽을 수 있습니다.

## 검증과 성능

```sh
swift test      # 지도, 색인, 변경 감지 회귀 테스트
make test       # CLI 테스트
/usr/bin/python3 benchmarks/measure.py .build/release/gaut-fsq
make dist       # 소스 배포본
make package    # Apple Silicon 바이너리 배포본과 .pkg
```

스모크 테스트는 CLI와 MCP를 함께 실행합니다. 회귀 테스트는 부분 갱신과 전체 재생성을 대조하고, 하드 링크·특수 파일명·설치 실패를 검사합니다. 배포본은 `dist/fsq-v0.1.0.tar.gz`에 생성됩니다. [v0.1.0 측정 환경과 결과](benchmarks/RESULTS.md)

`make package`는 빌드 Mac에서 고정된 버전의 DuckDB와 ripgrep 배포본을 받아 SHA-256을 확인합니다. 기본은 로컬용 임시 서명입니다. 외부 배포용으로는 `FSQ_APPLICATION_IDENTITY`와 `FSQ_INSTALLER_IDENTITY`를 지정해 Developer ID로 서명할 수 있습니다. 패키지를 펼친 디렉터리에서 `python3 packaging/verify.py <prefix>`로 서명·라이브러리 연결 및 네트워크 없는 환경에서의 CLI·MCP 실행을 검사할 수 있습니다.

## 라이선스

[MIT](LICENSE)
