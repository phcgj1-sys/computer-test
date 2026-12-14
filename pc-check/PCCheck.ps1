<#
.SYNOPSIS
  PC 원클릭 진단 — 갑작스런 종료 · 블루스크린 · 그래픽카드(VRAM) · RAM · 디스크
.DESCRIPTION
  Windows 이벤트 로그, 덤프 파일, 하드웨어 상태를 수집해 원인 후보를 점수로 순위화하고
  HTML 보고서와 진단 데이터(JSON)를 만듭니다. 모든 처리는 PC 안에서만 이루어지며
  외부로 아무 정보도 보내지 않습니다.
.PARAMETER Mode     Gui(기본) · Console · Silent(무인 실행, CI용)
.PARAMETER Days     분석 기간(일), 1~365
.PARAMETER OutDir   보고서 저장 폴더 (기본: 바탕화면\PC진단)
.PARAMETER FromJson 저장된 진단 데이터(JSON)로 보고서를 다시 생성 (원격 상담용)
.PARAMETER Note     보고서에 넣을 증상·고객 메모 (PC 안에만 저장)
.PARAMETER Lang     보고서·화면 언어: auto(기본, Windows 언어) · ko · en
.PARAMETER ExitCode Silent 일 때 결과를 종료 코드로: 0 양호 · 1 주의(판단 보류 포함) · 2 문제 · 3 실행 불가
.PARAMETER LoadOnly 함수만 불러오고 실행하지 않음 (테스트용)
#>
[CmdletBinding()]
param(
    [ValidateSet('Gui', 'Console', 'Silent')][string]$Mode = 'Gui',
    [ValidateRange(1, 365)][int]$Days = 30,
    [string]$OutDir,
    [string]$FromJson,
    [string]$Note,
    [string]$Shop,
    [switch]$HideName,
    [switch]$NoOpen,
    [switch]$ExitCode,
    [switch]$GuiSmokeTest,
    [ValidateSet('auto', 'ko', 'en')][string]$Lang = 'auto',
    [switch]$LoadOnly
)

$script:AppName    = 'PC 원클릭 진단'
$script:AppVersion = '2.12.0'
$script:IsWin      = ($env:OS -eq 'Windows_NT')

# =====================================================================
#  공통 유틸
# =====================================================================
function HtmlEnc($s) { if ($null -eq $s) { return '' }; return [System.Net.WebUtility]::HtmlEncode((Tr ([string]$s))) }

function Get-FileStamp($dt) { return ([datetime]$dt).ToString('yyyyMMdd_HHmmss', [Globalization.CultureInfo]::InvariantCulture) }
function Format-T($dt) { if ($null -eq $dt) { return '' }; return ([datetime]$dt).ToString('yyyy-MM-ddTHH:mm:ss', [Globalization.CultureInfo]::InvariantCulture) }
function ConvertTo-CsvField($v) {
    # 지역 설정과 무관하게 소수점은 항상 '.' (독일어 등 ',' 소수점 Windows 에서 CSV 가 깨지지 않도록)
    if ($null -eq $v) { return '' }
    if ($v -is [IFormattable] -and -not ($v -is [string])) { $s = $v.ToString($null, [Globalization.CultureInfo]::InvariantCulture) } else { $s = [string]$v }
    return ($s -replace ',', ';')
}
function ConvertFrom-PCJson([string]$Text) {
    # PowerShell 7 의 ConvertFrom-Json 은 날짜 문자열을 DateTime 으로 바꿔 지역 형식(11/19/2026)으로 표시되므로 원래 형식으로 되돌림
    $o = $Text | ConvertFrom-Json
    $fix = {
        param($x)
        if ($null -eq $x) { return }
        if ($x -is [System.Management.Automation.PSCustomObject]) {
            foreach ($p in @($x.PSObject.Properties)) {
                if ($p.Value -is [datetime]) { $p.Value = Format-T $p.Value } else { & $fix $p.Value }
            }
        } elseif ($x -is [System.Collections.IList]) {
            for ($i = 0; $i -lt $x.Count; $i++) { if ($x[$i] -is [datetime]) { $x[$i] = Format-T $x[$i] } else { & $fix $x[$i] } }
        }
    }
    foreach ($item in @($o)) { & $fix $item }
    return , $o
}
function ConvertTo-Date($s) {
    if ($null -eq $s -or $s -eq '') { return $null }
    if ($s -is [datetime]) { return $s }
    try { return [datetime]::Parse([string]$s, [Globalization.CultureInfo]::InvariantCulture) } catch { return $null }
}
function Get-FirstLine($s, [int]$Max = 220) {
    if ($null -eq $s) { return '' }
    $l = (([string]$s) -split "`r?`n" | Where-Object { $_.Trim() -ne '' } | Select-Object -First 1)
    if ($null -eq $l) { return '' }
    $l = $l.Trim()
    if ($l.Length -gt $Max) { $l = $l.Substring(0, $Max) + '…' }
    return $l
}
function Format-BugCode($n) {
    # 정수/문자열 어떤 형태든 '0x116' 같은 표준 형태로
    if ($null -eq $n -or $n -eq '') { return '' }
    if ($n -is [string]) {
        $s = $n.Trim()
        if ($s -match '^0x([0-9a-fA-F]+)$') { $v = [Convert]::ToUInt64($Matches[1], 16) }
        elseif ($s -match '^\d+$') { $v = [uint64]$s }
        else { return '' }
    } else { $v = [uint64]([int64]$n -band 0xFFFFFFFFL) }
    if ($v -eq 0) { return '' }
    return ('0x{0:X}' -f $v)
}

$script:LogFile = $null
function Write-PCLog([string]$msg) {
    if (-not $script:LogFile) { return }
    try { Add-Content -LiteralPath $script:LogFile -Value ((Get-Date).ToString('HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture) + " $msg") -Encoding UTF8 } catch {}
}

# =====================================================================
#  지식 베이스
# =====================================================================
# 원인 카테고리
$script:Causes = [ordered]@{
    PSU        = @{ Name = '파워(전원 공급)';        Icon = '⚡' }
    GPU_HW     = @{ Name = '그래픽카드 하드웨어/VRAM'; Icon = '🎮' }
    GPU_DRIVER = @{ Name = '그래픽 드라이버';          Icon = '🧩' }
    RAM        = @{ Name = 'RAM(메모리)';             Icon = '🧠' }
    CPU_OC     = @{ Name = 'CPU·오버클럭·전압';        Icon = '🔧' }
    THERMAL    = @{ Name = '과열(쿨링)';              Icon = '🌡' }
    DISK       = @{ Name = '저장장치(SSD/HDD)';        Icon = '💾' }
    DRIVER     = @{ Name = '기타 드라이버/소프트웨어';   Icon = '🛠' }
}

# 블루스크린 코드: 이름, 쉬운 설명, 원인 가중치
$script:BugDb = @{
    '0x116' = @{ N = 'VIDEO_TDR_FAILURE';               D = '그래픽카드가 응답하지 않아 복구에 실패';          W = @{ GPU_DRIVER = 15; GPU_HW = 12; PSU = 4 } }
    '0x117' = @{ N = 'VIDEO_TDR_TIMEOUT_DETECTED';      D = '그래픽카드 응답 시간 초과';                       W = @{ GPU_DRIVER = 12; GPU_HW = 10 } }
    '0x119' = @{ N = 'VIDEO_SCHEDULER_INTERNAL_ERROR';  D = '그래픽 스케줄러 오류';                             W = @{ GPU_DRIVER = 14; GPU_HW = 6 } }
    '0x10E' = @{ N = 'VIDEO_MEMORY_MANAGEMENT_INTERNAL'; D = '그래픽 메모리 관리 오류';                        W = @{ GPU_DRIVER = 10; GPU_HW = 12 } }
    '0x141' = @{ N = 'VIDEO_ENGINE_TIMEOUT_DETECTED';   D = '그래픽 엔진 응답 없음';                            W = @{ GPU_DRIVER = 10; GPU_HW = 8 } }
    '0x124' = @{ N = 'WHEA_UNCORRECTABLE_ERROR';        D = '복구 불가능한 하드웨어 오류';                       W = @{ CPU_OC = 14; PSU = 8; THERMAL = 6; RAM = 4; GPU_HW = 3 } }
    '0x101' = @{ N = 'CLOCK_WATCHDOG_TIMEOUT';          D = 'CPU 코어가 응답하지 않음';                          W = @{ CPU_OC = 16; PSU = 4 } }
    '0x1A'  = @{ N = 'MEMORY_MANAGEMENT';               D = '메모리 관리 오류';                                  W = @{ RAM = 15; DRIVER = 4 } }
    '0x50'  = @{ N = 'PAGE_FAULT_IN_NONPAGED_AREA';     D = '잘못된 메모리 접근';                                W = @{ RAM = 10; DRIVER = 7 } }
    '0x4E'  = @{ N = 'PFN_LIST_CORRUPT';                D = '메모리 페이지 목록 손상';                           W = @{ RAM = 15 } }
    '0x19'  = @{ N = 'BAD_POOL_HEADER';                 D = '메모리 풀 손상';                                    W = @{ RAM = 9; DRIVER = 8 } }
    '0xC2'  = @{ N = 'BAD_POOL_CALLER';                 D = '드라이버의 잘못된 메모리 요청';                      W = @{ DRIVER = 10; RAM = 5 } }
    '0x139' = @{ N = 'KERNEL_SECURITY_CHECK_FAILURE';   D = '커널 데이터 손상 감지';                             W = @{ DRIVER = 9; RAM = 8 } }
    '0xA'   = @{ N = 'IRQL_NOT_LESS_OR_EQUAL';          D = '드라이버/메모리 접근 오류';                          W = @{ DRIVER = 10; RAM = 7 } }
    '0xD1'  = @{ N = 'DRIVER_IRQL_NOT_LESS_OR_EQUAL';   D = '드라이버 메모리 접근 오류';                          W = @{ DRIVER = 13; RAM = 4 } }
    '0x3B'  = @{ N = 'SYSTEM_SERVICE_EXCEPTION';        D = '시스템 서비스 예외 (그래픽 드라이버에서 흔함)';        W = @{ DRIVER = 9; GPU_DRIVER = 6; RAM = 4 } }
    '0x7E'  = @{ N = 'SYSTEM_THREAD_EXCEPTION_NOT_HANDLED'; D = '드라이버 예외 처리 실패';                       W = @{ DRIVER = 12; GPU_DRIVER = 3 } }
    '0x1E'  = @{ N = 'KMODE_EXCEPTION_NOT_HANDLED';     D = '커널 모드 예외';                                    W = @{ DRIVER = 10; RAM = 5 } }
    '0x9F'  = @{ N = 'DRIVER_POWER_STATE_FAILURE';      D = '절전/전원 전환 중 드라이버 문제';                    W = @{ DRIVER = 13 } }
    '0x133' = @{ N = 'DPC_WATCHDOG_VIOLATION';          D = '드라이버 또는 SSD 펌웨어 응답 지연';                 W = @{ DRIVER = 9; DISK = 7 } }
    '0x7A'  = @{ N = 'KERNEL_DATA_INPAGE_ERROR';        D = '디스크에서 데이터를 읽지 못함';                      W = @{ DISK = 15; RAM = 4 } }
    '0x77'  = @{ N = 'KERNEL_STACK_INPAGE_ERROR';       D = '디스크 읽기 오류';                                  W = @{ DISK = 15 } }
    '0xF4'  = @{ N = 'CRITICAL_OBJECT_TERMINATION';     D = '핵심 프로세스 종료 (디스크 문제에서 흔함)';           W = @{ DISK = 12; DRIVER = 4 } }
    '0xEF'  = @{ N = 'CRITICAL_PROCESS_DIED';           D = '핵심 시스템 프로세스 종료';                          W = @{ DISK = 8; DRIVER = 8 } }
    '0x7B'  = @{ N = 'INACCESSIBLE_BOOT_DEVICE';        D = '부팅 디스크 접근 불가';                              W = @{ DISK = 15 } }
    '0x154' = @{ N = 'UNEXPECTED_STORE_EXCEPTION';      D = '저장소 관리 예외';                                  W = @{ DISK = 10; RAM = 5 } }
    '0x7F'  = @{ N = 'UNEXPECTED_KERNEL_MODE_TRAP';     D = 'CPU 예외 (하드웨어·RAM·오버클럭)';                  W = @{ RAM = 8; CPU_OC = 8; DRIVER = 4 } }
    '0x109' = @{ N = 'CRITICAL_STRUCTURE_CORRUPTION';   D = '커널 데이터 손상 (RAM·드라이버)';                   W = @{ RAM = 10; DRIVER = 6 } }
    '0x13A' = @{ N = 'KERNEL_MODE_HEAP_CORRUPTION';     D = '커널 메모리 손상 (드라이버·RAM)';                   W = @{ DRIVER = 10; RAM = 6 } }
    '0x18B' = @{ N = 'SECURE_KERNEL_ERROR';             D = '보안 커널 오류 (드라이버·가상화 기반 보안)';         W = @{ DRIVER = 8; RAM = 3 } }
    '0x24'  = @{ N = 'NTFS_FILE_SYSTEM';                D = '파일 시스템(NTFS) 오류';                             W = @{ DISK = 14; RAM = 3 } }
    '0xC000021A' = @{ N = 'STATUS_SYSTEM_PROCESS_TERMINATED'; D = 'Windows 핵심 프로세스 종료 (시스템 파일·디스크)'; W = @{ DISK = 6; DRIVER = 6 } }
    '0x113' = @{ N = 'VIDEO_DXGKRNL_FATAL_ERROR';       D = '그래픽 커널 치명 오류';                             W = @{ GPU_DRIVER = 14; GPU_HW = 4 } }
    '0x10D' = @{ N = 'WDF_VIOLATION';                   D = '장치 드라이버(WDF) 규칙 위반';                       W = @{ DRIVER = 12 } }
    '0x144' = @{ N = 'BUGCODE_USB3_DRIVER';             D = 'USB 3 장치·드라이버 오류';                           W = @{ DRIVER = 12 } }
    '0x15F' = @{ N = 'CONNECTED_STANDBY_WATCHDOG_TIMEOUT'; D = '절전(모던 스탠바이) 중 드라이버 응답 없음';         W = @{ DRIVER = 12 } }
    '0x1CA' = @{ N = 'SYNTHETIC_WATCHDOG_TIMEOUT';      D = '시스템 전체 응답 없음 (하드웨어·드라이버)';          W = @{ CPU_OC = 6; DRIVER = 6; PSU = 3 } }
    '0x1000007E' = @{ N = 'SYSTEM_THREAD_EXCEPTION_NOT_HANDLED_M'; D = '드라이버 예외 처리 실패';              W = @{ DRIVER = 12 } }
    '0x1000008E' = @{ N = 'KERNEL_MODE_EXCEPTION_NOT_HANDLED_M';   D = '커널 모드 예외';                      W = @{ DRIVER = 10; RAM = 5 } }
}
function Get-BugInfo([string]$code) {
    $k = Format-BugCode $code
    if ($k -and $script:BugDb.ContainsKey($k)) { return $script:BugDb[$k] }
    return @{ N = '기타'; D = 'BlueScreenView 로 원인 드라이버 확인 권장'; W = @{ DRIVER = 6 } }
}

# NVIDIA Xid (드라이버 오류 번호)
$script:XidDb = @{
    8  = @{ D = 'GPU 작업 시간 초과 (드라이버 멈춤)';     W = @{ GPU_DRIVER = 4; GPU_HW = 2 } }
    32 = @{ D = 'GPU 명령 전달 오류 (PCIe·전원 불안정 가능)'; W = @{ GPU_HW = 6; PSU = 4 } }
    13 = @{ D = '그래픽 엔진 예외 (주로 앱/드라이버)';  W = @{ GPU_DRIVER = 3 } }
    31 = @{ D = 'GPU 메모리 페이지 오류 (주로 앱/드라이버)'; W = @{ GPU_DRIVER = 3 } }
    43 = @{ D = 'GPU 작업 중단 (앱 오류)';            W = @{ GPU_DRIVER = 2 } }
    45 = @{ D = '작업 강제 종료';                      W = @{ GPU_DRIVER = 1 } }
    48 = @{ D = 'VRAM 더블비트 ECC 오류';              W = @{ GPU_HW = 30 } }
    61 = @{ D = '내부 마이크로컨트롤러 정지';            W = @{ GPU_HW = 10; GPU_DRIVER = 8 } }
    62 = @{ D = '내부 마이크로컨트롤러 정지';            W = @{ GPU_HW = 10; GPU_DRIVER = 8 } }
    63 = @{ D = 'VRAM 페이지 퇴출(ECC)';                W = @{ GPU_HW = 25 } }
    64 = @{ D = 'VRAM 페이지 퇴출 실패';                W = @{ GPU_HW = 30 } }
    74 = @{ D = 'NVLink 오류';                          W = @{ GPU_HW = 10 } }
    79 = @{ D = '그래픽카드가 PCIe 버스에서 떨어짐';      W = @{ GPU_HW = 20; PSU = 18; THERMAL = 6 } }
    92 = @{ D = '높은 단일비트 ECC 오류율';              W = @{ GPU_HW = 20 } }
    94 = @{ D = 'VRAM 오류 격리됨';                     W = @{ GPU_HW = 25 } }
    95 = @{ D = 'VRAM 오류 격리 실패';                  W = @{ GPU_HW = 30 } }
    119 = @{ D = 'GSP 응답 시간 초과';                  W = @{ GPU_DRIVER = 10; GPU_HW = 4 } }
    120 = @{ D = 'GSP 내부 오류';                       W = @{ GPU_DRIVER = 10; GPU_HW = 4 } }
    154 = @{ D = 'GPU 복구 필요 (재부팅·리셋 요구)';        W = @{ GPU_HW = 10; GPU_DRIVER = 6 } }
}
$script:VramXids = @(48, 63, 64, 92, 94, 95)

# 원인별 해결 단계 (쉬운 것 → 어려운 것)
$script:Playbook = @{
    PSU = @(
        '멀티탭을 빼고 벽 콘센트에 직접 연결해 보기',
        '그래픽카드 보조전원(8핀)을 한 줄 케이블이 아니라 각각 별도 케이블로 연결',
        '파워 정격 용량 확인: 그래픽카드 권장 파워 이상인지 (예: RTX 4070 → 650W 이상)',
        '메뉴의 "부하 테스트(OCCT Power)" 중 꺼지면 파워 교체 1순위 (5년 이상 사용 파워는 특히 의심)'
    )
    GPU_HW = @(
        '그래픽카드 오버클럭/언더볼트 설정 해제 (MSI Afterburner 기본값)',
        'VRAM 검사(memtest_vulkan) 10분 이상 실행 → error 가 나오면 VRAM 불량',
        '그래픽카드를 뽑았다 다시 장착, 슬롯/보조전원 단자 확인',
        '그래도 반복되면 그래픽카드 A/S (진단 보고서 첨부)'
    )
    GPU_DRIVER = @(
        '그래픽 드라이버를 최신 "안정" 버전으로 (최근 업데이트 후 문제라면 이전 버전으로)',
        'DDU(Display Driver Uninstaller)로 안전모드에서 완전 삭제 후 재설치',
        '그래픽 설정의 오버레이/녹화 기능(GeForce Experience, Adrenalin) 끄기',
        '계속되면 그래픽카드 하드웨어 점검(VRAM 검사)으로 진행'
    )
    RAM = @(
        'BIOS 에서 XMP/EXPO(메모리 오버클럭) 끄고 사용해 보기',
        'Windows 메모리 진단 실행 (메뉴) → 더 정밀하게는 MemTest86 USB 부팅 4회 이상',
        'RAM 을 한 개씩만 꽂아 테스트해 불량 모듈 찾기',
        '메인보드 BIOS 업데이트'
    )
    CPU_OC = @(
        'BIOS 기본값(Load Optimized Defaults)으로 초기화 → 오버클럭/언더볼트 해제',
        '메인보드 BIOS 최신 버전으로 업데이트 (Intel 13·14세대는 마이크로코드 업데이트 필수)',
        'CPU 온도와 전압을 HWiNFO 로 확인',
        '계속되면 CPU/메인보드 점검'
    )
    THERMAL = @(
        '케이스 내부 먼지 청소, 팬이 모두 도는지 확인',
        'HWiNFO 로 부하 중 CPU/GPU 온도 확인 (GPU 85°C·CPU 95°C 이상이면 위험)',
        '써멀 페이스트 재도포, 케이스 공기 흐름 개선'
    )
    DISK = @(
        '중요한 자료를 즉시 백업',
        'CrystalDiskInfo 로 SMART 상태 확인 (주의/나쁨이면 교체)',
        'SSD 펌웨어 업데이트, SATA 케이블 교체',
        '관리자 명령 프롬프트에서 chkdsk C: /scan 실행'
    )
    DRIVER = @(
        'BlueScreenView 로 블루스크린 원인 드라이버(.sys) 확인 (메뉴)',
        '해당 드라이버(칩셋·랜·사운드·보안프로그램) 업데이트 또는 제거',
        '관리자 명령 프롬프트: sfc /scannow 후 DISM /Online /Cleanup-Image /RestoreHealth',
        '최근 설치한 프로그램/드라이버가 있다면 제거 또는 시스템 복원'
    )
}

# =====================================================================
#  수집 (Windows 전용)
# =====================================================================
function New-EmptyData {
    return [ordered]@{
        Meta = [ordered]@{ App = $script:AppName; Version = $script:AppVersion; Created = (Format-T (Get-Date)); Computer = $env:COMPUTERNAME; Days = 30; IsAdmin = $false; PS = "$($PSVersionTable.PSVersion)" }
        System = [ordered]@{}
        Gpus = @(); NvSmi = @(); Dimms = @(); Batteries = @()
        Shutdowns = @(); Unexpected = @(); CleanShutdowns = @(); Boots = @(); BugChecks = @(); Dumps = @()
        GpuEvents = @(); Whea = @(); DiskEvents = @(); Disks = @(); MemDiag = @()
        DriverInstalls = @(); AppCrashes = @(); OcTools = @(); Thermal = @(); GpuSensors = @(); Blackbox = @(); NvLogs = @()
        LogCoverage = $null   # 실제로 남아 있는 Windows 기록 기간 (System·Application 가장 오래된 기록·크기·지워진 시각)
        Encryption = $null    # 시스템 드라이브 BitLocker 상태 (BIOS·메인보드 작업 전 복구 키 안내용)
        Devices = @()         # 장치 관리자 문제 장치(코드 43·28 등)와 그래픽(디스플레이) 장치 — 이름·종류·코드·버스·제조사/제품 번호만

        Errors = @()
    }
}

# ---- 장치 관리자 문제 장치 (Win32_PnPEntity 의 ConfigManagerErrorCode = 장치 관리자의 노란 느낌표)
function Get-PnpIdInfo([string]$PnpId) {
    # 장치 경로에서 버스와 제조사·제품 번호(VEN_·DEV_ 또는 VID_·PID_)만 꺼냄. 뒤쪽 인스턴스 경로에는 일련번호가 들어갈 수 있어 버림 (순수 함수)
    $bus = ''; $ids = ''
    if ($PnpId) {
        $parts = $PnpId.Split([char]'\')
        $bus = $parts[0].Trim().ToUpperInvariant()
        if ($parts.Count -ge 2) {
            $m = [regex]::Match($parts[1], '(?i)(VEN_[0-9A-F]{4}&DEV_[0-9A-F]{4}|VID_[0-9A-F]{4}&PID_[0-9A-F]{4})')
            if ($m.Success) { $ids = $m.Value.ToUpperInvariant() }
        }
    }
    return [ordered]@{ Bus = $bus; Ids = $ids }
}
function Get-GpuVendorById([string]$Ids) {
    # 그래픽카드 제조사 PCI 번호: 10DE NVIDIA · 1002 AMD · 8086 Intel (그 밖은 '' — 가상 머신 화면·서버 관리 칩 등)
    if ($Ids -match '^VEN_10DE&') { return 'NVIDIA' }
    if ($Ids -match '^VEN_1002&') { return 'AMD' }
    if ($Ids -match '^VEN_8086&') { return 'Intel' }
    return ''
}
function Get-DeviceClassName([string]$PnpClass, [string]$ClassGuid) {
    # 장치 종류 (PNPClass 가 비어 있는 오래된 드라이버는 ClassGuid 로)
    if ($PnpClass) { return $PnpClass }
    switch ($ClassGuid.ToLowerInvariant()) {
        '{4d36e968-e325-11ce-bfc1-08002be10318}' { return 'Display' }
        '{4d36e972-e325-11ce-bfc1-08002be10318}' { return 'Net' }
        '{4d36e97b-e325-11ce-bfc1-08002be10318}' { return 'SCSIAdapter' }
        '{4d36e96a-e325-11ce-bfc1-08002be10318}' { return 'HDC' }
        '{4d36e967-e325-11ce-bfc1-08002be10318}' { return 'DiskDrive' }
        '{36fc9e60-c465-11cf-8056-444553540000}' { return 'USB' }
        '{4d36e96c-e325-11ce-bfc1-08002be10318}' { return 'MEDIA' }
        '{e0cbf06c-cd8b-4647-bb8a-263b43f0f974}' { return 'Bluetooth' }
        '{ca3e7ab9-b4c3-4ae6-8251-579ef933890f}' { return 'Camera' }
        '{6bdd1fc6-810f-11d0-bec7-08002be2092f}' { return 'Image' }
        '{c166523c-fe0c-4a94-a586-f1a80cfbbf3e}' { return 'AudioEndpoint' }
        '{eec5ad98-8080-425f-922a-dabf3de3f69a}' { return 'WPD' }
    }
    return ''
}
function ConvertTo-DeviceRecord($Name, [string]$PnpClass, [string]$ClassGuid, $Code, $Present, [string]$Service, [string]$PnpId) {
    # Win32_PnPEntity 한 줄 → 저장용 기록 (순수 함수). 블루투스로 연결된 기기·소리 입출력(블루투스 이어폰 이름이 붙음)·휴대 장치(휴대폰)
    # 이름에는 사람 이름이 들어갈 수 있어 일반 이름으로
    $ii = Get-PnpIdInfo $PnpId
    $cls = Get-DeviceClassName $PnpClass $ClassGuid
    $nm = ([string]$Name).Trim()
    if ($ii.Bus -match '^BTH') { $nm = '블루투스 연결 장치' }
    elseif ($cls -eq 'AudioEndpoint' -or $PnpId -match '^SWD\\MMDEVAPI\\') { $nm = '소리 입출력 장치' }
    elseif ($cls -eq 'WPD' -or $ii.Bus -eq 'WPDBUSENUM') { $nm = '휴대 장치(휴대폰·카메라 등)' }
    if (-not $nm) { $nm = $(if ($ii.Ids) { "$($ii.Bus) $($ii.Ids)" } else { '(이름 없음)' }) }
    if ($nm.Length -gt 120) { $nm = $nm.Substring(0, 120) }
    $c = Get-Num $Code
    return [ordered]@{ Name = $nm; Class = $cls; Code = $(if ($null -ne $c -and $c -ge 0 -and $c -le 100000) { [int]$c } else { 0 })
        Present = $(if ($Present -is [bool]) { $Present } else { $null }); Service = $Service; Bus = $ii.Bus; Ids = $ii.Ids }
}
function Get-DeviceCode($Dev) {
    # 기록의 오류 코드 (숫자가 아니거나 범위를 벗어나면 0)
    $c = Get-Num (Get-Prop $Dev 'Code')
    if ($null -eq $c -or $c -lt 0 -or $c -gt 100000) { return 0 }
    return [int]$c
}
function Test-BasicDisplayGpu($Dev) {
    # 제조사 드라이버 없이 Microsoft 기본 디스플레이 드라이버(BasicDisplay)로 동작하는 실제 그래픽카드 (PCI NVIDIA·AMD·Intel)
    return ([string](Get-Prop $Dev 'Service') -eq 'BasicDisplay' -and [string](Get-Prop $Dev 'Bus') -eq 'PCI' -and [bool](Get-GpuVendorById ([string](Get-Prop $Dev 'Ids'))))
}
function Get-CmProblemText($Code) {
    # 장치 관리자 오류 코드의 뜻 (Microsoft 문서 '장치 관리자의 오류 코드' 기준, 짧게)
    $c = Get-Num $Code
    if ($null -eq $c -or $c -lt 0 -or $c -gt 100000) { return '' }
    switch ([int]$c) {
        1 { return '설정이 잘못됨' }
        3 { return '드라이버 손상 또는 메모리 부족' }
        10 { return '장치를 시작할 수 없음' }
        12 { return '쓸 수 있는 자원이 부족함' }
        14 { return '다시 시작해야 작동함' }
        18 { return '드라이버를 다시 설치해야 함' }
        19 { return '레지스트리 설정이 손상됨' }
        21 { return 'Windows 가 장치를 제거하는 중' }
        22 { return '사용 안 함으로 설정됨' }
        24 { return '장치가 없거나 드라이버가 일부만 설치됨' }
        28 { return '드라이버가 설치되지 않음' }
        29 { return '펌웨어(BIOS)가 자원을 주지 않아 꺼짐' }
        31 { return '드라이버를 불러오지 못함' }
        32 { return '드라이버(서비스)가 꺼져 있음' }
        37 { return '드라이버 초기화 실패' }
        38 { return '이전 드라이버가 아직 메모리에 있음 (다시 시작 필요)' }
        39 { return '드라이버가 손상되었거나 없음' }
        40 { return '드라이버 서비스 정보가 잘못됨' }
        41 { return '드라이버는 불러왔지만 장치를 찾지 못함' }
        43 { return '장치가 문제를 보고해 Windows 가 중지함' }
        44 { return '프로그램·서비스가 장치를 끔' }
        45 { return '연결되어 있지 않음' }
        47 { return '안전 제거 준비 상태 (다시 연결 필요)' }
        48 { return '문제가 알려진 드라이버라 차단됨' }
        49 { return '레지스트리(시스템 하이브) 크기 초과' }
        52 { return '드라이버 디지털 서명을 확인할 수 없음' }
    }
    return "오류 코드 $([int]$c)"
}
function Get-DeviceClassText([string]$Class) {
    # 장치 종류를 쉬운 말로 (보고서 표·발견 사항)
    switch ($Class) {
        'Display' { return '그래픽' }
        'Net' { return '네트워크' }
        'Bluetooth' { return '블루투스' }
        'MEDIA' { return '소리·영상' }
        'AudioEndpoint' { return '소리 입출력' }
        'Camera' { return '카메라' }
        'Image' { return '카메라·스캐너' }
        'SCSIAdapter' { return '저장장치 컨트롤러' }
        'HDC' { return '저장장치 컨트롤러' }
        'DiskDrive' { return '디스크' }
        'System' { return '시스템 장치' }
        'HIDClass' { return '입력 장치' }
        'Keyboard' { return '키보드' }
        'Mouse' { return '마우스' }
        'Monitor' { return '모니터' }
        'SecurityDevices' { return '보안 장치(TPM)' }
        'Printer' { return '프린터' }
        'WPD' { return '휴대 장치' }
    }
    if ($Class) { return $Class }
    return '알 수 없음'
}
function Test-DeviceRecord($Dev) {
    # 판정·표에 쓸 수 있는 장치 기록인지 (손으로 고친 JSON 의 문자·숫자 칸은 건너뜀)
    return ($null -ne $Dev -and -not ($Dev -is [string]) -and -not ($Dev -is [ValueType]))
}
function Test-IntegratedGpuId([string]$Ids) {
    # CPU·칩셋에 붙은 내장 그래픽(빼서 바꿀 수 없음)인지 장치 번호로 (순수 함수)
    # Intel: 외장 Arc(DG1 4905~4908·Alchemist 56xx·Battlemage E2xx)가 아니면 내장. AMD: APU 내장 그래픽 번호대(1xxx·96xx~99xx). NVIDIA 등은 외장
    $m = [regex]::Match([string]$Ids, '^VEN_(8086|1002)&DEV_([0-9A-F]{4})$')
    if (-not $m.Success) { return $false }
    $dev = $m.Groups[2].Value
    if ($m.Groups[1].Value -eq '8086') { return -not ($dev -match '^(56|E2)' -or $dev -match '^490[5-8]$') }
    return ($dev -match '^(1|9[6-9])')
}
function Get-DeviceProblemFindings($Devices, [bool]$IsVM, [bool]$GpuEvidence, [bool]$CrashEvidence, [bool]$IsLaptop) {
    # 장치 관리자 문제 장치 → 발견 사항과 원인 점수 (순수 함수)
    # 연결 안 된 장치(45)·소프트웨어 장치(ROOT)·가상 머신 장치는 빼고, 가상 머신에서 실행했으면 모두 참고(감점·원인 점수 없음)로
    $fs = New-Object System.Collections.ArrayList; $pts = New-Object System.Collections.ArrayList
    $nodrv = New-Object System.Collections.ArrayList; $periph = New-Object System.Collections.ArrayList; $other = New-Object System.Collections.ArrayList
    $f = { param($lv, $cat, $t, $dt, $pen) [void]$fs.Add([ordered]@{ Level = $lv; Category = $cat; Title = $t; Detail = $dt; Penalty = $pen }) }
    $p = { param($cs, $n, $r) [void]$pts.Add([ordered]@{ Cause = $cs; Pts = $n; Reason = $r }) }
    foreach ($d in @(Get-Arr $Devices)) {
        if (-not (Test-DeviceRecord $d) -or (Get-Prop $d 'Present') -eq $false) { continue }
        $code = Get-DeviceCode $d
        $bus = [string](Get-Prop $d 'Bus'); $ids = [string](Get-Prop $d 'Ids'); $cls = [string](Get-Prop $d 'Class')
        if ($code -eq 45 -or $bus -in 'ROOT', 'VMBUS', 'HTREE' -or $ids -match '^(VEN_(1414|15AD|1234|80EE|1AF4|1B36)|VID_(0E0F|0627|80EE))&') { continue }
        $where = " (장치: $(Get-Prop $d 'Name'))"
        if ($code -eq 0) {
            if ($cls -eq 'Display' -and (Test-BasicDisplayGpu $d)) {
                & $f 'warn' 'GPU_DRIVER' '그래픽카드가 기본 디스플레이 드라이버로 동작 중 (제조사 드라이버 없음)' "그래픽카드 제조사(NVIDIA·AMD·Intel) 사이트에서 드라이버를 설치하세요. 설치해도 다시 기본 드라이버로 돌아가면 드라이버 충돌이나 그래픽카드 고장을 의심하세요. (장치: $(Get-GpuVendorById $ids) GPU [$ids])" 8
                if ($GpuEvidence -or $CrashEvidence) { & $p 'GPU_DRIVER' 10 '제조사 그래픽 드라이버 없음 (기본 디스플레이 드라이버)' }
            }
            continue
        }
        if ($code -in 18, 28) { [void]$nodrv.Add($d); continue }
        $mean = Get-CmProblemText $code
        if ($cls -eq 'Display') {
            if ($code -eq 43 -and $bus -eq 'PCI') {
                $lv43 = $(if ($GpuEvidence) { 'bad' } else { 'warn' }); $pen43 = $(if ($GpuEvidence) { 25 } else { 15 })
                if (Test-IntegratedGpuId $ids) {
                    # 내장 그래픽: 빼서 다른 슬롯·PC 에 꽂아 볼 수 없고 코드 43 은 대개 드라이버·BIOS 문제 → 그래픽 드라이버 원인만
                    & $p 'GPU_DRIVER' 15 '내장 그래픽 코드 43 (Windows 가 중지함)'
                    & $f $lv43 'GPU_DRIVER' '내장 그래픽이 Windows 에 의해 중지됨 (코드 43)' "그래픽 드라이버를 완전히 지우고(DDU 등) PC(노트북)·메인보드 제조사나 Intel·AMD 사이트의 그래픽 드라이버를 다시 설치하고, BIOS 업데이트도 확인하세요.$where" $pen43
                } else {
                    & $p 'GPU_HW' 15 '그래픽카드 코드 43 (Windows 가 중지함)'; & $p 'GPU_DRIVER' 15 '그래픽카드 코드 43 (Windows 가 중지함)'
                    # 노트북 그래픽 칩은 납땜되어 있어 다른 슬롯·PC 에서 확인할 수 없음 → 제조사 서비스센터
                    $adv = $(if ($IsLaptop) { '그래픽 드라이버를 완전히 지우고(DDU 등) 노트북 제조사 사이트의 그래픽 드라이버를 다시 설치하세요. 깨끗하게 설치한 드라이버로도 코드 43 이면 그래픽 칩 고장일 때가 많으니 제조사 서비스센터에서 점검받으세요.' }
                        else { '그래픽 드라이버를 완전히 지우고(DDU 등) 다시 설치하세요. 계속되면 다른 슬롯이나 다른 PC 에서 확인하세요 — 깨끗하게 설치한 드라이버로도 코드 43 이면 하드웨어 고장일 때가 많습니다.' })
                    & $f $lv43 'GPU_HW' '그래픽카드가 Windows 에 의해 중지됨 (코드 43)' "$adv$where" $pen43
                }
            } elseif ($code -in 10, 31, 39, 43, 48, 52) {
                & $p 'GPU_DRIVER' 10 "그래픽 드라이버 문제 (코드 $code)"
                & $f 'warn' 'GPU_DRIVER' "그래픽 드라이버 문제 (코드 $code)" "$mean. 그래픽 드라이버를 완전히 지우고 그래픽카드 제조사의 최신 드라이버를 다시 설치하세요.$where" 8
            } elseif ($code -eq 22) {
                & $f 'info' 'GPU_DRIVER' '그래픽 장치가 사용 안 함으로 설정됨 (코드 22)' "일부러 끈 것이 아니면 장치 관리자에서 이 장치를 '디바이스 사용'으로 바꾸세요.$where" 0
            } elseif ($code -eq 12) {
                & $f 'warn' 'GPU_HW' '그래픽카드가 자원 부족으로 작동하지 않음 (코드 12)' "BIOS 에서 Above 4G decoding(4G 이상 디코딩)을 켜거나 다른 슬롯에 꽂아 보세요. 그래픽카드를 여러 장 쓸 때 자주 생깁니다.$where" 5
            } else { [void]$other.Add($d) }
            continue
        }
        if ($cls -in 'SCSIAdapter', 'HDC', 'DiskDrive' -and $code -in 10, 43) {
            # USB 메모리·외장 케이스(UAS)·SD 카드는 PC 디스크 고장이 아님 (디스크 원인 점수 없이 주변 장치로 — 외장 디스크 상태·이벤트와 같은 기준)
            if ($bus -in 'USB', 'USBSTOR', 'SD', 'SDBUS' -or [string](Get-Prop $d 'Service') -in 'UASPStor', 'USBSTOR') { [void]$periph.Add($d); continue }
            & $p 'DISK' 10 "저장장치가 작동하지 않음 (코드 $code)"
            & $f 'warn' 'DISK' "저장장치가 작동하지 않음 (코드 $code)" "$mean. 자료를 먼저 백업하고, 메인보드 칩셋·저장장치(Intel RST·NVMe) 드라이버를 다시 설치한 뒤 디스크 연결(SATA 케이블·M.2 슬롯)을 확인하세요.$where" 10
            continue
        }
        if ($cls -in 'Net', 'Bluetooth', 'MEDIA', 'Camera', 'Image', 'USB' -and $code -in 10, 31, 39, 43, 52 -and $bus -notin 'SWD', 'SW', 'UMB') { [void]$periph.Add($d); continue }
        [void]$other.Add($d)
    }
    $lst = {
        param($xs, [bool]$withMean)
        $t = @($xs | Select-Object -First 5 | ForEach-Object { $c = Get-DeviceCode $_; "$(Get-Prop $_ 'Name') ($(Get-DeviceClassText ([string](Get-Prop $_ 'Class'))) · 코드 $c$(if ($withMean) { ": $(Get-CmProblemText $c)" }))" }) -join ', '
        if ($xs.Count -gt 5) { $t += " 외 $($xs.Count - 5) 개" }
        $t
    }
    if ($periph.Count) {
        & $f 'warn' 'DRIVER' "작동하지 않는 장치 $($periph.Count) 개" "$(& $lst $periph $true) — 장치 드라이버를 다시 설치하세요. USB 장치는 다른 포트·케이블로 연결해 보세요 (코드 43 USB 장치는 장치·케이블 불량이나 전원 부족일 때가 많음)." ([math]::Min(6, 3 * $periph.Count))
    }
    if ($nodrv.Count) {
        & $f 'info' 'DRIVER' "드라이버가 설치되지 않은 장치 $($nodrv.Count) 개" "$(& $lst $nodrv $false) — 메인보드(노트북) 제조사 사이트에서 칩셋·관리 엔진(MEI) 등 드라이버를 설치하세요." 0
    }
    if ($other.Count) {
        & $f 'info' 'DRIVER' "그 밖의 문제 장치 $($other.Count) 개" "$(& $lst $other $true) — 보고서의 '장치 관리자 문제 장치' 표를 참고하세요." 0
    }
    if ($IsVM) { foreach ($x in $fs) { $x.Level = 'info'; $x.Penalty = 0 }; $pts.Clear() }
    return [pscustomobject]@{ Findings = @($fs); Points = @($pts) }
}
function Get-DeviceProblemRows($Devices) {
    # 보고서 표: 장치 관리자에서 문제 표시가 있는 장치 + 기본 디스플레이 드라이버로 동작하는 그래픽카드 (연결 안 된 장치 제외)
    return @(foreach ($d in @(Get-Arr $Devices)) {
        if (-not (Test-DeviceRecord $d) -or (Get-Prop $d 'Present') -eq $false) { continue }
        $code = Get-DeviceCode $d
        $basic = ($code -eq 0 -and (Test-BasicDisplayGpu $d))
        if (($code -in 0, 45) -and -not $basic) { continue }
        $ids = [string](Get-Prop $d 'Ids')
        [ordered]@{ N = $(if ($basic) { "$(Get-GpuVendorById $ids) GPU [$ids]" } else { [string](Get-Prop $d 'Name') }); C = (Get-DeviceClassText ([string](Get-Prop $d 'Class')))
            K = $(if ($basic) { '-' } else { "$code" }); M = $(if ($basic) { '제조사 드라이버 없음 (Microsoft 기본 디스플레이 드라이버)' } else { Get-CmProblemText $code }) }
    })
}
function Get-VideoControllerKind([string]$Name, [string]$InfFilename, [string]$PnpId) {
    # 그래픽카드 목록에 넣을지 (순수 함수): 'normal' · 'basic'(제조사 드라이버 없이 기본 디스플레이 드라이버로 동작하는 PCI NVIDIA·AMD·Intel 그래픽카드) · 'skip'(가상·원격 화면, 디스플레이 장치 없음)
    # 한국어 Windows 는 이름이 'Microsoft 기본 디스플레이 어댑터'·'Microsoft 원격 디스플레이 어댑터' 라서 드라이버 파일(display.inf)로도 확인
    if ($InfFilename -eq 'display.inf' -or $Name -match 'Microsoft Basic Display|Microsoft 기본 디스플레이') {
        $ii = Get-PnpIdInfo $PnpId
        if ($ii.Bus -eq 'PCI' -and (Get-GpuVendorById $ii.Ids)) { return 'basic' }
        return 'skip'
    }
    if ($Name -match 'Microsoft Basic|Remote Display|Virtual|Parsec|Meta Virtual|원격 디스플레이') { return 'skip' }
    return 'normal'
}
function Get-GpuLabel($Gpu) {
    # 그래픽카드 표시 이름: 제조사 드라이버 없이 기본 디스플레이 드라이버로 동작 중이면 뒤에 '(기본 드라이버)'
    $n = [string](Get-Prop $Gpu 'Name')
    if ((Get-Prop $Gpu 'Basic') -eq $true) { return "$n (기본 드라이버)" }
    return $n
}

function ConvertTo-EncryptionInfo([string]$Source, $ProtectionStatus, $ConversionStatus, $RecoveryPassword, $ShellValue, [string]$Drive = 'C:') {
    # BitLocker 상태 → on(보호 켜짐)·suspended(일시 중단)·off·unknown (순수 함수)
    $prot = 'unknown'; $conv = $null
    if ($Source -eq 'wmi') {
        # Win32_EncryptableVolume: ProtectionStatus 0 꺼짐·1 켜짐·2 알 수 없음, ConversionStatus 0 해독됨·1 암호화됨·2 암호화 중·3 해독 중·4 암호화 일시 중지·5 해독 일시 중지
        $ps = Get-Num $ProtectionStatus; $cs = Get-Num $ConversionStatus; if ($null -ne $cs) { $conv = [int]$cs }
        if ($ps -eq 1) { $prot = 'on' }
        elseif ($ps -eq 0) {
            # 0 = 암호화 안 됨·암호화 진행 중·키가 풀려 있음 (Microsoft 문서). 다 암호화됐는데 보호가 꺼짐 = 일시 중단 (장치 암호화 '활성화 대기' 포함)
            # 암호화 중(2)·암호화 일시 중지(4)는 TPM 보호기가 이미 걸려 있을 수 있어 켜짐으로 봄 (BIOS 작업 전 주의 쪽 — 탐색기 값 3 '암호화 중'과 같게)
            $prot = $(if ($cs -eq 1) { 'suspended' } elseif ($cs -in 2, 4) { 'on' } else { 'off' })
        }
    } elseif ($Source -eq 'shell') {
        # 탐색기 속성 System.Volume.BitLockerProtection (공식 문서가 없는 값 — 경고가 아닌 안내에만): 1 켜짐 · 3 암호화 중 · 6 켜짐(잠김) · 5 일시 중단 · 2 꺼짐
        $sv = Get-Num $ShellValue
        if ($sv -in 1, 3, 6) { $prot = 'on' } elseif ($sv -eq 5) { $prot = 'suspended' } elseif ($sv -eq 2) { $prot = 'off' }
    }
    $rp = $(if ($Source -eq 'wmi' -and $RecoveryPassword -is [bool]) { $RecoveryPassword } else { $null })
    return [ordered]@{ Source = $Source; Drive = $Drive; Protection = $prot; Conversion = $conv; RecoveryPassword = $rp }
}
function Get-SystemEncryption {
    # 시스템 드라이브 BitLocker 상태 (읽기 전용 — 복구 키 값은 읽지 않고, 숫자 암호 보호기는 개수만 셀 뿐 ID 는 저장·기록하지 않으며, 설정도 바꾸지 않음)
    $drv = [string]$env:SystemDrive; if ($drv -notmatch '^[A-Za-z]:$') { $drv = 'C:' }
    try {
        $v = @(Get-CimInstance -Namespace 'root/CIMV2/Security/MicrosoftVolumeEncryption' -ClassName Win32_EncryptableVolume -Filter "DriveLetter='$drv'" -ErrorAction Stop) | Select-Object -First 1
        if ($v) {
            $rp = $null
            try {
                # 숫자 암호(48자리 복구 키) 보호기가 있는지만 셈 (KeyProtectorType 3)
                $k = Invoke-CimMethod -InputObject $v -MethodName GetKeyProtectors -Arguments @{ KeyProtectorType = [uint32]3 } -ErrorAction Stop
                if ($k.ReturnValue -eq 0) { $rp = (@($k.VolumeKeyProtectorID | Where-Object { $_ }).Count -gt 0) }
            } catch {}
            return (ConvertTo-EncryptionInfo 'wmi' $v.ProtectionStatus $v.ConversionStatus $rp -Drive $drv)
        }
    } catch {}
    try {
        # 관리자 권한이 없으면 WMI 를 못 읽음 → 탐색기 속성 (복구 키가 있는지는 모름)
        $sh = New-Object -ComObject Shell.Application
        $val = $sh.NameSpace("$drv\").Self.ExtendedProperty('System.Volume.BitLockerProtection')
        if ($null -ne $val) { return (ConvertTo-EncryptionInfo 'shell' -ShellValue $val -Drive $drv) }
    } catch {}
    return (ConvertTo-EncryptionInfo '' -Drive $drv)
}
function Get-EncryptionCaution($Enc, $IsAdmin) {
    # BIOS 업데이트·CMOS 초기화·메인보드 교체 안내가 나오는 프로그램이므로, BitLocker 가 켜져 있으면 복구 키부터 (안내만 — 감점·등급 영향 없음)
    if ($null -eq $Enc -or $Enc -is [string]) { return $null }
    $p = [string](Get-Prop $Enc 'Protection'); $rp = Get-Prop $Enc 'RecoveryPassword'; $src = [string](Get-Prop $Enc 'Source')
    $drv = [string](Get-Prop $Enc 'Drive'); if ($drv -notmatch '^[A-Za-z]:$') { $drv = 'C:' }
    $why = 'BIOS 업데이트·설정 초기화(CMOS)·메인보드나 CPU 교체 뒤에는 복구 키를 묻는 화면이 뜰 수 있고, 키가 없으면 데이터를 잃습니다.'
    if ($p -eq 'on') {
        if ($src -eq 'wmi' -and $rp -is [bool] -and -not $rp) {
            return [ordered]@{ Level = 'warn'; Title = 'BitLocker 복구 키(숫자 암호) 없음 — BIOS 작업 전에 복구 키를 만들어 백업하세요'
                Detail = "시스템 드라이브가 BitLocker 로 암호화돼 있는데 48자리 복구 키가 없습니다. $why 관리자 명령 프롬프트에서 'manage-bde -protectors -add $drv -RecoveryPassword' 로 복구 키를 만들고 Microsoft 계정·USB·종이에 백업하세요 (이 프로그램은 설정을 바꾸지 않습니다)." }
        }
        return [ordered]@{ Level = 'info'; Title = 'BitLocker 암호화 켜짐 — BIOS 업데이트·초기화·메인보드 교체 전에 복구 키(48자리)를 확인하세요'
            Detail = "시스템 드라이브가 BitLocker 로 암호화돼 있습니다. $why 복구 키는 Microsoft 계정(account.microsoft.com → 장치 → 복구 키)이나 회사 계정·인쇄본·USB 에 있습니다.$(if ($rp -isnot [bool]) { if ($IsAdmin -eq $false) { ' (관리자 권한 없이 확인해 복구 키가 있는지는 확인하지 못함)' } else { ' (복구 키가 있는지는 확인하지 못함)' } })" }
    }
    if ($p -eq 'suspended') {
        return [ordered]@{ Level = 'info'; Title = 'BitLocker 일시 중단 상태'
            Detail = '드라이브는 암호화돼 있지만 보호가 잠시 꺼져 있어 지금은 BIOS 작업으로 복구 화면이 뜨지 않습니다. 보호가 다시 켜지면(재부팅·Microsoft 계정 로그인 뒤) 같은 주의가 필요하니 복구 키를 미리 확인해 두세요.' }
    }
    return $null
}
function Get-EncryptionBanner($Data) {
    # 보고서 머리말('지금 할 일' 바로 아래)·'가장 의심되는 원인'(해결 순서에 BIOS·메인보드 작업이 나옴) 위와 상담용 요약의 한 줄
    $e = Get-Prop $Data 'Encryption'; if ($null -eq $e -or $e -is [string]) { return '' }
    if ([string](Get-Prop $e 'Protection') -ne 'on') { return '' }
    $rp = Get-Prop $e 'RecoveryPassword'
    if ([string](Get-Prop $e 'Source') -eq 'wmi' -and $rp -is [bool] -and -not $rp) { return 'BitLocker 켜짐 · 복구 키 없음: BIOS 업데이트·초기화·메인보드 교체 전에 복구 키를 만들어 백업하세요' }
    return 'BitLocker 켜짐: BIOS 업데이트·초기화·메인보드 교체 전에 48자리 복구 키를 먼저 확인하세요'
}
function Get-EncryptionText($Enc, $IsAdmin) {
    # 보고서 '시스템 정보'의 BitLocker 줄 (예전 JSON 은 줄 없음)
    if ($null -eq $Enc -or $Enc -is [string]) { return '' }
    $rp = Get-Prop $Enc 'RecoveryPassword'
    switch ([string](Get-Prop $Enc 'Protection')) {
        'on' {
            $t = $(if ($rp -is [bool]) { if ($rp) { '켜짐 (복구 키 있음)' } else { '켜짐 (복구 키 없음)' } } elseif ($IsAdmin -eq $false) { '켜짐 (복구 키 확인은 관리자 권한 필요)' } else { '켜짐 (복구 키 확인 못 함)' })
            if ((Get-Num (Get-Prop $Enc 'Conversion')) -in 2, 4) { $t += ' · 암호화 진행 중' }
            return $t
        }
        'suspended' { return '일시 중단' }
        'off' { return '꺼짐' }
    }
    if ($IsAdmin -eq $false) { return '알 수 없음 (관리자 권한 필요)' }
    return '알 수 없음'
}
function Get-EventQueryStatus($ErrorRecord) {
    # Get-WinEvent 실패 이유 (순수 함수): none 기록 없음(정상) · missing 로그·공급자 없음(정상, 예: AMD PC 의 nvlddmkm) · denied 권한 없음 · error 그 밖
    if ($null -eq $ErrorRecord) { return 'ok' }
    $id = [string]$ErrorRecord.FullyQualifiedErrorId; $ex = $ErrorRecord.Exception
    if ($id -match 'NoMatchingEventsFound') { return 'none' }
    if ($id -match 'NoMatchingLogs?Found|NoMatchingProviders?Found|LogNotFound|ProviderNotFound' -or ($ex -and $ex.GetType().Name -match 'EventLogNotFoundException')) { return 'missing' }
    if ($ex -is [UnauthorizedAccessException] -or ($ex -and $ex.InnerException -is [UnauthorizedAccessException]) -or $id -match 'Unauthorized|AccessDenied') { return 'denied' }
    return 'error'
}
function New-EventXPath([string]$Provider, [datetime]$Since, [int[]]$NotIds) {
    # Get-WinEvent -FilterXPath 질의 (공급자·기간 + 뺄 이벤트 ID) — 해시 필터로는 'ID 가 아닌 것'을 고를 수 없음
    $c = @()
    if ($Provider) { $c += "Provider[@Name='$Provider']" }
    foreach ($i in @($NotIds)) { $c += "EventID!=$i" }
    $c += "TimeCreated[timediff(@SystemTime) <= $([int64][math]::Max([double]0, ((Get-Date) - $Since).TotalMilliseconds))]"
    return "*[System[$($c -join ' and ')]]"
}
function Get-EventsSafe([string]$Log, $Ids, [string]$Provider, [datetime]$Since, [int]$Max = 500, [string]$XPath) {
    $st = 'ok'; $r = @()
    try {
        if ($XPath) { $r = @(Get-WinEvent -LogName $Log -FilterXPath $XPath -MaxEvents $Max -ErrorAction Stop) }
        else {
            $f = @{ LogName = $Log; StartTime = $Since }
            if ($Ids) { $f.Id = $Ids }
            if ($Provider) { $f.ProviderName = $Provider }
            $r = @(Get-WinEvent -FilterHashtable $f -MaxEvents $Max -ErrorAction Stop)
        }
    } catch { $st = Get-EventQueryStatus $_; $r = @() }   # 기록이 없으면 예외가 나므로 빈 배열
    # 읽지 못한 기록·상한(최근 N 건)에 걸린 기록을 남김 — 보고서가 읽은 것보다 많이 말하지 않도록 (수집 중에만)
    if ($null -ne $script:EventQueryStats) {
        $idt = (@($Ids | Where-Object { $null -ne $_ }) -join ',')
        if ($XPath -and -not $idt) { $idt = (@([regex]::Matches($XPath, 'EventID!=(\d+)') | ForEach-Object { '!' + $_.Groups[1].Value }) -join ',') }   # XPath 로 뺀 ID (WHEA '17 제외')
        [void]$script:EventQueryStats.Add([ordered]@{ Log = $Log; Provider = $Provider; Ids = $idt; Status = $st; Count = $r.Count; Max = $Max; Capped = ($st -eq 'ok' -and $r.Count -ge $Max) })
    }
    return $r
}
function Get-EventData($e) {
    # 이벤트의 EventData 를 이름 → 값 사전으로 (속성 순서는 Windows 버전마다 다를 수 있음)
    $h = @{}
    try {
        $x = [xml]$e.ToXml()
        foreach ($d in $x.Event.EventData.Data) { if ($d.Name) { $h[[string]$d.Name] = [string]$d.'#text' } }
    } catch {}
    return $h
}
function Get-EventText($e) {
    $t = $e.Message
    if (-not $t) { $t = (($e.Properties | ForEach-Object { [string]$_.Value }) -join ' ') }
    return [string]$t
}

function Get-BugParamsFromText([string]$Text) {
    # 'The bugcheck was: 0x00000124 (0x0, 0xffff..., 0xbe000000, 0x800400)' 의 매개변수 4개 (WhoCrashed 처럼 해석에 사용)
    $m = [regex]::Match([string]$Text, '0x[0-9a-fA-F]{8}\s*\(\s*(0x[0-9a-fA-F]+)\s*,\s*(0x[0-9a-fA-F]+)\s*,\s*(0x[0-9a-fA-F]+)\s*,\s*(0x[0-9a-fA-F]+)\s*\)')
    if (-not $m.Success) { return @() }
    return @(1..4 | ForEach-Object { $m.Groups[$_].Value.ToLowerInvariant() })
}
function ConvertFrom-HexParam([string]$Hex) {
    $v = [uint64]0
    if ($Hex -and [uint64]::TryParse(($Hex -replace '^0x', ''), [Globalization.NumberStyles]::HexNumber, [Globalization.CultureInfo]::InvariantCulture, [ref]$v)) { return $v }
    return $null
}
function ConvertTo-NtStatus($v) {
    # 매개변수의 아래 32비트(NTSTATUS) — 64비트 Windows 는 0xffffffffc0000005 처럼 부호 확장해 기록하므로 끝 8자리만 봄
    if ($null -eq $v) { return $null }
    $h = $(if ($v -is [string]) { $v.Trim() -replace '^0[xX]', '' } else { try { '{0:x}' -f $v } catch { '' } })
    if ($h -notmatch '^[0-9a-fA-F]+$') { return $null }
    if ($h.Length -gt 8) { $h = $h.Substring($h.Length - 8) }
    $r = [uint32]0
    if ($h -and [uint32]::TryParse($h, [Globalization.NumberStyles]::HexNumber, [Globalization.CultureInfo]::InvariantCulture, [ref]$r)) { return $r }
    return $null
}
function Get-VminRule {
    # Intel 13·14세대 데스크톱 전압(Vmin) 불안정 — Intel 발표 기준을 한곳에서 관리 (릴리스 전에 Intel 최신 안내 확인)
    #  서명 0xB0671 (Raptor Lake B0) · 0x12B 근본 수정 · Intel 현재 권장 0x12F 이상 (메인보드 BIOS 로 배포)
    return @{ Sig = 0xB0671; Fix = 0x12B; Recommended = 0x12F }
}
function ConvertFrom-UpdateRevision($Value) {
    # 레지스트리 HKLM\HARDWARE\DESCRIPTION\System\CentralProcessor\0 의 마이크로코드 리비전 → 정수 (순수 함수)
    #  'Update Revision'·'Previous Update Revision' (REG_BINARY): 8바이트(Windows 10·예전 11 — MSR 0x8B 값, 리비전은 뒤 4바이트) 또는 4바이트(새 Windows 11)
    #  'Current Record Version'·'Firmware Record Version' (REG_DWORD). 0·0xFFFFFFFF·없음은 모름($null)
    if ($null -eq $Value) { return $null }
    $r = $null
    if ($Value -is [array]) {
        $b = $null; try { $b = [byte[]]$Value } catch { return $null }
        if ($b.Length -ge 8) { $r = [int64][BitConverter]::ToUInt32($b, 4); if ($r -eq 0) { $r = [int64][BitConverter]::ToUInt32($b, 0) } }   # 뒤 4바이트가 0 이면 앞 4바이트 (AMD)
        elseif ($b.Length -ge 4) { $r = [int64][BitConverter]::ToUInt32($b, 0) }
    } else {
        try { $r = [int64]$Value -band [int64]4294967295 } catch { return $null }   # DWORD 는 Int32 로 읽혀 음수일 수 있음
    }
    if ($null -eq $r -or $r -eq 0 -or $r -eq [int64]4294967295) { return $null }
    return $r
}
function Get-CpuSignature([string]$ProcessorId, [string]$Identifier) {
    # CPU 서명 = CPUID 1 EAX (패밀리·모델·스테핑) (순수 함수)
    #  Win32_Processor.ProcessorId 는 EDX 8자리 + EAX 8자리 (예: BFEBFBFF000B0671), 없으면 'Intel64 Family 6 Model 183 Stepping 1' 에서 계산
    $id = "$ProcessorId".Trim()
    if ($id -match '^[0-9A-Fa-f]{16}$') {
        $eax = [Convert]::ToInt64($id.Substring(8, 8), 16) -band 0x0FFF3FFF   # 프로세서 종류·예약 비트 제외
        if ($eax -ne 0) { return [int64]$eax }
    }
    if ("$Identifier" -match 'Family (\d+) Model (\d+) Stepping (\d+)') {
        $f = [int]$Matches[1]; $m = [int]$Matches[2]; $s = [int]$Matches[3]
        if ($f -lt 1 -or $f -gt 270 -or $m -gt 255 -or $s -gt 15) { return $null }
        if ($f -ne 6 -and $f -lt 15 -and $m -gt 15) { return $null }   # 확장 모델은 패밀리 6·15 이상만
        $bf = [math]::Min($f, 15); $ef = $f - $bf   # 패밀리 15 넘는 부분은 확장 패밀리 (AMD)
        return [int64](($ef -shl 20) -bor (($m -shr 4) -shl 16) -bor ($bf -shl 8) -bor (($m -band 15) -shl 4) -bor $s)
    }
    return $null
}
function Get-MicrocodeInfo([string]$ProcessorId, $Reg) {
    # CPU 서명·지금 쓰는 마이크로코드·BIOS 가 넣은 마이크로코드 → '0xB0671' 같은 글자, 모르면 '' (순수 함수 — 레지스트리는 부르는 쪽에서 읽어 넘김)
    #  새 Windows 11: 'Current Record Version'(실행 중)·'Firmware Record Version'(BIOS), 그 전: 'Update Revision'·'Previous Update Revision'
    $sig = Get-CpuSignature $ProcessorId ([string](Get-Prop $Reg 'Identifier'))
    $cur = ConvertFrom-UpdateRevision (Get-Prop $Reg 'Current Record Version'); if ($null -eq $cur) { $cur = ConvertFrom-UpdateRevision (Get-Prop $Reg 'Update Revision') }
    $fw = ConvertFrom-UpdateRevision (Get-Prop $Reg 'Firmware Record Version'); if ($null -eq $fw) { $fw = ConvertFrom-UpdateRevision (Get-Prop $Reg 'Previous Update Revision') }
    $hx = { param($v) if ($null -eq $v) { '' } else { '0x{0:X}' -f $v } }
    return [ordered]@{ Sig = (& $hx $sig); Rev = (& $hx $cur); BiosRev = (& $hx $fw) }
}
function Get-RaptorVminStatus($Data) {
    # Intel 13·14세대 데스크톱 전압(Vmin) 불안정 대상인지와 지금 마이크로코드 상태: old(0x12B 전)·partial(0x12B~0x12F 전)·ok·unknown (순수 함수)
    #  대상 = Intel 이 보증을 연장한 데스크톱 24개 모델 (i9-13900·14900, i7-13700·14700 의 K/KF/KS/F/일반형, i7-13790F·14790F, i5-13600K/KF·14600K/KF)
    #  T·E·TE·H·HX·U·P·i5 일반형·i3 는 대상 아님. 서명을 알면 0xB0671 일 때만, 가상 머신은 판단하지 않음
    $res = [ordered]@{ Applies = $false; Rev = $null; BiosRev = $null; State = '' }
    $sys = Get-Prop $Data 'System'; $k = Get-VminRule
    if ([bool](Get-Prop $sys 'IsVM')) { return $res }
    if ([string](Get-Prop $sys 'CPU') -notmatch '(?<![\w-])(i9-1[34]900(KS|KF|K|F)?|i7-1[34]700(KF|K|F)?|i7-1[34]790F|i5-1[34]600(KF|K))(?!\w)') { return $res }
    $sig = ConvertFrom-HexParam ([string](Get-Prop $sys 'CpuSig'))
    if ($null -ne $sig -and $sig -ne $k.Sig) { return $res }   # 다른 서명 (자료가 서로 안 맞음) — 넘겨짚지 않음
    $res.Applies = $true
    $res.Rev = ConvertFrom-HexParam ([string](Get-Prop $sys 'Microcode')); $res.BiosRev = ConvertFrom-HexParam ([string](Get-Prop $sys 'MicrocodeBios'))
    $res.State = $(if ($null -eq $res.Rev -or $res.Rev -eq 0) { 'unknown' } elseif ($res.Rev -lt $k.Fix) { 'old' } elseif ($res.Rev -lt $k.Recommended) { 'partial' } else { 'ok' })
    return $res
}
function Get-MicrocodeText($Sys) {
    # 보고서 '시스템 정보'의 CPU 서명·마이크로코드 줄 (예전 JSON 은 줄 없음)
    $sig = [string](Get-Prop $Sys 'CpuSig'); $rev = [string](Get-Prop $Sys 'Microcode'); $bios = [string](Get-Prop $Sys 'MicrocodeBios')
    if (-not $sig -and -not $rev) { return '' }
    $t = "$(if ($sig) { $sig } else { '-' }) / $(if ($rev) { $rev } else { '-' })"
    $rv = ConvertFrom-HexParam $rev; $bv = ConvertFrom-HexParam $bios
    if ($null -ne $rv -and $null -ne $bv -and $rv -gt $bv) { $t += " (BIOS 가 넣은 것은 $bios — Windows 가 더 새 마이크로코드를 넣음)" }
    return $t
}
function Get-BugParamHint([string]$Code, $Params) {
    # 블루스크린 매개변수로 원인을 한 단계 더 좁힘 (흔한 코드만, 모르면 빈 값)
    $p = @($Params | ForEach-Object { ConvertFrom-HexParam $_ })
    if ($p.Count -lt 1 -or $null -eq $p[0]) { return '' }
    switch ($Code) {
        '0x124' {
            switch ($p[0]) { 0 { return 'CPU 내부 하드웨어 오류(Machine Check) — CPU·전압·오버클럭·쿨러' } 3 { return '하드웨어 비마스크 인터럽트(NMI) — 메인보드·확장 카드' } 4 { return 'PCIe 장치 오류 — 그래픽카드·NVMe SSD·슬롯·라이저 케이블' } default { return '' } }
        }
        '0x101' { if ($p.Count -ge 4 -and $null -ne $p[3]) { return "CPU 코어 $($p[3]) 번이 응답하지 않음 — CPU·전압·오버클럭" } }
        { $_ -in '0x7a', '0x77' } { return (Get-InpageStatus $Code $Params) }
        '0x9f' { if ($p[0] -eq 3) { return '장치가 절전·깨우기 전환을 끝내지 못함 — 장치 드라이버(USB·네트워크·그래픽) 업데이트' } elseif ($p[0] -eq 4) { return '전원 전환 시간 초과 — 저장장치·칩셋 드라이버' } }
        '0x133' { if ($p[0] -eq 0) { return '한 드라이버 작업이 너무 오래 걸림 — 저장장치(SSD 펌웨어)·네트워크 드라이버' } elseif ($p[0] -eq 1) { return '드라이버 작업이 누적되어 시간 초과 — 저장장치·칩셋 드라이버' } }
        '0x1a' { if ($p[0] -eq 0x41790) { return '메모리 페이지 표 손상 — RAM 불량에서 흔함 (XMP 끄고 RAM 검사)' } elseif ($p[0] -eq 0x61941) { return '잘못된 메모리 주소 참조 — 드라이버 또는 RAM' } }
        { $_ -in '0x1e', '0x3b', '0x7e', '0x8e', '0x1000007e', '0x1000008e' } { $st = ConvertTo-NtStatus @($Params)[0]; if ($st -eq [uint32]3221225477) {   # 0xC0000005 (PowerShell 은 0xc0000005 를 음수 Int32 로 읽으므로 10진수, 부호 확장 0xffffffffc0000005 포함)
 return '잘못된 메모리 접근(Access violation) — 드라이버 또는 RAM' } elseif ($st -eq [uint32]2147483651) { return '디버그 중단점 — 드라이버 오류' }
            elseif ($st -eq [uint32]3221225501) { return '잘못된 CPU 명령(Illegal instruction) — CPU 불안정(전압·오버클럭) 또는 드라이버' } }   # 0xC000001D
    }
    return ''
}
function Read-MinidumpBugParams([string]$Path) {
    # 미니덤프 헤더의 매개변수 4개 (PAGEDU64: 0x40~, PAGEDUMP: 0x24~)
    try {
        $fs = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite')
        try { $buf = New-Object byte[] 0x60; [void]$fs.Read($buf, 0, $buf.Length) } finally { $fs.Dispose() }
        $sig = [Text.Encoding]::ASCII.GetString($buf, 0, 8)
        if ($sig -eq 'PAGEDU64') { return @(0..3 | ForEach-Object { '0x{0:x}' -f [BitConverter]::ToUInt64($buf, 0x40 + 8 * $_) }) }
        if ($sig -eq 'PAGEDUMP') { return @(0..3 | ForEach-Object { '0x{0:x}' -f [BitConverter]::ToUInt32($buf, 0x24 + 4 * $_) }) }
    } catch {}
    return @()
}
function Read-MinidumpBugCode([string]$Path) {
    # 커널 미니덤프 헤더에서 BugCheck 코드 직접 읽기 (PAGEDU64: 0x38, PAGEDUMP: 0x20)
    try {
        $fs = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite')
        try {
            $buf = New-Object byte[] 0x60
            [void]$fs.Read($buf, 0, $buf.Length)
        } finally { $fs.Dispose() }
        $sig = [Text.Encoding]::ASCII.GetString($buf, 0, 8)
        if ($sig -eq 'PAGEDU64') { return (Format-BugCode ([BitConverter]::ToUInt32($buf, 0x38))) }
        if ($sig -eq 'PAGEDUMP') { return (Format-BugCode ([BitConverter]::ToUInt32($buf, 0x20))) }
    } catch {}
    return ''
}

$script:GpuPerfSource = @'
using System;
using System.Runtime.InteropServices;
public static class PCCheckGpuPerf {
    [StructLayout(LayoutKind.Sequential)] struct LUID { public uint Low; public int High; }
    [StructLayout(LayoutKind.Sequential)] struct ADAPTERINFO { public uint hAdapter; public LUID Luid; public uint NumOfSources; public int Precise; }
    [StructLayout(LayoutKind.Sequential)] struct ENUM2 { public uint NumAdapters; public IntPtr pAdapters; }
    [StructLayout(LayoutKind.Sequential)] struct QUERY { public uint hAdapter; public int Type; public IntPtr pData; public uint Size; }
    [StructLayout(LayoutKind.Sequential)] struct CLOSE { public uint hAdapter; }
    [StructLayout(LayoutKind.Sequential)] public struct PERF {
        public uint PhysicalAdapterIndex; public ulong MemoryFrequency; public ulong MaxMemoryFrequency; public ulong MaxMemoryFrequencyOC;
        public ulong MemoryBandwidth; public ulong PCIEBandwidth; public uint FanRPM; public uint Power; public uint Temperature; public byte PowerStateOverride; }
    [DllImport("gdi32.dll")] static extern int D3DKMTEnumAdapters2(ref ENUM2 e);
    [DllImport("gdi32.dll")] static extern int D3DKMTQueryAdapterInfo(ref QUERY q);
    [DllImport("gdi32.dll")] static extern int D3DKMTCloseAdapter(ref CLOSE c);
    // 반환: 어댑터마다 { 온도(0.1도), 팬 RPM, 전력(0.1%) } — 실패한 항목은 -1
    public static long[][] Read() {
        ENUM2 e = new ENUM2();
        if (D3DKMTEnumAdapters2(ref e) != 0 || e.NumAdapters == 0) return new long[0][];
        int sz = Marshal.SizeOf(typeof(ADAPTERINFO));
        IntPtr buf = Marshal.AllocHGlobal(sz * (int)e.NumAdapters);
        try {
            e.pAdapters = buf;
            if (D3DKMTEnumAdapters2(ref e) != 0) return new long[0][];
            long[][] res = new long[e.NumAdapters][];
            for (int i = 0; i < e.NumAdapters; i++) {
                ADAPTERINFO ai = (ADAPTERINFO)Marshal.PtrToStructure(new IntPtr(buf.ToInt64() + i * sz), typeof(ADAPTERINFO));
                res[i] = new long[] { -1, -1, -1 };
                PERF perf = new PERF();
                int psz = Marshal.SizeOf(typeof(PERF));
                IntPtr p = Marshal.AllocHGlobal(psz);
                try {
                    Marshal.StructureToPtr(perf, p, false);
                    QUERY q = new QUERY(); q.hAdapter = ai.hAdapter; q.Type = 62; q.pData = p; q.Size = (uint)psz;  // KMTQAITYPE_ADAPTERPERFDATA
                    if (D3DKMTQueryAdapterInfo(ref q) == 0) {
                        perf = (PERF)Marshal.PtrToStructure(p, typeof(PERF));
                        res[i][0] = perf.Temperature; res[i][1] = perf.FanRPM; res[i][2] = perf.Power;
                    }
                } catch { } finally { Marshal.FreeHGlobal(p); }
                CLOSE c = new CLOSE(); c.hAdapter = ai.hAdapter; try { D3DKMTCloseAdapter(ref c); } catch { }
            }
            return res;
        } finally { Marshal.FreeHGlobal(buf); }
    }
}
'@
function Get-GpuSensors {
    # 제조사와 무관한 GPU 온도/팬 (Windows 10 2004+ 의 작업 관리자와 같은 출처). 지원 안 되면 빈 결과
    $out = @()
    try {
        if (-not ('PCCheckGpuPerf' -as [type])) { Add-Type -TypeDefinition $script:GpuPerfSource -ErrorAction Stop }
        $rows = [PCCheckGpuPerf]::Read()
        for ($i = 0; $i -lt $rows.Length; $i++) {
            $t = $rows[$i][0] / 10.0
            if ($t -ge 5 -and $t -le 125) { $out += [ordered]@{ Index = $i; TempC = [math]::Round($t, 1); FanRPM = $(if ($rows[$i][1] -gt 0 -and $rows[$i][1] -lt 10000) { $rows[$i][1] } else { $null }) } }
        }
    } catch { Write-PCLog "gpu sensors: $($_.Exception.Message)" }
    return $out
}
function Test-DisplayDriverMessage([string]$Text) {
    # 드라이버 설치 기록(UserPnp 20001)이 '그래픽(디스플레이) 드라이버'인지 판별
    # 제조사 이름만으로는 칩셋·SATA·HDMI 오디오 드라이버까지 섞이므로, 디스플레이 INF 이름·장치명 기준으로 판단
    if (-not $Text) { return $false }
    if ($Text -match '(?i)audio|오디오|\bHDMI\b.*sound|SATA|AHCI|GPIO|SMBus|chipset|칩셋|USB|PSP|PCI Express Root|Bluetooth|Ethernet|Wi-?Fi|Network') { return $false }
    if ($Text -match '(?i)\bnv_disp\w*\.inf|\bnvlt\w*\.inf|\bnvdm\w*\.inf|\bnvami\w*\.inf|\bu\d{6,7}\.inf|\biigd\w*\.inf|\bigdlh\w*\.inf|\bcui_dch\.inf|\bamdkmdag') { return $true }
    return ($Text -match '(?i)Display adapter|디스플레이 어댑터|\bGeForce\b|\bRadeon\b|\bQuadro\b|\bRTX\b|\bGTX\b|Intel\(R\).*(Graphics|Arc)|\bArc\(TM\)|Intel Arc')
}
function Test-IsAdmin {
    try { return [bool](([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) }
    catch { return $false }
}
function Invoke-Collect {

    param([int]$Days = 30, [scriptblock]$Progress)
    $D = New-EmptyData
    $D.Meta.Days = $Days
    $D.Meta.IsAdmin = Test-IsAdmin
    $since = (Get-Date).AddDays(-$Days)
    $script:EventQueryStats = [System.Collections.Generic.List[object]]::new()   # Get-EventsSafe 가 읽기 결과를 남김 (PS7 에서 New-Object 목록을 @() 로 감싸면 오류)

    $steps = @(
        @{ Name = '시스템 정보';            Run = {
            $os = Get-CimInstance Win32_OperatingSystem
            $cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
            $cs = Get-CimInstance Win32_ComputerSystem
            $mb = Get-CimInstance Win32_BaseBoard
            $bios = Get-CimInstance Win32_BIOS
            $plan = ''
            try { $plan = ((powercfg /getactivescheme) -replace '^.*\(|\)\s*$', '') } catch {}
            $dumpCfg = $null
            try { $dumpCfg = [int](Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\CrashControl' -ErrorAction Stop).CrashDumpEnabled } catch {}
            $pageFiles = $null
            try { $pageFiles = @(Get-CimInstance Win32_PageFileUsage -ErrorAction Stop).Count } catch {}
            $fast = $null
            try { $fast = [int](Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' -ErrorAction Stop).HiberbootEnabled } catch {}
            $D.System = [ordered]@{
                OS = $os.Caption; Build = $os.BuildNumber; Version = $os.Version
                CPU = ($cpu.Name -replace '\s+', ' ').Trim(); Cores = $cpu.NumberOfCores; Threads = $cpu.NumberOfLogicalProcessors
                Board = ("$($mb.Manufacturer) $($mb.Product)").Trim(); BIOS = $bios.SMBIOSBIOSVersion; BIOSDate = (Format-T $bios.ReleaseDate)
                RamGB = [math]::Round($cs.TotalPhysicalMemory / 1GB, 1)
                LastBoot = (Format-T $os.LastBootUpTime); PowerPlan = $plan; FastStartup = $fast; InstallDate = (Format-T $os.InstallDate)   # 설치·대형 업데이트 날짜 (기록이 그 뒤로만 있는지 확인)
                Model = ("$($cs.Manufacturer) $($cs.Model)").Trim()
                CrashDump = $dumpCfg; PageFiles = $pageFiles
                MachineId = (Get-MachineIdHash ([string](Get-CimInstance Win32_ComputerSystemProduct -ErrorAction SilentlyContinue).UUID))
                IsLaptop = [bool]($cs.PCSystemType -eq 2)   # 2 = Mobile (노트북)
                IsVM = [bool]($cs.HypervisorPresent -and ("$($cs.Manufacturer) $($cs.Model)" -match 'Virtual|VMware|QEMU|KVM|Xen|Parallels|VirtualBox|Hyper-V|Amazon EC2|Google Compute'))
            }
            # CPU 서명(CPUID)·마이크로코드 리비전 — Intel 13·14세대 전압 문제 확인용 (레지스트리 읽기만)
            $cpuReg = $null; try { $cpuReg = Get-ItemProperty 'HKLM:\HARDWARE\DESCRIPTION\System\CentralProcessor\0' -ErrorAction Stop } catch {}
            $mc = Get-MicrocodeInfo ([string]$cpu.ProcessorId) $cpuReg
            $D.System.CpuSig = $mc.Sig; $D.System.Microcode = $mc.Rev; $D.System.MicrocodeBios = $mc.BiosRev
            $D.Batteries = @(Get-BatteryInfo)
        } }
        @{ Name = '그래픽카드';             Run = {
            $reg = @{}
            $classKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}'
            Get-ChildItem $classKey -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -match '^\d{4}$' } | ForEach-Object {
                $p = Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue
                if ($p.DriverDesc) {
                    $m = $p.'HardwareInformation.qwMemorySize'
                    if (-not $m) { $m = $p.'HardwareInformation.MemorySize'; if ($m -is [byte[]]) { $m = [BitConverter]::ToUInt32($m, 0) } }
                    if ($m) { $reg[$p.DriverDesc] = [double]$m }
                }
            }
            $list = @()
            foreach ($v in Get-CimInstance Win32_VideoController) {
                # 제조사 드라이버 없이 기본 디스플레이 드라이버로 동작하는 실제 그래픽카드는 숨기지 않고 '기본 드라이버'로 표시 (가상·원격 화면은 제외)
                $kind = Get-VideoControllerKind ([string]$v.Name) ([string]$v.InfFilename) ([string]$v.PNPDeviceID)
                if ($kind -eq 'skip') { continue }
                if ($kind -eq 'basic') {
                    $vid = Get-PnpIdInfo ([string]$v.PNPDeviceID); $bv = Get-GpuVendorById $vid.Ids
                    $list += [ordered]@{ Name = "$bv GPU [$($vid.Ids)]"; Vendor = $bv; VramGB = $null; Driver = $v.DriverVersion; DriverDate = (Format-T $v.DriverDate); Status = $v.Status; Basic = $true }
                    continue
                }
                $vram = $null
                if ($reg.ContainsKey($v.Name)) { $vram = $reg[$v.Name] } elseif ($v.AdapterRAM) { $vram = [double]$v.AdapterRAM }
                $vendor = if ($v.Name -match 'NVIDIA|GeForce|RTX|GTX|Quadro') { 'NVIDIA' } elseif ($v.Name -match 'AMD|Radeon') { 'AMD' } elseif ($v.Name -match 'Intel') { 'Intel' } else { '' }
                $list += [ordered]@{ Name = $v.Name; Vendor = $vendor; VramGB = $(if ($vram) { [math]::Round($vram / 1GB, 1) } else { $null }); Driver = $v.DriverVersion; DriverDate = (Format-T $v.DriverDate); Status = $v.Status }
            }
            $D.Gpus = $list
            $nv = $null
            foreach ($c in @("$env:SystemRoot\System32\nvidia-smi.exe", "$env:ProgramFiles\NVIDIA Corporation\NVSMI\nvidia-smi.exe")) { if (Test-Path $c) { $nv = $c; break } }
            if ($nv) {
                $out = & $nv '--query-gpu=name,temperature.gpu,utilization.gpu,memory.used,memory.total,power.draw,power.limit,clocks.gr,driver_version' '--format=csv,noheader,nounits' 2>$null
                $rows = @()
                foreach ($line in @($out)) {
                    $c = ([string]$line) -split ',\s*'
                    if ($c.Count -ge 9) {
                        $num = { param($x) $r = 0.0; if ([double]::TryParse(($x -replace '[^\d\.]', ''), [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$r)) { $r } else { $null } }
                        $rows += [ordered]@{ Name = $c[0]; Temp = (& $num $c[1]); Util = (& $num $c[2]); MemUsedMB = (& $num $c[3]); MemTotalMB = (& $num $c[4]); PowerW = (& $num $c[5]); PowerLimitW = (& $num $c[6]); ClockMHz = (& $num $c[7]); Driver = $c[8] }
                    }
                }
                $D.NvSmi = $rows
            }
            $D.GpuSensors = @(Get-GpuSensors)
        } }
        @{ Name = 'RAM';                    Run = {
            $D.Dimms = @(Get-CimInstance Win32_PhysicalMemory | ForEach-Object {
                $ddr = switch ([int]$_.SMBIOSMemoryType) { 26 { 'DDR4' } 34 { 'DDR5' } 24 { 'DDR3' } 29 { 'LPDDR3' } 30 { 'LPDDR4' } 35 { 'LPDDR5' } default { '' } }   # LPDDR: 노트북 온보드 (XMP 없음)
                [ordered]@{ Slot = $_.DeviceLocator; SizeGB = [math]::Round($_.Capacity / 1GB, 0); ConfiguredMHz = $_.ConfiguredClockSpeed; RatedMHz = $_.Speed; Maker = ([string]$_.Manufacturer).Trim(); Part = ([string]$_.PartNumber).Trim(); DDR = $ddr }
            })
        } }
        @{ Name = '갑작스런 종료 기록';      Run = {
            $D.Shutdowns = @(Get-EventsSafe 'System' 41 'Microsoft-Windows-Kernel-Power' $since | ForEach-Object {
                $ed = Get-EventData $_
                $code = 0; try { $code = [int64]$ed['BugcheckCode'] } catch {}
                $pb = 0; try { $pb = [int64]$ed['PowerButtonTimestamp'] } catch {}
                $sl = 0; try { $sl = [int64]$ed['SleepInProgress'] } catch {}
                [ordered]@{ T = (Format-T $_.TimeCreated); Code = (Format-BugCode $code); PowerButton = [bool]($pb -ne 0); Sleep = [bool]($sl -ne 0) }
            })
            $D.Unexpected = @(Get-EventsSafe 'System' 6008 'EventLog' $since | ForEach-Object { [ordered]@{ T = (Format-T $_.TimeCreated) } })
            # 정상 종료·재시작 (GPU 상시 기록이 끊긴 이유 구분): 이벤트 로그 서비스 중지(6006) + 종료 시작(Kernel-Power 109, 빠른 시작 종료도 남음)
            $D.CleanShutdowns = @(@(Get-EventsSafe 'System' 6006 'EventLog' $since) + @(Get-EventsSafe 'System' 109 'Microsoft-Windows-Kernel-Power' $since) | ForEach-Object { [ordered]@{ T = (Format-T $_.TimeCreated) } })
            $D.Boots = @(Get-EventsSafe 'System' 27 'Microsoft-Windows-Kernel-Boot' $since | ForEach-Object { [ordered]@{ T = (Format-T $_.TimeCreated) } })   # 부팅 (빠른 시작 포함)
            # Windows 기록이 실제로 남아 있는 기간 (이벤트 뷰어처럼): 가장 오래된 기록·크기·가득 참, 기록 지움(Eventlog 104, 지운 사람 이름은 저장 안 함)
            $cov = [ordered]@{ System = $null; Application = $null; Clears = @() }
            foreach ($ln in 'System', 'Application') {
                try {
                    $li = Get-WinEvent -ListLog $ln -ErrorAction Stop; $old = ''
                    try { $old = Format-T (@(Get-WinEvent -LogName $ln -Oldest -MaxEvents 1 -ErrorAction Stop)[0].TimeCreated) } catch {}
                    $cov[$ln] = [ordered]@{ Oldest = $old; Records = $li.RecordCount; SizeMB = [math]::Round([double]$li.FileSize / 1MB, 1); MaxMB = [math]::Round([double]$li.MaximumSizeInBytes / 1MB, 1); Full = [bool]$li.IsLogFull }
                } catch {}
            }
            $cov.Clears = @(Get-EventsSafe 'System' 104 'Microsoft-Windows-Eventlog' $since 50 | ForEach-Object {
                $ch = ''; try { $ch = [string]([xml]$_.ToXml()).Event.UserData.LogFileCleared.Channel } catch {}
                if (-not $ch) { try { $ch = [string]$_.Properties[2].Value } catch {} }
                [ordered]@{ T = (Format-T $_.TimeCreated); Channel = $ch }
            })
            $D.LogCoverage = $cov
        } }
        @{ Name = '블루스크린 기록';         Run = {
            $D.BugChecks = @(Get-EventsSafe 'System' 1001 $null $since | Where-Object { $_.ProviderName -match 'WER-SystemErrorReporting|BugCheck' } | ForEach-Object {
                $txt = Get-EventText $_; $code = ''
                if ($txt -match '0x[0-9a-fA-F]{8}\b') { $code = Format-BugCode $Matches[0] }
                [ordered]@{ T = (Format-T $_.TimeCreated); Code = $code; Params = @(Get-BugParamsFromText $txt) }
            })
            $files = @(Get-ChildItem "$env:SystemRoot\Minidump\*.dmp" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 50)
            $D.Dumps = @($files | ForEach-Object { [ordered]@{ T = (Format-T $_.LastWriteTime); Name = $_.Name; SizeKB = [math]::Round($_.Length / 1KB); Code = (Read-MinidumpBugCode $_.FullName); Params = @(Read-MinidumpBugParams $_.FullName) } })
            $live = @(Get-ChildItem "$env:SystemRoot\LiveKernelReports\WATCHDOG\*.dmp", "$env:SystemRoot\LiveKernelReports\*.dmp" -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -ge $since })
            $D.System.LiveDumps = $live.Count
        } }
        @{ Name = '그래픽 드라이버 오류';    Run = {
            $ev = @()
            $ev += Get-EventsSafe 'System' 4101 'Display' $since
            $ev += Get-EventsSafe 'System' @(13, 14, 153) 'nvlddmkm' $since
            foreach ($p in 'amdkmdag', 'amdwddmg', 'igfx', 'igfxn') { $ev += @(Get-EventsSafe 'System' $null $p $since | Where-Object { $_.Level -le 2 }) }
            $wer = @(Get-EventsSafe 'Application' 1001 'Windows Error Reporting' $since 300 | Where-Object { (Get-EventText $_) -match 'LiveKernelEvent' -and (Get-EventText $_) -match 'P1:\s*(141|117)\b' })
            $ev += $wer
            $D.GpuEvents = @($ev | Sort-Object TimeCreated -Descending | Select-Object -First 300 | ForEach-Object {
                $txt = Get-EventText $_; $xid = $null
                if ($txt -match 'Xid[^:\d]*(?:\([^)]*\))?\s*:?\s*(\d{1,3})\b') { $xid = [int]$Matches[1] }
                $src = $_.ProviderName; if ($src -eq 'Windows Error Reporting') { $src = 'LiveKernelEvent' }
                [ordered]@{ T = (Format-T $_.TimeCreated); Source = $src; Id = $_.Id; Xid = $xid; Msg = (Get-FirstLine $txt) }
            })
        } }
        @{ Name = '하드웨어 오류(WHEA)';     Run = {
            # WHEA 17(수정된 PCIe 오류)이 수천 건 쌓여도 18·19·47 이 '최근 500 건'에서 밀려나지 않게 17 과 나머지를 따로 읽음
            $wh = @(Get-EventsSafe 'System' 17 'Microsoft-Windows-WHEA-Logger' $since) + @(Get-EventsSafe 'System' $null 'Microsoft-Windows-WHEA-Logger' $since 500 (New-EventXPath 'Microsoft-Windows-WHEA-Logger' $since @(17)))
            $D.Whea = @($wh | Where-Object { $_ } | Sort-Object TimeCreated -Descending | ForEach-Object {
                $txt = Get-EventText $_; $comp = ''
                if ($txt -match '(?m)(Component|구성 요소)\s*:\s*(.+)$') { $comp = $Matches[2].Trim() }
                [ordered]@{ T = (Format-T $_.TimeCreated); Id = $_.Id; Level = [int]$_.Level; Comp = $comp; Msg = (Get-FirstLine $txt) }
            })
        } }
        @{ Name = '저장장치';                Run = {
            $ev = @()
            $ev += Get-EventsSafe 'System' @(7, 11, 51, 52, 153, 154) 'disk' $since   # 52 = 드라이브가 스스로 고장 예측(SMART), 154 = 하드웨어 오류로 입출력 실패
            $ev += Get-EventsSafe 'System' 55 'Ntfs' $since
            $ev += Get-EventsSafe 'System' @(129, 153) 'stornvme' $since
            $ev += Get-EventsSafe 'System' @(129) 'storahci' $since
            $letters = Get-DriveLetterDiskMap   # Ntfs 오류의 드라이브 문자(C:) → 디스크 번호
            $extNums = @(Get-ExternalDiskNumbers $letters)   # 지금 USB·SD·MMC 인 디스크 (Windows 디스크 제외) — 이 번호의 오류만 외장(Ext)으로
            $D.DiskEvents = @($ev | Sort-Object TimeCreated -Descending | Select-Object -First 200 | ForEach-Object { $tx = Get-EventText $_; $dn = Resolve-EventDiskNumber @($_.Properties | ForEach-Object { $_.Value }) $tx $letters; [ordered]@{ T = (Format-T $_.TimeCreated); Source = $_.ProviderName; Id = $_.Id; DiskNum = $dn; Ext = [bool]($null -ne $dn -and $extNums -contains $dn); Msg = (Get-FirstLine $tx) } })
            $D.Disks = @(Get-PhysicalDisk -ErrorAction SilentlyContinue | ForEach-Object {
                $r = $_ | Get-StorageReliabilityCounter -ErrorAction SilentlyContinue
                [ordered]@{ Name = $_.FriendlyName; DeviceId = [string]$_.DeviceId; Media = (Format-DiskMedia $_.MediaType); Bus = (Format-DiskBus $_.BusType); SizeGB = [math]::Round($_.Size / 1GB); Health = [string]$_.HealthStatus; TempC = $r.Temperature; WearPct = $r.Wear; ReadErr = $r.ReadErrorsUncorrected; WriteErr = $r.WriteErrorsUncorrected; TempMaxC = $r.TemperatureMax; PowerOnHours = $r.PowerOnHours; SmartKey = (Get-DiskKey $(if ($_.Model) { $_.Model } else { $_.FriendlyName }) $_.SerialNumber) }   # CrystalDiskInfo 처럼 쓰기 오류·사용 시간 (TemperatureMax 는 드라이브가 보고한 최고 허용(경고) 온도 — 기록상 최고값 아님) · SmartKey = 다음 검사에서 같은 디스크를 알아보는 해시 (일련번호는 저장 안 함)
            })
            # SATA(ATA) 디스크 SMART 속성 원자료 (CrystalDiskInfo 처럼 재할당·대기·복구 불가 섹터 판정용) — 읽기 전용, 관리자 권한 필요
            $ata = Get-AtaSmartData
            foreach ($dk in $D.Disks) { $x = $ata[[string]$dk.DeviceId]; if ($x) { $dk.Smart = $x } }
            # NVMe 건강 로그 (CrystalDiskInfo 처럼 위험 경고·예비 공간·수명·미디어 오류·쓴 양) — 읽기 전용 질의, 관리자 권한 없이도
            foreach ($dk in $D.Disks) { $n = Get-Num $dk.DeviceId; if ($dk.Bus -eq 'NVMe' -and $null -ne $n) { $dk.Nvme = Get-NvmeHealthRaw ([int]$n) } }
            $D.DiskRead = Measure-SystemDiskRead
            $D.Encryption = Get-SystemEncryption   # BitLocker (읽기 전용)
        } }
        @{ Name = '메모리 진단 결과';        Run = {
            $D.MemDiag = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-MemoryDiagnostics-Results' } -MaxEvents 5 -ErrorAction SilentlyContinue | ForEach-Object {
                $txt = Get-EventText $_
                $failed = ($_.Id -in 1102, 1202) -or ($txt -match 'detected hardware errors|하드웨어 오류가|오류가 검색되었')
                [ordered]@{ T = (Format-T $_.TimeCreated); Id = $_.Id; Failed = [bool]$failed; Msg = (Get-FirstLine $txt) }
            })
        } }
        @{ Name = '블랙박스 기록';            Run = { $D.Blackbox = @(Find-BlackboxFiles $Days) } }
        @{ Name = 'GPU 상시 기록';            Run = { $D.NvLogs = @(Find-NvLogFiles $Days) } }
        @{ Name = 'Windows 안정성 지수';      Run = {
            # 신뢰성 모니터의 시스템 안정성 지수 (1~10, 읽기 전용). 수집 작업이 꺼진 PC 에서는 비어 있음
            $since = [Management.ManagementDateTimeConverter]::ToDmtfDateTime((Get-Date).AddDays(-$Days))
            $vals = @(Get-CimInstance Win32_ReliabilityStabilityMetrics -Filter "TimeGenerated >= '$since'" -ErrorAction SilentlyContinue |
                ForEach-Object { [ordered]@{ T = (Format-T $_.TimeGenerated); V = [math]::Round([double]$_.SystemStabilityIndex, 2) } })
            $D.Stability = Get-StabilitySummary $vals
        } }
        @{ Name = '드라이버 설치·앱 충돌·온도'; Run = {
            $D.DriverInstalls = @(Get-EventsSafe 'System' 20001 'Microsoft-Windows-UserPnp' $since 200 | ForEach-Object {
                $txt = Get-EventText $_
                if (Test-DisplayDriverMessage $txt) { [ordered]@{ T = (Format-T $_.TimeCreated); Msg = (Get-FirstLine $txt) } }
            } | Where-Object { $_ })
            $crash = @(Get-EventsSafe 'Application' 1000 'Application Error' $since 400 | ForEach-Object { try { [string]$_.Properties[0].Value } catch { '' } } | Where-Object { $_ })
            $D.AppCrashes = @($crash | Group-Object | Sort-Object Count -Descending | Select-Object -First 8 | ForEach-Object { [ordered]@{ App = $_.Name; Count = $_.Count } })
            $oc = 'MSIAfterburner', 'EVGAPrecisionX1', 'ThrottleStop', 'XTU', 'RyzenMaster', 'AsusGpuTweakII', 'GPUTweakIII', 'AISuite3', 'ArmouryCrate.Service'
            $D.OcTools = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $oc -contains $_.ProcessName } | Select-Object -ExpandProperty ProcessName -Unique)
            $D.Thermal = @(Get-ThermalReadings)
            # 장치 관리자 문제 장치(코드 43·31·28 등)와 그래픽(디스플레이) 장치. 연결 안 된 장치(코드 45)는 빼고 장치 경로 뒤쪽(일련번호가 들어갈 수 있음)은 저장하지 않음
            $D.Devices = @(Get-CimInstance Win32_PnPEntity -Filter "(ConfigManagerErrorCode <> 0 AND ConfigManagerErrorCode <> 45) OR ClassGuid = '{4d36e968-e325-11ce-bfc1-08002be10318}'" -ErrorAction Stop |
                ForEach-Object { ConvertTo-DeviceRecord $_.Name ([string]$_.PNPClass) ([string]$_.ClassGuid) $_.ConfigManagerErrorCode $_.Present ([string]$_.Service) ([string]$_.PNPDeviceID) } |
                Where-Object { $_.Present -ne $false -and $_.Code -ne 45 } | Select-Object -First 100)
        } }
    )

    $i = 0; $all = [Diagnostics.Stopwatch]::StartNew(); $times = [ordered]@{}
    foreach ($s in $steps) {
        $i++
        if ($Progress) { & $Progress $i $steps.Count $s.Name }
        Write-PCLog "collect: $($s.Name)"
        $sw = [Diagnostics.Stopwatch]::StartNew()
        try { & $s.Run } catch {
            $D.Errors += [ordered]@{ Step = $s.Name; Msg = $_.Exception.Message }
            Write-PCLog "  error: $($_.Exception.Message)"
        }
        # 단계별 소요 시간 (느린 PC 문의 대응용 — 로그와 보고서 하단에 표시)
        $times[$s.Name] = [math]::Round($sw.Elapsed.TotalSeconds, 1)
        Write-PCLog ("  {0:0.0}s" -f $sw.Elapsed.TotalSeconds)
    }
    $D.Meta.ScanSec = [math]::Round($all.Elapsed.TotalSeconds, 1)
    $D.Meta.StepSec = $times
    # 읽지 못한(권한·오류) 기록과 상한에 걸린 기록만 남김 (없는 로그·공급자는 정상 — 예: AMD PC 의 nvlddmkm)
    $D.Meta.EventQueries = @($script:EventQueryStats | Where-Object { $_.Status -in 'denied', 'error' -or $_.Capped })
    $script:EventQueryStats = $null
    return $D
}

function Start-CollectAsync {
    # 수집을 별도 런스페이스에서 실행 (화면 멈춤 방지). 진행 상황은 동기화 해시테이블로 전달
    param([int]$Days = 30)
    $sync = [hashtable]::Synchronized(@{ I = 0; N = 0; Name = ''; Done = $false; Data = $null; Error = $null })
    $rs = New-PCRunspace   # 함수와 설정값(GPU 센서 코드·단계 계획 등)을 모두 가진 실행 공간
    $rs.SessionStateProxy.SetVariable('sync', $sync)
    $rs.SessionStateProxy.SetVariable('days', $Days)
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript({
        try { $sync.Data = Invoke-Collect -Days $days -Progress { param($i, $n, $name) $sync.I = $i; $sync.N = $n; $sync.Name = $name } }
        catch { $sync.Error = $_.Exception.Message }
        finally { $sync.Done = $true }
    })
    $h = $ps.BeginInvoke()
    return [pscustomobject]@{ Sync = $sync; PS = $ps; Handle = $h; Runspace = $rs }
}
function Complete-CollectAsync($Job) {
    try { [void]$Job.PS.EndInvoke($Job.Handle) } catch { if (-not $Job.Sync.Error) { $Job.Sync.Error = $_.Exception.Message } }
    try { $Job.PS.Dispose(); $Job.Runspace.Dispose() } catch {}
    return $Job.Sync.Data
}

# =====================================================================
#  분석 (순수 함수 · 어느 OS 에서나 테스트 가능)
# =====================================================================
function Get-Arr($x) { if ($null -eq $x) { return @() }; return @($x) }
function Get-Prop($o, [string]$n) {
    if ($null -eq $o) { return $null }
    if ($o -is [System.Collections.IDictionary]) { if ($o.Contains($n)) { return $o[$n] }; return $null }
    $p = $o.PSObject.Properties[$n]; if ($p) { return $p.Value }; return $null
}

function Get-LogCoverage($Data) {
    # 실제로 남아 있는 Windows 기록 기간 (순수 함수) — 요청 기간보다 짧으면 그만큼만 '문제 없음'이라고 말할 수 있음
    # 시작 = max(요청 기간 시작, System 가장 오래된 기록, 기간 안에서 System 기록을 지운 마지막 시각). 예전 JSON(값 없음)은 $null
    # 꺼짐·블루스크린·WHEA·디스크 기록은 System 로그에 있음 → Application 만 지운 것은 범위를 줄이지 않고 AppClearT 로 따로 (프로그램 충돌·드라이버 오류 보고만 영향)
    $lc = Get-Prop $Data 'LogCoverage'; if ($null -eq $lc -or $lc -is [string]) { return $null }
    $m = Get-Prop $Data 'Meta'
    $req = [int](Get-Num (Get-Prop $m 'Days')); if ($req -le 0) { $req = 30 }
    $now = ConvertTo-Date (Get-Prop $m 'Created'); if (-not $now) { return $null }
    $win = $now.AddDays(-$req); $start = $win
    $sys = Get-Prop $lc 'System'; if ($sys -is [string]) { $sys = $null }
    $old = ConvertTo-Date (Get-Prop $sys 'Oldest')
    if ($old -and $old -gt $start) { $start = $old }
    $clearT = $null; $appClearT = $null
    foreach ($c in @(Get-Arr (Get-Prop $lc 'Clears'))) {
        if ($c -is [string]) { continue }
        $ch = [string](Get-Prop $c 'Channel')
        if ($ch -notmatch '^(System|Application)$') { continue }   # 다른 로그(Setup 등)를 지운 것은 상관없음
        $t = ConvertTo-Date (Get-Prop $c 'T'); if (-not ($t -and $t -gt $win -and $t -le $now)) { continue }
        if ($ch -eq 'System') { if ($null -eq $clearT -or $t -gt $clearT) { $clearT = $t } }
        elseif ($null -eq $appClearT -or $t -gt $appClearT) { $appClearT = $t }
    }
    if ($clearT -and $clearT -gt $start) { $start = $clearT }
    if ($appClearT -and $appClearT -le $start) { $appClearT = $null }   # System 기록 범위가 더 짧으면 그것이 다 말함
    $cd = [int][math]::Max([double]0, [math]::Floor(($now - $start).TotalDays))
    $inst = ConvertTo-Date (Get-Prop (Get-Prop $Data 'System') 'InstallDate')
    $size = Get-Num (Get-Prop $sys 'SizeMB'); $max = Get-Num (Get-Prop $sys 'MaxMB')
    $reason = ''
    if ($clearT) { $reason = 'cleared' }
    elseif ($old -and $inst -and [math]::Abs(($inst - $old).TotalDays) -le 1) { $reason = 'install' }
    elseif ((Get-Prop $sys 'Full') -eq $true -or ($null -ne $size -and $null -ne $max -and $max -gt 0 -and $size -ge 0.9 * $max)) { $reason = 'size' }
    $fmt = { param($d) if ($d) { $d.ToString('yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture) } else { '' } }
    return [ordered]@{ Requested = $req; CoveredDays = $cd; Oldest = (& $fmt $old); ClearT = (& $fmt $clearT); Reason = $reason; MaxMB = $max; AppClearT = (& $fmt $appClearT); Start = (Format-T $start); Span = [math]::Round(($now - $start).TotalDays, 4) }
}
function Get-LogCoverageText($Data) {
    # 보고서 '시스템 정보'의 한 줄: System 로그 가장 오래된 기록·건수·크기 (+ 기간 안에서 지운 시각)
    $lc = Get-Prop $Data 'LogCoverage'; if ($null -eq $lc -or $lc -is [string]) { return '' }
    $sys = Get-Prop $lc 'System'; if ($null -eq $sys -or $sys -is [string]) { return '' }
    $o = ConvertTo-Date (Get-Prop $sys 'Oldest'); if (-not $o) { return '' }
    $rec = Get-Num (Get-Prop $sys 'Records'); $sz = Get-Num (Get-Prop $sys 'SizeMB'); $mx = Get-Num (Get-Prop $sys 'MaxMB')
    $t = "가장 오래된 기록 $($o.ToString('yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture))"
    if ($null -ne $rec) { $t += " · 기록 $([int64]$rec) 건" }
    if ($null -ne $sz -and $null -ne $mx) { $t += " · $sz/$mx MB" }
    if ((Get-Prop $sys 'Full') -eq $true) { $t += ' · 가득 참' }
    $cv = Get-LogCoverage $Data
    if ($cv -and $cv.ClearT) { $t += " · $($cv.ClearT) 에 지워짐" }
    return $t
}
function Get-ProblemTrend($Data, [int]$RecentDays = 7) {
    # 꺼짐·블루스크린·그래픽 오류·WHEA 의 최근 7일 빈도와 그 이전 빈도 비교
    $m = Get-Prop $Data 'Meta'
    $now = ConvertTo-Date (Get-Prop $m 'Created'); if (-not $now) { $now = Get-Date }
    $days = [int](Get-Num (Get-Prop $m 'Days')); if ($days -le $RecentDays) { return $null }
    $cut = $now.AddDays(-$RecentDays); $from = $now.AddDays(-$days)
    # Windows 기록이 지워졌거나 덮어써졌으면 남아 있는 기간만 '그 전' 으로 셈 — 비교할 기록이 7일도 안 남았으면 추세를 말하지 않음
    $cov = Get-LogCoverage $Data
    if ($cov -and $cov.Start) { $cs = ConvertTo-Date $cov.Start; if ($cs -and $cs -gt $from) { $from = $cs } }
    $earlierDays = ($cut - $from).TotalDays
    if ($earlierDays -le 0 -or ($from -gt $now.AddDays(-$days) -and $earlierDays -lt $RecentDays)) { return $null }
    $ts = @()
    # 블루스크린은 BugCheck 와 코드가 있는 Kernel-Power 41 로 두 번 남으므로, 41 은 코드 없는 것(전원 끊김)만 셈
    $ts += @(@(Get-Arr (Get-Prop $Data 'Shutdowns')) | Where-Object { -not (Format-BugCode (Get-Prop $_ 'Code')) } | ForEach-Object { ConvertTo-Date (Get-Prop $_ 'T') })
    foreach ($k in 'BugChecks', 'Whea') { $ts += @(@(Get-Arr (Get-Prop $Data $k)) | ForEach-Object { ConvertTo-Date (Get-Prop $_ 'T') }) }
    $ts += @(@(Merge-GpuEvents (Get-Prop $Data 'GpuEvents')) | ForEach-Object { ConvertTo-Date (Get-Prop $_ 'T') })
    $ts = @($ts | Where-Object { $_ -and $_ -ge $from -and $_ -le $now.AddMinutes(10) })   # 검사 시각보다 나중(시계가 과거로 돌아간 PC)은 '최근'으로 세지 않음
    $recent = @($ts | Where-Object { $_ -ge $cut }).Count; $earlier = $ts.Count - $recent
    $rising = ($recent -ge 3) -and (($recent / [double]$RecentDays) -ge 2.0 * ($earlier / [double]$earlierDays))
    return [pscustomobject]@{ Recent = $recent; Earlier = $earlier; EarlierDays = [int][math]::Floor($earlierDays + 0.0001); Rising = $rising }
}
function Merge-GpuEvents($Events) {
    # 한 번의 그래픽 드라이버 멈춤(TDR)은 Display 4101 과 Windows 오류 보고(LiveKernelEvent 141)로 두 번 남음 → 3분 안의 오류 보고는 같은 사건으로 보고 한 번만 셈
    $all = @(Get-Arr $Events)
    $base = @($all | Where-Object { [string](Get-Prop $_ 'Source') -ne 'LiveKernelEvent' })
    $bt = @($base | ForEach-Object { ConvertTo-Date (Get-Prop $_ 'T') } | Where-Object { $_ })
    $out = @($base)
    foreach ($e in @($all | Where-Object { [string](Get-Prop $_ 'Source') -eq 'LiveKernelEvent' })) {
        $t = ConvertTo-Date (Get-Prop $e 'T'); $dup = $false
        if ($t) { foreach ($b in $bt) { if ([math]::Abs(($t - $b).TotalMinutes) -le 3) { $dup = $true; break } } }
        if (-not $dup) { $out += $e }
    }
    return $out
}
function Get-EventDiskNumber([string]$Text) {
    # 디스크 이벤트의 디스크 번호: 장치 경로 '\Device\Harddisk2\DR2'(언어와 무관) → disk 153·154 의 'Disk 3 (PDO …)'·'디스크 3(PDO …)' 순서
    #  (그냥 'Disk 2'·'디스크 2' 는 번호로 읽지 않음 — Ntfs 설명의 파일 경로 '…\Backup Disk 2' 등을 디스크 번호로 오인하지 않게)
    if ($Text -match 'Harddisk(\d+)') { return [int]$Matches[1] }
    if ($Text -match '\bDisk\s+(\d+)\s*\(PDO') { return [int]$Matches[1] }
    if ($Text -match '디스크\s*(\d+)\s*\(PDO') { return [int]$Matches[1] }
    return $null
}
function Resolve-EventDiskNumber($Props, [string]$Text, $LetterMap) {
    # 이벤트의 디스크 번호 (순수 함수): Ntfs 의 드라이브 문자 속성(C:) → 디스크 번호 표, 없으면 속성(장치 경로)과 본문에서. 모르면 $null
    $pv = @(@($Props) | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ })
    if ($LetterMap -is [System.Collections.IDictionary] -and $LetterMap.Count) {
        $dl = @($pv | Where-Object { $_ -match '^[A-Za-z]:\\?$' } | Select-Object -First 1)
        if ($dl.Count) { $k = $dl[0].Substring(0, 2).ToUpperInvariant(); if ($LetterMap.Contains($k)) { return [int]$LetterMap[$k] } }
    }
    return (Get-EventDiskNumber ("$($pv -join ' ') $Text"))
}
function Get-DriveLetterDiskMap {
    # 드라이브 문자 → 디스크 번호 ('C:' → 0). 읽기만, 실패하면(일부 RAID 드라이버) 빈 표 — 지금처럼 번호 모름으로
    $map = @{}
    try { Get-Partition -ErrorAction Stop | Where-Object { "$($_.DriveLetter)" -match '^[A-Za-z]$' } | ForEach-Object { $map["$($_.DriveLetter):".ToUpperInvariant()] = [int]$_.DiskNumber } } catch {}
    return $map
}
function Get-ExternalDiskNumbers($LetterMap = $null) {
    # USB·SD·MMC 디스크 번호 (블랙박스 기록용 USB 자체의 재시도 오류를 PC 디스크 오류로 세지 않게). 읽기만, 실패하면 빈 목록
    #  저가 노트북은 시스템 디스크가 eMMC(SD·MMC 로 보임) — 그 밖의 내부 디스크가 하나도 없으면 빼지 않고(보고서 Split-DiskEvents 와 같게),
    #  Windows 가 있는 디스크(시스템 드라이브)는 어떤 경우에도 빼지 않음
    $nums = @()
    try {
        $all = @(Get-Disk -ErrorAction Stop)
        $ext = @($all | Where-Object { (Format-DiskBus $_.BusType) -match '(?i)^(USB|SD|MMC)$' })
        if ($ext.Count -and $ext.Count -lt $all.Count) {
            if ($null -eq $LetterMap) { $LetterMap = Get-DriveLetterDiskMap }
            $sd = "$env:SystemDrive".ToUpperInvariant(); $sys = $null
            if ($sd -match '^[A-Z]:$' -and $LetterMap -is [System.Collections.IDictionary] -and $LetterMap.Contains($sd)) { $sys = [int]$LetterMap[$sd] }
            $nums = @($ext | ForEach-Object { [int]$_.Number } | Where-Object { $_ -ne $sys })
        }
    } catch {}
    return [int[]]$nums
}
function Test-SkipLiveDiskEvent($Num, $SkipDisks) {
    # 블랙박스 실시간 오류에서 뺄 디스크 이벤트인지 (순수 함수) — 번호를 모르면 빼지 않음 (지금처럼 셈)
    if ($null -eq $Num -or "$Num" -notmatch '^\d+$') { return $false }
    return (@($SkipDisks) -contains [int]$Num)
}
function Get-InpageKey([string]$Code, $Params) {
    # 0x7A·0x77 (메모리 내용을 디스크에서 다시 읽지 못함) 의 입출력 상태 (순수 함수): badsector·cable·gone·missing·resource, 모르면 ''
    if ($Code -notin '0x7a', '0x77') { return '' }
    foreach ($p in @(@($Params) | Select-Object -First 2)) {
        switch (ConvertTo-NtStatus $p) {
            { $_ -in [uint32]3221225628, [uint32]3221225834 } { return 'badsector' }   # 0xC000009C·0xC000016A
            ([uint32]3221225861) { return 'cable' }   # 0xC0000185
            ([uint32]3221225629) { return 'gone' }   # 0xC000009D
            ([uint32]3221225486) { return 'missing' }   # 0xC000000E
            ([uint32]3221225626) { return 'resource' }   # 0xC000009A
        }
    }
    return ''
}
function Get-InpageStatus([string]$Code, $Params) {
    # 0x7A·0x77 의 입출력 상태 해석 — WinDbg !analyze 처럼 불량 섹터·케이블·연결 끊김을 구분 (블루스크린 표의 힌트, 자원 부족은 디스크 점수에서도 뺌)
    switch (Get-InpageKey $Code $Params) {
        'badsector' { return '디스크 불량 섹터 (읽기 실패) — 디스크 검사·교체' }
        'cable' { return '입출력 장치 오류 — SATA 케이블·포트·컨트롤러' }
        'gone' { return '디스크 연결 끊김 — 케이블·전원' }
        'missing' { return '장치 없음 (디스크가 사라짐) — 연결·전원' }
        'resource' { return '메모리 자원 부족 (디스크 고장 아님)' }
    }
    return ''
}
function Split-DiskEvents($Data) {
    # USB·SD 카드(리더) 디스크의 오류는 PC 내부 디스크 문제와 따로 셈 (빈 카드 리더·불량 USB 메모리 때문에 오판하지 않도록)
    # 새 기록: 수집 때 USB·SD·MMC 디스크로 확인한 번호(Ext)만 외장 — 지금 목록에 없는 내부 디스크(저장소 공간·사라진 디스크)의 오류를 외장으로 넘기지 않음
    # 예전 기록(Ext 없음): 내부 디스크 번호 목록에 없으면(USB·빈 카드 리더는 목록에 없는 경우가 많음) 외부 장치로 봄
    $inner = @{}
    foreach ($d in @(Get-Arr (Get-Prop $Data 'Disks'))) { if ((Format-DiskBus (Get-Prop $d 'Bus')) -notmatch '(?i)^(USB|SD|MMC)$' -and "$(Get-Prop $d 'DeviceId')" -ne '') { $inner["$(Get-Prop $d 'DeviceId')"] = 1 } }
    $int = @(); $usb = @()
    foreach ($e in @(Get-Arr (Get-Prop $Data 'DiskEvents'))) {
        $x = Get-Prop $e 'Ext'
        if ($null -ne $x) { if ([bool]$x) { $usb += $e } else { $int += $e }; continue }
        $n = Get-Prop $e 'DiskNum'; if ($null -ne $n -and $inner.Count -and -not $inner.ContainsKey("$n")) { $usb += $e } else { $int += $e }
    }
    return [pscustomobject]@{ Internal = $int; External = $usb }
}
function Format-DiskBus($v) {
    # Get-PhysicalDisk 의 BusType 이 숫자로 오는 환경이 있어 이름으로 통일 (USB·iSCSI·SD 판정이 조용히 빠지지 않게)
    $m = @{ '1' = 'SCSI'; '2' = 'ATAPI'; '3' = 'ATA'; '4' = '1394'; '5' = 'SSA'; '6' = 'Fibre Channel'; '7' = 'USB'; '8' = 'RAID'; '9' = 'iSCSI'; '10' = 'SAS'; '11' = 'SATA'; '12' = 'SD'; '13' = 'MMC'; '14' = 'MAX'; '15' = 'File Backed Virtual'; '16' = 'Storage Spaces'; '17' = 'NVMe' }
    $t = [string]$v; if ($m.ContainsKey($t)) { return $m[$t] } else { return $t }
}
function Format-DiskMedia($v) {
    $m = @{ '0' = 'Unspecified'; '3' = 'HDD'; '4' = 'SSD'; '5' = 'SCM' }
    $t = [string]$v; if ($m.ContainsKey($t)) { return $m[$t] } else { return $t }
}
function Test-Diskless($Data) {
    # 노하드(네트워크 부팅): 디스크가 iSCSI·가상(파일) 디스크뿐 (가상 머신 제외)
    if ([bool](Get-Prop (Get-Prop $Data 'System') 'IsVM')) { return $false }
    # USB 메모리·외장 SSD·카드 리더는 빼고 봄 (노하드에서 블랙박스용 USB 를 꽂으면 노하드로 인식하지 못하던 문제)
    $busList = @(@(Get-Arr (Get-Prop $Data 'Disks')) | ForEach-Object { (Format-DiskBus (Get-Prop $_ 'Bus')) } | Where-Object { $_ -notmatch '(?i)^(USB|SD|MMC)$' })
    return ($busList.Count -gt 0 -and @($busList | Where-Object { $_ -notmatch '(?i)iSCSI|File Backed Virtual|Virtual' }).Count -eq 0)
}
function Get-ReportDir($Data, [string]$OutDir, [bool]$IsDefault, [string]$UsbRoot) {
    # 노하드는 재부팅하면 바탕화면이 지워지므로, 저장 위치를 따로 정하지 않았고 USB 가 있으면 USB 에 저장
    if ($IsDefault -and $UsbRoot -and (Test-Diskless $Data)) { return ($UsbRoot.TrimEnd('\', '/') + '\' + "$(Get-OutputPrefix)_reports") }
    return $OutDir
}
function Get-UsbDriveRoots([long]$MinFree = 0) {
    # USB 저장장치 드라이브 (E:\ 등): 이동식 디스크 + USB 로 연결된 외장 SSD·HDD(Windows 는 '로컬 디스크'로 보여 DriveType 3)
    if (-not $script:IsWin) { return @() }
    $now = Get-Date
    if (-not $script:UsbRootsCache -or ($now - $script:UsbRootsCache.T).TotalSeconds -gt 15) {
        $r = @()
        try { $r += @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=2' -ErrorAction Stop | ForEach-Object { $_.DeviceID + '\' }) } catch {}
        try { $r += @(Get-Disk -ErrorAction Stop | Where-Object { (Format-DiskBus $_.BusType) -eq 'USB' } | Get-Partition -ErrorAction SilentlyContinue | Where-Object { [string]$_.DriveLetter -match '^[A-Za-z]$' } | ForEach-Object { ([string]$_.DriveLetter).ToUpperInvariant() + ':\' }) } catch {}
        $script:UsbRootsCache = @{ T = $now; Roots = @($r | Where-Object { $_ } | Select-Object -Unique) }
    }
    $roots = @($script:UsbRootsCache.Roots)
    if ($MinFree -gt 0) { $roots = @($roots | Where-Object { try { (New-Object IO.DriveInfo $_).AvailableFreeSpace -gt $MinFree } catch { $false } }) }
    return $roots
}
function Get-UsbRoot {
    $u = @(Get-UsbDriveRoots 50MB) | Select-Object -First 1
    if ($u) { return $u } else { return '' }
}
function Get-Num($v) {
    # 숫자로 읽을 수 있으면 숫자, 아니면 $null ('[N/A]'·빈 값·손으로 고친 JSON 하나 때문에 진단 전체가 멈추지 않게)
    if ($null -eq $v -or $v -is [bool]) { return $null }
    $d = 0.0; if ([double]::TryParse([string]$v, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$d)) { return $d }
    return $null
}
function ConvertFrom-HexBytes([string]$Hex) {
    # 16진 문자열 → 바이트 배열 (형식이 틀리면 $null) — SMART 원자료를 JSON 에 글자로 담았다가 다시 읽을 때
    $h = ([string]$Hex) -replace '\s', ''
    if (-not $h -or ($h.Length % 2) -ne 0 -or $h -notmatch '^[0-9A-Fa-f]+$') { return $null }
    $b = New-Object byte[] ($h.Length / 2)
    for ($i = 0; $i -lt $b.Length; $i++) { $b[$i] = [Convert]::ToByte($h.Substring($i * 2, 2), 16) }
    return , $b
}
function ConvertTo-HexString($Bytes) {
    $b = [byte[]]@(Get-Arr $Bytes); if (-not $b.Count) { return '' }
    return ([BitConverter]::ToString($b) -replace '-', '')
}
function Get-DiskKey([string]$Model, [string]$Serial) {
    # 같은 디스크를 다음 검사에서 알아보는 짧은 해시 (일련번호 자체는 저장하지 않음). 일련번호가 없으면 빈 값
    $s = ([string]$Serial).Trim(); if (-not $s) { return '' }
    return (Get-ShortHash ("disk|" + ([string]$Model).Trim().ToUpperInvariant() + "|" + $s.ToUpperInvariant()))
}
function Get-AtaAttrName([string]$Id, [switch]$Ui) {
    # SMART 속성 이름 (CrystalDiskInfo 의 이름, MIT). -Ui 면 화면 언어로 (영어 보고서의 속성 표)
    $m = @{ '01' = @('읽기 오류율', 'Read Error Rate'); '03' = @('스핀 업 시간', 'Spin-Up Time'); '04' = @('시작/정지 횟수', 'Start/Stop Count')
        '05' = @('재할당된 섹터 수', 'Reallocated Sectors Count'); '07' = @('탐색 오류율', 'Seek Error Rate'); '09' = @('사용 시간', 'Power-On Hours'); '16' = @('헬륨 잔량', 'Current Helium Level'); 'BE' = @('공기 흐름 온도', 'Airflow Temperature')
        '0A' = @('스핀 재시도 횟수', 'Spin Retry Count'); '0C' = @('사용 횟수', 'Power Cycle Count'); 'BB' = @('회복 불가능 오류 횟수', 'Reported Uncorrectable Errors')
        'BC' = @('명령 시간 초과', 'Command Timeout'); 'C2' = @('온도', 'Temperature'); 'C4' = @('재할당된 이벤트 수', 'Reallocation Event Count')
        'C5' = @('보류 중인 섹터 수', 'Current Pending Sector Count'); 'C6' = @('회복 불가능 섹터 수', 'Uncorrectable Sector Count'); 'C7' = @('울트라 DMA CRC 오류 횟수', 'UltraDMA CRC Error Count') }
    $n = $m[([string]$Id).ToUpperInvariant()]; if (-not $n) { $n = @('제조사 고유 항목', 'Vendor Specific') }
    if ($Ui -and $script:UiLang -eq 'en') { return $n[1] }
    return $n[0]
}
function ConvertFrom-AtaSmart($Data, $Thr) {
    # SMART READ DATA·THRESHOLDS 섹터(각 512바이트, Windows root/wmi 실패 예측 자료 그대로) 해석 (순수 함수)
    # 속성 기록 i(최대 30개)는 2 + 12*i 에서 시작: 번호 · 상태 표시 2바이트 · 현재값 · 최악값 · 원시값 6바이트(작은 자리부터) · 예약
    # 임계값은 임계 섹터에서 같은 번호의 기록 두 번째 바이트 (번호로 짝지음, 없으면 0). 두 섹터가 똑같으면 잘못된 자료 (CrystalDiskInfo 와 같게)
    $d = [byte[]]@(Get-Arr $Data); $t = [byte[]]@(Get-Arr $Thr)
    if ($d.Count -lt 362) { return $null }
    $thrOk = ($t.Count -ge 362); $tm = @{}
    if ($thrOk) { for ($j = 0; $j -lt 30; $j++) { $o = 2 + 12 * $j; if ($t[$o]) { $tm[[int]$t[$o]] = [int]$t[$o + 1] } } }
    $same = $thrOk -and $d.Count -eq $t.Count -and ([BitConverter]::ToString($d) -eq [BitConverter]::ToString($t))
    $attrs = @(); $seen = @{}; $dup = $false
    for ($i = 0; $i -lt 30; $i++) {
        $o = 2 + 12 * $i; $id = [int]$d[$o]; if (-not $id) { continue }
        if ($seen.ContainsKey($id)) { $dup = $true }; $seen[$id] = 1
        $rb = New-Object byte[] 8; [Array]::Copy($d, $o + 5, $rb, 0, 6)
        $attrs += [ordered]@{
            Id = $id.ToString('X2'); Cur = [int]$d[$o + 3]; Worst = [int]$d[$o + 4]; Thr = $(if ($tm.ContainsKey($id)) { $tm[$id] } else { 0 })
            Raw = [BitConverter]::ToUInt64($rb, 0); Raw16 = [int][BitConverter]::ToUInt16($d, $o + 5); Raw32 = [BitConverter]::ToUInt32($d, $o + 5)
            FF = ($d[$o + 5] -eq 255 -and $d[$o + 6] -eq 255 -and $d[$o + 7] -eq 255 -and $d[$o + 8] -eq 255)
        }
    }
    return [ordered]@{ Attrs = $attrs; Dup = $dup; ThrOk = ($thrOk -and -not $same); Invalid = $same }
}
function Get-AtaSmartInfo($Disk) {
    # SATA(ATA) 디스크 SMART 을 CrystalDiskInfo 기준으로 판정 (순수 함수, CrystalDiskInfo 9.x 의 상태 규칙)
    # 나쁨 = 현재값이 임계값보다 낮은 항목 (하드디스크는 CrystalDiskInfo 가 보는 항목만, 온도 C2 는 제외) 또는 드라이브 자체 고장 예측
    # 알 수 없음 = 같은 번호가 두 번·두 섹터가 같음·하드디스크인데 임계값을 못 읽음 (항목을 보기 전에 — 임계값 아래 항목이 있어도 나쁨 아님)
    #   또는 하드디스크인데 재할당(05)·대기(C5)·복구 불가(C6) 항목이 없음·SSD 인데 임계값이 모두 0 (이 둘은 나쁨이 우선)
    # 주의 = 하드디스크의 05·C5·C6 원시값(아래 16비트)이 1 이상 (CrystalDiskInfo 기본 기준) · 그 밖은 좋음
    # 순서: 나쁨 > 알 수 없음 > 주의 > 좋음 (CrystalDiskInfo 의 CheckDiskStatus 와 같게). 자체 고장 예측(Predict)은 자료를 못 믿어도 나쁨
    # 지난 검사 값(SmartPrev)이 있으면 늘어난 항목(Grew)·줄어든 항목(Fell)·케이블 오류 증가(CrcGrew)
    $r = [ordered]@{ Status = ''; Type = ''; Attrs = @(); ThrOk = $false; Bad = @(); Reasons = @(); Caution = $false; R05 = $null; RC5 = $null; RC6 = $null; RC7 = $null; Predict = $false; Grew = @(); Fell = @(); CrcGrew = 0; PrevT = '' }
    $sm = Get-Prop $Disk 'Smart'; if (-not $sm) { return $r }
    $r.Predict = ([string](Get-Prop $sm 'Predict') -match '^(True|1)$')
    $p = ConvertFrom-AtaSmart (ConvertFrom-HexBytes ([string](Get-Prop $sm 'Data'))) (ConvertFrom-HexBytes ([string](Get-Prop $sm 'Thr')))
    if (-not $p) {
        if ($r.Predict) { $r.Status = '나쁨'; $r.Reasons = @('나쁨 드라이브 자체 판정: 고장 예측 (SMART)') }
        return $r
    }
    $r.Attrs = @($p.Attrs); $r.ThrOk = $p.ThrOk
    $ids = @($r.Attrs | ForEach-Object { $_.Id })
    # 하드디스크·SSD 구분: Windows 가 알려 준 종류, 모르면(Unspecified) 이름이 SSD 면 SSD (CrystalDiskInfo 의 예전 SSD 이름 규칙 — SSD·SOLID 가 들어가거나
    # INTEL·OCZ 등으로 시작. 예전 SSD 는 회전 관련 항목도 보고하므로 이름을 먼저), 아니면 회전 관련 항목(03 스핀 업·0A 스핀 재시도)이 있으면 하드디스크
    $media = Format-DiskMedia (Get-Prop $Disk 'Media')
    $nm = ([string](Get-Prop $Disk 'Name')).ToUpperInvariant()
    $ssdName = ($nm -match 'SOLID|SSD|SILICONHARDDISK' -or $nm -match '^(OCZ|SPCC|PATRIOT|PHOTOFAST|STT_FTM|SUPER TALENT|SANDFORCE|HANYE|INTEL|TOSHIBA THNS|CSSD)')
    $r.Type = $(if ($media -eq 'HDD') { 'HDD' } elseif ($media -eq 'SSD') { 'SSD' } elseif ($ssdName) { 'SSD' } elseif ($ids -contains '03' -or $ids -contains '0A') { 'HDD' } else { '' })
    $hddIds = @(1..13) + @(0x16) + @(0xBB..0xBD) + @(0xBF..0xC1) + @(0xC3..0xD1) + @(0xD3, 0xD4) + @(0xDC..0xE4) + @(0xE6, 0xE7, 0xF0, 0xFA, 0xFE)
    # 믿을 수 없는 자료 — CrystalDiskInfo 는 항목을 보기 전에 '알 수 없음': 같은 번호 두 번(섹터가 깨졌을 수 있음)·두 섹터가 같음·
    # 하드디스크(종류 모름 포함)인데 임계값을 못 읽음. 이때는 임계값 아래 항목도 원시값 주의도 판정하지 않음
    $early = ($p.Dup -or $p.Invalid -or (-not $r.ThrOk -and $r.Type -ne 'SSD'))
    $bad = @(); $ssdOnly = $false
    if ($r.ThrOk -and -not $early) {
        foreach ($a in $r.Attrs) {
            $n = [Convert]::ToInt32($a.Id, 16)
            if ($n -eq 0xC2 -or $a.Thr -eq 0 -or $a.Cur -ge $a.Thr) { continue }   # 온도는 판정에서 뺌, 임계 0 은 판정하지 않음, 같으면 통과 (CrystalDiskInfo 는 '<')
            if ($n -eq 1 -and $a.Cur -eq 0 -and $a.Raw16 -eq 0) { continue }   # SandForce 컨트롤러의 01 값 버그
            if ($r.Type -eq 'SSD' -or $hddIds -contains $n) { $bad += $a }   # SSD 는 모든 항목, 하드디스크(·종류 모름)는 정해진 항목만
            elseif (-not $r.Type) { $ssdOnly = $true }   # 종류를 모르는데 SSD 기준으로만 나쁨인 항목 — 두 기준이 다르므로 좋음이 아니라 알 수 없음
        }
    }
    $r.Bad = @($bad | ForEach-Object { $_.Id })
    if (-not ($p.Dup -or $p.Invalid)) {
        # 같은 번호가 두 번이거나 두 섹터가 같으면 원시값도 믿지 않음 (주의·증가 추적·이력에 쓰지 않음 — 임계값만 못 읽은 것은 그대로 씀)
        foreach ($x in @(@('05', 'R05'), @('C5', 'RC5'), @('C6', 'RC6'), @('C7', 'RC7'))) {
            $a = @($r.Attrs | Where-Object { $_.Id -eq $x[0] }) | Select-Object -First 1
            if ($a -and -not ($a.FF -and $x[0] -ne 'C7')) { $r[$x[1]] = $a.Raw16 }   # 원시값이 FF FF FF FF 면 쓰지 않는 값
        }
    }
    $has56 = (@($r.Attrs | Where-Object { $_.Id -in '05', 'C5', 'C6' }).Count -gt 0)
    $anyThr = (@($r.Attrs | Where-Object { $_.Thr -ne 0 }).Count -gt 0)
    $unknown = ($early -or $ssdOnly)
    if ($r.Type -eq 'SSD') { if (-not $anyThr) { $unknown = $true } }
    elseif ($r.Type -eq 'HDD') { if (-not $has56) { $unknown = $true } }
    elseif (-not $has56 -and -not $anyThr) { $unknown = $true }
    # 주의는 판정이 알 수 없음이 아닐 때만 (CrystalDiskInfo 는 알 수 없음이면 주의 이유를 보이지 않음)
    $r.Caution = (-not $unknown -and $r.Type -eq 'HDD' -and @($r.Attrs | Where-Object { $_.Id -in '05', 'C5', 'C6' -and -not $_.FF -and $_.Raw16 -ge 1 }).Count -gt 0)
    $r.Status = $(if ($bad.Count -or $r.Predict) { '나쁨' } elseif ($unknown) { '알 수 없음' } elseif ($r.Caution) { '주의' } else { '좋음' })
    # 이유 (CrystalDiskInfo 형식): 나쁨 (번호) 이름 / 주의 [번호] 이름 : 원시값(32비트)
    # 나쁨 줄은 상태가 나쁨일 때 임계값 아래인 항목 — 하드디스크는 CrystalDiskInfo 의 이유 목록(상태 목록에서 16 을 빼고 BE 를 더함), SSD 는 모든 항목(온도 포함)
    $lines = @()
    if ($r.Status -eq '나쁨' -and $r.ThrOk -and -not $early) {
        $rIds = @(1..13) + @(0xBB..0xC1) + @(0xC3..0xD1) + @(0xD3, 0xD4) + @(0xDC..0xE4) + @(0xE6, 0xE7, 0xF0, 0xFA, 0xFE)
        foreach ($a in $r.Attrs) { if ($a.Thr -ne 0 -and $a.Cur -lt $a.Thr -and ($r.Type -eq 'SSD' -or $rIds -contains [Convert]::ToInt32($a.Id, 16))) { $lines += "나쁨 ($($a.Id)) $(Get-AtaAttrName $a.Id)" } }
    }
    if ($r.Predict) { $lines += '나쁨 드라이브 자체 판정: 고장 예측 (SMART)' }
    if ($r.Type -eq 'HDD' -and $r.Status -in '주의', '나쁨' -and -not $early) {
        foreach ($a in @($r.Attrs | Where-Object { $_.Id -in '05', 'C5', 'C6' -and $_.Raw32 -ne 0 -and $_.Raw32 -ne [uint32]::MaxValue })) { $lines += "주의 [$($a.Id)] $(Get-AtaAttrName $a.Id) : $($a.Raw32)" }
    }
    $r.Reasons = @($lines)
    # 지난 검사 대비 (CrystalDiskInfo 의 경고 기록처럼 하드디스크의 05·C5·C6, 케이블 오류 C7 은 모든 SATA 디스크)
    $pv = Get-Prop $Disk 'SmartPrev'
    if ($pv) {
        $r.PrevT = [string](Get-Prop $pv 'T')
        if ($r.Type -eq 'HDD') {
            foreach ($x in @(@('05', 'R05'), @('C5', 'RC5'), @('C6', 'RC6'))) {
                $o = Get-Num (Get-Prop $pv $x[1]); $nv = $r[$x[1]]
                if ($null -ne $o -and $null -ne $nv -and [int]$nv -ne [int]$o) {
                    $ln = "($($x[0])) $(Get-AtaAttrName $x[0]) [$([int]$o)->$nv]"
                    if ([int]$nv -gt [int]$o) { $r.Grew += $ln } else { $r.Fell += $ln }
                }
            }
        }
        $o = Get-Num (Get-Prop $pv 'RC7'); if ($null -ne $o -and $null -ne $r.RC7 -and $r.RC7 -gt [int]$o) { $r.CrcGrew = $r.RC7 - [int]$o }
    }
    return $r
}
function Format-AtaSmartCell($Disk, [bool]$IsAdmin = $true) {
    # 디스크 표의 SMART 칸: 좋음 / 주의 (재할당 8 · 대기 2) / 나쁨 (05) / 알 수 없음 (SATA 인데 관리자가 아니면 권한 필요 표시)
    $s = Get-AtaSmartInfo $Disk
    if (-not $s.Status) {
        if (-not $IsAdmin -and (Format-DiskBus (Get-Prop $Disk 'Bus')) -match '(?i)^(SATA|ATA)$') { return '알 수 없음 (관리자 권한 필요)' }
        return ''
    }
    if ($s.Status -eq '나쁨' -and $s.Bad.Count) { return "나쁨 ($(@($s.Bad) -join ', '))" }
    if ($s.Status -eq '주의') { return "주의 (재할당 $([int]$s.R05) · 대기 $([int]$s.RC5) · 복구 불가 $([int]$s.RC6))" }
    return $s.Status
}
function Format-AtaRaw($A) {
    # 속성 표의 원시값: 횟수 항목은 10진수, 온도는 °C, 나머지는 CrystalDiskInfo 처럼 16진수 12자리
    if ($A.Id -in '04', '05', '09', '0A', '0C', 'BB', 'BC', 'C4', 'C5', 'C6', 'C7') { return [string]$A.Raw32 }
    $t = $A.Raw16 -band 0xFF
    if ($A.Id -in 'C2', 'BE' -and $t -ge 1 -and $t -le 99) { return "$t °C" }
    return ('{0:X12}' -f [uint64]$A.Raw)
}
function Get-AtaSmartHtml($Data) {
    # 디스크별 SMART 속성 표 (CrystalDiskInfo 처럼 번호·이름·현재값·최악값·임계값·원시값) — SATA SMART 자료가 있는 디스크만
    $out = ''
    foreach ($dk in @(Get-Arr (Get-Prop $Data 'Disks'))) {
        $s = Get-AtaSmartInfo $dk; if (-not @($s.Attrs).Count) { continue }
        $rows = @($s.Attrs | ForEach-Object { [ordered]@{ Id = $_.Id; N = (Get-AtaAttrName $_.Id -Ui); C = $_.Cur; W = $_.Worst; T = $(if ($s.ThrOk) { $_.Thr } else { '---' }); R = (Format-AtaRaw $_) } })
        $out += "<h4>$(HtmlEnc "SMART 속성: $(Get-Prop $dk 'Name') — $($s.Status)")</h4>" + (ConvertTo-HtmlTable $rows @('Id', 'N', 'C', 'W', 'T', 'R') @('ID', '속성 이름', '현재값', '최악값', '임계값', '원시값'))
        if (@($s.Reasons).Count) { $out += "<p class='sub'>$(HtmlEnc (@($s.Reasons) -join ' / '))</p>" }
    }
    if ($out) { $out += "<p class='sub'>$(HtmlEnc '판정 기준: CrystalDiskInfo (하드디스크의 재할당·대기·복구 불가 섹터가 1 이상이면 주의, 현재값이 임계값보다 낮으면 나쁨). 원시값의 뜻은 제조사마다 다를 수 있음.')</p>" }
    return $out
}
function Join-AtaSmartData($Drives, $DataRows, $ThrRows, $StatusRows) {
    # root/wmi 실패 예측 자료를 디스크 번호(Win32_DiskDrive.Index)별로 묶음 (순수 함수)
    # InstanceName 끝의 '_0' 같은 번호를 떼고 대소문자 무시로 PNPDeviceID 와 비교. 속성 표는 자료·임계 섹터가 모두 있는 SATA(ATA) 디스크만
    # (임계값 자료는 ATA SMART 디스크에만 있음 — NVMe 등이 주는 다른 형식의 자료를 SATA 속성으로 잘못 읽지 않게)
    $key = { param($s) ([string]$s -replace '_\d+$', '').ToUpperInvariant() }
    $dm = @{}; foreach ($x in @(Get-Arr $DataRows)) { if ($null -ne (Get-Prop $x 'VendorSpecific') -and (Get-Prop $x 'Active') -ne $false) { $dm[(& $key (Get-Prop $x 'InstanceName'))] = $x } }
    $tm = @{}; foreach ($x in @(Get-Arr $ThrRows)) { if ($null -ne (Get-Prop $x 'VendorSpecific') -and (Get-Prop $x 'Active') -ne $false) { $tm[(& $key (Get-Prop $x 'InstanceName'))] = $x } }
    $sm = @{}; foreach ($x in @(Get-Arr $StatusRows)) { if ((Get-Prop $x 'Active') -ne $false) { $sm[(& $key (Get-Prop $x 'InstanceName'))] = $x } }
    $out = @{}
    foreach ($dr in @(Get-Arr $Drives)) {
        $pk = ([string](Get-Prop $dr 'PNPDeviceID')).ToUpperInvariant(); $ix = Get-Num (Get-Prop $dr 'Index')
        if (-not $pk -or $null -eq $ix) { continue }
        $e = [ordered]@{ Data = ''; Thr = ''; Predict = $null }
        if ($dm.ContainsKey($pk) -and $tm.ContainsKey($pk)) {
            $db = [byte[]]@(Get-Arr (Get-Prop $dm[$pk] 'VendorSpecific')); $tb = [byte[]]@(Get-Arr (Get-Prop $tm[$pk] 'VendorSpecific'))
            if ($db.Count -ge 362 -and $tb.Count -ge 362) { $e.Data = ConvertTo-HexString $db; $e.Thr = ConvertTo-HexString $tb }
        }
        if ($sm.ContainsKey($pk)) { $e.Predict = [bool](Get-Prop $sm[$pk] 'PredictFailure') }
        if ($e.Data -or $null -ne $e.Predict) { $out[[string][int]$ix] = $e }
    }
    return $out
}
function Get-AtaSmartData {
    # SATA(ATA) 디스크 SMART 원자료: Windows 기본 드라이버가 root/wmi 로 알려 주는 값 (읽기 전용, 보통 관리자 권한 필요 — 실패하면 빈 값)
    # 세 가지를 따로 물어 하나가 없어도 나머지는 씀
    $dd = @(); try { $dd = @(Get-CimInstance Win32_DiskDrive -ErrorAction Stop) } catch { return @{} }
    $q = { param($c) try { @(Get-CimInstance -Namespace 'root/wmi' -ClassName $c -ErrorAction Stop) } catch { @() } }
    return (Join-AtaSmartData $dd (& $q 'MSStorageDriver_FailurePredictData') (& $q 'MSStorageDriver_FailurePredictThresholds') (& $q 'MSStorageDriver_FailurePredictStatus'))
}
function Set-DataProp($Obj, [string]$Name, $Value) {
    # 사전(새로 모은 자료)이든 JSON 에서 읽은 개체든 속성을 넣음
    if ($null -eq $Obj) { return }
    if ($Obj -is [System.Collections.IDictionary]) { $Obj[$Name] = $Value } else { $Obj | Add-Member -NotePropertyName $Name -NotePropertyValue $Value -Force }
}
function Get-DiskHistoryRows($Data) {
    # 이력에 남길 디스크별 값 (일련번호 대신 짧은 해시) — 다음 검사에서 불량 섹터·케이블 오류·NVMe 미디어 오류·고온 시간이 늘었는지 비교
    return @(@(Get-Arr (Get-Prop $Data 'Disks')) | ForEach-Object {
        $k = [string](Get-Prop $_ 'SmartKey')
        if ($k) {
            $s = Get-AtaSmartInfo $_; $n = Get-NvmeInfo $_
            $row = [ordered]@{ K = $k; R05 = $s.R05; RC5 = $s.RC5; RC6 = $s.RC6; RC7 = $s.RC7 }
            if ($n.H) { $row.ME = $n.H.MediaErr; $row.WT = $n.H.WarnMin; $row.CT = $n.H.CritMin }   # NVMe 미디어 오류·경고/위험 온도 이상 동작 분
            if ($null -ne $s.R05 -or $null -ne $s.RC5 -or $null -ne $s.RC6 -or $null -ne $s.RC7 -or $n.H) { $row }
        }
    })
}
function Add-DiskBaseline($Data, $History) {
    # 디스크마다 이 검사보다 앞선 가장 최근 기록의 값을 붙임 (SmartPrev) — 분석(Get-Diagnosis)은 순수하게 두고 -FromJson 으로 다시 만들어도 같은 결과
    # 같은 디스크(모델·일련번호 해시)면 다른 PC 에서 검사한 기록도 비교 (매장에서 디스크만 옮겨 검사하는 경우)
    $nowT = ConvertTo-Date (Get-Prop (Get-Prop $Data 'Meta') 'Created'); if (-not $nowT) { $nowT = Get-Date }
    $hist = @(@(Get-Arr $History) | Where-Object { $t = ConvertTo-Date (Get-Prop $_ 'Created'); $t -and $t -lt $nowT } | Sort-Object { ConvertTo-Date (Get-Prop $_ 'Created') })
    # 같은 모델·일련번호 해시를 쓰는 디스크가 둘 이상이면(일련번호를 복제한 싸구려 SSD·USB 브리지·RAID 상자) 어느 기록이 어느 디스크 것인지
    # 알 수 없어 비교하지 않음 — 다른 디스크의 값과 비교하면 검사할 때마다 '늘어남'으로 잘못 나옴 (그 기록 안에서 겹쳐도 같음)
    $disks = @(Get-Arr (Get-Prop $Data 'Disks'))
    $kc = @{}; foreach ($dk in $disks) { $k = [string](Get-Prop $dk 'SmartKey'); if ($k) { $kc[$k] = 1 + [int]$kc[$k] } }
    foreach ($dk in $disks) {
        $k = [string](Get-Prop $dk 'SmartKey'); if (-not $k -or $kc[$k] -gt 1) { continue }
        for ($i = $hist.Count - 1; $i -ge 0; $i--) {
            $es = @(@(Get-Arr (Get-Prop $hist[$i] 'Disks')) | Where-Object { [string](Get-Prop $_ 'K') -eq $k })
            if ($es.Count -gt 1) { break }
            $e = $es | Select-Object -First 1
            if ($e) {
                Set-DataProp $dk 'SmartPrev' ([ordered]@{ T = (Format-T (ConvertTo-Date (Get-Prop $hist[$i] 'Created'))); R05 = (Get-Num (Get-Prop $e 'R05')); RC5 = (Get-Num (Get-Prop $e 'RC5')); RC6 = (Get-Num (Get-Prop $e 'RC6')); RC7 = (Get-Num (Get-Prop $e 'RC7')); ME = (Get-Num (Get-Prop $e 'ME')); WT = (Get-Num (Get-Prop $e 'WT')); CT = (Get-Num (Get-Prop $e 'CT')) })
                break
            }
        }
    }
}
$script:NvmeSource = @'
using System;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
public static class PCCheckNvme {
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool DeviceIoControl(SafeFileHandle device, uint code, [In] byte[] inBuffer, int inSize, [Out] byte[] outBuffer, int outSize, out int returned, IntPtr overlapped);
    // IOCTL_STORAGE_QUERY_PROPERTY: 장치 정보를 묻기만 하는 질의 (FILE_ANY_ACCESS — 읽기·쓰기 권한이 필요 없음)
    public const uint QueryProperty = 0x002D1400;
    // \\.\PhysicalDriveN 을 접근 권한 0 으로 열어(읽기·쓰기 권한 없이, 다른 프로그램과 공유) 질의만 보냄. 실패하면 null 과 Win32 오류 번호
    public static byte[] Query(int disk, int[] words, int size, out int error) {
        error = 0;
        byte[] input = new byte[size];
        for (int i = 0; i < words.Length && i * 4 + 4 <= size; i++) { Buffer.BlockCopy(BitConverter.GetBytes(words[i]), 0, input, i * 4, 4); }
        byte[] output = new byte[size];
        using (SafeFileHandle h = CreateFileW("\\\\.\\PhysicalDrive" + disk.ToString(), 0, 3, IntPtr.Zero, 3, 0, IntPtr.Zero)) {
            if (h.IsInvalid) { error = Marshal.GetLastWin32Error(); return null; }
            int got;
            if (!DeviceIoControl(h, QueryProperty, input, size, output, size, out got, IntPtr.Zero)) { error = Marshal.GetLastWin32Error(); return null; }
            if (got <= 0) { error = -1; return null; }
            if (got < size) { byte[] part = new byte[got]; Array.Copy(output, part, got); return part; }
            return output;
        }
    }
}
'@
function Get-NvmeRequest([int]$PropertyId, [int]$DataType, [int]$Value, [int]$Length) {
    # IOCTL_STORAGE_QUERY_PROPERTY 요청 앞 48바이트 (DWORD 12개): STORAGE_PROPERTY_QUERY{속성 번호, 표준 질의 0}
    # + STORAGE_PROTOCOL_SPECIFIC_DATA{NVMe 3, 자료 종류(1 = Identify, 2 = 로그), 요청 값, 하위 값 0(로그 안 위치 — 0 이어야 함), 자료 위치 40, 자료 길이, 나머지 0}
    return @($PropertyId, 0, 3, $DataType, $Value, 0, 40, $Length, 0, 0, 0, 0)
}
function Get-NvmeReplyData($Buf, [int]$Min) {
    # 응답 확인 (Microsoft 예제와 같게): 앞 48바이트(STORAGE_PROTOCOL_DATA_DESCRIPTOR)의 Version·Size 가 48,
    # 자료 위치(바이트 24) 40 이상, 자료 길이(바이트 28) $Min 이상, 자료가 버퍼 안 → 자료 $Min 바이트 (아니면 $null)
    $b = [byte[]]@(Get-Arr $Buf)
    if ($b.Count -lt 48 + $Min) { return $null }
    $off = [long][BitConverter]::ToUInt32($b, 24); $len = [long][BitConverter]::ToUInt32($b, 28)
    if ([BitConverter]::ToUInt32($b, 0) -ne 48 -or [BitConverter]::ToUInt32($b, 4) -ne 48 -or $off -lt 40 -or $len -lt $Min -or (8 + $off + $Min) -gt $b.Count) { return $null }
    $r = New-Object byte[] $Min; [Array]::Copy($b, [int](8 + $off), $r, 0, $Min)
    return , $r
}
function Get-NvmeHealthRaw([int]$Disk) {
    # NVMe 건강 로그(SMART/Health 정보 로그 02h, 512바이트) + 경고·위험 온도 기준 — 읽기 전용 질의, 관리자 권한 없이도 됨
    # Log = 로그 16진 글자 (못 읽으면 ''), Err = 못 읽은 이유 (Win32 오류 번호: 5 권한 없음, 2 장치 없음, 1·50·87 드라이버가 지원 안 함 ·
    #   -1 빈 응답 · -2 응답 형식이 다름 · -3 질의를 실행하지 못함 — 보안 프로그램이 질의 코드 준비를 막는 등)
    # WcK·CcK = Identify Controller 의 경고(WCTEMP)·위험(CCTEMP) 온도 (켈빈, 0 = 알려 주지 않음) — 일련번호 등 다른 Identify 자료는 저장하지 않음
    $out = [ordered]@{ Log = ''; Err = 0; WcK = $null; CcK = $null }
    try {
        if (-not ('PCCheckNvme' -as [type])) { Add-Type -TypeDefinition $script:NvmeSource -ErrorAction Stop }
        foreach ($prop in 50, 49) {   # 장치 단위(50, Microsoft 예제) 먼저, 안 되면 컨트롤러 단위(49, CrystalDiskInfo·LibreHardwareMonitor)
            $e = 0; $log = Get-NvmeReplyData ([PCCheckNvme]::Query($Disk, [int[]](Get-NvmeRequest $prop 2 2 512), 560, [ref]$e)) 512
            if ($log) { $out.Log = ConvertTo-HexString $log; $out.Err = 0; break }
            $out.Err = $(if ($e) { $e } else { -2 })
            if ($e -eq 2 -or $e -eq 5) { break }   # 디스크 없음·권한 없음은 다시 물어도 같음
        }
        if ($out.Log) {
            $e = 0; $idf = Get-NvmeReplyData ([PCCheckNvme]::Query($Disk, [int[]](Get-NvmeRequest 49 1 1 4096), 4144, [ref]$e)) 4096
            if ($idf) { $out.WcK = [int][BitConverter]::ToUInt16($idf, 266); $out.CcK = [int][BitConverter]::ToUInt16($idf, 268) }
        }
    } catch { if (-not $out.Err -and -not $out.Log) { $out.Err = -3 }; Write-PCLog "nvme health ($Disk): $($_.Exception.Message)" }
    return $out
}
function Get-U128([byte[]]$B, [int]$O) {
    # 16바이트 작은 자리부터 (128비트 카운터) → 실수. 위 64비트가 0 이 아니어도(2^64 이상) 크기를 잃지 않게
    return ([double][BitConverter]::ToUInt64($B, $O) + [double][BitConverter]::ToUInt64($B, $O + 8) * 18446744073709551616.0)
}
function ConvertFrom-NvmeHealthLog($Bytes) {
    # NVMe SMART/Health 정보 로그(512바이트, 작은 자리부터) 해석 (순수 함수, NVMe 규격 · Windows nvme.h 의 위치)
    # 온도는 켈빈 − 273 (Microsoft 예제·CrystalDiskInfo 와 같게, 0 = 알려 주지 않음), 읽은·쓴 양은 1000 × 512 바이트 단위
    $b = [byte[]]@(Get-Arr $Bytes); if ($b.Count -lt 512) { return $null }
    $k = [int][BitConverter]::ToUInt16($b, 1)
    return [ordered]@{
        Crit = [int]$b[0]; TempC = $(if ($k -gt 0) { $k - 273 } else { $null }); Spare = [int]$b[3]; SpareThr = [int]$b[4]; Used = [int]$b[5]
        ReadUnits = (Get-U128 $b 32); WriteUnits = (Get-U128 $b 48); PowerCycles = (Get-U128 $b 112); PowerOnHours = (Get-U128 $b 128)
        Unsafe = (Get-U128 $b 144); MediaErr = (Get-U128 $b 160); ErrLog = (Get-U128 $b 176)
        WarnMin = [long][BitConverter]::ToUInt32($b, 192); CritMin = [long][BitConverter]::ToUInt32($b, 196)
    }
}
function Get-NvmeInfo($Disk) {
    # NVMe 건강 판정 (CrystalDiskInfo 9.x 의 NVMe 규칙 그대로, 순수 함수):
    # 가상 디스크(이름이 Parallels·VMware·QEMU 로 시작) = 알 수 없음, 위험 경고 비트가 하나라도 있으면 나쁨,
    # 예비 공간 기준이 1~100 일 때 예비 공간 < 기준 = 나쁨, 같으면(기준 100 제외) 주의, 남은 수명(100 − 사용률, 0 아래는 0) 10% 이하 = 주의 (수명만으로 나쁨은 아님), 그 밖은 좋음
    # 미디어 오류·온도는 CrystalDiskInfo 처럼 상태에 넣지 않고 진단 안내로 따로. 지난 검사 값(SmartPrev)이 있으면 늘어난 양
    $r = [ordered]@{ Status = ''; H = $null; Bits = @(); Life = $null; WarnC = $null; CritC = $null; Err = 0; MeGrew = 0; WtGrew = 0; CtGrew = 0; PrevMe = $null; PrevT = '' }
    $nv = Get-Prop $Disk 'Nvme'; if (-not $nv) { return $r }
    $e = Get-Num (Get-Prop $nv 'Err'); if ($null -ne $e) { $r.Err = [int]$e }
    $h = ConvertFrom-NvmeHealthLog (ConvertFrom-HexBytes ([string](Get-Prop $nv 'Log'))); if (-not $h) { return $r }
    $r.H = $h; $r.Life = [int][math]::Max(0, 100 - $h.Used)
    $wk = Get-Num (Get-Prop $nv 'WcK'); if ($wk -gt 0) { $r.WarnC = [int]$wk - 273 }
    $ck = Get-Num (Get-Prop $nv 'CcK'); if ($ck -gt 0) { $r.CritC = [int]$ck - 273 }
    $names = @('예비 공간 부족', '온도 이상', '신뢰성 저하', '읽기 전용 전환', '백업 장치 고장', '영구 메모리 읽기 전용')
    $r.Bits = @(for ($i = 0; $i -lt 6; $i++) { if ($h.Crit -band (1 -shl $i)) { $names[$i] } })
    if ($h.Crit -band 0xC0) { $r.Bits += ('기타 경고 0x{0:X2}' -f ($h.Crit -band 0xC0)) }
    $thrOk = ($h.SpareThr -ge 1 -and $h.SpareThr -le 100)
    $r.Status = $(if ([string](Get-Prop $Disk 'Name') -match '^(Parallels|VMware|QEMU)') { '알 수 없음' }
        elseif ($h.Crit -ne 0) { '나쁨' } elseif ($thrOk -and $h.Spare -lt $h.SpareThr) { '나쁨' }
        elseif ($thrOk -and $h.SpareThr -ne 100 -and $h.Spare -eq $h.SpareThr) { '주의' } elseif ($r.Life -le 10) { '주의' } else { '좋음' })
    $pv = Get-Prop $Disk 'SmartPrev'
    if ($pv) {
        $r.PrevT = [string](Get-Prop $pv 'T')
        $o = Get-Num (Get-Prop $pv 'ME'); if ($null -ne $o) { $r.PrevMe = $o; if ($h.MediaErr -gt $o) { $r.MeGrew = $h.MediaErr - $o } }
        $o = Get-Num (Get-Prop $pv 'WT'); if ($null -ne $o -and $h.WarnMin -gt $o) { $r.WtGrew = $h.WarnMin - $o }
        $o = Get-Num (Get-Prop $pv 'CT'); if ($null -ne $o -and $h.CritMin -gt $o) { $r.CtGrew = $h.CritMin - $o }
    }
    return $r
}
function Format-NvmeCell($Disk) {
    # 디스크 표 SMART 칸의 NVMe 값: 좋음 (수명 99%) / 주의 (수명 8%) / 나쁨 (신뢰성 저하) / 못 읽었으면 이유
    $i = Get-NvmeInfo $Disk
    if (-not $i.Status) {
        if (-not (Get-Prop $Disk 'Nvme')) { return '' }
        if ($i.Err -eq 5) { return '알 수 없음 (관리자 권한 필요)' }
        if ($i.Err -in 1, 50, 87, -1, -2) { return '알 수 없음 (드라이버가 NVMe 건강 정보를 알려 주지 않음)' }
        return '알 수 없음 (NVMe 건강 정보를 읽지 못함)'   # 장치를 못 찾음·질의를 실행하지 못함 등 — 드라이버 탓으로 단정하지 않음
    }
    if ($i.Status -eq '나쁨' -and @($i.Bits).Count) { return "나쁨 ($(@($i.Bits) -join ' · '))" }
    if ($i.Status -eq '나쁨') { return "나쁨 (예비 공간 $($i.H.Spare)% · 교체 기준 $($i.H.SpareThr)%)" }
    if ($i.Status -eq '알 수 없음') { return '알 수 없음' }
    return "$($i.Status) (수명 $($i.Life)%)"
}
function Format-DiskSmartCell($Disk, [bool]$IsAdmin = $true) {
    # SMART 칸: NVMe 건강 로그를 읽었으면 그 판정 (Windows 가 같은 위험 경고로 알리는 실패 예측의 '나쁨'만 보이면 이유가 가려짐),
    # 아니면 SATA 속성 판정, 그것도 없으면 NVMe 를 못 읽은 이유
    if ((Get-NvmeInfo $Disk).H) { return (Format-NvmeCell $Disk) }
    $a = Format-AtaSmartCell $Disk $IsAdmin; if ($a) { return $a }
    return (Format-NvmeCell $Disk)
}
function Get-DiskWear($Disk) {
    # SSD 마모(수명 사용률 %): NVMe 건강 로그의 사용률이 있으면 그것 (Windows 의 Wear 는 NVMe 에서 0 으로 나오는 경우가 많음), 없으면 Windows 값
    $i = Get-NvmeInfo $Disk; if ($i.H) { return [int]$i.H.Used }
    return (Get-Num (Get-Prop $Disk 'WearPct'))
}
function Get-DiskTempC($Disk) {
    # 현재 온도: Windows 값, 없으면 NVMe 건강 로그 (관리자 권한 없이도 읽힘 — 0 이하·100 넘음은 잘못된 값으로 봄, CrystalDiskInfo 와 같게)
    $t = Get-Num (Get-Prop $Disk 'TempC'); if ($null -ne $t -and $t -gt 0) { return $t }
    $i = Get-NvmeInfo $Disk; if ($i.H -and $null -ne $i.H.TempC -and $i.H.TempC -gt 0 -and $i.H.TempC -le 100) { return $i.H.TempC }
    return $t
}
function Get-DiskTempLimit($Disk) {
    # 온도 경고 기준: 하드디스크 55°C, NVMe 는 드라이브가 정한 경고 온도(WCTEMP, 50~100°C 일 때), 그 밖 SSD 70°C
    if ((Format-DiskMedia (Get-Prop $Disk 'Media')) -match '(?i)^HDD$') { return 55 }
    $w = (Get-NvmeInfo $Disk).WarnC; if ($null -ne $w -and $w -ge 50 -and $w -le 100) { return $w }
    return 70
}
function Get-DiskPowerOnHours($Disk) {
    # 사용 시간: Windows 값, 없으면(NVMe 는 보통 비어 있음) NVMe 건강 로그
    $p = Get-Prop $Disk 'PowerOnHours'; if ($null -ne (Get-Num $p)) { return $p }
    $i = Get-NvmeInfo $Disk; if ($i.H) { return (Format-NvmeNum $i.H.PowerOnHours) }
    return $p
}
function Format-NvmeNum($v) {
    # NVMe 128비트 카운터를 정수 글자로 (long 범위를 넘는 잘못된 값이어도 예외 없이)
    return ([double]$v).ToString('0', [Globalization.CultureInfo]::InvariantCulture)
}
function Format-NvmeTB($Units) {
    # NVMe 읽은·쓴 양 (1 단위 = 1000 × 512 바이트) → TB (10^12 바이트, 소수 둘째 자리, 지수 표기 없이)
    return ([double]$Units * 512000 / 1e12).ToString('0.00', [Globalization.CultureInfo]::InvariantCulture)
}
function Get-NvmeHtml($Data) {
    # 디스크별 NVMe 건강 정보 (CrystalDiskInfo 의 NVMe 항목처럼) — 건강 로그를 읽은 NVMe 디스크만
    $out = ''
    foreach ($dk in @(Get-Arr (Get-Prop $Data 'Disks'))) {
        $i = Get-NvmeInfo $dk; if (-not $i.H) { continue }
        $h = $i.H
        $kv = @(
            @('위험 경고', $(if (@($i.Bits).Count) { ('0x{0:X2} ' -f $h.Crit) + (@($i.Bits) -join ' · ') } else { '정상 (0x00)' })),
            @('현재 온도', $(if ($null -ne $h.TempC) { "$($h.TempC) °C" } else { '-' })),
            @('경고·위험 온도 기준 (드라이브)', "$(if ($null -ne $i.WarnC) { "$($i.WarnC) °C" } else { '-' }) / $(if ($null -ne $i.CritC) { "$($i.CritC) °C" } else { '-' })"),
            @('예비 공간 (교체 기준)', "$($h.Spare)% ($($h.SpareThr)%)"),
            @('수명 사용률 (남은 수명)', "$($h.Used)% ($($i.Life)%)"),
            @('읽은 양', "$(Format-NvmeTB $h.ReadUnits) TB"), @('쓴 양', "$(Format-NvmeTB $h.WriteUnits) TB"),
            @('전원 켠 횟수', (Format-NvmeNum $h.PowerCycles)), @('전원 켜진 시간', "$(Format-NvmeNum $h.PowerOnHours) h"),
            @('비정상 종료 (전원 끊김)', (Format-NvmeNum $h.Unsafe)), @('미디어·무결성 오류', (Format-NvmeNum $h.MediaErr)), @('오류 기록 수', (Format-NvmeNum $h.ErrLog)),
            @('경고 온도 이상 동작', "$($h.WarnMin) 분"), @('위험 온도 이상 동작', "$($h.CritMin) 분"))
        $out += "<h4>$(HtmlEnc "NVMe 건강 정보: $(Get-Prop $dk 'Name') — $($i.Status)")</h4><table class=`"kv`">" + (($kv | ForEach-Object { "<tr><td>$(HtmlEnc $_[0])</td><td>$(HtmlEnc $_[1])</td></tr>" }) -join '') + '</table>'
    }
    if ($out) { $out += "<p class='sub'>$(HtmlEnc '판정 기준: CrystalDiskInfo (위험 경고가 있거나 예비 공간이 교체 기준보다 적으면 나쁨, 예비 공간이 기준과 같거나 남은 수명이 10% 이하이면 주의). 1 TB = 10^12 바이트.')</p>" }
    return $out
}
function Get-DiskStatus($Disk) {
    # CrystalDiskInfo 의 건강 상태처럼 한 단어로: 좋음 / 주의 / 나쁨 (정보가 하나도 없으면 빈 값)
    $h = [string](Get-Prop $Disk 'Health'); $we = Get-DiskWear $Disk   # NVMe 는 건강 로그의 사용률 (Windows Wear 는 0 으로 나오는 경우가 많음)
    $re = Get-Num (Get-Prop $Disk 'ReadErr'); $wr = Get-Num (Get-Prop $Disk 'WriteErr'); $tc = Get-DiskTempC $Disk
    $sm = (Get-AtaSmartInfo $Disk).Status   # SATA SMART 속성 판정 (CrystalDiskInfo 기준, 자료가 있을 때만)
    $nv = (Get-NvmeInfo $Disk).Status   # NVMe 건강 로그 판정 (CrystalDiskInfo 기준, 읽었을 때만)
    # 마모(쓰기 수명 사용률)는 수명 추정일 뿐 고장 상태가 아님 — '나쁨'은 드라이브가 알린 상태 이상·SMART 임계값 아래·자체 고장 예측으로만 (마모 80% 이상은 '주의')
    if (($h -and $h -notmatch '^(Healthy|0|Unknown|5|Warning|1)$') -or $sm -eq '나쁨' -or $nv -eq '나쁨') { return '나쁨' }
    if ($h -match '^(Warning|1)$' -or $sm -eq '주의' -or $nv -eq '주의' -or ($null -ne $we -and $we -ge 80) -or ($null -ne $re -and $re -gt 0) -or ($null -ne $wr -and $wr -gt 0) -or ($null -ne $tc -and $tc -ge (Get-DiskTempLimit $Disk))) { return '주의' }
    if ($h -match '^(Healthy|0)$' -or $null -ne $we -or $sm -eq '좋음' -or $nv -eq '좋음') { return '좋음' }
    return ''
}
function Measure-FileReadSpeed([string]$Path, [int]$MaxMB = 128, [double]$MaxSec = 2.0) {
    # 순차 읽기 속도 (MB/s) — 읽기만 함 (파일을 만들거나 지우지 않음). 캐시 때문에 높게 나올 수는 있어도 낮게 나오지는 않음
    try {
        $fs = New-Object IO.FileStream($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite, 1MB, [IO.FileOptions]::SequentialScan)
        try {
            $buf = New-Object byte[] (1MB); $tot = 0L; $sw = [Diagnostics.Stopwatch]::StartNew()
            while ($tot -lt [long]$MaxMB * 1MB -and $sw.Elapsed.TotalSeconds -lt $MaxSec) { $n = $fs.Read($buf, 0, $buf.Length); if ($n -le 0) { break }; $tot += $n }
            $sec = $sw.Elapsed.TotalSeconds
        } finally { $fs.Dispose() }
        if ($tot -lt 8MB -or $sec -le 0) { return $null }
        return [ordered]@{ File = [IO.Path]::GetFileName($Path); MB = [math]::Round($tot / 1MB); MBps = [math]::Round($tot / 1MB / $sec, 1) }
    } catch { return $null }
}
function Measure-SystemDiskRead {
    # Windows 폴더의 큰 기존 파일 하나로 시스템 디스크 읽기 속도 (CrystalDiskMark 대신 간단히, 안전하게)
    try {
        $f = @(Get-ChildItem -LiteralPath (Join-Path $env:SystemRoot 'System32') -File -ErrorAction Stop | Where-Object { $_.Length -ge 32MB } | Sort-Object Length -Descending | Select-Object -First 1)
        if ($f.Count) { return (Measure-FileReadSpeed $f[0].FullName) }
    } catch {}
    return $null
}
function Get-BatteryInfo {
    # 노트북 배터리 설계 용량 대비 완충 용량 (BatteryInfoView·powercfg /batteryreport 와 같은 출처, 읽기만)
    $out = @()
    try {
        $st = @(Get-CimInstance -Namespace root/wmi -ClassName BatteryStaticData -ErrorAction Stop)
        $fc = @(Get-CimInstance -Namespace root/wmi -ClassName BatteryFullChargedCapacity -ErrorAction Stop)
        for ($i = 0; $i -lt $st.Count; $i++) {
            $des = Get-Num $st[$i].DesignedCapacity; $full = $(if ($i -lt $fc.Count) { Get-Num $fc[$i].FullChargedCapacity } else { $null })
            $out += [ordered]@{ Name = ([string]$st[$i].DeviceName).Trim(); DesignmWh = $des; FullmWh = $full; Cycles = $(try { Get-Num (@(Get-CimInstance -Namespace root/wmi -ClassName BatteryCycleCount -ErrorAction Stop)[$i].CycleCount) } catch { $null }) }
        }
    } catch {}
    return $out
}
function Get-BatteryWearPct($Battery) {
    # 마모율 = 100 - 완충 용량 / 설계 용량 (값이 없거나 이상하면 $null)
    $des = Get-Num (Get-Prop $Battery 'DesignmWh'); $full = Get-Num (Get-Prop $Battery 'FullmWh')
    if ($null -eq $des -or $null -eq $full -or $des -le 0 -or $full -le 0) { return $null }
    return [math]::Max(0.0, [math]::Round(100 - 100 * $full / $des, 0))
}
function Get-PartsSummary($Data) {
    # AIDA64 요약처럼 부품을 한눈에 (보고서 위쪽 표) — 항목·내용 쌍
    $s = Get-Prop $Data 'System'; $rows = @()
    $cpu = [string](Get-Prop $s 'CPU'); if ($cpu) { $rows += , @('CPU', "$cpu$(if (Get-Prop $s 'Cores') { " ($(Get-Prop $s 'Cores')C/$(Get-Prop $s 'Threads')T)" })$(if ($mcv = [string](Get-Prop $s 'Microcode')) { " · 마이크로코드 $mcv" })") }
    $mb = [string](Get-Prop $s 'Board'); if ($mb) { $rows += , @('메인보드', "$mb$(if (Get-Prop $s 'BIOS') { " · BIOS $(Get-Prop $s 'BIOS')" })") }
    $dm = @(Get-Arr (Get-Prop $Data 'Dimms'))
    if ($dm.Count) {
        $tot = 0; foreach ($m in $dm) { $tot += [int](Get-Num (Get-Prop $m 'SizeGB')) }
        $sizes = (@($dm | ForEach-Object { "$([int](Get-Num (Get-Prop $_ 'SizeGB')))" }) -join '+')
        $ty = [string](Get-Prop $dm[0] 'DDR'); $sp = [int](Get-Num (Get-Prop $dm[0] 'ConfiguredMHz'))
        $rows += , @('RAM', "$tot GB ($sizes GB$(if ($ty) { ", $ty" })$(if ($sp -gt 0) { "-$sp" }))")
    } elseif (Get-Num (Get-Prop $s 'RamGB')) { $rows += , @('RAM', "$(Get-Prop $s 'RamGB') GB") }
    $gp = @(Get-Arr (Get-Prop $Data 'Gpus') | ForEach-Object { "$(Get-GpuLabel $_)$(if (Get-Num (Get-Prop $_ 'VramGB')) { " ($(Get-Prop $_ 'VramGB') GB)" })" })
    if ($gp.Count) { $rows += , @('그래픽카드', ($gp -join ' / ')) }
    $dk = @(Get-Arr (Get-Prop $Data 'Disks') | ForEach-Object { $st = Get-DiskStatus $_; $ni = Get-NvmeInfo $_; "$(Get-Prop $_ 'Name') $(Get-Prop $_ 'SizeGB') GB ($(Format-DiskMedia (Get-Prop $_ 'Media')) $(Format-DiskBus (Get-Prop $_ 'Bus')))$(if ($st) { " [$st]" })$(if ($ni.H) { " · 누적 쓰기 $(Format-NvmeTB $ni.H.WriteUnits) TB" })" })   # 쓴 양 = 중고 SSD 사용량 (NVMe 건강 로그)
    $rd = Get-Num (Get-Prop (Get-Prop $Data 'DiskRead') 'MBps')
    if ($dk.Count) { $rows += , @('저장장치', (($dk -join ' / ') + $(if ($null -ne $rd) { " · 읽기 $rd MB/s" } else { '' }))) }
    if (Test-Laptop $Data) {
        $w = $null; foreach ($bt in @(Get-Arr (Get-Prop $Data 'Batteries'))) { $x = Get-BatteryWearPct $bt; if ($null -ne $x) { $w = $x } }
        $rows += , @('전원', $(if ($null -ne $w) { "노트북 (배터리 마모 $w%)" } else { '노트북' }))
    } else { $pe = Get-PsuEstimate $Data; if ($pe.GpuW -gt 0 -and $pe.RecommendW -gt 0) { $rows += , @('전원', "권장 파워 $($pe.RecommendW) W 이상") } }
    $os = [string](Get-Prop $s 'OS'); if ($os) { $rows += , @('Windows', "$os$(if (Get-Prop $s 'Build') { " ($(Get-Prop $s 'Build'))" })") }
    return $rows
}
function Test-Laptop($Data) {
    # 노트북: Windows 가 'Mobile' 로 알려 주거나, 그래픽카드 이름에 Laptop·Mobile·Max-Q
    if ([bool](Get-Prop (Get-Prop $Data 'System') 'IsLaptop')) { return $true }
    return [bool](@(Get-Arr (Get-Prop $Data 'Gpus') | Where-Object { [string](Get-Prop $_ 'Name') -match '(?i)\b(Laptop|Mobile)\b|Max-Q' }).Count)
}
# 노트북은 교체용 파워가 없으므로 '파워' 원인을 어댑터·배터리 안내로
$script:LaptopGpuSteps = @(
    '그래픽카드 오버클럭/언더볼트 설정 해제 (MSI Afterburner 기본값)',
    'VRAM 검사(memtest_vulkan) 10분 이상 실행 → error 가 나오면 VRAM 불량',
    '노트북 제조사 사이트에서 그래픽 드라이버·BIOS 업데이트',
    '그래도 반복되면 노트북 제조사 서비스센터 점검 (진단 보고서 첨부)'
)
$script:LaptopPowerSteps = @(
    '정품(같은 와트 수) 전원 어댑터로 연결해 보기 — 와트 수가 낮은 충전기는 고부하에서 꺼짐',
    '배터리 상태 확인: 명령 프롬프트에서 powercfg /batteryreport (마모가 심하면 배터리 교체)',
    '어댑터 케이블·전원 단자 접촉 확인, 멀티탭 대신 벽 콘센트에 연결',
    '바닥 통풍구 먼지·막힘 확인 (과열 보호 종료와 구분)'
)
function Get-PsuEstimate($Data) {
    # 최대 소비전력 추정과 권장 파워 용량 (측정값 우선, 없으면 모델별 대표값). 순간 전력 급증 대비 30% 여유
    $gpuW = 0.0; $gpuSrc = ''
    # 노트북(그래픽카드 이름에 Laptop·Mobile·Max-Q)은 교체용 파워가 없으므로 권장 용량을 내지 않음 (데스크톱 표로 750W 를 권하던 오판 방지)
    if (Test-Laptop $Data) { return [pscustomobject]@{ GpuW = 0; GpuSource = ''; CpuW = 0; OtherW = 0; PeakW = 0; RecommendW = 0; IsLaptop = $true } }
    # 그래픽카드가 여러 장이면 합계 (가장 큰 한 장만 보면 파워를 작게 권함)
    $plSum = 0.0; foreach ($n in @(Get-Arr (Get-Prop $Data 'NvSmi'))) { $pl = Get-Num (Get-Prop $n 'PowerLimitW'); if ($null -ne $pl -and $pl -gt 0) { $plSum += [double]$pl } }
    if ($plSum -gt 0) { $gpuW = $plSum; $gpuSrc = '전력 제한값' }
    foreach ($b in @(Get-Arr (Get-Prop $Data 'Blackbox'))) { $m = Get-Num (Get-Prop $b 'MaxGpuPowerW'); if ($null -ne $m -and $m -gt $gpuW) { $gpuW = $m; $gpuSrc = '블랙박스 측정' } }
    if ($gpuW -le 0) {
        # 제조사 기준 보드 전력(TBP/TGP). 'Ti'·'SUPER'·'XT' 변형이 기본 모델에 먼저 잡히지 않도록 긴 이름부터 비교
        $tbl = @(@('RTX 5090', 575), @('RTX 4090', 450), @('RTX 5080', 360), @('RTX 4080', 320), @('RTX 3090 Ti', 450), @('RTX 3090', 350), @('RTX 3080 Ti', 350), @('RTX 3080', 320),
                 @('RTX 5070 Ti', 300), @('RTX 4070 Ti', 285), @('RTX 5070', 250), @('RTX 4070 SUPER', 220), @('RTX 4070', 200), @('RTX 3070 Ti', 290), @('RTX 3070', 220),
                 @('RTX 5060 Ti', 180), @('RTX 5060', 145), @('RTX 4060 Ti', 160), @('RTX 4060', 115), @('RTX 3060 Ti', 200), @('RTX 3060', 170), @('RTX 3050', 130),
                 @('RTX 2080 Ti', 250), @('RTX 2080', 215), @('RTX 2070', 175), @('RTX 2060', 160), @('GTX 16', 125), @('GTX 10', 150),
                 @('RX 9070 XT', 304), @('RX 9070', 220), @('RX 9060 XT', 160), @('RX 7900 XTX', 355), @('RX 7900', 315), @('RX 6950', 335), @('RX 6900', 300), @('RX 6800 XT', 300), @('RX 6800', 250),
                 @('RX 7800', 263), @('RX 7700', 245), @('RX 6750', 250), @('RX 6700', 230), @('RX 7600', 165), @('RX 6650', 180), @('RX 6600', 132), @('Arc B580', 190), @('Arc A7', 225), @('Arc A5', 175))
        $tbl = @($tbl | Sort-Object { - $_[0].Length })
        $sum = 0.0; $srcs = @()
        foreach ($g in @(Get-Arr (Get-Prop $Data 'Gpus'))) {
            $nm = [string](Get-Prop $g 'Name')
            $nmN = ($nm -replace '\((R|TM)\)', ' ' -replace '\s+', ' ')   # 'Intel(R) Arc(TM) A770' → 'Intel Arc A770'
            $w = 0.0
            foreach ($t in $tbl) { if ($nmN -match [regex]::Escape($t[0])) { $w = [double]$t[1]; $srcs += '모델 대표값'; break } }
            # 기본 디스플레이 드라이버로 동작하는 AMD 는 내장 그래픽(APU)일 수 있어 가정하지 않음 (NVIDIA 는 PC 에서 별도 그래픽카드)
            if ($w -le 0 -and (Get-Prop $g 'Vendor') -in 'NVIDIA', 'AMD' -and $nm -notmatch 'Graphics$|Vega \d+ Graphics|Radeon\(TM\) Graphics' -and -not ((Get-Prop $g 'Basic') -eq $true -and (Get-Prop $g 'Vendor') -ne 'NVIDIA')) { $w = 200.0; $srcs += '일반 그래픽카드 가정' }
            $sum += $w
        }
        if ($sum -gt 0) { $gpuW = $sum; $gpuSrc = $(if ($srcs -contains '모델 대표값') { '모델 대표값' } else { '일반 그래픽카드 가정' }) }
    }
    $cpu = [string](Get-Prop (Get-Prop $Data 'System') 'CPU')
    $cpuW = 95.0
    if ($cpu -match 'i9-1[2-4]\d{3}K|i7-1[3-4]\d{3}K|Ultra [79] 2\d{2}K') { $cpuW = 253 }   # Core Ultra 200S K: 최대 250W
    elseif ($cpu -match 'Ultra 5 2\d{2}K') { $cpuW = 160 }
    elseif ($cpu -match 'Ultra [79] ') { $cpuW = 125 }
    elseif ($cpu -match 'Ultra 5 ') { $cpuW = 95 }
    elseif ($cpu -match 'i[579]-1[2-4]\d{3}K|Ryzen 9 [579]9\d{2}X') { $cpuW = 180 }
    elseif ($cpu -match 'Ryzen 9') { $cpuW = 142 }
    elseif ($cpu -match 'Ryzen 7 \d{4}X3D') { $cpuW = 120 }
    elseif ($cpu -match 'Ryzen 7|i7-') { $cpuW = 125 }
    elseif ($cpu -match 'Ryzen 5|i5-') { $cpuW = 95 }
    elseif ($cpu -match 'i3-|Ryzen 3|Pentium|Celeron|Athlon') { $cpuW = 65 }
    $other = 75.0
    $peak = $gpuW + $cpuW + $other
    $rec = [int]([math]::Ceiling($peak * 1.3 / 50.0) * 50)
    return [pscustomobject]@{ GpuW = [int]$gpuW; GpuSource = $gpuSrc; CpuW = [int]$cpuW; OtherW = [int]$other; PeakW = [int]$peak; RecommendW = $rec }
}

function Get-Diagnosis {
    param([Parameter(Mandatory)]$Data)
    $score = [ordered]@{}; foreach ($k in $script:Causes.Keys) { $score[$k] = 0.0 }
    $why = @{}; foreach ($k in $script:Causes.Keys) { $why[$k] = New-Object System.Collections.ArrayList }
    $findings = New-Object System.Collections.ArrayList
    $add = {
        param($cause, [double]$pts, [string]$reason)
        $score[$cause] = [double]$score[$cause] + $pts
        if ($reason -and -not $why[$cause].Contains($reason)) { [void]$why[$cause].Add($reason) }
    }
    $find = {
        param([string]$level, [string]$cat, [string]$title, [string]$detail, [int]$penalty)
        [void]$findings.Add([ordered]@{ Level = $level; Category = $cat; Title = $title; Detail = $detail; Penalty = $penalty })
    }

    $meta = Get-Prop $Data 'Meta'
    $days = [int](Get-Num (Get-Prop $meta 'Days')); if ($days -le 0) { $days = 30 }
    $shut = @(Get-Arr (Get-Prop $Data 'Shutdowns'))
    $bugEv = @(Get-Arr (Get-Prop $Data 'BugChecks'))
    $dumps = @(Get-Arr (Get-Prop $Data 'Dumps'))
    $gpuEv = @(Merge-GpuEvents (Get-Prop $Data 'GpuEvents'))
    $whea = @(Get-Arr (Get-Prop $Data 'Whea'))
    $dsplit = Split-DiskEvents $Data
    $diskEv = @($dsplit.Internal); $extDiskEv = @($dsplit.External)
    $disks = @(Get-Arr (Get-Prop $Data 'Disks'))
    $memDiag = @(Get-Arr (Get-Prop $Data 'MemDiag'))
    $nv = @(Get-Arr (Get-Prop $Data 'NvSmi'))
    $therm = @(Get-Arr (Get-Prop $Data 'Thermal'))
    $dimms = @(Get-Arr (Get-Prop $Data 'Dimms'))
    $gpus = @(Get-Arr (Get-Prop $Data 'Gpus'))
    $drvInst = @(Get-Arr (Get-Prop $Data 'DriverInstalls'))
    $oc = @(Get-Arr (Get-Prop $Data 'OcTools'))
    $sys = Get-Prop $Data 'System'

    # ---- 1) 블루스크린 코드 모으기 (이벤트 + 덤프, 같은 사건은 중복 제거)
    $crashes = New-Object System.Collections.ArrayList
    foreach ($b in $bugEv) { $c = Format-BugCode (Get-Prop $b 'Code'); [void]$crashes.Add(@{ T = (ConvertTo-Date (Get-Prop $b 'T')); Code = $c; Params = @(Get-Arr (Get-Prop $b 'Params')) }) }
    foreach ($d in $dumps) {
        $t = ConvertTo-Date (Get-Prop $d 'T'); $c = Format-BugCode (Get-Prop $d 'Code'); $dp = @(Get-Arr (Get-Prop $d 'Params'))
        $dup = $false
        foreach ($x in $crashes) { if ($x.T -and $t -and [math]::Abs(($x.T - $t).TotalMinutes) -lt 30) { $dup = $true; if (-not $x.Code) { $x.Code = $c }; if (-not @($x.Params).Count) { $x.Params = $dp }; break } }
        if (-not $dup) { [void]$crashes.Add(@{ T = $t; Code = $c; Params = $dp }) }
    }
    $powerLoss = @(); $bsod41 = @()
    foreach ($s in $shut) {
        $c = Format-BugCode (Get-Prop $s 'Code'); $t = ConvertTo-Date (Get-Prop $s 'T')
        if ($c) {
            $bsod41 += $s
            $dup = $false
            foreach ($x in $crashes) { if ($x.T -and $t -and [math]::Abs(($x.T - $t).TotalMinutes) -lt 30) { $dup = $true; break } }
            if (-not $dup) { [void]$crashes.Add(@{ T = $t; Code = $c }) }
        } else { $powerLoss += $s }
    }
    $codeCount = @{}
    foreach ($x in $crashes) { $k = $x.Code; if (-not $k) { $k = '(미상)' }; $codeCount[$k] = 1 + [int]$codeCount[$k] }

    # ---- 2) 블루스크린 없이 꺼짐 (코드 0)
    $plCount = $powerLoss.Count
    $plButton = @($powerLoss | Where-Object { Get-Prop $_ 'PowerButton' }).Count
    $plSleep = @($powerLoss | Where-Object { Get-Prop $_ 'Sleep' }).Count
    if ($plCount -gt 0) {
        $eff = [math]::Max(0.0, $plCount - $plButton * 0.7)
        & $add 'PSU' ([math]::Min(45.0, 14 * $eff)) "블루스크린 없이 꺼짐 $plCount 회"
        & $add 'THERMAL' ([math]::Min(18.0, 5 * $eff)) '블루스크린 없이 꺼짐 (과열 보호 차단 가능)'
        & $add 'GPU_HW' ([math]::Min(12.0, 3 * $eff)) ''
        # 전원 버튼 강제 종료(멈춤 후)는 '전원이 끊긴' 꺼짐보다 가볍게 반영 — 버튼 종료만 여러 번이면 '심각'으로 올리지 않음
        $plReal = $plCount - $plButton
        $lv = if ($plReal -ge 3) { 'bad' } else { 'warn' }
        $d = "블루스크린 기록 없이 전원이 끊긴 것처럼 꺼진 기록입니다. 파워 부족·노후, 과열 보호, 전원 케이블/멀티탭 접촉 불량에서 전형적으로 나타납니다."
        if ($plButton) { $d += " (이 중 $plButton 회는 전원 버튼을 길게 눌러 끈 흔적이 있습니다 — 멈춤 후 강제 종료였을 수 있습니다.)" }
        if ($plSleep) {
            $d += " $plSleep 회는 절전 진입/복귀 중에 발생했습니다 (드라이버·BIOS 절전 설정 문제가 흔함)."
            & $add 'DRIVER' ([math]::Min(20, 8 * $plSleep)) "절전 진입/복귀 중 꺼짐 $plSleep 회"
        }

        & $find $lv 'PSU' "갑자기 꺼짐 $plCount 회 (블루스크린 없음)" $d ([math]::Min(35, 10 * $plReal + 4 * $plButton))
    }

    # ---- 3) 블루스크린
    if ($crashes.Count -gt 0) {
        $parts = @()
        foreach ($k in ($codeCount.Keys | Sort-Object { -$codeCount[$_] })) {
            if ($k -eq '(미상)') { $parts += "코드 미상 $($codeCount[$k])회"; continue }
            $bi = Get-BugInfo $k
            $parts += "$k $($bi.N) $($codeCount[$k])회"
            $mult = [math]::Min(3, $codeCount[$k])
            # 0x7A·0x77 인데 입출력 상태가 메모리 자원 부족(0xC000009A)이면 디스크 고장이 아님 — 그 블루스크린은 디스크 점수에서 뺌 (블루스크린 표의 해석과 같게)
            $nRes = $(if ($k -in '0x7A', '0x77') { @($crashes | Where-Object { $_.Code -eq $k -and (Get-InpageKey $k $_.Params) -eq 'resource' }).Count } else { 0 })
            foreach ($wk in $bi.W.Keys) {
                $m2 = $(if ($wk -eq 'DISK' -and $nRes) { [math]::Min(3, [math]::Max(0, $codeCount[$k] - $nRes)) } else { $mult })
                if ($m2 -gt 0) { & $add $wk ($bi.W[$wk] * $m2) $(if ($bi.W[$wk] -ge 8) { "블루스크린 $k ($($bi.N))" } else { '' }) }
            }
        }
        if ($codeCount.Count -ge 3 -and $crashes.Count -ge 3) {
            & $add 'RAM' 12 '블루스크린 코드가 매번 다름 (RAM 불량의 전형적 특징)'
            & $add 'PSU' 5 ''
        }
        & $find $(if ($crashes.Count -ge 2) { 'bad' } else { 'warn' }) 'BSOD' "블루스크린 $($crashes.Count) 회" ($parts -join ' · ') ([math]::Min(35, 10 * $crashes.Count))
    }

    # ---- 4) 그래픽카드
    $gpuCount = $gpuEv.Count
    if ($gpuCount -gt 0) {
        $tdr = @($gpuEv | Where-Object { (Get-Prop $_ 'Id') -eq 4101 -or (Get-Prop $_ 'Source') -eq 'LiveKernelEvent' }).Count
        & $add 'GPU_DRIVER' ([math]::Min(32, 4 * $gpuCount)) "그래픽 드라이버 응답 없음/오류 $gpuCount 건"
        & $add 'GPU_HW' ([math]::Min(18, 2 * $gpuCount)) "그래픽 드라이버 오류 $gpuCount 건"
        $xids = @($gpuEv | ForEach-Object { Get-Num (Get-Prop $_ 'Xid') } | Where-Object { $null -ne $_ } | ForEach-Object { [int]$_ } | Sort-Object -Unique)
        $detail = "그래픽 드라이버가 멈추거나 오류를 낸 기록입니다 (TDR $tdr 건)."
        foreach ($x in $xids) {
            if ($script:XidDb.ContainsKey($x)) {
                $xi = $script:XidDb[$x]
                foreach ($wk in $xi.W.Keys) { & $add $wk $xi.W[$wk] $(if ($xi.W[$wk] -ge 8) { "NVIDIA Xid $x ($($xi.D))" } else { '' }) }

                $detail += " Xid $x = $($xi.D)."
            }
        }
        $vramX = @($xids | Where-Object { $script:VramXids -contains $_ })
        if ($vramX.Count) {
            & $find 'bad' 'GPU_HW' 'VRAM(그래픽 메모리) 오류 신호' "NVIDIA 드라이버가 VRAM 오류(Xid $($vramX -join ', '))를 보고했습니다. VRAM 검사로 확인하세요." 30
        }
        if ($xids -contains 79) {
            & $find 'bad' 'GPU_HW' '그래픽카드가 연결에서 떨어짐 (Xid 79)' '전원 공급 불안정, 슬롯 접촉, 과열에서 주로 발생합니다. 보조전원 케이블과 파워를 먼저 점검하세요.' 25
        }
        & $find $(if ($gpuCount -ge 3) { 'bad' } else { 'warn' }) 'GPU_DRIVER' "그래픽 드라이버 오류 $gpuCount 건" $detail ([math]::Min(25, 4 * $gpuCount))
    }
    # ---- 4-1) 장치 관리자 문제 장치 (그래픽카드 코드 43·기본 디스플레이 드라이버, 저장장치 컨트롤러, 주변 장치)
    $dvp = Get-DeviceProblemFindings (Get-Prop $Data 'Devices') ([bool](Get-Prop $sys 'IsVM')) ($gpuCount -gt 0) ($crashes.Count -gt 0) (Test-Laptop $Data)
    foreach ($dvpP in $dvp.Points) { & $add $dvpP.Cause $dvpP.Pts $dvpP.Reason }
    foreach ($dvpF in $dvp.Findings) { & $find $dvpF.Level $dvpF.Category $dvpF.Title $dvpF.Detail $dvpF.Penalty }

    # ---- 5) 상관관계: 그래픽 오류 직후 꺼짐/블루스크린
    $gpuTimes = @($gpuEv | ForEach-Object { ConvertTo-Date (Get-Prop $_ 'T') } | Where-Object { $_ })
    $corr = 0; $freezeOff = 0
    foreach ($s in $powerLoss) {
        $t = ConvertTo-Date (Get-Prop $s 'T'); if (-not $t) { continue }
        foreach ($g in $gpuTimes) {
            $dm = ($t - $g).TotalMinutes
            if ($dm -ge 0 -and $dm -le 15) {
                # 전원 버튼 강제 종료는 '그래픽 오류로 멈춰서 끈 것' — 파워 부족 패턴이 아님
                if (Get-Prop $s 'PowerButton') { $freezeOff++ } else { $corr++ }
                break
            }
        }
    }
    if ($freezeOff -gt 0) {
        & $add 'GPU_DRIVER' ([math]::Min(20, 8 * $freezeOff)) "그래픽 오류 뒤 멈춰 전원 버튼으로 끔 $freezeOff 회"
        & $find 'warn' 'GPU_DRIVER' "그래픽 오류 뒤 멈춤 → 강제 종료 $freezeOff 회" '그래픽 드라이버가 멈춘 뒤 화면이 돌아오지 않아 전원 버튼으로 끈 것으로 보입니다. 드라이버를 깨끗이 다시 설치(DDU)하고, 계속되면 VRAM 검사를 하세요.' 5
    }
    if ($corr -gt 0) {
        & $add 'PSU' ([math]::Min(25, 10 * $corr)) "그래픽 오류 직후 15분 안에 꺼짐 $corr 회 (고부하 중 전력 부족 패턴)"
        & $add 'GPU_HW' ([math]::Min(25, 10 * $corr)) "그래픽 오류 직후 꺼짐 $corr 회"
        & $find 'bad' 'PSU' "그래픽 오류 직후 꺼짐 $corr 회" '그래픽카드가 오류를 낸 뒤 바로 전원이 꺼졌습니다. 게임 등 고부하에서 파워가 버티지 못하거나 그래픽카드 자체 문제일 가능성이 큽니다.' 10
    }

    # ---- 6) 드라이버 업데이트 직후 문제 시작
    $probT = New-Object 'System.Collections.Generic.List[datetime]'
    foreach ($g in $gpuTimes) { $probT.Add([datetime]$g) }
    foreach ($x in $crashes) { if ($x.T) { $probT.Add([datetime]$x.T) } }
    $inst = New-Object 'System.Collections.Generic.List[datetime]'
    if ($probT.Count -and $drvInst.Count) {
        $probT.Sort(); $firstProblem = $probT[0]
        foreach ($di in $drvInst) {
            $it = ConvertTo-Date (Get-Prop $di 'T')
            if ($null -ne $it -and $it -le $firstProblem -and ($firstProblem - $it).TotalDays -le 3) { $inst.Add($it) }
        }
        if ($inst.Count) {

            & $add 'GPU_DRIVER' 18 '그래픽 드라이버 설치 직후(3일 이내)부터 문제 시작'
            & $find 'warn' 'GPU_DRIVER' '그래픽 드라이버 설치 직후부터 문제 시작' "$((($inst | Sort-Object -Descending | Select-Object -First 1)).ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)) 드라이버 설치 후 문제가 시작됐습니다. 이전 버전으로 되돌려 보세요 (DDU 사용)." 5
        }
    }

    # ---- 안정성 지수 (Windows 신뢰성 모니터) — 보조 지표
    $stab = Get-Prop $Data 'Stability'
    if ($stab -and $null -ne (Get-Prop $stab 'Latest') -and [double](Get-Prop $stab 'Latest') -lt 3) {
        & $find 'info' 'DRIVER' "Windows 안정성 지수 낮음 ($(Get-Prop $stab 'Latest')/10)" '신뢰성 모니터가 최근 충돌·오류를 많이 기록했습니다. 시작 메뉴에서 "안정성 기록 보기"로 날짜별 오류를 확인할 수 있습니다.' 0
    }

    # ---- 최근 추세: 최근 7일이 그 전보다 하루 평균 2배 이상 잦으면 (부품이 나빠지는 중일 수 있음)
    $trend = Get-ProblemTrend $Data
    if ($trend -and $trend.Rising) {
        & $find 'info' 'META' "최근 들어 문제가 잦아짐 (최근 7일 $($trend.Recent) 건)" "그 전 $($trend.EarlierDays)일 동안은 $($trend.Earlier) 건이었습니다. 부품 상태가 나빠지는 중일 수 있으니 1순위 원인부터 빨리 점검하세요." 0
    }

    # ---- 7) WHEA 하드웨어 오류
    if ($whea.Count) {
        $w47 = @($whea | Where-Object { (Get-Prop $_ 'Id') -eq 47 }).Count
        $w17 = @($whea | Where-Object { (Get-Prop $_ 'Id') -eq 17 }).Count
        $w19 = @($whea | Where-Object { (Get-Prop $_ 'Id') -eq 19 }).Count
        $wF  = @($whea | Where-Object { (Get-Prop $_ 'Id') -eq 18 -or ((Get-Prop $_ 'Level') -le 2 -and (Get-Prop $_ 'Level') -ge 1) }).Count
        if ($w47) { & $add 'RAM' ([math]::Min(40, 10 * $w47)) "수정된 메모리 오류(WHEA 47) $w47 건" }
        if ($w17) {
            $gpuSlot = @($whea | Where-Object { (Get-Prop $_ 'Id') -eq 17 -and (Get-Prop $_ 'Comp') -match 'PCI' }).Count
            & $add 'GPU_HW' ([math]::Min(20, 2 * $w17)) "PCIe 오류(WHEA 17) $w17 건 — 그래픽카드/NVMe 슬롯"
            & $add 'DRIVER' ([math]::Min(6, $w17)) ''
        }
        if ($w19) { & $add 'CPU_OC' ([math]::Min(30, 8 * $w19)) "수정된 CPU 오류(WHEA 19) $w19 건" }
        if ($wF) { & $add 'CPU_OC' ([math]::Min(36, 12 * $wF)) "치명적 하드웨어 오류(WHEA 18) $wF 건"; & $add 'PSU' ([math]::Min(15, 5 * $wF)) "치명적 하드웨어 오류 $wF 건" }
        $d = "하드웨어가 스스로 보고한 오류입니다. 치명적 $wF · 메모리 $w47 · PCIe $w17 · CPU $w19 건."
        if ($w17 -and -not $wF -and -not $w47) { $d += ' PCIe 수정 오류만 있다면 대개 가벼운 문제입니다 (BIOS 에서 PCIe 세대를 Gen4/Gen3 로 고정하면 사라지는 경우가 많음).' }
        $lv = if ($wF -or $w47) { 'bad' } else { 'warn' }
        & $find $lv 'CPU_OC' "하드웨어 오류(WHEA) $($whea.Count) 건" $d ([math]::Min(25, 8 * $wF + 4 * $w47 + [math]::Min(5, $w17) + 3 * $w19))
    }

    # ---- 8) RAM
    # 가장 최근 '오류 없음' 결과보다 오래된 실패는 RAM 교체 등으로 해결된 것으로 봄
    $memPassT = $null
    foreach ($x in $memDiag) { if (-not (Get-Prop $x 'Failed')) { $t = ConvertTo-Date (Get-Prop $x 'T'); if ($t -and ($null -eq $memPassT -or $t -gt $memPassT)) { $memPassT = $t } } }
    $failAll = @($memDiag | Where-Object { Get-Prop $_ 'Failed' })
    $failMem = @($failAll | Where-Object { $t = ConvertTo-Date (Get-Prop $_ 'T'); -not $memPassT -or -not $t -or $t -gt $memPassT })
    if ($failMem.Count) {
        & $add 'RAM' 70 'Windows 메모리 진단에서 오류 발견'
        & $find 'bad' 'RAM' 'Windows 메모리 진단에서 RAM 오류 발견' 'RAM 불량이 거의 확실합니다. 한 개씩 꽂아 불량 모듈을 찾고 교체하세요.' 35
    } elseif ($failAll.Count) {
        & $find 'info' 'RAM' 'Windows 메모리 진단 오류 (이후 검사 통과)' "예전 검사에서 오류가 있었지만 $($memPassT.ToString('yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture)) 검사는 오류 없이 통과했습니다." 0
    }
    $xmp = $false
    # DDR5 기본(JEDEC) 최고 속도: Core Ultra 200S 는 6400, 그 외 5600 — 기본 속도를 XMP 로 오판하지 않도록
    $ddr5Std = $(if ([string](Get-Prop $sys 'CPU') -match 'Ultra [579] 2\d{2}') { 6400 } else { 5600 })
    foreach ($m in $dimms) {
        $cfg = [int](Get-Num (Get-Prop $m 'ConfiguredMHz')); $ddr = [string](Get-Prop $m 'DDR')
        if ($ddr -match '^LPDDR') { continue }   # 온보드 저전력 메모리는 XMP 가 없음 (LPDDR4X-4266 을 오버클럭으로 오판하지 않게)
        if (($ddr -eq 'DDR4' -and $cfg -gt 3200) -or ($ddr -eq 'DDR5' -and $cfg -gt $ddr5Std) -or ($ddr -eq '' -and $cfg -gt 3200 -and $cfg -lt 4400)) { $xmp = $true }
    }
    if ($xmp) {
        $memish = $score['RAM'] -gt 0
        if ($memish) { & $add 'RAM' 10 'XMP/EXPO(메모리 오버클럭) 사용 중 + 메모리 관련 오류' }
        & $find 'info' 'RAM' 'XMP/EXPO(메모리 오버클럭) 사용 중으로 보임' '대부분 문제없지만, 불안정하면 BIOS 에서 XMP/EXPO 를 끄고 테스트해 보세요.' 0
    }
    $sizes = @($dimms | ForEach-Object { [int](Get-Num (Get-Prop $_ 'SizeGB')) } | Sort-Object -Unique)
    $parts = @($dimms | ForEach-Object { [string](Get-Prop $_ 'Part') } | Where-Object { $_ } | Sort-Object -Unique)
    # 블루스크린 기록이 남을 수 있는 설정인지 (꺼져 있으면 '문제 없음'으로 오판 가능)
    $cd = Get-Prop $sys 'CrashDump'
    if ($null -ne (Get-Num $cd) -and (Get-Num $cd) -eq 0) {
        & $find 'warn' 'META' '블루스크린 덤프 저장이 꺼져 있음' '블루스크린이 나도 원인 기록이 남지 않습니다. 시스템 속성 > 고급 > 시작 및 복구 > "디버깅 정보 쓰기"를 "작은 메모리 덤프" 또는 "자동 메모리 덤프"로 바꾸세요.' 3
    }
    $pf = Get-Prop $sys 'PageFiles'
    if ($null -ne (Get-Num $pf) -and (Get-Num $pf) -eq 0) {
        & $find 'warn' 'META' '페이지 파일(가상 메모리)이 꺼져 있음' '페이지 파일이 없으면 블루스크린 덤프를 저장하지 못하고, 메모리 부족 시 프로그램이 갑자기 종료될 수 있습니다. "시스템이 관리하는 크기"로 켜 두세요.' 3
    }
    $isVM = [bool](Get-Prop $sys 'IsVM')
    # 노하드(네트워크 부팅): 디스크가 iSCSI·가상(파일) 디스크뿐이면 재부팅 시 기록이 사라지므로 블랙박스 안내
    $diskless = Test-Diskless $Data
    if ($diskless) {
        $hasBb = @(Get-Arr (Get-Prop $Data 'Blackbox')).Count -gt 0
        & $find $(if ($hasBb) { 'info' } else { 'warn' }) 'META' '노하드(네트워크 부팅) PC 로 보임' $(if ($hasBb) { '재부팅하면 Windows 기록이 사라지는 환경입니다. 아래 블랙박스 기록을 기준으로 판단하세요.' } else { '재부팅하면 Windows 기록이 사라져, 기록이 깨끗해도 문제가 없다는 뜻이 아닙니다. USB 를 꽂고 정밀 검사 원클릭(단계별 자동 테스트·자동 기록)을 실행하세요.' }) 0
    }

    if ($isVM) { & $find 'info' 'META' '가상 머신에서 실행됨' '가상 머신은 실제 하드웨어 정보를 보여 주지 않아 RAM/온도/그래픽카드 진단이 제한됩니다.' 0 }
    if (-not $isVM -and $dimms.Count -ge 2 -and ($sizes.Count -gt 1 -or $parts.Count -gt 1)) {

        & $add 'RAM' 4 '서로 다른 RAM 모듈 혼용'
        & $find 'info' 'RAM' '서로 다른 RAM 모듈을 섞어 사용 중' '용량/제품이 다른 RAM 혼용은 불안정의 원인이 될 수 있습니다.' 0
    }

    # ---- 9) 디스크
    # 내부 디스크의 고장 예측 기록(disk 52)이 있으면 아래 52 안내로만 (SMART 자체 판정과 겹쳐 두 번 세지 않음)
    $has52 = (@($diskEv | Where-Object { [string](Get-Prop $_ 'Source') -eq 'disk' -and (Get-Num (Get-Prop $_ 'Id')) -eq 52 }).Count -gt 0)
    foreach ($dk in $disks) {
        $h = [string](Get-Prop $dk 'Health')
        # USB 메모리·외장 SSD·카드는 PC 꺼짐·블루스크린의 원인이 아니므로 디스크 원인 점수 없이 안내만 (자료 보호용)
        if ((Format-DiskBus (Get-Prop $dk 'Bus')) -match '(?i)^(USB|SD|MMC)$') {
            if ($h -and $h -notmatch '^(Healthy|0|Unknown|5)$') { & $find 'warn' 'DISK' "외장 저장장치 상태 이상: $(Get-Prop $dk 'Name')" "상태: $h — USB·카드 장치라 PC 문제의 원인은 아니지만, 안의 자료를 백업하고 교체하세요." 0 }
            continue
        }
        # 'Unknown'(5)은 고장이 아니라 상태를 알려 주지 않는 디스크(iSCSI·가상·일부 USB) — 경고하지 않음
        if ($h -match '^(Warning|1)$') {
            & $add 'DISK' 25 "디스크 상태 경고: $(Get-Prop $dk 'Name')"
            & $find 'warn' 'DISK' "디스크 상태 경고: $(Get-Prop $dk 'Name')" "상태: $h — 백업해 두고 SMART 를 확인하세요." 15
        } elseif ($h -and $h -notmatch '^(Healthy|0|Unknown|5)$') {
            & $add 'DISK' 50 "디스크 상태 이상: $(Get-Prop $dk 'Name')"
            & $find 'bad' 'DISK' "디스크 상태 이상: $(Get-Prop $dk 'Name')" "상태: $h — 즉시 백업하세요." 30
        }
        # SATA SMART 속성 (CrystalDiskInfo 기준): 현재값이 임계값 아래 = 나쁨, 하드디스크의 재할당·대기·복구 불가 섹터 = 주의, 지난 검사보다 늘면 위험
        $sm = Get-AtaSmartInfo $dk; $dn = Get-Prop $dk 'Name'
        $pt = ([string]$sm.PrevT).Replace('T', ' '); if ($pt.Length -gt 16) { $pt = $pt.Substring(0, 16) }
        $ptx = $(if ($pt) { "지난 검사 ($pt) 뒤" } else { '지난 검사 뒤' })
        if (@($sm.Bad).Count) {
            & $add 'DISK' 50 "SMART 임계값 아래: $dn"
            # 이유 줄에 나쁨 항목이 없으면(16 처럼 CrystalDiskInfo 이유 목록에 없는 항목) 번호·이름으로
            $bw = @($sm.Reasons | Where-Object { $_ -like '나쁨 `(*' })
            if (-not $bw.Count) { $bw = @($sm.Bad | ForEach-Object { '나쁨 ' + [char]40 + $_ + [char]41 + ' ' + (Get-AtaAttrName $_) }) }
            $bwt = (@($bw) + @($sm.Reasons | Where-Object { $bw -notcontains $_ })) -join ' / '
            & $find 'bad' 'DISK' "디스크 SMART 항목이 임계값 아래 ($dn)" "$bwt. 드라이브가 정한 한계를 넘었습니다 — 즉시 백업하고 디스크를 교체하세요." 30
        }
        # NVMe 건강 로그를 읽었으면 위험 경고 바이트가 드라이브 자체 경고 (Windows 의 실패 예측도 같은 경고에서 옴 — 아래 NVMe 안내로만, 온도만이면 과열 안내로만)
        $ni = Get-NvmeInfo $dk; $nvCrit = ($ni.H -and $ni.Status -ne '알 수 없음' -and $ni.H.Crit -ne 0)
        # 드라이브 자체 고장 예측 (Windows 기록 52 가 없을 때 — 기록이 지워졌거나 기간 밖), Windows 상태가 이미 '이상'이면 그 안내로
        if ($sm.Predict -and -not $nvCrit -and -not $has52 -and -not ($h -and $h -notmatch '^(Healthy|0|Unknown|5|Warning|1)$')) {
            & $add 'DISK' 40 '디스크가 스스로 고장을 예측함 (SMART)'
            & $find 'bad' 'DISK' "디스크가 스스로 고장을 예측함 (SMART) — 즉시 백업 ($dn)" '드라이브가 SMART 로 곧 고장 날 수 있다고 알렸습니다. 중요한 자료를 바로 백업하고 디스크 교체를 준비하세요.' 20
        }
        if (@($sm.Grew).Count) {
            & $add 'DISK' 40 "불량 섹터 증가: $dn"
            & $find 'bad' 'DISK' "불량 섹터가 늘어나는 중 ($dn)" "$ptx 늘어남: $(@($sm.Grew) -join ' / '). 하드디스크가 계속 나빠지고 있습니다 — 바로 백업하고 교체하세요." 25
        } elseif ($sm.Caution -and -not @($sm.Bad).Count) {
            & $add 'DISK' 15 "불량 섹터 기록: $dn"
            & $find 'warn' 'DISK' "불량 섹터 기록 ($dn): 재할당 $([int]$sm.R05) · 대기 $([int]$sm.RC5) · 복구 불가 $([int]$sm.RC6)" "$(@($sm.Reasons) -join ' / ') — CrystalDiskInfo 기준 주의 상태입니다. 지금은 작동해도 숫자가 늘면 고장으로 이어집니다. 중요한 자료를 백업하고, 다음 검사에서 숫자가 늘었는지 확인하세요." 10
        }
        if (@($sm.Fell).Count) { & $find 'info' 'DISK' "SMART 값 줄어듦 ($dn)" "$ptx 줄어듦: $(@($sm.Fell) -join ' / '). 드라이브가 값을 다시 계산하면(대기 섹터가 정상으로 확인되는 경우 등) 줄어들 수 있습니다. 참고용입니다." 0 }
        # 지금 온도 (아래 'SSD 온도 높음'과 같은 기준) — 한 드라이브의 열(온도 경고 비트·지금 고온·고온 시간 증가)은 과열 점수에 한 번만
        $tc = Get-DiskTempC $dk; $tl = Get-DiskTempLimit $dk; $isHddT = (Format-DiskMedia (Get-Prop $dk 'Media')) -match '(?i)^HDD$'
        $heat = (-not $isHddT -and $null -ne $tc -and [int]$tc -ge $tl)
        # NVMe 건강 로그 (CrystalDiskInfo 기준): 위험 경고 비트·예비 공간 부족 = 위험, 예비 공간이 기준에 닿음 = 경고, 온도 경고 비트 = 과열, 미디어 오류 = 경고(늘면 위험), 고온 동작 시간
        if ($ni.H -and $ni.Status -ne '알 수 없음') {
            $nh = $ni.H; $dang = @($ni.Bits | Where-Object { $_ -ne '온도 이상' })
            $npt = $ni.PrevT.Replace('T', ' '); if ($npt.Length -gt 16) { $npt = $npt.Substring(0, 16) }
            $nptx = $(if ($npt) { "지난 검사 ($npt) 뒤" } else { '지난 검사 뒤' })
            if ($nh.SpareThr -ge 1 -and $nh.SpareThr -le 100 -and $nh.Spare -lt $nh.SpareThr -and $dang -notcontains '예비 공간 부족') { $dang += '예비 공간 부족' }
            if ($dang.Count) {
                & $add 'DISK' 50 "NVMe 위험 경고: $dn"
                & $find 'bad' 'DISK' "NVMe 가 스스로 위험 경고 ($dn): $($dang -join ' · ')" "드라이브가 보낸 위험 경고입니다 (CrystalDiskInfo 판정 나쁨 · 예비 공간 $($nh.Spare)% · 교체 기준 $($nh.SpareThr)% · 수명 사용률 $($nh.Used)%). 즉시 백업하고 SSD 교체를 준비하세요." 30
            } elseif ($nh.SpareThr -ge 1 -and $nh.SpareThr -lt 100 -and $nh.Spare -eq $nh.SpareThr) {
                & $add 'DISK' 15 "NVMe 예비 공간 기준 도달: $dn"
                & $find 'warn' 'DISK' "NVMe 예비 공간이 교체 기준에 닿음 ($dn): $($nh.Spare)%" '불량 블록을 대신할 예비 공간이 드라이브가 정한 기준까지 줄었습니다 (CrystalDiskInfo 판정 주의). 중요한 자료를 백업하고 교체를 준비하세요.' 10
            }
            if (@($ni.Bits) -contains '온도 이상' -and -not $heat) {   # 지금 온도가 기준 이상이면 아래 'SSD 온도 높음' 안내로만
                $heat = $true
                & $add 'THERMAL' 6 'NVMe 온도 경고'
                & $find 'warn' 'DISK' "NVMe 온도 경고 상태 ($dn)" '드라이브가 지금 온도 기준을 벗어났다고 알립니다. NVMe 방열판·케이스 공기 흐름을 확인하세요 (온도가 내려가면 경고가 풀림).' 3
            }
            if ($ni.MeGrew -gt 0) {
                & $add 'DISK' 40 "NVMe 미디어 오류 증가: $dn"
                & $find 'bad' 'DISK' "NVMe 미디어 오류가 늘어나는 중 ($dn)" "$nptx 늘어남: 미디어 오류 [$(Format-NvmeNum $ni.PrevMe)->$(Format-NvmeNum $nh.MediaErr)]. SSD 가 계속 나빠지고 있습니다 — 바로 백업하고 교체하세요." 25
            } elseif ($nh.MediaErr -gt 0) {
                & $add 'DISK' 15 "NVMe 미디어 오류: $dn"
                & $find 'warn' 'DISK' "NVMe 미디어 오류 기록 ($dn): $(Format-NvmeNum $nh.MediaErr) 회" '드라이브가 복구하지 못한 데이터 무결성 오류를 기록했습니다. 중요한 자료를 백업하고, 다음 검사에서 늘었는지 확인하세요.' 8
            }
            if ($ni.WtGrew -gt 0 -or $ni.CtGrew -gt 0) {
                $wtl = "NVMe 가 지난 검사 뒤 고온으로 동작함 ($dn): 경고 온도 이상 $($ni.WtGrew) 분 · 위험 온도 이상 $($ni.CtGrew) 분"
                $wtd = '드라이브가 스스로 기록한 시간입니다. NVMe 방열판·케이스 공기 흐름을 확인하세요 (뜨거우면 속도가 떨어지고 수명이 줄어듦).'
                if ($heat) { & $find 'info' 'DISK' $wtl $wtd 0 }   # 이 드라이브의 열은 이미 셈
                else { $heat = $true; & $add 'THERMAL' 6 'NVMe 고온 동작 (지난 검사 뒤)'; & $find 'warn' 'DISK' $wtl $wtd 3 }
            } elseif ($nh.WarnMin -gt 0 -or $nh.CritMin -gt 0) {
                & $find 'info' 'DISK' "NVMe 고온 동작 기록 ($dn): 경고 온도 이상 $($nh.WarnMin) 분 · 위험 온도 이상 $($nh.CritMin) 분" '드라이브가 지금까지 쌓아 온 시간입니다 (언제였는지는 알 수 없음). 다음 검사에서 늘었으면 냉각을 확인하세요.' 0
            }
        }
        # UltraDMA CRC 오류(C7)가 늘면 디스크보다 SATA 케이블·포트 문제 (CrystalDiskInfo 도 따로 봄)
        if ($sm.CrcGrew -gt 0) {
            & $add 'DISK' 8 "SATA 케이블 오류 증가: $dn"
            & $find 'warn' 'DISK' "SATA 케이블·포트 오류 증가 ($dn)" "UltraDMA CRC 오류가 지난 검사 뒤 $($sm.CrcGrew) 회 늘었습니다. 디스크 자체보다 SATA 케이블·포트 문제일 때가 많습니다 — 케이블을 새것으로 바꾸거나 다른 SATA 포트에 꽂아 보세요." 5
        }
        $we = Get-DiskWear $dk   # NVMe 는 건강 로그의 사용률 (Windows Wear 가 0 이어도)
        if ($null -ne $we -and [int]$we -ge 90) { & $add 'DISK' 15 'SSD 수명 거의 소진'; & $find 'warn' 'DISK' "SSD 수명 소진 ($(Get-Prop $dk 'Name') $we%)" '제조사 보증 쓰기량에 거의 도달 — 고장이라는 뜻은 아니지만 백업·교체를 준비하세요.' 10 }
        $re = Get-Num (Get-Prop $dk 'ReadErr')
        if ($null -ne $re -and [int64]$re -gt 0) { & $add 'DISK' 15 "복구 불가 읽기 오류 $re"; & $find 'warn' 'DISK' "디스크 읽기 오류 ($(Get-Prop $dk 'Name'))" "복구되지 않은 읽기 오류 $re 회." 8 }
        $wr = Get-Num (Get-Prop $dk 'WriteErr')
        if ($null -ne $wr -and $wr -gt 0) { & $add 'DISK' 15 "복구 불가 쓰기 오류 $wr"; & $find 'warn' 'DISK' "디스크 쓰기 오류 ($(Get-Prop $dk 'Name'))" "복구되지 않은 쓰기 오류 $wr 회." 8 }
        $isHdd = (Format-DiskMedia (Get-Prop $dk 'Media')) -match '(?i)^HDD$'
        $poh = Get-Num (Get-Prop $dk 'PowerOnHours')
        # 하드디스크는 보통 3~5년(약 2.6만~4.4만 시간) 지나면 고장률이 오름 — 상태가 정상이어도 백업·교체 계획 안내
        if ($isHdd -and $null -ne $poh -and $poh -ge 35000) { & $find 'info' 'DISK' "오래 사용한 하드디스크 ($(Get-Prop $dk 'Name'), 약 $([math]::Round($poh / 8760, 1)) 년)" '고장률이 높아지는 시기입니다. 중요한 자료를 백업하고 교체를 계획하세요.' 2 }
        # TempMaxC(TemperatureMax)는 드라이브가 알려 준 허용(경고) 온도라 '과거에 뜨거웠다'는 근거가 아님 — 판정에 쓰지 않고 표에만 표시
        # HDD 는 55°C 이상이면 수명이 크게 줄어듦 (SSD 는 70°C, NVMe 는 드라이브가 정한 경고 온도가 있으면 그것) — HDD 에 'NVMe 방열판' 안내를 하지 않도록 구분
        if ((Format-DiskMedia (Get-Prop $dk 'Media')) -match '(?i)^HDD$') { if ($null -ne $tc -and [int]$tc -ge 55) { & $add 'THERMAL' 6 'HDD 고온'; & $find 'warn' 'DISK' "HDD 온도 높음 ($tc °C)" '하드디스크 앞쪽 케이스 팬·공기 흐름을 확인하세요.' 3 } }
        elseif ($null -ne $tc -and [int]$tc -ge $tl) { & $add 'THERMAL' 6 'SSD 고온'; & $find 'warn' 'DISK' "SSD 온도 높음 ($tc °C)" 'NVMe 방열판/공기 흐름을 확인하세요.' 3 }
    }
    if ($extDiskEv.Count) {
        & $find 'info' 'DISK' "USB·카드 리더 디스크 오류 $($extDiskEv.Count) 건" 'PC 내부 디스크가 아니라 USB 메모리·외장 디스크·카드 리더에서 난 오류입니다. 해당 장치를 빼거나 바꿔 보세요 (PC 고장 원인으로 보지 않음).' 0
    }
    # 드라이브가 스스로 고장을 예측(disk 52, SMART) — 내부 디스크면 바로 백업 (USB 는 위 외장 안내)
    $pred = @($diskEv | Where-Object { [string](Get-Prop $_ 'Source') -eq 'disk' -and (Get-Num (Get-Prop $_ 'Id')) -eq 52 })
    if ($pred.Count) {
        & $add 'DISK' 40 '디스크가 스스로 고장을 예측함 (SMART)'
        & $find 'bad' 'DISK' '디스크가 스스로 고장을 예측함 (SMART) — 즉시 백업' "드라이브가 SMART 로 곧 고장 날 수 있다고 Windows 에 알렸습니다 ($($pred.Count) 건). 중요한 자료를 바로 백업하고 디스크 교체를 준비하세요." 20
    }
    #  (Windows 는 고장 예측(52)을 부팅마다 다시 기록 — 위 SMART 안내로만 세고 아래 입출력 오류 수에는 넣지 않음)
    $ioEv = @($diskEv | Where-Object { -not ([string](Get-Prop $_ 'Source') -eq 'disk' -and (Get-Num (Get-Prop $_ 'Id')) -eq 52) })
    if ($ioEv.Count) {
        & $add 'DISK' ([math]::Min(30, 3 * $ioEv.Count)) "디스크 오류 기록 $($ioEv.Count) 건"
        & $find $(if ($ioEv.Count -ge 5) { 'bad' } else { 'warn' }) 'DISK' "디스크 오류 기록 $($ioEv.Count) 건" '디스크/컨트롤러 오류는 멈춤·블루스크린의 원인이 됩니다. 케이블·펌웨어·SMART 를 확인하세요.' ([math]::Min(20, 3 * $ioEv.Count))
    }

    # ---- 10) 온도
    foreach ($g in $nv) {
        $t = Get-Num (Get-Prop $g 'Temp'); $u = Get-Num (Get-Prop $g 'Util')
        if ($null -ne $t -and [double]$t -ge 83) {
            $idle = ($null -ne $u -and [double]$u -lt 30)
            & $add 'THERMAL' $(if ($idle) { 30 } else { 12 }) "그래픽카드 $t °C$(if ($idle) { ' (저부하인데 높음)' })"
            & $find $(if ($idle) { 'bad' } else { 'warn' }) 'THERMAL' "그래픽카드 온도 높음: $t °C" $(if ($idle) { '거의 쉬는 상태인데 온도가 높습니다. 팬 고장이나 먼지 막힘을 확인하세요.' } else { '부하 중 온도입니다. 85°C 이상이 계속되면 쿨링을 개선하세요.' }) $(if ($idle) { 15 } else { 5 })
        }
    }
    if ($nv.Count -eq 0) {
        # NVIDIA 외 (AMD/Intel): Windows 공통 센서 — 부하 정보가 없으므로 높은 기준만 적용
        $gs = @(Get-Arr (Get-Prop $Data 'GpuSensors'))
        $hot = @($gs | Where-Object { (Get-Num (Get-Prop $_ 'TempC')) -ge 88 } | Sort-Object { - [double](Get-Num (Get-Prop $_ 'TempC')) }) | Select-Object -First 1
        if ($hot) {
            $tc = Get-Prop $hot 'TempC'
            & $add 'THERMAL' 14 "그래픽카드 $tc °C (Windows 센서)"
            & $find 'warn' 'THERMAL' "그래픽카드 온도 높음: $tc °C" '검사 시점의 온도입니다. 부하가 거의 없는데도 이 정도라면 팬·먼지·써멀을 점검하세요.' 5
        }
    }
    foreach ($t in $therm) { if ((Get-Num $t) -ge 90) { & $add 'THERMAL' 15 "메인보드 온도 센서 $t °C"; & $find 'warn' 'THERMAL' "메인보드 온도 센서 $t °C" 'HWiNFO 로 CPU 온도를 확인하세요.' 8; break } }

    # ---- 11) 오버클럭 도구, 오래된 드라이버
    if ($oc.Count -and ($crashes.Count + $plCount + $gpuCount) -gt 0) {
        & $add 'CPU_OC' 6 "오버클럭 도구 실행 중: $($oc -join ', ')"; & $add 'GPU_HW' 6 "오버클럭 도구 실행 중: $($oc -join ', ')"
        & $find 'info' 'CPU_OC' "오버클럭/튜닝 도구 실행 중: $($oc -join ', ')" '오버클럭·언더볼트 설정을 기본값으로 돌려 테스트해 보세요.' 0
    }
    $now = ConvertTo-Date (Get-Prop $meta 'Created'); if (-not $now) { $now = Get-Date }
    foreach ($g in $gpus) {
        $dd = ConvertTo-Date (Get-Prop $g 'DriverDate')
        if ($dd -and ($now - $dd).TotalDays -gt 365 -and (Get-Prop $g 'Vendor') -in 'NVIDIA', 'AMD' -and (Get-Prop $g 'Basic') -ne $true) {   # 기본 디스플레이 드라이버는 '제조사 드라이버 없음'으로 따로 안내
            if ($gpuCount -gt 0) { & $add 'GPU_DRIVER' 8 '그래픽 드라이버가 1년 이상 오래됨' }
            & $find 'info' 'GPU_DRIVER' "그래픽 드라이버가 오래됨 ($($dd.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)))" "$(Get-Prop $g 'Name') 드라이버를 최신 안정 버전으로 업데이트하세요." 2
        }
    }
    $biosD = ConvertTo-Date (Get-Prop $sys 'BIOSDate')
    $cpuName = [string](Get-Prop $sys 'CPU')
    # Intel 13·14세대 데스크톱 전압(Vmin) 불안정: 지금 쓰는 마이크로코드로 판단 (값을 모르면 BIOS 업데이트 안내만)
    # 수리 후 더 새로운 '전 단계 통과' 블랙박스 기록이 있으면 그 이전 실패 기록은 해결된 것으로 봄 (아래 Intel CPU 오류 근거·블랙박스 안내가 같은 기준)
    $bbAll = @(Get-Arr (Get-Prop $Data 'Blackbox'))
    $passT = $null
    foreach ($bb in $bbAll) {
        if ([string](Get-Prop $bb 'Level') -eq 'ok' -and [string](Get-Prop $bb 'Title') -match '전 단계 통과') {
            $e = ConvertTo-Date (Get-Prop $bb 'End'); if ($e -and ($null -eq $passT -or $e -gt $passT)) { $passT = $e }
        }
    }
    $vmin = Get-RaptorVminStatus $Data
    if ($vmin.Applies) {
        $vk = Get-VminRule; $vx = { param($v) '0x{0:X}' -f $v }
        # CPU 자체 오류 근거: WHEA 18·19, 블루스크린 0x124·0x101, 잘못된 CPU 명령(0xC000001D), 블랙박스 CPU 연산 검증 오류
        #  (0x7E·0x8E 는 _M 형식 0x1000007E·0x1000008E 로도 기록됨)
        $ill = @(@($bugEv) + @($dumps) | Where-Object { $_ -and (Format-BugCode (Get-Prop $_ 'Code')) -in '0x1e', '0x3b', '0x7e', '0x8e', '0x1000007e', '0x1000008e' -and (ConvertTo-NtStatus @(Get-Arr (Get-Prop $_ 'Params'))[0]) -eq [uint32]3221225501 }).Count
        # 0x124 는 첫 매개변수가 0(Machine Check)·1(CMC)이거나 모를 때만 CPU 근거 — 3(NMI)·4(PCIe)는 메인보드·확장 카드·장치 쪽 (보고서 블루스크린 표의 해석과 같게)
        #  매개변수는 같은 사건(30분 안)의 블루스크린 기록·덤프에서 (갑작스런 종료 기록에는 매개변수가 없음)
        $w124 = @(@($bugEv) + @($dumps) | Where-Object { $_ -and (Format-BugCode (Get-Prop $_ 'Code')) -eq '0x124' })
        $c124 = 0
        foreach ($x in @($crashes | Where-Object { $_.Code -eq '0x124' })) {
            $p0 = $null
            foreach ($w in $w124) {
                $wt = ConvertTo-Date (Get-Prop $w 'T'); $wp = @(Get-Arr (Get-Prop $w 'Params'))
                if ($x.T -and $wt -and $wp.Count -and [math]::Abs(($x.T - $wt).TotalMinutes) -lt 30) { $p0 = ConvertFrom-HexParam ([string]$wp[0]); if ($null -ne $p0) { break } }
            }
            if ($null -eq $p0 -or $p0 -le 1) { $c124++ }
        }
        $cpuEv = @($whea | Where-Object { (Get-Num (Get-Prop $_ 'Id')) -in 18, 19 }).Count + @($crashes | Where-Object { $_.Code -eq '0x101' }).Count + $c124 + $ill +
            @($bbAll | Where-Object { (Get-Num (Get-Prop $_ 'CpuErrors')) -gt 0 -and -not ($passT -and ($be = ConvertTo-Date (Get-Prop $_ 'End')) -and $be -lt $passT) }).Count
        $bl = $(if ([string](Get-Prop (Get-Prop $Data 'Encryption') 'Protection') -eq 'on') { ' BitLocker 가 켜져 있으니 BIOS 업데이트 전에 48자리 복구 키를 먼저 확인하세요.' } else { '' })
        $upd = "메인보드 제조사 사이트에서 마이크로코드 $(& $vx $vk.Recommended) 이상이 들어간 최신 BIOS 로 업데이트하고, BIOS 에서 'Intel 기본 설정(Intel Default Settings)'을 쓰세요."
        $rma = 'CPU 보증(RMA) 문의: 정품 박스 CPU 는 Intel 고객지원, 벌크(트레이) CPU 는 구입처, 완제품 PC 는 제조사. Intel 은 이 CPU 들의 보증을 2년 연장했습니다(구입일로부터 최대 5년).'
        if ($vmin.State -eq 'old') {
            & $find 'warn' 'CPU_OC' "Intel 13·14세대 전압 문제: BIOS 업데이트 필요 (마이크로코드 $(& $vx $vmin.Rev) → $(& $vx $vk.Recommended) 이상)" ("이 CPU 는 Intel 이 인정한 전압(Vmin) 불안정 문제 대상인데, 지금 마이크로코드에는 근본 수정(0x12B)이 없습니다. $upd 마이크로코드는 더 나빠지는 것을 막을 뿐 이미 열화된 CPU 를 고치지는 못합니다." + $(if ($cpuEv) { " 이미 CPU 오류가 기록되어 있으니, 업데이트 뒤에도 계속되면 $rma" } else { '' }) + $bl) 3
        } elseif ($vmin.State -in 'partial', 'ok' -and $cpuEv) {
            & $find 'warn' 'CPU_OC' "마이크로코드 $(& $vx $vmin.Rev) 인데도 CPU 오류 — Intel 13·14세대 CPU 가 이미 열화됐을 수 있음" ("전압 문제 보호는 적용되어 있지만 CPU 오류(WHEA 18·19, 블루스크린 0x124·0x101, 잘못된 CPU 명령, 연산 검증 오류)가 기록되었습니다. 이미 열화된 CPU 는 마이크로코드로 고쳐지지 않습니다." + $(if ($vmin.State -eq 'partial') { " 먼저 마이크로코드 $(& $vx $vk.Recommended) 이상이 들어간 BIOS 로 업데이트하세요." } else { '' }) + " BIOS 를 기본값으로 초기화(XMP 끄기)하고 다시 시험해도 계속되면 $rma" + $bl) 3
        } elseif ($vmin.State -eq 'partial') {
            & $find 'info' 'CPU_OC' "Intel 13·14세대 전압 문제 대상 CPU — 마이크로코드 $(& $vx $vmin.Rev) (근본 수정 적용, $(& $vx $vk.Recommended) 이상 권장)" ("근본 수정(0x12B)은 적용되어 있습니다. Intel 은 지금 며칠씩 켜 두고 가벼운 작업만 할 때를 보완한 마이크로코드 $(& $vx $vk.Recommended) 이상을 권장합니다. $upd" + $bl) 0
        } elseif ($vmin.State -eq 'ok') {
            & $find 'info' 'CPU_OC' "Intel 13·14세대 전압 문제 대상 CPU — 마이크로코드 $(& $vx $vmin.Rev) (보호 적용됨)" "Intel 이 권장하는 마이크로코드($(& $vx $vk.Recommended) 이상)가 적용되어 있습니다. BIOS 에서 'Intel 기본 설정(Intel Default Settings)'을 쓰면 더 안전합니다." 0
        } else {
            & $find 'info' 'CPU_OC' 'Intel 13·14세대 CPU' 'BIOS 를 최신(마이크로코드 0x12F 이상 포함)으로 업데이트하세요. 구버전 BIOS 는 CPU 불안정/열화 문제가 알려져 있습니다.' 0
        }
        if ($crashes.Count -or $whea.Count) { & $add 'CPU_OC' 10 'Intel 13·14세대 CPU + 크래시 (알려진 불안정 이슈)' }
    }
    # BIOS 가 오래됨 — 위 Intel 안내가 이미 BIOS 업데이트를 말하면 겹치지 않게
    if (-not $vmin.Applies -and $biosD -and ($now - $biosD).TotalDays -gt 365 * 3 -and ($crashes.Count + $whea.Count) -gt 0) {
        & $find 'info' 'CPU_OC' "메인보드 BIOS 가 오래됨 ($($biosD.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)))" '안정성 개선이 포함된 최신 BIOS 를 확인하세요.' 0
    }
    if ((Get-Prop $sys 'FastStartup') -eq 1 -and ($plCount + $crashes.Count) -gt 0) {
        & $find 'info' 'DRIVER' '빠른 시작(Fast Startup) 켜짐' '종료/부팅 관련 문제가 있으면 제어판 > 전원 옵션에서 "빠른 시작 켜기"를 꺼 보세요.' 0
    }
    # ---- 블랙박스(실시간 기록) — 노하드 등 이벤트 기록이 남지 않는 PC
    # 수리 후 더 새로운 '전 단계 통과' 기록($passT, 위에서 계산)이 있으면, 그 이전 실패 기록은 해결된 것으로 보고 참고로만 표시
    $bbLaptop = Test-Laptop $Data
    foreach ($bb in $bbAll) {
        $lvl = [string](Get-Prop $bb 'Level'); $cz = [string](Get-Prop $bb 'Cause'); $tt = [string](Get-Prop $bb 'Title')
        if ($cz -and -not $script:Causes.Contains($cz)) { $cz = '' }   # 알 수 없는 원인 이름(다른 버전·손으로 고친 기록)은 원인 없이 표시
        $be = ConvertTo-Date (Get-Prop $bb 'End')
        if ($passT -and $be -and $be -lt $passT -and $lvl -in 'bad', 'warn') {
            & $find 'info' 'META' "$tt (이후 테스트 통과)" ("$(Get-Prop $bb 'Detail') — $($passT.ToString('yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture)) 에 단계별 정밀 테스트를 모두 통과해 해결된 것으로 봅니다.") 0
            continue
        }
        # 노트북은 교체용 파워가 없음 — 블랙박스의 '파워' 판정 문구 뒤에 어댑터·배터리 안내를 덧붙임
        $bbDet = [string](Get-Prop $bb 'Detail'); if ($cz -eq 'PSU' -and $bbLaptop) { $bbDet += ' (노트북: 파워 대신 전원 어댑터·배터리를 점검하세요.)' }
        if ($lvl -eq 'bad') {
            if ($cz) { & $add $cz 45 $tt }
            & $find 'bad' $(if ($cz) { $cz } else { 'META' }) $tt $bbDet 20
        } elseif ($lvl -eq 'warn') {
            if ($cz) { & $add $cz 20 $tt }
            & $find 'warn' $(if ($cz) { $cz } else { 'META' }) $tt $bbDet 8
        } elseif ($tt) { & $find 'info' 'META' $tt ([string](Get-Prop $bb 'Detail')) 0 }
    }
    # ---- GPU 상시 기록 (nvidia-smi) — 평소 사용 중 기록. '# STOP' 없이 끝나고 곧 '갑자기 꺼짐'이 있으면 꺼지는 순간의 그래픽카드 상태가 남은 것
    foreach ($nl in @(Get-Arr (Get-Prop $Data 'NvLogs'))) {
        $lvl = [string](Get-Prop $nl 'Level'); $cz = [string](Get-Prop $nl 'Cause'); $tt = [string](Get-Prop $nl 'Title'); $dt = [string](Get-Prop $nl 'Detail')
        if ($cz -and -not $script:Causes.Contains($cz)) { $cz = '' }
        $sd = Get-NvLogShutdownMatch $nl (Get-Prop $Data 'Shutdowns') (Get-Prop $Data 'NvLogs') (Get-Prop $Data 'CleanShutdowns') (Get-Prop $Data 'Boots')
        if ($sd) {
            $ls = Get-Prop $nl 'Last'; $lt = Get-Num (Get-Prop $ls 'TempC'); $lp = Get-Num (Get-Prop $ls 'PowerW'); $lu = Get-Num (Get-Prop $ls 'UtilPct'); $mp = Get-Num (Get-Prop $nl 'MaxPowerW'); $lim = Get-Num (Get-Prop $nl 'LimitW')
            $st = "마지막 기록 $(([string](Get-Prop $nl 'End')).Replace('T', ' ')) · GPU $(if ($null -ne $lt) { "$lt °C" } else { '-' }) · $(if ($null -ne $lp) { "$lp W" } else { '-' }) · 사용률 $(if ($null -ne $lu) { "$lu%" } else { '-' })"
            # 고부하 = 사용률 70% 이상, 또는 카드 전력 제한값의 75% 이상 (제한값이 없으면 100W 넘게 쓰던 카드가 최고 전력의 80% 이상) — 같은 기록의 최고값만 보면 내내 한가하던 기록도 고부하로 보임
            $heavy = ($null -ne $lu -and $lu -ge 70)
            if (-not $heavy -and $null -ne $lp) { if ($null -ne $lim -and $lim -gt 0) { $heavy = ($lp -ge 0.75 * $lim) } elseif ($null -ne $mp -and $mp -ge 100) { $heavy = ($lp -ge 0.8 * $mp) } }
            if (Get-Prop $sd 'PowerButton') {
                # 멈춘 뒤 전원 버튼으로 끈 것 (파워 문제 패턴 아님 — 그래픽 오류와 겹치면 위 '멈춤 → 강제 종료' 분석에 반영됨)
                & $find 'info' 'META' 'GPU 상시 기록: 멈춘 뒤 전원 버튼으로 끈 기록' "$st. 화면이 멈춰 전원 버튼으로 끈 것으로 보입니다. 같은 일이 반복되면 그래픽 드라이버를 깨끗이 다시 설치하고 VRAM 검사를 하세요." 0
            } else {
                if ($null -ne $lt -and $lt -ge 88) { $c2 = 'THERMAL'; $t2 = 'GPU 상시 기록: 고온 상태에서 갑자기 꺼짐 (과열 의심)' }
                elseif ($heavy) { $c2 = 'PSU'; $t2 = 'GPU 상시 기록: 그래픽카드 고부하 중 갑자기 꺼짐 (파워 의심)' }
                else { $c2 = 'PSU'; $t2 = 'GPU 상시 기록: 낮은 부하에서 갑자기 꺼짐' }
                & $add $c2 30 $t2
                & $find 'bad' $c2 $t2 "$st. 기록이 꺼지는 순간까지 이어졌습니다. 고부하에서 꺼졌다면 파워 용량·노후, 고온이면 쿨링을 먼저 점검하세요." 15
            }
        }
        if ($lvl -eq 'bad') { if ($cz) { & $add $cz 30 $tt }; & $find 'bad' $(if ($cz) { $cz } else { 'META' }) $tt $dt 12 }
        elseif ($lvl -eq 'warn') { if ($cz) { & $add $cz 12 $tt }; & $find 'warn' $(if ($cz) { $cz } else { 'META' }) $tt $dt 5 }
        elseif ($tt -and -not $sd) { & $find 'info' 'META' $tt $dt 0 }
    }
    $errs = @(Get-Arr (Get-Prop $Data 'Errors'))
    if (-not (Get-Prop $meta 'IsAdmin')) { & $find 'info' 'META' '관리자 권한 없이 실행됨' '일부 기록(덤프 파일 등)을 읽지 못했을 수 있습니다. 원클릭검사.bat 으로 실행하세요.' 0 }
    if ($errs.Count) { & $find 'info' 'META' "일부 항목 수집 실패 $($errs.Count) 건" (($errs | ForEach-Object { "$(Get-Prop $_ 'Step'): $(Get-Prop $_ 'Msg')" }) -join ' / ') 0 }
    # ---- BitLocker: BIOS·메인보드 작업 전에 복구 키 (안내만, 감점 없음)
    if ($enc = Get-EncryptionCaution (Get-Prop $Data 'Encryption') (Get-Prop $meta 'IsAdmin')) { & $find $enc.Level 'META' $enc.Title $enc.Detail 0 }
    # ---- Windows 기록 범위 (이벤트 뷰어·신뢰성 모니터처럼 실제로 남은 기간) — 지워졌거나 덮어써졌으면 읽은 만큼만 말함
    $cov = Get-LogCoverage $Data
    # 7일 안에(요청 기간이 그보다 짧으면 그 기간 안에) System 기록이 지워짐 → 경고·판단 보류
    $covClear = [bool]($cov -and $cov.Reason -eq 'cleared' -and $cov.CoveredDays -lt [math]::Min(7, $cov.Requested))
    if ($cov -and ($cov.CoveredDays -lt $cov.Requested - 1 -or $covClear)) {
        $covWhy = switch ($cov.Reason) {
            'cleared' { "$($cov.ClearT) 에 기록이 지워짐 (정리 프로그램 등). " }
            'install' { "Windows 설치·대형 업데이트($($cov.Oldest)) 이후 기록만 있음. " }
            'size' { "기록 크기 한도($($cov.MaxMB) MB)로 오래된 기록이 덮어써짐. " }
            default { '' }
        }
        $covTitle = $(if ($cov.CoveredDays -lt 1) { "Windows 기록이 최근 하루도 안 되는 분량만 남아 있음 (요청 $($cov.Requested) 일)" } else { "Windows 기록이 최근 $($cov.CoveredDays) 일 분량만 남아 있음 (요청 $($cov.Requested) 일)" })
        & $find $(if ($covClear) { 'warn' } else { 'info' }) 'META' $covTitle "$($covWhy)그 이전의 꺼짐·블루스크린·하드웨어 오류는 확인할 수 없습니다. 증상이 계속되면 정밀 검사(블랙박스)로 직접 확인하세요." 0
    }
    if ($cov -and $cov.AppClearT) { & $find 'info' 'META' "프로그램 기록(Application)이 $($cov.AppClearT) 에 지워짐" '프로그램 충돌과 그래픽 드라이버 오류 보고(LiveKernelEvent)는 그 뒤 것만 셉니다. 꺼짐·블루스크린·하드웨어 오류(System 기록)는 그대로 남아 있습니다.' 0 }
    $eq = @(Get-Arr (Get-Prop $meta 'EventQueries') | Where-Object { $_ -and $_ -isnot [string] })
    # 질의 이름: 로그/공급자 + ID (WHEA 는 17 과 '17 제외' 두 질의라 ID 가 있어야 구분됨)
    $eqLabel = { param($q) $pv = [string](Get-Prop $q 'Provider'); $ids = [string](Get-Prop $q 'Ids')
        $idt = $(if ($ids -match '^!') { "ID $($ids -replace '!', '') 제외" } elseif ($ids) { "ID $ids" } else { '' })
        if ($pv) { "$(Get-Prop $q 'Log')/$pv$(if ($idt) { " ($idt)" })" } else { "$(Get-Prop $q 'Log')/$idt" } }
    $eqBad = @($eq | Where-Object { [string](Get-Prop $_ 'Status') -in 'denied', 'error' })
    if ($eqBad.Count) { & $find 'info' 'META' "일부 Windows 기록을 읽지 못함 ($($eqBad.Count) 건)" ((($eqBad | ForEach-Object { "$(& $eqLabel $_): $(if ([string](Get-Prop $_ 'Status') -eq 'denied') { '권한 없음' } else { '읽기 오류' })" }) -join ' · ') + ' — 이 기록에 남는 문제는 보고서에 빠졌을 수 있습니다.') 0 }
    $eqCap = @($eq | Where-Object { (Get-Prop $_ 'Capped') -eq $true })
    if ($eqCap.Count) { & $find 'info' 'META' "일부 기록은 최근 것만 읽음 ($($eqCap.Count) 종류)" ((($eqCap | ForEach-Object { "$(& $eqLabel $_): 최근 $(Get-Prop $_ 'Count') 건까지" }) -join ' · ') + ' — 그보다 오래된 같은 종류 기록은 세지 않았습니다.') 0 }

    # ---- 권장 파워 용량 (그래픽카드가 있을 때) — 파워가 의심되면 경고로, 아니면 참고로
    $psuE = Get-PsuEstimate $Data
    if ($psuE.GpuW -gt 0) {
        $txt = "최대 소비전력 약 $($psuE.PeakW)W (그래픽카드 $($psuE.GpuW)W·$($psuE.GpuSource) + CPU $($psuE.CpuW)W + 기타 $($psuE.OtherW)W). 순간 전력 급증을 고려해 정격 $($psuE.RecommendW)W 이상, 80 PLUS 인증 제품을 권장합니다. 파워 라벨의 정격 출력과 비교해 보세요."
        $psuSuspect = [double]$score['PSU'] -ge 30
        & $find $(if ($psuSuspect) { 'warn' } else { 'info' }) 'PSU' "권장 파워 용량: $($psuE.RecommendW)W 이상" $txt 0
    }

    # ---- 시스템 디스크 읽기 속도 (CrystalDiskMark 방식, 읽기 전용) — 캐시로 높게 나올 수는 있어도 낮게는 안 나오므로 '느림'만 판정
    $dr = Get-Prop $Data 'DiskRead'; $mbps = Get-Num (Get-Prop $dr 'MBps')
    if ($null -ne $mbps -and $mbps -lt 30) {
        & $add 'DISK' 10 "디스크 읽기 $mbps MB/s"
        & $find 'warn' 'DISK' "시스템 디스크 읽기가 매우 느림 ($mbps MB/s)" '정상 SSD 는 수백 MB/s 이상, 하드디스크도 100 MB/s 안팎입니다. 다른 작업(업데이트·백신 검사)이 없을 때 다시 검사해도 느리면 디스크 노후·불량을 의심하세요.' 5
    }

    # ---- 노트북 배터리 마모 (BatteryInfoView 방식) — 마모가 심하면 부하 중 갑자기 꺼질 수 있음
    foreach ($bt in @(Get-Arr (Get-Prop $Data 'Batteries'))) {
        $w = Get-BatteryWearPct $bt; if ($null -eq $w) { continue }
        $cy = Get-Num (Get-Prop $bt 'Cycles'); $cyTxt = $(if ($null -ne $cy -and $cy -gt 0) { " · 충전 $([int]$cy) 회" } else { '' })
        if ($w -ge 40) {
            if ([int]$plCount -gt 0) { & $add 'PSU' 15 "배터리 마모 $w%" }
            & $find 'warn' 'PSU' "배터리 마모 심함 (설계 대비 $w% 감소$cyTxt)" '배터리만으로 쓰면 고부하에서 갑자기 꺼질 수 있습니다. 배터리 교체를 권장합니다.' 5
        } elseif ($w -ge 20) {
            & $find 'info' 'PSU' "배터리 마모 (설계 대비 $w% 감소$cyTxt)" '사용 시간이 줄었을 수 있습니다. 마모가 40% 를 넘으면 교체를 고려하세요.' 0
        }
    }

    # ---- 결과 정리
    $isLaptop = Test-Laptop $Data
    $ranked = @()
    foreach ($k in $script:Causes.Keys) {
        $v = [math]::Round([math]::Min(100.0, $score[$k]))
        if ($v -ge 10) {
            $conf = if ($v -ge 60) { '높음' } elseif ($v -ge 30) { '중간' } else { '낮음' }
            $nm = $script:Causes[$k].Name; $steps = $script:Playbook[$k]
            if ($k -eq 'PSU' -and $isLaptop) { $nm = '전원(어댑터·배터리)'; $steps = $script:LaptopPowerSteps }
            if ($k -eq 'GPU_HW' -and $isLaptop) { $steps = $script:LaptopGpuSteps }
            $ranked += [ordered]@{ Key = $k; Name = $nm; Icon = $script:Causes[$k].Icon; Score = $v; Confidence = $conf; Reasons = @($why[$k]); Steps = $steps }
        }
    }
    $ranked = @($ranked | Sort-Object { - $_.Score })

    $penalty = 0; foreach ($f in $findings) { $penalty += [int]$f.Penalty }
    # 감점이 쌓일수록 완만하게 줄어드는 곡선 (문제 하나로 0점이 되지 않도록)
    $health = [int][math]::Round(100 * [math]::Exp(-$penalty / 90.0))
    $grade = if ($health -ge 90) { '양호' } elseif ($health -ge 70) { '주의' } elseif ($health -ge 40) { '점검 필요' } else { '위험' }
    # 노하드 + 블랙박스 기록 없음 + 문제 기록 없음: 기록이 지워져 '깨끗해 보일' 뿐이므로 양호라고 하지 않음
    if ($grade -eq '양호' -and $diskless -and -not @(Get-Arr (Get-Prop $Data 'Blackbox')).Count) { $grade = '판단 보류 (노하드: 블랙박스 기록 필요)' }
    # 최근 7일 안에 System 기록이 지워짐 + 블랙박스 기록 없음: 기록이 없어 깨끗해 보일 뿐이므로 양호라고 하지 않음
    # (덤프·페이지 파일 꺼짐 같은 작은 경고가 있어도 — 기록을 지우는 정리 프로그램이 함께 끄는 경우가 많음. 등급을 낮춘 실제 문제는 '양호' 조건이 이미 거름)
    if ($grade -eq '양호' -and $covClear -and -not @(Get-Arr (Get-Prop $Data 'Blackbox')).Count) { $grade = '판단 보류 (Windows 기록이 지워짐)' }
    $order = @{ bad = 0; warn = 1; info = 2; ok = 3 }
    $sorted = @($findings | Sort-Object @{ e = { $order[$_.Level] } }, @{ e = { - $_.Penalty } })
    if (@($sorted | Where-Object { $_.Level -in 'bad', 'warn' }).Count -eq 0) {
        $okDays = $days; $okSfx = ''
        if ($cov -and $cov.CoveredDays -lt $days) { $okDays = [math]::Max(1, $cov.CoveredDays); $okSfx = ' (남아 있는 기록 기준)' }
        $sorted = @([ordered]@{ Level = 'ok'; Category = 'OK'; Title = "최근 $okDays 일간 심각한 문제 기록 없음$okSfx"; Detail = '증상이 계속된다면 VRAM 검사와 RAM 검사로 직접 부하 테스트를 해 보세요. 기록이 남지 않는 순간 정전(파워 문제)일 수도 있습니다.'; Penalty = 0 }) + $sorted
    }

    return [ordered]@{
        Health = $health; Grade = $grade; Causes = $ranked; Findings = $sorted
        Counts = [ordered]@{ PowerLoss = $plCount; Bsod = $crashes.Count; Gpu = $gpuCount; Whea = $whea.Count; Disk = $diskEv.Count; Correlated = $corr }
        CrashCodes = $codeCount
    }
}

# =====================================================================
#  보고서
# =====================================================================
function Get-TimelineSeries($Data) {
    # 날짜별 차트 계열 — 진단 집계와 같은 기준 (블루스크린의 41 은 '꺼짐'에서 제외, 그래픽 중복 제거, USB 디스크 오류 제외)
    return [ordered]@{
        '갑자기 꺼짐' = @{ C = 'var(--c-psu)'; T = @(@(Get-Arr (Get-Prop $Data 'Shutdowns')) | Where-Object { -not (Format-BugCode (Get-Prop $_ 'Code')) } | ForEach-Object { Get-Prop $_ 'T' }) }
        '블루스크린' = @{ C = 'var(--c-bsod)'; T = @(Get-Arr (Get-Prop $Data 'BugChecks') | ForEach-Object { Get-Prop $_ 'T' }) }
        '그래픽' = @{ C = 'var(--c-gpu)'; T = @(@(Merge-GpuEvents (Get-Prop $Data 'GpuEvents')) | ForEach-Object { Get-Prop $_ 'T' }) }
        'WHEA' = @{ C = 'var(--c-whea)'; T = @(Get-Arr (Get-Prop $Data 'Whea') | ForEach-Object { Get-Prop $_ 'T' }) }
        '디스크 오류' = @{ C = 'var(--c-disk)'; T = @(@((Split-DiskEvents $Data).Internal) | ForEach-Object { Get-Prop $_ 'T' }) }
    }
}
function Get-TimelineSvg($Data) {
    $days = [int](Get-Num (Get-Prop (Get-Prop $Data 'Meta') 'Days')); if ($days -le 0) { $days = 30 }
    $end = (ConvertTo-Date (Get-Prop (Get-Prop $Data 'Meta') 'Created')); if (-not $end) { $end = Get-Date }
    $end = $end.Date
    $series = Get-TimelineSeries $Data
    $bins = @{}
    $max = 1
    foreach ($name in $series.Keys) {
        $arr = New-Object int[] $days
        foreach ($t in $series[$name].T) {
            $dt = ConvertTo-Date $t; if (-not $dt) { continue }
            $idx = $days - 1 - [int]($end - $dt.Date).TotalDays
            if ($idx -ge 0 -and $idx -lt $days) { $arr[$idx]++ }
        }
        $bins[$name] = $arr
    }
    for ($i = 0; $i -lt $days; $i++) { $sum = 0; foreach ($n in $series.Keys) { $sum += $bins[$n][$i] }; if ($sum -gt $max) { $max = $sum } }
    $W = 720; $Hh = 150; $pad = 26; $bw = ($W - $pad - 4) / $days
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append("<svg viewBox='0 0 $W $($Hh + 24)' class='tl' role='img' aria-label='날짜별 문제 기록'>")
    [void]$sb.Append("<line x1='$pad' y1='$Hh' x2='$W' y2='$Hh' class='axis'/>")
    [void]$sb.Append("<text x='$($pad - 6)' y='12' class='lbl' text-anchor='end'>$max</text><text x='$($pad - 6)' y='$Hh' class='lbl' text-anchor='end'>0</text>")
    $inv = [Globalization.CultureInfo]::InvariantCulture
    for ($i = 0; $i -lt $days; $i++) {
        $y = $Hh; $x = $pad + $i * $bw
        $day = $end.AddDays($i - $days + 1)
        $tip = @()
        foreach ($n in $series.Keys) {
            $v = $bins[$n][$i]; if ($v -le 0) { continue }
            $h = ($Hh - 14) * $v / $max; $y -= $h
            $tip += "$n $v"
            [void]$sb.Append(("<rect x='{0}' y='{1}' width='{2}' height='{3}' rx='1.5' fill='{4}'/>" -f $x.ToString('0.#', $inv), $y.ToString('0.#', $inv), ([math]::Max(1.0, $bw - 2)).ToString('0.#', $inv), $h.ToString('0.#', $inv), $series[$n].C))
        }
        if ($tip.Count) { [void]$sb.Append(("<rect x='{0}' y='0' width='{1}' height='{2}' fill='transparent'><title>{3}: {4}</title></rect>" -f $x.ToString('0.#', $inv), $bw.ToString('0.#', $inv), $Hh, $day.ToString('MM-dd', [Globalization.CultureInfo]::InvariantCulture), ($tip -join ', '))) }
        if ($i % [math]::Max(1, [int]($days / 6)) -eq 0 -or $i -eq $days - 1) { [void]$sb.Append(("<text x='{0}' y='{1}' class='lbl'>{2}</text>" -f $x.ToString('0.#', $inv), ($Hh + 16), $day.ToString('MM-dd', [Globalization.CultureInfo]::InvariantCulture))) }   # int-ok: 정수 결과가 의도됨
    }
    [void]$sb.Append('</svg><div class="legend">')
    foreach ($n in $series.Keys) { [void]$sb.Append("<span><i style='background:$($series[$n].C)'></i>$n</span>") }
    [void]$sb.Append('</div>')
    return $sb.ToString()
}

function Get-BlackboxChartSvg($A) {
    # 블랙박스 기록 그래프: GPU 온도(°C)·CPU 사용률(%)은 0~100 축, GPU 전력(W)은 최대값 기준. 단계 구간 배경, 끊긴 지점 표시
    $ser = Get-Prop $A 'Series'; if (-not $ser) { return '' }
    $sec = @(Get-Arr (Get-Prop $ser 'Sec')); if ($sec.Count -lt 2) { return '' }
    $temp = @(Get-Arr (Get-Prop $ser 'Temp')); $pow = @(Get-Arr (Get-Prop $ser 'Pow')); $cpu = @(Get-Arr (Get-Prop $ser 'Cpu')); $stg = @(Get-Arr (Get-Prop $ser 'Stage'))
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $W = 720; $H = 170; $L = 34; $R = 44; $T = 10; $B = 22
    $tMax = [double]$sec[-1]; if ($tMax -le 0) { $tMax = 1 }
    $pMax = 0.0; foreach ($p in $pow) { if ($null -ne $p -and [double]$p -gt $pMax) { $pMax = [double]$p } }; if ($pMax -le 0) { $pMax = 1 }
    $xOf = { param($t) ($L + ($W - $L - $R) * [double]$t / $tMax).ToString('0.#', $inv) }
    $yOf = { param($v, $max) ($T + ($H - $T - $B) * (1 - [math]::Min(1.0, [double]$v / $max))).ToString('0.#', $inv) }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append("<svg viewBox='0 0 $W $H' class='tl bbc' role='img' aria-label='블랙박스 기록 그래프'>")
    # 단계 구간 (이름은 선 위에 보이도록 나중에 그림)
    $labels = New-Object System.Text.StringBuilder
    $names = @{}; foreach ($p in $script:StagePlan) { $names[$p.Key] = $p.Name }; $names['manual'] = '직접 설정'
    $i = 0
    while ($i -lt $sec.Count) {
        $k = [string]$stg[$i]; $j = $i
        while ($j + 1 -lt $sec.Count -and [string]$stg[$j + 1] -eq $k) { $j++ }
        if ($k) {
            $x1 = & $xOf $sec[$i]; $x2 = & $xOf $sec[[math]::Min($j + 1, $sec.Count - 1)]
            $fill = $(if ($i % 2 -eq 0) { 'var(--soft)' } else { 'transparent' })
            [void]$sb.Append("<rect x='$x1' y='$T' width='$(([double]$x2 - [double]$x1).ToString('0.#', $inv))' height='$($H - $T - $B)' fill='$fill'/>")
            $lbl = Tr $(if ($names.ContainsKey($k)) { $names[$k] } else { $k })
            # 구간 너비에 맞춰 이름을 줄이고, 너무 좁으면 생략 (글자가 옆 구간·선과 겹치지 않게)
            $bandW = [double]$x2 - [double]$x1
            # 글자 폭 추정: 한글 10px, 그 외 6px (글꼴 10px 기준)
            $room = $bandW - 6; $acc = 0.0; $cut = $lbl.Length
            for ($ci = 0; $ci -lt $lbl.Length; $ci++) { $acc += $(if ($lbl[$ci] -match '[가-힣]') { 10.0 } else { 6.0 }); if ($acc -gt $room) { $cut = $ci; break } }
            if ($cut -ge 2) {
                if ($cut -lt $lbl.Length) { $lbl = $lbl.Substring(0, $cut - 1) + '…' }
                [void]$labels.Append("<text x='$(([double]$x1 + 3).ToString('0.#', $inv))' y='$($T + 11)' class='lbl bbl'>$(HtmlEnc $lbl)</text>")
            }
        }
        $i = $j + 1
    }
    $line = {
        param($vals, $max, $color)
        $pts = @(); for ($q = 0; $q -lt $sec.Count; $q++) { if ($null -ne $vals[$q] -and "$($vals[$q])" -ne '') { $pts += ((& $xOf $sec[$q]) + ',' + (& $yOf $vals[$q] $max)) } }
        if ($pts.Count -ge 2) { [void]$sb.Append("<polyline points='$($pts -join ' ')' fill='none' stroke='$color' stroke-width='1.6'/>") }
    }
    & $line $cpu 100 'var(--c-bsod)'
    & $line $pow $pMax 'var(--c-whea)'
    & $line $temp 100 'var(--c-psu)'
    [void]$sb.Append($labels.ToString())
    [void]$sb.Append("<line x1='$L' y1='$($H - $B)' x2='$($W - $R)' y2='$($H - $B)' class='axis'/>")
    [void]$sb.Append("<text x='$($L - 4)' y='$($T + 4)' class='lbl' text-anchor='end'>100</text><text x='$($L - 4)' y='$($H - $B)' class='lbl' text-anchor='end'>0</text>")
    [void]$sb.Append("<text x='$($W - $R + 4)' y='$($T + 4)' class='lbl'>$([int]$pMax)W</text>")
    [void]$sb.Append("<text x='$L' y='$($H - 6)' class='lbl'>0</text><text x='$($W - $R)' y='$($H - 6)' class='lbl' text-anchor='end'>$([math]::Round($tMax / 60, 1)) 분</text>")
    if (Get-Prop $A 'Abrupt') {
        $xe = & $xOf $tMax
        [void]$sb.Append("<line x1='$xe' y1='$T' x2='$xe' y2='$($H - $B)' stroke='var(--bad)' stroke-width='2' stroke-dasharray='4 3'/><text x='$xe' y='$($H - $B - 4)' class='lbl' text-anchor='end' fill='var(--bad)'>기록 끊김</text>")
    }
    [void]$sb.Append('</svg><div class="legend"><span><i style="background:var(--c-psu)"></i>GPU 온도 (°C)</span><span><i style="background:var(--c-whea)"></i>GPU 전력 (W)</span><span><i style="background:var(--c-bsod)"></i>CPU 사용률 (%)</span></div>')
    return $sb.ToString()
}

function Get-PassCertificateHtml($Data) {
    # OCCT 결과 인증처럼: 블랙박스 '전 단계 통과' 기록이 있으면 수리 후 고객에게 보여 줄 확인서 (가장 최근 통과)
    $pass = @(Get-Arr (Get-Prop $Data 'Blackbox') | Where-Object { [string](Get-Prop $_ 'Level') -eq 'ok' -and [string](Get-Prop $_ 'Title') -match '전 단계 통과' } |
        Sort-Object { [string](Get-Prop $_ 'End') } | Select-Object -Last 1)
    if (-not $pass.Count) { return '' }
    $p = $pass[0]; $end = ([string](Get-Prop $p 'End')).Replace('T', ' '); $min = [int](Get-Num (Get-Prop $p 'Minutes'))
    $shop = [string](Get-Prop (Get-Prop $Data 'Meta') 'Shop')
    $err = "CPU 연산 오류 $([int](Get-Num (Get-Prop $p 'CpuErrors'))) · RAM 검사 오류 $([long](Get-Num (Get-Prop $p 'RamErrors'))) · VRAM 검사 오류 $([int](Get-Num (Get-Prop $p 'GpuTestErrors')))"
    return "<h2>정밀 테스트 통과 확인서</h2><div class='card cmp ok'><p><b>$(HtmlEnc "이 PC 는 $end 에 끝난 단계별 정밀 테스트($min 분)를 모두 통과했습니다.")</b></p>" +
        "<p>$(HtmlEnc '대기 → CPU(연산 검증) → RAM 검사 → GPU·VRAM → 전체 부하 → 전력 출렁임 단계를 꺼짐·오류 없이 마쳤습니다.')</p><p>$(HtmlEnc $err)</p>" +
        (Get-BlackboxStageTable $p) + (Get-RecommendationCheckHtml $p) + "$(if ($shop) { "<p>$(HtmlEnc "점검: $shop")</p>" })<p class='sub'>$(HtmlEnc '확인자 서명: ____________________')</p></div>"
}
function Get-BlackboxStageTable($A) {
    # 단계별 최고값 표 (단계별 정밀 테스트 기록일 때)
    $st = @(Get-Arr (Get-Prop $A 'Stages')); if ($st.Count -eq 0) { return '' }
    $last = [string](Get-Prop $A 'LastStage'); $abrupt = [bool](Get-Prop $A 'Abrupt')
    $rows = @($st | ForEach-Object {
        $k = [string](Get-Prop $_ 'Key')
        [ordered]@{
            N = (Get-Prop $_ 'Name')
            T = $(if ($null -ne (Get-Prop $_ 'MaxGpuTempC')) { "$(Get-Prop $_ 'MaxGpuTempC') °C" } else { '-' })
            P = $(if ($null -ne (Get-Prop $_ 'MaxGpuPowerW')) { "$(Get-Prop $_ 'MaxGpuPowerW') W" } else { '-' })
            C = $(if ($null -ne (Get-Prop $_ 'MaxCpuPct')) { "$(Get-Prop $_ 'MaxCpuPct')%" } else { '-' })
            R = $(if ($abrupt -and $k -eq $last) { '여기서 꺼짐' } else { '통과' })
        }
    })
    return '<h4>단계별 최고값</h4>' + (ConvertTo-HtmlTable $rows @('N', 'T', 'P', 'C', 'R') @('단계', 'GPU 온도', 'GPU 전력', 'CPU 사용률', '결과'))
}

function ConvertTo-HtmlTable($rows, [string[]]$cols, [string[]]$heads, [string]$empty = '기록 없음 ✓') {
    $rows = @(Get-Arr $rows)
    if ($rows.Count -eq 0) { return "<p class='none'>$(HtmlEnc $empty)</p>" }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('<div class="tw"><table><thead><tr>')
    foreach ($h in $heads) { [void]$sb.Append("<th>$(HtmlEnc $h)</th>") }
    [void]$sb.Append('</tr></thead><tbody>')
    foreach ($r in $rows) {
        [void]$sb.Append('<tr>')
        foreach ($c in $cols) {
            $v = Get-Prop $r $c
            if ($v -is [bool]) { $v = $(if ($v) { '예' } else { '' }) }
            if ($c -eq 'T' -and $v) { $v = ([string]$v).Replace('T', ' ').Substring(0, [math]::Min(16, ([string]$v).Length)) }   # int-ok: 정수 결과가 의도됨
            [void]$sb.Append("<td>$(HtmlEnc $v)</td>")
        }
        [void]$sb.Append('</tr>')
    }
    [void]$sb.Append('</tbody></table></div>')
    return $sb.ToString()
}

function Get-SummaryText($Data, $Dx) {
    $s = Get-Prop $Data 'System'; $m = Get-Prop $Data 'Meta'
    $L = New-Object System.Collections.ArrayList
    [void]$L.Add("[$($script:AppName) v$($script:AppVersion)] $(([string](Get-Prop $m 'Created')).Replace('T',' ')) · 최근 $(Get-Prop $m 'Days')일")
    if (Get-Prop $m 'Shop') { [void]$L.Add('점검: %%PCSHOP%%') }
    if (Get-Prop $m 'Note') { [void]$L.Add('메모: %%PCNOTE%%') }
    [void]$L.Add("상태 점수: $($Dx.Health)/100 ($($Dx.Grade))")
    [void]$L.Add("PC: $(Get-Prop $s 'CPU') / RAM $(Get-Prop $s 'RamGB')GB / $((@(Get-Arr (Get-Prop $Data 'Gpus')) | ForEach-Object { Get-GpuLabel $_ }) -join ', ')")
    [void]$L.Add("OS: $(Get-Prop $s 'OS') (빌드 $(Get-Prop $s 'Build')) · 보드: $(Get-Prop $s 'Board') BIOS $(Get-Prop $s 'BIOS')")
    $c = $Dx.Counts
    [void]$L.Add("기록: 갑자기꺼짐 $($c.PowerLoss) · 블루스크린 $($c.Bsod) · 그래픽오류 $($c.Gpu) · WHEA $($c.Whea) · 디스크 $($c.Disk)")
    $top = @($Dx.Causes) | Select-Object -First 1
    if ($ebn = Get-EncryptionBanner $Data) { [void]$L.Add($ebn) }   # BIOS 초기화 같은 '지금 할 일' 보다 먼저
    if ($top -and $top.Score -ge 30) { [void]$L.Add("지금 할 일: $(@($top.Steps)[0])") }
    # 노하드는 Windows 기록이 비어 있으므로 블랙박스 판정과 지난 검사 대비 결과를 함께 적음
    $bb = @(Get-Arr (Get-Prop $Data 'Blackbox')) | Select-Object -First 1
    if ($bb -and (Get-Prop $bb 'Title')) { [void]$L.Add("블랙박스(최근): $(Get-Prop $bb 'Title')") }
    $pv = $Dx.Previous
    if ($pv) { [void]$L.Add($(if ([int]$pv.NewTotal) { "지난 검사($($pv.Created.Replace('T', ' '))) 이후 새 문제 $($pv.NewTotal) 건" } elseif ($pv['Gap']) { "지난 검사($($pv.Created.Replace('T', ' '))) 이후 기록 일부가 남아 있지 않아 비교할 수 없음" } else { "지난 검사($($pv.Created.Replace('T', ' '))) 이후 새 문제 없음" })) }
    if ($rl = Get-RecommendedToolLabel $Dx) { [void]$L.Add("다음 정밀 검사 추천: $rl") }
    if ($Dx.CrashCodes.Count) { [void]$L.Add("블루스크린 코드: $((($Dx.CrashCodes.Keys | ForEach-Object { "$_ x$($Dx.CrashCodes[$_])" }) -join ', '))") }
    if (@($Dx.Causes).Count) {
        [void]$L.Add('의심 원인:')
        $i = 0; foreach ($x in $Dx.Causes | Select-Object -First 3) { $i++; [void]$L.Add("  $i. $($x.Name) — $($x.Score)점(가능성 $($x.Confidence)): $(@($x.Reasons | Select-Object -First 2) -join '; ')") }
    }
    return (Tr ($L -join "`r`n")).Replace('%%PCNOTE%%', [string](Get-Prop $m 'Note')).Replace('%%PCSHOP%%', [string](Get-Prop $m 'Shop'))
}

function New-HtmlReport {
    param([Parameter(Mandatory)]$Data, [Parameter(Mandatory)]$Dx)
    $m = Get-Prop $Data 'Meta'; $s = Get-Prop $Data 'System'
    $gradeCls = Get-GradeClass $Dx
    $circ = 2 * [math]::PI * 52
    $dash = ($circ * $Dx.Health / 100).ToString('0.##', [Globalization.CultureInfo]::InvariantCulture)
    $circS = $circ.ToString('0.##', [Globalization.CultureInfo]::InvariantCulture)

    # 원인 Top
    $causeHtml = ''
    if (@($Dx.Causes).Count -eq 0) {
        $causeHtml = "<p class='none'>뚜렷한 원인 후보가 없습니다.</p>"
    } else {
        $rank = 0
        foreach ($c in $Dx.Causes | Select-Object -First 4) {
            $rank++
            $reasons = (@($c.Reasons) | Select-Object -First 4 | ForEach-Object { "<li>$(HtmlEnc $_)</li>" }) -join ''
            $steps = (@($c.Steps) | ForEach-Object { "<li>$(HtmlEnc $_)</li>" }) -join ''
            $open = if ($rank -eq 1) { ' open' } else { '' }
            $causeHtml += @"
<details class="cause"$open><summary><span class="rk">$rank</span><span class="cn">$(HtmlEnc $c.Icon) $(HtmlEnc $c.Name)</span><span class="bar"><i style="width:$($c.Score)%"></i></span><span class="sc">$($c.Score)</span><span class="cf cf-$(HtmlEnc $c.Confidence)">가능성 $(HtmlEnc $c.Confidence)</span></summary>
<div class="cb"><div><h4>근거</h4><ul>$reasons</ul></div><div><h4>해결 순서</h4><ol>$steps</ol></div></div></details>
"@
        }
    }
    $findHtml = (@($Dx.Findings) | ForEach-Object {
        $tag = switch ($_.Level) { 'bad' { '위험' } 'warn' { '주의' } 'info' { '참고' } default { '정상' } }
        "<div class='f $($_.Level)'><span class='tag'>$tag</span><div><b>$(HtmlEnc $_.Title)</b><p>$(HtmlEnc $_.Detail)</p></div></div>"
    }) -join "`n"

    $gpuRows = @(Get-Arr (Get-Prop $Data 'Gpus') | ForEach-Object { [ordered]@{ Name = (Get-GpuLabel $_); Vram = $(if (Get-Prop $_ 'VramGB') { "$(Get-Prop $_ 'VramGB') GB" } else { '' }); Driver = (Get-Prop $_ 'Driver'); DD = ([string](Get-Prop $_ 'DriverDate')).Split('T')[0]; St = (Get-Prop $_ 'Status') } })
    # 장치 관리자 문제 장치 (없으면 칸을 만들지 않음, 주의 이상이 있으면 펼침)
    $devRows = @(Get-DeviceProblemRows (Get-Prop $Data 'Devices'))
    $devSec = ''
    if ($devRows.Count) {
        $devOpen = @((Get-DeviceProblemFindings (Get-Prop $Data 'Devices') ([bool](Get-Prop $s 'IsVM')) $false $false (Test-Laptop $Data)).Findings | Where-Object { $_.Level -ne 'info' }).Count -gt 0
        $devSec = '<details class="sec"' + $(if ($devOpen) { ' open' } else { '' }) + '><summary>장치 관리자 문제 장치<span class="cnt">' + $devRows.Count + '</span></summary><div>' +
            (ConvertTo-HtmlTable $devRows @('N', 'C', 'K', 'M') @('이름', '종류', '코드', '의미')) +
            '<p class="sub">장치 관리자(devmgmt.msc)에서 노란 느낌표로 보이는 장치와, 제조사 드라이버 없이 기본 드라이버로 동작하는 그래픽카드입니다. 연결되지 않은 장치는 뺐습니다.</p></div></details>'
    }
    $nvRows = @(Get-Arr (Get-Prop $Data 'NvSmi') | ForEach-Object { [ordered]@{ Name = (Get-Prop $_ 'Name'); Temp = "$(Get-Prop $_ 'Temp') °C"; Util = "$(Get-Prop $_ 'Util') %"; Mem = "$(Get-Prop $_ 'MemUsedMB') / $(Get-Prop $_ 'MemTotalMB') MB"; Pw = "$(Get-Prop $_ 'PowerW') / $(Get-Prop $_ 'PowerLimitW') W"; Clk = "$(Get-Prop $_ 'ClockMHz') MHz" } })
    $shutRows = @(Get-Arr (Get-Prop $Data 'Shutdowns') | ForEach-Object {
        $c = Format-BugCode (Get-Prop $_ 'Code')
        [ordered]@{ T = (Get-Prop $_ 'T'); K = $(if ($c) { "블루스크린 $c" } else { '전원 끊김/멈춤' }); W = $(if ($c) { (Get-BugInfo $c).D } else { '파워·과열·전원 접촉 의심' }); B = (Get-Prop $_ 'PowerButton') }
    })
    $bugRows = @(Get-Arr (Get-Prop $Data 'BugChecks') | ForEach-Object { $bi = Get-BugInfo (Get-Prop $_ 'Code'); [ordered]@{ T = (Get-Prop $_ 'T'); C = (Get-Prop $_ 'Code'); N = $bi.N; D = $bi.D; H = (Get-BugParamHint (Format-BugCode (Get-Prop $_ 'Code')) @(Get-Arr (Get-Prop $_ 'Params'))) } })
    $dumpRows = @(Get-Arr (Get-Prop $Data 'Dumps') | ForEach-Object { $bi = Get-BugInfo (Get-Prop $_ 'Code'); [ordered]@{ T = (Get-Prop $_ 'T'); Name = (Get-Prop $_ 'Name'); C = (Get-Prop $_ 'Code'); N = $(if (Get-Prop $_ 'Code') { $bi.N } else { '' }); H = (Get-BugParamHint (Format-BugCode (Get-Prop $_ 'Code')) @(Get-Arr (Get-Prop $_ 'Params'))); KB = "$(Get-Prop $_ 'SizeKB') KB" } })
    $dimmRows = @(Get-Arr (Get-Prop $Data 'Dimms') | ForEach-Object { [ordered]@{ Slot = (Get-Prop $_ 'Slot'); Sz = "$(Get-Prop $_ 'SizeGB') GB"; Ddr = (Get-Prop $_ 'DDR'); Sp = "$(Get-Prop $_ 'ConfiguredMHz') / $(Get-Prop $_ 'RatedMHz')"; Mk = (Get-Prop $_ 'Maker'); Pt = (Get-Prop $_ 'Part') } })
    $isAdmR = (Get-Prop $m 'IsAdmin') -ne $false
    $diskRows = @(Get-Arr (Get-Prop $Data 'Disks') | ForEach-Object { [ordered]@{ Name = (Get-Prop $_ 'Name'); St = (Get-DiskStatus $_); Sm = (Format-DiskSmartCell $_ $isAdmR); Ty = "$(Format-DiskMedia (Get-Prop $_ 'Media')) $(Format-DiskBus (Get-Prop $_ 'Bus'))"; Sz = "$(Get-Prop $_ 'SizeGB') GB"; He = (Get-Prop $_ 'Health'); Tc = $(if ($null -ne ($tcv = Get-DiskTempC $_)) { "$tcv °C" }); We = $(if ($null -ne ($wev = Get-DiskWear $_)) { "$wev %" }); Re = (Get-Prop $_ 'ReadErr'); Wr = (Get-Prop $_ 'WriteErr'); Tx = $(if ($null -ne ($wcv = (Get-NvmeInfo $_).WarnC)) { "$wcv °C" } elseif ($null -ne (Get-Prop $_ 'TempMaxC')) { "$(Get-Prop $_ 'TempMaxC') °C" }); Ph = (Get-DiskPowerOnHours $_) } })
    $memD = @(Get-Arr (Get-Prop $Data 'MemDiag'))
    $summary = Get-SummaryText $Data $Dx
    $c = $Dx.Counts

    $css = @'
:root{--bg:#f5f6f8;--fg:#14181d;--muted:#5b6570;--line:#dfe3e8;--card:#fff;--soft:#eef1f4;--bad:#c62828;--warn:#a85d00;--ok:#2e7d32;--info:#3b6fd4;--accent:#2457c5;
--c-psu:#e0533d;--c-bsod:#2457c5;--c-gpu:#8e44ad;--c-whea:#d49a00;--c-disk:#16857a}
@media (prefers-color-scheme:dark){:root:not([data-theme=light]){--bg:#0f1114;--fg:#e9edf1;--muted:#9aa4ae;--line:#2a2f36;--card:#171a1f;--soft:#1f242a;--bad:#ff6b6b;--warn:#ffb74d;--ok:#66bb6a;--info:#7aa7ff;--accent:#7aa7ff}}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--fg);font:15px/1.6 "Malgun Gothic","Segoe UI",system-ui,sans-serif}
main{max-width:980px;margin:0 auto;padding:28px 16px 80px}
header{display:flex;gap:24px;align-items:center;flex-wrap:wrap;background:var(--card);border:1px solid var(--line);border-radius:14px;padding:20px}
.ring{position:relative;width:128px;height:128px;flex:none}.ring svg{transform:rotate(-90deg)}.ring circle{fill:none;stroke-width:12}
.ring .bg{stroke:var(--soft)}.ring .fg{stroke-linecap:round}.ring.ok .fg{stroke:var(--ok)}.ring.warn .fg{stroke:var(--warn)}.ring.bad .fg{stroke:var(--bad)}
.ring b{position:absolute;inset:0;display:grid;place-items:center;font-size:34px;line-height:1}.ring small{position:absolute;left:0;bottom:26px;width:100%;text-align:center;color:var(--muted);font-size:12px}
.hd{flex:1;min-width:260px}.hd h1{margin:0;font-size:22px}.hd .grade{font-size:18px;font-weight:700;margin:4px 0}.sub{color:var(--muted);font-size:13px;margin:0}
.stats{display:grid;grid-template-columns:repeat(auto-fit,minmax(120px,1fr));gap:10px;margin:16px 0}
.stat{background:var(--card);border:1px solid var(--line);border-radius:12px;padding:12px}.stat b{display:block;font-size:24px;line-height:1.2}.stat span{color:var(--muted);font-size:12px}
.stat.hot b{color:var(--bad)}
h2{font-size:17px;margin:30px 0 10px;display:flex;align-items:center;gap:8px}
.cause{background:var(--card);border:1px solid var(--line);border-radius:12px;margin:8px 0;overflow:hidden}
.cause summary{display:grid;grid-template-columns:28px minmax(120px,1.2fr) 2fr 40px auto;gap:10px;align-items:center;padding:12px 14px;cursor:pointer;list-style:none}
.cause summary::-webkit-details-marker{display:none}.rk{width:24px;height:24px;border-radius:50%;background:var(--soft);display:grid;place-items:center;font-weight:700;font-size:13px}
.cause:first-of-type .rk{background:var(--accent);color:#fff}.cn{font-weight:700}.bar{height:8px;background:var(--soft);border-radius:4px;overflow:hidden}.bar i{display:block;height:100%;background:var(--accent);border-radius:4px}
.sc{font-weight:700;text-align:right}.cf{font-size:12px;padding:2px 8px;border-radius:999px;background:var(--soft);white-space:nowrap}.cf-높음{color:var(--bad)}.cf-중간{color:var(--warn)}
.cb{display:grid;grid-template-columns:1fr 1fr;gap:16px;padding:0 16px 14px;border-top:1px solid var(--line)}.cb h4{margin:12px 0 4px;font-size:13px;color:var(--muted)}.cb ul,.cb ol{margin:0;padding-left:20px}
.f{display:flex;gap:12px;background:var(--card);border:1px solid var(--line);border-radius:12px;padding:12px 14px;margin:8px 0}.f p{margin:2px 0 0;color:var(--muted)}
.tag{flex:none;font-size:12px;font-weight:700;padding:2px 8px;border-radius:6px;height:fit-content;background:var(--soft)}
.f.bad .tag{background:var(--bad);color:#fff}.f.warn .tag{background:var(--warn);color:#fff}.f.ok .tag{background:var(--ok);color:#fff}.f.info .tag{color:var(--info)}
.card{background:var(--card);border:1px solid var(--line);border-radius:12px;padding:14px}
.tl{width:100%;height:auto}.bbl{paint-order:stroke;stroke:var(--card);stroke-width:3px}.tl .axis{stroke:var(--line)}.tl .lbl{fill:var(--muted);font-size:10px}
.legend{display:flex;gap:14px;flex-wrap:wrap;font-size:12px;color:var(--muted);margin-top:4px}.legend i{display:inline-block;width:10px;height:10px;border-radius:2px;margin-right:4px;vertical-align:-1px}
details.sec{background:var(--card);border:1px solid var(--line);border-radius:12px;margin:8px 0}details.sec>summary{padding:12px 14px;cursor:pointer;font-weight:700}details.sec>div{padding:0 14px 14px}
.cnt{font-weight:400;color:var(--muted);font-size:13px;margin-left:6px}
.tw{overflow-x:auto}table{width:100%;border-collapse:collapse;font-size:13px}th,td{text-align:left;padding:6px 8px;border-bottom:1px solid var(--line);vertical-align:top}th{color:var(--muted);font-weight:600;white-space:nowrap}
.none{color:var(--ok);margin:6px 0}.kv td:first-child{color:var(--muted);white-space:nowrap;width:120px}
pre{white-space:pre-wrap;background:var(--soft);border-radius:8px;padding:12px;font:12px/1.6 Consolas,monospace;margin:0}
.btns{display:flex;gap:8px;flex-wrap:wrap;margin-top:10px}button{font:inherit;border:1px solid var(--line);background:var(--card);color:var(--fg);border-radius:8px;padding:8px 14px;cursor:pointer}button.pri{background:var(--accent);color:#fff;border-color:var(--accent)}
footer{margin-top:40px;color:var(--muted);font-size:12px}
.sign{display:none;gap:24px;margin-top:36px}.sign div{flex:1}.sign span{font-size:12px;color:var(--muted)}.sign i{display:block;border-bottom:1px solid #000;height:36px}
.note{margin:4px 0;font-weight:600}
.next{margin:6px 0 4px;padding:8px 12px;background:var(--soft);border-radius:8px}.next span{color:var(--muted);font-size:13px}

.cmp{border-radius:12px;padding:12px 16px;margin:16px 0;border:1px solid var(--line);background:var(--card)}.cmp p{margin:2px 0 0;color:var(--muted)}
.cmp.ok{border-left:5px solid var(--ok)}.cmp.bad{border-left:5px solid var(--bad)}

@media (max-width:640px){.cause summary{grid-template-columns:24px 1fr 36px;}.cause .bar,.cause .cf{display:none}.cb{grid-template-columns:1fr}header{padding:16px}}
@media print{.sign{display:flex}button,.btns{display:none}details{break-inside:avoid}details:not([open])>*:not(summary){display:block}body{background:#fff}}
'@
    $js = @'
function copySummary(){var t=document.getElementById('sumtext').innerText;
 if(navigator.clipboard){navigator.clipboard.writeText(t).then(function(){flash('복사했습니다')},fallback)}else{fallback()}
 function fallback(){var r=document.createRange();r.selectNodeContents(document.getElementById('sumtext'));var s=getSelection();s.removeAllRanges();s.addRange(r);try{document.execCommand('copy');flash('복사했습니다')}catch(e){flash('Ctrl+C 로 복사하세요')}}}
function flash(m){var b=document.getElementById('cpbtn');var o=b.textContent;b.textContent=m;setTimeout(function(){b.textContent=o},1600)}
function openAll(v){document.querySelectorAll('details').forEach(function(d){d.open=v})}
'@
    $nextHtml = ''
    $topC = @($Dx.Causes) | Select-Object -First 1
    if ($topC -and $topC.Score -ge 30) { $nextHtml = "<p class='next'>👉 지금 할 일: <b>$(HtmlEnc @($topC.Steps)[0])</b> <span>($(HtmlEnc $topC.Name) 의심)</span></p>" }
    $cmpHtml = ''
    $pv = $Dx['Previous']
    if ($pv) {
        $pvT = ([string]$pv.Created).Replace('T', ' ').Substring(0, 16)
        $lbl = [ordered]@{ PowerLoss = '갑자기 꺼짐'; Bsod = '블루스크린'; Gpu = '그래픽 오류'; Whea = 'WHEA'; Disk = '디스크 오류'; Smart = '디스크 SMART 오류 증가'; Blackbox = '블랙박스 이상' }
        if ($pv.NewTotal -eq 0 -and $pv['Gap']) {
            $gT = ([string]$pv['Gap']).Replace('T', ' ').Substring(0, 16)
            $cmpHtml = "<div class='cmp'><b>지난 검사($pvT · $($pv.Health)점) 이후 기록 일부가 남아 있지 않아 비교할 수 없음</b><p>Windows 기록이 $gT 부터만 남아 있어(지워졌거나 덮어써짐) 그 전에 생긴 문제는 알 수 없습니다. 증상이 계속되면 정밀 검사(블랙박스)로 직접 확인하세요.</p></div>"
        } elseif ($pv.NewTotal -eq 0) {
            $cmpHtml = "<div class='cmp ok'><b>지난 검사($pvT · $($pv.Health)점) 이후 새로 생긴 문제 없음 ✓</b><p>조치가 효과를 보고 있는 것으로 보입니다. 며칠 더 사용한 뒤 다시 검사해 확인하세요.</p></div>"
        } else {
            $parts = @(); foreach ($k in $lbl.Keys) { if ($pv.New[$k]) { $parts += "$($lbl[$k]) $($pv.New[$k])" } }
            $cmpHtml = "<div class='cmp bad'><b>지난 검사($pvT · $($pv.Health)점) 이후 새 문제 $($pv.NewTotal) 건</b><p>$(HtmlEnc ($parts -join ' · ')) — 문제가 아직 해결되지 않았습니다. 아래 1순위 원인의 다음 단계를 진행하세요.</p></div>"
        }
        $tr = @(Get-Arr $Dx['Trend'])
        if ($tr.Count) {
            $steps = @($tr | ForEach-Object { $d = ([string]$_.Created); "$(HtmlEnc $(if ($d.Length -ge 10) { $d.Substring(5, 5) } else { $d })) $([int]$_.Health)" }) + @("지금 $($Dx.Health)")
            $cmpHtml += "<p class='sub'>점수 변화: $($steps -join ' → ')</p>"
        }
    }
    $memDiagText = if ($memD.Count) { $x = $memD[0]; "$(([string](Get-Prop $x 'T')).Replace('T',' ')) — $(if (Get-Prop $x 'Failed') { '❌ 오류 발견' } else { '✅ 오류 없음' })" } else { '실행 기록 없음 (메뉴에서 실행 가능)' }

    $html = @"
<!doctype html><html lang="ko"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>PC 진단 보고서 — $(HtmlEnc (Get-Prop $m 'Computer')) $(HtmlEnc ([string](Get-Prop $m 'Created')).Split('T')[0])</title><style>$css</style></head><body><main>
<header>
 <div class="ring $gradeCls"><svg width="128" height="128" viewBox="0 0 128 128"><circle class="bg" cx="64" cy="64" r="52"/><circle class="fg" cx="64" cy="64" r="52" stroke-dasharray="$dash $circS"/></svg><b>$($Dx.Health)</b><small>/ 100</small></div>
 <div class="hd"><h1>PC 진단 보고서</h1><div class="grade">상태: $(HtmlEnc $Dx.Grade)</div>
 $nextHtml
 $(if ($nextHtml -and ($ebh = Get-EncryptionBanner $Data)) { "<p class='note'>🔐 $(HtmlEnc $ebh)</p>" })
 $(if (Get-Prop $m 'Shop') { "<p class='note'>점검: %%PCSHOP%%</p>" })
 $(if (Get-Prop $m 'Note') { "<p class='note'>메모: %%PCNOTE%%</p>" })
 <p class="sub">$(HtmlEnc (Get-Prop $m 'Computer')) · $(HtmlEnc ([string](Get-Prop $m 'Created')).Replace('T',' ')) · 최근 $(Get-Prop $m 'Days')일 분석 · v$(HtmlEnc (Get-Prop $m 'Version'))</p>
 <p class="sub">$(HtmlEnc (Get-Prop $s 'CPU')) · RAM $(HtmlEnc (Get-Prop $s 'RamGB'))GB · $(HtmlEnc ((@(Get-Arr (Get-Prop $Data 'Gpus')) | ForEach-Object { Get-GpuLabel $_ }) -join ', '))</p></div>
</header>
<div class="stats">
 <div class="stat$(if ($c.PowerLoss) { ' hot' })"><b>$($c.PowerLoss)</b><span>갑자기 꺼짐</span></div>
 <div class="stat$(if ($c.Bsod) { ' hot' })"><b>$($c.Bsod)</b><span>블루스크린</span></div>
 <div class="stat$(if ($c.Gpu) { ' hot' })"><b>$($c.Gpu)</b><span>그래픽 드라이버 오류</span></div>
 <div class="stat$(if ($c.Whea) { ' hot' })"><b>$($c.Whea)</b><span>하드웨어 오류(WHEA)</span></div>
 <div class="stat$(if ($c.Disk) { ' hot' })"><b>$($c.Disk)</b><span>디스크 오류</span></div>
</div>

$(Get-PassCertificateHtml $Data)
$(if (($parts = @(Get-PartsSummary $Data)).Count) { "<h2>부품 요약</h2><div class='card'><table class='kv'>" + (($parts | ForEach-Object { "<tr><td>$(HtmlEnc $_[0])</td><td>$(HtmlEnc $_[1])</td></tr>" }) -join '') + '</table></div>' })
$cmpHtml
<h2>가장 의심되는 원인</h2>
$(if ($ebn = Get-EncryptionBanner $Data) { "<p class='note'>$(HtmlEnc $ebn)</p>" })
$causeHtml
<p class="sub">점수는 기록된 증거의 강도입니다 (100 = 매우 강함). 해결 순서대로 하나씩 시도하고 다시 검사해 보세요.</p>
$(if ($rl = Get-RecommendedToolLabel $Dx) { "<div class='cmp ok'><b>다음 정밀 검사 추천: $(HtmlEnc $rl)</b><p>프로그램의 '정밀 검사'에서 실행해 원인을 확인하세요.</p></div>" })

<h2>발견 사항</h2>
$findHtml

<h2>날짜별 기록</h2>
<div class="card">$(Get-TimelineSvg $Data)</div>

<h2>A/S · 상담용 요약</h2>
<div class="card"><pre id="sumtext">$(HtmlEnc $summary)</pre>
<p class="sub" style="margin-top:8px">원격 상담을 받을 때는 이 요약과 함께, 보고서와 같은 폴더에 있는 같은 이름의 <b>.json</b> 파일을 보내 주세요 (상담사가 같은 보고서를 열어 볼 수 있습니다).</p>
<div class="btns"><button class="pri" id="cpbtn" onclick="copySummary()">요약 복사</button>
<button onclick="openAll(true);window.print()">인쇄 / PDF 저장</button><button onclick="openAll(true)">모두 펼치기</button></div></div>

<h2>상세 기록</h2>
<details class="sec"><summary>시스템 정보</summary><div><table class="kv">
<tr><td>Windows</td><td>$(HtmlEnc (Get-Prop $s 'OS')) (빌드 $(HtmlEnc (Get-Prop $s 'Build')))</td></tr>
<tr><td>모델</td><td>$(HtmlEnc (Get-Prop $s 'Model'))</td></tr>
<tr><td>CPU</td><td>$(HtmlEnc (Get-Prop $s 'CPU')) ($(HtmlEnc (Get-Prop $s 'Cores'))코어 / $(HtmlEnc (Get-Prop $s 'Threads'))스레드)</td></tr>
$(if ($mct = Get-MicrocodeText $s) { "<tr><td>CPU 서명 / 마이크로코드</td><td>$(HtmlEnc $mct)</td></tr>" })
<tr><td>메인보드</td><td>$(HtmlEnc (Get-Prop $s 'Board')) · BIOS $(HtmlEnc (Get-Prop $s 'BIOS')) ($(HtmlEnc ([string](Get-Prop $s 'BIOSDate')).Split('T')[0]))</td></tr>
$(if ($stb = Get-Prop $Data 'Stability') { "<tr><td>Windows 안정성 지수</td><td>최근 $(HtmlEnc (Get-Prop $stb 'Latest')) / 10 · 최저 $(HtmlEnc (Get-Prop $stb 'Min')) · 평균 $(HtmlEnc (Get-Prop $stb 'Avg'))</td></tr>" })
<tr><td>마지막 부팅</td><td>$(HtmlEnc ([string](Get-Prop $s 'LastBoot')).Replace('T',' '))</td></tr>
$(if ($lct = Get-LogCoverageText $Data) { "<tr><td>Windows 기록 범위</td><td>$(HtmlEnc $lct)</td></tr>" })
$(if ($etx = Get-EncryptionText (Get-Prop $Data 'Encryption') (Get-Prop $m 'IsAdmin')) { "<tr><td>BitLocker</td><td>$(HtmlEnc $etx)</td></tr>" })
<tr><td>전원 관리</td><td>$(HtmlEnc (Get-Prop $s 'PowerPlan')) · 빠른 시작 $(if ((Get-Prop $s 'FastStartup') -eq 1) { '켜짐' } elseif ((Get-Prop $s 'FastStartup') -eq 0) { '꺼짐' } else { '-' })</td></tr>
</table></div></details>
<details class="sec"><summary>그래픽카드<span class="cnt">$($gpuRows.Count)</span></summary><div>
$(ConvertTo-HtmlTable $gpuRows @('Name','Vram','Driver','DD','St') @('이름','VRAM','드라이버','드라이버 날짜','상태'))
$(if ($nvRows.Count) { '<h4>NVIDIA 실시간 상태</h4>' + (ConvertTo-HtmlTable $nvRows @('Name','Temp','Util','Mem','Pw','Clk') @('이름','온도','사용률','VRAM','전력','클럭')) })
$(if (@(Get-Arr (Get-Prop $Data 'GpuSensors')).Count) { '<h4>그래픽 센서 (Windows 제공)</h4>' + (ConvertTo-HtmlTable (@(Get-Arr (Get-Prop $Data 'GpuSensors')) | ForEach-Object { [ordered]@{ I = "어댑터 $(Get-Prop $_ 'Index')"; T = "$(Get-Prop $_ 'TempC') °C"; F = $(if (Get-Prop $_ 'FanRPM') { "$(Get-Prop $_ 'FanRPM') RPM" } else { '-' }) } }) @('I','T','F') @('장치','온도','팬')) })

</div></details>
$devSec
<details class="sec"$(if ($c.PowerLoss -or $shutRows.Count) { ' open' })><summary>갑작스런 종료 (Kernel-Power 41)<span class="cnt">$($shutRows.Count)</span></summary><div>
$(ConvertTo-HtmlTable $shutRows @('T','K','W','B') @('시간','종류','추정','전원버튼'))
<p class="sub">예기치 않은 종료(이벤트 6008): $(@(Get-Arr (Get-Prop $Data 'Unexpected')).Count) 건</p></div></details>
<details class="sec"$(if ($bugRows.Count) { ' open' })><summary>블루스크린<span class="cnt">$($bugRows.Count)</span></summary><div>
$(ConvertTo-HtmlTable $bugRows @('T','C','N','D','H') @('시간','코드','이름','설명','매개변수 해석'))
<h4>덤프 파일</h4>$(ConvertTo-HtmlTable $dumpRows @('T','Name','C','N','H','KB') @('시간','파일','코드','이름','매개변수 해석','크기') '덤프 파일 없음')
$(if ($dumpRows.Count) { "<p class='sub'>$(HtmlEnc '원인 드라이버(.sys) 이름은 프로그램의 정밀 검사 → 블루스크린 원인 드라이버(BlueScreenView)에서 빨간 줄로 확인하세요.')</p>" })
</div></details>
<details class="sec"$(if ($c.Gpu) { ' open' })><summary>그래픽 드라이버 오류 (TDR · Xid)<span class="cnt">$($c.Gpu)</span></summary><div>
$(ConvertTo-HtmlTable (@(Get-Arr (Get-Prop $Data 'GpuEvents')) | Select-Object -First 80) @('T','Source','Id','Xid','Msg') @('시간','출처','ID','Xid','내용'))</div></details>
<details class="sec"><summary>하드웨어 오류 (WHEA)<span class="cnt">$($c.Whea)</span></summary><div>
$(ConvertTo-HtmlTable (@(Get-Arr (Get-Prop $Data 'Whea')) | Select-Object -First 80) @('T','Id','Comp','Msg') @('시간','ID','구성요소','내용'))</div></details>
<details class="sec"><summary>RAM<span class="cnt">$($dimmRows.Count)</span></summary><div>
$(ConvertTo-HtmlTable $dimmRows @('Slot','Sz','Ddr','Sp','Mk','Pt') @('슬롯','용량','종류','속도 MHz (현재/정격)','제조사','모델'))
<p class="sub">Windows 메모리 진단: $(HtmlEnc $memDiagText)</p></div></details>
<details class="sec"><summary>저장장치<span class="cnt">$($diskRows.Count)</span></summary><div>
$(if (@($diskRows | Where-Object { $_.Sm }).Count) { ConvertTo-HtmlTable $diskRows @('Name','St','Sm','Ty','Sz','He','Tc','Tx','We','Re','Wr','Ph') @('이름','종합','SMART','종류','용량','상태','온도','최고 허용(드라이브 보고)','마모','읽기오류','쓰기오류','사용시간(h)') } else { ConvertTo-HtmlTable $diskRows @('Name','St','Ty','Sz','He','Tc','Tx','We','Re','Wr','Ph') @('이름','종합','종류','용량','상태','온도','최고 허용(드라이브 보고)','마모','읽기오류','쓰기오류','사용시간(h)') })
$(if (@($diskRows | Where-Object { $_.Tx }).Count) { '<p class="sub">' + (HtmlEnc '최고 허용: 드라이브가 알려 준 경고·허용 온도입니다 (실제로 그 온도까지 올라갔다는 뜻이 아님).') + '</p>' })
$(Get-AtaSmartHtml $Data)
$(Get-NvmeHtml $Data)
<h4>디스크 오류 기록</h4>$(ConvertTo-HtmlTable (@(Get-Arr (Get-Prop $Data 'DiskEvents')) | Select-Object -First 50) @('T','Source','Id','Msg') @('시간','출처','ID','내용'))</div></details>
$(if (@(Get-Arr (Get-Prop $Data 'Blackbox')).Count) { '<details class="sec" open><summary>블랙박스 기록 (실시간 테스트)</summary><div>' + (ConvertTo-HtmlTable (@(Get-Arr (Get-Prop $Data 'Blackbox')) | ForEach-Object { [ordered]@{ F = (Get-Prop $_ 'File'); S = ([string](Get-Prop $_ 'Start')).Replace('T', ' '); M = "$(Get-Prop $_ 'Minutes') 분"; R = $(if (Get-Prop $_ 'Abrupt') { '갑자기 끊김' } else { '정상 종료' }); G = $(if ($null -ne (Get-Prop $_ 'MaxGpuTempC')) { "$(Get-Prop $_ 'MaxGpuTempC') °C" } else { '-' }); V = (Get-Prop $_ 'Title') } }) @('F','S','M','R','G','V') @('파일','시작','길이','끝','GPU 최고','판정')) + '<h4>가장 최근 기록 그래프</h4>' + (Get-BlackboxChartSvg (@(Get-Arr (Get-Prop $Data 'Blackbox')) | Select-Object -First 1)) + (Get-BlackboxStageTable (@(Get-Arr (Get-Prop $Data 'Blackbox')) | Select-Object -First 1)) + (Get-RecommendationCheckHtml (@(Get-Arr (Get-Prop $Data 'Blackbox')) | Select-Object -First 1)) + '</div></details>' })
$(if (@(Get-Arr (Get-Prop $Data 'NvLogs')).Count) { '<details class="sec"><summary>GPU 상시 기록 (nvidia-smi)</summary><div>' + (ConvertTo-HtmlTable (@(Get-Arr (Get-Prop $Data 'NvLogs')) | ForEach-Object { [ordered]@{ F = (Get-Prop $_ 'File'); S = ([string](Get-Prop $_ 'Start')).Replace('T', ' '); M = "$(Get-Prop $_ 'Minutes') 분"; R = (Get-NvLogEndText $_); G = $(if ($null -ne (Get-Prop $_ 'MaxTempC')) { "$(Get-Prop $_ 'MaxTempC') °C" } else { '-' }); P = $(if ($null -ne (Get-Prop $_ 'MaxPowerW')) { "$(Get-Prop $_ 'MaxPowerW') W" } else { '-' }); V = (Get-Prop $_ 'Title') } }) @('F','S','M','R','G','P','V') @('파일','시작','길이','끝','GPU 최고','최고 전력','판정')) + "<p class='sub'>$(HtmlEnc '기록 끊김 = 중지하지 않은 채 끝남 (꺼짐·재부팅·종료). 꺼짐 기록과 시각이 맞으면 위 원인 분석에 반영됩니다.')</p></div></details>" })
<details class="sec"><summary>그래픽 드라이버 설치 이력 · 자주 충돌한 프로그램</summary><div>
$(ConvertTo-HtmlTable (Get-Prop $Data 'DriverInstalls') @('T','Msg') @('시간','내용') '기간 내 설치 기록 없음')
<h4>자주 충돌한 프로그램</h4>$(ConvertTo-HtmlTable (Get-Prop $Data 'AppCrashes') @('App','Count') @('프로그램','횟수'))</div></details>

<div class="sign"><div><span>점검일</span><i></i></div><div><span>점검자 서명</span><i></i></div><div><span>고객 확인 서명</span><i></i></div></div>
<footer>$(if (Get-Prop $m 'Shop') { "점검: %%PCSHOP%%<br>" })$(Get-ScanTimeText $m)$(HtmlEnc $script:AppName) v$(HtmlEnc $script:AppVersion) · 이 보고서는 PC 안에서만 생성되었으며 어떤 정보도 외부로 전송되지 않았습니다.<br>
진단은 Windows 기록에 기반한 추정입니다. 하드웨어 교체 전에 정밀 검사(VRAM·RAM·부하 테스트)로 확인하세요.</footer>
</main><script>$js</script></body></html>
"@
    if ($script:UiLang -eq 'en') { $html = (Tr $html).Replace('<html lang="ko">', '<html lang="en">') }
    # 사용자가 쓴 메모는 번역하지 않고 그대로 (번역 후에 끼워 넣음)
    $html = $html.Replace('%%PCNOTE%%', [System.Net.WebUtility]::HtmlEncode([string](Get-Prop $m 'Note'))).Replace('%%PCSHOP%%', [System.Net.WebUtility]::HtmlEncode([string](Get-Prop $m 'Shop')))
    return $html
}

function Get-NewSince($Data, [datetime]$Since) {
    # 지정 시각 이후에 새로 생긴 문제 기록 수
    $n = [ordered]@{ PowerLoss = 0; Bsod = 0; Gpu = 0; Whea = 0; Disk = 0; Smart = 0; Blackbox = 0 }
    $after = { param($o) $t = ConvertTo-Date (Get-Prop $o 'T'); return ($null -ne $t -and $t -gt $Since) }
    foreach ($s in @(Get-Arr (Get-Prop $Data 'Shutdowns'))) { if (& $after $s) { if (Format-BugCode (Get-Prop $s 'Code')) { $n.Bsod++ } else { $n.PowerLoss++ } } }
    $bsodEv = @(@(Get-Arr (Get-Prop $Data 'BugChecks')) | Where-Object { & $after $_ }).Count
    if ($bsodEv -gt $n.Bsod) { $n.Bsod = $bsodEv }
    $n.Gpu = @(@(Merge-GpuEvents (Get-Prop $Data 'GpuEvents')) | Where-Object { & $after $_ }).Count
    $n.Whea = @(@(Get-Arr (Get-Prop $Data 'Whea')) | Where-Object { & $after $_ }).Count
    $n.Disk = @(@((Split-DiskEvents $Data).Internal) | Where-Object { & $after $_ }).Count   # USB·카드 리더 오류 제외
    # 내부 디스크의 SMART 가 나빠짐 (불량 섹터·SATA 케이블 오류·NVMe 미디어 오류 증가 — 진단의 '늘어나는 중'·'케이블 오류 증가' 안내와 같은 기준), 디스크 수로
    # 비교 기준이 이 시각 이후의 검사일 때만 셈 (더 오래된 검사와 비교한 증가는 지난 검사 전에 늘었을 수도 있음)
    foreach ($dk in @(Get-Arr (Get-Prop $Data 'Disks'))) {
        if ((Format-DiskBus (Get-Prop $dk 'Bus')) -match '(?i)^(USB|SD|MMC)$') { continue }
        $s = Get-AtaSmartInfo $dk; $nvi = Get-NvmeInfo $dk; $bt = ConvertTo-Date (Get-Prop (Get-Prop $dk 'SmartPrev') 'T')
        if ($bt -and $bt -ge $Since.AddMinutes(-1) -and (@($s.Grew).Count -or $s.CrcGrew -gt 0 -or $nvi.MeGrew -gt 0)) { $n.Smart++ }
    }
    # 노하드는 Windows 기록이 없으므로 지난 검사 이후 끝난 블랙박스 기록 중 이상(bad·warn) 판정도 셈
    $n.Blackbox = @(@(Get-Arr (Get-Prop $Data 'Blackbox')) | Where-Object { $e = ConvertTo-Date (Get-Prop $_ 'End'); $null -ne $e -and $e -gt $Since -and [string](Get-Prop $_ 'Level') -in 'bad', 'warn' }).Count
    return $n
}

# 영어 사용자에게 한글 파일·폴더 이름이 보이지 않도록 언어별 이름 사용
function Get-OutputPrefix { if ($script:UiLang -eq 'en') { return 'PCCheck' } else { return 'PC진단' } }
function Get-HistoryPath { return (Join-Path $script:WorkDir 'history.json') }
function Get-HistoryPaths {
    # 기본 위치 + USB 의 블랙박스 폴더(있을 때만). 노하드는 재부팅하면 기본 위치가 지워지므로 USB 사본으로 이어 감
    $l = @(Get-HistoryPath)
    $dirs = @()
    if ($null -ne $script:ExtraHistoryDirs) { $dirs = @($script:ExtraHistoryDirs) }
    elseif ($script:IsWin) { $dirs = @(Get-UsbDriveRoots | ForEach-Object { $_.TrimEnd('\') + '\PCCheck_blackbox' }) }   # Join-Path 는 빠진 USB 드라이브면 오류
    foreach ($d in $dirs) { if ($d -and (Test-Path -LiteralPath $d)) { $l += (Join-Path $d 'history.json') } }
    return $l
}
function Read-History {
    # 여러 위치의 기록을 합쳐 시간순으로 (같은 검사는 한 번만)
    $all = @{}
    foreach ($p in (Get-HistoryPaths)) {
        if (-not (Test-Path -LiteralPath $p)) { continue }
        # 5.1 의 ConvertFrom-Json 은 JSON 배열을 통째로 하나의 개체로 내보내므로 직접 풀어서 사용
        try { $j = ConvertFrom-PCJson (Get-Content -LiteralPath $p -Raw -Encoding UTF8); foreach ($x in $j) { if ($x) { $all["$(Get-Prop $x 'Computer')|$(Get-Prop $x 'Created')"] = $x } } } catch { }
    }
    foreach ($k in ($all.Keys | Sort-Object { [string]($_ -split '\|', 2)[1] })) { $all[$k] }
}
function Get-ShortHash([string]$Text) {
    # FIPS 정책이 켜진 PC(회사·관공서)에서는 5.1 의 SHA256.Create() 가 예외를 내므로 FIPS 호환 구현 사용, 그래도 안 되면 간단한 해시
    $bytes = [Text.Encoding]::UTF8.GetBytes($Text)
    try { $alg = New-Object Security.Cryptography.SHA256CryptoServiceProvider; $h = $alg.ComputeHash($bytes); $alg.Dispose() }
    catch { return (Get-FallbackHash $Text) }
    return (($h[0..5] | ForEach-Object { $_.ToString('x2') }) -join '')
}
function Get-FallbackHash([string]$Text) {
    # 암호 구현을 쓸 수 없을 때: FNV-1a 32비트 두 번 (씨앗 다르게) → 12자리
    $out = ''
    foreach ($seed in [uint64]2166136261, [uint64]84696351) {
        [uint64]$h = $seed
        foreach ($b in [Text.Encoding]::UTF8.GetBytes($Text)) { $h = (($h -bxor [uint64]$b) * [uint64]16777619) -band [uint64]4294967295 }
        $out += $h.ToString('x8')
    }
    return $out.Substring(0, 12)
}
function Get-MachineIdHash([string]$Uuid) {
    # 메인보드 고유 ID(SMBIOS UUID)의 한 방향 요약 — 원래 값은 저장하지 않음. 값이 없거나 모든 보드가 같은 기본값이면 빈 값
    $u = $Uuid.Trim().ToUpperInvariant()
    if (-not $u -or $u -match '^[0F-]+$' -or $u -eq '03000200-0400-0500-0006-000700080009') { return '' }
    return (Get-ShortHash "uuid|$u")
}
function Get-HwFingerprint($Data) {
    # 같은 이름의 다른 PC 구분용 짧은 지문. 메인보드 ID 가 있으면 그것만 (그래픽카드·RAM 을 바꿔도 같은 PC 로 인식), 없으면 보드·CPU
    $s = Get-Prop $Data 'System'
    $mid = [string](Get-Prop $s 'MachineId'); if ($mid) { return $mid }
    $txt = "$(Get-Prop $s 'Board')|$(Get-Prop $s 'CPU')"
    if ($txt -eq '|') { return '' }
    return (Get-ShortHash $txt)
}
function Add-Comparison($Data, $Dx, $History) {
    $me = [string](Get-Prop (Get-Prop $Data 'Meta') 'Computer')
    # 같은 이름이라도 다른 PC(같은 이미지로 부팅한 노하드 PC 등)의 기록과 섞이지 않도록 하드웨어 지문도 비교 (예전 기록엔 지문이 없으면 이름만)
    $fp = Get-HwFingerprint $Data
    # 이번 검사보다 나중 시각의 기록은 제외 (CMOS 배터리 방전 등으로 시계가 과거로 돌아가면 '미래' 기록을 지난 검사로 오인)
    $nowT = ConvertTo-Date (Get-Prop (Get-Prop $Data 'Meta') 'Created'); if (-not $nowT) { $nowT = Get-Date }
    $mine = @($History | Where-Object { $_ -and [string](Get-Prop $_ 'Computer') -eq $me -and (-not $fp -or -not (Get-Prop $_ 'Fp') -or [string](Get-Prop $_ 'Fp') -eq $fp) } |
        Where-Object { $t = ConvertTo-Date (Get-Prop $_ 'Created'); $t -and $t -le $nowT.AddMinutes(10) })
    $prev = $mine | Select-Object -Last 1
    if (-not $prev) { return }
    # 최근 검사 점수 변화 (최대 5회) — 수리 전후 비교용
    $Dx.Trend = @($mine | Select-Object -Last 5 | ForEach-Object { [ordered]@{ Created = (Format-T (ConvertTo-Date (Get-Prop $_ 'Created'))); Health = [int](Get-Num (Get-Prop $_ 'Health')) } })   # PS7 은 JSON 날짜를 DateTime 으로 읽으므로 형식 통일
    $pt = ConvertTo-Date (Get-Prop $prev 'Created'); if (-not $pt) { return }
    $new = Get-NewSince $Data $pt
    $total = 0; foreach ($k in $new.Keys) { $total += $new[$k] }
    # 지난 검사 뒤에 Windows 기록이 지워졌거나 덮어써졌으면 그 사이 문제는 알 수 없음 → Gap(남은 기록의 시작) 표시
    $gap = ''; $cov = Get-LogCoverage $Data
    if ($cov -and $cov.Start -and $cov.Span -lt $cov.Requested) { $cs = ConvertTo-Date $cov.Start; if ($cs -and $cs -gt $pt) { $gap = Format-T $cs } }
    $Dx.Previous = [ordered]@{ Created = (Format-T $pt); Health = [int](Get-Num (Get-Prop $prev 'Health')); New = $new; NewTotal = $total; Gap = $gap }
}
function Add-History($Data, $Dx) {
    $h = @(Read-History) + @([ordered]@{ Created = (Get-Prop (Get-Prop $Data 'Meta') 'Created'); Computer = (Get-Prop (Get-Prop $Data 'Meta') 'Computer'); Fp = (Get-HwFingerprint $Data); Health = $Dx.Health; Counts = $Dx.Counts; Disks = @(Get-DiskHistoryRows $Data) })
    if ($h.Count -gt 50) { $h = $h[($h.Count - 50)..($h.Count - 1)] }
    $json = ConvertTo-Json -InputObject @($h) -Depth 5
    foreach ($p in (Get-HistoryPaths)) {
        try {
            New-Item -ItemType Directory -Force -Path (Split-Path $p) | Out-Null
            [IO.File]::WriteAllText($p, $json, (New-Object System.Text.UTF8Encoding($true)))
        } catch { Write-PCLog "history save failed ($p): $($_.Exception.Message)" }
    }
}

function Invoke-SafeDiagnosis($Data, [string]$Dir) {
    # 분석 중 예상 못한 오류가 나도 수집한 원자료는 남겨 둠 (-FromJson 으로 다시 분석 가능)
    try { return (Get-Diagnosis -Data $Data) }
    catch {
        $msg = $_.Exception.Message; Write-PCLog "diagnosis failed: $msg"
        $p = ''
        try {
            if (-not (Test-Path -LiteralPath $Dir)) { New-Item -ItemType Directory -Force -Path $Dir | Out-Null }
            $p = Join-Path $Dir ("{0}_{1}.json" -f (Get-OutputPrefix), (Get-FileStamp (Get-Date)))
            [IO.File]::WriteAllText($p, (ConvertTo-Json -InputObject $Data -Depth 6), (New-Object System.Text.UTF8Encoding($true)))
        } catch { $p = '' }
        throw "보고서를 만들지 못했습니다 (원자료는 저장됨: $p): $msg"
    }
}
function Save-Results {
    param($Data, $Dx, [string]$Dir, [switch]$Track)
    if (-not (Test-Path -LiteralPath $Dir)) { New-Item -ItemType Directory -Force -Path $Dir | Out-Null }
    # 이력 비교는 부가 기능 — 실패해도 보고서는 저장
    if ($Track) { try { Add-Comparison $Data $Dx (Read-History) } catch { Write-PCLog "comparison failed: $($_.Exception.Message)" } }
    $stamp = (ConvertTo-Date (Get-Prop (Get-Prop $Data 'Meta') 'Created')); if (-not $stamp) { $stamp = Get-Date }
    # 여러 PC 보고서를 한 폴더(USB)에 모아도 구분되도록 PC 이름 포함 (파일 이름에 못 쓰는 문자 제거, -HideName 이면 코드)
    $pcn = ([string](Get-Prop (Get-Prop $Data 'Meta') 'Computer')) -replace '[\\/:*?"<>|\s]', ''
    if ($pcn.Length -gt 32) { $pcn = $pcn.Substring(0, 32) }
    $base = Join-Path $Dir ($(if ($pcn) { "{0}_{1}_{2}" -f (Get-OutputPrefix), $pcn, (Get-FileStamp $stamp) } else { "{0}_{1}" -f (Get-OutputPrefix), (Get-FileStamp $stamp) }))
    $utf8 = New-Object System.Text.UTF8Encoding($true)
    # 원자료(JSON)를 먼저 저장 — 보고서 생성이 어떤 PC 에서 실패해도 -FromJson 으로 다시 만들 수 있게
    [IO.File]::WriteAllText("$base.json", (ConvertTo-Json -InputObject $Data -Depth 6), $utf8)
    try { $html = New-HtmlReport -Data $Data -Dx $Dx }
    catch { Write-PCLog "report failed: $($_.Exception.Message)"; throw "보고서를 만들지 못했습니다 (원자료는 저장됨: $base.json): $($_.Exception.Message)" }
    [IO.File]::WriteAllText("$base.html", $html, $utf8)
    # 메신저로 바로 보낼 수 있는 짧은 요약 (원인 Top 3 · 지금 할 일)
    [IO.File]::WriteAllText("$base.txt", (Get-SummaryText $Data $Dx), $utf8)
    if ($Track) { try { Add-History $Data $Dx } catch { Write-PCLog "history failed: $($_.Exception.Message)" } }
    # 무인(-Mode Silent) 자동화용: 파일 경로 + 점수·등급·1순위 원인 (여러 PC 를 스크립트로 분류할 때)
    $top = @($Dx.Causes) | Select-Object -First 1
    return [pscustomobject]@{ Html = "$base.html"; Json = "$base.json"; Txt = "$base.txt"; Health = $Dx.Health; Grade = $Dx.Grade
        TopCause = $(if ($top) { [string]$top.Key } else { '' }); TopCauseName = $(if ($top) { [string]$top.Name } else { '' }) }
}

# =====================================================================
#  블랙박스 (실시간 기록) — 노하드처럼 재부팅하면 기록이 사라지는 PC 용
#   부하 테스트 중 상태를 USB 등에 '바로바로' 기록하고,
#   PC 가 꺼진 뒤 그 파일로 직전 상황(어느 단계·어떤 상태였는지)을 분석합니다.
# =====================================================================
$script:BlackboxColsV1 = 'Time,CpuPct,MemPct,GpuTempC,GpuUtilPct,GpuPowerW,GpuClockMHz,GpuMemMB,CpuStress,GpuStress,Event'
$script:BlackboxCols = 'Time,Stage,CpuPct,CpuPerfPct,MemPct,BoardTempC,GpuTempC,GpuUtilPct,GpuPowerW,GpuClockMHz,GpuMemMB,GpuThrottle,CpuStress,GpuStress,RamTest,RamErrors,GpuTestErr,RamRegionMB,RamThreads,Event'   # 칸 이름으로 읽으므로 예전 기록도 그대로 읽힘

# 단계별 자동 정밀 테스트 (꺼진 단계로 원인을 좁힘). 시간은 각 도구 제작사 권장에 맞춤 (정밀검사-권장방법-점검.md):
#  CPU 10분 = Prime95 '짧은 점검 10~15분', RAM 은 MemTest86 기본 4회 반복까지(최대 20분 더), GPU 7분 = memtest_vulkan '최소 6분'
$script:StagePlan = @(
    @{ Key = 'idle';  Name = '대기 (기준값)';        Sec = 120; Cpu = $false; Gpu = $false; Ram = $false; Pulse = $false }
    @{ Key = 'cpu';   Name = 'CPU 단독 부하';        Sec = 600; Cpu = $true;  Gpu = $false; Ram = $false; Pulse = $false }
    @{ Key = 'ram';   Name = 'RAM 검사';             Sec = 360; Cpu = $false; Gpu = $false; Ram = $true;  Pulse = $false; MinPasses = 4; MaxExtraSec = 1200 }
    @{ Key = 'gpu';   Name = 'GPU·VRAM 단독 부하';    Sec = 420; Cpu = $false; Gpu = $true;  Ram = $false; Pulse = $false }
    @{ Key = 'full';  Name = '전체 부하 (CPU+GPU)';   Sec = 480; Cpu = $true;  Gpu = $true;  Ram = $false; Pulse = $false }
    @{ Key = 'pulse'; Name = '전력 출렁임 (10초 간격)'; Sec = 240; Cpu = $true;  Gpu = $true;  Ram = $false; Pulse = $true }
)
function Get-EtaText([double]$RemainSec, [datetime]$Now = (Get-Date)) {
    # 자동 테스트가 끝나는 예상 시각 (다른 일을 하다 돌아올 때 보기 쉽게)
    if ($RemainSec -lt 0) { $RemainSec = 0 }
    return "약 $($Now.AddSeconds($RemainSec).ToString('HH:mm', [Globalization.CultureInfo]::InvariantCulture)) 종료"
}
function Get-QuickPlan {
    # 빠른 자동 테스트 (약 10분): 같은 6단계를 짧게 — 매장 1차 점검용. 원인 판정 방식은 같음
    $sec = @{ idle = 60; cpu = 120; ram = 120; gpu = 120; full = 120; pulse = 60 }
    return @($script:StagePlan | ForEach-Object { $c = $_.Clone(); $c.Sec = $sec[$_.Key]; if ($c.Key -eq 'ram') { $c.MinPasses = 1; $c.MaxExtraSec = 300 }; $c })
}
function Get-LongPlan {
    # 장시간 테스트 (약 2시간): OCCT 안정성 인증 최소 기준(브론즈 1시간)만큼 전체 부하, Prime95 짧은 점검 최대치(15분), memtest_vulkan 15분
    $sec = @{ idle = 120; cpu = 900; ram = 600; gpu = 900; full = 3600; pulse = 600 }
    return @($script:StagePlan | ForEach-Object { $c = $_.Clone(); $c.Sec = $sec[$_.Key]; if ($c.Key -eq 'ram') { $c.MaxExtraSec = 1800 }; $c })
}
function Get-TestPlan([int]$Index) {
    # 정밀 검사 창의 '시간' 선택: 0=표준, 1=빠른(1차 점검, 권장 시간 미달), 2=장시간
    switch ($Index) { 1 { return @(Get-QuickPlan) } 2 { return @(Get-LongPlan) } default { return @($script:StagePlan | ForEach-Object { $_.Clone() }) } }
}
function Get-PlanMinutes($Plan) { $t = 0; foreach ($p in $Plan) { $t += $p.Sec }; return [int][math]::Round($t / 60) }
function Get-StageHold($Plan, [double]$Elapsed, [double]$Hold, [long]$Passes) {
    # MemTest86 처럼 RAM 검사를 정해진 횟수만큼 반복: RAM 단계가 끝나는 순간 반복이 모자라면 (최대 MaxExtraSec 까지) 그 단계에 머묾
    $t = 0.0
    foreach ($st in $Plan) {
        $t += $st.Sec
        if ($st.Key -ne 'ram' -or -not $st.MinPasses) { continue }
        $eff = $Elapsed - $Hold
        if ($eff -ge $t -and $eff -lt $t + 5 -and $Passes -lt [long]$st.MinPasses) {
            $nh = $Elapsed - $t + 0.5
            if ($nh -le [double]$st.MaxExtraSec) { return $nh }
        }
    }
    return $Hold
}
function Get-RecommendationCheck($A) {
    # 이번 정밀 검사가 각 도구 제작사가 권장하는 방법(시간·반복 횟수)을 채웠는지 (보고서·확인서·완료 안내에 표시)
    $sec = @{}; foreach ($s in @(Get-Arr (Get-Prop $A 'Stages'))) { $sec[[string](Get-Prop $s 'Key')] = [double](Get-Num (Get-Prop $s 'Rows')) }
    $m = { param($v) "$([int][math]::Floor($v / 60)) 분" }
    $out = @()
    if ($sec.ContainsKey('cpu')) { $out += [ordered]@{ Test = 'CPU 부하 (연산 검증)'; Ref = 'Prime95'; Need = '짧은 점검 10~15분 (완전한 안정성 확인은 6~24시간)'; Got = (& $m $sec['cpu']); Ok = ($sec['cpu'] -ge 590) } }
    if ($sec.ContainsKey('ram')) {
        # 시험 영역이 1GB 미만이면 큰 CPU 캐시(최대 128MB) 몫이 커서 RAM 셀을 충분히 시험하지 못함 — 예전 기록(영역 정보 없음)은 반복 횟수만
        $p = [int](Get-Num (Get-Prop $A 'RamPasses')); $rg = Get-Num (Get-Prop $A 'RamRegionMB'); $th = Get-Num (Get-Prop $A 'RamThreads')
        $small = ($null -ne $rg -and $rg -gt 0 -and $rg -lt 1024)
        $got = "$p 회 반복$(if ($null -ne $rg -and $rg -gt 0) { " · $([math]::Round($rg / 1024.0, 1)) GB$(if ($null -ne $th -and $th -gt 0) { " · $([int]$th) 스레드" })" })$(if ($small) { ' · 여유 메모리 부족 — 다른 프로그램을 닫고 다시' })"
        $out += [ordered]@{ Test = 'RAM 검사 (Windows 안)'; Ref = 'MemTest86'; Need = '전체 4회 반복 (Windows 안 검사는 쓰는 중인 메모리를 빼고 시험 — 확실히 하려면 MemTest86 USB 부팅)'; Got = $got; Ok = ($p -ge 4 -and -not $small) }
    }
    $ev = Get-Prop $A 'Events'; $has = { param($k) $null -ne (Get-Prop $ev $k) }   # JSON 으로 다시 읽어도 되게 Get-Prop
    $gf = & $has 'GPUFAIL'; $gstop = & $has 'GPUSTOP'; $gdev = & $has 'VRAMDEV'
    if ($sec.ContainsKey('gpu')) {
        # memtest_vulkan 제작사 기준은 '표준 5분 테스트' 판정(PASSed / ERRORS FOUND)까지 — 새 형식 기록(GPUSTART)은 판정을 봤을 때만 충족
        # (시간만 채우고 도구가 중간에 끝났거나 판정 전에 단계가 끝났거나 그래픽카드가 아닌 장치를 검사했으면 미달)
        # 예전 기록은 판정(VRAMPASS)을 믿을 수 없어 시간(6분)과 시작 실패만 봄
        $gs = & $has 'GPUSTART'; $vpass = ($gs -and (& $has 'VRAMPASS')); $verr = ($gs -and (& $has 'VRAMERR'))
        $got = "$(& $m $sec['gpu'])$(if ($vpass) { ' · PASSed' })$(if ($verr) { ' · ERRORS FOUND' })$(if ($gf) { ' · 시작 실패' })$(if ($gstop) { ' · 도구 중간 종료' })$(if ($gdev) { ' · 그래픽카드가 아닌 장치를 검사' })"
        if ($gs -and -not ($vpass -or $verr -or $gf -or $gstop)) { $got += ' · 표준 5분 테스트 미완료' }
        $ok = $(if ($gs) { ($vpass -or $verr) -and -not $gdev } else { $sec['gpu'] -ge 360 -and -not $gf })
        $out += [ordered]@{ Test = 'VRAM 검사'; Ref = 'memtest_vulkan'; Need = '6분 이상 (표준 5분 테스트 PASSed)'; Got = $got; Ok = $ok }
    }
    if ($sec.ContainsKey('full')) {
        # GPU 부하 도구가 시작되지 못했거나 그래픽카드가 아닌 장치를 돌렸으면 전체·출렁임 단계는 CPU 만 돈 것, 도구가 중간에 끝났으면 일부만 — CPU+GPU 1시간 '충족' 아님
        $fl = $sec['full'] + [double]$sec['pulse']; $gff = ($gf -or $gdev)
        $out += [ordered]@{ Test = '전체 부하 (CPU+GPU·전력)'; Ref = 'OCCT'; Need = '안정성 인증 최소 1시간'; Got = "$(& $m $fl)$(if ($gff) { ' · GPU 미시험' } elseif ($gstop) { ' · GPU 도구 중간 종료' })"; Ok = ($fl -ge 3540 -and -not $gff -and -not $gstop) }
    }
    if ($sec.ContainsKey('external')) { $out += [ordered]@{ Test = '외부 도구 테스트 (기록만)'; Ref = 'OCCT'; Need = '안정성 인증 최소 1시간 (무료판은 테스트당 최대 1시간)'; Got = (& $m $sec['external']); Ok = ($sec['external'] -ge 3540) } }
    return @($out | ForEach-Object { $_.Result = $(if ($_.Ok) { '충족' } else { '권장 미달' }); $_ })
}
function Get-RecommendationCheckHtml($A) {
    $c = @(Get-RecommendationCheck $A); if (-not $c.Count) { return '' }
    return "<h4>$(HtmlEnc '제조사 권장 방법 대비')</h4>" + (ConvertTo-HtmlTable $c @('Test', 'Ref', 'Need', 'Got', 'Result') @('검사 항목', '기준 도구', '권장 방법', '이번 테스트', '판정'))
}
function Get-RecommendationCheckText($A) {
    # 완료 안내용 한 줄: 권장 미달 항목만
    $c = @(Get-RecommendationCheck $A); if (-not $c.Count) { return '' }
    $bad = @($c | Where-Object { -not $_.Ok })
    if (-not $bad.Count) { return "제조사 권장 방법 충족 ($($c.Count)/$($c.Count))" }
    return "제조사 권장 미달: " + (($bad | ForEach-Object { "$($_.Test) $($_.Got) (권장 $($_.Ref): $($_.Need))" }) -join ' / ')
}
function Get-VramPlan {
    # VRAM 단독 검사 (정밀 검사 → 그래픽카드 VRAM 검사): memtest_vulkan 만 정해진 시간 동안, 상태는 블랙박스처럼 기록
    $g = ($script:StagePlan | Where-Object { $_.Key -eq 'gpu' } | Select-Object -First 1).Clone()
    return @($g)
}
function Get-StageAt($Plan, [double]$Elapsed) {
    # 경과 시간(초)에 해당하는 단계와 그 순간 켜야 할 부하
    $t = 0.0; $i = 0
    foreach ($st in $Plan) {
        if ($Elapsed -lt $t + $st.Sec) {
            $cpuOn = $st.Cpu
            if ($st.Pulse) { $cpuOn = ([math]::Floor(($Elapsed - $t) / 10) % 2) -eq 0 }
            $total = 0; foreach ($q in $Plan) { $total += $q.Sec }
            return [pscustomobject]@{ Index = $i; Count = $Plan.Count; Key = $st.Key; Name = $st.Name; Remaining = [int]($t + $st.Sec - $Elapsed); Cpu = $cpuOn; Gpu = $st.Gpu; Ram = $st.Ram; Done = $false; TotalSec = $total }
        }
        $t += $st.Sec; $i++
    }
    return [pscustomobject]@{ Index = $Plan.Count; Count = $Plan.Count; Key = 'done'; Name = '완료'; Remaining = 0; Cpu = $false; Gpu = $false; Ram = $false; Done = $true; TotalSec = $t }
}

# 별도 실행 공간(백그라운드 수집·블랙박스)에 넘겨야 하는 설정값 — 새 전역 설정을 만들면 여기에 추가
$script:SharedVars = @('AppName', 'AppVersion', 'LogFile', 'IsWin', 'WorkDir', 'GpuPerfSource', 'RamTestSource', 'NvmeSource', 'BlackboxCols', 'BlackboxColsV1', 'StagePlan', 'MemtestPinned', 'UiLang', 'EnPairs', 'NvLogFieldSets')   # 별도 실행 공간에서 쓰는 설정 (GPU 상시 기록 이어서 하기 포함)
function New-PCRunspace {
    # 이 스크립트의 함수·설정을 그대로 가진 별도 실행 공간
    $iss = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    foreach ($fn in @(Get-ChildItem function:)) {
        if ($fn.ScriptBlock) { $iss.Commands.Add((New-Object System.Management.Automation.Runspaces.SessionStateFunctionEntry($fn.Name, $fn.Definition))) }
    }
    foreach ($v in $script:SharedVars) {
        $iss.Variables.Add((New-Object System.Management.Automation.Runspaces.SessionStateVariableEntry($v, (Get-Variable -Name $v -Scope Script -ValueOnly -ErrorAction SilentlyContinue), '')))
    }
    $rs = [runspacefactory]::CreateRunspace($iss); $rs.Open()
    return $rs
}

function Write-DurableLine([string]$Path, [string]$Line) {
    # 전원이 갑자기 끊겨도 남도록 한 줄씩 디스크에 직접 기록 (WriteThrough + Flush)
    $bytes = [Text.Encoding]::UTF8.GetBytes($Line + "`r`n")
    $fs = New-Object IO.FileStream($Path, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite, 4096, [IO.FileOptions]::WriteThrough)
    try { $fs.Write($bytes, 0, $bytes.Length); $fs.Flush($true) } finally { $fs.Dispose() }
}

# ---- Windows 안에서 하는 RAM 검사 (재부팅 불필요 — 노하드에서도 결과가 USB 에 남음)
$script:RamTestSource = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Threading;
public static class PCCheckRamTest {
    // MemTest86 의 moving inversions 처럼 영역 전체에 쓴 뒤 오름·내림차순으로 확인 — 64MB 를 쓰고 바로 읽으면 CPU 캐시(최대 128MB)에서 읽혀 RAM 이 시험되지 않음
    // TestMem5·Karhu 처럼 모든 코어가 각자 구역을 맡아 메모리 컨트롤러까지 부하 (XMP/EXPO 불안정이 드러남)
    public static volatile bool StopFlag;
    public static volatile bool Running;
    public static long Errors, TestedMB, Passes, Progress, FailMask;
    public static int Threads, RegionMB;
    public static double FirstErrorSec = -1;
    public static string LastError = "";
    public static long InjectIndex = -1, InjectMask;   // 시험용: 이 위치(영역 전체 순번)의 값을 B 단계 확인 직전에 한 번 바꿈
    public const int BlockLongs = 64 * 1024 * 1024 / 8;   // 64MB 블록
    public const int BaseCount = 4;      // 주소·교차·walking 1·난수 — 각각 반전과 함께 8가지
    public const int PatternCount = 8;
    static readonly object lk = new object();
    static readonly List<string> samples = new List<string>();
    static Thread main;
    static int generation;
    static Stopwatch clock = new Stopwatch();
    public static string[] Samples { get { lock (lk) { return samples.ToArray(); } } }
    public static ulong SplitMix64(ulong z) {
        unchecked {
            z += 0x9E3779B97F4A7C15UL;
            z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9UL;
            z = (z ^ (z >> 27)) * 0x94D049BB133111EBUL;
            return z ^ (z >> 31);
        }
    }
    public static long Base(int p, long gi, ulong seed) {
        switch (p) {
            case 0: return gi;                                    // 주소
            case 1: return (gi & 1) == 0 ? 0x5555555555555555L : unchecked((long)0xAAAAAAAAAAAAAAAAUL);  // 교차 비트
            case 2: return 1L << (int)(gi & 63);                  // walking 1 — 한 비트만 1 (반전하면 walking 0)
            default: return unchecked((long)SplitMix64(seed ^ (ulong)gi));   // 난수 — 위치만으로 다시 계산 (상태 없음)
        }
    }
    // 짝수 = 기본 패턴, 홀수 = 그 반전: 주소·반전 주소·교차·반전 교차·walking 1·walking 0·난수·반전 난수
    public static long PatternValue(int p, long addr) { long v = Base(p / 2, addr, 0x9E3779B97F4A7C15UL); return (p % 2) == 1 ? ~v : v; }
    public static int PlanThreads(int blocks, int requested, int cpus) {
        int n = requested > 0 ? requested : cpus;
        n = Math.Max(1, Math.Min(16, n));
        return Math.Max(1, Math.Min(n, blocks / 4));   // 스레드마다 256MB(블록 4개) 이상
    }
    public static void Start(int megabytes) { Start(megabytes, 0); }
    public static void Start(int megabytes, int threads) {
        if (Running) return;
        StopFlag = false; Errors = 0; TestedMB = 0; Passes = 0; Progress = 0; FailMask = 0; FirstErrorSec = -1; LastError = ""; Threads = 0; RegionMB = 0;
        lock (lk) { samples.Clear(); }
        clock = Stopwatch.StartNew();
        int mb = megabytes, th = threads, gen = Interlocked.Increment(ref generation);
        main = new Thread(() => Run(mb, th, gen)); main.IsBackground = true; main.Priority = ThreadPriority.BelowNormal;
        Running = true; main.Start();
    }
    public static void Stop() {
        StopFlag = true;
        Thread m = main; if (m != null) m.Join(15000);   // 스레드마다 블록(64MB) 하나 단위로 멈춤 — 함께 15초 안에
        main = null; Running = false;
        // 다음 단계(GPU·전체 부하)가 메모리 부족 상태로 돌지 않도록 즉시 반환
        GC.Collect(); GC.WaitForPendingFinalizers(); GC.Collect();
    }
    static bool Go(int gen) { return !StopFlag && gen == Volatile.Read(ref generation); }
    static bool Current(int gen) { return gen == Volatile.Read(ref generation); }
    // 새 기록을 시작할 때 지난 검사의 오류·반복 수가 넘어오지 않게 (검사가 돌고 있으면 그대로)
    public static void ResetCounters() {
        if (Running) return;
        Errors = 0; TestedMB = 0; Passes = 0; Progress = 0; FailMask = 0; FirstErrorSec = -1; LastError = ""; Threads = 0; RegionMB = 0;
        lock (lk) { samples.Clear(); }
    }
    static void Run(int megabytes, int threads, int gen) {
        var bl = new List<long[]>();
        Thread[] ws = null;
        try {
            int count = Math.Max(1, megabytes / 64);
            for (int b = 0; b < count && Go(gen); b++) {
                try { bl.Add(new long[BlockLongs]); } catch (OutOfMemoryException) { break; }
            }
            // 한 블록도 못 잡으면 아무것도 시험하지 않은 채 '오류 0' 으로 도는 것을 막음 (화면에서 RAMFAIL 로 기록)
            if (!Current(gen)) return;   // 메모리를 잡는 사이 새 검사가 시작됨 → 새 검사의 상태를 건드리지 않음
            if (bl.Count == 0) { LastError = "memory allocation failed"; return; }
            long[][] r = bl.ToArray(); RegionMB = r.Length * 64;
            int n = PlanThreads(r.Length, threads, Environment.ProcessorCount);
            long[] tp = new long[n]; Threads = n;
            ws = new Thread[n];
            for (int k = 0; k < n; k++) {
                int id = k, lo = (int)((long)r.Length * k / n), hi = (int)((long)r.Length * (k + 1) / n);
                ws[k] = new Thread(() => Work(id, lo, hi, gen, r, tp)); ws[k].IsBackground = true; ws[k].Priority = ThreadPriority.BelowNormal;
            }
            foreach (Thread t in ws) t.Start();
            foreach (Thread t in ws) t.Join();
        } catch (Exception e) {
            if (Current(gen)) { LastError = e.Message; StopFlag = true; }
            if (ws != null) foreach (Thread t in ws) { try { if (t != null && t.IsAlive) t.Join(5000); } catch (Exception) { } }
        }
        finally { bl.Clear(); if (Current(gen)) Running = false; }   // 옛 실행이 끝날 때 새 검사의 Running 을 끄지 않음
    }
    static void Work(int id, int lo, int hi, int gen, long[][] r, long[] tp) {
        long pass = 0;
        try {
            while (Go(gen)) {
                ulong seed = SplitMix64(0xD1B54A32D192ED03UL ^ (ulong)(pass + 1));   // 반복마다 다른 난수
                for (int p = 0; p < BaseCount && Go(gen); p++) {
                    // A) 구역 전체에 P (오름차순)
                    for (int b = lo; b < hi && Go(gen); b++) {
                        long[] a = r[b]; long g = (long)b * BlockLongs;
                        for (int i = 0; i < a.Length; i++) a[i] = Base(p, g + i, seed);
                        Interlocked.Add(ref Progress, 64);
                    }
                    // B) 오름차순: P 확인 → ~P
                    for (int b = lo; b < hi && Go(gen); b++) {
                        long[] a = r[b]; long g = (long)b * BlockLongs;
                        Inject(a, g);
                        long errs = 0, mask = 0, fw = 0, fg = 0; int first = -1;
                        for (int i = 0; i < a.Length; i++) {
                            long want = Base(p, g + i, seed), got = a[i];
                            if (got != want) { errs++; mask |= want ^ got; if (first < 0) { first = i; fw = want; fg = got; } }
                            a[i] = ~want;
                        }
                        Done(gen, id, b, g + first, p, 'B', errs, mask, fw, fg);
                    }
                    // C) 내림차순: ~P 확인 → P (주소 순서를 거꾸로 — 이웃 셀 간섭)
                    for (int b = hi - 1; b >= lo && Go(gen); b--) {
                        long[] a = r[b]; long g = (long)b * BlockLongs;
                        long errs = 0, mask = 0, fw = 0, fg = 0; int first = -1;
                        for (int i = a.Length - 1; i >= 0; i--) {
                            long want = ~Base(p, g + i, seed), got = a[i];
                            if (got != want) { errs++; mask |= want ^ got; if (first < 0) { first = i; fw = want; fg = got; } }
                            a[i] = ~want;
                        }
                        Done(gen, id, b, g + first, p, 'C', errs, mask, fw, fg);
                    }
                    // D) 오름차순: P 확인
                    for (int b = lo; b < hi && Go(gen); b++) {
                        long[] a = r[b]; long g = (long)b * BlockLongs;
                        long errs = 0, mask = 0, fw = 0, fg = 0; int first = -1;
                        for (int i = 0; i < a.Length; i++) {
                            long want = Base(p, g + i, seed), got = a[i];
                            if (got != want) { errs++; mask |= want ^ got; if (first < 0) { first = i; fw = want; fg = got; } }
                        }
                        Done(gen, id, b, g + first, p, 'D', errs, mask, fw, fg);
                    }
                }
                if (!Go(gen)) break;   // 중간에 멈춘 반복은 세지 않음
                pass++;
                lock (lk) {
                    tp[id] = pass;
                    long m = long.MaxValue; foreach (long x in tp) { if (x < m) m = x; }
                    if (Current(gen)) Interlocked.Exchange(ref Passes, m);   // 영역 전체를 끝낸 횟수 = 가장 느린 스레드 기준
                }
            }
        } catch (Exception e) { if (Current(gen)) lock (lk) { LastError = e.Message; } }
    }
    static void Inject(long[] a, long g) {
        long ix = Interlocked.Read(ref InjectIndex);
        if (ix < g || ix >= g + a.Length) return;
        if (Interlocked.CompareExchange(ref InjectIndex, -1, ix) == ix) a[ix - g] ^= InjectMask;
    }
    static void Done(int gen, int t, int b, long gi, int p, char ph, long errs, long mask, long want, long got) {
        if (!Current(gen)) return;   // 옛 실행의 마지막 블록은 새 검사의 진행·오류에 더하지 않음
        Interlocked.Add(ref Progress, 64); Interlocked.Add(ref TestedMB, 64);
        if (errs == 0) return;
        Interlocked.Add(ref Errors, errs);
        lock (lk) {
            FailMask |= mask;
            if (FirstErrorSec < 0) FirstErrorSec = clock.Elapsed.TotalSeconds;
            // 사용자 모드에서는 물리 주소·슬롯을 알 수 없음 — 스레드·블록·순번·패턴·기대값·읽은 값만 남김
            string x = string.Format("t{0} blk{1} idx{2} pat{3}{4} want {5:X16} got {6:X16} ({7} errors)", t, b, gi, p, ph, want, got, errs);
            LastError = x;
            if (samples.Count < 16) samples.Add(x);
        }
    }
}
'@
function Initialize-RamTest { if (-not ('PCCheckRamTest' -as [type])) { Add-Type -TypeDefinition $script:RamTestSource -ErrorAction Stop } }
function Get-RamTestSizeMB {
    # 여유 메모리의 70% (최소 256MB, Windows 와 다른 작업용으로 1.5GB 는 남김)
    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        $freeMB = [int]($os.FreePhysicalMemory / 1024)
        return [int][math]::Max(256, [math]::Min($freeMB * 0.7, $freeMB - 1536))   # int-ok: 정수 결과가 의도됨
    } catch { return 512 }
}
function Start-RamTest([int]$MB = 0, [int]$Threads = 0) { Initialize-RamTest; if ($MB -le 0) { $MB = Get-RamTestSizeMB }; [PCCheckRamTest]::Start($MB, $Threads) }
function Stop-RamTest { if ('PCCheckRamTest' -as [type]) { [PCCheckRamTest]::Stop() } }
function Test-RamTestStalled($State, [double]$ElapsedSec) {
    # RAM 검사를 켠 지 20초가 지났는데 진행한 양이 0 이면 (메모리 확보 실패·중단) 시험되지 않은 것
    # 큰 영역은 처음 쓰기(A 단계)만 20초가 넘을 수 있으므로 확인한 양(TestedMB)이 아니라 진행량(Progress)으로 — 예전 상태 객체는 TestedMB
    $p = Get-Prop $State 'Progress'; if ($null -eq $p) { $p = Get-Prop $State 'TestedMB' }
    $n = Get-Num $p
    return ($ElapsedSec -ge 20 -and ($null -eq $n -or $n -le 0))
}
function Get-RamTestState {
    if (-not ('PCCheckRamTest' -as [type])) { return [pscustomobject]@{ Running = $false; Errors = 0; TestedMB = 0; Passes = 0; Progress = 0; Threads = 0; RegionMB = 0; FailMask = ''; FirstErrorSec = $null; LastError = ''; Samples = @() } }
    $t = [PCCheckRamTest]; $fe = $t::FirstErrorSec; $fm = $t::FailMask
    # FailMask = 기대값과 읽은 값이 달랐던 비트를 모두 OR (한 비트만이면 특정 셀, 여러 비트면 타이밍·전압 불안정 쪽)
    return [pscustomobject]@{ Running = $t::Running; Errors = $t::Errors; TestedMB = $t::TestedMB; Passes = $t::Passes; Progress = $t::Progress; Threads = $t::Threads; RegionMB = $t::RegionMB
        FailMask = $(if ($fm -ne 0) { '0x' + $fm.ToString('X16', [Globalization.CultureInfo]::InvariantCulture) } else { '' }); FirstErrorSec = $(if ($fe -ge 0) { [math]::Round($fe, 1) } else { $null }); LastError = [string]$t::LastError; Samples = @($t::Samples) }
}

function ConvertFrom-NvThrottle([string]$Hex) {
    # NVIDIA 클럭 제한 원인 비트 → 짧은 코드 (HWSLOW·PBRAKE 는 전원 공급 문제 신호)
    $v = 0L
    if (-not $Hex -or -not [long]::TryParse(($Hex -replace '^0x', ''), [Globalization.NumberStyles]::HexNumber, [Globalization.CultureInfo]::InvariantCulture, [ref]$v)) { return '' }
    $o = @()
    if ($v -band 0x4) { $o += 'PWRCAP' }
    if ($v -band 0x8) { $o += 'HWSLOW' }
    if ($v -band 0x20) { $o += 'SWTHERM' }
    if ($v -band 0x40) { $o += 'HWTHERM' }
    if ($v -band 0x80) { $o += 'PBRAKE' }
    return ($o -join '+')
}

function Get-ThermalReadings {
    # 보고서용 열 영역 온도 목록 (°C): 관리자 ACPI → 없으면 일반 권한 열 영역 카운터 (관리자 권한 없이 실행해도 온도 판정이 빠지지 않게)
    $ok = { param($v) $null -ne $v -and $v -gt 0 -and $v -lt 130 }
    try { $a = @(Get-CimInstance -Namespace root/wmi -ClassName MSAcpi_ThermalZoneTemperature -ErrorAction Stop | ForEach-Object { [math]::Round([double]$_.CurrentTemperature / 10 - 273.15, 1) } | Where-Object { & $ok $_ }); if ($a.Count) { return $a } } catch {}
    try { return @(Get-CimInstance Win32_PerfFormattedData_Counters_ThermalZoneInformation -ErrorAction Stop | ForEach-Object { [math]::Round([double]$_.Temperature - 273.15, 1) } | Where-Object { & $ok $_ }) } catch {}
    return @()
}
function Get-BoardTemp {
    # CPU·메인보드 부근 온도 (Windows 기본 센서만 — 드라이버 설치 없음). ACPI 열 영역(관리자) → 성능 카운터 열 영역(일반 권한)
    $pick = { param($vals) $m = $null; foreach ($v in @($vals)) { if ($null -ne $v -and $v -gt 0 -and $v -lt 130 -and ($null -eq $m -or $v -gt $m)) { $m = $v } }; $m }
    try {
        $t = & $pick @(Get-CimInstance -Namespace root/wmi -ClassName MSAcpi_ThermalZoneTemperature -ErrorAction Stop | ForEach-Object { [math]::Round([double]$_.CurrentTemperature / 10 - 273.15, 1) })
        if ($null -ne $t) { return @{ TempC = $t; Source = 'ACPI' } }
    } catch {}
    try {
        $t = & $pick @(Get-CimInstance Win32_PerfFormattedData_Counters_ThermalZoneInformation -ErrorAction Stop | ForEach-Object { [math]::Round([double]$_.Temperature - 273.15, 1) })
        if ($null -ne $t) { return @{ TempC = $t; Source = 'ThermalZone' } }
    } catch {}
    return @{ TempC = $null; Source = '' }
}
function Update-MonitorMax([hashtable]$Max, $Sample) {
    # 모니터 창의 최고값 (온도·전력)
    foreach ($k in 'BoardTempC', 'GpuTempC', 'GpuPowerW', 'CpuPct') {
        $v = $Sample[$k]; if ($null -eq $v -or "$v" -eq '') { continue }
        if ($null -eq $Max[$k] -or [double]$v -gt [double]$Max[$k]) { $Max[$k] = [double]$v }
        # HWiNFO 처럼 최저·평균도 (평균은 합계/개수)
        if ($null -eq $Max["Min$k"] -or [double]$v -lt [double]$Max["Min$k"]) { $Max["Min$k"] = [double]$v }
        $Max["Sum$k"] = [double]$Max["Sum$k"] + [double]$v; $Max["N$k"] = 1 + [int]$Max["N$k"]
    }
    # 보드에 따라 ACPI 열 영역이 고정값(예: 27.8 °C)만 내므로, CPU 를 많이 쓰는데도 전혀 변하지 않으면 표시
    $bt = $Sample['BoardTempC']
    if ($null -ne $bt -and "$bt" -ne '') {
        $Max['BoardN'] = 1 + [int]$Max['BoardN']
        if ($null -eq $Max['BoardMin'] -or [double]$bt -lt [double]$Max['BoardMin']) { $Max['BoardMin'] = [double]$bt }
        $Max['BoardStatic'] = ([int]$Max['BoardN'] -ge 10 -and [double]$Max['CpuPct'] -ge 80 -and ([double]$Max['BoardTempC'] - [double]$Max['BoardMin']) -lt 0.5)
    }
}
function Get-MonitorText($S, [hashtable]$Max) {
    # 실시간 온도 모니터 표시 문구 (숫자가 많아 번역 표 대신 언어별로 직접 만듦)
    $en = ($script:UiLang -eq 'en')
    $w = { param($ko, $e) if ($en) { $e } else { $ko } }
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $n = { param($v) if ($null -eq $v -or "$v" -eq '') { '-' } else { ([double]$v).ToString('0.#', $inv) } }
    $hot = & $w ' — 높음 (쿨링 점검)' ' — high (check cooling)'
    $mx = & $w '최고' 'max'
    # 'X °C (최고 · 평균 · 최저)' — 표본이 2개 이상일 때만 평균·최저
    $stat = { param($k, $unit) $t = "$mx $(& $n $Max[$k])"; if ([int]$Max["N$k"] -ge 2) { $t += " · $(& $w '평균' 'avg') $(& $n ([double]$Max["Sum$k"] / [int]$Max["N$k"])) · $(& $w '최저' 'min') $(& $n $Max["Min$k"])" }; "($t$unit)" }
    $l = @()
    $cpu = "$(& $w 'CPU 사용률' 'CPU usage') $(& $n $S.CpuPct)%"; if ($null -ne $S.CpuPerfPct) { $cpu += " · $(& $w '클럭' 'clock') $(& $n $S.CpuPerfPct)%" }
    if ($null -ne $S.CpuMHz) { $cpu += " ($(& $w '약' 'about') $(([double]$S.CpuMHz / 1000).ToString('0.00', $inv)) GHz)" }
    $l += $cpu
    if ($null -ne $S.BoardTempC) {
        $l += "$(& $w 'CPU·메인보드 온도' 'CPU/board temp') $(& $n $S.BoardTempC) °C $(& $stat 'BoardTempC' ' °C')$(if ([double]$S.BoardTempC -ge 90) { $hot })$(if ($Max.BoardStatic) { & $w ' — 값이 변하지 않아 실제 CPU 온도가 아닐 수 있음 (HWiNFO 로 확인)' ' — value never changes, may not be the real CPU temperature (check with HWiNFO)' })"
    } else { $l += (& $w 'CPU·메인보드 온도: 이 PC 는 Windows 기본 센서가 없습니다 (HWiNFO 로 확인)' 'CPU/board temp: no built-in Windows sensor on this PC (check with HWiNFO)') }
    if ($null -ne $S.GpuTempC -or $null -ne $S.GpuUtilPct) {
        $l += "$(& $w '그래픽카드 온도' 'GPU temp') $(& $n $S.GpuTempC) °C $(& $stat 'GpuTempC' ' °C')$(if ($null -ne $S.GpuTempC -and [double]$S.GpuTempC -ge 85) { $hot })"
        $g2 = @()
        if ($null -ne $S.GpuUtilPct) { $g2 += "$(& $w '사용률' 'load') $(& $n $S.GpuUtilPct)%" }
        if ($null -ne $S.GpuPowerW) { $g2 += "$(& $w '전력' 'power') $(& $n $S.GpuPowerW) W ($mx $(& $n $Max.GpuPowerW) W)" }
        if ($null -ne $S.GpuFanRPM) { $g2 += "$(& $w '팬' 'fan') $(& $n $S.GpuFanRPM) RPM" }
        if ($null -ne $S.GpuClockMHz) { $g2 += "$(& $w '클럭' 'clock') $(& $n $S.GpuClockMHz) MHz" }
        if ($null -ne $S.GpuMemMB) { $g2 += "$(& $w 'VRAM 사용' 'VRAM used') $(& $n $S.GpuMemMB) MB" }
        if ($g2.Count) { $l += ("$(& $w '그래픽카드' 'GPU'): " + ($g2 -join ' · ')) }
        if ($S.GpuThrottle) { $l += "$(& $w '그래픽카드 감속' 'GPU throttling'): $($S.GpuThrottle)" }
    } else { $l += (& $w '그래픽카드 온도: 읽을 수 없음 (가상 머신·구형 드라이버)' 'GPU temp: not available (virtual machine or old driver)') }
    if ($null -ne $S.MemPct) { $l += "$(& $w 'RAM 사용' 'RAM used') $(& $n $S.MemPct)%" }
    if ($null -ne $S.BatteryPct) { $l += "$(& $w '배터리' 'battery') $(& $n $S.BatteryPct)%$(if ($S.OnAC -eq $true) { ' · ' + (& $w '어댑터 연결' 'on AC adapter') } elseif ($S.OnAC -eq $false) { ' · ' + (& $w '배터리로 사용 중' 'running on battery') })" }   # 모르면 잔량만
    return ($l -join "`n")
}
function Start-LiveSampleJob($Runspace) {
    # 측정을 별도 실행 공간에서 (드라이버가 멈춰 nvidia-smi 가 응답하지 않아도 화면이 얼지 않게)
    $ps = [powershell]::Create(); $ps.Runspace = $Runspace; [void]$ps.AddScript('Get-LiveSample')
    return @{ PS = $ps; Handle = $ps.BeginInvoke() }
}
function Receive-LiveSampleJob($Job) {
    # 끝났으면 측정값, 아직이면 $null (다음 틱에 다시)
    if (-not $Job -or -not $Job.Handle.IsCompleted) { return $null }
    # 측정이 오류로 끝나도 빈 측정값을 돌려줌 ($null 이면 '진행 중'으로 보고 정리된 작업을 계속 기다려 화면이 다시는 갱신되지 않음)
    try { $r = @($Job.PS.EndInvoke($Job.Handle)); if ($r.Count -and $null -ne $r[0]) { return $r[0] } else { return [ordered]@{} } }
    catch { Write-PCLog "live sample: $($_.Exception.Message)"; return [ordered]@{} }
    finally { try { $Job.PS.Dispose() } catch {} }
}
$script:MonitorCsvCols = 'Time,CpuPct,CpuPerfPct,CpuMHz,MemPct,BoardTempC,GpuTempC,GpuUtilPct,GpuPowerW,GpuClockMHz,GpuMemMB,GpuFanRPM,GpuThrottle,BatteryPct,OnAC'
function ConvertTo-MonitorCsvLine($Sample) {
    # 온도 모니터 기록 한 줄 (HWiNFO 로깅처럼 — 엑셀로 열어 그래프를 그릴 수 있게, 소수점은 항상 '.')
    return (@($script:MonitorCsvCols.Split(',') | ForEach-Object { ConvertTo-CsvField $Sample[$_] }) -join ',')
}
# =====================================================================
#  GPU 상시 기록 (nvidia-smi 로깅) — PCCheck 를 닫아도 nvidia-smi 가 따로 돌며 2초마다 기록, 검사할 때 자동 분석
#   기록 파일: <USB 또는 바탕화면>\PCCheck_blackbox\PCCheck_nvlog_<PC>_<날짜>_<시각>.csv (nvidia-smi 의 CSV 그대로)
#   읽기 전용 조회만 함 (드라이버·설정 변경 없음). 중지하면 파일 끝에 '# STOP' 을 남겨 '정상 종료'와 '갑자기 끊김'을 구분
# =====================================================================
$script:NvLogFieldSets = @(
    'timestamp,index,name,temperature.gpu,utilization.gpu,power.draw,enforced.power.limit,clocks.gr,memory.used,memory.total,fan.speed,pstate,clocks_event_reasons.active,pcie.link.gen.current,pcie.link.width.current'
    'timestamp,index,name,temperature.gpu,utilization.gpu,power.draw,enforced.power.limit,clocks.gr,memory.used,memory.total,fan.speed,pstate,clocks_throttle_reasons.active,pcie.link.gen.current,pcie.link.width.current'
    'timestamp,index,name,temperature.gpu,utilization.gpu,power.draw,clocks.gr,memory.used,memory.total'
)
function Find-NvidiaSmi {
    foreach ($c in @("$env:SystemRoot\System32\nvidia-smi.exe", "$env:ProgramFiles\NVIDIA Corporation\NVSMI\nvidia-smi.exe")) { if ($c -and (Test-Path -LiteralPath $c)) { return $c } }
    return ''
}
function Invoke-NvSmiQuery([string]$Nv, [string]$Arguments, [int]$TimeoutMs = 5000) {
    # 시간 제한을 두고 실행 (드라이버가 멈추면 nvidia-smi 가 응답하지 않으므로 기다리다 끝냄 — 화면·검사가 같이 멈추지 않게)
    $psi = New-Object Diagnostics.ProcessStartInfo($Nv, $Arguments)
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $p = [Diagnostics.Process]::Start($psi)
    try {
        $o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit($TimeoutMs)) { try { $p.Kill() } catch {}; return [pscustomobject]@{ TimedOut = $true; ExitCode = -1; Out = '' } }
        $p.WaitForExit()
        return [pscustomobject]@{ TimedOut = $false; ExitCode = $p.ExitCode; Out = ($o.Result + $e.Result) }
    } finally { $p.Dispose() }
}
function Get-NvLogFieldSet([string]$Nv) {
    # 드라이버 버전에 따라 없는 항목이 있으면 nvidia-smi 가 통째로 실패하므로 한 번 시험해 보고 되는 목록을 고름
    foreach ($fs in $script:NvLogFieldSets) {
        $r = Invoke-NvSmiQuery $Nv "--query-gpu=$fs --format=csv,noheader"
        if ($r.TimedOut) { throw 'nvidia-smi 가 응답하지 않습니다 (그래픽 드라이버 멈춤). 재부팅한 뒤 다시 시도하세요.' }
        if ($r.ExitCode -eq 0 -and $r.Out -notmatch '(?i)not a valid field|invalid') { return $fs }
    }
    throw 'nvidia-smi 가 그래픽카드 정보를 읽지 못했습니다.'
}
function Get-NvLogStatePath { return (Join-Path $script:WorkDir 'nvlog-state.json') }
function Get-NvLogAutoPath { return (Join-Path $script:WorkDir 'nvlog-auto.txt') }
function Get-NvLogPcName { if ($script:HideName) { return (Get-AnonName $env:COMPUTERNAME) }; return $env:COMPUTERNAME }
function Get-NvLogMarkerName { return "PCCheck_nvlog_$(Get-NvLogPcName).auto" }
function Get-NvLogState {
    # 지금 상시 기록 중인지 (기록한 nvidia-smi 가 아직 살아 있는지 — 재부팅 뒤 같은 번호의 다른 프로그램과 헷갈리지 않게 시작 시각도 비교)
    $p = Get-NvLogStatePath
    $r = [pscustomobject]@{ Running = $false; Pid = 0; Path = ''; Start = '' }
    if (-not (Test-Path -LiteralPath $p)) { return $r }
    try { $j = ConvertFrom-Json ([IO.File]::ReadAllText($p)) } catch { return $r }
    $r.Pid = [int]$j.Pid; $r.Path = [string]$j.Path; $r.Start = [string]$j.Start
    try {
        $pr = Get-Process -Id $r.Pid -ErrorAction Stop
        $st = ConvertTo-Date $r.Start
        $r.Running = ($pr.ProcessName -eq 'nvidia-smi' -and ($null -eq $st -or [math]::Abs(($pr.StartTime - $st).TotalSeconds) -lt 30))
    } catch {}
    return $r
}
function ConvertFrom-NvLogAuto([string]$Text) {
    # 켜 둔 기록 설정: 옛 형식(폴더 경로 한 줄)과 새 형식(JSON: Dir·FieldSet) 모두 읽음. 항목 목록은 알려진 것만 (명령줄에 그대로 들어가므로)
    $t = ([string]$Text).Trim(); $r = [pscustomobject]@{ Dir = ''; FieldSet = '' }
    if ($t.StartsWith('{')) {
        try { $j = ConvertFrom-Json $t; $r.Dir = [string]$j.Dir; if ($script:NvLogFieldSets -contains [string]$j.FieldSet) { $r.FieldSet = [string]$j.FieldSet } } catch {}
    } elseif ($t) { $r.Dir = $t }
    return $r
}
function Get-NvLogAutoConfig {
    # 상시 기록을 켜 두었는지: 이 PC 작업 폴더 → 없으면 (재부팅하면 작업 폴더가 지워지는 노하드 PC) USB·바탕화면 기록 폴더의 표시 파일
    $a = Get-NvLogAutoPath
    if (Test-Path -LiteralPath $a) { return (ConvertFrom-NvLogAuto ([IO.File]::ReadAllText($a))) }
    $mk = Get-NvLogMarkerName
    foreach ($d in @(Get-BlackboxSearchDirs)) {
        if (-not $d) { continue }
        $m = Join-Path $d $mk
        if (Test-Path -LiteralPath $m) { $c = ConvertFrom-NvLogAuto ([IO.File]::ReadAllText($m)); $c.Dir = $d; return $c }   # USB 드라이브 문자가 바뀌어도 찾은 곳에 기록
    }
    return $null
}
function Start-NvLog([string]$Dir, [int]$IntervalSec = 2, [string]$FieldSet = '') {
    $nv = Find-NvidiaSmi; if (-not $nv) { throw 'NVIDIA 그래픽카드 도구(nvidia-smi)를 찾지 못했습니다.' }
    # 프로그램을 두 번 열어도 기록이 두 개 시작되지 않게 (확인 → 시작 → 상태 저장을 한 번에 하나씩)
    $mx = New-Object Threading.Mutex($false, 'Local\PCCheck_nvlog'); $own = $false
    try {
        try { $own = $mx.WaitOne(20000) } catch [Threading.AbandonedMutexException] { $own = $true }
        if (-not $own) { throw 'GPU 상시 기록을 시작하는 중입니다. 잠시 후 다시 시도하세요.' }
        $cur = Get-NvLogState; if ($cur.Running) { return $cur }
        if (-not $Dir) { $Dir = (Get-BlackboxDefaultDir).Dir }
        New-Item -ItemType Directory -Force -Path $Dir | Out-Null
        Add-BlackboxDirMemory $Dir
        $path = Join-Path $Dir ("PCCheck_nvlog_{0}_{1}.csv" -f (Get-NvLogPcName), (Get-FileStamp (Get-Date)))
        if ($script:NvLogFieldSets -notcontains $FieldSet) { $FieldSet = Get-NvLogFieldSet $nv }
        $pr = Start-Process -FilePath $nv -ArgumentList "--query-gpu=$FieldSet --format=csv,nounits -l $IntervalSec -f `"$path`"" -WindowStyle Hidden -PassThru
        # 바로 끝나면 (항목 오류·드라이버 문제) 기록 중으로 표시하거나 다음에 다시 켜지 않음
        if ($pr.WaitForExit(1500)) { $code = '?'; try { $code = $pr.ExitCode } catch {}; throw "nvidia-smi 가 바로 종료되었습니다 (코드 $code)." }
        New-Item -ItemType Directory -Force -Path $script:WorkDir | Out-Null
        $st = [ordered]@{ Pid = $pr.Id; Path = $path; Start = (Format-T $pr.StartTime) }
        [IO.File]::WriteAllText((Get-NvLogStatePath), (ConvertTo-Json $st))
        # 다음에 프로그램을 열 때 (재부팅 뒤) 다시 이어서 기록 — 쓸 항목도 기억해 다시 시험하지 않음
        $auto = ConvertTo-Json ([ordered]@{ Dir = $Dir; FieldSet = $FieldSet }) -Compress
        [IO.File]::WriteAllText((Get-NvLogAutoPath), $auto)
        try { [IO.File]::WriteAllText((Join-Path $Dir (Get-NvLogMarkerName)), $auto) } catch { Write-PCLog "nvlog marker: $($_.Exception.Message)" }   # 노하드 PC 는 작업 폴더가 지워지므로 기록 옆에도
        return (Get-NvLogState)
    } finally { if ($own) { try { $mx.ReleaseMutex() } catch {} }; $mx.Dispose() }
}
function Stop-NvLog {
    $s = Get-NvLogState
    if ($s.Running) {
        try { Stop-Process -Id $s.Pid -Force -ErrorAction Stop; Wait-Process -Id $s.Pid -Timeout 5 -ErrorAction SilentlyContinue } catch { Write-PCLog "nvlog stop: $($_.Exception.Message)" }
    }
    if ($s.Path -and (Test-Path -LiteralPath $s.Path)) {
        for ($i = 0; $i -lt 5; $i++) { try { Write-DurableLine $s.Path "# STOP,$(Format-T (Get-Date))"; break } catch { Start-Sleep -Milliseconds 300 } }
    }
    $mk = @(); if ($s.Path) { $mk += (Join-Path (Split-Path $s.Path -Parent) (Get-NvLogMarkerName)) }
    foreach ($p in @((Get-NvLogStatePath), (Get-NvLogAutoPath)) + $mk) { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue }   # 이 프로그램이 만든 상태 파일만
}
function Resume-NvLogIfEnabled {
    # 상시 기록을 켜 둔 PC 는 프로그램을 열 때(재부팅 뒤 등) 자동으로 다시 기록
    try {
        if (-not (Find-NvidiaSmi)) { return }
        $c = Get-NvLogAutoConfig; if (-not $c -or (Get-NvLogState).Running) { return }
        $dir = $c.Dir
        if (-not $dir -or -not (Test-Path -LiteralPath (Split-Path $dir -Parent))) { $dir = '' }   # USB 를 뺐으면 기본 위치
        [void](Start-NvLog $dir -FieldSet $c.FieldSet)
    } catch { Write-PCLog "nvlog resume: $($_.Exception.Message)" }
}
function Start-NvLogResumeJob {
    # 이어서 기록하기를 화면과 따로 (nvidia-smi 가 응답하지 않거나 USB 를 찾느라 늦어도 창은 바로 열림)
    if (-not (Find-NvidiaSmi)) { return $null }
    try {
        $rs = New-PCRunspace; $ps = [powershell]::Create(); $ps.Runspace = $rs
        [void]$ps.AddScript('param($h, $r) $global:HideName = $h; $global:BlackboxSearchRoots = $r; Resume-NvLogIfEnabled').AddArgument([bool]$script:HideName).AddArgument($script:BlackboxSearchRoots)
        return @{ PS = $ps; Rs = $rs; Handle = $ps.BeginInvoke() }
    } catch { Write-PCLog "nvlog resume job: $($_.Exception.Message)"; return $null }
}
function Get-GpuPsuSignal([int]$nPB, [int]$nPure) {
    # 그래픽카드 전원 이상 신호 (순수 함수, GPU 상시 기록·블랙박스 공통): 전원 브레이크(PBRAKE) 2번 이상
    # 또는 과열·브레이크 없이 낮은 온도에서 켜진 하드웨어 감속(HWSLOW) 3번 이상 — 한두 번 순간 신호는 무시
    return ($nPB -ge 2 -or $nPure -ge 3)
}
function Read-NvLogAnalysis([string]$Path) {
    # nvidia-smi 상시 기록 분석 (순수 함수): 최고 온도·전력, 감속 원인, GPU 끊김, 기록 공백, 마지막 상태
    #  - nvidia-smi 가 아직 쓰고 있는 파일도 열리게 쓰기 공유로 열고, 줄을 모아 두지 않고 읽으면서 집계 (며칠치 기록도 빠르게)
    $inv = [Globalization.CultureInfo]::InvariantCulture; $nsF = [Globalization.NumberStyles]::Float
    $fmts = [string[]]@('yyyy/MM/dd HH:mm:ss.fff', 'yyyy/MM/dd HH:mm:ss')
    $res = [ordered]@{ File = [IO.Path]::GetFileName($Path); Rows = 0; Clean = $false; Recording = $false; Start = $null; End = $null; Minutes = 0; GapMin = 0; Gpus = 0; GpuName = ''
        MaxTempC = $null; MaxPowerW = $null; AvgPowerW = $null; LimitW = $null; MaxUtilPct = $null; MaxMemMB = $null; MemTotalMB = $null; MaxFanPct = $null; HotSec = 0
        Throttle = @(); GpuLost = 0; Gaps = 0; PcieDrop = $false; Last = $null; Level = 'ok'; Cause = ''; Title = ''; Detail = ''; Notes = @() }
    $nCols = 0; $iT = -1; $iU = -1; $iP = -1; $iL = -1; $iM = -1; $iMT = -1; $iF = -1; $iW = -1; $iThr = -1; $iIdx = -1; $iName = -1
    $mxT = $null; $mxP = $null; $mxU = $null; $mxM = $null; $memT = $null; $mxF = $null; $lim = $null; $sumP = 0.0; $nP = 0
    $thr = @{}; $thrMemo = @{}; $gpus = @{}; $maxWidth = @{}; $pcie = $false; $lost = 0; $rows = 0; $name = ''
    # 감속 신호는 측정(시각) 단위로 셈 — GPU 여러 장이 같은 순간에 낸 신호를 여러 번으로 세지 않게
    $nPB = 0; $nTH = 0; $nPure = 0; $sPB = $false; $sTH = $false; $sPure = $false
    $first = $null; $last = $null; $lastRow = $null; $lastStr = $null; $curHot = $false; $hotN = 0; $minDt = [double]::MaxValue; $span = 0.0
    $big = New-Object System.Collections.Generic.List[double]   # 15초 넘는 간격 (공백 후보)
    $tail = New-Object System.Collections.Generic.Queue[object]
    $d = 0.0; $t = [datetime]::MinValue; $tp = [datetime]::MinValue
    $fs = New-Object IO.FileStream($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    $sr = New-Object IO.StreamReader($fs)
    try {
        while ($null -ne ($l = $sr.ReadLine())) {
            if (-not $l) { continue }
            if ($l.StartsWith('#')) { if ($l.StartsWith('# STOP')) { $res.Clean = $true }; continue }
            # 그래픽카드가 사라진 순간 (항목 하나가 '[Unknown Error]' 인 것은 센서 한 개를 못 읽은 것 — 끊김 아님)
            if ($l.IndexOf('GPU is lost', [StringComparison]::OrdinalIgnoreCase) -ge 0 -or $l.IndexOf('Unable to determine the device handle', [StringComparison]::OrdinalIgnoreCase) -ge 0) { $lost++; continue }
            if ($l -match '^(?i)\s*timestamp\s*,') {
                $cols = @($l -split ',' | ForEach-Object { ($_ -replace '\[.*?\]', '').Trim().ToLowerInvariant() }); $nCols = $cols.Count
                $at = { param($n) [array]::IndexOf($cols, $n) }
                $iT = & $at 'temperature.gpu'; $iU = & $at 'utilization.gpu'; $iP = & $at 'power.draw'; $iL = & $at 'enforced.power.limit'; $iM = & $at 'memory.used'; $iMT = & $at 'memory.total'
                $iF = & $at 'fan.speed'; $iW = & $at 'pcie.link.width.current'; $iIdx = & $at 'index'; $iName = & $at 'name'
                $iThr = & $at 'clocks_event_reasons.active'; if ($iThr -lt 0) { $iThr = & $at 'clocks_throttle_reasons.active' }
                continue
            }
            if ($nCols -eq 0) { continue }
            $v = $l.Split(','); if ($v.Count -lt $nCols) { continue }   # 쓰는 중인 마지막 줄 (반쯤 쓴 줄) 은 건너뜀
            $ts = $v[0]
            if ($ts -ne $lastStr) {
                # 따로 읽어 성공했을 때만 바꿈 (실패하면 out 값이 0001-01-01 이 되어, 같은 시각의 다음 줄이 그 값을 쓰게 됨)
                if (-not [datetime]::TryParseExact($ts.Trim(), $fmts, $inv, [Globalization.DateTimeStyles]::None, [ref]$tp)) { continue }
                $t = $tp
                $lastStr = $ts
                if ($null -eq $last) { $first = $t; $last = $t }
                elseif ([math]::Abs(($t - $last).TotalSeconds) -ge 0.5) {   # 새 측정 (GPU 여러 장은 같은 측정의 여러 줄)
                    if ($curHot) { $hotN++ }; if ($sPB) { $nPB++ }; if ($sTH) { $nTH++ }; if ($sPure) { $nPure++ }
                    $curHot = $false; $sPB = $false; $sTH = $false; $sPure = $false
                    $dt = ($t - $last).TotalSeconds
                    if ($dt -gt 0) { $span += $dt; if ($dt -lt $minDt) { $minDt = $dt }; if ($dt -gt 15) { $big.Add($dt) } }
                    else { $tail.Clear() }   # 시계가 뒤로 감 (서머타임 끝·시간 동기화): 그 전 '마지막 10초'는 버림
                    $last = $t
                }
            }
            $rows++; $lastRow = $t
            $g = '0'; if ($iIdx -ge 0) { $g = $v[$iIdx].Trim() }; $gpus[$g] = 1
            if (-not $name -and $iName -ge 0) { $name = $v[$iName].Trim() }
            $tc = $null; if ($iT -ge 0 -and [double]::TryParse($v[$iT], $nsF, $inv, [ref]$d)) { $tc = $d }
            $pw = $null; if ($iP -ge 0 -and [double]::TryParse($v[$iP], $nsF, $inv, [ref]$d)) { $pw = $d }
            $ut = $null; if ($iU -ge 0 -and [double]::TryParse($v[$iU], $nsF, $inv, [ref]$d)) { $ut = $d }
            if ($null -ne $tc) { if ($null -eq $mxT -or $tc -gt $mxT) { $mxT = $tc }; if ($tc -ge 88) { $curHot = $true } }
            if ($null -ne $pw) { if ($null -eq $mxP -or $pw -gt $mxP) { $mxP = $pw }; $sumP += $pw; $nP++ }
            if ($null -ne $ut -and ($null -eq $mxU -or $ut -gt $mxU)) { $mxU = $ut }
            if ($iL -ge 0 -and [double]::TryParse($v[$iL], $nsF, $inv, [ref]$d) -and ($null -eq $lim -or $d -gt $lim)) { $lim = $d }
            if ($iM -ge 0 -and [double]::TryParse($v[$iM], $nsF, $inv, [ref]$d) -and ($null -eq $mxM -or $d -gt $mxM)) { $mxM = $d }
            if ($iMT -ge 0 -and [double]::TryParse($v[$iMT], $nsF, $inv, [ref]$d)) { $memT = $d }
            if ($iF -ge 0 -and [double]::TryParse($v[$iF], $nsF, $inv, [ref]$d) -and ($null -eq $mxF -or $d -gt $mxF)) { $mxF = $d }
            if ($iThr -ge 0) {
                $hx = $v[$iThr]; $codes = $thrMemo[$hx]
                if ($null -eq $codes) { $codes = [string[]]@(((ConvertFrom-NvThrottle $hx.Trim()) -split '\+') | Where-Object { $_ -and $_ -ne 'PWRCAP' }); $thrMemo[$hx] = $codes }
                foreach ($x in $codes) { $thr[$x] = 1 + [int]$thr[$x] }
                if ($codes -contains 'PBRAKE') { $sPB = $true }; if ($codes -contains 'HWTHERM') { $sTH = $true }
                # 하드웨어 감속(HWSLOW)은 과열·전원 브레이크·클럭 변경 때도 함께 켜지므로 온도 감속 없이·낮은 온도에서 켜진 것만 전원 신호로,
                # 85 °C 이상에서 켜진 것은 과열 신호로 셈 (블랙박스 분석과 같은 규칙)
                if ($codes -contains 'HWSLOW' -and $codes -notcontains 'HWTHERM' -and $codes -notcontains 'PBRAKE') { if ($null -eq $tc -or $tc -lt 85) { $sPure = $true } else { $sTH = $true } }
            }
            if ($iW -ge 0 -and [double]::TryParse($v[$iW], $nsF, $inv, [ref]$d)) {
                $mw = $maxWidth[$g]
                if ($null -eq $mw -or $d -gt $mw) { $maxWidth[$g] = $d } elseif ($null -ne $ut -and $ut -ge 50 -and $d -lt $mw) { $pcie = $true }
            }
            # 마지막 10초 (꺼지기 직전 상태)
            $tail.Enqueue(@($t, $tc, $pw, $ut))
            while ($tail.Count -gt 1 -and ($t - $tail.Peek()[0]).TotalSeconds -gt 10) { [void]$tail.Dequeue() }
        }
    } finally { $sr.Dispose(); $fs.Dispose() }
    if ($curHot) { $hotN++ }; if ($sPB) { $nPB++ }; if ($sTH) { $nTH++ }; if ($sPure) { $nPure++ }
    $res.Rows = $rows; $res.GpuLost = $lost; $res.GpuName = $name; $res.Gpus = $gpus.Count
    $res.MaxTempC = $mxT; $res.MaxPowerW = $mxP; $res.MaxUtilPct = $mxU; $res.MaxMemMB = $mxM; $res.MemTotalMB = $memT; $res.MaxFanPct = $mxF; $res.LimitW = $lim; $res.PcieDrop = $pcie
    if ($nP) { $res.AvgPowerW = [math]::Round($sumP / $nP, 1) }
    $res.Throttle = @($thr.Keys | Sort-Object)
    $interval = 2.0; if ($minDt -lt [double]::MaxValue) { $interval = [math]::Max(1.0, $minDt) }
    $gapSec = 0.0; foreach ($x in $big) { if ($x -gt [math]::Max(15.0, $interval * 5)) { $res.Gaps++; $gapSec += $x - $interval } }
    $res.HotSec = $hotN * $interval
    if ($rows) {
        $res.Start = Format-T $first; $res.End = Format-T $lastRow   # 끝 = 파일의 마지막 줄 (시계가 뒤로 가도)
        $res.Minutes = [math]::Round([math]::Max(0.0, $span - $gapSec) / 60, 1)   # 절전 등 공백은 빼고, 시계가 뒤로 간 구간은 더하지 않음
        $res.GapMin = [math]::Round($gapSec / 60)
        $lt = $null; $lp = $null; $lu = $null
        foreach ($r in $tail) {
            if ($null -ne $r[1] -and ($null -eq $lt -or $r[1] -gt $lt)) { $lt = $r[1] }; if ($null -ne $r[2] -and ($null -eq $lp -or $r[2] -gt $lp)) { $lp = $r[2] }; if ($null -ne $r[3] -and ($null -eq $lu -or $r[3] -gt $lu)) { $lu = $r[3] }
        }
        $res.Last = [ordered]@{ Time = $res.End; TempC = $lt; PowerW = $lp; UtilPct = $lu }
    }
    $n = { param($x, $u) if ($null -eq $x) { '-' } else { "$x$u" } }
    $sum = "최고 $(& $n $mxT ' °C') · 최고 전력 $(& $n $mxP ' W') (평균 $(& $n $res.AvgPowerW ' W')) · 최고 사용률 $(& $n $mxU '%')"
    $psuSig = Get-GpuPsuSignal $nPB $nPure                                          # 한두 번 순간 신호는 무시 (측정 단위)
    $hotSig = ($null -ne $mxT -and ($mxT -ge 90 -or $nTH -ge 3))
    if ($thr.ContainsKey('HWSLOW') -or $thr.ContainsKey('PBRAKE')) { $res.Notes += '그래픽카드 하드웨어 감속 신호 (전원 공급 불안정 또는 과열)' }
    if ($thr.ContainsKey('HWTHERM') -or $thr.ContainsKey('SWTHERM')) { $res.Notes += '그래픽카드 온도 제한 동작' }
    if ($res.HotSec -ge 60) { $res.Notes += "88 °C 이상 약 $([int]($res.HotSec / 60)) 분" }
    if ($pcie) { $res.Notes += 'PCIe 연결 폭이 부하 중 줄어듦 (슬롯 접촉·라이저 케이블 의심)' }
    if ($res.Gaps) { $res.Notes += "기록 공백 $($res.Gaps) 번 (절전·화면 멈춤·드라이버 재시작)" }
    $noteText = $(if ($res.Notes.Count) { ' ' + ($res.Notes -join ' · ') + '.' } else { '' })
    if ($lost -gt 0) {
        $res.Level = 'bad'; $res.Cause = 'GPU_HW'; $res.Title = 'GPU 상시 기록: 그래픽카드 연결 끊김 (GPU is lost)'
        $res.Detail = "nvidia-smi 가 그래픽카드를 찾지 못한 순간이 $lost 번 기록되었습니다. 그래픽카드 불량, 보조전원 케이블·파워, 슬롯 접촉을 점검하세요. $sum.$noteText"
    } elseif ($rows -eq 0) {
        $res.Title = 'GPU 상시 기록이 비어 있음'; $res.Level = 'info'
    } elseif ($hotSig) {
        $res.Level = 'warn'; $res.Cause = 'THERMAL'; $res.Title = "GPU 상시 기록: 그래픽카드 고온 (최고 $mxT °C)"
        $res.Detail = "평소 사용 중 그래픽카드 온도가 매우 높았습니다. 팬·먼지·써멀을 점검하세요. $sum.$noteText"
    } elseif ($psuSig) {
        $res.Level = 'warn'; $res.Cause = 'PSU'; $res.Title = 'GPU 상시 기록: 하드웨어 감속 (전원 공급 불안정 의심)'
        $res.Detail = "그래픽카드가 전원 이상 신호로 스스로 속도를 낮춘 기록이 있습니다. 보조전원 케이블·파워를 점검하세요. $sum.$noteText"
    } elseif ($pcie) {
        $res.Level = 'warn'; $res.Cause = 'GPU_HW'; $res.Title = 'GPU 상시 기록: 부하 중 PCIe 연결 폭 줄어듦'
        $res.Detail = "$sum.$noteText"
    } else {
        # 절전 공백·짧은 온도 제한 같은 참고 사항만 있으면 '이상 없음' 그대로 (점수에 반영하지 않음)
        $res.Title = "GPU 상시 기록: $([math]::Round($res.Minutes)) 분 동안 이상 없음"
        $res.Detail = "$sum.$noteText"
    }
    return $res
}
function Get-NvLogShutdownMatch($Log, $Shutdowns, $Logs = @(), $CleanShutdowns = @(), $Boots = @(), [int]$WithinMin = 30) {
    # 기록이 '# STOP' 없이 끝났고, 그 뒤 WithinMin 분 안에 '갑자기 꺼짐'(Kernel-Power 41, 다시 켤 때 기록됨)이 있으면 꺼지는 순간까지 기록된 것
    #  - 기록이 끝난 뒤 첫 번째 41 만 봄 (41 은 다음 부팅 때 남으므로 그 뒤의 41 은 다른 부팅의 일).
    #    그것이 블루스크린(코드 있음)·절전 중 꺼짐이면 따로 분석하므로 제외 (전원 버튼으로 끈 것은 돌려주되 부르는 쪽에서 구분)
    #  - 그 사이에 다른 기록이 시작·끝났거나, 정상 종료(6006·종료 시작 109)나 다른 부팅(빠른 시작 포함)이 있으면 이 기록이 꺼지기 직전 기록이 아님
    if ([bool](Get-Prop $Log 'Clean') -or [bool](Get-Prop $Log 'Recording')) { return $null }
    $e = ConvertTo-Date (Get-Prop $Log 'End'); if (-not $e) { return $null }
    $file = [string](Get-Prop $Log 'File')
    # 기록 중 시계가 뒤로 갔으면 (시작 > 끝) 시작 전 시각의 이벤트(이 기록을 시작한 부팅 등)를 '끝난 뒤'로 보지 않도록 시작 이후만
    $lo = $e; $s0 = ConvertTo-Date (Get-Prop $Log 'Start'); if ($s0 -and $s0 -gt $e) { $lo = $s0 }
    foreach ($s in @(@(Get-Arr $Shutdowns) | Sort-Object { [string](Get-Prop $_ 'T') })) {
        $t = ConvertTo-Date (Get-Prop $s 'T'); if (-not $t -or $t -lt $lo) { continue }
        if ((Format-BugCode (Get-Prop $s 'Code')) -or [bool](Get-Prop $s 'Sleep') -or ($t - $e).TotalMinutes -gt $WithinMin) { return $null }
        foreach ($o in @(Get-Arr $Logs)) {
            if ([string](Get-Prop $o 'File') -eq $file) { continue }
            foreach ($k in 'Start', 'End') { $x = ConvertTo-Date (Get-Prop $o $k); if ($x -and $x -gt $lo -and $x -le $t) { return $null } }
        }
        foreach ($c in @(Get-Arr $CleanShutdowns)) { $x = ConvertTo-Date (Get-Prop $c 'T'); if ($x -and $x -ge $lo -and $x -le $t) { return $null } }
        foreach ($b in @(Get-Arr $Boots)) { $x = ConvertTo-Date (Get-Prop $b 'T'); if ($x -and $x -gt $lo -and $x -lt $t.AddMinutes(-2)) { return $null } }   # 41 을 남긴 그 부팅(직전 1~2분)은 제외
        return $s
    }
    return $null
}
function Find-NvLogFiles([int]$Days = 30, [string]$PcName = $env:COMPUTERNAME) {
    $since = (Get-Date).AddDays(-$Days)
    $files = @(Get-BlackboxSearchDirs | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | ForEach-Object { Get-ChildItem -LiteralPath $_ -Filter 'PCCheck_nvlog_*.csv' -ErrorAction SilentlyContinue } |
        Where-Object { $_.LastWriteTime -ge $since -and (Test-BlackboxFileForPc $_.Name $PcName) } | Sort-Object LastWriteTime -Descending | Select-Object -First 5)
    $st = Get-NvLogState
    return @($files | ForEach-Object {
        try { $a = Read-NvLogAnalysis $_.FullName; if ($st.Running -and [string]::Equals($st.Path, $_.FullName, [StringComparison]::OrdinalIgnoreCase)) { $a.Recording = $true }; $a }
        catch { Write-PCLog "nvlog read: $($_.Exception.Message)" }
    })
}
function Get-NvLogEndText($Log) {
    if (Get-Prop $Log 'Recording') { return '지금 기록 중' }
    if (Get-Prop $Log 'Clean') { return '정상 종료' }
    return '기록 끊김'
}
function Show-NvLogAnalysisBox($Owner, [string]$InitialDir) {
    $o = New-Object Windows.Forms.OpenFileDialog; $o.Filter = 'PCCheck GPU log (*.csv)|PCCheck_nvlog_*.csv|CSV (*.csv)|*.csv'
    if ($InitialDir -and (Test-Path -LiteralPath $InitialDir)) { $o.InitialDirectory = $InitialDir }
    if ($o.ShowDialog($Owner) -ne 'OK') { return }
    try {
        $a = Read-NvLogAnalysis $o.FileName; $st = Get-NvLogState
        if ($st.Running -and [string]::Equals($st.Path, $o.FileName, [StringComparison]::OrdinalIgnoreCase)) { $a.Recording = $true }
        $end = $(if ($a.Recording -or $a.Clean) { Get-NvLogEndText $a } else { '기록 끊김 (꺼짐·재부팅·강제 종료)' })
        [void][Windows.Forms.MessageBox]::Show($Owner, (Tr "$($a.Title)`n`n$($a.Detail)`n`n$end · $($a.Start) ~ $($a.End)"), $a.File)
    } catch { [void][Windows.Forms.MessageBox]::Show($Owner, (Tr "분석하지 못했습니다.`n$($_.Exception.Message)"), (Tr $script:AppName)) }
}

function Show-MonitorDialog {
    param([switch]$SmokeTest, [double]$SimScale = 1.0)
    # 실시간 온도 모니터: 기록·부하 없이 지금 상태만 2초마다 표시 (외부 프로그램·드라이버 설치 없음)
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    $s = $SimScale
    $font = New-Object Drawing.Font('Malgun Gothic', (10 * $s)); $big = New-Object Drawing.Font('Malgun Gothic', (11 * $s), [Drawing.FontStyle]::Bold)
    $f = New-Object Windows.Forms.Form
    $f.Text = '실시간 온도 모니터'; $f.Font = $font; $f.StartPosition = 'CenterParent'; $f.FormBorderStyle = 'FixedDialog'; $f.MaximizeBox = $false; $f.MinimizeBox = $false
    $f.AutoScaleMode = 'None'; $f.ClientSize = New-Object Drawing.Size([int](660 * $s), [int](434 * $s))
    $u = { param([double]$v) [int][math]::Round($v * $s) }
    $mk = { param($type, $text, $x, $y, $w, $h) $c = New-Object $type; $c.Text = $text; $c.SetBounds((& $u $x), (& $u $y), (& $u $w), (& $u $h)); $f.Controls.Add($c); $c }
    $live = & $mk Windows.Forms.Label '측정 중...' 16 12 628 226
    $live.Font = $big
    $note = & $mk Windows.Forms.Label 'CPU 온도는 Windows 기본 센서(ACPI)로 읽어 보드에 따라 메인보드 온도로 나오거나 표시되지 않을 수 있습니다. 전압·팬·코어별 온도는 HWiNFO 로 확인하세요.' 16 246 628 64
    $note.ForeColor = [Drawing.Color]::DimGray
    $resetB = & $mk Windows.Forms.Button '최고값 초기화' 16 320 130 44
    $logB = & $mk Windows.Forms.Button '기록 저장 시작' 156 320 160 44
    $hwB = & $mk Windows.Forms.Button 'HWiNFO 열기 (전압·팬)' 326 320 230 44   # 영어 'Open HWiNFO (voltages/fans)' 가 잘리지 않는 폭
    $closeB = & $mk Windows.Forms.Button '닫기' 566 320 78 44
    # GPU 상시 기록 (nvidia-smi 가 따로 돌며 2초마다 기록 — 이 창·프로그램을 닫아도 계속, 다음에 프로그램을 열면 이어서)
    $nvB = & $mk Windows.Forms.Button '상시 GPU 기록 시작 (nvidia-smi)' 16 374 300 44
    $nvAnaB = & $mk Windows.Forms.Button 'GPU 기록 분석' 326 374 318 44
    $nvSync = { $on = (Get-NvLogState).Running; $nvB.Text = Tr $(if ($on) { '상시 GPU 기록 중지' } else { '상시 GPU 기록 시작 (nvidia-smi)' }) }
    if (-not $SmokeTest) { if (Find-NvidiaSmi) { & $nvSync } else { $nvB.Enabled = $false } }
    $nvB.Add_Click({
        try {
            if ((Get-NvLogState).Running) { Stop-NvLog }
            else {
                $ns = Start-NvLog
                [void][Windows.Forms.MessageBox]::Show($f, (Tr "GPU 상시 기록을 시작했습니다. 이 프로그램을 닫아도 계속 기록하고, 다음에 프로그램을 열면 이어서 기록합니다. 검사하면 기록을 자동으로 분석합니다.`n$($ns.Path)"), (Tr $script:AppName), 'OK', 'Information')
            }
        } catch { [void][Windows.Forms.MessageBox]::Show($f, (Tr "GPU 상시 기록을 시작하지 못했습니다.`n$($_.Exception.Message)"), (Tr $script:AppName), 'OK', 'Warning') }
        & $nvSync
    })
    $nvAnaB.Add_Click({ $st0 = Get-NvLogState; Show-NvLogAnalysisBox $f $(if ($st0.Path) { Split-Path $st0.Path } else { (Get-BlackboxDefaultDir).Dir }) })
    $max = @{}; $mon = @{ Rs = $null; Job = $null; Log = $null }
    $tick = {
        try {
            if (-not $mon.Rs) { $mon.Rs = New-PCRunspace }
            if ($mon.Job) {
                $smp = Receive-LiveSampleJob $mon.Job
                if ($null -eq $smp) { return }   # 이전 측정이 아직 진행 중 (멈춘 드라이버 등) — 화면은 그대로 응답
                $mon.Job = $null; Update-MonitorMax $max $smp; $live.Text = Get-MonitorText $smp $max
                if ($mon.Log -and $smp.Count) { try { $mon.Log.WriteLine((ConvertTo-MonitorCsvLine $smp)); $mon.Log.Flush() } catch { Write-PCLog "monitor log: $($_.Exception.Message)" } }
            }
            $mon.Job = Start-LiveSampleJob $mon.Rs
        } catch { Write-PCLog "monitor: $($_.Exception.Message)"; $mon.Job = $null }
    }
    $t = New-Object Windows.Forms.Timer; $t.Interval = 1000; $t.Add_Tick($tick)
    $resetB.Add_Click({ foreach ($k in @($max.Keys)) { $max.Remove($k) } })
    # 사용자가 고른 파일에만 저장 (덮어쓰기 여부는 Windows 저장 창이 물어봄)
    $logB.Add_Click({
        if ($mon.Log) { try { $mon.Log.Dispose() } catch {}; $mon.Log = $null; $logB.Text = Tr '기록 저장 시작'; return }
        $d = New-Object Windows.Forms.SaveFileDialog; $d.Filter = 'CSV (*.csv)|*.csv'; $d.FileName = "PCCheck_monitor_$(Get-FileStamp (Get-Date)).csv"
        if ($d.ShowDialog($f) -ne 'OK') { return }
        try {
            $mon.Log = New-Object IO.StreamWriter($d.FileName, $false, (New-Object Text.UTF8Encoding($true)))
            $mon.Log.WriteLine($script:MonitorCsvCols); $logB.Text = Tr '기록 저장 중지'
        } catch { $mon.Log = $null; [void][Windows.Forms.MessageBox]::Show($f, (Tr "저장하지 못했습니다.`n$($_.Exception.Message)"), (Tr $script:AppName)) }
    })
    $hwB.Add_Click({ Start-Process 'https://www.hwinfo.com/download/' })
    $closeB.Add_Click({ $f.Close() })
    $f.Add_Shown({ & $tick; $t.Start() })
    $f.Add_FormClosing({ $t.Stop(); if ($mon.Log) { try { $mon.Log.Dispose() } catch {} }; if ($mon.Job) { try { $mon.Job.PS.Stop() } catch {} }; if ($mon.Rs) { try { $mon.Rs.Dispose() } catch {} } })
    if ($script:UiLang -eq 'en') { $f.Text = Tr $f.Text; foreach ($c in $f.Controls) { if ($c.Text) { $c.Text = Tr $c.Text } } }
    if ($SmokeTest) {
        $f.CreateControl()
        $issues = @(Test-GuiLayout $f)
        $t.Dispose(); $f.Dispose()
        return $issues
    }
    [void]$f.ShowDialog()
    $t.Dispose(); $f.Dispose()
}
function Select-HottestNvRow([object[]]$Rows, [scriptblock]$Num) {
    # nvidia-smi CSV 여러 줄 중 온도가 가장 높은 줄 (값 5개: 온도·사용률·전력·클럭·VRAM)
    $best = $null
    foreach ($r in @($Rows)) {
        $c = ([string]$r) -split ',\s*'; if ($c.Count -lt 5) { continue }
        $v = @(0..4 | ForEach-Object { & $Num $c[$_] })
        if ($null -eq $best -or ($null -ne $v[0] -and ($null -eq $best[0] -or [double]$v[0] -gt [double]$best[0]))) { $best = $v }
    }
    return $best
}
function Get-CpuMHz($BaseMHz, $PerfPct) {
    $b = Get-Num $BaseMHz; $p = Get-Num $PerfPct
    if ($null -eq $b -or $null -eq $p -or $b -le 0 -or $p -le 0) { return $null }
    return [int][math]::Round($b * $p / 100.0)
}
function ConvertTo-OnAc($BatteryStatus, $PowerOnline) {
    # 전원 어댑터 연결 여부 (순수 함수): root/wmi BatteryStatus.PowerOnline 이 있으면 그것, 없으면 Win32_Battery.BatteryStatus
    #  1 방전 중·4 낮음·5 매우 낮음 = 배터리로 사용 / 2 AC 사용·3 완충·6~9 충전 중 = 어댑터 / 그 밖(10 미정의·11 부분 충전 등)은 알 수 없음($null)
    if ($PowerOnline -is [bool]) { return $PowerOnline }
    $s = Get-Num $BatteryStatus; if ($null -eq $s) { return $null }
    if ($s -in 2, 3, 6, 7, 8, 9) { return $true }
    if ($s -in 1, 4, 5) { return $false }
    return $null
}
function Get-LiveSample {
    $s = [ordered]@{ Time = (Format-T (Get-Date)); CpuPct = $null; CpuPerfPct = $null; MemPct = $null; BoardTempC = $null; GpuTempC = $null; GpuUtilPct = $null; GpuPowerW = $null; GpuClockMHz = $null; GpuMemMB = $null; GpuThrottle = ''; GpuFanRPM = $null; CpuMHz = $null; BatteryPct = $null; OnAC = $null }
    try { $s.CpuPct = [int](Get-CimInstance Win32_PerfFormattedData_PerfOS_Processor -Filter "Name='_Total'" -ErrorAction Stop).PercentProcessorTime } catch {}
    try { $s.CpuPerfPct = [int](Get-CimInstance Win32_PerfFormattedData_Counters_ProcessorInformation -Filter "Name='_Total'" -ErrorAction Stop).PercentProcessorPerformance } catch {}
    # HWiNFO 의 Core Clock 처럼 실제 클럭(MHz) ≈ 기준 클럭 × 성능 % (기준 클럭은 한 번만 읽음)
    if ($null -eq $script:CpuBaseMHz) { $script:CpuBaseMHz = 0; try { $script:CpuBaseMHz = [int](@(Get-CimInstance Win32_Processor -ErrorAction Stop)[0].MaxClockSpeed) } catch {} }
    $s.CpuMHz = Get-CpuMHz $script:CpuBaseMHz $s.CpuPerfPct
    # 노트북 전원 상태 (BatteryInfoView 처럼): 잔량 %, 어댑터 연결 여부 (배터리가 있을 때만 root/wmi 의 PowerOnline 도 읽음)
    try {
        $b = @(Get-CimInstance Win32_Battery -ErrorAction Stop) | Select-Object -First 1
        if ($b) {
            $s.BatteryPct = Get-Num $b.EstimatedChargeRemaining; $po = $null
            try { $po = (@(Get-CimInstance -Namespace root/wmi -ClassName BatteryStatus -ErrorAction Stop) | Select-Object -First 1).PowerOnline } catch {}
            $s.OnAC = ConvertTo-OnAc $b.BatteryStatus $po
        }
    } catch {}
    try { $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop; $s.MemPct = [int](100 - 100 * $os.FreePhysicalMemory / $os.TotalVisibleMemorySize) } catch {}
    $bt = Get-BoardTemp; $s.BoardTempC = $bt.TempC
    $nv = $null
    foreach ($c in @("$env:SystemRoot\System32\nvidia-smi.exe", "$env:ProgramFiles\NVIDIA Corporation\NVSMI\nvidia-smi.exe")) { if ($c -and (Test-Path $c)) { $nv = $c; break } }
    if ($nv) {
        $num = { param($x) $r = 0.0; if ([double]::TryParse(($x -replace '[^\d\.]', ''), [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$r)) { $r } else { $null } }
        try {
            # 카드가 여러 장이면 한 줄씩 나옴 → 가장 뜨거운 카드 기준 (둘째 카드 과열을 놓치지 않게)
            $rowsNv = @(& $nv '--query-gpu=temperature.gpu,utilization.gpu,power.draw,clocks.gr,memory.used' '--format=csv,noheader,nounits' 2>$null)
            $best = Select-HottestNvRow $rowsNv $num
            if ($best) { $s.GpuTempC = $best[0]; $s.GpuUtilPct = $best[1]; $s.GpuPowerW = $best[2]; $s.GpuClockMHz = $best[3]; $s.GpuMemMB = $best[4] }
        } catch {}
        try {
            $th = [string](@(& $nv '--query-gpu=clocks_event_reasons.active' '--format=csv,noheader' 2>$null)[0])
            if ($th -notmatch '^0x') { $th = [string](@(& $nv '--query-gpu=clocks_throttle_reasons.active' '--format=csv,noheader' 2>$null)[0]) }
            $s.GpuThrottle = ConvertFrom-NvThrottle $th.Trim()
        } catch {}
    }
    # 내장+외장 그래픽처럼 센서가 여럿이면 가장 뜨거운 값 (첫 번째가 덜 뜨거운 내장 그래픽이면 과열 보호가 늦게 작동)
    $hotT = $null
    foreach ($g in @(Get-GpuSensors)) {
        if ($null -ne $g.TempC -and ($null -eq $hotT -or [double]$g.TempC -gt $hotT)) {
            $hotT = [double]$g.TempC; $s.GpuFanRPM = $g.FanRPM   # 가장 뜨거운 그래픽카드의 팬 회전수 (HWiNFO 처럼, 제조사 무관 Windows 센서)
        }
    }
    if ($null -eq $s.GpuTempC -and $null -ne $hotT) { $s.GpuTempC = $hotT }
    return $s
}

function Get-HwEventFilter([datetime]$Since) {
    # 위험·오류·경고만 (USB 를 꽂을 때 생기는 'Ntfs 98: 볼륨 정상' 같은 정보 이벤트를 오류로 세지 않도록)
    return @{ LogName = 'System'; StartTime = $Since; Level = @(1, 2, 3); ProviderName = @('Microsoft-Windows-WHEA-Logger', 'Display', 'nvlddmkm', 'amdkmdag', 'amdwddmg', 'igfx', 'igfxn', 'disk', 'Ntfs') }   # amdwddmg: 최신 AMD 드라이버 (보고서 수집과 같은 목록)
}
function Get-RecentHwEvents([datetime]$Since, [int[]]$SkipDisks = @(), $LetterMap = $null) {
    # 기록 중 새로 생긴 하드웨어/그래픽 오류 (짧은 코드로)
    # $SkipDisks: USB·SD·MMC 디스크 번호 — 블랙박스 기록용 USB 자체의 재시도·오류는 PC 디스크 오류가 아님 (번호를 모르면 지금처럼 셈)
    $out = @()
    try {
        $ev = @(Get-WinEvent -FilterHashtable (Get-HwEventFilter $Since) -MaxEvents 20 -ErrorAction Stop)
        foreach ($e in $ev) {
            # disk 157 '장치가 갑자기 제거됨' 은 USB 를 뽑을 때 생기는 경고 — 디스크 오류로 세면 블랙박스가 디스크 탓으로 오판
            if ($e.ProviderName -eq 'disk' -and $e.Id -eq 157) { continue }
            if ($e.ProviderName -in 'disk', 'Ntfs' -and @($SkipDisks).Count) {
                $num = Resolve-EventDiskNumber @($e.Properties | ForEach-Object { $_.Value }) (Get-EventText $e) $LetterMap
                if (Test-SkipLiveDiskEvent $num $SkipDisks) { continue }
            }
            # AMD·Intel 드라이버의 '경고'는 흔한 정보성 기록 — 보고서 수집과 같게 오류(위험·오류)만
            if ($e.ProviderName -in 'amdkmdag', 'amdwddmg', 'igfx', 'igfxn' -and $e.Level -eq 3) { continue }
            $code = switch ($e.ProviderName) {
                'Microsoft-Windows-WHEA-Logger' { "WHEA $($e.Id)" }
                'Display' { 'TDR' }
                'nvlddmkm' { $t = Get-EventText $e; if ($t -match 'Xid[^:\d]*(?:\([^)]*\))?\s*:?\s*(\d{1,3})\b') { "Xid $($Matches[1])" } else { "NVIDIA $($e.Id)" } }
                { $_ -in 'amdkmdag', 'amdwddmg' } { "AMD $($e.Id)" }
                { $_ -in 'igfx', 'igfxn' } { "INTEL $($e.Id)" }
                default { "DISK $($e.Id)" }
            }
            $out += $code
        }
    } catch {}
    return $out
}

function Get-BlackboxDefaultDir {
    # 이동식 디스크(USB)가 있으면 그곳, 없으면 바탕화면 (노하드에서는 재부팅 시 사라짐)
    try {
        $usb = @(Get-UsbDriveRoots 10MB) | Select-Object -First 1
        if ($usb) { return [pscustomobject]@{ Dir = (Join-Path $usb 'PCCheck_blackbox'); Removable = $true } }
    } catch {}
    $desk = [Environment]::GetFolderPath('Desktop'); if (-not $desk) { $desk = [IO.Path]::GetTempPath() }
    return [pscustomobject]@{ Dir = (Join-Path $desk 'PCCheck_blackbox'); Removable = $false }
}

function Start-Blackbox {
    param([string]$Dir, [double]$IntervalSec = 1, [switch]$NoEvents)
    if (-not $Dir) { $Dir = (Get-BlackboxDefaultDir).Dir }
    New-Item -ItemType Directory -Force -Path $Dir | Out-Null
    Add-BlackboxDirMemory $Dir
    # -HideName 이면 USB 에 남는 기록 파일 이름·머리말에도 실제 PC 이름 대신 코드
    $pcName = $(if ($script:HideName) { Get-AnonName $env:COMPUTERNAME } else { $env:COMPUTERNAME })
    $path = Join-Path $Dir ("PCCheck_blackbox_{0}_{1}.csv" -f $pcName, (Get-FileStamp (Get-Date)))
    $sync = [hashtable]::Synchronized(@{ Stop = $false; Path = $path; Rows = 0; Last = $null; Stage = ''; CpuStress = $false; GpuStress = $false; Error = $null; Done = $false; Events = 0; GpuLog = ''; GpuSeen = ''; Pending = ''; Warn = '' })
    # 기록용 USB·카드 리더 자체의 오류를 PC 디스크 오류로 세지 않도록 외장 디스크 번호·드라이브 문자 표를 한 번만 (실패하면 비움 — 지금처럼)
    if (-not $NoEvents) { $sync.LetterMap = Get-DriveLetterDiskMap; $sync.SkipDisks = Get-ExternalDiskNumbers $sync.LetterMap }
    if ('PCCheckRamTest' -as [type]) { [PCCheckRamTest]::ResetCounters() }   # 지난 RAM 검사의 오류·반복 수가 이 기록에 넘어오지 않게 (검사 중이면 그대로)
    Write-DurableLine $path ("# PCCheck blackbox,v2,{0},{1},{2}" -f $pcName, (Format-T (Get-Date)), $script:AppVersion)
    Write-DurableLine $path $script:BlackboxCols
    $rs = New-PCRunspace
    $rs.SessionStateProxy.SetVariable('sync', $sync)
    $rs.SessionStateProxy.SetVariable('interval', $IntervalSec)
    $rs.SessionStateProxy.SetVariable('noEvents', [bool]$NoEvents)
    $rs.SessionStateProxy.SetVariable('origPath', $path)
    $ps = [powershell]::Create(); $ps.Runspace = $rs
    [void]$ps.AddScript({
        $endLine = { param($ev) (@((Format-T (Get-Date))) + @('') * ($script:BlackboxCols.Split(',').Count - 2) + @($ev)) -join ',' }
        try {
            $lastPoll = Get-Date; $n = 0; $fails = 0
            while (-not $sync.Stop) {
              # 한 번의 센서·쓰기 오류(USB 순간 끊김 등)로 기록 전체가 멈추면 '갑자기 꺼짐'으로 오판되므로 잠시 후 다시 시도
              $ev = ''
              try {
                $s = Get-LiveSample
                $ram = Get-RamTestState
                $ev = Get-BlackboxPending $sync   # 화면 쪽에서 알려 온 사건 (예: GPU 도구 실패)
                $gpuErr = $null
                if ($sync.GpuLog -and ($n % 3) -eq 0) {
                    # memtest_vulkan 출력에서 VRAM 오류·장치 끊김·시작 실패·중간 종료·표준 5분 테스트 판정·검사 장치를 읽어 기록
                    $g = Get-GpuLoadStatus $sync.GpuLog
                    $gpuErr = $g.Errors; $sync.GpuErrors = $g.Errors
                    # 표준 5분 테스트 판정(통과 VRAMPASS·오류 VRAMERR)과 도구 상태(시작 실패 GPUFAIL·장치 끊김 GPULOST·중간 종료 GPUSTOP)는 한 번씩만
                    $add = @()
                    if ($g.Passed) { $add += 'VRAMPASS' }; if ($g.Failed) { $add += 'VRAMERR' }
                    if ($g.InitFailed) { $add += 'GPUFAIL' }; if ($g.DeviceLost) { $add += 'GPULOST' }; if ($g.Aborted) { $add += 'GPUSTOP' }
                    # 검사 장치: 그래픽카드가 있는데 내장 그래픽·소프트웨어 장치를 검사하면 VRAMDEV (시작 줄을 처음 볼 때 한 번만 확인)
                    if ($g.Testing -and $g.DevId -and $null -ne $sync.VideoIds -and $sync.GpuSeen -notmatch 'VRAMCHK') {
                        $sync.GpuSeen += ' VRAMCHK'; if (-not (Test-VramDeviceMatch $g.DevId $g.DevName $sync.VideoIds)) { $add += 'VRAMDEV' }
                    }
                    foreach ($k in $add) { if ($sync.GpuSeen -notmatch "\b$k\b") { $sync.GpuSeen += " $k"; $ev = ($ev + ' ; ' + $k).Trim(' ;') } }
                } elseif ($null -ne $sync.GpuErrors) { $gpuErr = $sync.GpuErrors }
                if (-not $noEvents -and ($n % 5) -eq 4) {
                    $now = Get-Date; $codes = @(Get-RecentHwEvents $lastPoll $sync.SkipDisks $sync.LetterMap); $lastPoll = $now
                    if ($codes.Count) { $ev = (@($ev) + $codes | Where-Object { $_ }) -join ' ; '; $sync.Events += $codes.Count }
                }
                $vals = @($s.Time, $sync.Stage, $s.CpuPct, $s.CpuPerfPct, $s.MemPct, $s.BoardTempC, $s.GpuTempC, $s.GpuUtilPct, $s.GpuPowerW, $s.GpuClockMHz, $s.GpuMemMB, $s.GpuThrottle,
                    [int][bool]$sync.CpuStress, [int][bool]$sync.GpuStress, [int][bool]$ram.Running, $ram.Errors, $gpuErr,
                    $(if ($ram.Running -and $ram.RegionMB -gt 0) { $ram.RegionMB } else { '' }), $(if ($ram.Running -and $ram.Threads -gt 0) { $ram.Threads } else { '' }), ($ev -replace ',', ';'))
                Write-DurableLine $sync.Path (($vals | ForEach-Object { ConvertTo-CsvField $_ }) -join ',')
                $sync.Rows++; $sync.Last = $s; $n++; $fails = 0; $sync.Warn = ''
              } catch {
                $fails++; $sync.Warn = $_.Exception.Message
                if ($ev) { Add-BlackboxEvent $sync $ev -Front }   # 기록하지 못한 사건은 다음 줄에 다시 기록
                if ($fails -ge 10) { throw }
              }
                $until = (Get-Date).AddSeconds($interval)
                while (-not $sync.Stop -and (Get-Date) -lt $until) { Start-Sleep -Milliseconds 100 }
            }
            Write-DurableLine $sync.Path (& $endLine 'STOP')
        } catch {
            $sync.Error = $_.Exception.Message
            # 기록 오류로 멈춘 것을 남겨 두어 분석에서 전원 차단으로 오판하지 않게 함 (처음 파일에 기록)
            try { Write-DurableLine $origPath (& $endLine 'LOGERR'); Write-DurableLine $origPath (& $endLine 'STOP') } catch {}
        } finally { $sync.Done = $true }
    })
    $h = $ps.BeginInvoke()
    return [pscustomobject]@{ Sync = $sync; PS = $ps; Handle = $h; Runspace = $rs; Path = $path }
}

function Stop-Blackbox($Job, [int]$TimeoutSec = 10) {
    if (-not $Job) { return }
    $Job.Sync.Stop = $true
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while (-not $Job.Sync.Done -and $sw.Elapsed.TotalSeconds -lt $TimeoutSec) { Start-Sleep -Milliseconds 100 }
    try { [void]$Job.PS.EndInvoke($Job.Handle) } catch {}
    try { $Job.PS.Dispose(); $Job.Runspace.Dispose() } catch {}
}

$script:CpuStressSource = @'
using System;
using System.Threading;
// 컴파일된 부동소수점 연산으로 모든 코어에 실제 고부하 (PowerShell 반복문보다 전력 소비가 커서 파워 시험에 적합)
public class PCCheckCpuStress {
    public volatile bool Stop;
    public volatile bool Pause;
    public long Loops;
    public long Errors;            // 같은 계산의 결과가 달라진 횟수 (Prime95·OCCT 처럼 연산 오류 검출)
    public volatile bool InjectError;   // 테스트용: 다음 결과를 일부러 틀리게
    Thread[] threads;
    public void Start(int n) {
        threads = new Thread[n];
        for (int t = 0; t < n; t++) {
            threads[t] = new Thread(Work); threads[t].IsBackground = true; threads[t].Priority = ThreadPriority.BelowNormal; threads[t].Start(t);
        }
    }
    void Work(object o) {
        const double m = 0.999999, c = 0.000001;
        double seed = 1.0001 + (int)o;
        bool haveRef = false; double refSum = 0; ulong refInt = 0;
        while (!Stop) {
            if (Pause) { Thread.Sleep(20); continue; }
            // 매 블록 같은 값에서 시작 → 정상 CPU 는 늘 같은 결과. 다르면 연산 오류 (불안정한 오버클럭·전압 부족·CPU 불량)
            double a0 = seed, a1 = 1.0002, a2 = 1.0003, a3 = 1.0004, a4 = 0.9999, a5 = 0.9998, a6 = 0.9997, a7 = 0.9996;
            ulong x = 0x9E3779B97F4A7C15UL ^ (ulong)(int)o;
            for (int k = 0; k < 2000000; k++) {   // 독립 누산기 8개(부동소수점) + 정수 난수 — 연산 장치를 가득 채움
                a0 = a0 * m + c; a1 = a1 * m + c; a2 = a2 * m + c; a3 = a3 * m + c;
                a4 = a4 * m + c; a5 = a5 * m + c; a6 = a6 * m + c; a7 = a7 * m + c;
                x ^= x << 13; x ^= x >> 7; x ^= x << 17;
            }
            double sum = a0 + a1 + a2 + a3 + a4 + a5 + a6 + a7;
            if (InjectError) { InjectError = false; sum += 1.0; }
            if (!haveRef) { refSum = sum; refInt = x; haveRef = true; }
            else if (BitConverter.DoubleToInt64Bits(sum) != BitConverter.DoubleToInt64Bits(refSum) || x != refInt) { Interlocked.Increment(ref Errors); }
            Interlocked.Increment(ref Loops);
        }
    }
    public void Join(int ms) { if (threads == null) return; foreach (var t in threads) t.Join(ms); }
}
'@
function Start-CpuStress {
    # 모든 CPU 스레드에 계산 부하. Pause 로 순간적으로 껐다 켤 수 있음 (전력 출렁임 시험)
    param([int]$Threads = 0)
    if ($Threads -le 0) { $Threads = [Environment]::ProcessorCount }
    try {
        if (-not ('PCCheckCpuStress' -as [type])) { Add-Type -TypeDefinition $script:CpuStressSource -ErrorAction Stop }
        $o = New-Object PCCheckCpuStress; $o.Start($Threads)
        return [pscustomobject]@{ Sync = $o; Native = $true; Threads = $Threads }
    } catch { Write-PCLog "native cpu stress unavailable: $($_.Exception.Message)" }
    # 컴파일이 안 되는 환경: PowerShell 반복문 (부하는 약함)
    $sync = [hashtable]::Synchronized(@{ Stop = $false; Pause = $false })
    $pool = [runspacefactory]::CreateRunspacePool(1, $Threads); $pool.Open()
    $jobs = @()
    for ($i = 0; $i -lt $Threads; $i++) {
        $ps = [powershell]::Create(); $ps.RunspacePool = $pool
        [void]$ps.AddScript({ param($sync) while (-not $sync.Stop) { if ($sync.Pause) { Start-Sleep -Milliseconds 50; continue }; $x = 0.0; for ($k = 1; $k -lt 100000; $k++) { $x += [math]::Sqrt($k) * [math]::Sin($k) } } }).AddArgument($sync)
        $jobs += [pscustomobject]@{ PS = $ps; Handle = $ps.BeginInvoke() }
    }
    return [pscustomobject]@{ Sync = $sync; Pool = $pool; Jobs = $jobs; Threads = $Threads; Native = $false }
}
function Get-CpuStressErrors($Job) {
    # 연산 검증 오류 수 (PowerShell 대체 부하는 검증하지 않으므로 0)
    if ($Job -and $Job.Native) { return [long]$Job.Sync.Errors }
    return 0
}
function Stop-CpuStress($Job) {
    if (-not $Job) { return }
    $Job.Sync.Stop = $true
    if ($Job.Native) { try { $Job.Sync.Join(5000) } catch {}; return }
    foreach ($j in $Job.Jobs) { try { [void]$j.PS.EndInvoke($j.Handle) } catch {}; try { $j.PS.Dispose() } catch {} }
    try { $Job.Pool.Dispose() } catch {}
}

function Add-BlackboxEvent($Sync, [string]$Code, [switch]$Front) {
    # 화면 쪽 사건을 기록기에 전달 (덮어쓰지 않고 이어 붙임 — 연달아 생긴 사건도 모두 기록)
    [Threading.Monitor]::Enter($Sync.SyncRoot)
    try {
        $cur = [string]$Sync.Pending
        if (-not $cur) { $Sync.Pending = $Code } elseif ($Front) { $Sync.Pending = "$Code ; $cur" } else { $Sync.Pending = "$cur ; $Code" }
    } finally { [Threading.Monitor]::Exit($Sync.SyncRoot) }
}
function Get-BlackboxPending($Sync) {
    [Threading.Monitor]::Enter($Sync.SyncRoot)
    try { $v = [string]$Sync.Pending; $Sync.Pending = ''; return $v } finally { [Threading.Monitor]::Exit($Sync.SyncRoot) }
}
function Get-StabilitySummary($Values) {
    # 안정성 지수 기록 → 최근값·최저값·평균 (기록 없으면 $null)
    $v = @(@(Get-Arr $Values) | Where-Object { $null -ne (Get-Prop $_ 'V') } | Sort-Object { [string](Get-Prop $_ 'T') })
    if (-not $v.Count) { return $null }
    $nums = @($v | ForEach-Object { [double](Get-Prop $_ 'V') })
    $mo = $nums | Measure-Object -Minimum -Average
    return [ordered]@{ Latest = $nums[-1]; LatestT = [string](Get-Prop $v[-1] 'T'); Min = $mo.Minimum; Avg = [math]::Round($mo.Average, 1); Count = $nums.Count }
}
function Get-DayChoices([int]$Days) {
    # 화면의 분석 기간 목록: 기본 7·30·90·180일 + 명령줄로 받은 값 (오름차순)
    return @(@(7, 30, 90, 180) + @($Days) | Where-Object { $_ -ge 1 -and $_ -le 365 } | Sort-Object -Unique)
}
function Get-ResultExitCode($Dx) {
    # 배치·원격 관리 도구에서 여러 PC 를 분류할 때 쓰는 종료 코드 (-ExitCode)
    switch (Get-GradeClass $Dx) { 'ok' { return 0 } 'warn' { return 1 } default { return 2 } }
}
function Get-GradeConsoleColor($Dx) { switch (Get-GradeClass $Dx) { 'ok' { return 'Green' } 'warn' { return 'Yellow' } default { return 'Red' } } }   # 화면·보고서와 같은 색 (판단 보류는 노랑)
function Get-GradeClass($Dx) {
    # 점수 색: 판단 보류(노하드 기록 없음)는 점수가 높아도 초록(양호)으로 보이지 않게 주의 색
    if ([string]$Dx.Grade -match '판단 보류') { return 'warn' }
    if ($Dx.Health -ge 90) { return 'ok' } elseif ($Dx.Health -ge 70) { return 'warn' } else { return 'bad' }
}
function Get-ScanTimeText($Meta) {
    # 보고서 하단: 검사 소요 시간과 가장 오래 걸린 단계
    $t = Get-Num (Get-Prop $Meta 'ScanSec'); if ($null -eq $t) { return '' }
    $txt = "검사 소요 $(([double]$t).ToString('0.#', [Globalization.CultureInfo]::InvariantCulture))초"
    $st = Get-Prop $Meta 'StepSec'
    if ($st) {
        $props = @($(if ($st -is [System.Collections.IDictionary]) { $st.GetEnumerator() | ForEach-Object { [pscustomobject]@{ N = $_.Key; V = [double]$_.Value } } } else { $st.PSObject.Properties | ForEach-Object { [pscustomobject]@{ N = $_.Name; V = [double]$_.Value } } }))
        $slow = $props | Sort-Object V -Descending | Select-Object -First 1
        if ($slow -and $slow.V -ge 5) { $txt += " (가장 오래 걸린 단계: $(HtmlEnc $slow.N) $($slow.V.ToString('0.#', [Globalization.CultureInfo]::InvariantCulture))초)" }
    }
    return "$txt<br>"
}
function Get-AnonName([string]$Name) { return 'PC-' + (Get-ShortHash "name|$($Name.ToUpperInvariant())").Substring(0, 6) }
function Hide-ComputerName($Data, [string]$UserName = $env:USERNAME) {
    # 보고서를 인터넷 커뮤니티 등에 올릴 때: PC 이름·Windows 사용자 이름(사람 이름인 경우가 많음)을 자료 전체에서 가림
    # PC 이름은 같은 PC 면 늘 같은 코드(지난 검사 대비 유지), 사용자 이름은 'user'
    $m = Get-Prop $Data 'Meta'; $n = [string](Get-Prop $m 'Computer')
    if (-not $n -or $n -match '^PC-[0-9a-f]{6}$') { return $Data }
    $code = Get-AnonName $n
    $json = ConvertTo-Json -InputObject $Data -Depth 8
    # 이름 전체만 바꿈 (짧은 이름 'PC'·'GAMER' 등이 'PCIe'·'PCCheck' 같은 낱말 속에서 바뀌지 않도록 앞뒤가 영문·숫자·- 가 아닐 때만)
    $json = [regex]::Replace($json, '(?<![A-Za-z0-9-])' + [regex]::Escape($n) + '(?![A-Za-z0-9-])', $code, 'IgnoreCase')
    if ($UserName -and $UserName.Length -ge 2) { $json = [regex]::Replace($json, '(?<=[\\/])' + [regex]::Escape($UserName) + '(?![A-Za-z0-9_.-])', 'user', 'IgnoreCase') }
    return (ConvertFrom-PCJson $json)
}
function Get-WindowTitle([string]$Shop) {
    # 창 제목: 프로그램 이름·버전 + 매장 이름 (매장 이름은 번역하지 않음)
    $t = "$($script:AppName) v$($script:AppVersion)"
    if ($Shop) { $t += " — $Shop" }
    return $t
}
function Read-TextAnyEncoding([string]$Path) {
    # 메모장에서 'ANSI'(한국어 Windows 는 CP949)로 저장한 파일도 깨지지 않게: UTF-8 로 올바르면 UTF-8, 아니면 Windows 기본 코드 페이지
    $bytes = [IO.File]::ReadAllBytes($Path)
    $start = 0; if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { $start = 3 }
    if ($bytes.Length -ge 2 -and (($bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) -or ($bytes[0] -eq 0xFE -and $bytes[1] -eq 0xFF))) { return [IO.File]::ReadAllText($Path) }   # UTF-16 (BOM 으로 자동 판별)
    try { return (New-Object Text.UTF8Encoding($false, $true)).GetString($bytes, $start, $bytes.Length - $start) }
    catch {
        $cp = 949; try { $cp = [Globalization.CultureInfo]::CurrentCulture.TextInfo.ANSICodePage; if ($cp -le 0 -or $cp -eq 65001) { $cp = 949 } } catch {}
        try { return [Text.Encoding]::GetEncoding($cp).GetString($bytes) } catch { return [Text.Encoding]::GetEncoding(949).GetString($bytes) }
    }
}
function Get-ShopText([string]$Shop, [string]$Dir) {
    # 매장(점검자) 이름·연락처: -Shop 값, 없으면 프로그램 옆 shop.txt 첫 줄 (보고서·요약에 표시, 최대 100자)
    $t = $Shop
    if (-not $t) {
        if (-not $Dir) { $Dir = $(if ($PSScriptRoot) { $PSScriptRoot } else { [AppDomain]::CurrentDomain.BaseDirectory }) }
        $f = Join-Path $Dir 'shop.txt'
        if (Test-Path -LiteralPath $f) { try { $t = @((Read-TextAnyEncoding $f) -split '\r?\n' | Where-Object { $_.Trim() })[0] } catch {} }
    }
    $t = ([string]$t).Trim()
    if ($t.Length -gt 100) { $t = $t.Substring(0, 100) }
    return $t
}
function Get-BlackboxDoneText([string]$Path) {
    # 자동 테스트 완료 시 화면에 보여 줄 판정 요약
    try { $a = Read-BlackboxAnalysis $Path } catch { return '단계별 정밀 테스트를 모두 마쳤습니다. 다시 검사하면 결과가 보고서에 나옵니다.' }
    $t = "단계별 정밀 테스트를 모두 마쳤습니다.`n결과: $($a.Title)"
    if ($a.Level -ne 'ok' -and $a.Detail) { $t += "`n$($a.Detail)" }
    if ($rc = Get-RecommendationCheckText $a) { $t += "`n$rc" }
    return "$t`n(검사 시작을 누르면 보고서에도 반영됩니다)"
}
function Get-BlackboxCloseQuestion($State) {
    # 기록 중 창을 닫으려 할 때 물어볼 문구 (기록 중이 아니면 빈 값)
    if (-not $State -or -not $State.Box) { return '' }
    return "블랙박스 기록 중입니다 ($($State.Box.Sync.Rows) 줄).`n기록을 멈추고 창을 닫을까요?"
}
function Get-BlackboxWarnText($Sync) {
    # 기록기가 쓰기를 다시 시도하는 중이면 화면에 알림 (USB 가 빠지면 기록이 남지 않으므로)
    if ($Sync -and [string]$Sync.Warn) { return "`n기록 쓰기 실패 — 다시 시도 중 (USB 연결·여유 공간 확인)" }
    return ''
}
function Test-OverheatGuard([hashtable]$State, $GpuTempC, [double]$LimitC = 95, [int]$Count = 3) {
    # 과열 보호: GPU 온도가 한계 이상으로 연속 Count 회(약 Count 초) 이어지면 $true (부하를 멈춰야 함)
    if ($null -ne $GpuTempC -and "$GpuTempC" -ne '' -and [double]$GpuTempC -ge $LimitC) { $State.Hot = 1 + [int]$State.Hot } else { $State.Hot = 0 }
    return ([int]$State.Hot -ge $Count)
}
function Get-GpuLogPath([string]$BoxPath) {
    # 기록 옆에 GPU 도구 출력 저장. 폴더 이름에 [ ] 등이 있으면 Start-Process 가 와일드카드로 해석해 시작조차 못 하므로 작업 폴더에 저장
    $p = [IO.Path]::ChangeExtension($BoxPath, '.gpu.log')
    if (-not [Management.Automation.WildcardPattern]::ContainsWildcardCharacters($p)) { return $p }
    $d = Join-Path $script:WorkDir 'gpulog'
    try { [void][IO.Directory]::CreateDirectory($d) } catch {}
    return (Join-Path $d (([IO.Path]::GetFileName($p)) -replace '[\[\]*?`]', '_'))
}
function Start-GpuLoad([string]$LogPath) {
    # memtest_vulkan (Windows 에서는 입력 없이 바로 시작). 출력은 파일로 받아 오류를 기록에 반영
    $p = Install-MemtestVulkan
    if ($LogPath) { return (Start-Process -FilePath $p -WorkingDirectory (Split-Path $p) -RedirectStandardOutput $LogPath -RedirectStandardError ($LogPath + '.err') -WindowStyle Minimized -PassThru) }
    return (Start-Process -FilePath $p -WorkingDirectory (Split-Path $p) -PassThru)
}
function Get-GpuLoadStatus([string]$LogPath) {
    # memtest_vulkan 출력 파일(표준 출력 + .err)을 읽어 해석 (쓰는 중인 파일도 읽을 수 있게 공유 모드로)
    $txt = ''
    foreach ($f in @($LogPath, ($LogPath + '.err'))) {
        if ($f -and (Test-Path -LiteralPath $f)) { try { $fs = [IO.File]::Open($f, 'Open', 'Read', 'ReadWrite'); try { $txt += (New-Object IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() } } catch {} }
    }
    return (Get-MemtestStatus $txt)
}
function Get-MemtestStatus([string]$Text) {
    # memtest_vulkan(v0.5.0) 출력 해석 (순수 함수). 대소문자를 구분 — 진행 줄마다 'Passed' 가 들어 있어 대소문자 무시로 'PASSed' 를 찾으면
    # 시작하자마자 통과로 읽힘. 도구는 스스로 끝나지 않고(표준 5분 테스트 판정 뒤에도 계속 검사) 끝났다면 중간 종료·시작 실패
    # Errors = 'Error found' 블록 수, Testing = 시작 줄('Standard 5-minute test of …', 예전 판 'Testing N:'), DevId·DevName = 검사하는 장치
    # Passed·Failed = 표준 5분 테스트 판정, InitFailed = 시작 전에 도구가 끝남, Aborted = 시작 뒤에 도구가 끝남 (끝날 때 부모가 남기는 줄로 판단 —
    # 시작 전 'Runtime error' 한 줄은 메모리를 줄여 다시 시도할 수 있어 끝난 것이 아님)
    $r = [pscustomobject]@{ Errors = 0; DeviceLost = $false; InitFailed = $false; Aborted = $false; Passed = $false; Failed = $false; Testing = $false; DevId = ''; DevName = '' }
    if (-not $Text) { return $r }
    $o = [Text.RegularExpressions.RegexOptions]::Multiline
    $r.Errors = [regex]::Matches($Text, '^\s*Error found\. Mode', $o).Count
    $r.DeviceLost = $Text.Contains('ERROR_DEVICE_LOST')
    $st = [regex]::Match($Text, '^Standard 5-minute test of \d+: Bus=0x[0-9A-F]+:[0-9A-F]+ DevId=0x([0-9A-F]{4,}) .*?\d+GB ([^\r\n]+)', $o)
    $old = [regex]::Match($Text, '^\s*Testing\s+\d+:', $o)
    $r.Testing = ($st.Success -or $old.Success)
    if ($st.Success) { $r.DevId = $st.Groups[1].Value; $r.DevName = $st.Groups[2].Value.Trim() }
    $r.Passed = [regex]::IsMatch($Text, '^Standard 5-minute test PASSed!', $o)
    $r.Failed = [regex]::IsMatch($Text, '^Standard 5-minute test fail - ERRORS FOUND', $o)
    $end = [regex]::Match($Text, '^(memtest_vulkan: |Seems child exited for no reason|Unexpected code )', $o)
    if ($end.Success) { if ($r.Testing) { $r.Aborted = $true } else { $r.InitFailed = $true } }
    return $r
}
function Get-VideoControllerIds {
    # 그래픽 장치 경로 목록 (VRAM 검사 도구가 그래픽카드를 검사하는지 확인용). 실패하면 빈 목록
    try { return @(Get-CimInstance Win32_VideoController -ErrorAction Stop | ForEach-Object { [string]$_.PNPDeviceID } | Where-Object { $_ }) } catch { return @() }
}
function Test-VramDeviceMatch([string]$DevId, [string]$Name, $PnpIds) {
    # VRAM 검사 도구가 그래픽카드를 검사하는지 (순수 함수). Vulkan 이 그래픽카드를 못 보면(드라이버 문제) 내장 그래픽·소프트웨어 장치를 대신 검사함
    # 그래픽카드(내장이 아닌 PCI 그래픽)가 있는데 소프트웨어 장치나 내장 그래픽을 검사하면 $false. 확인할 수 없으면 $true (넘겨짚지 않음)
    $ids = @(@(Get-Arr $PnpIds) | ForEach-Object { Get-PnpIdInfo ([string]$_) } | Where-Object { $_.Bus -eq 'PCI' -and $_.Ids -match '^VEN_' })
    $disc = @($ids | Where-Object { -not (Test-IntegratedGpuId $_.Ids) -and (Get-GpuVendorById $_.Ids) })   # NVIDIA·AMD·Intel 만 (가상 머신 화면·서버 관리 칩 ASPEED·Matrox 는 Vulkan 이 없어 그래픽카드 아님)
    if (-not $disc.Count) { return $true }   # 그래픽카드가 없으면(내장 그래픽만) 내장 그래픽을 검사하는 것이 맞음
    if ($Name -match 'Microsoft Direct3D12|Microsoft Basic Render|llvmpipe|SwiftShader|Dozen') { return $false }
    if ($DevId -notmatch '^[0-9A-Fa-f]{4}$') { return $true }
    $hit = @($ids | Where-Object { $_.Ids -match ('&DEV_' + $DevId.ToUpperInvariant() + '$') })
    if (-not $hit.Count) { return $true }
    return [bool](@($hit | Where-Object { -not (Test-IntegratedGpuId $_.Ids) }).Count)
}
function Get-GpuLoadChildren($Proc) {
    # memtest_vulkan 창(부모)이 띄운 검사 프로세스(자식) 번호 (실패하면 빈 목록)
    try { return @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$([int]$Proc.Id)" -ErrorAction Stop | Where-Object { [string]$_.Name -like 'memtest*' } | ForEach-Object { [int]$_.ProcessId }) } catch { return @() }
}
function Test-GpuLoadExited($Proc) { try { return [bool]$Proc.HasExited } catch { return $false } }
function Stop-GpuLoad($Proc) {
    # memtest_vulkan 은 창(부모)이 실제로 GPU 를 돌리는 검사 프로세스(자식)를 따로 띄움 — 부모만 끝내면 자식이 남아 GPU 를 계속 돌리므로 자식도 끝냄
    # (부모를 먼저 끝내야 부모가 '검사 중 끝남' 줄을 기록에 남기지 않음 — 일부러 멈춘 것을 중간 종료로 오판하지 않게)
    # 끝내기 전 목록 + 끝낸 뒤 목록 (끝내는 사이 부모가 새로 띄운 검사 프로세스도 — 부모가 끝나도 자식의 ParentProcessId 는 남음)
    if (-not $Proc) { return }
    $kids = @(Get-GpuLoadChildren $Proc)
    try { if (-not $Proc.HasExited) { $Proc.Kill() } } catch {}
    try { [void]$Proc.WaitForExit(2000) } catch {}
    $kids = @(@($kids) + @(Get-GpuLoadChildren $Proc) | Select-Object -Unique)
    foreach ($k in $kids) { try { Stop-Process -Id $k -Force -ErrorAction Stop } catch {} }
}

function Read-BlackboxAnalysis([string]$Path) {
    # 블랙박스 기록 분석 (순수 함수) — 마지막 상태와 '어느 단계'에서 끊겼는지로 원인 추정
    $lines = @(Get-Content -LiteralPath $Path -Encoding UTF8 -ErrorAction Stop)
    $cols = $script:BlackboxColsV1 -split ','
    foreach ($l in $lines) { if ($l -and $l.StartsWith('Time,')) { $cols = $l.Trim() -split ','; break } }
    # 긴 기록(수 시간 = 수만 줄)에서 배열 += 는 줄 수의 제곱으로 느려지므로 List 에 모은 뒤 배열로 변환
    $rowList = New-Object System.Collections.Generic.List[object]; $stopped = $false; $events = @{}; $stopRow = $null
    foreach ($l in $lines) {
        if (-not $l -or $l.StartsWith('#') -or $l.StartsWith('Time,')) { continue }
        $v = $l -split ','
        if ($v.Count -lt $cols.Count) { continue }   # 전원 차단으로 잘린 마지막 줄
        $r = @{}
        for ($i = 0; $i -lt $cols.Count; $i++) { $r[$cols[$i]] = $v[$i] }
        if ($r['Event'] -eq 'STOP') { $stopped = $true; continue }
        if ($r['Event']) { foreach ($e in ($r['Event'] -split '\s*;\s*')) { if ($e) { $events[$e] = 1 + [int]$events[$e]; if ($e -eq 'GPUSTOP' -and $null -eq $stopRow) { $stopRow = $rowList.Count } } } }
        $rowList.Add($r)
    }
    $rows = $rowList.ToArray()
    $num = { param($x) $d = 0.0; if ($null -ne $x -and [double]::TryParse([string]$x, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$d)) { $d } else { $null } }
    # 긴 기록에서도 빠르도록 스크립트 블록 호출 없이 바로 변환
    $maxOf = { param($set, $col) $m = $null; $d = 0.0; $inv = [Globalization.CultureInfo]::InvariantCulture; $fl = [Globalization.NumberStyles]::Float
        foreach ($r in $set) { if ([double]::TryParse([string]$r[$col], $fl, $inv, [ref]$d) -and ($null -eq $m -or $d -gt $m)) { $m = $d } }; $m }
    $ramRegion = & $maxOf $rows 'RamRegionMB'; $ramThreads = & $maxOf $rows 'RamThreads'
    $res = [ordered]@{
        File = [IO.Path]::GetFileName($Path); Rows = $rows.Count; Stopped = $stopped; Abrupt = $false
        Start = $null; End = $null; Minutes = 0
        MaxGpuTempC = (& $maxOf $rows 'GpuTempC'); MaxGpuPowerW = (& $maxOf $rows 'GpuPowerW'); MaxCpuPct = (& $maxOf $rows 'CpuPct'); MaxBoardTempC = (& $maxOf $rows 'BoardTempC')
        RamErrors = [long](& $maxOf $rows 'RamErrors'); GpuTestErrors = [int](& $maxOf $rows 'GpuTestErr'); LastStage = ''; Stages = @(); Throttle = @(); Notes = @()
        RamRegionMB = $(if ($null -ne $ramRegion) { [int]$ramRegion }); RamThreads = $(if ($null -ne $ramThreads) { [int]$ramThreads })
        Last = $null; Events = $events; Level = 'ok'; Cause = ''; Title = ''; Detail = ''
    }
    if ($rows.Count -eq 0) { $res.Title = '블랙박스 기록이 비어 있음'; $res.Level = 'info'; return $res }
    $res.Start = $rows[0]['Time']; $res.End = $rows[-1]['Time']
    $t0 = ConvertTo-Date $res.Start; $t1 = ConvertTo-Date $res.End
    if ($t0 -and $t1) { $res.Minutes = [math]::Round(($t1 - $t0).TotalMinutes, 1) }
    $res.LastStage = [string]$rows[-1]['Stage']
    # 그래프용 요약 계열 (최대 300점으로 줄여 보관)
    $step = [math]::Max(1, [math]::Ceiling($rows.Count / 300.0))   # int-ok: 정수 결과가 의도됨
    $ser = [ordered]@{ Sec = @(); Temp = @(); Pow = @(); Cpu = @(); Stage = @() }
    for ($i = 0; $i -lt $rows.Count; $i += $step) {
        $r = $rows[$i]; $tt = ConvertTo-Date $r['Time']
        $ser.Sec += $(if ($t0 -and $tt) { [int]($tt - $t0).TotalSeconds } else { $i })
        $ser.Temp += (& $num $r['GpuTempC']); $ser.Pow += (& $num $r['GpuPowerW']); $ser.Cpu += (& $num $r['CpuPct']); $ser.Stage += [string]$r['Stage']
    }
    $res.Series = $ser

    # 단계별 요약
    $stageNames = @{}; foreach ($p in $script:StagePlan) { $stageNames[$p.Key] = $p.Name }
    $stageNames['manual'] = '직접 설정'   # 직접 설정 모드 기록
    $stageNames['external'] = '외부 도구 테스트 (기록만)'   # OCCT 등 다른 프로그램으로 부하를 건 동안의 기록
    $order = New-Object System.Collections.Generic.List[string]; $byStage = @{}
    foreach ($r in $rows) { $k = [string]$r['Stage']; if (-not $k) { continue }; if (-not $byStage.ContainsKey($k)) { $order.Add($k); $byStage[$k] = New-Object System.Collections.Generic.List[object] }; $byStage[$k].Add($r) }
    foreach ($k in $order) {
        $set = $byStage[$k].ToArray()
        $res.Stages += [ordered]@{ Key = $k; Name = $(if ($stageNames.ContainsKey($k)) { $stageNames[$k] } else { $k }); Rows = $set.Count; MaxGpuTempC = (& $maxOf $set 'GpuTempC'); MaxGpuPowerW = (& $maxOf $set 'GpuPowerW'); MaxCpuPct = (& $maxOf $set 'CpuPct') }
    }
    $thr = @{}; foreach ($r in $rows) { foreach ($x in ([string]$r['GpuThrottle'] -split '\+')) { if ($x -and $x -ne 'PWRCAP') { $thr[$x] = 1 + [int]$thr[$x] } } }
    $res.Throttle = @($thr.Keys | Sort-Object)
    # 감속 신호는 줄(측정 한 번) 단위로 셈 — GPU 상시 기록 분석과 같은 규칙 (한두 번 순간 신호는 무시, 과열과 함께·85 °C 이상에서 켜진 HWSLOW 는 전원이 아닌 과열 신호)
    $nPB = 0; $nPure = 0; $nTH = 0
    foreach ($r in $rows) {
        $tc = [string]$r['GpuThrottle']; if (-not $tc) { continue }
        $codes = $tc -split '\+'
        if ($codes -contains 'PBRAKE') { $nPB++ }
        if ($codes -contains 'HWTHERM' -or $codes -contains 'SWTHERM') { $nTH++ }
        if ($codes -contains 'HWSLOW' -and $codes -notcontains 'HWTHERM' -and $codes -notcontains 'PBRAKE') {
            $gt = & $num $r['GpuTempC']
            if ($null -eq $gt -or $gt -lt 85) { $nPure++ } elseif ($codes -notcontains 'SWTHERM') { $nTH++ }   # SWTHERM 이 함께 있으면 위에서 이미 셈
        }
    }
    $psuSig = Get-GpuPsuSignal $nPB $nPure; $thermSig = ($nTH -ge 3)

    # 직전 상태 (마지막 5줄)
    $tail = @($rows | Select-Object -Last 5)
    $lastLoad = 0.0; $lastTemp = $null; $lastPow = $null; $stress = $false; $ramTail = $false
    foreach ($r in $tail) {
        $c = & $num $r['CpuPct']; $g = & $num $r['GpuUtilPct']; $t = & $num $r['GpuTempC']; $p = & $num $r['GpuPowerW']
        if ($null -ne $c -and $c -gt $lastLoad) { $lastLoad = $c }; if ($null -ne $g -and $g -gt $lastLoad) { $lastLoad = $g }
        if ($null -ne $t -and ($null -eq $lastTemp -or $t -gt $lastTemp)) { $lastTemp = $t }
        if ($null -ne $p -and ($null -eq $lastPow -or $p -gt $lastPow)) { $lastPow = $p }
        if ($r['CpuStress'] -eq '1' -or $r['GpuStress'] -eq '1') { $stress = $true }
        if ($r['RamTest'] -eq '1') { $ramTail = $true }
    }
    $res.Last = [ordered]@{ Time = $res.End; LoadPct = $lastLoad; GpuTempC = $lastTemp; GpuPowerW = $lastPow; Stress = $stress; Stage = $res.LastStage }
    # 진행 표시(RAMPASS = RAM 검사 1회 반복 끝, VRAMPASS·VRAMERR = memtest_vulkan 표준 5분 테스트 판정, GPUSTART = VRAM 검사 도구 시작)와
    # 도구 상태(GPUSTOP = 도구 중간 종료, VRAMDEV = 그래픽카드가 아닌 장치를 검사)는 오류가 아니므로 오류 목록에서 뺌 (VRAM 오류 수는 GpuTestErr 칸)
    # VRAM 판정은 새 형식 기록(GPUSTART)에서만 믿음 — 예전 판은 진행 줄의 'Passed' 를 통과로 읽어 시작하자마자 VRAMPASS 를 남겼음
    $gpuStart = $events.ContainsKey('GPUSTART')
    $res.RamPasses = [int]$events['RAMPASS']; $res.VramPassed = ($gpuStart -and $events.ContainsKey('VRAMPASS'))
    $res.VramVerdict = ($gpuStart -and ($events.ContainsKey('VRAMPASS') -or $events.ContainsKey('VRAMERR')))
    $infoKeys = @('RAMPASS', 'VRAMPASS', 'VRAMERR', 'EXTSTART', 'GPUSTART', 'GPUSTOP', 'VRAMDEV')
    $evText = (($events.Keys | Where-Object { $_ -notin $infoKeys } | Sort-Object | ForEach-Object { "$_ ×$($events[$_])" }) -join ', ')
    # 도구 상태 표시(GPUFAIL·RAMFAIL·LOGERR)는 하드웨어 오류가 아님 — '테스트 중 오류'로 세어 디스크 등으로 오판하지 않게
    $hwEvKeys = @($events.Keys | Where-Object { $_ -notin (@('GPUFAIL', 'RAMFAIL', 'LOGERR') + $infoKeys) })
    $hwEvText = (($hwEvKeys | Sort-Object | ForEach-Object { "$_ ×$($events[$_])" }) -join ', ')
    $ramFail = $events.ContainsKey('RAMFAIL')

    # 부가 신호
    if ($res.RamErrors -gt 0) { $res.Notes += "RAM 검사 오류 $($res.RamErrors) 건 (메모리 오류 확인 — RAM 불량 또는 XMP/EXPO·메모리 컨트롤러 불안정)" }
    $vramDev = $events.ContainsKey('VRAMDEV'); $gpuLost = $events.ContainsKey('GPULOST'); $vramBad = ($res.GpuTestErrors -gt 0 -or $events.ContainsKey('VRAMERR'))
    if ($res.GpuTestErrors -gt 0) { $res.Notes += $(if ($vramDev) { "VRAM 검사 오류 $($res.GpuTestErrors) 건 (내장 그래픽이 쓰는 시스템 RAM 불안정 의심)" } else { "VRAM 검사 오류 $($res.GpuTestErrors) 건 (그래픽카드 메모리 불량 의심)" }) }
    $res.CpuErrors = [int]$events['CPUERR']
    if ($res.CpuErrors -gt 0) { $res.Notes += "CPU 연산 오류 $($res.CpuErrors) 건 (같은 계산의 결과가 달라짐 — 오버클럭·언더볼트·CPU 전압·불량 의심)" }
    if ($events.ContainsKey('LOGERR')) { $res.Notes += '기록 오류로 기록이 중간에 멈춤 (USB 연결·여유 공간 확인)' }
    if ($gpuLost) { $res.Notes += $(if ($vramDev) { '검사하던 장치 연결 끊김 (ERROR_DEVICE_LOST — 그래픽카드가 아닌 장치)' } else { '그래픽카드 연결 끊김 (ERROR_DEVICE_LOST)' }) }
    $gpuFail = $events.ContainsKey('GPUFAIL'); $gpuStop = $events.ContainsKey('GPUSTOP')
    if ($gpuFail) { $res.Notes += 'GPU 부하 도구가 시작되지 못해 GPU 단계는 시험되지 않음 (Vulkan 드라이버 확인)' }
    if ($gpuStop) { $res.Notes += 'VRAM 검사 도구가 테스트 중에 끝나 그 뒤 GPU 부하·VRAM 은 시험되지 않음 (그래픽 드라이버 확인)' }
    if ($vramDev) { $res.Notes += 'VRAM 검사 도구가 그래픽카드가 아닌 내장 그래픽(또는 소프트웨어 장치)을 검사함 — 그래픽카드 Vulkan 드라이버 확인' }
    if ($events.ContainsKey('RAMFAIL')) { $res.Notes += 'RAM 검사가 메모리를 확보하지 못해 RAM 단계는 시험되지 않음 (다른 프로그램을 닫고 다시)' }
    if ($thr.ContainsKey('HWSLOW') -or $thr.ContainsKey('PBRAKE')) { $res.Notes += '그래픽카드 하드웨어 감속 신호 (전원 공급 불안정 또는 과열)' }
    if ($thr.ContainsKey('HWTHERM') -or $thr.ContainsKey('SWTHERM')) { $res.Notes += '그래픽카드 온도 제한 동작' }
    $cpuSet = @($(if ($byStage.ContainsKey('cpu')) { $byStage['cpu'].ToArray() }) | Where-Object { $null -ne $_ -and (& $num $_['CpuPct']) -ge 80 })
    $perf = @($cpuSet | ForEach-Object { & $num $_['CpuPerfPct'] } | Where-Object { $null -ne $_ -and $_ -gt 0 })
    # 한 번 순간 하락은 무시 — 부하 측정 5번 이상 중 max(5번, 20%) 이상 60% 아래일 때만 (기록 한 줄 = 측정 한 번, 간격은 1초보다 김 — 초로 표시하지 않음)
    $lowPerf = @($perf | Where-Object { $_ -lt 60 }); $clockNote = $false
    if ($perf.Count -ge 5 -and $lowPerf.Count -ge [math]::Max(5, [math]::Ceiling($perf.Count * 0.2))) {   # int-ok: 정수 개수 비교
        $clockNote = $true; $res.Notes += "CPU 부하 중 측정 $($lowPerf.Count)번에서 클럭이 60% 아래 (최저 $([int]($lowPerf | Measure-Object -Minimum).Minimum)%) (과열·전력 제한)"
    }
    $noteText = $(if ($res.Notes.Count) { ' ' + (($res.Notes | ForEach-Object { "[$_]" }) -join ' ') } else { '' })

    # GPU 도구가 돌지 않았다면 GPU 가 들어간 단계는 실제 부하 기준으로 다시 해석 (GPU 단독 → 대기, 전체·출렁임 → CPU 단독)
    # 그래픽카드가 아닌 장치를 검사했거나 도구가 일찍(끝나기 30줄 이상 전에) 끝났어도 같음 — 꺼지기 직전에 끝난 것은 꺼짐과 함께 생긴 일일 수 있어 그대로
    # (그래픽카드 연결 끊김(GPULOST)으로 끝났으면 그래픽카드 쪽 근거이므로 대기로 바꾸지 않음)
    $effStage = $res.LastStage
    $gpuIdle = ($gpuFail -or $vramDev -or ($gpuStop -and -not $gpuLost -and $null -ne $stopRow -and ($rows.Count - $stopRow) -ge 30))
    if ($gpuIdle) { if ($effStage -eq 'gpu') { $effStage = 'idle' } elseif ($effStage -in 'full', 'pulse') { $effStage = 'cpu' } }
    if ($events.ContainsKey('RAMFAIL') -and $effStage -eq 'ram') { $effStage = 'idle' }   # RAM 검사가 돌지 않았으면 RAM 단계는 사실상 대기
    # 직접 설정에서 RAM 검사만 돌던 중 꺼짐 → RAM 단계처럼 (RAM 검사 v2 는 모든 코어를 써서 CPU 사용률만 보면 '고부하' 로 보임)
    if ($effStage -eq 'manual' -and $ramTail -and -not $stress) { $effStage = 'ram' }
    if (-not $stopped) {
        $res.Abrupt = $true; $res.Level = 'bad'
        $stName = $(if ($res.LastStage -and $stageNames.ContainsKey($res.LastStage)) { $stageNames[$res.LastStage] } else { '' })
        $state = "마지막 기록 $(([string]$res.End).Replace('T', ' ')) · 부하 $([int]$lastLoad)% · GPU $(if ($null -ne $lastTemp) { "$lastTemp °C" } else { '온도 미상' })$(if ($null -ne $lastPow) { " · $lastPow W" })"
        if ($stName) { $state = "[$stName 단계] " + $state }
        if ($null -ne $lastTemp -and $lastTemp -ge 88) {
            $res.Cause = 'THERMAL'; $res.Title = '블랙박스: 고온 상태에서 기록이 끊김 (과열 의심)'
            $res.Detail = "$state. 꺼지기 직전 그래픽카드 온도가 매우 높았습니다. 쿨링(팬·먼지·써멀)을 먼저 점검하세요."
        } elseif ($effStage -eq 'pulse') {
            $res.Cause = 'PSU'; $res.Title = '블랙박스: 전력 출렁임 단계에서 꺼짐 (파워 품질·노후 의심)'
            $res.Detail = "$state. 부하가 급하게 바뀌는 순간을 파워가 버티지 못했습니다. 용량이 충분해도 노후·저품질 파워에서 흔한 패턴입니다. 파워 교체 1순위."
        } elseif ($effStage -eq 'full') {
            $res.Cause = 'PSU'; $res.Title = '블랙박스: 전체 부하 단계에서 꺼짐 (파워 용량 부족 의심)'
            $res.Detail = "$state. CPU·GPU 를 각각 돌릴 때는 버텼지만 함께 돌리자 꺼졌습니다. 파워 용량 부족·노후가 가장 유력합니다."
        } elseif ($effStage -eq 'gpu') {
            $res.Cause = 'GPU_HW'; $res.Title = '블랙박스: GPU 단독 부하에서 꺼짐 (그래픽카드·보조전원 의심)'
            $res.Detail = "$state. 그래픽카드만 부하를 받았을 때 꺼졌습니다. 그래픽카드 자체 또는 보조전원 케이블·파워의 PCIe 출력이 의심됩니다."
        } elseif ($effStage -eq 'cpu') {
            $res.Cause = 'CPU_OC'; $res.Title = '블랙박스: CPU 단독 부하에서 꺼짐 (CPU·메인보드 전원부 의심)'
            $res.Detail = "$state. CPU 만 부하를 받았을 때 꺼졌습니다. CPU 보조전원(4+4핀), 메인보드 전원부, CPU 쿨러 장착, 오버클럭 설정을 확인하세요."
        } elseif ($effStage -eq 'ram') {
            $res.Cause = 'RAM'; $res.Title = '블랙박스: RAM 검사 중 꺼짐 (RAM·메인보드 의심)'
            $res.Detail = "$state. 메모리를 집중적으로 쓰는 중에 꺼졌습니다. XMP/EXPO 를 끄고, RAM 을 한 개씩 꽂아 다시 시험하세요."
        } elseif ($effStage -eq 'idle') {
            $res.Cause = 'PSU'; $res.Title = '블랙박스: 대기 중에 꺼짐 (전원 연결·메인보드 의심)'
            $res.Detail = "$state. 부하가 없는데 꺼졌습니다. 전원 케이블·멀티탭, 파워, 메인보드 순서로 의심됩니다."
        } elseif ($lastLoad -ge 70 -or $stress) {
            $res.Cause = 'PSU'; $res.Title = '블랙박스: 고부하 중 기록이 끊김 (파워 의심)'
            $res.Detail = "$state. 온도는 정상인데 부하가 걸린 상태에서 갑자기 꺼졌습니다. 전형적인 파워(PSU) 용량 부족·노후 패턴입니다."
        } else {
            $res.Cause = 'PSU'; $res.Title = '블랙박스: 낮은 부하에서 기록이 끊김'
            $res.Detail = "$state. 부하와 무관하게 꺼졌습니다. 전원 케이블·멀티탭·파워, 메인보드, RAM 순서로 의심됩니다."
        }
        if ($evText) { $res.Detail += " 직전 오류: $evText." }
        $res.Detail += $noteText
        # 꺼지기 전에 메모리 검사 오류가 나왔다면 그것이 더 직접적인 근거 — 원인과 제목을 함께 바꿈 (제목·원인 불일치 방지)
        if ($res.CpuErrors -gt 0 -and $res.RamErrors -le 0) {
            $res.Cause = 'CPU_OC'; $res.Title = "블랙박스: CPU 연산 오류 $($res.CpuErrors) 건 뒤 꺼짐 (CPU 불안정 의심)"
        } elseif ($res.RamErrors -gt 0) {
            $res.Cause = 'RAM'; $res.Title = "블랙박스: RAM 검사 오류 $($res.RamErrors) 건 뒤 꺼짐 (RAM 불량 의심)"
        } elseif ($res.GpuTestErrors -gt 0 -and $vramDev) {
            # 내장 그래픽(시스템 RAM 을 씀)·소프트웨어 장치를 검사하다 나온 오류 — 그래픽카드가 아니라 시스템 RAM 쪽 근거
            $res.Cause = 'RAM'; $res.Title = "블랙박스: 내장 그래픽 메모리 검사 오류 $($res.GpuTestErrors) 건 뒤 꺼짐 (시스템 RAM 의심)"
        } elseif ($res.GpuTestErrors -gt 0) {
            $res.Cause = 'GPU_HW'; $res.Title = "블랙박스: VRAM 검사 오류 $($res.GpuTestErrors) 건 뒤 꺼짐 (그래픽카드 불량 의심)"
        } elseif ($gpuLost -and -not $vramDev) {
            $res.Cause = 'GPU_HW'; $res.Title = '블랙박스: 그래픽카드 연결 끊김 뒤 꺼짐 (그래픽카드·보조전원 의심)'
        }
    } elseif ($events.ContainsKey('OVERHEAT_STOP')) {
        $res.Level = 'bad'; $res.Cause = 'THERMAL'; $res.Title = '블랙박스: 과열 보호로 테스트 중지 (과열 의심)'
        $res.Detail = "테스트 중 그래픽카드 온도가 95°C 이상으로 이어져 하드웨어 보호를 위해 부하를 멈췄습니다 (최고 $(if ($null -ne $res.MaxGpuTempC) { "$($res.MaxGpuTempC) °C" } else { '-' })). 팬·먼지·써멀을 점검한 뒤 다시 시험하세요.$noteText"
    } elseif ($vramDev -and $vramBad) {
        # 그래픽카드 대신 내장 그래픽·소프트웨어 장치를 검사하다 나온 오류 — 이 장치는 시스템 RAM 을 그래픽 메모리로 씀 (그래픽카드 A/S 대상 아님)
        $res.Level = 'bad'; $res.Cause = 'RAM'
        $res.Title = $(if ($res.GpuTestErrors -gt 0) { "블랙박스: 내장 그래픽 메모리 검사에서 오류 $($res.GpuTestErrors) 건 (시스템 RAM 의심)" } else { '블랙박스: 내장 그래픽 메모리 검사에서 오류 발견 (시스템 RAM 의심)' })
        $res.Detail = "VRAM 검사 도구가 그래픽카드 대신 내장 그래픽(또는 소프트웨어 장치)을 검사했고, 이 장치는 시스템 RAM 을 그래픽 메모리로 씁니다. RAM·XMP/EXPO 불안정이 의심됩니다 — XMP/EXPO 를 끄고 RAM 검사로 다시 확인하세요. 그래픽카드 자체는 검사되지 않았습니다.$noteText"
    } elseif (-not $vramDev -and ($vramBad -or $gpuLost)) {
        $res.Level = 'bad'; $res.Cause = 'GPU_HW'
        $res.Title = $(if ($res.GpuTestErrors -gt 0) { "블랙박스: VRAM 검사에서 오류 $($res.GpuTestErrors) 건" } elseif ($events.ContainsKey('VRAMERR')) { '블랙박스: VRAM 검사에서 오류 발견 (ERRORS FOUND)' } else { '블랙박스: VRAM 검사 중 그래픽카드 연결 끊김 (ERROR_DEVICE_LOST)' })
        $res.Detail = "그래픽카드 메모리 검사(memtest_vulkan)에서 오류가 나왔습니다. 오버클럭을 끄고 다시 시험해도 나오면 그래픽카드 A/S 대상입니다.$noteText"
    } elseif ($res.RamErrors -gt 0) {
        $res.Level = 'bad'; $res.Cause = 'RAM'; $res.Title = "블랙박스: RAM 검사에서 오류 $($res.RamErrors) 건"
        $res.Detail = "Windows 안에서 메모리에 쓴 값과 다시 읽은 값이 달랐습니다 (메모리 오류 확인 — RAM 불량 또는 XMP/EXPO·메모리 컨트롤러 불안정). XMP/EXPO 를 끄고 다시 시험하세요 — 그래도 오류가 나오면 RAM 을 한 개씩 꽂아 불량 모듈을 찾으세요.$noteText"
    } elseif ($hwEvKeys.Count -or $psuSig) {
        $res.Level = 'warn'; $res.Title = "블랙박스: 테스트 중 오류 기록 ($([math]::Round($res.Minutes)) 분)"
        $res.Detail = "꺼지지는 않았지만 테스트 중 이상 신호가 기록되었습니다$(if ($hwEvText) { ": $hwEvText" })."
        if ($hwEvText -match 'Xid|TDR|NVIDIA|AMD|INTEL') { $res.Cause = 'GPU_HW' } elseif ($hwEvText -match 'WHEA|CPUERR') { $res.Cause = 'CPU_OC' } elseif ($hwEvText) { $res.Cause = 'DISK' } else { $res.Cause = 'PSU' }
        $res.Detail += $noteText
    } else {
        $res.Level = 'ok'
        $done = @($order | Where-Object { $_ -in 'idle', 'cpu', 'ram', 'gpu', 'full', 'pulse' }).Count
        if ($gpuFail -or $ramFail -or $gpuStop -or $vramDev) { $done = 0 }   # 시험되지 않은 단계가 있으면 '전 단계 통과' 아님
        $res.Title = $(if ($done -ge 6) { "블랙박스: 단계별 정밀 테스트 전 단계 통과 ($([math]::Round($res.Minutes)) 분)" } else { "블랙박스: 테스트 $([math]::Round($res.Minutes)) 분 동안 이상 없음" })
        $res.Detail = "최고 GPU $(if ($null -ne $res.MaxGpuTempC) { "$($res.MaxGpuTempC) °C" } else { '-' }) · CPU 최고 $(if ($null -ne $res.MaxCpuPct) { "$($res.MaxCpuPct)%" } else { '-' }).$noteText"
        # 지속된 온도 제한·클럭 하락은 과열 경고, 도구·기록 문제(GPU 도구 시작 실패·RAM 확보 실패·기록 오류)는 원인 없는 경고,
        # 그 밖의 참고 메모(한 번 순간 감속 신호 등)만 있으면 '이상 없음' 그대로 (GPU 상시 기록 분석과 같게, 파워로 넘겨짚지 않음)
        # 경고가 되면 제목도 '이상 없음·전 단계 통과' 대신 경고 내용으로 (통과 확인서·이전 실패 해결 처리는 Level ok 만)
        if ($thermSig -or $clockNote) { $res.Level = 'warn'; $res.Cause = 'THERMAL'; $res.Title = "블랙박스: 테스트 중 온도 제한·클럭 하락 ($([math]::Round($res.Minutes)) 분)" }
        elseif ($gpuFail -or $ramFail -or $gpuStop -or $vramDev -or $events.ContainsKey('LOGERR')) { $res.Level = 'warn'; $res.Cause = ''; $res.Title = "블랙박스: 일부 단계를 확인하지 못함 ($([math]::Round($res.Minutes)) 분)" }
    }
    return $res
}

function Get-BlackboxDirMemoryPath { return (Join-Path $script:WorkDir 'blackbox-dirs.txt') }
function Get-BlackboxDirMemory {
    $p = Get-BlackboxDirMemoryPath
    if (-not (Test-Path -LiteralPath $p)) { return @() }
    try { return @(Get-Content -Encoding UTF8 $p | Where-Object { $_.Trim() }) } catch { return @() }
}
function Add-BlackboxDirMemory([string]$Dir) {
    # 기록한 폴더를 기억해 두었다가 검사할 때 찾아 봄 (최근 10개)
    try {
        $l = @(@($Dir) + @(Get-BlackboxDirMemory | Where-Object { $_ -ne $Dir }) | Select-Object -First 10)
        New-Item -ItemType Directory -Force -Path $script:WorkDir | Out-Null
        [IO.File]::WriteAllLines((Get-BlackboxDirMemoryPath), [string[]]$l, (New-Object System.Text.UTF8Encoding($true)))
    } catch { Write-PCLog "blackbox dir memory: $($_.Exception.Message)" }
}
function Test-BlackboxFileForPc([string]$FileName, [string]$PcName) {
    # 파일 이름 PCCheck_blackbox_<PC 이름>_<날짜>_<시각>.csv 의 PC 이름이 이 PC(또는 -HideName 코드)인지.
    # 매장 USB 를 여러 PC 에 쓰면 다른 PC 의 '갑자기 꺼짐' 기록이 이 PC 진단에 섞이던 문제 방지. 이름이 없는 옛 형식·PC 이름을 모르면 포함
    if (-not $PcName) { return $true }
    $m = [regex]::Match($FileName, '^PCCheck_(?:blackbox|nvlog)_(.+)_\d{8}_\d{6}\.csv$', 'IgnoreCase')
    if (-not $m.Success) { return $true }
    $n = $m.Groups[1].Value
    return ($n -ieq $PcName -or $n -ieq (Get-AnonName $PcName))
}
function Get-BlackboxSearchDirs {
    # USB·바탕화면·기억한 폴더의 PCCheck_blackbox (블랙박스·GPU 상시 기록을 찾는 곳)
    $dirs = @()
    $roots = @()
    if ($null -ne $script:BlackboxSearchRoots) { $roots = @($script:BlackboxSearchRoots) }
    else { $roots = @(Get-UsbDriveRoots) }
    foreach ($r in $roots) {
        $dirs += (Join-Path $r 'PCCheck_blackbox')
        # '찾아보기'로 USB 안의 폴더를 고른 경우 (E:\폴더\PCCheck_blackbox) — 재부팅으로 기억이 지워져도 찾도록 한 단계 아래까지
        try { $dirs += @(Get-ChildItem -LiteralPath $r -Directory -ErrorAction Stop | ForEach-Object { Join-Path $_.FullName 'PCCheck_blackbox' }) } catch {}
    }
    $desk = [Environment]::GetFolderPath('Desktop'); if ($desk) { $dirs += (Join-Path $desk 'PCCheck_blackbox') }
    $dirs += @(Get-BlackboxDirMemory)   # '찾아보기'로 직접 고른 폴더
    return @($dirs | Where-Object { $_ } | Sort-Object -Unique)
}
function Find-BlackboxFiles([int]$Days = 30, [string]$PcName = $env:COMPUTERNAME) {
    # USB·바탕화면에서 최근 블랙박스 기록 찾기
    $since = (Get-Date).AddDays(-$Days)
    $files = @(Get-BlackboxSearchDirs | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | ForEach-Object { Get-ChildItem -LiteralPath $_ -Filter 'PCCheck_blackbox_*.csv' -ErrorAction SilentlyContinue } | Where-Object { $_.LastWriteTime -ge $since -and (Test-BlackboxFileForPc $_.Name $PcName) } | Sort-Object LastWriteTime -Descending | Select-Object -First 5)
    return @($files | ForEach-Object { try { Read-BlackboxAnalysis $_.FullName } catch {} })
}

function Show-BlackboxDialog {
    # 정밀 검사 창: 어떤 테스트든 1초마다 상태를 기록(블랙박스). Preset: auto=단계별 자동, vram=VRAM 단독, record=부하 없이 기록만(OCCT 등 외부 도구용)
    param([switch]$SmokeTest, [double]$SimScale = 1.0, [ValidateSet('auto', 'vram', 'record')][string]$Preset = 'auto', [switch]$AutoStart, [string]$ExternalPath)
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    $s = $SimScale
    $font = New-Object Drawing.Font('Malgun Gothic', (10 * $s)); $bold = New-Object Drawing.Font('Malgun Gothic', (10.5 * $s), [Drawing.FontStyle]::Bold)
    $f = New-Object Windows.Forms.Form
    $f.Text = '정밀 검사 (자동 기록)'; $f.Font = $font; $f.StartPosition = 'CenterParent'; $f.FormBorderStyle = 'FixedDialog'; $f.MaximizeBox = $false; $f.MinimizeBox = $false
    $f.AutoScaleMode = 'None'; $f.ClientSize = New-Object Drawing.Size([int](560 * $s), [int](478 * $s))
    $u = { param([double]$v) [int][math]::Round($v * $s) }
    $mk = { param($type, $text, $x, $y, $w, $h) $c = New-Object $type; $c.Text = $text; $c.SetBounds((& $u $x), (& $u $y), (& $u $w), (& $u $h)); $f.Controls.Add($c); $c }
    $def = Get-BlackboxDefaultDir
    $note = & $mk Windows.Forms.Label '모든 정밀 검사는 1초마다 USB(없으면 바탕화면)에 기록됩니다. 테스트 중 PC 가 꺼지면 다시 켠 뒤 이 프로그램으로 검사하면 기록을 자동으로 분석합니다.' 16 12 528 42
    $note.ForeColor = [Drawing.Color]::DimGray
    $dirLbl = & $mk Windows.Forms.Label '저장 위치' 16 66 90 22
    $dirBox = & $mk Windows.Forms.TextBox $def.Dir 108 63 330 26
    $browse = & $mk Windows.Forms.Button '찾아보기' 446 61 98 30
    $warn = & $mk Windows.Forms.Label $(if ($def.Removable) { 'USB 가 선택되었습니다.' } else { '(주의) USB 가 없습니다. 노하드라면 USB 를 꽂고 다시 여세요.' }) 108 94 436 22
    $warn.ForeColor = $(if ($def.Removable) { [Drawing.Color]::SeaGreen } else { [Drawing.Color]::DarkOrange })
    $autoR = & $mk Windows.Forms.RadioButton '단계별 자동 정밀 테스트 (권장)' 16 124 300 26
    # 시간 선택: 표준(제조사 권장 최소 시간) · 빠른(매장 1차 점검, 권장 미달) · 장시간(OCCT 인증 기준 1시간 부하)
    $lenBox = & $mk Windows.Forms.ComboBox '' 324 123 220 26
    $lenBox.DropDownStyle = 'DropDownList'
    foreach ($o in @("표준 (약 $(Get-PlanMinutes (Get-TestPlan 0))분)", "빠른 (약 $(Get-PlanMinutes (Get-TestPlan 1))분)", "장시간 (약 $(Get-PlanMinutes (Get-TestPlan 2))분)")) { [void]$lenBox.Items.Add((Tr $o)) }
    $lenBox.SelectedIndex = 0
    $autoTip = & $mk Windows.Forms.Label '대기 → CPU → RAM 검사 → GPU·VRAM → 전체 부하 → 전력 출렁임 순서로 자동 진행. 꺼진 단계로 원인을 좁힙니다.' 34 150 510 42
    $autoTip.ForeColor = [Drawing.Color]::DimGray
    $manR = & $mk Windows.Forms.RadioButton '직접 설정' 16 196 528 26
    $cpuChk = & $mk Windows.Forms.CheckBox 'CPU 부하 걸기 (모든 코어 100%)' 34 222 510 26
    $gpuChk = & $mk Windows.Forms.CheckBox 'GPU·VRAM 부하 걸기 (memtest_vulkan 창이 열림)' 34 248 510 26
    $ramChk = & $mk Windows.Forms.CheckBox 'RAM 검사 (Windows 안에서, 재부팅 없음)' 34 274 510 26
    $autoR.Checked = $true; $cpuChk.Checked = $true; $gpuChk.Checked = $true
    foreach ($c in $cpuChk, $gpuChk, $ramChk) { $c.Enabled = $false }
    $live = & $mk Windows.Forms.Label '대기 중' 16 310 528 92
    $live.Font = $bold
    $startB = & $mk Windows.Forms.Button '테스트 시작' 16 416 170 44
    $stopB = & $mk Windows.Forms.Button '중지' 196 416 170 44
    $anaB = & $mk Windows.Forms.Button '기록 파일 분석' 376 416 168 44
    $stopB.Enabled = $false
    $st = @{ Box = $null; Cpu = $null; Gpu = $null; Ram = $false; Start = $null; Auto = $false; GpuFailed = $false; Hot = 0; Plan = $script:StagePlan; PresetPlan = $null; Hold = 0.0 }
    if ($Preset -ne 'auto') {
        # VRAM 단독: 정해진 시간 동안 memtest_vulkan 만 (권장 시간), 기록만: 부하 없이 상태 기록 (OCCT 같은 외부 테스트용)
        $manR.Checked = $true; $cpuChk.Checked = $false; $ramChk.Checked = $false; $gpuChk.Checked = ($Preset -eq 'vram')
        foreach ($c in $cpuChk, $gpuChk, $ramChk) { $c.Enabled = $true }; $lenBox.Enabled = $false
        if ($Preset -eq 'vram') { $st.PresetPlan = Get-VramPlan; $live.Text = "VRAM 단독 검사 (memtest_vulkan, 약 $([int]((Get-VramPlan)[0].Sec / 60)) 분)" }
        elseif ($ExternalPath) { $live.Text = "$([IO.Path]::GetFileNameWithoutExtension($ExternalPath)) 을(를) 실행하고 기록합니다. 테스트가 끝나 프로그램을 닫으면 기록도 자동으로 끝납니다 (OCCT 안정성 인증 기준은 1시간 이상)." }
        else { $live.Text = "기록만 합니다 (부하 없음). OCCT 에서 테스트를 실행하세요 — 'Power' 중 꺼지면 파워, 'VRAM' 오류면 그래픽카드 문제. OCCT 안정성 인증 기준은 1시간 이상입니다. 끝나면 중지를 누르세요." }
    }
    $t = New-Object Windows.Forms.Timer; $t.Interval = 1000
    $setLoad = {
        param([bool]$cpu, [bool]$gpu, [bool]$ram)
        if ($cpu) { if (-not $st.Cpu) { $st.Cpu = Start-CpuStress }; $st.Cpu.Sync.Pause = $false } elseif ($st.Cpu) { $st.Cpu.Sync.Pause = $true }
        if ($gpu -and -not $st.Gpu -and -not $st.GpuFailed) {
            try {
                # 검사 장치 확인용 그래픽 장치 목록은 도구를 띄우기 전에 (기록기가 시작 줄을 먼저 읽어도 확인할 수 있게)
                $gl = $null; if ($st.Box) { $st.Box.Sync.VideoIds = @(Get-VideoControllerIds); $gl = Get-GpuLogPath $st.Box.Path; $st.Box.Sync.GpuLog = $gl }; $st.Gpu = Start-GpuLoad -LogPath $gl
                # GPUSTART = VRAM 판정을 대소문자 구분으로 읽는 새 형식 기록 (예전 기록의 VRAMPASS 는 믿지 않음)
                if ($st.Box -and $st.Gpu -and $st.Box.Sync.GpuSeen -notmatch 'GPUSTART') { Add-BlackboxEvent $st.Box.Sync 'GPUSTART'; $st.Box.Sync.GpuSeen += ' GPUSTART' }
            }
            catch {
                # 다운로드·실행 실패: 기록에 남겨 'GPU 단계 미시험'으로 판정되게 함 (조용히 통과 처리 방지)
                Write-PCLog "gpu load: $($_.Exception.Message)"; $st.Gpu = $null; $st.GpuFailed = $true
                if ($st.Box -and $st.Box.Sync.GpuSeen -notmatch 'GPUFAIL') { Add-BlackboxEvent $st.Box.Sync 'GPUFAIL'; $st.Box.Sync.GpuSeen += ' GPUFAIL' }
            }
        }
        if (-not $gpu -and $st.Gpu) { Stop-GpuLoad $st.Gpu; $st.Gpu = $null }
        if ($ram -and -not $st.Ram) {
            try { Start-RamTest; $st.Ram = $true; $st.RamStart = Get-Date }
            catch { Write-PCLog "ram test: $($_.Exception.Message)"; if ($st.Box -and $st.Box.Sync.GpuSeen -notmatch 'RAMFAIL') { Add-BlackboxEvent $st.Box.Sync 'RAMFAIL'; $st.Box.Sync.GpuSeen += ' RAMFAIL' } }
        }
        if (-not $ram -and $st.Ram) { Stop-RamTest; $st.Ram = $false }
        if ($st.Box) { $st.Box.Sync.CpuStress = $cpu; $st.Box.Sync.GpuStress = [bool]$st.Gpu }
    }
    $stopAll = {
        $t.Stop()
        if ($st.Cpu) { Stop-CpuStress $st.Cpu; $st.Cpu = $null }
        if ($st.Gpu) { Stop-GpuLoad $st.Gpu; $st.Gpu = $null }
        if ($st.Ram) { Stop-RamTest; $st.Ram = $false }
        if ($st.Box) { Stop-Blackbox $st.Box; $st.Box = $null }
        $startB.Enabled = $true; $stopB.Enabled = $false; $autoR.Enabled = $true; $manR.Enabled = $true; $lenBox.Enabled = $autoR.Checked
        foreach ($c in $cpuChk, $gpuChk, $ramChk) { $c.Enabled = $manR.Checked }
    }
    $manR.Add_CheckedChanged({ foreach ($c in $cpuChk, $gpuChk, $ramChk) { $c.Enabled = $manR.Checked }; $lenBox.Enabled = -not $manR.Checked })
    $t.Add_Tick({
        try {
            if (-not $st.Box) { return }
            $sy = $st.Box.Sync; $l = $sy.Last
            $el = ((Get-Date) - $st.Start).TotalSeconds
            if ($st.Gpu -and (Test-GpuLoadExited $st.Gpu)) {
                # VRAM 검사 도구는 스스로 끝나지 않음 — 테스트 중에 끝났으면 시작 전이면 시작 실패, 시작 뒤면 중간 종료로 기록하고 다시 띄우지 않음
                # (그 뒤 GPU 단계는 시험되지 않은 것으로 판정 — 조용히 통과 처리 방지)
                $code = $null; try { $code = $st.Gpu.ExitCode } catch {}
                $gs = Get-GpuLoadStatus $sy.GpuLog; $gk = $(if ($gs.Testing) { 'GPUSTOP' } else { 'GPUFAIL' })
                Write-PCLog "gpu load exited during the test: code $code ($gk)"
                if ($sy.GpuSeen -notmatch "\b$gk\b") { Add-BlackboxEvent $sy $gk; $sy.GpuSeen += " $gk" }
                Stop-GpuLoad $st.Gpu; $st.Gpu = $null; $st.GpuFailed = $true; $sy.GpuStress = $false
            }
            if ($l -and (Test-OverheatGuard $st $l.GpuTempC)) {
                # 하드웨어 보호: 부하를 즉시 멈추고 기록에 남김
                Add-BlackboxEvent $sy 'OVERHEAT_STOP'; Start-Sleep -Milliseconds 1500
                $p = $sy.Path; & $stopAll
                $live.Text = (Tr "과열 보호: 그래픽카드 $($l.GpuTempC) °C 가 이어져 테스트를 멈췄습니다. 쿨링을 점검하세요.") + "`n" + $p
                [void][Windows.Forms.MessageBox]::Show($f, (Tr "과열 보호: 그래픽카드 $($l.GpuTempC) °C 가 이어져 테스트를 멈췄습니다. 쿨링을 점검하세요."), (Tr $script:AppName), 'OK', 'Warning')
                return
            }
            $head = ''
            if ($st.Auto) {
                # RAM 검사 반복 횟수가 권장(MemTest86 4회)에 못 미치면 RAM 단계를 늘림 (최대치까지)
                if ($st.Ram -and $sy.GpuSeen -notmatch 'RAMFAIL') { $st.Hold = Get-StageHold $st.Plan $el $st.Hold ([long](Get-RamTestState).Passes) }
                $el = $el - $st.Hold
                $g = Get-StageAt $st.Plan $el
                if ($g.Done) {
                    $p = $sy.Path; & $stopAll
                    # 끝나자마자 기록을 분석해 결과를 바로 보여 줌 (다시 검사하지 않아도 판정 확인)
                    $msg = Get-BlackboxDoneText $p
                    $live.Text = (Tr $msg) + "`n" + $p
                    if (-not $SmokeTest) { [void][Windows.Forms.MessageBox]::Show($f, (Tr $msg), (Tr $script:AppName), 'OK', 'Information') }
                    return
                }
                $sy.Stage = $g.Key
                & $setLoad $g.Cpu $g.Gpu $g.Ram
                $head = "단계 $($g.Index + 1)/$($g.Count) · $($g.Name) · 남은 $([math]::Ceiling($g.Remaining / 60)) 분 (전체 $([int]($el / 60))/$([int]($g.TotalSec / 60)) 분) · $(Get-EtaText ($g.TotalSec - $el))"
            } elseif ($st.Ext) {
                # 외부 테스트(OCCT 등)를 닫으면 기록을 마치고 결과를 바로 보여 줌
                if (Test-ExternalTestDone $st @(Get-RunningNames $st.Ext.Names) (Get-Date)) {
                    $p = $sy.Path; & $stopAll
                    $msg = Get-BlackboxDoneText $p
                    $live.Text = (Tr "$($st.Ext.Name) 이(가) 끝나 기록을 마쳤습니다.") + "`n" + (Tr $msg) + "`n" + $p
                    if (-not $SmokeTest) { [void][Windows.Forms.MessageBox]::Show($f, (Tr $msg), (Tr $script:AppName), 'OK', 'Information') }
                    return
                }
                $head = "$($st.Ext.Name) 실행 중 · 기록 $([int]($el / 60)) 분 · $($sy.Rows) 줄$(if (-not $st.ExtSeen) { ' (시작 기다리는 중)' })"
            } else { $head = "기록 중 · $([int]($el / 60)) 분 · $($sy.Rows) 줄" }
            $txt = $head
            if ($l) { $txt += "`nCPU $($l.CpuPct)%$(if ($null -ne $l.CpuPerfPct) { " (클럭 $($l.CpuPerfPct)%)" }) · GPU $(if ($null -ne $l.GpuTempC) { "$($l.GpuTempC) °C" } else { '-' })$(if ($null -ne $l.GpuPowerW) { " $($l.GpuPowerW) W" })$(if ($l.GpuThrottle) { " [$($l.GpuThrottle)]" })" }
            $rt = Get-RamTestState
            # RAM 검사 1회 반복이 끝날 때마다 기록 (권장 반복 횟수를 채웠는지 나중에 확인)
            if ($st.Box -and [long]$rt.Passes -gt [long]$st.RamPassSeen) { for ($q = [long]$st.RamPassSeen; $q -lt [long]$rt.Passes; $q++) { Add-BlackboxEvent $st.Box.Sync 'RAMPASS' }; $st.RamPassSeen = [long]$rt.Passes }
            $ce = Get-CpuStressErrors $st.Cpu
            if ($st.Box -and $ce -gt [long]$st.CpuErrSeen) { Add-BlackboxEvent $st.Box.Sync 'CPUERR'; $st.CpuErrSeen = $ce }
            if ($st.Ram -and $st.Box -and $st.Box.Sync.GpuSeen -notmatch 'RAMFAIL' -and (Test-RamTestStalled $rt ((Get-Date) - $st.RamStart).TotalSeconds)) { Add-BlackboxEvent $st.Box.Sync 'RAMFAIL'; $st.Box.Sync.GpuSeen += ' RAMFAIL' }
            if ([long]$rt.Errors -gt 0 -and [long]$rt.Errors -ge 2 * [long]$st.RamErrSeen -and [long]$rt.Errors -ne [long]$st.RamErrSeen) {
                # 오류 표본(스레드·블록·순번·패턴·기대값·읽은 값)은 로그에 — 1·2·4·8… 건째에만 남겨 로그가 넘치지 않게
                Write-PCLog "ram test errors $($rt.Errors) bits $($rt.FailMask) first $($rt.FirstErrorSec)s: $(@($rt.Samples) -join ' | ')"; $st.RamErrSeen = [long]$rt.Errors
            }
            if ($rt.RegionMB -gt 0) { $txt += " · RAM 검사 $([math]::Round($rt.RegionMB / 1024.0, 1)) GB · $($rt.Threads) 스레드 · 반복 $($rt.Passes) 회 · 오류 $($rt.Errors) 건$(if ($rt.FailMask) { " (오류 비트 $($rt.FailMask))" })" }
            if ($ce -gt 0) { $txt += " · CPU 연산 오류 $ce 건" }
            if ($sy.Events) { $txt += " · 오류 $($sy.Events) 건" }
            $txt += Get-BlackboxWarnText $sy
            $live.Text = (Tr $txt) + "`n" + $sy.Path
            if ($sy.Error) { $live.Text = Tr "기록 오류: $($sy.Error)"; & $stopAll }
        } catch { Write-PCLog "blackbox tick: $($_.Exception.Message)" }
    })
    $browse.Add_Click({ $d = New-Object Windows.Forms.FolderBrowserDialog; if ($d.ShowDialog($f) -eq 'OK') { $dirBox.Text = Join-Path $d.SelectedPath 'PCCheck_blackbox' } })
    $startB.Add_Click({
        # GPU 도구를 준비하는 동안(DoEvents) 다시 눌러 기록기가 둘 생기지 않도록 먼저 막음
        if ($st.Box -or -not $startB.Enabled) { return }
        $startB.Enabled = $false
        try {
            # VRAM 단독 설정을 그대로 두었으면 정해진 시간 테스트로 (바꿨으면 직접 설정대로)
            $useVram = ($st.PresetPlan -and $manR.Checked -and $gpuChk.Checked -and -not $cpuChk.Checked -and -not $ramChk.Checked)
            $st.Auto = ($autoR.Checked -or $useVram); $st.GpuFailed = $false; $st.Hot = 0; $st.CpuErrSeen = 0; $st.RamErrSeen = 0; $st.Hold = 0.0
            $st.Plan = $(if ($useVram) { $st.PresetPlan } else { Get-TestPlan $lenBox.SelectedIndex }); $st.RamPassSeen = [long](Get-RamTestState).Passes
            if ($st.Auto -or $gpuChk.Checked) {
                # GPU 부하 도구를 미리 준비 (노하드는 재부팅마다 지워지므로 매번 받음). 실패하면 바로 알림
                $live.Text = Tr 'GPU 부하 도구 준비 중...'; [Windows.Forms.Application]::DoEvents()
                try { [void](Install-MemtestVulkan) }
                catch {
                    $st.GpuFailed = $true
                    [void][Windows.Forms.MessageBox]::Show($f, (Tr "GPU 부하 도구를 준비하지 못해 GPU 단계는 시험되지 않습니다 (인터넷 연결 확인).`n$($_.Exception.Message)"), (Tr $script:AppName), 'OK', 'Warning')
                }
            }
            $st.Box = Start-Blackbox -Dir $dirBox.Text
            if ($st.GpuFailed) { Add-BlackboxEvent $st.Box.Sync 'GPUFAIL'; $st.Box.Sync.GpuSeen = ' GPUFAIL' }
            if (-not $st.Auto) { & $setLoad $cpuChk.Checked $gpuChk.Checked $ramChk.Checked; $st.Box.Sync.Stage = $(if ($cpuChk.Checked -or $gpuChk.Checked -or $ramChk.Checked) { 'manual' } else { 'external' }) }
            # 기록만(외부 도구) + 이 PC 에 OCCT 바로가기가 있으면: 기록을 먼저 켠 뒤 실행 → 프로그램이 닫히면 기록 자동 종료
            $st.Ext = $null; $st.ExtSeen = $false; $st.ExtGoneAt = $null
            if ($ExternalPath -and $st.Box.Sync.Stage -eq 'external') {
                try { $st.Ext = Start-ExternalTest $ExternalPath; Add-BlackboxEvent $st.Box.Sync 'EXTSTART' }
                catch { Write-PCLog "external test: $($_.Exception.Message)"; [void][Windows.Forms.MessageBox]::Show($f, (Tr "테스트 프로그램을 실행하지 못했습니다. 직접 실행하세요 (기록은 계속됩니다).`n$($_.Exception.Message)"), (Tr $script:AppName), 'OK', 'Warning') }
            }
            $st.Start = Get-Date; $t.Start()
            $startB.Enabled = $false; $stopB.Enabled = $true; $autoR.Enabled = $false; $manR.Enabled = $false; $lenBox.Enabled = $false
            foreach ($c in $cpuChk, $gpuChk, $ramChk) { $c.Enabled = $false }
        } catch { & $stopAll; [void][Windows.Forms.MessageBox]::Show($f, (Tr "기록을 시작하지 못했습니다.`n$($_.Exception.Message)"), (Tr $script:AppName), 'OK', 'Error') }
    })
    $stopB.Add_Click({ $p = $st.Box.Path; & $stopAll; $live.Text = (Tr '기록을 마쳤습니다.') + "`n" + $p })
    $anaB.Add_Click({
        $o = New-Object Windows.Forms.OpenFileDialog; $o.Filter = 'PCCheck blackbox (*.csv)|PCCheck_blackbox_*.csv|CSV (*.csv)|*.csv'
        if (Test-Path -LiteralPath $dirBox.Text) { $o.InitialDirectory = $dirBox.Text }
        if ($o.ShowDialog($f) -eq 'OK') {
            try {
                $a = Read-BlackboxAnalysis $o.FileName
                $stg = (@($a.Stages) | ForEach-Object { "· $($_.Name): GPU 최고 $(if ($null -ne $_.MaxGpuTempC) { "$($_.MaxGpuTempC) °C" } else { '-' })$(if ($null -ne $_.MaxGpuPowerW) { " / $($_.MaxGpuPowerW) W" })" }) -join "`n"
                [void][Windows.Forms.MessageBox]::Show($f, (Tr "$($a.Title)`n`n$($a.Detail)$(if ($stg) { "`n`n$stg" })"), $a.File)
            } catch { [void][Windows.Forms.MessageBox]::Show($f, (Tr "분석하지 못했습니다.`n$($_.Exception.Message)"), (Tr $script:AppName)) }
        }
    })
    $f.Add_FormClosing({
        param($src, $e)
        # 32분 테스트 중 실수로 X 를 눌러 기록이 끝나 버리지 않도록 확인
        $msg = Get-BlackboxCloseQuestion $st
        if ($msg -and -not $SmokeTest -and [Windows.Forms.MessageBox]::Show($f, (Tr $msg), (Tr $script:AppName), 'YesNo', 'Question') -ne 'Yes') { $e.Cancel = $true; return }
        & $stopAll
    })
    if ($script:UiLang -eq 'en') { $f.Text = Tr $f.Text; foreach ($c in $f.Controls) { if ($c.Text) { $c.Text = Tr $c.Text } } }
    # 원클릭: 창이 뜨자마자 테스트 시작 (설정을 바꾸려면 중지 후 다시 시작)
    if ($AutoStart -and -not $SmokeTest) { $f.Add_Shown({ $startB.PerformClick() }) }
    if ($SmokeTest) {
        $f.CreateControl()
        $issues = @(Test-GuiLayout $f)
        $f.Dispose()
        return $issues
    }
    [void]$f.ShowDialog()
    $f.Dispose()
}

# =====================================================================
#  외부 도구 (평판 좋은 도구를 공식 출처에서 받아 실행)
# =====================================================================
$script:WorkDir = if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'PCCheck' } else { Join-Path ([IO.Path]::GetTempPath()) 'PCCheck' }

function Save-Download([string]$Url, [string]$Dest, [string]$Sha256) {
    Write-PCLog "download $Url"
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $tmp = "$Dest.part"
    $pp = $ProgressPreference; $ProgressPreference = 'SilentlyContinue'   # PS5.1 진행 표시가 다운로드를 크게 느리게 함
    try { Invoke-WebRequest -Uri $Url -OutFile $tmp -UseBasicParsing -UserAgent "PCCheck/$($script:AppVersion)" -ErrorAction Stop }
    finally { $ProgressPreference = $pp }
    if ($Sha256) {
        $h = (Get-FileHash -LiteralPath $tmp -Algorithm SHA256).Hash
        if ($h -ne $Sha256.ToUpper()) { Remove-Item -LiteralPath $tmp -Force; throw "파일 무결성 검증 실패 (SHA256 불일치)" }
        Write-PCLog "  sha256 ok"
    }
    Move-Item -LiteralPath $tmp -Destination $Dest -Force
}

function Select-WindowsAsset($assets) {
    # 릴리스 파일 중 Windows x64 용을 고름 (.exe 또는 .zip, 리눅스/ARM/맥 제외)
    $c = @($assets | Where-Object { $_.name -match '\.(exe|zip)$' -and $_.name -notmatch '(?i)linux|aarch|arm64|armv|raspberry|android|mac|darwin|src|source' })
    $win = @($c | Where-Object { $_.name -match '(?i)win' })
    if ($win.Count) { $c = $win }
    $x64 = @($c | Where-Object { $_.name -match '(?i)x64|x86_64|amd64|64' })
    if ($x64.Count) { $c = $x64 }
    return ($c | Sort-Object @{ e = { if ($_.name -match '\.exe$') { 0 } else { 1 } } } | Select-Object -First 1)
}
# API 한도 초과(공유 IP 등) 시 쓰는 검증된 고정 버전 — SHA-256 은 GitHub 릴리스가 제공한 값
$script:MemtestPinned = @{ Tag = 'v0.5.0'; Name = 'memtest_vulkan-v0.5.0.exe'; Sha256 = '09e67704210762ae8d8ad70fe6d71275eefbe815cc2c0658cd5afc8e231d0df6' }
function Get-MemtestAsset([switch]$UsePinned) {
    if (-not $UsePinned) {
        try {
            $h = @{}; if ($env:GITHUB_TOKEN) { $h.Authorization = "Bearer $($env:GITHUB_TOKEN)" }
            $rel = Invoke-RestMethod 'https://api.github.com/repos/GpuZelenograd/memtest_vulkan/releases/latest' -Headers $h -UserAgent "PCCheck/$($script:AppVersion)" -ErrorAction Stop
            $a = Select-WindowsAsset @($rel.assets)
            if ($a) {
                $sha = $null; if ($a.digest -match '^sha256:([0-9a-fA-F]{64})$') { $sha = $Matches[1] }
                # 해시가 없으면 검증 없이 실행 파일을 받게 되므로 검증된 고정 버전 사용
                if ($sha) { return [pscustomobject]@{ Name = $a.name; Url = $a.browser_download_url; Sha256 = $sha; Source = 'api' } }
                Write-PCLog "github asset has no sha256 digest, using pinned: $($a.name)"
            }
        } catch { Write-PCLog "github api failed, using pinned: $($_.Exception.Message)" }
    }
    $p = $script:MemtestPinned
    return [pscustomobject]@{ Name = $p.Name; Url = "https://github.com/GpuZelenograd/memtest_vulkan/releases/download/$($p.Tag)/$($p.Name)"; Sha256 = $p.Sha256; Source = 'pinned' }
}
function Install-MemtestVulkan {
    param([switch]$UsePinned)

    $dir = Join-Path $script:WorkDir 'memtest_vulkan'
    $exe = Get-ChildItem -LiteralPath $dir -Recurse -Filter '*.exe' -ErrorAction SilentlyContinue | Where-Object { $_.Name -match 'memtest' } | Select-Object -First 1
    if (-not $exe) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $asset = Get-MemtestAsset -UsePinned:$UsePinned
        $file = Join-Path $script:WorkDir $asset.Name
        Save-Download $asset.Url $file $asset.Sha256
        if ($asset.Name -match '\.exe$') { Move-Item $file (Join-Path $dir $asset.Name) -Force }
        else { Expand-Archive -LiteralPath $file -DestinationPath $dir -Force; Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }

        $exe = Get-ChildItem -LiteralPath $dir -Recurse -Filter '*.exe' | Where-Object { $_.Name -match 'memtest' } | Select-Object -First 1
    }
    if (-not $exe) { throw '실행 파일을 찾지 못했습니다.' }
    return $exe.FullName
}

function Install-BlueScreenView {
    $dir = Join-Path $script:WorkDir 'BlueScreenView'
    $exe = Join-Path $dir 'BlueScreenView.exe'
    if (-not (Test-Path -LiteralPath $exe)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $zip = Join-Path $script:WorkDir 'bluescreenview.zip'
        $url = if ([Environment]::Is64BitOperatingSystem) { 'https://www.nirsoft.net/utils/bluescreenview-x64.zip' } else { 'https://www.nirsoft.net/utils/bluescreenview.zip' }
        Save-Download $url $zip $null
        Expand-Archive $zip -DestinationPath $dir -Force
        Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
    }
    if (-not (Test-Path -LiteralPath $exe)) { throw '실행 파일을 찾지 못했습니다.' }
    return $exe
}
function Start-BlueScreenView { Start-Process (Install-BlueScreenView) }

# ---- 이 PC 에 있는 외부 부하 테스트(OCCT 등)를 바로 실행하고, 끝나면 기록도 자동으로 마침
#  순서: 프로그램 옆 occt.txt 첫 줄(바로가기·실행 파일 경로) → 매장 바로가기 → OCCT 기본 설치 위치
$script:OcctCandidates = @(
    'D:\Util\하드웨어 테스트\2.그래픽테스트.lnk'
    'D:\Util\하드웨어 테스트\GPU\OCCT.exe'        # 위 바로가기의 대상 (바로가기가 없어져도 실행)
    '%ProgramFiles%\OCBASE\OCCT\OCCT.exe'
    '%ProgramFiles(x86)%\Steam\steamapps\common\OCCT\OCCT.exe'
    '%ProgramFiles%\Steam\steamapps\common\OCCT\OCCT.exe'
)
function Find-OcctLauncher([string]$Dir, [string[]]$Candidates = $script:OcctCandidates) {
    if (-not $Dir) { $Dir = $(if ($PSScriptRoot) { $PSScriptRoot } else { [AppDomain]::CurrentDomain.BaseDirectory }) }
    $list = @()
    $cfg = Join-Path $Dir 'occt.txt'
    if (Test-Path -LiteralPath $cfg) { try { $list += @((Read-TextAnyEncoding $cfg) -split '\r?\n' | ForEach-Object { $_.Trim().Trim('"') } | Where-Object { $_ -and -not $_.StartsWith('#') } | Select-Object -First 1) } catch {} }
    $list += @($Candidates)
    foreach ($c in $list) {
        $p = [Environment]::ExpandEnvironmentVariables([string]$c)
        if ($p -and (Test-Path -LiteralPath $p -PathType Leaf)) { return $p }
    }
    return ''
}
function Resolve-ShortcutTarget([string]$Path) {
    # .lnk 바로가기의 대상·인수·작업 폴더 (읽기만). 읽지 못하면 $null → 바로가기 자체를 실행
    try {
        $sh = New-Object -ComObject WScript.Shell
        $l = $sh.CreateShortcut($Path)
        if (-not $l.TargetPath) { return $null }
        return [pscustomobject]@{ Target = [string]$l.TargetPath; Args = [string]$l.Arguments; Dir = [string]$l.WorkingDirectory }
    } catch { return $null }
}
function Get-ExternalWatchNames([string]$Path, $Shortcut) {
    # 끝났는지 지켜볼 프로세스 이름: 바로가기 대상(또는 실행 파일) 이름 + OCCT (OCCT 실행 파일은 압축을 풀어 다른 이름으로 다시 뜰 수 있음)
    $n = @()
    $exe = $(if ($Shortcut -and $Shortcut.Target) { $Shortcut.Target } else { $Path })
    if ($exe -match '(?i)\.exe$') { $n += (($exe -split '[\\/]')[-1] -replace '(?i)\.exe$', '') }
    if ("$Path $exe" -match '(?i)occt') { $n += 'OCCT' }
    return @($n | Where-Object { $_ } | Select-Object -Unique)
}
function Start-ExternalTest([string]$Path) {
    # 바로가기에 미리 넣어 둔 인수(자동 시작 설정 등)를 그대로 써서 실행
    $sc = $null; if ($Path -match '(?i)\.lnk$') { $sc = Resolve-ShortcutTarget $Path }
    if ($sc) {
        $a = @{ FilePath = $sc.Target; PassThru = $true }
        if ($sc.Args) { $a.ArgumentList = $sc.Args }
        if ($sc.Dir -and (Test-Path -LiteralPath $sc.Dir)) { $a.WorkingDirectory = $sc.Dir }
        $p = Start-Process @a
    } else { $p = Start-Process -FilePath $Path -PassThru }
    return [pscustomobject]@{ Path = $Path; Proc = $p; Names = @(Get-ExternalWatchNames $Path $sc); Name = [IO.Path]::GetFileNameWithoutExtension($Path) }
}
function Get-RunningNames([string[]]$Names) {
    if (-not $Names) { return @() }
    return @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $Names -contains $_.ProcessName } | ForEach-Object { $_.ProcessName } | Select-Object -Unique)
}
function Test-ExternalTestDone([hashtable]$State, [string[]]$Running, [datetime]$Now, [double]$GraceSec = 10) {
    # 외부 테스트 프로그램이 떴다가(한 번이라도 보임) GraceSec 초 넘게 보이지 않으면 끝난 것 (재시작·압축 풀기 중 잠깐 사라지는 것은 기다림)
    if (@($Running).Count) { $State.ExtSeen = $true; $State.ExtGoneAt = $null; return $false }
    if (-not $State.ExtSeen) { return $false }
    if (-not $State.ExtGoneAt) { $State.ExtGoneAt = $Now; return $false }
    return (($Now - [datetime]$State.ExtGoneAt).TotalSeconds -ge $GraceSec)
}

# 정밀 검사는 모두 블랙박스처럼 1초마다 USB(없으면 바탕화면)에 기록됨 — 따로 '블랙박스 기록' 버튼은 두지 않음
$script:ExternalTools = @(
    @{ Key = 'auto';  Label = '정밀 검사 원클릭';     Desc = 'CPU·RAM·GPU·VRAM·전력 단계별 자동 테스트 (모든 과정을 USB 에 실시간 기록)'; Help = ''; Run = { Show-BlackboxDialog -AutoStart }; Fallback = $null }
    @{ Key = 'vram';  Label = '그래픽카드 VRAM 검사';  Desc = 'memtest_vulkan (GitHub 오픈소스) · NVIDIA/AMD/Intel · 자동 기록'; Help = ''; Run = { Show-BlackboxDialog -Preset vram -AutoStart } ; Fallback = 'https://github.com/GpuZelenograd/memtest_vulkan/releases' }
    @{ Key = 'bsv';   Label = '블루스크린 원인 드라이버'; Desc = 'NirSoft BlueScreenView'; Help = "아래쪽 목록에서 빨간색으로 표시된 파일이 원인 후보입니다.`nnvlddmkm.sys=NVIDIA, amdkmdag.sys=AMD, ntoskrnl.exe=하드웨어/RAM 가능성."; Run = { Start-BlueScreenView }; Fallback = 'https://www.nirsoft.net/utils/blue_screen_of_death_viewer.html' }
    @{ Key = 'ram';   Label = 'RAM 검사 (재부팅)';     Desc = 'Windows 메모리 진단 (기본 내장)'; Help = "작업을 저장한 뒤 '지금 다시 시작하여 문제 확인'을 선택하세요.`n기본은 Standard 2회 반복(Microsoft 기본값)입니다. 더 정밀하게는 검사 화면에서 F1 → Extended 선택 → F10.`n결과는 Windows 가 기록하며, 재부팅 후 이 프로그램을 다시 실행하면 보고서에 표시됩니다."; Run = { Start-Process "$env:SystemRoot\System32\MdSched.exe" }; Fallback = $null }
    @{ Key = 'monitor'; Label = '실시간 온도 모니터';     Desc = 'CPU·GPU 온도·사용률·전력 (설치 없이 프로그램 안에서)'; Help = ''; Run = { Show-MonitorDialog }; Fallback = 'https://www.hwinfo.com/download/' }
    @{ Key = 'occt';  Label = '파워·GPU 부하 테스트';    Desc = 'OCCT (이 PC 에 있으면 바로 실행, 없으면 공식 사이트) · 테스트 중 상태 자동 기록, OCCT 를 닫으면 자동 종료'; Help = ''; Run = { $l = Find-OcctLauncher; if ($l) { Show-BlackboxDialog -Preset record -AutoStart -ExternalPath $l } else { Start-Process 'https://www.ocbase.com/download'; Show-BlackboxDialog -Preset record -AutoStart } }; Fallback = $null }
)

function Get-RecommendedTool($Dx) {
    # 1순위 원인(점수 30 이상)에 맞는 다음 정밀 검사. 원인이 없지만 노하드면 원클릭 정밀 검사(자동 기록)
    $top = @($Dx.Causes) | Select-Object -First 1
    # 장치 관리자에서 코드 43 으로 멈춘 그래픽은 VRAM 검사 도구(Vulkan)가 열 수 없음 — 다른(내장) 그래픽만 검사해 통과로 보일 수 있어 드라이버 재설치가 먼저
    $stopped = [bool](@($Dx.Findings) | Where-Object { [string]$_.Title -match 'Windows 에 의해 중지됨 \(코드 43\)' })
    if ($top -and $top.Score -ge 30) {
        switch ($top.Key) {
            # BlueScreenView 는 블루스크린 덤프가 있어야 의미가 있음 (절전 중 꺼짐·TDR 만 있으면 추천하지 않음)
            'GPU_HW' { if (-not $stopped) { return 'vram' } } 'RAM' { return 'ram' }
            'GPU_DRIVER' { if ([int]$Dx.Counts.Bsod -gt 0) { return 'bsv' } elseif (-not $stopped) { return 'vram' } }
            'DRIVER' { if ([int]$Dx.Counts.Bsod -gt 0) { return 'bsv' } else { return '' } }
            'PSU' { return 'auto' } 'THERMAL' { return 'auto' } 'CPU_OC' { return 'auto' } 'DISK' { return '' }
        }
    }
    if (@($Dx.Findings) | Where-Object { $_.Title -match '노하드' }) { return 'auto' }
    if ([string]$Dx.Grade -match '^판단 보류') { return 'auto' }   # 기록이 지워져 판단 보류 → 블랙박스로 직접 확인해야 풀림
    return ''
}
function Get-RecommendedToolLabel($Dx) {
    $k = Get-RecommendedTool $Dx; if (-not $k) { return '' }
    $t = $script:ExternalTools | Where-Object { $_.Key -eq $k } | Select-Object -First 1
    if ($t) { return [string]$t.Label } else { return '' }
}
function Invoke-Tool([string]$Key) {
    $t = $script:ExternalTools | Where-Object { $_.Key -eq $Key } | Select-Object -First 1
    try { & $t.Run; return [pscustomobject]@{ Ok = $true; Help = $t.Help; Error = $null } }
    catch {
        Write-PCLog "tool $Key failed: $($_.Exception.Message)"
        if ($t.Fallback) { Start-Process $t.Fallback }
        return [pscustomobject]@{ Ok = $false; Help = $t.Help; Error = "$($_.Exception.Message)$(if ($t.Fallback) { "`n공식 다운로드 페이지를 열었습니다." })" }
    }
}

# =====================================================================
#  화면 (WinForms)
# =====================================================================
function Test-GuiLayout($root, [int]$RootW = 0, [int]$RootH = 0) {
    # 글자 잘림 · 컨트롤 겹침 · 부모 영역 밖으로 나감을 화면 없이 자동 검사
    $issues = New-Object System.Collections.ArrayList
    $stack = New-Object System.Collections.Stack
    $stack.Push($root)
    while ($stack.Count) {
        $parent = $stack.Pop()
        $kids = @($parent.Controls)
        $pw = $parent.ClientSize.Width; $ph = $parent.ClientSize.Height
        if ($parent -eq $root -and $RootW -gt 0) { $pw = $RootW; $ph = $RootH }
        foreach ($c in $kids) {
            $name = "$($c.GetType().Name) '$($c.Text)'"
            if ($c.Right -gt $pw -or $c.Bottom -gt $ph -or $c.Left -lt 0 -or $c.Top -lt 0) { [void]$issues.Add("$name 이(가) 부모 영역 밖 ($($c.Bounds) / ${pw}x${ph})") }
            if ($c.Text -and ($c -is [Windows.Forms.Button] -or ($c -is [Windows.Forms.Label] -and -not $c.AutoSize))) {
                $sz = [Windows.Forms.TextRenderer]::MeasureText([string]$c.Text, $c.Font)
                $avail = $c.ClientSize.Width - $(if ($c -is [Windows.Forms.Button]) { 10 } else { 0 })
                $multi = ($c -is [Windows.Forms.Label] -and $c.Height -ge $sz.Height * 2)
                if ($sz.Width -gt $avail -and -not $multi) { [void]$issues.Add("$name 글자 잘림 (필요 $($sz.Width)px > $avail px)") }
                if ($sz.Height -gt $c.ClientSize.Height + 2) { [void]$issues.Add("$name 높이 부족 (필요 $($sz.Height)px > $($c.ClientSize.Height)px)") }
            }
        }
        for ($i = 0; $i -lt $kids.Count; $i++) {
            for ($j = $i + 1; $j -lt $kids.Count; $j++) {
                $a = $kids[$i]; $b = $kids[$j]
                if ($a.Visible -and $b.Visible -and $a.Bounds.IntersectsWith($b.Bounds)) { [void]$issues.Add("겹침: $($a.GetType().Name) '$($a.Text)' ↔ $($b.GetType().Name) '$($b.Text)'") }
            }
        }
        foreach ($c in $kids) { if ($c -is [Windows.Forms.GroupBox] -or $c -is [Windows.Forms.Panel]) { $stack.Push($c) } }
    }
    return @($issues)
}

function Show-Gui {

    # SimScale: 고배율(125~200%) 화면을 흉내 내 레이아웃을 검사할 때만 사용
    param([int]$Days, [string]$OutDir, [switch]$SmokeTest, [double]$SimScale = 1.0, [string]$Note)
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    if (-not $SmokeTest) {
        # 고해상도 모니터에서 흐릿하지 않게 (DPI 인식) — 실패해도 동작에는 지장 없음
        try {
            if (-not ('PCCheckDpi' -as [type])) { Add-Type -Name PCCheckDpi -Namespace '' -MemberDefinition '[DllImport("user32.dll")] public static extern bool SetProcessDPIAware();' -ErrorAction Stop }
            [void][PCCheckDpi]::SetProcessDPIAware()
        } catch { Write-PCLog "dpi aware failed: $($_.Exception.Message)" }
    }
    [Windows.Forms.Application]::EnableVisualStyles()
    if (-not $SmokeTest -and -not $script:GuiGuard) {
        # 처리되지 않은 오류가 .NET 오류 창으로 뜨지 않도록 (로그 + 안내 후 계속 사용)
        try {
            [Windows.Forms.Application]::SetUnhandledExceptionMode([Windows.Forms.UnhandledExceptionMode]::CatchException)
            [Windows.Forms.Application]::add_ThreadException({
                param($sender, $e)
                Write-PCLog "unhandled: $($e.Exception)"
                [void][Windows.Forms.MessageBox]::Show((Tr "예상하지 못한 오류가 발생했습니다.`n$($e.Exception.Message)`n`n로그: $($script:LogFile)"), (Tr $script:AppName), 'OK', 'Error')
            })
            $script:GuiGuard = $true
        } catch { Write-PCLog "guard failed: $($_.Exception.Message)" }
    }
    if (-not $SmokeTest) { $script:NvResumeJob = Start-NvLogResumeJob }   # GPU 상시 기록을 켜 두었으면 (재부팅 뒤에도) 이어서 기록 — 화면과 따로
    $font = New-Object Drawing.Font('Malgun Gothic', (10 * $SimScale))
    $bold = New-Object Drawing.Font('Malgun Gothic', (11 * $SimScale), [Drawing.FontStyle]::Bold)
    $big  = New-Object Drawing.Font('Malgun Gothic', (26 * $SimScale), [Drawing.FontStyle]::Bold)

    $f = New-Object Windows.Forms.Form
    $f.Text = Get-WindowTitle $script:ShopText
    $f.StartPosition = 'CenterScreen'; $f.Font = $font; $f.BackColor = [Drawing.Color]::FromArgb(246, 247, 249)
    $f.AutoScaleMode = 'None'   # 배치는 아래 $doLayout 이 화면 배율($s)과 창 크기로 직접 계산
    $s = $SimScale
    if ($SimScale -eq 1.0) { try { $g = $f.CreateGraphics(); $s = [math]::Max(1.0, $g.DpiX / 96.0); $g.Dispose() } catch { $s = 1.0 } }

    $title = New-Object Windows.Forms.Label
    $title.Text = 'PC 원클릭 진단'; $title.Font = New-Object Drawing.Font('Malgun Gothic', (16 * $SimScale), [Drawing.FontStyle]::Bold)
    $title.AutoSize = $true
    $desc = New-Object Windows.Forms.Label
    $desc.Text = '갑자기 꺼짐 · 블루스크린 · 그래픽카드(VRAM) · RAM · 디스크 문제를 Windows 기록으로 분석합니다.'
    $desc.AutoEllipsis = $true; $desc.ForeColor = [Drawing.Color]::DimGray

    $daysLbl = New-Object Windows.Forms.Label; $daysLbl.Text = '분석 기간'; $daysLbl.AutoSize = $true
    $noteLbl = New-Object Windows.Forms.Label; $noteLbl.Text = '메모'; $noteLbl.AutoSize = $true
    $noteBox = New-Object Windows.Forms.TextBox; $noteBox.MaxLength = 200; $noteBox.Text = $Note
    $daysBox = New-Object Windows.Forms.ComboBox; $daysBox.DropDownStyle = 'DropDownList'
    foreach ($o in (Get-DayChoices $Days)) { [void]$daysBox.Items.Add("$($o)일") }
    $daysBox.SelectedItem = "$($Days)일"   # 명령줄 -Days 60 같은 값도 그대로 (90일로 바뀌지 않게)

    $start = New-Object Windows.Forms.Button
    $start.Text = '검사 시작'; $start.Font = $bold
    $start.BackColor = [Drawing.Color]::FromArgb(36, 87, 197); $start.ForeColor = [Drawing.Color]::White; $start.FlatStyle = 'Flat'; $start.FlatAppearance.BorderSize = 0

    $bar = New-Object Windows.Forms.ProgressBar
    $status = New-Object Windows.Forms.Label; $status.AutoEllipsis = $true; $status.ForeColor = [Drawing.Color]::DimGray
    $status.Text = $(if (Test-IsAdmin) { '준비됨 (관리자 권한)' } else { '준비됨 — (주의) 관리자 권한이 아니어서 일부 항목이 빠질 수 있습니다' })

    $score = New-Object Windows.Forms.Label; $score.Font = $big; $score.Text = '—'; $score.TextAlign = 'MiddleLeft'
    $grade = New-Object Windows.Forms.Label; $grade.Font = $bold; $grade.AutoEllipsis = $true; $grade.Text = '상태 점수'

    $list = New-Object Windows.Forms.ListView
    $list.View = 'Details'; $list.FullRowSelect = $true; $list.HeaderStyle = 'Nonclickable'
    [void]$list.Columns.Add('의심 원인 / 발견 사항', 300); [void]$list.Columns.Add('점수', [int](60 * $s)); [void]$list.Columns.Add('가능성', [int](90 * $s))
    $tip = New-Object Windows.Forms.ToolTip

    $report = New-Object Windows.Forms.Button; $report.Text = '보고서 열기'; $report.Enabled = $false
    $folder = New-Object Windows.Forms.Button; $folder.Text = '저장 폴더 열기'; $folder.Enabled = $false
    $copyB = New-Object Windows.Forms.Button; $copyB.Text = '요약 복사'; $copyB.Enabled = $false

    $grp = New-Object Windows.Forms.GroupBox; $grp.Text = '정밀 검사 (테스트 중 상태를 USB 에 자동 기록)'
    # 원클릭 정밀 검사 버튼은 눈에 띄게 (검사 시작과 같은 파란색)
    $styleAuto = { param($b) $b.BackColor = [Drawing.Color]::FromArgb(36, 87, 197); $b.ForeColor = [Drawing.Color]::White; $b.FlatStyle = 'Flat'; $b.FlatAppearance.BorderSize = 0; $b.Font = $bold }
    $toolBtns = New-Object System.Collections.ArrayList
    foreach ($t in $script:ExternalTools) {
        $b = New-Object Windows.Forms.Button
        $b.Text = $t.Label; $b.Tag = $t.Key
        $tip.SetToolTip($b, (Tr "$($t.Desc)`n`n$($t.Help)"))
        $b.Add_Click({
            param($sender, $e)
            $sender.Enabled = $false; $f.Cursor = 'WaitCursor'
            $r = Invoke-Tool $sender.Tag
            $f.Cursor = 'Default'; $sender.Enabled = $true
            if ($r.Ok) { if ($r.Help) { & $notify $r.Help 'Information' $sender.Text } }
            else { & $notify "실행하지 못했습니다.`n$($r.Error)" 'Warning' $sender.Text }
        })
        if ($t.Key -eq 'auto') { & $styleAuto $b }
        $grp.Controls.Add($b); [void]$toolBtns.Add($b)
    }

    $state = @{ Result = $null; Job = $null; Tick = 0; Headless = [bool]$SmokeTest; Failed = $null }
    # 안내 창 (자동 테스트 중에는 창 대신 기록만)
    $notify = {
        param([string]$text, [string]$icon = 'Information', [string]$caption = $script:AppName)
        if ($state.Headless) { if ($icon -eq 'Error') { $state.Failed = $text }; Write-PCLog "notify: $text"; return }
        [void][Windows.Forms.MessageBox]::Show($f, (Tr $text), (Tr $caption), 'OK', $icon)
    }
    $report.Add_Click({ if ($state.Result) { Start-Process $state.Result.Html } })
    $folder.Add_Click({ if ($state.Result) { Start-Process 'explorer.exe' "/select,`"$($state.Result.Html)`"" } })
    # 메신저 상담용 요약을 클립보드로 (이 PC 안에서만 — 외부 전송 없음)
    $copyB.Add_Click({ try { if ($state.Summary) { [Windows.Forms.Clipboard]::SetText($state.Summary); $status.Text = Tr '요약을 복사했습니다 — 메신저 대화창에 붙여 넣으세요 (Ctrl+V)' } } catch { $status.Text = Tr "복사하지 못했습니다: $($_.Exception.Message)" } })
    # 수집이 끝난 뒤(화면 스레드) 분석·저장·표시
    $finish = {
        param($data)
        try {
            $status.Text = Tr '분석 중...'
            if ($noteBox.Text.Trim()) { $data.Meta.Note = $noteBox.Text.Trim() }
            if ($script:ShopText) { $data.Meta.Shop = $script:ShopText }
            if ($script:HideName) { $data = Hide-ComputerName $data }
            $rdir = Get-ReportDir $data $OutDir $script:OutDirDefault (Get-UsbRoot)
            try { Add-DiskBaseline $data (Read-History) } catch { Write-PCLog "disk baseline failed: $($_.Exception.Message)" }   # 지난 검사의 불량 섹터 수 (증가 추적)
            $dx = Invoke-SafeDiagnosis $data $rdir
            $bar.Value = $bar.Maximum - 1
            $state.Result = Save-Results -Data $data -Dx $dx -Dir $rdir -Track
            $state.Summary = Get-SummaryText $data $dx
            $bar.Value = $bar.Maximum
            $score.Text = "$($dx.Health)"
            $score.ForeColor = $(switch (Get-GradeClass $dx) { 'ok' { [Drawing.Color]::SeaGreen } 'warn' { [Drawing.Color]::DarkOrange } default { [Drawing.Color]::Firebrick } })
            $grade.Text = Tr "상태: $($dx.Grade)"; $tip.SetToolTip($grade, $grade.Text)   # 긴 등급(판단 보류 등)이 잘려도 전체 문구 확인
            foreach ($c in $dx.Causes | Select-Object -First 4) {
                $it = New-Object Windows.Forms.ListViewItem((Tr "[원인] $($c.Name)"))
                [void]$it.SubItems.Add("$($c.Score)"); [void]$it.SubItems.Add((Tr $c.Confidence))
                $it.Font = $bold; $it.ToolTipText = (Tr (@($c.Reasons) -join "`n")); [void]$list.Items.Add($it)
            }
            foreach ($x in $dx.Findings | Where-Object { $_.Level -ne 'info' }) {
                $tag = switch ($x.Level) { 'bad' { '[위험]' } 'warn' { '[주의]' } default { '[정상]' } }
                $it = New-Object Windows.Forms.ListViewItem((Tr "$tag $($x.Title)"))
                [void]$it.SubItems.Add(''); [void]$it.SubItems.Add('')
                $it.ForeColor = $(switch ($x.Level) { 'bad' { [Drawing.Color]::Firebrick } 'warn' { [Drawing.Color]::DarkOrange } default { [Drawing.Color]::SeaGreen } })
                $it.ToolTipText = (Tr $x.Detail); [void]$list.Items.Add($it)
            }
            $list.ShowItemToolTips = $true
            $report.Enabled = $true; $folder.Enabled = $true; $copyB.Enabled = $true
            $status.Text = (Tr '완료 — 보고서: ') + $state.Result.Html
            # 다음에 할 정밀 검사 버튼 강조
            $recKey = Get-RecommendedTool $dx
            foreach ($tb in $toolBtns) {
                if ($recKey -and $tb.Tag -eq $recKey) { $tb.BackColor = [Drawing.Color]::FromArgb(255, 236, 179); $tb.ForeColor = [Drawing.Color]::Black; $tb.FlatStyle = 'Standard'; $tb.Font = $bold; $tip.SetToolTip($tb, (Tr '추천: 이 검사로 원인을 확인하세요')) }
                elseif ($tb.Tag -eq 'auto') { & $styleAuto $tb }
                else { $tb.UseVisualStyleBackColor = $true; $tb.Font = $font }
            }
            if (-not $state.Headless) { Start-Process $state.Result.Html }
        } catch {
            Write-PCLog "gui error: $($_.Exception.Message)"
            $status.Text = Tr '오류가 발생했습니다.'
            & $notify "검사 중 오류가 발생했습니다.`n$($_.Exception.Message)`n`n로그: $($script:LogFile)" 'Error'
        } finally { $start.Enabled = $true; $daysBox.Enabled = $true; $f.Cursor = 'Default' }
    }
    # 진행 상황 갱신 타이머 (수집은 백그라운드에서, 화면은 계속 반응)
    $timer = New-Object Windows.Forms.Timer; $timer.Interval = 150
    $timer.Add_Tick({
        try {
            $j = $state.Job; if (-not $j) { $timer.Stop(); return }
            $sy = $j.Sync
            if ($sy.N -gt 0) { $bar.Maximum = $sy.N + 2; $bar.Value = [math]::Max(0, [math]::Min($bar.Maximum, [int]$sy.I)) }
            $state.Tick = ($state.Tick + 1) % 3
            if ($sy.Name) { $status.Text = (Tr "수집 중 ($($sy.I)/$($sy.N)): $($sy.Name)") + ' ' + ('.' * (1 + $state.Tick)) }
            if ($sy.Done) {
                $timer.Stop(); $state.Job = $null
                $data = Complete-CollectAsync $j
                if ($sy.Error) {
                    $status.Text = Tr '오류가 발생했습니다.'; $start.Enabled = $true; $daysBox.Enabled = $true; $f.Cursor = 'Default'
                    & $notify "검사 중 오류가 발생했습니다.`n$($sy.Error)`n`n로그: $($script:LogFile)" 'Error'
                } else { & $finish $data }
            }
        } catch {
            # 화면 갱신 중 예상 못 한 오류: 프로그램이 죽지 않게 정리하고 안내
            $timer.Stop(); $state.Job = $null
            Write-PCLog "tick error: $($_.Exception.Message)"
            $start.Enabled = $true; $daysBox.Enabled = $true; $f.Cursor = 'Default'; $status.Text = Tr '오류가 발생했습니다.'
            & $notify "검사 중 오류가 발생했습니다.`n$($_.Exception.Message)`n`n로그: $($script:LogFile)" 'Error'
        }
    })
    $onStart = {
        $start.Enabled = $false; $daysBox.Enabled = $false; $list.Items.Clear(); $f.Cursor = 'AppStarting'
        $score.Text = '—'; $score.ForeColor = [Drawing.Color]::Black; $grade.Text = Tr '검사 중'
        $d = [int](([string]$daysBox.SelectedItem) -replace '\D', '')
        $bar.Value = 0; $status.Text = Tr '검사 준비 중...'
        try { $state.Job = Start-CollectAsync -Days $d; $timer.Start() }
        catch {
            # 백그라운드 실행이 안 되는 환경이면 기존 방식(화면 스레드)으로
            Write-PCLog "async failed, sync fallback: $($_.Exception.Message)"
            $data = Invoke-Collect -Days $d -Progress { param($i, $n, $name) $bar.Maximum = $n + 2; $bar.Value = $i; $status.Text = Tr "수집 중 ($i/$n): $name"; [Windows.Forms.Application]::DoEvents() }
            & $finish $data
        }
    }
    $start.Add_Click({
        try { & $onStart }
        catch {
            Write-PCLog "start error: $($_.Exception.Message)"
            $start.Enabled = $true; $daysBox.Enabled = $true; $f.Cursor = 'Default'
            & $notify "검사 중 오류가 발생했습니다.`n$($_.Exception.Message)`n`n로그: $($script:LogFile)" 'Error'
        }
    })
    $f.Add_FormClosing({ if ($state.Job) { try { $state.Job.PS.Stop() } catch {} } })

    $f.Controls.AddRange(@($title, $desc, $daysLbl, $daysBox, $noteLbl, $noteBox, $start, $bar, $status, $score, $grade, $list, $report, $folder, $copyB, $grp))
    $f.AcceptButton = $start   # Enter 키로 검사 시작 (메모 입력 후 바로 Enter)
    if ($script:UiLang -eq 'en') {
        # 화면 글자 번역 (컨트롤 · 목록 머리글 · 기간 선택)
        $f.Text = (Tr "$($script:AppName) v$($script:AppVersion)") + $(if ($script:ShopText) { " — $($script:ShopText)" })
        $stack = New-Object System.Collections.Stack; $stack.Push($f)
        while ($stack.Count) { $c = $stack.Pop(); foreach ($k in $c.Controls) { if ($k.Text) { $k.Text = Tr $k.Text }; $stack.Push($k) } }
        foreach ($col in $list.Columns) { $col.Text = Tr $col.Text }
        $sel = $daysBox.SelectedIndex; $items = @($daysBox.Items | ForEach-Object { Tr $_ }); $daysBox.Items.Clear(); foreach ($o in $items) { [void]$daysBox.Items.Add($o) }; $daysBox.SelectedIndex = $sel
    }

    # ---- 배치: 창 크기(W,H)와 배율($s)로 모든 위치를 계산 (작은 화면·고배율에서도 겹치지 않게)
    $doLayout = {
        param([int]$W, [int]$H)
        $u = { param([double]$v) [int][math]::Round($v * $s) }
        $m = & $u 20
        $title.Left = $m; $title.Top = & $u 14
        $desc.SetBounds($m + (& $u 2), (& $u 48), $W - 2 * $m, (& $u 24))
        $daysLbl.Left = $m + (& $u 2); $daysLbl.Top = & $u 90

        $daysBox.SetBounds($m + (& $u 74), (& $u 86), (& $u 110), $daysBox.Height)
        $start.SetBounds($W - $m - (& $u 200), (& $u 78), (& $u 200), (& $u 44))
        $nx = $m + (& $u 196)
        $noteLbl.Left = $nx; $noteLbl.Top = & $u 90
        $noteBox.SetBounds($nx + (& $u 44), (& $u 86), [math]::Max((& $u 80), $start.Left - (& $u 12) - ($nx + (& $u 44))), $noteBox.Height)
        $bar.SetBounds($m, (& $u 134), $W - 2 * $m, (& $u 10))
        $status.SetBounds($m, (& $u 150), $W - 2 * $m, (& $u 24))
        $grpH = & $u 150; $grpTop = $H - $grpH - (& $u 14)
        $grp.SetBounds($m, $grpTop, $W - 2 * $m, $grpH)
        $top = & $u 184; $leftW = & $u 150
        $score.SetBounds($m, $top, $leftW, (& $u 56))
        $grade.SetBounds($m + (& $u 2), $top + (& $u 58), $leftW, (& $u 26))
        $report.SetBounds($m, $top + (& $u 90), $leftW, (& $u 32))
        $folder.SetBounds($m, $top + (& $u 128), $leftW, (& $u 32))
        $copyB.SetBounds($m, $top + (& $u 166), $leftW, (& $u 32))
        $lx = $m + $leftW + (& $u 10)
        $list.SetBounds($lx, $top, $W - $m - $lx, [math]::Max((& $u 80), $grpTop - (& $u 10) - $top))
        $list.Columns[0].Width = [math]::Max((& $u 120), $list.ClientSize.Width - $list.Columns[1].Width - $list.Columns[2].Width - 4)
        $pad = & $u 12; $gap = & $u 10; $bh = & $u 52
        $bw = [int][math]::Floor(($grp.ClientSize.Width - 2 * $pad - 2 * $gap) / 3)
        for ($k = 0; $k -lt $toolBtns.Count; $k++) {
            $col = $k % 3; $row = [math]::Floor($k / 3)
            $toolBtns[$k].SetBounds($pad + $col * ($bw + $gap), (& $u 26) + $row * ($bh + $gap), $bw, $bh)
        }
    }
    # 화면 작업 영역에 맞춘 창 크기 (1366x768 + 125% 같은 작은 화면 대응)
    $wa = [Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    $cw = [math]::Min([int](760 * $s), $wa.Width - 40); $ch = [math]::Min([int](600 * $s), $wa.Height - 60)
    $f.ClientSize = New-Object Drawing.Size($cw, $ch)
    $f.MinimumSize = New-Object Drawing.Size([math]::Min([int](700 * $s), $wa.Width), [math]::Min([int](560 * $s), $wa.Height))
    & $doLayout $f.ClientSize.Width $f.ClientSize.Height
    $f.Add_Resize({ & $doLayout $f.ClientSize.Width $f.ClientSize.Height })

    if ($SmokeTest) {
        # CI 등 화면 없는 환경: 여러 창 크기에서 배치를 계산해 글자 잘림·겹침 검사
        $f.CreateControl(); $n = $f.Controls.Count
        $issues = @()
        foreach ($sz in @(@(760, 600), @(700, 540), @(760, 534))) {
            $W = [int]($sz[0] * $s); $H = [int]($sz[1] * $s)
            & $doLayout $W $H
            foreach ($i in @(Test-GuiLayout $f $W $H)) { $issues += "[$W x $H] $i" }
        }
        foreach ($i in $issues) { Write-Output "GUI LAYOUT ISSUE: $i" }
        & $doLayout 760 600
        if ($env:PCCHECK_GUI_E2E -and $SimScale -eq 1.0) {
            # 실제로 '검사 시작'을 누른 것과 같은 흐름을 끝까지 실행 (타이머·백그라운드 수집·분석·저장)
            & $onStart
            $sw = [Diagnostics.Stopwatch]::StartNew()
            while (-not $state.Result -and -not $state.Failed -and $sw.Elapsed.TotalSeconds -lt 180) { [Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 30 }
            $timer.Stop()
            if ($state.Failed) { $issues += "검사 흐름 오류: $($state.Failed)" }
            elseif (-not $state.Result -or -not (Test-Path -LiteralPath $state.Result.Html)) { $issues += '검사 흐름: 180초 안에 보고서가 만들어지지 않음' }
            elseif ($list.Items.Count -lt 1) { $issues += '검사 흐름: 결과 목록이 비어 있음' }
            elseif (-not $copyB.Enabled -or -not $state.Summary) { $issues += '검사 흐름: 요약 복사 준비 안 됨' }
            elseif ($f.AcceptButton -ne $start) { $issues += '검사 흐름: Enter 키 기본 단추가 검사 시작이 아님' }
            else { Write-Output "GUI E2E OK: $([int]$sw.Elapsed.TotalSeconds)s, 점수 $($score.Text), 목록 $($list.Items.Count)개, 상태줄 '$($status.Text)'" }
            foreach ($i in $issues) { Write-Output "GUI ISSUE: $i" }
        }
        if ($env:PCCHECK_SHOT -and $SimScale -eq 1.0) {
            # 화면 캡처 (CI 산출물로 디자인 확인)
            $bmp = New-Object Drawing.Bitmap($f.Width, $f.Height)
            $f.DrawToBitmap($bmp, (New-Object Drawing.Rectangle(0, 0, $f.Width, $f.Height)))
            $bmp.Save($env:PCCHECK_SHOT, [Drawing.Imaging.ImageFormat]::Png); $bmp.Dispose()
        }
        $f.Dispose()
        if ($issues.Count) { throw "GUI 레이아웃 문제 $($issues.Count) 건" }
        Write-Output "GUI OK: $n controls"; return
    }
    [void]$f.ShowDialog()
    $f.Dispose()
}

# =====================================================================
#  콘솔 모드
# =====================================================================
function Write-TrHost {
    param([Parameter(Position = 0)]$Object = '', $ForegroundColor)
    if ($ForegroundColor) { Write-Host (Tr ([string]$Object)) -ForegroundColor $ForegroundColor } else { Write-Host (Tr ([string]$Object)) }
}
function Write-ConsoleResult($Dx, $Res) {
    Write-TrHost ''
    Write-TrHost ("상태 점수: {0}/100 ({1})" -f $Dx.Health, $Dx.Grade) -ForegroundColor (Get-GradeConsoleColor $Dx)
    if (@($Dx.Causes).Count) {
        Write-TrHost "`n가장 의심되는 원인" -ForegroundColor Cyan
        $i = 0; foreach ($c in $Dx.Causes | Select-Object -First 3) { $i++; Write-TrHost ("  {0}. {1}  {2}점 (가능성 {3})" -f $i, $c.Name, $c.Score, $c.Confidence); foreach ($r in @($c.Reasons) | Select-Object -First 2) { Write-TrHost "     - $r" -ForegroundColor DarkGray } }
    }
    Write-TrHost "`n발견 사항" -ForegroundColor Cyan
    foreach ($x in $Dx.Findings) { Write-TrHost ("  ● " + $x.Title) -ForegroundColor $(switch ($x.Level) { 'bad' { 'Red' } 'warn' { 'Yellow' } 'info' { 'Gray' } default { 'Green' } }) }
    Write-TrHost "`n보고서: $($Res.Html)" -ForegroundColor Green
}

function Get-ConsoleRelaunchArgs([string]$Path, [int]$Days, [string]$OutDir, [string]$Lang, [string]$Note, [string]$Shop, [switch]$HideName) {
    # 화면을 못 띄워 콘솔로 다시 실행할 때 사용자가 고른 저장 위치·언어·메모를 그대로 넘김
    $q = { param([string]$v) '"' + ($v -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"' }
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-NoExit', '-File', (& $q $Path), '-Mode', 'Console', '-Days', "$Days")
    if ($OutDir) { $a += @('-OutDir', (& $q $OutDir)) }
    if ($Lang) { $a += @('-Lang', $Lang) }
    if ($Note) { $a += @('-Note', (& $q $Note)) }
    if ($Shop) { $a += @('-Shop', (& $q $Shop)) }
    if ($HideName) { $a += '-HideName' }
    return $a
}
function Copy-SummaryText($Res) {
    # 저장된 상담용 요약(.txt)을 클립보드로 (이 PC 안에서만)
    try {
        if (-not $Res -or -not $Res.Txt -or -not (Test-Path -LiteralPath $Res.Txt)) { return $false }
        Set-Clipboard -Value ([IO.File]::ReadAllText($Res.Txt)) -ErrorAction Stop
        return $true
    } catch { Write-PCLog "copy failed: $($_.Exception.Message)"; return $false }
}
function Start-ConsoleMenu($Res) {
    while ($true) {
        Write-TrHost "`n============ 정밀 검사 ============" -ForegroundColor Cyan
        $i = 0; foreach ($t in $script:ExternalTools) { $i++; Write-TrHost (" {0}. {1}  ({2})" -f $i, $t.Label, $t.Desc) }
        Write-TrHost ' 8. 요약 복사 (메신저에 붙여 넣기)'; Write-TrHost ' 9. 보고서 다시 열기'; Write-TrHost ' 0. 종료'
        $sel = Read-Host (Tr '번호 선택')
        if ($sel -eq '0' -or $sel -eq '') { return }
        if ($sel -eq '9') { Start-Process $Res.Html; continue }
        if ($sel -eq '8') { if (Copy-SummaryText $Res) { Write-TrHost '요약을 복사했습니다 — 메신저 대화창에 붙여 넣으세요 (Ctrl+V)' -ForegroundColor Green } else { Write-TrHost "복사하지 못했습니다: $($Res.Txt)" -ForegroundColor Yellow }; continue }
        $n = 0; if ([int]::TryParse($sel, [ref]$n) -and $n -ge 1 -and $n -le $script:ExternalTools.Count) {
            $r = Invoke-Tool $script:ExternalTools[$n - 1].Key
            if ($r.Ok) { if ($r.Help) { Write-TrHost $r.Help -ForegroundColor Green } } else { Write-TrHost "실패: $($r.Error)" -ForegroundColor Red }
        }
    }
}

# =====================================================================
#  영어 번역 (출력 단계에서 적용: -Lang en)
#   'RE:' 로 시작하면 정규식, 그 외는 고정 문구. 긴 문구부터 치환됩니다.
# =====================================================================
$script:UiLang = 'ko'
$script:EnPairs = @(
    # ---- 숫자가 들어가는 문장 (정규식)
    @('RE:블루스크린 없이 꺼짐 (\d+) 회', 'Power-off without blue screen: $1'),
    @('RE:갑자기 꺼짐 (\d+) 회 \(블루스크린 없음\)', 'Sudden power-off: $1 (no blue screen)'),
    @('RE: \(이 중 (\d+) 회는 전원 버튼을 길게 눌러 끈 흔적이 있습니다 — 멈춤 후 강제 종료였을 수 있습니다\.\)', ' ($1 of these show a long power-button press — likely a forced shutdown after a freeze.)'),
    @('RE: (\d+) 회는 절전 진입/복귀 중에 발생했습니다 \(드라이버·BIOS 절전 설정 문제가 흔함\)\.', ' $1 happened while entering/resuming from sleep (often a driver or BIOS power-setting issue).'),
    @('RE:절전 진입/복귀 중 꺼짐 (\d+) 회', 'Power-off during sleep/resume: $1'),
    @('RE:코드 미상 (\d+)회', 'unknown code ×$1'),
    @('RE:(0x[0-9A-F]+ [A-Z_0-9]+) (\d+)회', '$1 ×$2'),
    @('RE:블루스크린 (0x[0-9A-F]+) \(([A-Z_0-9]+)\)', 'Blue screen $1 ($2)'),
    @('RE:블루스크린 (\d+) 회', 'Blue screens: $1'),
    @('RE:그래픽 드라이버 응답 없음/오류 (\d+) 건', 'Graphics driver hangs/errors: $1'),
    @('RE:그래픽 드라이버 오류 (\d+) 건', 'Graphics driver errors: $1'),
    @('RE:그래픽 드라이버가 멈추거나 오류를 낸 기록입니다 \(TDR (\d+) 건\)\.', 'The graphics driver stopped responding or reported errors (TDR: $1).'),
    @('RE:NVIDIA 드라이버가 VRAM 오류\(Xid ([\d, ]+)\)를 보고했습니다\. VRAM 검사로 확인하세요\.', 'The NVIDIA driver reported VRAM errors (Xid $1). Confirm with the VRAM test.'),
    @('RE:그래픽 오류 직후 15분 안에 꺼짐 (\d+) 회 \(고부하 중 전력 부족 패턴\)', 'Power-off within 15 min of a graphics error: $1 (power shortage under load)'),
    @('RE:그래픽 오류 직후 꺼짐 (\d+) 회', 'Power-off right after a graphics error: $1'),
    @('RE:(\d{4}-\d{2}-\d{2}) 드라이버 설치 후 문제가 시작됐습니다\. 이전 버전으로 되돌려 보세요 \(DDU 사용\)\.', 'Problems started after the driver install on $1. Roll back to the previous version (use DDU).'),
    @('RE:수정된 메모리 오류\(WHEA 47\) (\d+) 건', 'Corrected memory errors (WHEA 47): $1'),
    @('RE:PCIe 오류\(WHEA 17\) (\d+) 건 — 그래픽카드/NVMe 슬롯', 'PCIe errors (WHEA 17): $1 — graphics card/NVMe slot'),
    @('RE:수정된 CPU 오류\(WHEA 19\) (\d+) 건', 'Corrected CPU errors (WHEA 19): $1'),
    @('RE:치명적 하드웨어 오류\(WHEA 18\) (\d+) 건', 'Fatal hardware errors (WHEA 18): $1'),
    @('RE:치명적 하드웨어 오류 (\d+) 건', 'Fatal hardware errors: $1'),
    @('RE:하드웨어가 스스로 보고한 오류입니다\. 치명적 (\d+) · 메모리 (\d+) · PCIe (\d+) · CPU (\d+) 건\.', 'Errors reported by the hardware itself. Fatal $1 · memory $2 · PCIe $3 · CPU $4.'),
    @('RE:하드웨어 오류\(WHEA\) (\d+) 건', 'Hardware errors (WHEA): $1'),
    @('RE:디스크 상태 이상: ', 'Disk health problem: '),
    @('RE:상태: (\S+) — 즉시 백업하세요\.', 'Status: $1 — back up now.'),
    @('RE:디스크 상태 경고: ', 'Disk health warning: '),
    @('RE:외장 저장장치 상태 이상: ', 'External storage health problem: '),
    @('RE:상태: (\S+) — USB·카드 장치라 PC 문제의 원인은 아니지만, 안의 자료를 백업하고 교체하세요\.', 'Status: $1 — a USB/card device, so not the cause of the PC problem, but back up its data and replace it.'),
    @('RE:상태: (\S+) — 백업해 두고 SMART 를 확인하세요\.', 'Status: $1 — back up your data and check SMART.'),
    @('RE:SSD 수명 소진 \((.+?) (\d+)%\)', 'SSD worn out ($1 $2%)'),
    @('RE:복구 불가 읽기 오류 (\d+)', 'Uncorrectable read errors: $1'),
    @('RE:디스크 읽기 오류 \((.+?)\)', 'Disk read errors ($1)'),
    @('RE:복구 불가 쓰기 오류 (\d+)', 'Uncorrectable write errors: $1'), @('RE:디스크 쓰기 오류 \((.+?)\)', 'Disk write errors ($1)'), @('RE:복구되지 않은 쓰기 오류 (\d+) 회\.', 'Uncorrected write errors: $1.'),
    @('RE:오래 사용한 하드디스크 \((.+?), 약 ([\d\.]+) 년\)', 'Long-used hard disk ($1, about $2 years)'), @('고장률이 높아지는 시기입니다. 중요한 자료를 백업하고 교체를 계획하세요.', 'Failure rates rise at this age. Back up important data and plan a replacement.'),
    # ---- SATA SMART 속성 (CrystalDiskInfo 기준·이름, MIT)
    @('RE:디스크 SMART 항목이 임계값 아래 \((.+?)\)', 'Disk SMART attribute below threshold ($1)'),
    @('RE:SMART 임계값 아래: ', 'SMART attribute below threshold: '),
    @('RE:디스크가 스스로 고장을 예측함 \(SMART\) — 즉시 백업 \((.+?)\)', 'The drive predicts its own failure (SMART) — back up now ($1)'),
    @('RE:불량 섹터가 늘어나는 중 \((.+?)\)', 'Bad sectors are increasing ($1)'),
    @('RE:불량 섹터 증가: ', 'Bad sectors increasing: '),
    @('RE:지난 검사 \(([^)]*)\) 뒤 늘어남: ', 'Increased since the last scan ($1): '), @('RE:지난 검사 뒤 늘어남: ', 'Increased since the last scan: '),
    @('RE:불량 섹터 기록 \((.+?)\): 재할당 (\d+) · 대기 (\d+) · 복구 불가 (\d+)', 'Bad sectors recorded ($1): reallocated $2 · pending $3 · uncorrectable $4'),
    @('RE:불량 섹터 기록: ', 'Bad sectors recorded: '),
    @('RE:\(재할당 (\d+) · 대기 (\d+) · 복구 불가 (\d+)\)', '(reallocated $1 · pending $2 · uncorrectable $3)'),
    @('RE:SMART 값 줄어듦 \((.+?)\)', 'SMART values decreased ($1)'),
    @('RE:지난 검사 \(([^)]*)\) 뒤 줄어듦: ', 'Decreased since the last scan ($1): '), @('RE:지난 검사 뒤 줄어듦: ', 'Decreased since the last scan: '),
    @('RE:SATA 케이블·포트 오류 증가 \((.+?)\)', 'SATA cable/port errors increasing ($1)'),
    @('RE:SATA 케이블 오류 증가: ', 'SATA cable errors increasing: '),
    @('RE:UltraDMA CRC 오류가 지난 검사 뒤 (\d+) 회 늘었습니다\.', 'UltraDMA CRC errors rose by $1 since the last scan.'),
    @('RE:SMART 속성: ', 'SMART attributes: '),
    @('드라이브가 정한 한계를 넘었습니다 — 즉시 백업하고 디스크를 교체하세요.', 'The drive has crossed its own failure limit — back up now and replace the disk.'),
    @('드라이브가 SMART 로 곧 고장 날 수 있다고 알렸습니다. 중요한 자료를 바로 백업하고 디스크 교체를 준비하세요.', 'The drive reported via SMART that it may fail soon. Back up important data now and prepare to replace the disk.'),
    @('하드디스크가 계속 나빠지고 있습니다 — 바로 백업하고 교체하세요.', 'The hard disk keeps getting worse — back up now and replace it.'),
    @('CrystalDiskInfo 기준 주의 상태입니다. 지금은 작동해도 숫자가 늘면 고장으로 이어집니다. 중요한 자료를 백업하고, 다음 검사에서 숫자가 늘었는지 확인하세요.', 'Warning status by CrystalDiskInfo rules. The disk still works, but rising counts lead to failure. Back up important data and check at the next scan whether the numbers went up.'),
    @('드라이브가 값을 다시 계산하면(대기 섹터가 정상으로 확인되는 경우 등) 줄어들 수 있습니다. 참고용입니다.', 'Values can drop when the drive re-evaluates them (for example, pending sectors that turn out fine). For reference only.'),
    @('디스크 자체보다 SATA 케이블·포트 문제일 때가 많습니다 — 케이블을 새것으로 바꾸거나 다른 SATA 포트에 꽂아 보세요.', 'This is usually the SATA cable or port rather than the disk itself — replace the cable or try another SATA port.'),
    @('나쁨 드라이브 자체 판정: 고장 예측 (SMART)', 'Bad — the drive predicts its own failure (SMART)'),
    @('판정 기준: CrystalDiskInfo (하드디스크의 재할당·대기·복구 불가 섹터가 1 이상이면 주의, 현재값이 임계값보다 낮으면 나쁨). 원시값의 뜻은 제조사마다 다를 수 있음.', 'Judged by CrystalDiskInfo rules (Warning when a hard disk has 1 or more reallocated, pending or uncorrectable sectors; Bad when a current value falls below its threshold). Raw values can mean different things for each maker.'),
    @('속성 이름', 'Attribute'), @('현재값', 'Current'), @('최악값', 'Worst'), @('임계값', 'Threshold'), @('원시값', 'Raw values'),
    @('읽기 오류율', 'Read Error Rate'), @('스핀 업 시간', 'Spin-Up Time'), @('시작/정지 횟수', 'Start/Stop Count'), @('재할당된 섹터 수', 'Reallocated Sectors Count'),
    @('탐색 오류율', 'Seek Error Rate'), @('(09) 사용 시간', '(09) Power-On Hours'), @('스핀 재시도 횟수', 'Spin Retry Count'), @('(0C) 사용 횟수', '(0C) Power Cycle Count'),
    @('회복 불가능 오류 횟수', 'Reported Uncorrectable Errors'), @('명령 시간 초과', 'Command Timeout'), @('헬륨 잔량', 'Current Helium Level'), @('공기 흐름 온도', 'Airflow Temperature'), @('재할당된 이벤트 수', 'Reallocation Event Count'),
    @('보류 중인 섹터 수', 'Current Pending Sector Count'), @('회복 불가능 섹터 수', 'Uncorrectable Sector Count'), @('울트라 DMA CRC 오류 횟수', 'UltraDMA CRC Error Count'), @('제조사 고유 항목', 'Vendor Specific'),
    # ---- NVMe 건강 로그 (CrystalDiskInfo 기준)
    @('RE:NVMe 가 스스로 위험 경고 \((.+?)\): ', 'NVMe drive raised a critical warning ($1): '),
    @('RE:NVMe 위험 경고: ', 'NVMe critical warning: '),
    @('RE:드라이브가 보낸 위험 경고입니다 \(CrystalDiskInfo 판정 나쁨 · 예비 공간 (\d+)% · 교체 기준 (\d+)% · 수명 사용률 (\d+)%\)\. ', 'The drive itself raised a critical warning (CrystalDiskInfo: Bad · available spare $1% · threshold $2% · percentage used $3%). '),
    @('즉시 백업하고 SSD 교체를 준비하세요.', 'Back up now and prepare to replace the SSD.'),
    @('RE:NVMe 예비 공간이 교체 기준에 닿음 \((.+?)\): (\d+)%', 'NVMe available spare reached its threshold ($1): $2%'),
    @('RE:NVMe 예비 공간 기준 도달: ', 'NVMe spare at threshold: '),
    @('불량 블록을 대신할 예비 공간이 드라이브가 정한 기준까지 줄었습니다 (CrystalDiskInfo 판정 주의). 중요한 자료를 백업하고 교체를 준비하세요.', 'The spare space that replaces bad blocks has dropped to the threshold the drive set (CrystalDiskInfo: Warning). Back up important data and prepare a replacement.'),
    @('RE:NVMe 온도 경고 상태 \((.+?)\)', 'NVMe temperature warning active ($1)'),
    @('드라이브가 지금 온도 기준을 벗어났다고 알립니다. NVMe 방열판·케이스 공기 흐름을 확인하세요 (온도가 내려가면 경고가 풀림).', 'The drive reports that it is outside its temperature limits right now. Check the NVMe heatsink and case airflow (the warning clears when it cools down).'),
    @('NVMe 온도 경고', 'NVMe temperature warning'),
    @('RE:NVMe 미디어 오류가 늘어나는 중 \((.+?)\)', 'NVMe media errors are increasing ($1)'),
    @('RE:NVMe 미디어 오류 증가: ', 'NVMe media errors increasing: '),
    @('RE:미디어 오류 \[(\d+)->(\d+)\]', 'media errors [$1->$2]'),
    @('SSD 가 계속 나빠지고 있습니다 — 바로 백업하고 교체하세요.', 'The SSD keeps getting worse — back up now and replace it.'),
    @('RE:NVMe 미디어 오류 기록 \((.+?)\): (\d+) 회', 'NVMe media errors recorded ($1): $2'),
    @('RE:NVMe 미디어 오류: ', 'NVMe media errors: '),
    @('드라이브가 복구하지 못한 데이터 무결성 오류를 기록했습니다. 중요한 자료를 백업하고, 다음 검사에서 늘었는지 확인하세요.', 'The drive recorded data integrity errors it could not recover. Back up important data and check at the next scan whether the count went up.'),
    @('RE:NVMe 가 지난 검사 뒤 고온으로 동작함 \((.+?)\): 경고 온도 이상 (\d+) 분 · 위험 온도 이상 (\d+) 분', 'NVMe ran hot since the last scan ($1): $2 min above warning · $3 min above critical temperature'),
    @('NVMe 고온 동작 (지난 검사 뒤)', 'NVMe ran hot (since the last scan)'),
    @('드라이브가 스스로 기록한 시간입니다. NVMe 방열판·케이스 공기 흐름을 확인하세요 (뜨거우면 속도가 떨어지고 수명이 줄어듦).', 'The drive recorded this time itself. Check the NVMe heatsink and case airflow (heat slows the drive and shortens its life).'),
    @('RE:NVMe 고온 동작 기록 \((.+?)\): 경고 온도 이상 (\d+) 분 · 위험 온도 이상 (\d+) 분', 'NVMe high-temperature time on record ($1): $2 min above warning · $3 min above critical temperature'),
    @('드라이브가 지금까지 쌓아 온 시간입니다 (언제였는지는 알 수 없음). 다음 검사에서 늘었으면 냉각을 확인하세요.', 'This is the total the drive has accumulated so far (when it happened is unknown). If it grows by the next scan, check the cooling.'),
    @('RE:NVMe 건강 정보: ', 'NVMe health information: '),
    @('RE: · 누적 쓰기 ([\d\.]+) TB', ' · $1 TB written'),
    @('RE:\(수명 (\d+)%\)', '($1% life left)'),
    @('RE:\(예비 공간 (\d+)% · 교체 기준 (\d+)%\)', '(available spare $1% · threshold $2%)'),
    @('알 수 없음 (드라이버가 NVMe 건강 정보를 알려 주지 않음)', 'Unknown (the driver does not provide NVMe health data)'), @('알 수 없음 (NVMe 건강 정보를 읽지 못함)', 'Unknown (could not read the NVMe health data)'),
    @('판정 기준: CrystalDiskInfo (위험 경고가 있거나 예비 공간이 교체 기준보다 적으면 나쁨, 예비 공간이 기준과 같거나 남은 수명이 10% 이하이면 주의). 1 TB = 10^12 바이트.', 'Judged by CrystalDiskInfo rules (Bad with a critical warning or available spare below its threshold; Warning when the spare equals the threshold or 10% or less life is left). 1 TB = 10^12 bytes.'),
    @('예비 공간 부족', 'spare low'), @('온도 이상', 'temperature'), @('신뢰성 저하', 'reliability degraded'), @('읽기 전용 전환', 'read-only'), @('백업 장치 고장', 'backup device failed'), @('영구 메모리 읽기 전용', 'persistent memory read-only'),
    @('RE:기타 경고 0x', 'other warning 0x'),
    @('위험 경고', 'Critical warning'), @('정상 (0x00)', 'OK (0x00)'), @('현재 온도', 'Temperature'), @('경고·위험 온도 기준 (드라이브)', 'Warning / critical temperature (drive)'),
    @('예비 공간 (교체 기준)', 'Available spare (threshold)'), @('수명 사용률 (남은 수명)', 'Percentage used (life left)'), @('읽은 양', 'Data read'), @('쓴 양', 'Data written'),
    @('전원 켠 횟수', 'Power cycles'), @('전원 켜진 시간', 'Power-on hours'), @('비정상 종료 (전원 끊김)', 'Unsafe shutdowns (power lost)'), @('미디어·무결성 오류', 'Media and data integrity errors'), @('오류 기록 수', 'Error log entries'),
    @('경고 온도 이상 동작', 'Time above warning temperature'), @('위험 온도 이상 동작', 'Time above critical temperature'),
    @('최고 허용(드라이브 보고)', 'Rated max (drive-reported)'), @('쓰기오류', 'Write errors'),
    @('최고 허용: 드라이브가 알려 준 경고·허용 온도입니다 (실제로 그 온도까지 올라갔다는 뜻이 아님).', 'Rated max: the warning/limit temperature the drive reports (not a temperature it actually reached).'),
    @('제조사 보증 쓰기량에 거의 도달 — 고장이라는 뜻은 아니지만 백업·교체를 준비하세요.', 'Close to the rated write endurance — not a failure by itself; back up and plan a replacement.'),
    @('RE:CPU 부하 중 측정 (\d+)번에서 클럭이 60% 아래 \(최저 (\d+)%\) \(과열·전력 제한\)', 'CPU clock below 60% in $1 readings under load (lowest $2%) (overheating or power limit)'),
    @(' · 시작 실패', ' · failed to start'), @(' · GPU 미시험', ' · GPU not tested'), @(' · GPU 도구 중간 종료', ' · GPU tool stopped early'),
    @(' · 도구 중간 종료', ' · tool stopped early'), @(' · 그래픽카드가 아닌 장치를 검사', ' · tested a device other than the graphics card'), @(' · 표준 5분 테스트 미완료', ' · standard 5-minute test not finished'),
    @('VRAM 검사 도구가 테스트 중에 끝나 그 뒤 GPU 부하·VRAM 은 시험되지 않음 (그래픽 드라이버 확인)', 'The VRAM test tool ended during the test, so GPU load and VRAM were not tested after that (check the graphics driver)'),
    @('VRAM 검사 도구가 그래픽카드가 아닌 내장 그래픽(또는 소프트웨어 장치)을 검사함 — 그래픽카드 Vulkan 드라이버 확인', "The VRAM test tool tested integrated graphics (or a software device) instead of the graphics card — check the graphics card's Vulkan driver"),
    @('블랙박스: VRAM 검사에서 오류 발견 (ERRORS FOUND)', 'Black box: the VRAM test found errors (ERRORS FOUND)'), @('블랙박스: VRAM 검사 중 그래픽카드 연결 끊김 (ERROR_DEVICE_LOST)', 'Black box: graphics card lost during the VRAM test (ERROR_DEVICE_LOST)'),
    @('RE:복구되지 않은 읽기 오류 (\d+) 회\.', 'Uncorrected read errors: $1.'),
    @('RE:SSD 온도 높음 \(([\d\.]+) °C\)', 'SSD temperature high ($1 °C)'),
    @('RE:HDD 온도 높음 \(([\d\.]+) °C\)', 'HDD temperature high ($1 °C)'),
    @('RE:디스크 오류 기록 (\d+) 건', 'Disk error records: $1'),
    @('RE:그래픽카드 ([\d\.]+) °C \(저부하인데 높음\)', 'Graphics card $1 °C (high at low load)'),
    @('RE:그래픽카드 ([\d\.]+) °C \(Windows 센서\)', 'Graphics card $1 °C (Windows sensor)'),
    @('RE:그래픽카드 ([\d\.]+) °C', 'Graphics card $1 °C'),
    @('RE:그래픽카드 온도 높음: ([\d\.]+) °C', 'Graphics card temperature high: $1 °C'),
    @('RE:메인보드 온도 센서 ([\d\.]+) °C', 'Motherboard sensor $1 °C'),
    @('RE:오버클럭/튜닝 도구 실행 중: ', 'Overclocking/tuning tool running: '),
    @('RE:오버클럭 도구 실행 중: ', 'Overclocking tool running: '),
    @('RE:그래픽 드라이버가 오래됨 \((\d{4}-\d{2}-\d{2})\)', 'Graphics driver is old ($1)'),
    @('RE: 드라이버를 최신 안정 버전으로 업데이트하세요\.', ': update the driver to the latest stable version.'),
    @('RE:메인보드 BIOS 가 오래됨 \((\d{4}-\d{2}-\d{2})\)', 'Motherboard BIOS is old ($1)'),
    @('RE:일부 항목 수집 실패 (\d+) 건', 'Some items could not be collected: $1'),
    @('RE:최근 (\d+) ?일간 심각한 문제 기록 없음', 'No serious problems recorded in the last $1 days'), @(' (남아 있는 기록 기준)', ' (based on the remaining records)'),
    @('RE:Windows 기록이 최근 (\d+) 일 분량만 남아 있음 \(요청 (\d+) 일\)', 'Windows logs only cover the last $1 days (requested $2)'),
    @('RE:Windows 기록이 최근 하루도 안 되는 분량만 남아 있음 \(요청 (\d+) 일\)', 'Windows logs cover less than a day (requested $1)'),
    @('RE:([\d\-]+ [\d:]+) 에 기록이 지워짐 \(정리 프로그램 등\)\. ', 'Logs were cleared on $1 (cleanup tool etc.). '),
    @('RE:Windows 설치·대형 업데이트\(([\d\-]+ [\d:]+)\) 이후 기록만 있음\. ', 'Only records since Windows was installed or feature-updated ($1). '),
    @('RE:기록 크기 한도\(([\d.]+) MB\)로 오래된 기록이 덮어써짐\. ', 'Older records were overwritten by the log size limit ($1 MB). '),
    @('그 이전의 꺼짐·블루스크린·하드웨어 오류는 확인할 수 없습니다. 증상이 계속되면 정밀 검사(블랙박스)로 직접 확인하세요.', 'Shutdowns, blue screens and hardware errors before that cannot be checked. If symptoms continue, confirm them directly with a detailed test (blackbox).'),
    @('판단 보류 (Windows 기록이 지워짐)', 'On hold (Windows logs were cleared)'),
    @('RE:프로그램 기록\(Application\)이 ([\d\- :]+) 에 지워짐', 'The application log (Application) was cleared at $1'),
    @('프로그램 충돌과 그래픽 드라이버 오류 보고(LiveKernelEvent)는 그 뒤 것만 셉니다. 꺼짐·블루스크린·하드웨어 오류(System 기록)는 그대로 남아 있습니다.', 'App crashes and graphics driver error reports (LiveKernelEvent) are counted only from then on. Shutdowns, blue screens and hardware errors (System log) are still intact.'),
    @('RE:ID ([\d,]+) 제외', 'excluding ID $1'),
    @('RE:지난 검사\(([\d\- :]+) · (\d+)점\) 이후 기록 일부가 남아 있지 않아 비교할 수 없음', 'Cannot compare with the last scan ($1 · score $2): some records since then are missing'),
    @('RE:지난 검사\(([\d\- :]+)\) 이후 기록 일부가 남아 있지 않아 비교할 수 없음', 'Cannot compare with the last scan ($1): some records since then are missing'),
    @('RE:Windows 기록이 ([\d\- :]+) 부터만 남아 있어\(지워졌거나 덮어써짐\) 그 전에 생긴 문제는 알 수 없습니다\.', 'Windows logs only go back to $1 (cleared or overwritten), so problems before that cannot be known.'),
    @('증상이 계속되면 정밀 검사(블랙박스)로 직접 확인하세요.', 'If symptoms continue, confirm them directly with a detailed test (blackbox).'),
    @('RE:일부 Windows 기록을 읽지 못함 \((\d+) 건\)', 'Some Windows logs could not be read ($1)'), @('권한 없음', 'access denied'), @('읽기 오류', 'read error'),
    @(' — 이 기록에 남는 문제는 보고서에 빠졌을 수 있습니다.', ' — problems recorded in these logs may be missing from the report.'),
    @('RE:일부 기록은 최근 것만 읽음 \((\d+) 종류\)', 'Only the most recent records were read for some logs ($1 kinds)'), @('RE:: 최근 (\d+) 건까지', ': latest $1 only'),
    @(' — 그보다 오래된 같은 종류 기록은 세지 않았습니다.', ' — older records of the same kind were not counted.'),
    @('Windows 기록 범위', 'Windows log coverage'), @('RE:가장 오래된 기록 ([\d\-]+ [\d:]+)', 'oldest record $1'), @('RE: · 기록 (\d+) 건', ' · $1 records'), @(' · 가득 참', ' · full'), @('RE: · ([\d\-]+ [\d:]+) 에 지워짐', ' · cleared on $1'),
    @('BitLocker 복구 키(숫자 암호) 없음 — BIOS 작업 전에 복구 키를 만들어 백업하세요', 'No BitLocker recovery password - create and back up a recovery key before any BIOS work'),
    @('BitLocker 암호화 켜짐 — BIOS 업데이트·초기화·메인보드 교체 전에 복구 키(48자리)를 확인하세요', 'BitLocker is on - confirm the 48-digit recovery key before BIOS updates, CMOS resets or board replacement'),
    @('BitLocker 일시 중단 상태', 'BitLocker is suspended'),
    @('BitLocker 켜짐: BIOS 업데이트·초기화·메인보드 교체 전에 48자리 복구 키를 먼저 확인하세요', 'BitLocker is on: confirm the 48-digit recovery key before BIOS updates, CMOS resets or board replacement'),
    @('BitLocker 켜짐 · 복구 키 없음: BIOS 업데이트·초기화·메인보드 교체 전에 복구 키를 만들어 백업하세요', 'BitLocker is on with no recovery key: create and back up a recovery key before BIOS updates, CMOS resets or board replacement'),
    @(' (복구 키가 있는지는 확인하지 못함)', ' (whether a recovery key exists could not be checked)'),
    @('켜짐 (복구 키 확인 못 함)', 'On (recovery key not checked)'), @(' · 암호화 진행 중', ' · encryption in progress'),
    @('시스템 드라이브가 BitLocker 로 암호화돼 있는데 48자리 복구 키가 없습니다.', 'The system drive is encrypted with BitLocker but has no 48-digit recovery key.'),
    @('시스템 드라이브가 BitLocker 로 암호화돼 있습니다.', 'The system drive is encrypted with BitLocker.'),
    @('BIOS 업데이트·설정 초기화(CMOS)·메인보드나 CPU 교체 뒤에는 복구 키를 묻는 화면이 뜰 수 있고, 키가 없으면 데이터를 잃습니다.', 'After a BIOS update, a settings reset (CMOS) or a board or CPU swap, Windows may ask for the recovery key, and without it the data is lost.'),
    @('RE:관리자 명령 프롬프트에서 ''manage-bde -protectors -add ([A-Za-z]:) -RecoveryPassword'' 로 복구 키를 만들고 Microsoft 계정·USB·종이에 백업하세요 \(이 프로그램은 설정을 바꾸지 않습니다\)\.', 'Create one from an administrator command prompt with ''manage-bde -protectors -add $1 -RecoveryPassword'' and back it up to your Microsoft account, a USB stick or paper (this program changes no settings).'),
    @('복구 키는 Microsoft 계정(account.microsoft.com → 장치 → 복구 키)이나 회사 계정·인쇄본·USB 에 있습니다.', 'The recovery key is in your Microsoft account (account.microsoft.com -> Devices -> Recovery keys), a work account, a printout or a USB stick.'),
    @(' (관리자 권한 없이 확인해 복구 키가 있는지는 확인하지 못함)', ' (checked without administrator rights, so whether a recovery key exists is unknown)'),
    @('드라이브는 암호화돼 있지만 보호가 잠시 꺼져 있어 지금은 BIOS 작업으로 복구 화면이 뜨지 않습니다. 보호가 다시 켜지면(재부팅·Microsoft 계정 로그인 뒤) 같은 주의가 필요하니 복구 키를 미리 확인해 두세요.', 'The drive is encrypted but protection is paused, so BIOS work will not trigger recovery right now. Once protection resumes (after a reboot or a Microsoft account sign-in) the same care is needed, so confirm the recovery key in advance.'),
    @('켜짐 (복구 키 있음)', 'On (recovery key present)'), @('켜짐 (복구 키 없음)', 'On (no recovery key)'), @('켜짐 (복구 키 확인은 관리자 권한 필요)', 'On (checking the recovery key needs administrator rights)'),
    @('일시 중단', 'Suspended'), @('알 수 없음 (관리자 권한 필요)', 'Unknown (administrator rights needed)'), @('알 수 없음', 'Unknown'),
    @('RE:지난 검사\(([\d\- :]+) · (\d+)점\) 이후 새로 생긴 문제 없음 ✓', 'No new problems since the last scan ($1 · score $2) ✓'),
    @('RE:지난 검사\(([\d\- :]+) · (\d+)점\) 이후 새 문제 (\d+) 건', '$3 new problem(s) since the last scan ($1 · score $2)'),
    @('RE:지난 검사\(([\d\- :]+)\) 이후 새 문제 (\d+) 건', '$2 new problem(s) since the last scan ($1)'),
    @('RE:지난 검사\(([\d\- :]+)\) 이후 새 문제 없음', 'No new problems since the last scan ($1)'),
    @('RE:상태 점수: (\d+)/100 \((.+?)\)', 'Health score: $1/100 ($2)'),
    @('RE:최근 (\d+) ?일 분석', 'last $1 days analyzed'),
    @('RE: · 최근 (\d+)일', ' · last $1 days'),
    @('RE:\(빌드 ([\w.]*)\)', '(build $1)'),
    @('RE:(\d+)코어 / (\d+)스레드', '$1 cores / $2 threads'),
    @('RE:(\d+)점\(가능성 ', '$1 pts (likelihood '),
    @('RE:지금 할 일: ', 'Do this now: '),
    @('RE:\(([^가-힣()]+(?:\([^가-힣()]*\))?[^가-힣()]*) 의심\)', '($1 suspected)'),
    @('RE:수집 중 \((\d+)/(\d+)\): ', 'Collecting ($1/$2): '),
    @('RX:(\d+)일$', '$1 days'), @('RX:(\d+) ?건', '$1'), @('RX:(\d+) ?회', '×$1'), @('RX:(\d+)점(?![가-힣])', '$1 pts'),
    @('RE:어댑터 (\d+)', 'Adapter $1'),
    @('RE:배율 (\d+)%', 'Scale $1%'),
    @('RE:(\d+) 개 \(가상 머신에서는 0 이 정상\)', '$1 (0 is normal on a virtual machine)'),
    @('RE: — 최근 (\d+) 일 분석', ' — analyzing the last $1 days'),

    # ---- 원인·등급
    @('파워(전원 공급)', 'Power supply (PSU)'), @('그래픽카드 하드웨어/VRAM', 'Graphics card hardware/VRAM'), @('기타 드라이버/소프트웨어', 'Other drivers/software'),
    @('RAM(메모리)', 'RAM (memory)'), @('CPU·오버클럭·전압', 'CPU · overclock · voltage'), @('과열(쿨링)', 'Overheating (cooling)'), @('저장장치(SSD/HDD)', 'Storage (SSD/HDD)'),
    @('가능성 높음', 'likelihood high'), @('가능성 중간', 'likelihood medium'), @('가능성 낮음', 'likelihood low'),
    @('점검 필요', 'Needs attention'),

    # ---- 블루스크린·Xid 설명
    @('그래픽카드가 응답하지 않아 복구에 실패', 'Graphics card stopped responding and recovery failed'), @('그래픽카드 응답 시간 초과', 'Graphics card response timeout'),
    @('그래픽 스케줄러 오류', 'Graphics scheduler error'), @('그래픽 메모리 관리 오류', 'Graphics memory management error'), @('그래픽 엔진 응답 없음', 'Graphics engine not responding'),
    @('복구 불가능한 하드웨어 오류', 'Uncorrectable hardware error'), @('CPU 코어가 응답하지 않음', 'A CPU core stopped responding'), @('메모리 관리 오류', 'Memory management error'),
    @('잘못된 메모리 접근', 'Invalid memory access'), @('메모리 페이지 목록 손상', 'Memory page list corrupted'), @('메모리 풀 손상', 'Memory pool corrupted'),
    @('드라이버의 잘못된 메모리 요청', 'Invalid memory request by a driver'), @('커널 데이터 손상 감지', 'Kernel data corruption detected'), @('드라이버/메모리 접근 오류', 'Driver/memory access error'),
    @('드라이버 메모리 접근 오류', 'Driver memory access error'), @('시스템 서비스 예외 (그래픽 드라이버에서 흔함)', 'System service exception (common with graphics drivers)'),
    @('드라이버 예외 처리 실패', 'Unhandled driver exception'), @('커널 모드 예외', 'Kernel-mode exception'), @('절전/전원 전환 중 드라이버 문제', 'Driver problem during a sleep/power transition'),
    @('드라이버 또는 SSD 펌웨어 응답 지연', 'Driver or SSD firmware not responding in time'), @('디스크에서 데이터를 읽지 못함', 'Could not read data from disk'), @('디스크 읽기 오류', 'Disk read error'),
    @('핵심 프로세스 종료 (디스크 문제에서 흔함)', 'Critical process terminated (common with disk problems)'), @('핵심 시스템 프로세스 종료', 'Critical system process died'),
    @('부팅 디스크 접근 불가', 'Boot disk inaccessible'), @('저장소 관리 예외', 'Storage management exception'), @('CPU 예외 (하드웨어·RAM·오버클럭)', 'CPU exception (hardware, RAM, overclock)'), @('커널 데이터 손상 (RAM·드라이버)', 'Kernel data corruption (RAM, driver)'), @('커널 메모리 손상 (드라이버·RAM)', 'Kernel memory corruption (driver, RAM)'), @('보안 커널 오류 (드라이버·가상화 기반 보안)', 'Secure kernel error (driver, virtualization-based security)'), @('파일 시스템(NTFS) 오류', 'File system (NTFS) error'), @('Windows 핵심 프로세스 종료 (시스템 파일·디스크)', 'Critical Windows process terminated (system files, disk)'), @('그래픽 커널 치명 오류', 'Fatal graphics kernel error'), @('장치 드라이버(WDF) 규칙 위반', 'Device driver (WDF) rule violation'), @('USB 3 장치·드라이버 오류', 'USB 3 device/driver error'), @('절전(모던 스탠바이) 중 드라이버 응답 없음', 'Driver unresponsive during sleep (modern standby)'), @('시스템 전체 응답 없음 (하드웨어·드라이버)', 'Whole system unresponsive (hardware, driver)'), @('BlueScreenView 로 원인 드라이버 확인 권장', 'Check the faulting driver with BlueScreenView'),
    @('그래픽 엔진 예외 (주로 앱/드라이버)', 'Graphics engine exception (usually app/driver)'), @('GPU 작업 시간 초과 (드라이버 멈춤)', 'GPU work timeout (driver hang)'), @('GPU 명령 전달 오류 (PCIe·전원 불안정 가능)', 'GPU command delivery error (possible PCIe/power instability)'), @('GSP 내부 오류', 'GSP internal error'), @('GPU 복구 필요 (재부팅·리셋 요구)', 'GPU recovery required (reboot/reset needed)'), @('GPU 메모리 페이지 오류 (주로 앱/드라이버)', 'GPU memory page fault (usually app/driver)'),
    @('GPU 작업 중단 (앱 오류)', 'GPU stopped processing (app error)'), @('작업 강제 종료', 'Work forcibly terminated'), @('VRAM 더블비트 ECC 오류', 'VRAM double-bit ECC error'),
    @('내부 마이크로컨트롤러 정지', 'Internal microcontroller halt'), @('VRAM 페이지 퇴출(ECC)', 'VRAM page retirement (ECC)'), @('VRAM 페이지 퇴출 실패', 'VRAM page retirement failure'),
    @('NVLink 오류', 'NVLink error'), @('그래픽카드가 PCIe 버스에서 떨어짐', 'Graphics card fell off the PCIe bus'), @('높은 단일비트 ECC 오류율', 'High single-bit ECC error rate'),
    @('VRAM 오류 격리됨', 'VRAM error contained'), @('VRAM 오류 격리 실패', 'VRAM error not contained'), @('GSP 응답 시간 초과', 'GSP response timeout'),

    # ---- 해결 순서
    @('멀티탭을 빼고 벽 콘센트에 직접 연결해 보기', 'Plug the PC directly into the wall instead of a power strip'),
    @('그래픽카드 보조전원(8핀)을 한 줄 케이블이 아니라 각각 별도 케이블로 연결', 'Use separate cables for each graphics card power connector (8-pin), not one daisy-chained cable'),
    @('파워 정격 용량 확인: 그래픽카드 권장 파워 이상인지 (예: RTX 4070 → 650W 이상)', 'Check PSU wattage meets the graphics card recommendation (e.g. RTX 4070 → 650 W or more)'),
    @('메뉴의 "부하 테스트(OCCT Power)" 중 꺼지면 파워 교체 1순위 (5년 이상 사용 파워는 특히 의심)', 'If the PC shuts off during the "OCCT Power" load test, replace the PSU first (especially if older than 5 years)'),
    @('그래픽카드 오버클럭/언더볼트 설정 해제 (MSI Afterburner 기본값)', 'Remove graphics card overclock/undervolt (reset MSI Afterburner to defaults)'),
    @('VRAM 검사(memtest_vulkan) 10분 이상 실행 → error 가 나오면 VRAM 불량', 'Run the VRAM test (memtest_vulkan) for 10+ minutes → any "error" means faulty VRAM'),
    @('그래픽카드를 뽑았다 다시 장착, 슬롯/보조전원 단자 확인', 'Reseat the graphics card and check the slot and power connectors'),
    @('그래도 반복되면 그래픽카드 A/S (진단 보고서 첨부)', 'If it keeps happening, send the card for warranty repair (attach this report)'),
    @('그래픽 드라이버를 최신 "안정" 버전으로 (최근 업데이트 후 문제라면 이전 버전으로)', 'Install the latest stable graphics driver (or roll back if problems started after an update)'),
    @('DDU(Display Driver Uninstaller)로 안전모드에서 완전 삭제 후 재설치', 'Fully remove the driver with DDU (Display Driver Uninstaller) in Safe Mode, then reinstall'),
    @('그래픽 설정의 오버레이/녹화 기능(GeForce Experience, Adrenalin) 끄기', 'Turn off overlay/recording features (GeForce Experience, Adrenalin)'),
    @('계속되면 그래픽카드 하드웨어 점검(VRAM 검사)으로 진행', 'If it continues, move on to hardware checks (VRAM test)'),
    @('BIOS 에서 XMP/EXPO(메모리 오버클럭) 끄고 사용해 보기', 'Disable XMP/EXPO (memory overclock) in the BIOS and try again'),
    @('Windows 메모리 진단 실행 (메뉴) → 더 정밀하게는 MemTest86 USB 부팅 4회 이상', 'Run Windows Memory Diagnostic (menu) → for more depth, MemTest86 from USB, 4+ passes'),
    @('RAM 을 한 개씩만 꽂아 테스트해 불량 모듈 찾기', 'Test one RAM stick at a time to find the faulty module'),
    @('메인보드 BIOS 업데이트', 'Update the motherboard BIOS'),
    @('BIOS 기본값(Load Optimized Defaults)으로 초기화 → 오버클럭/언더볼트 해제', 'Reset BIOS to defaults (Load Optimized Defaults) → removes overclock/undervolt'),
    @('메인보드 BIOS 최신 버전으로 업데이트 (Intel 13·14세대는 마이크로코드 업데이트 필수)', 'Update the motherboard BIOS (mandatory microcode update for Intel 13th/14th gen)'),
    @('CPU 온도와 전압을 HWiNFO 로 확인', 'Check CPU temperature and voltage with HWiNFO'), @('계속되면 CPU/메인보드 점검', 'If it continues, have the CPU/motherboard checked'),
    @('케이스 내부 먼지 청소, 팬이 모두 도는지 확인', 'Clean dust inside the case and make sure every fan spins'),
    @('HWiNFO 로 부하 중 CPU/GPU 온도 확인 (GPU 85°C·CPU 95°C 이상이면 위험)', 'Check CPU/GPU temperatures under load with HWiNFO (GPU 85 °C / CPU 95 °C or more is dangerous)'),
    @('써멀 페이스트 재도포, 케이스 공기 흐름 개선', 'Re-apply thermal paste and improve case airflow'),
    @('중요한 자료를 즉시 백업', 'Back up important data now'), @('CrystalDiskInfo 로 SMART 상태 확인 (주의/나쁨이면 교체)', 'Check SMART with CrystalDiskInfo (replace if Caution/Bad)'),
    @('SSD 펌웨어 업데이트, SATA 케이블 교체', 'Update SSD firmware, replace the SATA cable'), @('관리자 명령 프롬프트에서 chkdsk C: /scan 실행', 'Run chkdsk C: /scan in an administrator command prompt'),
    @('BlueScreenView 로 블루스크린 원인 드라이버(.sys) 확인 (메뉴)', 'Find the faulting driver (.sys) with BlueScreenView (menu)'),
    @('해당 드라이버(칩셋·랜·사운드·보안프로그램) 업데이트 또는 제거', 'Update or remove that driver (chipset, network, audio, security software)'),
    @('관리자 명령 프롬프트: sfc /scannow 후 DISM /Online /Cleanup-Image /RestoreHealth', 'Administrator command prompt: sfc /scannow, then DISM /Online /Cleanup-Image /RestoreHealth'),
    @('최근 설치한 프로그램/드라이버가 있다면 제거 또는 시스템 복원', 'Uninstall recently installed programs/drivers or use System Restore'),

    # ---- 발견 사항 (고정 문구)
    @('블루스크린 없이 꺼짐 (과열 보호 차단 가능)', 'Power-off without blue screen (possible thermal shutdown)'),
    @('블루스크린 기록 없이 전원이 끊긴 것처럼 꺼진 기록입니다. 파워 부족·노후, 과열 보호, 전원 케이블/멀티탭 접촉 불량에서 전형적으로 나타납니다.', 'The PC turned off as if power was cut, with no blue screen. Typical of a weak or aging PSU, thermal protection, or a loose power cable/power strip.'),
    @('블루스크린 코드가 매번 다름 (RAM 불량의 전형적 특징)', 'Blue screen codes differ every time (typical of faulty RAM)'),
    @('VRAM(그래픽 메모리) 오류 신호', 'VRAM (graphics memory) error signals'),
    @('그래픽카드가 연결에서 떨어짐 (Xid 79)', 'Graphics card dropped off the bus (Xid 79)'),
    @('전원 공급 불안정, 슬롯 접촉, 과열에서 주로 발생합니다. 보조전원 케이블과 파워를 먼저 점검하세요.', 'Usually caused by unstable power, a poor slot contact, or overheating. Check the power cables and PSU first.'),
    @('그래픽카드가 오류를 낸 뒤 바로 전원이 꺼졌습니다. 게임 등 고부하에서 파워가 버티지 못하거나 그래픽카드 자체 문제일 가능성이 큽니다.', 'The PC lost power right after a graphics error. Most likely the PSU cannot handle high load (e.g. games) or the graphics card itself is faulty.'),
    @('그래픽 드라이버 설치 직후(3일 이내)부터 문제 시작', 'Problems began within 3 days of a graphics driver install'),
    @('그래픽 드라이버 설치 직후부터 문제 시작', 'Problems began right after a graphics driver install'),
    @(' PCIe 수정 오류만 있다면 대개 가벼운 문제입니다 (BIOS 에서 PCIe 세대를 Gen4/Gen3 로 고정하면 사라지는 경우가 많음).', ' Corrected PCIe errors alone are usually minor (often fixed by forcing PCIe Gen4/Gen3 in the BIOS).'),
    @('Windows 메모리 진단에서 RAM 오류 발견', 'Windows Memory Diagnostic found RAM errors'), @('Windows 메모리 진단에서 오류 발견', 'Windows Memory Diagnostic found errors'),
    @('RAM 불량이 거의 확실합니다. 한 개씩 꽂아 불량 모듈을 찾고 교체하세요.', 'Faulty RAM is almost certain. Test one stick at a time and replace the bad module.'),
    @('XMP/EXPO(메모리 오버클럭) 사용 중 + 메모리 관련 오류', 'XMP/EXPO (memory overclock) enabled + memory-related errors'),
    @('XMP/EXPO(메모리 오버클럭) 사용 중으로 보임', 'XMP/EXPO (memory overclock) appears to be enabled'),
    @('대부분 문제없지만, 불안정하면 BIOS 에서 XMP/EXPO 를 끄고 테스트해 보세요.', 'Usually fine, but if the PC is unstable, disable XMP/EXPO in the BIOS and test.'),
    @('블루스크린 덤프 저장이 꺼져 있음', 'Blue screen dump saving is turned off'),
    @('블루스크린이 나도 원인 기록이 남지 않습니다. 시스템 속성 > 고급 > 시작 및 복구 > "디버깅 정보 쓰기"를 "작은 메모리 덤프" 또는 "자동 메모리 덤프"로 바꾸세요.', 'Blue screens leave no cause record. Go to System Properties > Advanced > Startup and Recovery and set "Write debugging information" to "Small memory dump" or "Automatic memory dump".'),
    @('페이지 파일(가상 메모리)이 꺼져 있음', 'Page file (virtual memory) is turned off'),
    @('페이지 파일이 없으면 블루스크린 덤프를 저장하지 못하고, 메모리 부족 시 프로그램이 갑자기 종료될 수 있습니다. "시스템이 관리하는 크기"로 켜 두세요.', 'Without a page file, blue screen dumps cannot be saved and programs may close suddenly when memory runs low. Set it to "System managed size".'),
    @('가상 머신에서 실행됨', 'Running in a virtual machine'),
    @('가상 머신은 실제 하드웨어 정보를 보여 주지 않아 RAM/온도/그래픽카드 진단이 제한됩니다.', 'Virtual machines hide real hardware details, so RAM/temperature/graphics checks are limited.'),
    @('서로 다른 RAM 모듈 혼용', 'Mixed RAM modules'), @('서로 다른 RAM 모듈을 섞어 사용 중', 'Different RAM modules are mixed'),
    @('용량/제품이 다른 RAM 혼용은 불안정의 원인이 될 수 있습니다.', 'Mixing RAM of different sizes/models can cause instability.'),
    @('SSD 수명 거의 소진', 'SSD nearly worn out'), @('교체를 준비하세요.', 'Plan a replacement.'), @('SSD 고온', 'SSD hot'),
    @('NVMe 방열판/공기 흐름을 확인하세요.', 'Check the NVMe heatsink/airflow.'), @('하드디스크 앞쪽 케이스 팬·공기 흐름을 확인하세요.', 'Check the front case fan/airflow over the hard disk.'), @('HDD 고온', 'HDD hot'),
    @('디스크/컨트롤러 오류는 멈춤·블루스크린의 원인이 됩니다. 케이블·펌웨어·SMART 를 확인하세요.', 'Disk/controller errors cause freezes and blue screens. Check cables, firmware and SMART.'),
    @('거의 쉬는 상태인데 온도가 높습니다. 팬 고장이나 먼지 막힘을 확인하세요.', 'Hot while nearly idle. Check for a failed fan or dust buildup.'),
    @('부하 중 온도입니다. 85°C 이상이 계속되면 쿨링을 개선하세요.', 'This is under load. If it stays above 85 °C, improve cooling.'),
    @('검사 시점의 온도입니다. 부하가 거의 없는데도 이 정도라면 팬·먼지·써멀을 점검하세요.', 'Temperature at scan time. If this hot with little load, check fans, dust and thermal paste.'),
    @('HWiNFO 로 CPU 온도를 확인하세요.', 'Check the CPU temperature with HWiNFO.'),
    @('오버클럭·언더볼트 설정을 기본값으로 돌려 테스트해 보세요.', 'Reset overclock/undervolt settings to default and test.'),
    @('그래픽 드라이버가 1년 이상 오래됨', 'Graphics driver is over a year old'),
    @('Intel 13·14세대 CPU + 크래시 (알려진 불안정 이슈)', 'Intel 13th/14th gen CPU + crashes (known instability issue)'),
    @('Intel 13·14세대 CPU', 'Intel 13th/14th gen CPU'),
    @('BIOS 를 최신(마이크로코드 0x12F 이상 포함)으로 업데이트하세요. 구버전 BIOS 는 CPU 불안정/열화 문제가 알려져 있습니다.', 'Update the BIOS to the latest version (microcode 0x12F or newer). Older BIOS versions have known CPU instability/degradation issues.'),
    @('RE:Intel 13·14세대 전압 문제: BIOS 업데이트 필요 \(마이크로코드 (0x[0-9A-F]+) → (0x[0-9A-F]+) 이상\)', 'Intel 13th/14th gen voltage issue: BIOS update needed (microcode $1 → $2 or later)'),
    @('RE:Intel 13·14세대 전압 문제 대상 CPU — 마이크로코드 (0x[0-9A-F]+) \(근본 수정 적용, (0x[0-9A-F]+) 이상 권장\)', 'Intel 13th/14th gen CPU affected by the voltage issue — microcode $1 (root-cause fix applied, $2 or later recommended)'),
    @('RE:Intel 13·14세대 전압 문제 대상 CPU — 마이크로코드 (0x[0-9A-F]+) \(보호 적용됨\)', 'Intel 13th/14th gen CPU affected by the voltage issue — microcode $1 (protection applied)'),
    @('RE:마이크로코드 (0x[0-9A-F]+) 인데도 CPU 오류 — Intel 13·14세대 CPU 가 이미 열화됐을 수 있음', 'CPU errors despite microcode $1 — the Intel 13th/14th gen CPU may already be degraded'),
    @('RE:메인보드 제조사 사이트에서 마이크로코드 (0x[0-9A-F]+) 이상이 들어간 최신 BIOS 로 업데이트하고, BIOS 에서 ''Intel 기본 설정\(Intel Default Settings\)''을 쓰세요\.', 'Update to the latest BIOS with microcode $1 or later from the motherboard maker''s website, and use ''Intel Default Settings'' in the BIOS.'),
    @('RE:Intel 은 지금 며칠씩 켜 두고 가벼운 작업만 할 때를 보완한 마이크로코드 (0x[0-9A-F]+) 이상을 권장합니다\.', 'Intel now recommends microcode $1 or later, which adds a fix for systems left on for days under light work.'),
    @('RE:Intel 이 권장하는 마이크로코드\((0x[0-9A-F]+) 이상\)가 적용되어 있습니다\.', 'The microcode Intel recommends ($1 or later) is applied.'),
    @('RE: \(BIOS 가 넣은 것은 (0x[0-9A-F]+) — Windows 가 더 새 마이크로코드를 넣음\)', ' (BIOS provided $1 — Windows loaded newer microcode)'),
    @('이 CPU 는 Intel 이 인정한 전압(Vmin) 불안정 문제 대상인데, 지금 마이크로코드에는 근본 수정(0x12B)이 없습니다.', 'This CPU is covered by the voltage (Vmin) instability issue Intel acknowledged, and its current microcode lacks the root-cause fix (0x12B).'),
    @('마이크로코드는 더 나빠지는 것을 막을 뿐 이미 열화된 CPU 를 고치지는 못합니다.', 'Microcode only stops further damage; it cannot repair a CPU that has already degraded.'),
    @(' 이미 CPU 오류가 기록되어 있으니, 업데이트 뒤에도 계속되면 ', ' CPU errors are already recorded; if they continue after the update, '),
    @('CPU 보증(RMA) 문의: 정품 박스 CPU 는 Intel 고객지원, 벌크(트레이) CPU 는 구입처, 완제품 PC 는 제조사. Intel 은 이 CPU 들의 보증을 2년 연장했습니다(구입일로부터 최대 5년).', 'contact CPU warranty (RMA) support: Intel Customer Support for boxed CPUs, the seller for tray CPUs, the PC maker for prebuilt PCs. Intel extended the warranty on these CPUs by 2 years (up to 5 years from purchase).'),
    @('전압 문제 보호는 적용되어 있지만 CPU 오류(WHEA 18·19, 블루스크린 0x124·0x101, 잘못된 CPU 명령, 연산 검증 오류)가 기록되었습니다. 이미 열화된 CPU 는 마이크로코드로 고쳐지지 않습니다.', 'The voltage-issue protection is applied, but CPU errors were recorded (WHEA 18/19, blue screen 0x124/0x101, illegal CPU instruction, compute check errors). Microcode cannot repair a CPU that has already degraded.'),
    @('RE:먼저 마이크로코드 (0x[0-9A-F]+) 이상이 들어간 BIOS 로 업데이트하세요\.', 'First update to a BIOS with microcode $1 or later.'),
    @(' BIOS 를 기본값으로 초기화(XMP 끄기)하고 다시 시험해도 계속되면 ', ' If errors continue after resetting the BIOS to defaults (XMP off) and retesting, '),
    @('근본 수정(0x12B)은 적용되어 있습니다.', 'The root-cause fix (0x12B) is applied.'),
    @("BIOS 에서 'Intel 기본 설정(Intel Default Settings)'을 쓰면 더 안전합니다.", "Using 'Intel Default Settings' in the BIOS is safer."),
    @(' BitLocker 가 켜져 있으니 BIOS 업데이트 전에 48자리 복구 키를 먼저 확인하세요.', ' BitLocker is on, so check the 48-digit recovery key before updating the BIOS.'),
    @('잘못된 CPU 명령(Illegal instruction) — CPU 불안정(전압·오버클럭) 또는 드라이버', 'Illegal CPU instruction — CPU instability (voltage/overclock) or a driver'),
    @('CPU 서명 / 마이크로코드', 'CPU signature / microcode'), @(' · 마이크로코드 ', ' · microcode '),
    @('안정성 개선이 포함된 최신 BIOS 를 확인하세요.', 'Check for a newer BIOS with stability fixes.'),
    @('빠른 시작(Fast Startup) 켜짐', 'Fast Startup is on'),
    @('종료/부팅 관련 문제가 있으면 제어판 > 전원 옵션에서 "빠른 시작 켜기"를 꺼 보세요.', 'If you have shutdown/boot problems, turn off "Fast startup" in Control Panel > Power Options.'),
    @('관리자 권한 없이 실행됨', 'Ran without administrator rights'),
    @('일부 기록(덤프 파일 등)을 읽지 못했을 수 있습니다. 원클릭검사.bat 으로 실행하세요.', 'Some records (dump files, etc.) may not have been read. Run it with the launcher .bat file.'),
    @('증상이 계속된다면 VRAM 검사와 RAM 검사로 직접 부하 테스트를 해 보세요. 기록이 남지 않는 순간 정전(파워 문제)일 수도 있습니다.', 'If symptoms continue, run the VRAM and RAM tests yourself. Instant power loss (a PSU problem) can leave no record.'),

    # ---- 보고서 화면
    @('PC 진단 보고서', 'PC Diagnostic Report'), @('가장 의심되는 원인', 'Most likely causes'), @('뚜렷한 원인 후보가 없습니다.', 'No clear cause candidates.'),
    @('점수는 기록된 증거의 강도입니다 (100 = 매우 강함). 해결 순서대로 하나씩 시도하고 다시 검사해 보세요.', 'Scores show the strength of recorded evidence (100 = very strong). Try the fixes in order and scan again.'),
    @('발견 사항', 'Findings'), @('날짜별 기록', 'Timeline'), @('A/S · 상담용 요약', 'Summary for support'),
    @('원격 상담을 받을 때는 이 요약과 함께, 보고서와 같은 폴더에 있는 같은 이름의 <b>.json</b> 파일을 보내 주세요 (상담사가 같은 보고서를 열어 볼 수 있습니다).', 'For remote support, send this summary together with the <b>.json</b> file of the same name in the report folder (the technician can open the same report).'),
    @('요약 복사', 'Copy summary'), @('복사했습니다', 'Copied'), @('Ctrl+C 로 복사하세요', 'Press Ctrl+C to copy'), @('인쇄 / PDF 저장', 'Print / Save PDF'), @('모두 펼치기', 'Expand all'),
    @('상세 기록', 'Details'), @('시스템 정보', 'System information'), @('메인보드', 'Motherboard'), @('마지막 부팅', 'Last boot'), @('전원 관리', 'Power plan'),
    @('빠른 시작', 'Fast startup'), @('켜짐', 'on'), @('꺼짐', 'off'), @('NVIDIA 실시간 상태', 'NVIDIA live status'), @('그래픽 센서 (Windows 제공)', 'Graphics sensors (from Windows)'),
    @('갑작스런 종료 (Kernel-Power 41)', 'Unexpected shutdowns (Kernel-Power 41)'), @('예기치 않은 종료(이벤트 6008):', 'Unexpected shutdowns (event 6008):'),
    @('그래픽 드라이버 오류 (TDR · Xid)', 'Graphics driver errors (TDR · Xid)'), @('하드웨어 오류 (WHEA)', 'Hardware errors (WHEA)'), @('디스크 오류 기록', 'Disk error records'),
    @('그래픽 드라이버 설치 이력 · 자주 충돌한 프로그램', 'Graphics driver installs · frequently crashing programs'), @('자주 충돌한 프로그램', 'Frequently crashing programs'),
    @('기간 내 설치 기록 없음', 'No installs in this period'), @('덤프 파일 없음', 'No dump files'), @('덤프 파일', 'Dump files'), @('기록 없음 ✓', 'No records ✓'),
    @('실행 기록 없음 (메뉴에서 실행 가능)', 'Never run (available from the menu)'), @('❌ 오류 발견', '❌ errors found'), @('✅ 오류 없음', '✅ no errors'),
    @('Windows 메모리 진단:', 'Windows Memory Diagnostic:'), @('날짜별 문제 기록', 'Problems by date'),
    @('조치가 효과를 보고 있는 것으로 보입니다. 며칠 더 사용한 뒤 다시 검사해 확인하세요.', 'The fix appears to be working. Use the PC for a few more days and scan again to confirm.'),
    @('문제가 아직 해결되지 않았습니다. 아래 1순위 원인의 다음 단계를 진행하세요.', 'The problem is not solved yet. Continue with the next step for the top cause below.'),
    @('이 보고서는 PC 안에서만 생성되었으며 어떤 정보도 외부로 전송되지 않았습니다.', 'This report was created entirely on this PC; nothing was sent anywhere.'),
    @('진단은 Windows 기록에 기반한 추정입니다. 하드웨어 교체 전에 정밀 검사(VRAM·RAM·부하 테스트)로 확인하세요.', 'This diagnosis is an estimate based on Windows records. Confirm with the detailed tests (VRAM, RAM, load) before replacing hardware.'),
    @('전원 끊김/멈춤', 'Power loss/freeze'), @('파워·과열·전원 접촉 의심', 'PSU, overheating or power contact suspected'),
    @('블루스크린 기록 없이', 'without a blue screen'), @('상담용', 'support'),
    @('의심 원인:', 'Likely causes:'), @('블루스크린 코드:', 'Blue screen codes:'), @('보드:', 'board:'),
    @('기록: 갑자기꺼짐', 'Records: power-offs'), @('그래픽오류', 'graphics errors'), @('디스크', 'disk'),
    # 표 머리글
    @('드라이버 날짜', 'Driver date'), @('속도 MHz (현재/정격)', 'Speed MHz (current/rated)'), @('사용시간(h)', 'Power-on (h)'), @('읽기오류', 'Read errors'), @('구성요소', 'Component'),
    @('전원버튼', 'Power button'), @('VRAM 사용', 'VRAM used'), @('전력 제한', 'Power limit'),
    @('사용률', 'Usage'), @('제조사', 'Maker'), @('프로그램', 'Program'), @('어댑터', 'Adapter'), @('그래픽카드', 'Graphics card'), @('그래픽 오류', 'Graphics errors'),
    @('갑자기 꺼짐', 'Sudden power-offs'), @('블루스크린', 'Blue screens'), @('그래픽 드라이버 오류', 'Graphics driver errors'), @('하드웨어 오류(WHEA)', 'Hardware errors (WHEA)'), @('디스크 오류', 'Disk errors'),
    @('저장장치', 'Storage'), @('드라이버', 'Driver'), @('그래픽 드라이버', 'Graphics driver'), @('그래픽', 'Graphics'),
    @('상태:', 'Status:'), @('근거', 'Evidence'), @('해결 순서', 'How to fix'), @('위험', 'Critical'), @('주의', 'Warning'), @('참고', 'Info'), @('정상', 'OK'), @('양호', 'Good'),
    @('시간', 'Time'), @('종류', 'Type'), @('추정', 'Likely'), @('코드', 'Code'), @('이름', 'Name'), @('설명', 'Description'), @('출처', 'Source'), @('내용', 'Message'),
    @('파일', 'File'), @('크기', 'Size'), @('슬롯', 'Slot'), @('용량', 'Size'), @('모델', 'Model'), @('상태', 'Status'), @('온도', 'Temp'), @('마모', 'Wear'),
    @('장치', 'Device'), @('팬', 'Fan'), @('횟수', 'Count'), @('클럭', 'Clock'), @('전력', 'Power'), @('예', 'yes'), @('높음', 'high'), @('중간', 'medium'), @('낮음', 'low'),
    @('(미상)', '(unknown)'), @('기타', 'Other'), @('코어 / ', ' cores / '), @('스레드', ' threads'),

    # ---- 화면(GUI)·콘솔·도구
    @('PC 원클릭 진단', 'PC One-Click Check'),
    @('갑자기 꺼짐 · 블루스크린 · 그래픽카드(VRAM) · RAM · 디스크 문제를 Windows 기록으로 분석합니다.', 'Finds causes of power-offs, blue screens, GPU/VRAM, RAM and disk issues.'),
    @('분석 기간', 'Period'), @('검사 시작', 'Start scan'), @('준비됨 (관리자 권한)', 'Ready (administrator)'),
    @('준비됨 — (주의) 관리자 권한이 아니어서 일부 항목이 빠질 수 있습니다', 'Ready — (note) not administrator, some items may be missing'),
    @('상태 점수', 'Health score'), @('의심 원인 / 발견 사항', 'Likely causes / findings'), @('점수', 'Score'), @('가능성', 'Likelihood'),
    @('보고서 열기', 'Open report'), @('저장 폴더 열기', 'Open folder'), @('정밀 검사 (공식 출처에서 받아 실행)', 'Detailed tests (downloaded from official sources)'),
    @('그래픽카드 VRAM 검사', 'Graphics VRAM test'), @('블루스크린 원인 드라이버', 'Blue screen driver check'), @('RAM 검사 (재부팅)', 'RAM test (reboot)'),
    @('온도·전압 모니터링', 'Temperature monitor'), @('파워·GPU 부하 테스트', 'PSU/GPU load test'),
    @('memtest_vulkan (GitHub 오픈소스) · NVIDIA/AMD/Intel', 'memtest_vulkan (GitHub open source) · NVIDIA/AMD/Intel'), @('Windows 메모리 진단 (기본 내장)', 'Windows Memory Diagnostic (built in)'),
    @('HWiNFO 공식 사이트', 'HWiNFO official site'), @('OCCT 공식 사이트', 'OCCT official site'),
    @("아래쪽 목록에서 빨간색으로 표시된 파일이 원인 후보입니다.`nnvlddmkm.sys=NVIDIA, amdkmdag.sys=AMD, ntoskrnl.exe=하드웨어/RAM 가능성.", "Files highlighted in red in the lower list are the suspects.`nnvlddmkm.sys=NVIDIA, amdkmdag.sys=AMD, ntoskrnl.exe=possibly hardware/RAM."),
    @("작업을 저장한 뒤 '지금 다시 시작하여 문제 확인'을 선택하세요.`n결과는 재부팅 후 이 프로그램을 다시 실행하면 보고서에 표시됩니다.", "Save your work, then choose 'Restart now and check for problems'.`nAfter rebooting, run this program again to see the result in the report."),
    @('공식 사이트에서 받아 "Sensors-only" 로 실행하세요.', 'Download it from the official site and run it in "Sensors-only" mode.'),
    @("'Power' 테스트 10~20분 중 꺼지면 파워 문제, 'VRAM' 테스트에서 오류면 그래픽카드 문제입니다.", "If the PC turns off during a 10–20 min 'Power' test, it's the PSU; errors in the 'VRAM' test point to the graphics card."),
    @('공식 다운로드 페이지를 열었습니다.', 'Opened the official download page.'), @('실행하지 못했습니다.', 'Could not start.'),
    @('분석 중...', 'Analyzing...'), @('검사 준비 중...', 'Preparing...'), @('검사 중', 'Scanning'), @('완료 — 보고서: ', 'Done — report: '),
    @('오류가 발생했습니다.', 'An error occurred.'), @('검사 중 오류가 발생했습니다.', 'An error occurred during the scan.'), @('화면을 여는 중 오류가 발생했습니다.', 'Could not open the window.'),
    @('로그:', 'Log:'), @('[원인]', '[cause]'), @('[위험]', '[critical]'), @('[주의]', '[warning]'), @('[정상]', '[ok]'),
    @('번호 선택', 'Choose a number'), @('보고서 다시 열기', 'Open report again'), @('종료', 'Exit'), @('정밀 검사', 'Detailed tests'), @('보고서:', 'Report:'), @('실패:', 'Failed:'),
    @('파일 무결성 검증 실패 (SHA256 불일치)', 'File integrity check failed (SHA-256 mismatch)'), @('실행 파일을 찾지 못했습니다.', 'Executable not found.'),
    @('Windows 용 파일을 찾지 못했습니다.', 'No Windows file found.'), @('릴리스 파일:', 'release files:'),
    @('Windows 에서만 검사할 수 있습니다. (-FromJson 으로 보고서 재생성은 가능)', 'Scanning works only on Windows. (-FromJson can still rebuild a report.)'),
    @('시스템 정보', 'System info'), @('갑작스런 종료 기록', 'Shutdown records'), @('블루스크린 기록', 'Blue screen records'), @('메모리 진단 결과', 'Memory diagnostic results'),
    @('드라이버 설치·앱 충돌·온도', 'Driver installs · app crashes · temperature'),
    @('RE:\[(.+?) 단계\] ', '[$1 stage] '),
    @('RE:블랙박스: RAM 검사에서 오류 (\d+) 건', 'Black box: RAM test found $1 errors'),
    @('RE:RAM 검사 오류 (\d+) 건 \(RAM 불량이 거의 확실\)', 'RAM test errors: $1 (faulty RAM almost certain)'),
    @('RE:CPU 부하 중 클럭이 (\d+)% 까지 떨어짐 \(과열·전력 제한\)', 'CPU clock fell to $1% under load (overheating/power limit)'),
    @('RE:블랙박스: 단계별 정밀 테스트 전 단계 통과 \((\d+) 분\)', 'Black box: passed every stage of the detailed test ($1 min)'),
    @('RE:단계 (\d+)/(\d+) · ', 'Stage $1/$2 · '),
    @('RE: · 남은 (\d+) 분 \(전체 (\d+)/(\d+) 분\)', ' · $1 min left (total $2/$3 min)'),
    @('RE: \(클럭 (\d+)%\)', ' (clock $1%)'),
    @('RE: · RAM 검사 ([\d\.]+) GB, 오류 (\d+) 건', ' · RAM test $1 GB, errors $2'),
    @('RE: · RAM 검사 ([\d\.]+) GB, 반복 (\d+) 회, 오류 (\d+) 건', ' · RAM test $1 GB, $2 passes, errors $3'),
    @('RE: · RAM 검사 ([\d\.]+) GB · (\d+) 스레드 · 반복 (\d+) 회 · 오류 (\d+) 건', ' · RAM test $1 GB · $2 threads · $3 passes · $4 errors'), @('RE: \(오류 비트 (0x[0-9A-F]+)\)', ' (error bits $1)'),
    @('RE:RAM 검사 오류 (\d+) 건 \(메모리 오류 확인 — RAM 불량 또는 XMP/EXPO·메모리 컨트롤러 불안정\)', 'RAM test errors: $1 (memory errors confirmed - faulty RAM or unstable XMP/EXPO / memory controller)'),
    @('RE: · ([\d\.]+) GB · (\d+) 스레드', ' · $1 GB · $2 threads'), @(' · 여유 메모리 부족 — 다른 프로그램을 닫고 다시', ' · not enough free memory - close other programs and retry'),
    @('Windows 안에서 메모리에 쓴 값과 다시 읽은 값이 달랐습니다 (메모리 오류 확인 — RAM 불량 또는 XMP/EXPO·메모리 컨트롤러 불안정). XMP/EXPO 를 끄고 다시 시험하세요 — 그래도 오류가 나오면 RAM 을 한 개씩 꽂아 불량 모듈을 찾으세요.', 'Values written to memory read back differently (memory errors confirmed - faulty RAM or unstable XMP/EXPO / memory controller). Disable XMP/EXPO and test again - if errors remain, test one stick at a time to find the bad module.'),
    @('RE:^표준 \(약 (\d+)분\)$', 'Standard (~$1 min)'), @('RE:^빠른 \(약 (\d+)분\)$', 'Quick (~$1 min)'), @('RE:^장시간 \(약 (\d+)분\)$', 'Long (~$1 min)'),
    @('RE:VRAM 단독 검사 \(memtest_vulkan, 약 (\d+) 분\)', 'VRAM-only test (memtest_vulkan, ~$1 min)'),
    @('RE:GPU 상시 기록: (\d+) 분 동안 이상 없음', 'GPU continuous log: no problems in $1 min'), @('RE:GPU 상시 기록: 그래픽카드 고온 \(최고 ([\d.]+) °C\)', 'GPU continuous log: graphics card running hot (max $1 °C)'),
    @('GPU 상시 기록: 그래픽카드 연결 끊김 (GPU is lost)', 'GPU continuous log: graphics card dropped off (GPU is lost)'), @('GPU 상시 기록: 하드웨어 감속 (전원 공급 불안정 의심)', 'GPU continuous log: hardware slowdown (unstable power suspected)'),
    @('GPU 상시 기록: 고온 상태에서 갑자기 꺼짐 (과열 의심)', 'GPU continuous log: shut off suddenly while hot (overheating suspected)'), @('GPU 상시 기록: 그래픽카드 고부하 중 갑자기 꺼짐 (파워 의심)', 'GPU continuous log: shut off suddenly under heavy graphics load (PSU suspected)'), @('GPU 상시 기록: 낮은 부하에서 갑자기 꺼짐', 'GPU continuous log: shut off suddenly at low load'),
    @('RE:nvidia-smi 가 그래픽카드를 찾지 못한 순간이 (\d+) 번 기록되었습니다\. 그래픽카드 불량, 보조전원 케이블·파워, 슬롯 접촉을 점검하세요\.', 'nvidia-smi lost the graphics card $1 time(s). Check the card, its power cables and PSU, and the slot contact.'),
    @('그래픽카드가 전원 이상 신호로 스스로 속도를 낮춘 기록이 있습니다. 보조전원 케이블·파워를 점검하세요.', 'The graphics card slowed itself down because of a power fault signal. Check the power cables and the PSU.'),
    @('평소 사용 중 그래픽카드 온도가 매우 높았습니다. 팬·먼지·써멀을 점검하세요.', 'The graphics card ran very hot during normal use. Check fans, dust and thermal paste.'),
    @('RE:최고 (\S+ °C|-) · 최고 전력 (\S+ W|-) \(평균 (\S+ W|-)\) · 최고 사용률 (\S+%|-)', 'max $1 · max power $2 (avg $3) · max load $4'),
    @('RE:88 °C 이상 약 (\d+) 분', 'about $1 min at 88 °C or above'), @('PCIe 연결 폭이 부하 중 줄어듦 (슬롯 접촉·라이저 케이블 의심)', 'PCIe link width dropped under load (check the slot contact or riser cable)'),
    @('RE:기록 공백 (\d+) 번 \(절전·화면 멈춤·드라이버 재시작\)', '$1 gap(s) in the log (sleep, freeze or driver restart)'),
    @('RE:마지막 기록 ([\d\- :]+) · GPU (\S+ °C|-) · (\S+ W|-) · 사용률 (\S+%|-)', 'last record $1 · GPU $2 · $3 · load $4'),
    @('기록이 꺼지는 순간까지 이어졌습니다. 고부하에서 꺼졌다면 파워 용량·노후, 고온이면 쿨링을 먼저 점검하세요.', 'The log continued right up to the shutdown. If it shut off under heavy load, check PSU capacity and age first; if hot, check cooling first.'),
    @('기록 끊김 = 중지하지 않은 채 끝남 (꺼짐·재부팅·종료). 꺼짐 기록과 시각이 맞으면 위 원인 분석에 반영됩니다.', 'Cut off = ended without being stopped (shutdown, reboot or power-off). If the time matches a sudden shutdown, it is used in the cause analysis above.'),
    @('GPU 상시 기록 (nvidia-smi)', 'GPU continuous log (nvidia-smi)'), @('GPU 상시 기록이 비어 있음', 'GPU continuous log is empty'), @('GPU 상시 기록', 'GPU continuous log'), @('최고 전력', 'Max power'),
    @('상시 GPU 기록 시작 (nvidia-smi)', 'Start continuous GPU log (nvidia-smi)'), @('상시 GPU 기록 중지', 'Stop continuous GPU log'), @('GPU 기록 분석', 'Analyze GPU log'),
    @('GPU 상시 기록을 시작했습니다. 이 프로그램을 닫아도 계속 기록하고, 다음에 프로그램을 열면 이어서 기록합니다. 검사하면 기록을 자동으로 분석합니다.', 'Continuous GPU logging started. It keeps logging after this program closes and resumes the next time you open the program. A scan analyzes the log automatically.'),
    @('GPU 상시 기록을 시작하지 못했습니다.', 'Could not start continuous GPU logging.'),
    @('nvidia-smi 가 응답하지 않습니다 (그래픽 드라이버 멈춤). 재부팅한 뒤 다시 시도하세요.', 'nvidia-smi is not responding (graphics driver hung). Restart the PC and try again.'), @('nvidia-smi 가 그래픽카드 정보를 읽지 못했습니다.', 'nvidia-smi could not read the graphics card information.'),
    @('GPU 상시 기록을 시작하는 중입니다. 잠시 후 다시 시도하세요.', 'Continuous GPU logging is already starting. Try again in a moment.'), @('RE:nvidia-smi 가 바로 종료되었습니다 \(코드 (\S+)\)\.', 'nvidia-smi exited right away (code $1).'),
    @('GPU 상시 기록: 부하 중 PCIe 연결 폭 줄어듦', 'GPU continuous log: PCIe link width dropped under load'), @('GPU 상시 기록: 멈춘 뒤 전원 버튼으로 끈 기록', 'GPU continuous log: turned off with the power button after a freeze'),
    @('화면이 멈춰 전원 버튼으로 끈 것으로 보입니다. 같은 일이 반복되면 그래픽 드라이버를 깨끗이 다시 설치하고 VRAM 검사를 하세요.', 'The PC appears to have frozen and been turned off with the power button. If it keeps happening, do a clean graphics driver reinstall and run the VRAM test.'), @('지금 기록 중', 'recording now'), @('NVIDIA 그래픽카드 도구(nvidia-smi)를 찾지 못했습니다.', 'The NVIDIA tool (nvidia-smi) was not found.'), @('기록 끊김 (꺼짐·재부팅·강제 종료)', 'cut off (shutdown, reboot or forced stop)'),
    @('RE:(.+) 을\(를\) 실행하고 기록합니다\. 테스트가 끝나 프로그램을 닫으면 기록도 자동으로 끝납니다 \(OCCT 안정성 인증 기준은 1시간 이상\)\.', 'Started $1 with logging. When the test ends and you close the program, logging stops automatically (the OCCT stability certificate needs 1+ hour).'),
    @('RE:(.+) 이\(가\) 끝나 기록을 마쳤습니다\.', '$1 has closed, so logging has stopped.'),
    @('RE:(.+) 실행 중 · 기록 (\d+) 분 · (\d+) 줄', '$1 running · logged $2 min · $3 rows'), @(' (시작 기다리는 중)', ' (waiting for it to start)'),
    @('테스트 프로그램을 실행하지 못했습니다. 직접 실행하세요 (기록은 계속됩니다).', 'Could not start the test program. Start it yourself (logging continues).'),
    @('OCCT (이 PC 에 있으면 바로 실행, 없으면 공식 사이트) · 테스트 중 상태 자동 기록, OCCT 를 닫으면 자동 종료', 'OCCT (runs the local copy if found, otherwise opens the official site) · status logged during the test, stops when OCCT closes'),
    @('RE:(\d+) 회 반복', '$1 passes'), @('RE:제조사 권장 방법 충족 \((\d+)/(\d+)\)', 'Meets the vendors'' recommended methods ($1/$2)'), @('RE:\(권장 ([^:()]+): ', '(recommended by $1: '),
    @('제조사 권장 미달: ', 'Below vendor recommendation: '), @('제조사 권장 방법 대비', 'Compared with vendor-recommended methods'), @('권장 미달', 'Below recommendation'), @('RE:^충족$', 'Met'),
    @('기준 도구', 'Reference tool'), @('이번 테스트', 'This test'), @('검사 항목', 'Test'), @('권장 방법', 'Recommended'),
    @('CPU 부하 (연산 검증)', 'CPU load (computation check)'), @('짧은 점검 10~15분 (완전한 안정성 확인은 6~24시간)', 'short check 10-15 min (full stability check 6-24 h)'),
    @('RAM 검사 (Windows 안)', 'RAM test (inside Windows)'), @('전체 4회 반복 (Windows 안 검사는 쓰는 중인 메모리를 빼고 시험 — 확실히 하려면 MemTest86 USB 부팅)', '4 full passes (an in-Windows test skips memory in use - boot MemTest86 from USB to be sure)'),
    @('VRAM 검사', 'VRAM test'), @('6분 이상 (표준 5분 테스트 PASSed)', '6+ min (standard 5-minute test PASSed)'),
    @('전체 부하 (CPU+GPU·전력)', 'Full load (CPU+GPU, power)'), @('안정성 인증 최소 1시간 (무료판은 테스트당 최대 1시간)', 'stability certificate needs 1+ hour (free edition: max 1 hour per test)'), @('안정성 인증 최소 1시간', 'stability certificate needs 1+ hour'),
    @('외부 도구 테스트 (기록만)', 'External tool test (logging only)'),
    @('정밀 검사 (테스트 중 상태를 USB 에 자동 기록)', 'Detailed tests (status is logged to USB during each test)'), @('정밀 검사 원클릭', 'One-click detailed test'),
    @('CPU·RAM·GPU·VRAM·전력 단계별 자동 테스트 (모든 과정을 USB 에 실시간 기록)', 'Staged automatic CPU, RAM, GPU, VRAM and power test (everything is logged live to USB)'),
    @('memtest_vulkan (GitHub 오픈소스) · NVIDIA/AMD/Intel · 자동 기록', 'memtest_vulkan (GitHub open source) · NVIDIA/AMD/Intel · logged automatically'),
    @("작업을 저장한 뒤 '지금 다시 시작하여 문제 확인'을 선택하세요.`n기본은 Standard 2회 반복(Microsoft 기본값)입니다. 더 정밀하게는 검사 화면에서 F1 → Extended 선택 → F10.`n결과는 Windows 가 기록하며, 재부팅 후 이 프로그램을 다시 실행하면 보고서에 표시됩니다.", "Save your work, then choose 'Restart now and check for problems'.`nThe default is Standard with 2 passes (Microsoft default). For a deeper test, press F1 on the test screen, choose Extended, then F10.`nWindows records the result; run this program again after the reboot to see it in the report."),
    @('정밀 검사 (자동 기록)', 'Detailed test (auto logging)'), @('테스트 시작', 'Start test'), @('단계별 자동 정밀 테스트 (권장)', 'Staged auto test (recommended)'),
    @('모든 정밀 검사는 1초마다 USB(없으면 바탕화면)에 기록됩니다. 테스트 중 PC 가 꺼지면 다시 켠 뒤 이 프로그램으로 검사하면 기록을 자동으로 분석합니다.', 'Every detailed test is logged to USB (or the desktop) every second. If the PC shuts off during a test, turn it back on and run a scan; the log is analyzed automatically.'),
    @("기록만 합니다 (부하 없음). OCCT 에서 테스트를 실행하세요 — 'Power' 중 꺼지면 파워, 'VRAM' 오류면 그래픽카드 문제. OCCT 안정성 인증 기준은 1시간 이상입니다. 끝나면 중지를 누르세요.", "Logging only (no load). Run a test in OCCT - a shutdown during 'Power' points to the PSU, 'VRAM' errors to the graphics card. OCCT's stability certificate needs 1+ hour. Press Stop when done."),
    @('블랙박스: 전력 출렁임 단계에서 꺼짐 (파워 품질·노후 의심)', 'Black box: shut off during the power-swing stage (PSU quality/aging suspected)'),
    @('블랙박스: 전체 부하 단계에서 꺼짐 (파워 용량 부족 의심)', 'Black box: shut off at full load (insufficient PSU capacity suspected)'),
    @('블랙박스: GPU 단독 부하에서 꺼짐 (그래픽카드·보조전원 의심)', 'Black box: shut off with GPU-only load (graphics card or its power cables suspected)'),
    @('블랙박스: CPU 단독 부하에서 꺼짐 (CPU·메인보드 전원부 의심)', 'Black box: shut off with CPU-only load (CPU or motherboard power delivery suspected)'),
    @('블랙박스: RAM 검사 중 꺼짐 (RAM·메인보드 의심)', 'Black box: shut off during the RAM test (RAM or motherboard suspected)'),
    @('블랙박스: 대기 중에 꺼짐 (전원 연결·메인보드 의심)', 'Black box: shut off while idle (power connection or motherboard suspected)'),
    @('부하가 급하게 바뀌는 순간을 파워가 버티지 못했습니다. 용량이 충분해도 노후·저품질 파워에서 흔한 패턴입니다. 파워 교체 1순위.', 'The PSU could not cope with sudden load changes. Common with aging or low-quality PSUs even when wattage is enough. Replace the PSU first.'),
    @('CPU·GPU 를 각각 돌릴 때는 버텼지만 함께 돌리자 꺼졌습니다. 파워 용량 부족·노후가 가장 유력합니다.', 'It survived CPU and GPU load separately but shut off with both. An undersized or aging PSU is the most likely cause.'),
    @('그래픽카드만 부하를 받았을 때 꺼졌습니다. 그래픽카드 자체 또는 보조전원 케이블·파워의 PCIe 출력이 의심됩니다.', 'It shut off with only the graphics card under load. Suspect the card itself, its power cables, or the PSU''s PCIe output.'),
    @('CPU 만 부하를 받았을 때 꺼졌습니다. CPU 보조전원(4+4핀), 메인보드 전원부, CPU 쿨러 장착, 오버클럭 설정을 확인하세요.', 'It shut off with only the CPU under load. Check the CPU power cable (4+4 pin), motherboard power delivery, CPU cooler mounting and overclock settings.'),
    @('메모리를 집중적으로 쓰는 중에 꺼졌습니다. XMP/EXPO 를 끄고, RAM 을 한 개씩 꽂아 다시 시험하세요.', 'It shut off during heavy memory use. Disable XMP/EXPO and retest with one RAM stick at a time.'),
    @('부하가 없는데 꺼졌습니다. 전원 케이블·멀티탭, 파워, 메인보드 순서로 의심됩니다.', 'It shut off with no load. Suspect the power cable/power strip, then the PSU, then the motherboard.'),
    @('Windows 안에서 메모리에 쓴 값과 다시 읽은 값이 달랐습니다. RAM 불량 가능성이 매우 높습니다. XMP/EXPO 를 끄고 한 개씩 꽂아 불량 모듈을 찾으세요.', 'Values written to memory read back differently. Faulty RAM is very likely. Disable XMP/EXPO and test one stick at a time to find the bad module.'),
    @('그래픽카드 하드웨어 감속 신호 (전원 공급 불안정 또는 과열)', 'Graphics card hardware slowdown signal (unstable power or overheating)'),
    @('그래픽카드 온도 제한 동작', 'Graphics card thermal limiting'),
    @('RE:VRAM 검사 오류 (\d+) 건 \(그래픽카드 메모리 불량 의심\)', 'VRAM test errors: $1 (faulty graphics memory suspected)'),
    @('RE:블랙박스: CPU 연산 오류 (\d+) 건 뒤 꺼짐 \(CPU 불안정 의심\)', 'Black box: shut off after $1 CPU calculation errors (unstable CPU suspected)'),
    @('RE:CPU 연산 오류 (\d+) 건 \(같은 계산의 결과가 달라짐 — 오버클럭·언더볼트·CPU 전압·불량 의심\)', 'CPU calculation errors: $1 (the same calculation gave different results — suspect overclock, undervolt, CPU voltage or a faulty CPU)'),
    @('RE: · CPU 연산 오류 (\d+) 건', ' · CPU calculation errors $1'),
    @('RE:블랙박스: 내장 그래픽 메모리 검사에서 오류 (\d+) 건 \(시스템 RAM 의심\)', 'Black box: the integrated graphics memory test found $1 errors (system RAM suspected)'),
    @('블랙박스: 내장 그래픽 메모리 검사에서 오류 발견 (시스템 RAM 의심)', 'Black box: the integrated graphics memory test found errors (system RAM suspected)'),
    @('RE:블랙박스: 내장 그래픽 메모리 검사 오류 (\d+) 건 뒤 꺼짐 \(시스템 RAM 의심\)', 'Black box: shut off after $1 integrated graphics memory test errors (system RAM suspected)'),
    @('블랙박스: 그래픽카드 연결 끊김 뒤 꺼짐 (그래픽카드·보조전원 의심)', 'Black box: shut off after the graphics card dropped off (graphics card or its power cables suspected)'),
    @('RE:VRAM 검사 오류 (\d+) 건 \(내장 그래픽이 쓰는 시스템 RAM 불안정 의심\)', 'VRAM test errors: $1 (unstable system RAM used by the integrated graphics suspected)'),
    @('검사하던 장치 연결 끊김 (ERROR_DEVICE_LOST — 그래픽카드가 아닌 장치)', 'The tested device dropped off (ERROR_DEVICE_LOST — not the graphics card)'),
    @('VRAM 검사 도구가 그래픽카드 대신 내장 그래픽(또는 소프트웨어 장치)을 검사했고, 이 장치는 시스템 RAM 을 그래픽 메모리로 씁니다. RAM·XMP/EXPO 불안정이 의심됩니다 — XMP/EXPO 를 끄고 RAM 검사로 다시 확인하세요. 그래픽카드 자체는 검사되지 않았습니다.', 'The VRAM test checked the integrated graphics (or a software device) instead of the graphics card, and that device uses system RAM as graphics memory. Unstable RAM or XMP/EXPO is suspected — disable XMP/EXPO and check again with the RAM test. The graphics card itself was not tested.'),
    @('RE:블랙박스: VRAM 검사에서 오류 (\d+) 건', 'Black box: VRAM test found $1 errors'),
    @(' (이후 테스트 통과)', ' (later test passed)'),
    @('GPU 부하 도구 준비 중...', 'Preparing the GPU load tool...'),
    @('가장 최근 기록 그래프', 'Latest record chart'), @('단계별 정밀 테스트를 모두 마쳤습니다.', 'All test stages are complete.'), @('결과: ', 'Result: '), @('(검사 시작을 누르면 보고서에도 반영됩니다)', '(Press Start scan to include it in the report)'), @('요약 복사 (메신저에 붙여 넣기)', 'Copy summary (paste into a chat)'), @('RE:약 (\d\d:\d\d) 종료', 'ends ~$1'), @('빠른 테스트 (약 10분)', 'Quick test (~10 min)'), @('RE:보고서를 만들지 못했습니다 \(원자료는 저장됨: (.+?)\): ', 'Could not build the report (raw data saved: $1): '), @('RE:검사 소요 ([\d.]+)초', 'Scan took $1 s'), @('RE:\(가장 오래 걸린 단계: (.+?) ([\d.]+)초\)', '(slowest step: $1 $2 s)'), @('RE:그래픽 오류 뒤 멈춰 전원 버튼으로 끔 (\d+) 회', 'Froze after a graphics error and was turned off with the power button: $1'), @('RE:그래픽 오류 뒤 멈춤 → 강제 종료 (\d+) 회', 'Freeze after graphics error → forced shutdown: $1'), @('그래픽 드라이버가 멈춘 뒤 화면이 돌아오지 않아 전원 버튼으로 끈 것으로 보입니다. 드라이버를 깨끗이 다시 설치(DDU)하고, 계속되면 VRAM 검사를 하세요.', 'The graphics driver appears to have frozen and the screen did not come back, so the PC was turned off with the power button. Do a clean driver reinstall (DDU), and run the VRAM test if it keeps happening.'), @('판단 보류 (노하드: 블랙박스 기록 필요)', 'On hold (diskless PC: blackbox recording needed)'), @('RE:최근 들어 문제가 잦아짐 \(최근 7일 (\d+) 건\)', 'Problems are getting more frequent ($1 in the last 7 days)'), @('RE:그 전 (\d+)일 동안은 (\d+) 건이었습니다\. 부품 상태가 나빠지는 중일 수 있으니 1순위 원인부터 빨리 점검하세요\.', 'There were $2 in the $1 days before. A part may be deteriorating, so check the top cause soon.'), @('RE:USB·카드 리더 디스크 오류 (\d+) 건', 'USB / card-reader disk errors: $1'), @('PC 내부 디스크가 아니라 USB 메모리·외장 디스크·카드 리더에서 난 오류입니다. 해당 장치를 빼거나 바꿔 보세요 (PC 고장 원인으로 보지 않음).', 'These errors came from a USB stick, external disk or card reader, not an internal disk. Unplug or replace that device (not treated as a PC fault).'), @('RE:과열 보호: (?:그래픽카드|Graphics card) ([\d.]+) °C 가 이어져 테스트를 멈췄습니다\. 쿨링을 점검하세요\.', 'Overheat protection: the graphics card stayed at $1 °C, so the test was stopped. Check the cooling.'), @('예상하지 못한 오류가 발생했습니다.', 'An unexpected error occurred.'), @('점검: ', 'Checked by: '), @('블랙박스 이상', 'Blackbox failure'), @('디스크 SMART 오류 증가', 'Disk SMART errors increased'), @('다음 정밀 검사 추천: ', 'Recommended next test: '), @("프로그램의 '정밀 검사'에서 실행해 원인을 확인하세요.", "Run it from 'Detailed tests' in the program to confirm the cause."), @('RE:블랙박스: RAM 검사 오류 (\d+) 건 뒤 꺼짐 \(RAM 불량 의심\)', 'Blackbox: shut down after $1 RAM test error(s) (faulty RAM suspected)'), @('RE:블랙박스: VRAM 검사 오류 (\d+) 건 뒤 꺼짐 \(그래픽카드 불량 의심\)', 'Blackbox: shut down after $1 VRAM test error(s) (faulty graphics card suspected)'), @('점수 변화: ', 'Score history: '), @('RE: → 지금 (\d+)', ' → now $1'), @('Windows 메모리 진단 오류 (이후 검사 통과)', 'Windows Memory Diagnostic errors (passed a later test)'), @('RE:예전 검사에서 오류가 있었지만 ([\d\- :]+) 검사는 오류 없이 통과했습니다\.', 'An earlier test found errors, but the test on $1 passed with no errors.'), @('블랙박스(최근): ', 'Blackbox (latest): '), @('요약 복사', 'Copy summary'), @('요약을 복사했습니다 — 메신저 대화창에 붙여 넣으세요 (Ctrl+V)', 'Summary copied - paste it into your chat (Ctrl+V)'), @('복사하지 못했습니다: ', 'Could not copy: '), @('RE:Windows 안정성 지수 낮음 \(([\d.]+)/10\)', 'Low Windows stability index ($1/10)'), @('신뢰성 모니터가 최근 충돌·오류를 많이 기록했습니다. 시작 메뉴에서 "안정성 기록 보기"로 날짜별 오류를 확인할 수 있습니다.', 'Reliability Monitor recorded many recent crashes and errors. Open "View reliability history" from the Start menu to see errors by date.'), @('Windows 안정성 지수', 'Windows stability index'), @('RE:최근 ([\d.]+) / 10 · 최저 ([\d.]+) · 평균 ([\d.]+)', 'latest $1 / 10 · min $2 · avg $3'), @('RE:블랙박스 기록 중입니다 \((\d+) 줄\)\.', 'Blackbox recording in progress ($1 rows).'), @('기록을 멈추고 창을 닫을까요?', 'Stop recording and close the window?'), @('기록 쓰기 실패 — 다시 시도 중 (USB 연결·여유 공간 확인)', 'Write failed - retrying (check the USB connection and free space)'), @('기록 오류로 기록이 중간에 멈춤 (USB 연결·여유 공간 확인)', 'Recording stopped midway due to a write error (check the USB connection and free space)'), @('점검자 서명', 'Technician signature'), @('고객 확인 서명', 'Customer signature'), @('점검일', 'Date'), @('추천: 이 검사로 원인을 확인하세요', 'Recommended: confirm the cause with this test'),
    @('RE:과열 보호: 그래픽카드 ([\d\.]+) °C 가 이어져 테스트를 멈췄습니다\. 쿨링을 점검하세요\.', 'Overheat protection: the graphics card stayed at $1 °C, so the test was stopped. Check the cooling.'),
    @('블랙박스: 과열 보호로 테스트 중지 (과열 의심)', 'Black box: test stopped by overheat protection (overheating suspected)'),
    @('RE:테스트 중 그래픽카드 온도가 95°C 이상으로 이어져 하드웨어 보호를 위해 부하를 멈췄습니다 \(최고 (.+?)\)\. 팬·먼지·써멀을 점검한 뒤 다시 시험하세요\.', 'The graphics card stayed at 95 °C or more during the test, so the load was stopped to protect the hardware (max $1). Check fans, dust and thermal paste, then test again.'),
    @('노하드(네트워크 부팅) PC 로 보임', 'Looks like a diskless (network-boot) PC'),
    @('재부팅하면 Windows 기록이 사라지는 환경입니다. 아래 블랙박스 기록을 기준으로 판단하세요.', 'Windows records are lost on reboot here. Judge by the black box records below.'),
    @('재부팅하면 Windows 기록이 사라져, 기록이 깨끗해도 문제가 없다는 뜻이 아닙니다. USB 를 꽂고 정밀 검사 원클릭(단계별 자동 테스트·자동 기록)을 실행하세요.', 'Windows records are lost on reboot, so clean records do not mean there is no problem. Plug in a USB drive and run the one-click detailed test (automatic staged test with logging).'), @('메모:', 'Note:'), @('메모', 'Note'), @('단계별 최고값', 'Peak values by stage'), @('여기서 꺼짐', 'shut off here'), @('통과', 'passed'), @('GPU 온도', 'GPU temp'), @('GPU 전력', 'GPU power'), @('CPU 사용률', 'CPU usage'), @('결과', 'Result'), @('단계', 'Stage'),
    @('RE:권장 파워 용량: (\d+)W 이상', 'Recommended PSU: $1 W or more'),
    @('RE:최대 소비전력 약 (\d+)W \(그래픽카드 (\d+)W·(.+?) \+ CPU (\d+)W \+ 기타 (\d+)W\)\. 순간 전력 급증을 고려해 정격 (\d+)W 이상, 80 PLUS 인증 제품을 권장합니다\. 파워 라벨의 정격 출력과 비교해 보세요\.', 'Estimated peak draw about $1 W (graphics card $2 W · $3 + CPU $4 W + other $5 W). Allowing for power spikes, a rated $6 W or higher 80 PLUS certified PSU is recommended. Compare with the rated output on your PSU label.'),
    @('전력 제한값', 'power limit'), @('블랙박스 측정', 'black box measurement'), @('모델 대표값', 'typical for model'), @('일반 그래픽카드 가정', 'assumed typical card'), @('블랙박스 기록 그래프', 'Black box record chart'), @('기록 끊김', 'recording cut off'),
    @('GPU 온도 (°C)', 'GPU temperature (°C)'), @('GPU 전력 (W)', 'GPU power (W)'), @('CPU 사용률 (%)', 'CPU usage (%)'),
    @('GPU 부하 도구를 준비하지 못해 GPU 단계는 시험되지 않습니다 (인터넷 연결 확인).', 'Could not prepare the GPU load tool, so the GPU stages will not be tested (check the internet connection).'),
    @('RE: — ([\d\- :]+) 에 단계별 정밀 테스트를 모두 통과해 해결된 것으로 봅니다\.', ' — passed every stage of the detailed test at $1, so treated as resolved.'),
    @('그래픽카드 메모리 검사(memtest_vulkan)에서 오류가 나왔습니다. 오버클럭을 끄고 다시 시험해도 나오면 그래픽카드 A/S 대상입니다.', 'The graphics memory test (memtest_vulkan) found errors. If they persist with overclocking disabled, the card needs warranty service.'),
    @('그래픽카드 연결 끊김 (ERROR_DEVICE_LOST)', 'Graphics card connection lost (ERROR_DEVICE_LOST)'),
    @(' (노트북: 파워 대신 전원 어댑터·배터리를 점검하세요.)', ' (Laptop: check the power adapter and battery instead of a PSU.)'),
    @('RE:배터리 마모 심함 \(설계 대비 (\d+)% 감소(?: · 충전 (\d+) 회)?\)', 'Battery heavily worn ($1% below design$2)'),
    @('RE:배터리 마모 \(설계 대비 (\d+)% 감소(?: · 충전 (\d+) 회)?\)', 'Battery wear ($1% below design$2)'),
    @('RE:배터리 마모 (\d+)%', 'Battery wear $1%'),
    @('배터리만으로 쓰면 고부하에서 갑자기 꺼질 수 있습니다. 배터리 교체를 권장합니다.', 'On battery power it may shut off under heavy load. Replacing the battery is recommended.'),
    @('사용 시간이 줄었을 수 있습니다. 마모가 40% 를 넘으면 교체를 고려하세요.', 'Battery life may be shorter. Consider replacing it once wear exceeds 40%.'),
    @('매개변수 해석', 'Parameter hint'),
    @('CPU 내부 하드웨어 오류(Machine Check) — CPU·전압·오버클럭·쿨러', 'CPU internal hardware error (Machine Check) — CPU, voltage, overclock, cooler'),
    @('하드웨어 비마스크 인터럽트(NMI) — 메인보드·확장 카드', 'Hardware non-maskable interrupt (NMI) — motherboard, expansion cards'),
    @('PCIe 장치 오류 — 그래픽카드·NVMe SSD·슬롯·라이저 케이블', 'PCIe device error — graphics card, NVMe SSD, slot, riser cable'),
    @('RE:CPU 코어 (\d+) 번이 응답하지 않음 — CPU·전압·오버클럭', 'CPU core $1 stopped responding — CPU, voltage, overclock'),
    @('장치가 절전·깨우기 전환을 끝내지 못함 — 장치 드라이버(USB·네트워크·그래픽) 업데이트', 'A device did not finish a sleep/wake transition — update device drivers (USB, network, graphics)'),
    @('전원 전환 시간 초과 — 저장장치·칩셋 드라이버', 'Power transition timed out — storage or chipset drivers'),
    @('한 드라이버 작업이 너무 오래 걸림 — 저장장치(SSD 펌웨어)·네트워크 드라이버', 'One driver task ran too long — storage (SSD firmware) or network drivers'),
    @('드라이버 작업이 누적되어 시간 초과 — 저장장치·칩셋 드라이버', 'Accumulated driver work timed out — storage or chipset drivers'),
    @('메모리 페이지 표 손상 — RAM 불량에서 흔함 (XMP 끄고 RAM 검사)', 'Memory page table corruption — common with faulty RAM (disable XMP and test RAM)'),
    @('잘못된 메모리 주소 참조 — 드라이버 또는 RAM', 'Invalid memory address reference — driver or RAM'),
    @('잘못된 메모리 접근(Access violation) — 드라이버 또는 RAM', 'Invalid memory access (access violation) — driver or RAM'),
    @('디버그 중단점 — 드라이버 오류', 'Debug breakpoint — driver error'),
    @('디스크 불량 섹터 (읽기 실패) — 디스크 검사·교체', 'Disk bad sector (read failed) — check or replace the disk'),
    @('입출력 장치 오류 — SATA 케이블·포트·컨트롤러', 'I/O device error — SATA cable, port or controller'),
    @('디스크 연결 끊김 — 케이블·전원', 'Disk disconnected — cable or power'),
    @('장치 없음 (디스크가 사라짐) — 연결·전원', 'Device not present (disk vanished) — connection or power'),
    @('메모리 자원 부족 (디스크 고장 아님)', 'Out of memory resources (not a disk fault)'),
    @('디스크가 스스로 고장을 예측함 (SMART) — 즉시 백업', 'The drive predicts its own failure (SMART) — back up now'),
    @('디스크가 스스로 고장을 예측함 (SMART)', 'The drive predicts its own failure (SMART)'),
    # 장치 관리자 문제 장치
    @('장치 관리자 문제 장치', 'Device Manager problem devices'), @('의미', 'Meaning'),
    @('장치 관리자(devmgmt.msc)에서 노란 느낌표로 보이는 장치와, 제조사 드라이버 없이 기본 드라이버로 동작하는 그래픽카드입니다. 연결되지 않은 장치는 뺐습니다.', 'Devices shown with a yellow mark in Device Manager (devmgmt.msc), and graphics cards running on the basic driver without the vendor driver. Disconnected devices are left out.'),
    @('그래픽카드가 Windows 에 의해 중지됨 (코드 43)', 'Graphics card stopped by Windows (Code 43)'),
    @('그래픽 드라이버를 완전히 지우고(DDU 등) 다시 설치하세요. 계속되면 다른 슬롯이나 다른 PC 에서 확인하세요 — 깨끗하게 설치한 드라이버로도 코드 43 이면 하드웨어 고장일 때가 많습니다.', 'Remove the graphics driver completely (e.g. with DDU) and reinstall it. If it continues, test in another slot or another PC — Code 43 with a clean driver is often a hardware fault.'),
    @('그래픽카드 코드 43 (Windows 가 중지함)', 'Graphics card Code 43 (stopped by Windows)'),
    @('RE:그래픽 드라이버 문제 \(코드 (\d+)\)', 'Graphics driver problem (Code $1)'),
    @('그래픽 드라이버를 완전히 지우고 그래픽카드 제조사의 최신 드라이버를 다시 설치하세요.', 'Remove the graphics driver completely and reinstall the latest driver from the graphics card maker.'),
    @('그래픽카드가 기본 디스플레이 드라이버로 동작 중 (제조사 드라이버 없음)', 'Graphics card running on the Microsoft Basic Display Adapter (no vendor driver)'),
    @('그래픽카드 제조사(NVIDIA·AMD·Intel) 사이트에서 드라이버를 설치하세요. 설치해도 다시 기본 드라이버로 돌아가면 드라이버 충돌이나 그래픽카드 고장을 의심하세요.', 'Install the driver from the graphics card maker (NVIDIA, AMD or Intel). If it falls back to the basic driver again, suspect a driver conflict or a faulty graphics card.'),
    @('제조사 그래픽 드라이버 없음 (기본 디스플레이 드라이버)', 'No vendor graphics driver (basic display driver)'),
    @('그래픽 장치가 사용 안 함으로 설정됨 (코드 22)', 'Graphics device disabled (Code 22)'),
    @("일부러 끈 것이 아니면 장치 관리자에서 이 장치를 '디바이스 사용'으로 바꾸세요.", "If you did not disable it on purpose, choose 'Enable device' in Device Manager."),
    @('그래픽카드가 자원 부족으로 작동하지 않음 (코드 12)', 'Graphics card not working: not enough resources (Code 12)'),
    @('BIOS 에서 Above 4G decoding(4G 이상 디코딩)을 켜거나 다른 슬롯에 꽂아 보세요. 그래픽카드를 여러 장 쓸 때 자주 생깁니다.', 'Turn on Above 4G decoding in the BIOS or try another slot. This is common with several graphics cards.'),
    @('RE:저장장치가 작동하지 않음 \(코드 (\d+)\)', 'Storage device not working (Code $1)'),
    @('자료를 먼저 백업하고, 메인보드 칩셋·저장장치(Intel RST·NVMe) 드라이버를 다시 설치한 뒤 디스크 연결(SATA 케이블·M.2 슬롯)을 확인하세요.', 'Back up your data first, reinstall the chipset and storage (Intel RST, NVMe) drivers, then check the disk connection (SATA cable, M.2 slot).'),
    @('RE:작동하지 않는 장치 (\d+) 개', 'Devices not working: $1'),
    @('장치 드라이버를 다시 설치하세요. USB 장치는 다른 포트·케이블로 연결해 보세요 (코드 43 USB 장치는 장치·케이블 불량이나 전원 부족일 때가 많음).', 'Reinstall the device drivers. Connect USB devices to another port or cable (a USB device with Code 43 is often a faulty device or cable, or not enough power).'),
    @('RE:드라이버가 설치되지 않은 장치 (\d+) 개', 'Devices without drivers: $1'),
    @('메인보드(노트북) 제조사 사이트에서 칩셋·관리 엔진(MEI) 등 드라이버를 설치하세요.', 'Install the chipset, Management Engine (MEI) and other drivers from the motherboard (laptop) maker.'),
    @('RE:그 밖의 문제 장치 (\d+) 개', 'Other problem devices: $1'),
    @("보고서의 '장치 관리자 문제 장치' 표를 참고하세요.", "See the 'Device Manager problem devices' table in the report."),
    @('RE: 외 (\d+) 개', ' and $1 more'), @('(장치: ', '(device: '),
    @(' (기본 드라이버)', ' (basic driver)'), @('제조사 드라이버 없음 (Microsoft 기본 디스플레이 드라이버)', 'No vendor driver (Microsoft Basic Display driver)'),
    @('블루투스 연결 장치', 'Bluetooth device'), @('(이름 없음)', '(no name)'),
    @('네트워크', 'Network'), @('블루투스', 'Bluetooth'), @('소리·영상', 'Sound/video'), @('소리 입출력', 'Audio input/output'), @('카메라', 'Camera'), @('카메라·스캐너', 'Camera/scanner'),
    @('저장장치 컨트롤러', 'Storage controller'), @('시스템 장치', 'System device'), @('입력 장치', 'Input device'), @('키보드', 'Keyboard'), @('마우스', 'Mouse'), @('모니터', 'Monitor'),
    @('보안 장치(TPM)', 'Security device (TPM)'), @('프린터', 'Printer'),
    @('설정이 잘못됨', 'Not configured correctly'), @('드라이버 손상 또는 메모리 부족', 'Driver corrupted or low memory'), @('장치를 시작할 수 없음', 'Device cannot start'),
    @('쓸 수 있는 자원이 부족함', 'Not enough free resources'), @('다시 시작해야 작동함', 'Works after a restart'), @('드라이버를 다시 설치해야 함', 'Driver needs reinstalling'),
    @('레지스트리 설정이 손상됨', 'Registry settings damaged'), @('Windows 가 장치를 제거하는 중', 'Windows is removing the device'), @('사용 안 함으로 설정됨', 'Disabled'),
    @('장치가 없거나 드라이버가 일부만 설치됨', 'Device missing or drivers partly installed'), @('드라이버가 설치되지 않음', 'Driver not installed'),
    @('펌웨어(BIOS)가 자원을 주지 않아 꺼짐', 'Disabled because the firmware (BIOS) gave it no resources'), @('드라이버를 불러오지 못함', 'Driver could not be loaded'),
    @('드라이버(서비스)가 꺼져 있음', 'Driver (service) disabled'), @('드라이버 초기화 실패', 'Driver failed to initialize'),
    @('이전 드라이버가 아직 메모리에 있음 (다시 시작 필요)', 'A previous driver is still in memory (restart needed)'), @('드라이버가 손상되었거나 없음', 'Driver corrupted or missing'),
    @('드라이버 서비스 정보가 잘못됨', 'Driver service information is wrong'), @('드라이버는 불러왔지만 장치를 찾지 못함', 'Driver loaded but the device was not found'),
    @('장치가 문제를 보고해 Windows 가 중지함', 'Stopped by Windows after the device reported problems'), @('프로그램·서비스가 장치를 끔', 'Turned off by an app or service'),
    @('연결되어 있지 않음', 'Not connected'), @('안전 제거 준비 상태 (다시 연결 필요)', 'Prepared for safe removal (reconnect it)'),
    @('문제가 알려진 드라이버라 차단됨', 'Blocked: driver with known problems'), @('레지스트리(시스템 하이브) 크기 초과', 'Registry (system hive) too large'),
    @('드라이버 디지털 서명을 확인할 수 없음', 'Driver digital signature cannot be verified'), @('RE:오류 코드 (\d+)', 'Error code $1'),
    # 한국어 Windows 의 흔한 장치 이름
    @('알 수 없는 USB 장치(장치 설명자 요청 실패)', 'Unknown USB Device (Device Descriptor Request Failed)'), @('알 수 없는 USB 장치(포트 재설정 실패)', 'Unknown USB Device (Port Reset Failed)'),
    @('알 수 없는 USB 장치(장치 주소 설정 실패)', 'Unknown USB Device (Set Address Failed)'), @('알 수 없는 장치', 'Unknown device'),
    @('Microsoft 기본 디스플레이 어댑터', 'Microsoft Basic Display Adapter'), @('PCI 단순 통신 컨트롤러', 'PCI Simple Communications Controller'), @('SM 버스 컨트롤러', 'SM Bus Controller'),
    @('기본 시스템 장치', 'Base System Device'), @('PCI 데이터 수집 및 신호 처리 컨트롤러', 'PCI Data Acquisition and Signal Processing Controller'), @('PCI 메모리 컨트롤러', 'PCI Memory Controller'),
    @('이더넷 컨트롤러', 'Ethernet Controller'), @('네트워크 컨트롤러', 'Network Controller'), @('멀티미디어 오디오 컨트롤러', 'Multimedia Audio Controller'),
    @('멀티미디어 비디오 컨트롤러', 'Multimedia Video Controller'), @('고화질 오디오 버스의 오디오 장치', 'Audio Device on High Definition Audio Bus'),
    @('High Definition Audio 장치', 'High Definition Audio Device'), @('고화질 오디오 장치', 'High Definition Audio Device'),
    @('PCI 암호화/암호 해독 컨트롤러', 'PCI Encryption/Decryption Controller'), @('비디오 컨트롤러(VGA 호환)', 'Video Controller (VGA Compatible)'),
    @('3D 비디오 컨트롤러', '3D Video Controller'), @('비디오 컨트롤러', 'Video Controller'), @('USB 대용량 저장 장치', 'USB Mass Storage Device'),
    @('PCI 직렬 포트', 'PCI Serial Port'), @('일반 USB 허브', 'Generic USB Hub'), @('USB 루트 허브', 'USB Root Hub'), @('USB 복합 장치', 'USB Composite Device'),
    @('USB 입력 장치', 'USB Input Device'), @('USB 직렬 장치', 'USB Serial Device'), @('표준 SATA AHCI 컨트롤러', 'Standard SATA AHCI Controller'),
    @('표준 NVM Express 컨트롤러', 'Standard NVM Express Controller'), @('HID 규격 마우스', 'HID-compliant mouse'), @('HID 키보드 장치', 'HID Keyboard Device'),
    @('HID 규격 공급업체 정의 장치', 'HID-compliant vendor-defined device'), @('HID 규격 소비자 제어 장치', 'HID-compliant consumer control device'),
    @('HID 규격 시스템 컨트롤러', 'HID-compliant system controller'), @('컨트롤러', 'Controller'),
    @('소리 입출력 장치', 'Audio input/output device'), @('휴대 장치(휴대폰·카메라 등)', 'Portable device (phone, camera, etc.)'), @('휴대 장치', 'Portable device'),
    @('내장 그래픽이 Windows 에 의해 중지됨 (코드 43)', 'Integrated graphics stopped by Windows (Code 43)'), @('내장 그래픽 코드 43 (Windows 가 중지함)', 'Integrated graphics Code 43 (stopped by Windows)'),
    @('그래픽 드라이버를 완전히 지우고(DDU 등) PC(노트북)·메인보드 제조사나 Intel·AMD 사이트의 그래픽 드라이버를 다시 설치하고, BIOS 업데이트도 확인하세요.', 'Fully remove the graphics driver (DDU, etc.) and reinstall it from the PC (laptop) or motherboard maker or from Intel/AMD, and check for a BIOS update.'),
    @('그래픽 드라이버를 완전히 지우고(DDU 등) 노트북 제조사 사이트의 그래픽 드라이버를 다시 설치하세요. 깨끗하게 설치한 드라이버로도 코드 43 이면 그래픽 칩 고장일 때가 많으니 제조사 서비스센터에서 점검받으세요.', "Fully remove the graphics driver (DDU, etc.) and reinstall the one from the laptop maker's site. If Code 43 remains after a clean driver install, the graphics chip has often failed, so have it checked at the maker's service center."),
    @('노트북 제조사 사이트에서 그래픽 드라이버·BIOS 업데이트', "Update the graphics driver and BIOS from the laptop maker's site"),
    @('그래도 반복되면 노트북 제조사 서비스센터 점검 (진단 보고서 첨부)', "If it keeps happening, have it checked at the laptop maker's service center (attach the diagnosis report)"),
    @('RE:드라이브가 SMART 로 곧 고장 날 수 있다고 Windows 에 알렸습니다 \((\d+) 건\)\. 중요한 자료를 바로 백업하고 디스크 교체를 준비하세요\.', 'The drive told Windows via SMART that it may fail soon ($1 events). Back up important data now and prepare to replace the disk.'),
    @('RE:시스템 디스크 읽기가 매우 느림 \(([\d\.]+) MB/s\)', 'System disk reads very slowly ($1 MB/s)'), @('RE:디스크 읽기 ([\d\.]+) MB/s', 'Disk read $1 MB/s'),
    @('정상 SSD 는 수백 MB/s 이상, 하드디스크도 100 MB/s 안팎입니다. 다른 작업(업데이트·백신 검사)이 없을 때 다시 검사해도 느리면 디스크 노후·불량을 의심하세요.', 'A healthy SSD reads hundreds of MB/s and even a hard disk about 100 MB/s. If it is still slow when nothing else is running (updates, antivirus scans), suspect an aging or failing disk.'),
    @('RE: · 읽기 ([\d\.]+) MB/s', ' · read $1 MB/s'),
    @('종합', 'Overall'), @('좋음', 'Good'), @('나쁨', 'Bad'),
    @('정밀 테스트 통과 확인서', 'Detailed test pass certificate'),
    @('RE:이 PC 는 ([\d\- :]+) 에 끝난 단계별 정밀 테스트\((\d+) 분\)를 모두 통과했습니다\.', 'This PC passed every stage of the detailed test ($2 min) that ended at $1.'),
    @('대기 → CPU(연산 검증) → RAM 검사 → GPU·VRAM → 전체 부하 → 전력 출렁임 단계를 꺼짐·오류 없이 마쳤습니다.', 'It completed idle → CPU (verified) → RAM test → GPU/VRAM → full load → power swings without shutting off or errors.'),
    @('RE:CPU 연산 오류 (\d+) · RAM 검사 오류 (\d+) · VRAM 검사 오류 (\d+)', 'CPU calculation errors $1 · RAM test errors $2 · VRAM test errors $3'),
    @('RE:^점검: ', 'Checked by: '), @('확인자 서명: ____________________', 'Signature: ____________________'),
    @('원인 드라이버(.sys) 이름은 프로그램의 정밀 검사 → 블루스크린 원인 드라이버(BlueScreenView)에서 빨간 줄로 확인하세요.', 'To see the responsible driver (.sys) name, open Detailed checks → Blue screen driver (BlueScreenView) in the program and look for the rows in red.'),
    @('부품 요약', 'Parts summary'), @('전원', 'Power'), @('노트북', 'Laptop'), @('RE:노트북 \(배터리 마모 (\d+)%\)', 'Laptop (battery wear $1%)'), @('RE:권장 파워 (\d+) W 이상', 'Recommended PSU $1 W or more'),
    @('전원(어댑터·배터리)', 'Power (adapter/battery)'),
    @('정품(같은 와트 수) 전원 어댑터로 연결해 보기 — 와트 수가 낮은 충전기는 고부하에서 꺼짐', 'Try the original (same-wattage) power adapter — lower-wattage chargers cut out under heavy load'),
    @('배터리 상태 확인: 명령 프롬프트에서 powercfg /batteryreport (마모가 심하면 배터리 교체)', 'Check battery health: run powercfg /batteryreport in a command prompt (replace the battery if heavily worn)'),
    @('어댑터 케이블·전원 단자 접촉 확인, 멀티탭 대신 벽 콘센트에 연결', 'Check the adapter cable and power jack, and plug into a wall outlet instead of a power strip'),
    @('바닥 통풍구 먼지·막힘 확인 (과열 보호 종료와 구분)', 'Check the bottom vents for dust or blockage (to rule out an overheat shutdown)'),
    @('RAM 검사가 메모리를 확보하지 못해 RAM 단계는 시험되지 않음 (다른 프로그램을 닫고 다시)', 'The RAM test could not reserve memory, so the RAM stage was not tested (close other programs and retry)'),
    @('GPU 부하 도구가 시작되지 못해 GPU 단계는 시험되지 않음 (Vulkan 드라이버 확인)', 'The GPU load tool failed to start, so the GPU stages were not tested (check the Vulkan driver)'),
    @('단계별 자동 정밀 테스트 (약 32분, 권장)', 'Staged auto test (~32 min, recommended)'),
    @('대기 → CPU → RAM 검사 → GPU·VRAM → 전체 부하 → 전력 출렁임 순서로 자동 진행. 꺼진 단계로 원인을 좁힙니다.', 'Runs idle → CPU → RAM test → GPU/VRAM → full load → power swings automatically. The stage where it dies narrows the cause.'),
    @('직접 설정', 'Manual'), @('RAM 검사 (Windows 안에서, 재부팅 없음)', 'RAM test (inside Windows, no reboot)'),
    @('단계별 정밀 테스트를 모두 마쳤습니다. 다시 검사하면 결과가 보고서에 나옵니다.', 'The staged test is complete. Run a scan to see the result in the report.'),
    @('기록을 마쳤습니다.', 'Recording finished.'),
    @('대기 (기준값)', 'Idle (baseline)'), @('CPU 단독 부하', 'CPU only'), @('GPU·VRAM 단독 부하', 'GPU/VRAM only'), @('전체 부하 (CPU+GPU)', 'Full load (CPU+GPU)'), @('전력 출렁임 (10초 간격)', 'Power swings (10 s)'),
    @('RAM 검사', 'RAM test'), @('완료', 'Done'),
    @('RE:마지막 기록 ([\d\- :]+) · 부하 (\d+)% · GPU ', 'Last record $1 · load $2% · GPU '),
    @('RE:블랙박스: 테스트 중 오류 기록 \((\d+) 분\)', 'Black box: errors recorded during test ($1 min)'),
    @('RE:블랙박스: 테스트 (\d+) 분 동안 이상 없음', 'Black box: no problems during a $1-minute test'),
    @('RE:블랙박스: 테스트 중 온도 제한·클럭 하락 \((\d+) 분\)', 'Black box: thermal limiting or clock drop during the test ($1 min)'),
    @('RE:블랙박스: 일부 단계를 확인하지 못함 \((\d+) 분\)', 'Black box: some stages could not be checked ($1 min)'),
    @('RE:기록 중 · (\d+) 분 · (\d+) 줄', 'Recording · $1 min · $2 rows'),
    @('RE:오류 (\d+) 건', 'errors $1'),
    @('RE:(\d+(?:\.\d+)?) 분', '$1 min'),
    @('블랙박스: 고온 상태에서 기록이 끊김 (과열 의심)', 'Black box: recording stopped while very hot (overheating suspected)'),
    @('블랙박스: 고부하 중 기록이 끊김 (파워 의심)', 'Black box: recording stopped under heavy load (PSU suspected)'),
    @('블랙박스: 낮은 부하에서 기록이 끊김', 'Black box: recording stopped at low load'),
    @('블랙박스 기록이 비어 있음', 'Black box file is empty'),
    @('꺼지기 직전 그래픽카드 온도가 매우 높았습니다. 쿨링(팬·먼지·써멀)을 먼저 점검하세요.', 'The graphics card was very hot right before shutdown. Check cooling (fans, dust, thermal paste) first.'),
    @('온도는 정상인데 부하가 걸린 상태에서 갑자기 꺼졌습니다. 전형적인 파워(PSU) 용량 부족·노후 패턴입니다.', 'Temperatures were normal but the PC died under load. This is the classic weak/aging PSU pattern.'),
    @('부하와 무관하게 꺼졌습니다. 전원 케이블·멀티탭·파워, 메인보드, RAM 순서로 의심됩니다.', 'It shut off regardless of load. Suspect the power cable/power strip/PSU, then motherboard, then RAM.'),
    @('직전 오류:', 'Errors just before:'), @('온도 미상', 'temp unknown'),
    @('꺼지지는 않았지만 테스트 중 오류가 기록되었습니다:', 'The PC did not shut off, but errors were recorded during the test:'),
    @('꺼지지는 않았지만 테스트 중 이상 신호가 기록되었습니다', 'The PC did not shut off, but warning signs were recorded during the test'),
    @('최고 GPU', 'Max GPU'), @('CPU 최고', 'max CPU'),
    @('블랙박스 기록 (실시간 테스트)', 'Black box records (live test)'), @('갑자기 끊김', 'cut off'), @('정상 종료', 'stopped normally'),
    @('GPU 최고', 'Max GPU'), @('판정', 'Verdict'), @('시작', 'Start'), @('길이', 'Length'), @('끝', 'End'),
    
    @('블랙박스 기록 (재현 테스트)', 'Black box recorder (reproduce test)'), @('블랙박스 기록', 'Black box records'),
    @('노하드 PC 는 재부팅하면 기록이 사라지므로 USB 에 저장하세요. PC 가 꺼지면 다시 켠 뒤 이 프로그램으로 검사하면 기록을 자동으로 분석합니다.', 'Diskless PCs lose records on reboot, so save to USB. If the PC shuts off, turn it back on and run a scan: the record is analyzed automatically.'),
    @('저장 위치', 'Save to'), @('찾아보기', 'Browse'), @('USB 가 선택되었습니다.', 'USB drive selected.'),
    @('(주의) USB 가 없습니다. 노하드라면 USB 를 꽂고 다시 여세요.', '(note) No USB drive. On a diskless PC, plug one in and reopen.'),
    @('CPU 부하 걸기 (모든 코어 100%)', 'CPU load (all cores 100%)'), @('GPU·VRAM 부하 걸기 (memtest_vulkan 창이 열림)', 'GPU/VRAM load (opens memtest_vulkan)'),
    @('둘 다 켜면 전력 소모가 가장 커서 파워 문제 재현에 좋습니다. 20~30분 이상 권장.', 'Both together draw the most power — best for reproducing PSU problems. Run 20–30+ min.'),
    @('대기 중', 'Idle'), @('기록 시작', 'Start'), @('중지', 'Stop'), @('기록 파일 분석', 'Analyze file'),
    @('기록을 마쳤습니다. memtest_vulkan 창은 Ctrl+C 로 닫으세요.', 'Recording finished. Close the memtest_vulkan window with Ctrl+C.'),
    @('기록 오류:', 'Recording error:'), @('GPU 부하 도구를 시작하지 못했습니다.', 'Could not start the GPU load tool.'),
    @('기록을 시작하지 못했습니다.', 'Could not start recording.'), @('분석하지 못했습니다.', 'Could not analyze.'),
    # ---- 실시간 온도 모니터
    @('실시간 온도 모니터', 'Live temperature monitor'), @('CPU·GPU 온도·사용률·전력 (설치 없이 프로그램 안에서)', 'CPU/GPU temperature, load and power (built in, nothing to install)'),
    @('CPU 온도는 Windows 기본 센서(ACPI)로 읽어 보드에 따라 메인보드 온도로 나오거나 표시되지 않을 수 있습니다. 전압·팬·코어별 온도는 HWiNFO 로 확인하세요.', 'CPU temperature comes from the built-in Windows (ACPI) sensor, so on some boards it shows the motherboard temperature or nothing. Check voltages, fans and per-core temperatures with HWiNFO.'),
    @('기록 저장 시작', 'Start logging'), @('기록 저장 중지', 'Stop logging'), @('저장하지 못했습니다.', 'Could not save.'),
    @('최고값 초기화', 'Reset max'), @('HWiNFO 열기 (전압·팬)', 'Open HWiNFO (voltages/fans)'), @('측정 중...', 'Measuring...'),
    @('닫기', 'Close')
)

function Get-EnTable {
    if ($script:EnRe) { return }
    $re = New-Object System.Collections.ArrayList; $lit = New-Object System.Collections.ArrayList; $rx = New-Object System.Collections.ArrayList
    foreach ($p in $script:EnPairs) {
        if ($p[0].StartsWith('RE:')) { [void]$re.Add(@((New-Object Text.RegularExpressions.Regex($p[0].Substring(3))), $p[1])) }
        elseif ($p[0].StartsWith('RX:')) { [void]$rx.Add(@((New-Object Text.RegularExpressions.Regex($p[0].Substring(3))), $p[1])) }
        else { [void]$lit.Add($p) }
    }
    $script:EnRe = $re; $script:EnRx = $rx
    # 1~2 글자 짧은 낱말('예'·'끝'·'팬' 등)은 다른 낱말 속에서 바뀌지 않도록 앞뒤가 한글이 아닐 때만 (예상 → 'yes상' 방지)
    $script:EnLit = @($lit | Sort-Object { - $_[0].Length } | ForEach-Object {
        $w = $null; if ($_[0].Length -le 2 -and $_[0] -match '^[가-힣]+$') { $w = New-Object Text.RegularExpressions.Regex("(?<![가-힣])$([regex]::Escape($_[0]))(?![가-힣])") }
        , @($_[0], $_[1], $w) })
}
function Tr([string]$s) {
    # 한국어 출력 문자열을 현재 언어로 (ko 이면 그대로)
    if ($script:UiLang -ne 'en' -or -not $s -or $s -notmatch '[가-힣]') { return $s }
    Get-EnTable
    foreach ($r in $script:EnRe) { $s = $r[0].Replace($s, $r[1]) }
    foreach ($p in $script:EnLit) { if ($s.Contains($p[0])) { if ($p[2]) { $s = $p[2].Replace($s, $p[1].Replace('$', '$$')) } else { $s = $s.Replace($p[0], $p[1]) } } }
    foreach ($r in $script:EnRx) { $s = $r[0].Replace($s, $r[1]) }
    return $s
}
function Get-DefaultLang {
    try { if ((Get-Culture).TwoLetterISOLanguageName -eq 'ko') { return 'ko' } } catch {}
    return 'en'
}

# =====================================================================
#  진입점
# =====================================================================
if ($LoadOnly) { return }
if ($Lang -eq 'auto') { $script:UiLang = Get-DefaultLang } else { $script:UiLang = $Lang }

$ErrorActionPreference = 'Continue'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}
$script:ShopText = Get-ShopText $Shop
$script:HideName = [bool]$HideName
$script:OutDirDefault = -not $OutDir
if (-not $OutDir) {
    $desk = [Environment]::GetFolderPath('Desktop'); if (-not $desk) { $desk = $HOME }
    $OutDir = Join-Path $desk (Get-OutputPrefix)
}
New-Item -ItemType Directory -Force -Path $script:WorkDir, (Join-Path $script:WorkDir 'logs') -ErrorAction SilentlyContinue | Out-Null
$script:LogFile = Join-Path $script:WorkDir ("logs\{0}.log" -f (Get-FileStamp (Get-Date)))
Write-PCLog "$($script:AppName) v$($script:AppVersion) mode=$Mode days=$Days ps=$($PSVersionTable.PSVersion)"

if ($FromJson) {
    try {
        $data = ConvertFrom-PCJson (Get-Content -LiteralPath $FromJson -Raw -Encoding UTF8 -ErrorAction Stop)
        $dx = Get-Diagnosis -Data $data
        $res = Save-Results -Data $data -Dx $dx -Dir $OutDir
    } catch { if ($ExitCode) { Write-PCLog "fromjson failed: $($_.Exception.Message)"; Write-Error $_ -ErrorAction Continue; exit 3 }; throw }
    Write-ConsoleResult $dx $res
    if ($Mode -eq 'Silent') { Write-Output $res; if ($ExitCode) { exit (Get-ResultExitCode $dx) }; return }
    if (-not $NoOpen) { Start-Process $res.Html }
    return

}

if (-not $script:IsWin) { Write-Error 'Windows 에서만 검사할 수 있습니다. (-FromJson 으로 보고서 재생성은 가능)'; exit 3 }

if ($Mode -eq 'Gui') {
    try {
        if ($GuiSmokeTest) { foreach ($lg in 'ko', 'en') { $script:UiLang = $lg; foreach ($s in 1.0, 1.25, 1.5, 2.0) { Write-Output "[$lg] 배율 $([int]($s * 100))%"; Show-Gui -Days $Days -OutDir $OutDir -SmokeTest -SimScale $s; $bi = @(Show-BlackboxDialog -SmokeTest -SimScale $s) + @(Show-BlackboxDialog -SmokeTest -SimScale $s -Preset vram) + @(Show-BlackboxDialog -SmokeTest -SimScale $s -Preset record) + @(Show-BlackboxDialog -SmokeTest -SimScale $s -Preset record -ExternalPath 'C:\Util\2.그래픽테스트.lnk') + @(Show-MonitorDialog -SmokeTest -SimScale $s); foreach ($i in $bi) { Write-Output "BLACKBOX LAYOUT ISSUE: $i" }; if ($bi.Count) { throw "블랙박스 창 레이아웃 문제 $($bi.Count) 건" } } } }
        else { Show-Gui -Days $Days -OutDir $OutDir -Note $Note }
        return
    }

    catch {
        if ($GuiSmokeTest) { throw }
        # 화면을 띄우지 못하면 보이는 콘솔 창으로 다시 실행 (숨김 창에서 멈추지 않도록)

        Write-PCLog "gui failed, relaunch console: $($_.Exception.Message)"
        if (-not $PSCommandPath) {
            # EXE(ps2exe)로 실행된 경우: 스크립트 경로가 없으므로 오류만 안내
            try { [void][Windows.Forms.MessageBox]::Show((Tr "화면을 여는 중 오류가 발생했습니다.`n$($_.Exception.Message)`n`n로그: $($script:LogFile)"), (Tr $script:AppName)) } catch {}
            return
        }

        Start-Process -FilePath 'powershell.exe' -ArgumentList (Get-ConsoleRelaunchArgs -Path $PSCommandPath -Days $Days -OutDir $OutDir -Lang $script:UiLang -Note $Note -Shop $Shop -HideName:$HideName)
        return
    }
}

Write-TrHost "$($script:AppName) v$($script:AppVersion) — 최근 $Days 일 분석" -ForegroundColor Cyan
$data = Invoke-Collect -Days $Days -Progress { param($i, $n, $name) Write-Host ("[{0}/{1}] {2}" -f $i, $n, (Tr $name)) }
if ($Note) { $data.Meta.Note = $Note.Trim() }
if ($script:ShopText) { $data.Meta.Shop = $script:ShopText }
if ($script:HideName) { $data = Hide-ComputerName $data }
$rdir = Get-ReportDir $data $OutDir $script:OutDirDefault (Get-UsbRoot)
try {
    try { Add-DiskBaseline $data (Read-History) } catch { Write-PCLog "disk baseline failed: $($_.Exception.Message)" }   # 지난 검사의 불량 섹터 수 (증가 추적)
    $dx = Invoke-SafeDiagnosis $data $rdir
    $res = Save-Results -Data $data -Dx $dx -Dir $rdir -Track
} catch { if ($ExitCode) { Write-Error $_ -ErrorAction Continue; exit 3 }; throw }   # 1(주의)과 헷갈리지 않게 실행 실패는 3
Write-ConsoleResult $dx $res
if ($Mode -eq 'Silent') { Write-Output $res; if ($ExitCode) { exit (Get-ResultExitCode $dx) }; return }
if (-not $NoOpen) { Start-Process $res.Html }
Start-ConsoleMenu $res
