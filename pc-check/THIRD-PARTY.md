# 외부 도구 및 라이선스 안내

PC 원클릭 진단 본체(`PCCheck.ps1`)는 Windows 기본 기능만 사용하며, 외부 프로그램을 **포함(재배포)하지 않습니다.**
아래 도구는 사용자가 메뉴에서 선택했을 때만 **공식 출처**에서 받아 실행하거나, 공식 사이트를 열어 줍니다.

| 도구 | 출처 | 받는 방법 | 라이선스/사용 조건 (판매 시 반드시 확인) |
|---|---|---|---|
| memtest_vulkan | github.com/GpuZelenograd/memtest_vulkan | GitHub 최신 릴리스 자동 다운로드, GitHub 가 제공하는 SHA-256 으로 무결성 검증 | 오픈소스 — 저장소의 LICENSE 파일 조건을 따름 |
| BlueScreenView | nirsoft.net | 공식 zip 자동 다운로드 | 프리웨어. 상업적 재배포 제한 → 이 프로그램은 번들하지 않고 사용자 PC 에서 직접 받음 |
| Windows 메모리 진단 | Windows 기본 내장 | - | Windows 구성 요소 |
| HWiNFO | hwinfo.com | 공식 사이트만 열기 | 개인 무료. **업무/상업적 사용은 유료(Pro) 라이선스 필요** |
| OCCT | ocbase.com | 공식 사이트만 열기 | 개인 무료. **업무/상업적 사용은 유료 라이선스 필요** |

> 수리점·출장 점검 등 **유료 서비스 과정에서 기술자가 직접** HWiNFO/OCCT 를 사용한다면 해당 업체의 상업용 라이선스를 구매해야 합니다.

## 참고한 오픈소스 (코드를 포함하지 않음)

NVMe 질의 형식은 Microsoft 공식 문서(learn.microsoft.com, "Working with NVMe drives")의 예제를 따랐습니다.

| 프로젝트 | 라이선스 | 참고한 내용 |
|---|---|---|
| CrystalDiskInfo (github.com/hiyohiyo/CrystalDiskInfo) | MIT — Copyright (c) 2008-2023 hiyohiyo | SATA SMART 상태 판정 규칙(임계값 아래 = 나쁨, 하드디스크 재할당·대기·복구 불가 섹터 = 주의, 알 수 없음 조건)·이유 줄 형식·SMART 속성 이름, NVMe 건강 판정 규칙(위험 경고 비트·예비 공간과 교체 기준·남은 수명 10% 이하 = 주의·가상 디스크 = 알 수 없음). 코드는 복사하지 않고 PowerShell 로 새로 작성 |
| yagura (github.com/uchmk/yagura) | MIT/Apache-2.0 (저장소 표기) | NVMe 건강 로그를 관리자 권한 없이 읽는 방식(장치를 접근 권한 0 으로 열기)과 응답 확인 시험 경우(받아들임·거부). 코드는 복사하지 않음 |

> MIT 라이선스 고지 (CrystalDiskInfo): Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions: The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software. THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
