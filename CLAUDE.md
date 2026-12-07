# 작업 규칙

- 이 저장소(phcgj1-sys/computer-test)에서만 작업한다. PC 진단 프로그램은 `pc-check/` 에 있다.
- 브랜치 규칙 (README.md '브랜치 규칙'):
  - `main`: 배포 가능한 상용 코드. 직접 커밋하지 않고, `release/*`·`hotfix/*` 를 합쳐서만 바꾼다. 릴리스는 main 에서만.
  - `develop`: 다음 배포용 통합 브랜치.
  - `feature/기능명`, `bugfix/버그명`: `develop` 에서 만들어 `develop` 으로 합친다.
  - `hotfix/이슈명`: `main` 에서 만들어 `main` 과 `develop` 으로 합친다.
  - `release/버전` (예: `release/v2.9.0`): `develop` 에서 만들어 점검·버전 정리 후 `main` 과 `develop` 으로 합친다.
- pc-check 규칙: 바꾼 내용에 맞는 테스트를 `pc-check/tests/Run-Tests.ps1` 에 추가하고 pwsh 로 전체 통과 확인,
  영어 번역(Tr 표)·UTF-8 BOM·CRLF 유지, `pc-check/CHANGELOG.md` 에 회차별 한 줄, 큰 위험이 있는 변경(외부 전송·시스템 설정 변경·파일 삭제·드라이버 설치)은 하지 않는다.
