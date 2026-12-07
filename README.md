# computer-test

PC 원클릭 진단 프로그램 (PCCheck) — 갑자기 꺼짐·블루스크린·그래픽카드(VRAM)·RAM·디스크·파워 문제를 Windows 기록과 정밀 검사로 진단합니다.

- 프로그램과 설명서: [pc-check/](pc-check/README.md)
- 변경 이력: [pc-check/CHANGELOG.md](pc-check/CHANGELOG.md)
- 정밀 검사 권장 방법 점검: [pc-check/정밀검사-권장방법-점검.md](pc-check/정밀검사-권장방법-점검.md)
- 자동 테스트·EXE·ZIP 빌드: `.github/workflows/pc-check.yml` (Windows PowerShell 5.1·7)

## 브랜치 규칙

| 브랜치 | 용도 | 어디서 만들고 어디로 합치나 |
|---|---|---|
| `main` | 배포 가능한 상용 코드 (릴리스는 여기서만 만듦) | — |
| `develop` | 다음 배포를 위해 기능을 합치는 개발 브랜치 | `main` 에서 시작 |
| `feature/기능명` (예: `feature/login`, `feature/123-payment`) | 새 기능 개발 | `develop` 에서 만들고 → `develop` 으로 |
| `bugfix/버그명` (예: `bugfix/cart-total`) | 일반 버그 수정 | `develop` 에서 만들고 → `develop` 으로 |
| `hotfix/이슈명` (예: `hotfix/auth-token`) | 운영 중 긴급 수정 | `main` 에서 만들고 → `main` 과 `develop` 으로 |
| `release/버전` (예: `release/v1.2.0`) | 배포 전 막바지 점검 및 버전 정리 | `develop` 에서 만들고 → `main` 과 `develop` 으로 |

- 모든 브랜치에 올리면 Windows 자동 테스트(`.github/workflows/pc-check.yml`)가 돌고, `main`·`develop`·`release/*` 로 가는 풀 리퀘스트도 테스트합니다.
- 릴리스(`pc-check-v<버전>` 태그와 ZIP)는 `main` 에서 워크플로를 수동 실행(release=true)할 때만 만들어집니다.
