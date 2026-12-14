# PC 원클릭 진단 — 단위/시나리오 테스트 (외부 모듈 없이 PowerShell 5.1 / 7 모두 실행)
#   pwsh -File tests/Run-Tests.ps1
param([string]$OutDir)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'PCCheck.ps1') -LoadOnly
if (-not $OutDir) { $OutDir = Join-Path ([IO.Path]::GetTempPath()) ('pccheck-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8)) }

$script:pass = 0; $script:fail = 0; $script:failed = @()
function It([string]$name, [scriptblock]$body) {
    try { & $body; $script:pass++; Write-Host "  ✓ $name" -ForegroundColor Green }
    catch { $script:fail++; $script:failed += $name; Write-Host "  ✗ $name`n      $($_.Exception.Message)" -ForegroundColor Red }
}
function Assert($cond, [string]$msg) { if (-not $cond) { throw "Assert 실패: $msg" } }
function Assert-Eq($a, $b, [string]$msg) { if ($a -ne $b) { throw "기대값 '$b' 인데 '$a' — $msg" } }

$now = Get-Date '2026-11-14T12:00:00'
function T([double]$daysAgo, [double]$minutes = 0) { return (Format-T ($now.AddDays(-$daysAgo).AddMinutes($minutes))) }
function New-Scenario([hashtable]$over) {
    $d = New-EmptyData
    $d.Meta.Created = Format-T $now; $d.Meta.Days = 30; $d.Meta.IsAdmin = $true
    $d.System = [ordered]@{ OS = 'Windows 11 Pro'; Build = '26100'; CPU = 'AMD Ryzen 7 7800X3D 8-Core Processor'; RamGB = 32; Board = 'ASUS TUF B650'; BIOS = '2613'; BIOSDate = (T 200); FastStartup = 0; LastBoot = (T 1) }
    $d.Gpus = @([ordered]@{ Name = 'NVIDIA GeForce RTX 4070'; Vendor = 'NVIDIA'; VramGB = 12; Driver = '32.0.15.6614'; DriverDate = (T 40); Status = 'OK' })
    $d.Dimms = @(
        [ordered]@{ Slot = 'DIMM_A2'; SizeGB = 16; ConfiguredMHz = 4800; RatedMHz = 4800; Maker = 'Samsung'; Part = 'M323R2GA3BB0'; DDR = 'DDR5' },
        [ordered]@{ Slot = 'DIMM_B2'; SizeGB = 16; ConfiguredMHz = 4800; RatedMHz = 4800; Maker = 'Samsung'; Part = 'M323R2GA3BB0'; DDR = 'DDR5' })
    $d.Disks = @([ordered]@{ Name = 'Samsung SSD 980 PRO'; Media = 'SSD'; Bus = 'NVMe'; SizeGB = 1000; Health = 'Healthy'; TempC = 45; WearPct = 3; ReadErr = 0 })
    foreach ($k in $over.Keys) { $d[$k] = $over[$k] }
    return $d
}
function Top($dx) { return @($dx.Causes)[0].Key }
function RoundTrip($d) { return (ConvertFrom-PCJson (ConvertTo-Json -InputObject $d -Depth 6)) }   # -FromJson 과 같은 경로

$scenarios = [ordered]@{
    '파워 부족: 블루스크린 없이 반복 꺼짐 + 그래픽 오류 직후' = @{
        Expect = 'PSU'
        Data = @{
            Shutdowns = @(1..5 | ForEach-Object { [ordered]@{ T = (T ($_ * 3)); Code = ''; PowerButton = $false } })
            GpuEvents = @(1..3 | ForEach-Object { [ordered]@{ T = (T ($_ * 3) -5); Source = 'Display'; Id = 4101; Xid = $null; Msg = 'TDR' } })
        }
    }
    'VRAM 불량: Xid 48/63 + TDR 블루스크린' = @{
        Expect = 'GPU_HW'
        Data = @{
            GpuEvents = @(
                [ordered]@{ T = (T 2); Source = 'nvlddmkm'; Id = 13; Xid = 48; Msg = 'Xid 48' },
                [ordered]@{ T = (T 4); Source = 'nvlddmkm'; Id = 13; Xid = 63; Msg = 'Xid 63' },
                [ordered]@{ T = (T 6); Source = 'Display'; Id = 4101; Xid = $null; Msg = 'TDR' })
            BugChecks = @([ordered]@{ T = (T 6 10); Code = '0x116' })
        }
    }
    '그래픽 드라이버: 드라이버 설치 직후 TDR 반복' = @{
        Expect = 'GPU_DRIVER'
        Data = @{
            DriverInstalls = @([ordered]@{ T = (T 10); Msg = 'NVIDIA GeForce RTX 4070 driver installed' })
            GpuEvents = @(1..6 | ForEach-Object { [ordered]@{ T = (T (9.5 - $_)); Source = 'Display'; Id = 4101; Xid = $null; Msg = 'TDR' } })
        }
    }
    'RAM 불량: 메모리 진단 실패 + 다양한 블루스크린' = @{
        Expect = 'RAM'
        Data = @{
            BugChecks = @(
                [ordered]@{ T = (T 1); Code = '0x1A' }, [ordered]@{ T = (T 3); Code = '0x50' },
                [ordered]@{ T = (T 5); Code = '0x139' }, [ordered]@{ T = (T 8); Code = '0xA' })
            MemDiag = @([ordered]@{ T = (T 0.5); Id = 1202; Failed = $true; Msg = 'errors detected' })
        }
    }
    'RAM 의심: WHEA 47 + XMP' = @{
        Expect = 'RAM'
        Data = @{
            Whea = @(1..4 | ForEach-Object { [ordered]@{ T = (T $_); Id = 47; Level = 3; Comp = 'Memory'; Msg = 'corrected memory error' } })
            Dimms = @([ordered]@{ Slot = 'A2'; SizeGB = 16; ConfiguredMHz = 6000; RatedMHz = 4800; Maker = 'G.Skill'; Part = 'F5-6000'; DDR = 'DDR5' })
        }
    }
    'CPU 불안정: WHEA 18 + 0x124 + 0x101' = @{
        Expect = 'CPU_OC'
        Data = @{
            Whea = @([ordered]@{ T = (T 2); Id = 18; Level = 2; Comp = 'Processor Core'; Msg = 'fatal' }, [ordered]@{ T = (T 5); Id = 18; Level = 2; Comp = 'Processor Core'; Msg = 'fatal' })
            BugChecks = @([ordered]@{ T = (T 2 3); Code = '0x124' }, [ordered]@{ T = (T 7); Code = '0x101' })
        }
    }
    '디스크 불량: 상태 이상 + 0x7A' = @{
        Expect = 'DISK'
        Data = @{
            Disks = @([ordered]@{ Name = 'WDC HDD'; Media = 'HDD'; Bus = 'SATA'; SizeGB = 2000; Health = 'Warning'; TempC = 40; WearPct = $null; ReadErr = 12 })
            DiskEvents = @(1..6 | ForEach-Object { [ordered]@{ T = (T $_); Source = 'disk'; Id = 153; Msg = 'IO retried' } })
            BugChecks = @([ordered]@{ T = (T 3); Code = '0x7A' })
        }
    }
    '과열: 저부하 GPU 90도 + 꺼짐' = @{
        Expect = 'THERMAL'
        Data = @{
            NvSmi = @([ordered]@{ Name = 'RTX 4070'; Temp = 91; Util = 5; MemUsedMB = 900; MemTotalMB = 12282; PowerW = 40; PowerLimitW = 200; ClockMHz = 2500; Driver = '566.14' })
            Thermal = @(95.0)
        }
    }
    '기타 드라이버: 0x9F, 0xD1' = @{
        Expect = 'DRIVER'
        Data = @{ BugChecks = @([ordered]@{ T = (T 2); Code = '0x9F' }, [ordered]@{ T = (T 9); Code = '0xD1' }) }
    }
}

Write-Host "`n[시나리오: 원인 1순위]" -ForegroundColor Cyan
foreach ($name in $scenarios.Keys) {
    $sc = $scenarios[$name]
    It "$name → $($sc.Expect)" {
        $data = New-Scenario $sc.Data
        $dx = Get-Diagnosis -Data $data
        Assert-Eq (Top $dx) $sc.Expect "원인 순위: $((@($dx.Causes) | ForEach-Object { "$($_.Key)=$($_.Score)" }) -join ', ')"
        $dx2 = Get-Diagnosis -Data (RoundTrip $data)
        Assert-Eq (Top $dx2) $sc.Expect 'JSON 왕복 후에도 같은 결과'
        if ($dx2.Health -ne $dx.Health) {
            $rt = RoundTrip $data
            Write-Host ("      원본: " + ((@($dx.Findings) | ForEach-Object { $_.Title }) -join ' | '))
            Write-Host ("      왕복: " + ((@($dx2.Findings) | ForEach-Object { $_.Title }) -join ' | '))
            Write-Host ("      DriverInstalls 왕복: " + (ConvertTo-Json -InputObject $rt.DriverInstalls -Compress) + ' type=' + $rt.DriverInstalls.GetType().FullName)
            Write-Host ("      GpuEvents[0].T: " + $rt.GpuEvents[0].T + ' type=' + $rt.GpuEvents[0].T.GetType().FullName)
        }
        Assert-Eq $dx2.Health $dx.Health 'JSON 왕복 후 점수 동일'
        Assert ($dx.Health -lt 90) "문제가 있으면 90 미만이어야 함 (현재 $($dx.Health))"
    }
}

Write-Host "`n[정상 PC]" -ForegroundColor Cyan
It '기록 없음 → 점수 100, 원인 없음, 정상 카드' {
    $dx = Get-Diagnosis -Data (New-Scenario @{})
    Assert-Eq $dx.Health 100 '점수'
    Assert-Eq @($dx.Causes).Count 0 '원인 후보'
    Assert-Eq $dx.Findings[0].Level 'ok' '첫 카드'
}
It '빈 데이터(필드 없음)도 오류 없이 분석' {
    $dx = Get-Diagnosis -Data ([pscustomobject]@{ Meta = [pscustomobject]@{ Days = 7 } })
    Assert-Eq $dx.Health 100 '점수'
}
It '전원 버튼 할인은 소수까지 반영 (3회 중 1회 버튼 → 2.3회분)' {
    $d = New-Scenario @{ Shutdowns = @([ordered]@{ T = (T 1); Code = ''; PowerButton = $true }, [ordered]@{ T = (T 2); Code = ''; PowerButton = $false }, [ordered]@{ T = (T 3); Code = ''; PowerButton = $false }) }
    $psu = (@((Get-Diagnosis -Data $d).Causes) | Where-Object Key -eq 'PSU').Score
    Assert-Eq $psu 32 '14 × 2.3 = 32.2 → 32'
}
It '전원 버튼 강제 종료는 파워 점수를 낮춤' {
    $a = Get-Diagnosis -Data (New-Scenario @{ Shutdowns = @(1..3 | ForEach-Object { [ordered]@{ T = (T $_); Code = ''; PowerButton = $false } }) })
    $b = Get-Diagnosis -Data (New-Scenario @{ Shutdowns = @(1..3 | ForEach-Object { [ordered]@{ T = (T $_); Code = ''; PowerButton = $true } }) })
    $pa = (@($a.Causes) | Where-Object Key -eq 'PSU').Score; $pb = (@($b.Causes) | Where-Object Key -eq 'PSU').Score
    Assert ($pa -gt [int]$pb) "버튼 없음 $pa > 버튼 $pb"
}
It '전원 버튼 강제 종료만 여러 번이면 심각(bad)으로 올리지 않고 감점도 작게' {
    $a = Get-Diagnosis -Data (New-Scenario @{ Shutdowns = @(1..3 | ForEach-Object { [ordered]@{ T = (T $_); Code = ''; PowerButton = $false } }) })
    $b = Get-Diagnosis -Data (New-Scenario @{ Shutdowns = @(1..3 | ForEach-Object { [ordered]@{ T = (T $_); Code = ''; PowerButton = $true } }) })
    $fa = @($a.Findings) | Where-Object { $_.Title -match '갑자기 꺼짐' } | Select-Object -First 1
    $fb = @($b.Findings) | Where-Object { $_.Title -match '갑자기 꺼짐' } | Select-Object -First 1
    Assert-Eq $fa.Level 'bad' '진짜 전원 차단 3회는 심각'; Assert-Eq $fb.Level 'warn' '버튼 종료 3회는 주의'
    Assert ([int]$fb.Penalty -lt [int]$fa.Penalty) "감점 $($fb.Penalty) < $($fa.Penalty)"; Assert ($b.Health -gt $a.Health) '점수 덜 깎임'
}
It 'Windows 안정성 지수: 요약·낮으면 안내·보고서 표시 (영어 번역)' {
    Assert ($null -eq (Get-StabilitySummary @())) '기록 없으면 null'
    $sm = Get-StabilitySummary @([ordered]@{ T = '2026-11-12T10:00:00'; V = 8.5 }, [ordered]@{ T = '2026-11-14T10:00:00'; V = 2.1 }, [ordered]@{ T = '2026-11-13T10:00:00'; V = 5.0 })
    Assert-Eq $sm.Latest 2.1 '가장 최근 값(시간순)'; Assert-Eq $sm.Min 2.1 '최저'; Assert-Eq $sm.Count 3 '개수'
    $d = New-Scenario @{ Stability = $sm }; $dx = Get-Diagnosis -Data $d
    Assert (@($dx.Findings | Where-Object { $_.Title -match '안정성 지수 낮음' }).Count -eq 1) '낮으면 안내'
    $ok = Get-Diagnosis -Data (New-Scenario @{ Stability = (Get-StabilitySummary @([ordered]@{ T = '2026-11-14T10:00:00'; V = 9.0 })) })
    Assert (@($ok.Findings | Where-Object { $_.Title -match '안정성 지수' }).Count -eq 0) '높으면 안내 없음'
    $h = New-HtmlReport -Data $d -Dx $dx; Assert ($h -match '안정성 지수</td><td>최근 2.1 / 10') '보고서 표시'
    $old = $script:UiLang; $script:UiLang = 'en'
    try { $he = New-HtmlReport -Data $d -Dx $dx; Assert ($he -match 'Low Windows stability index \(2.1/10\)') '영어 제목'; Assert ($he -match 'latest 2.1 / 10') '영어 표'
        $m = [regex]::Matches($he, '[^<>"]{0,20}[가-힣]+[^<>"]{0,20}'); Assert ($m.Count -eq 0) "한글 남음: $(($m | Select-Object -First 3 | ForEach-Object Value) -join ' | ')" } finally { $script:UiLang = $old }
}
It '요약 복사 버튼: 화면 문구 영어 번역, 요약은 비어 있지 않음' {
    $old = $script:UiLang; $script:UiLang = 'en'
    try {
        Assert-Eq (Tr '요약 복사') 'Copy summary' '버튼'
        Assert ((Tr '요약을 복사했습니다 — 메신저 대화창에 붙여 넣으세요 (Ctrl+V)') -notmatch '[가-힣]') '상태 문구'
        Assert ((Tr '복사하지 못했습니다: Access denied') -notmatch '[가-힣]') '실패 문구'
    } finally { $script:UiLang = $old }
    $d = New-Scenario @{}; Assert ((Get-SummaryText $d (Get-Diagnosis -Data $d)).Length -gt 20) '요약 내용'
    $src = Get-Content -Raw (Join-Path $PSScriptRoot '..\PCCheck.ps1')
    Assert ($src -match '\$copyB\.SetBounds') '배치 계산에 포함 (레이아웃 검사 대상)'
}
It '화면 실패 → 콘솔 재실행: 저장 위치·언어·메모를 그대로 전달 (따옴표·역슬래시 처리)' {
    $a = Get-ConsoleRelaunchArgs -Path 'C:\My Tools\PCCheck.ps1' -Days 60 -OutDir 'D:\보고서 폴더\' -Lang 'en' -Note '홍길동 "게임 중" 꺼짐'
    $j = $a -join ' '
    Assert ($j -match '-File "C:\\My Tools\\PCCheck\.ps1"') "경로 $j"
    Assert ($j -match '-Days 60') '기간'; Assert ($j -match '-Lang en') '언어'
    Assert ($j -match [regex]::Escape('-OutDir "D:\보고서 폴더\\"')) "끝 역슬래시 두 번 (따옴표가 풀리지 않게): $j"
    Assert ($j -match [regex]::Escape('-Note "홍길동 \"게임 중\" 꺼짐"')) "메모 따옴표 이스케이프: $j"
    $b = Get-ConsoleRelaunchArgs -Path 'C:\x.ps1' -Days 30 -OutDir '' -Lang 'ko' -Note ''
    Assert (($b -join ' ') -notmatch '-Note|-OutDir') '빈 값은 넘기지 않음'
}
It '디스크 상태: Unknown 은 고장으로 보지 않음, Warning 은 주의, Unhealthy 는 심각' {
    $mk = { param($h) Get-Diagnosis -Data (New-Scenario @{ Disks = @([ordered]@{ Name = 'D1'; Media = 'SSD'; Bus = 'NVMe'; SizeGB = 500; Health = $h }) }) }
    foreach ($h in 'Unknown', '5', 'Healthy') { Assert (@((& $mk $h).Findings | Where-Object { $_.Category -eq 'DISK' }).Count -eq 0) "$h 는 문제 아님" }
    $w = @((& $mk 'Warning').Findings | Where-Object { $_.Category -eq 'DISK' }); Assert-Eq $w[0].Level 'warn' 'Warning → 주의'
    $b = @((& $mk 'Unhealthy').Findings | Where-Object { $_.Category -eq 'DISK' }); Assert-Eq $b[0].Level 'bad' 'Unhealthy → 심각'
    $old = $script:UiLang; $script:UiLang = 'en'
    try { $e = Tr ("$($w[0].Title) $($w[0].Detail)"); Assert ($e -notmatch '[가-힣]') "영어: $e" } finally { $script:UiLang = $old }
}
It 'Windows 메모리 진단: 최근 통과보다 오래된 실패는 해결된 것으로 (참고만)' {
    $old = New-Scenario @{ MemDiag = @([ordered]@{ T = (T 1); Id = 1101; Failed = $false; Msg = 'ok' }, [ordered]@{ T = (T 5); Id = 1202; Failed = $true; Msg = 'err' }) }
    $dx = Get-Diagnosis -Data $old
    Assert (-not (@($dx.Findings) | Where-Object { $_.Title -eq 'Windows 메모리 진단에서 RAM 오류 발견' })) '해결된 실패는 심각 아님'
    $f = @($dx.Findings | Where-Object { $_.Title -match '이후 검사 통과' }); Assert-Eq $f.Count 1 '참고로 표시'; Assert-Eq $f[0].Level 'info' 'info'
    $new = New-Scenario @{ MemDiag = @([ordered]@{ T = (T 1); Id = 1202; Failed = $true; Msg = 'err' }, [ordered]@{ T = (T 5); Id = 1101; Failed = $false; Msg = 'ok' }) }
    Assert (@((Get-Diagnosis -Data $new).Findings | Where-Object { $_.Title -eq 'Windows 메모리 진단에서 RAM 오류 발견' }).Count -eq 1) '통과 후 다시 실패면 심각'
    $lg = $script:UiLang; $script:UiLang = 'en'
    try { $e = Tr "$($f[0].Title) $($f[0].Detail)"; Assert ($e -notmatch '[가-힣]') "영어: $e" } finally { $script:UiLang = $lg }
}
It 'XMP 판정: 노트북 온보드 LPDDR4X-4266·LPDDR5 는 XMP 로 보지 않음' {
    foreach ($m in @(@('LPDDR4', 4266), @('LPDDR5', 6400))) {
        $d = New-Scenario @{}; $d.Dimms = @([ordered]@{ Slot = 'ChannelA'; SizeGB = 8; ConfiguredMHz = $m[1]; RatedMHz = $m[1]; Maker = 'Samsung'; Part = 'K4U'; DDR = $m[0] })
        Assert (-not (@((Get-Diagnosis -Data $d).Findings) | Where-Object { $_.Title -match 'XMP' })) "$($m[0])-$($m[1]) XMP 아님"
    }
    $src = [IO.File]::ReadAllText((Join-Path $root 'PCCheck.ps1'))
    Assert ($src -match "30 \{ 'LPDDR4' \}") '수집 단계에서 LPDDR4 이름'
    $d = New-Scenario @{}; $d.Dimms = @([ordered]@{ Slot = 'A'; SizeGB = 16; ConfiguredMHz = 3600; RatedMHz = 3600; Maker = 'x'; Part = 'y'; DDR = 'DDR4' })
    Assert (@((Get-Diagnosis -Data $d).Findings) | Where-Object { $_.Title -match 'XMP' }) 'DDR4-3600 은 그대로 XMP'
}
It 'XMP 판정: Core Ultra 200S 의 기본 DDR5-6400 은 XMP 아님, 다른 CPU 는 5600 초과면 XMP' {
    $mk = { param($cpu, $mhz) $d = New-Scenario @{ Dimms = @([ordered]@{ Slot = 'A2'; SizeGB = 16; ConfiguredMHz = $mhz; RatedMHz = 4800; Maker = 'X'; Part = 'P'; DDR = 'DDR5' }) }; $d.System.CPU = $cpu
        @((Get-Diagnosis -Data $d).Findings | Where-Object { $_.Title -match 'XMP' }).Count }
    Assert-Eq (& $mk 'Intel(R) Core(TM) Ultra 9 285K' 6400) 0 'Arrow Lake 6400 은 기본'
    Assert-Eq (& $mk 'Intel(R) Core(TM) Ultra 9 285K' 8000) 1 'Arrow Lake 8000 은 XMP'
    Assert-Eq (& $mk 'AMD Ryzen 7 9800X3D' 6000) 1 'Ryzen 6000 은 EXPO'
    Assert-Eq (& $mk 'AMD Ryzen 7 9800X3D' 5600) 0 'Ryzen 5600 은 기본'
}
It 'Intel 13·14세대 안내: Intel 이 보증을 연장한 데스크톱 24개 모델만 (i5 일반형·T·HX·노트북·가상 머신 제외)' {
    $mk = { param($cpu, $vm) $d = New-Scenario @{}; $d.System.CPU = $cpu; if ($vm) { $d.System.IsVM = $true }; @((Get-Diagnosis -Data $d).Findings | Where-Object { $_.Title -match '13·14세대' }).Count }
    foreach ($c in '13th Gen Intel(R) Core(TM) i9-13900K', 'Intel(R) Core(TM) i7-14700KF', '13th Gen Intel(R) Core(TM) i5-13600K', 'Intel(R) Core(TM) i9-14900', 'Intel(R) Core(TM) i9-14900KS', 'Intel(R) Core(TM) i7-14790F', '13th Gen Intel(R) Core(TM) i7-13700F', 'Intel(R) Core(TM) i5-14600KF') { Assert-Eq (& $mk $c) 1 $c }
    foreach ($c in '13th Gen Intel(R) Core(TM) i5-13400F', '13th Gen Intel(R) Core(TM) i7-13700H', '13th Gen Intel(R) Core(TM) i5-1335U', 'Intel(R) Core(TM) i7-12700K', '13th Gen Intel(R) Core(TM) i9-13900T', 'Intel(R) Core(TM) i7-14700T', 'Intel(R) Core(TM) i5-14600', '13th Gen Intel(R) Core(TM) i5-13600T', '13th Gen Intel(R) Core(TM) i7-13650HX', 'Intel(R) Core(TM) i9-14900HX', '13th Gen Intel(R) Core(TM) i9-13980HX', '13th Gen Intel(R) Core(TM) i7-13700TE', 'Intel(R) Core(TM) i3-14100') { Assert-Eq (& $mk $c) 0 $c }
    Assert-Eq (& $mk 'Intel(R) Core(TM) i9-14900K' $true) 0 '가상 머신은 판단하지 않음'
    # Intel 보증 연장 24개 모델 전부 (두 가지 이름 형식) — 정규식에서 한 모델이 빠져도 잡히게
    $sku = @(foreach ($g in 13, 14) { "i9-${g}900KS", "i9-${g}900K", "i9-${g}900KF", "i9-${g}900F", "i9-${g}900", "i7-${g}700K", "i7-${g}700KF", "i7-${g}700F", "i7-${g}700", "i7-${g}790F", "i5-${g}600K", "i5-${g}600KF" })
    Assert-Eq $sku.Count 24 '24개 모델'
    foreach ($s in $sku) { foreach ($pre in '13th Gen Intel(R) Core(TM) ', 'Intel(R) Core(TM) ') { Assert (Get-RaptorVminStatus ([ordered]@{ System = [ordered]@{ CPU = "$pre$s" } })).Applies "$pre$s" } }
}
It 'JSON 재분석(-FromJson): PowerShell 7 에서도 날짜가 원래 형식 유지 (11/19/2026 같은 지역 형식 아님)' {
    $d = New-Scenario @{ Shutdowns = @([ordered]@{ T = (T 2); Code = ''; PowerButton = $false }) }
    $j = ConvertFrom-PCJson (ConvertTo-Json -InputObject $d -Depth 6)
    Assert ($j.Shutdowns[0].T -is [string]) "문자열 유지 ($($j.Shutdowns[0].T.GetType().Name))"
    Assert ($j.Shutdowns[0].T -match '^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d$') "형식 $($j.Shutdowns[0].T)"
    Assert ($j.Meta.Created -match '^\d{4}-\d\d-\d\dT') '중첩 개체'
    $h = New-HtmlReport -Data $j -Dx (Get-Diagnosis -Data $j)
    Assert ($h -notmatch '\d{1,2}/\d{1,2}/\d{4}') '보고서에 지역 날짜 형식 없음'
    $arr = ConvertFrom-PCJson '[{"Created":"2026-11-10T09:00:00","Health":60},{"Created":"2026-11-14T09:00:00","Health":80}]'
    Assert-Eq @($arr).Count 2 '배열 그대로'; Assert-Eq @($arr)[1].Created '2026-11-14T09:00:00' '배열 안 날짜'
}
It '-ExitCode: 무인 실행 결과를 종료 코드로 (0 양호 · 1 주의 · 2 문제), 지정 안 하면 0' {
    Assert-Eq (Get-ResultExitCode @{ Health = 95; Grade = '양호' }) 0 '양호'
    Assert-Eq (Get-ResultExitCode @{ Health = 75; Grade = '주의' }) 1 '주의'
    Assert-Eq (Get-ResultExitCode @{ Health = 95; Grade = '판단 보류' }) 1 '판단 보류는 양호 아님'
    Assert-Eq (Get-ResultExitCode @{ Health = 40; Grade = '위험' }) 2 '문제'
    $d = New-Scenario @{ Shutdowns = @(1..4 | ForEach-Object { [ordered]@{ T = (T $_); Code = '0x116'; PowerButton = $false } }) }
    $want = Get-ResultExitCode (Get-Diagnosis -Data $d)
    [void][IO.Directory]::CreateDirectory($OutDir)
    $jp = Join-Path $OutDir ('ec_' + [guid]::NewGuid().ToString('N') + '.json')
    [IO.File]::WriteAllText($jp, (ConvertTo-Json -InputObject $d -Depth 6), (New-Object Text.UTF8Encoding($true)))
    # 5.1 은 자식 프로세스의 오류 출력을 오류 기록으로 바꿔 Stop 이면 테스트가 멈추므로 이 안에서는 Continue
    $oldEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
    $exe = $(if ($PSVersionTable.PSEdition -eq 'Desktop') { 'powershell.exe' } else { 'pwsh' }); $ps1 = Join-Path $root 'PCCheck.ps1'
    $null = & $exe -NoProfile -File $ps1 -Mode Silent -FromJson $jp -OutDir (Join-Path $OutDir 'ec1') -NoOpen -Lang ko -ExitCode 2>$null
    Assert-Eq $LASTEXITCODE $want "종료 코드 (기대 $want)"
    Assert ($want -ge 1) '문제 시나리오는 0 아님'
    $null = & $exe -NoProfile -File $ps1 -Mode Silent -FromJson $jp -OutDir (Join-Path $OutDir 'ec2') -NoOpen -Lang ko 2>$null
    Assert-Eq $LASTEXITCODE 0 '-ExitCode 없으면 0'
    $bad = Join-Path $OutDir ('ec_bad_' + [guid]::NewGuid().ToString('N') + '.json'); [IO.File]::WriteAllText($bad, '{ 이건 JSON 아님')
    $null = & $exe -NoProfile -File $ps1 -Mode Silent -FromJson $bad -OutDir (Join-Path $OutDir 'ec3') -NoOpen -Lang ko -ExitCode 2>$null
    Assert-Eq $LASTEXITCODE 3 '읽지 못하면 3 (주의 1 과 구분)'
    $null = & $exe -NoProfile -File $ps1 -Mode Silent -FromJson (Join-Path $OutDir 'missing[1].json') -OutDir (Join-Path $OutDir 'ec4') -NoOpen -Lang ko -ExitCode 2>$null
    Assert-Eq $LASTEXITCODE 3 '파일 없으면 3'
    } finally { $ErrorActionPreference = $oldEap; $global:LASTEXITCODE = 0 }   # 남은 종료 코드 3 때문에 CI 단계가 실패하지 않도록
}
It '콘솔 결과 점수 색: 화면·보고서와 같음 (판단 보류는 점수가 높아도 초록 아님)' {
    Assert-Eq (Get-GradeConsoleColor @{ Health = 95; Grade = '양호' }) 'Green' '양호'
    Assert-Eq (Get-GradeConsoleColor @{ Health = 95; Grade = '판단 보류 (기록 필요)' }) 'Yellow' '판단 보류'
    Assert-Eq (Get-GradeConsoleColor @{ Health = 80; Grade = '주의' }) 'Yellow' '주의'
    Assert-Eq (Get-GradeConsoleColor @{ Health = 50; Grade = '위험' }) 'Red' '위험'
    $src = [IO.File]::ReadAllText((Join-Path $root 'PCCheck.ps1'))
    Assert ([regex]::Match($src, '(?s)function Write-ConsoleResult.*?\n\}').Value -match 'Get-GradeConsoleColor') '콘솔 출력에서 사용'
}
It '-HideName: 이벤트 문장 속 PC\사용자 이름도 가림 (경로가 아니어도), 더 긴 이름은 그대로' {
    $d = New-Scenario @{ GpuEvents = @([ordered]@{ T = (T 1); Source = 'User32'; Id = 1074; Xid = $null; Msg = 'restart of computer HG-PC on behalf of user HG-PC\honggd for the following reason' }, [ordered]@{ T = (T 2); Source = 'x'; Id = 1; Xid = $null; Msg = 'C:\Users\honggd2\a.txt' }) }
    $d.Meta.Computer = 'HG-PC'
    $h = Hide-ComputerName $d 'honggd'
    $j = ConvertTo-Json -InputObject $h -Depth 8
    Assert ($j -notmatch 'honggd for') "문장 속 사용자 이름 가림"
    Assert ($j -match '\\\\user for') "'user' 로 바뀜"
    Assert ($j -match 'honggd2') '다른(더 긴) 이름은 그대로'
}
It '화면 분석 기간 목록: 명령줄 -Days 값을 그대로 포함 (60 → 90 으로 바뀌지 않음)' {
    Assert-Eq ((Get-DayChoices 30) -join ',') '7,30,90,180' '기본'
    Assert-Eq ((Get-DayChoices 60) -join ',') '7,30,60,90,180' '60 추가'
    Assert-Eq ((Get-DayChoices 365) -join ',') '7,30,90,180,365' '365 추가'
    $src = Get-Content -Raw (Join-Path $PSScriptRoot '..\PCCheck.ps1')
    Assert ($src -match [regex]::Escape('$daysBox.SelectedItem = "$($Days)일"')) '선택값 = 받은 값'
}
It '다음 정밀 검사 추천: 보고서·요약에 표시 (원인 없으면 표시 안 함, 영어 번역)' {
    $d = New-Scenario $scenarios['VRAM 불량: Xid 48/63 + TDR 블루스크린'].Data; $dx = Get-Diagnosis -Data $d
    Assert-Eq (Get-RecommendedToolLabel $dx) '그래픽카드 VRAM 검사' '라벨'
    Assert ((New-HtmlReport -Data $d -Dx $dx) -match '다음 정밀 검사 추천: 그래픽카드 VRAM 검사') '보고서'
    Assert ((Get-SummaryText $d $dx) -match '다음 정밀 검사 추천: 그래픽카드 VRAM 검사') '요약'
    $c = New-Scenario @{}; Assert ((New-HtmlReport -Data $c -Dx (Get-Diagnosis -Data $c)) -notmatch '다음 정밀 검사 추천') '정상 PC 는 없음'
    $lg = $script:UiLang; $script:UiLang = 'en'
    try { $e = New-HtmlReport -Data $d -Dx $dx; Assert ($e -match 'Recommended next test: ') '영어'; Assert ($e -notmatch '다음 정밀') '한글 없음' } finally { $script:UiLang = $lg }
}
It '문서: README 자주 묻는 질문 (외부 전송·100점인데 꺼짐·관리자 권한·경고·결과 보내기·수리 확인)' {
    $readme = Get-Content -Raw -Encoding UTF8 (Join-Path $PSScriptRoot '..\README.md')
    Assert ($readme -match '## 자주 묻는 질문') '섹션'
    foreach ($k in '인터넷으로 내 정보가 나가나요', '100점인데', '관리자 권한', '경고를 띄워요', '보내려면', '효과를 확인') { Assert ($readme -match [regex]::Escape($k)) "질문: $k" }
}
It '문서: 판매 준비 체크리스트가 최신 기능(-HideName·shop.txt·Silent·블랙박스, 2.12.0 디스크 SMART·NVMe·VRAM 실기 확인)을 다룸' {
    $c = Get-Content -Raw -Encoding UTF8 (Join-Path $PSScriptRoot '..\판매-준비-체크리스트.md')
    foreach ($k in '-HideName', 'shop.txt', '-Mode Silent', '블랙박스', '코드 서명') { Assert ($c -match [regex]::Escape($k)) "항목: $k" }
    foreach ($k in 'SMART 칸·속성 표가 CrystalDiskInfo 와 같은 판정', 'NVMe 건강 표', "표준 5분 판정('PASSed')", "'도구 중간 종료'") { Assert ($c.Contains($k)) "실기 확인: $k" }
}
It '문서: 비교 개선 목록에 2.12.0 의 2차 비교 조사 10가지가 회차와 함께 완료로 표시됨' {
    $c = [IO.File]::ReadAllText((Join-Path $root '비교-개선목록.md'))
    $sec = [regex]::Match($c, '(?s)## 2차 비교 조사.*').Value
    Assert-Eq @([regex]::Matches($sec, '(?m)^- \[x\] \d+\. ')).Count 10 '10가지 완료'
    Assert (-not ($sec -match '(?m)^- \[ \]')) '남은 항목 없음'
    foreach ($n in 162..171) { Assert ($sec.Contains("($($n)회)")) "$($n)회" }
    $cl = [IO.File]::ReadAllText((Join-Path $root 'CHANGELOG.md'))
    foreach ($n in 162..171) { Assert ($cl -match "(?m)^- $($n)회: ") "변경 이력에도 $($n)회" }
}
It '문서: 여러 PC 무인 검사 배치 예시 (-ExitCode, 큰 종료 코드부터 확인)' {
    $readme = [IO.File]::ReadAllText((Join-Path $root 'README.md'))
    $bat = [regex]::Match($readme, '(?s)```bat\r?\n(.*?)```').Groups[1].Value
    Assert ($bat -match '-Mode Silent -ExitCode') '무인 + 종료 코드'
    Assert ($bat -match '"%~dp0PCCheck\.ps1"') 'USB 위치 기준 경로'
    $i3 = $bat.IndexOf('errorlevel 3'); $i2 = $bat.IndexOf('errorlevel 2'); $i1 = $bat.IndexOf('errorlevel 1')
    Assert ($i3 -ge 0 -and $i3 -lt $i2 -and $i2 -lt $i1) '큰 숫자부터 확인'
    $ck = [IO.File]::ReadAllText((Join-Path $root '판매-준비-체크리스트.md'))
    Assert ($ck -match '-ExitCode') '체크리스트에 안내'
}
It '문서: 사용자용 명령줄 옵션은 모두 README 에 설명됨' {
    $src = Get-Content -Raw (Join-Path $PSScriptRoot '..\PCCheck.ps1')
    $block = [regex]::Match($src, '(?s)\bparam\((.*?)\n\)').Groups[1].Value
    $names = @([regex]::Matches($block, '\$(\w+)') | ForEach-Object { $_.Groups[1].Value } | Where-Object { $_ -notin 'GuiSmokeTest', 'LoadOnly' } | Sort-Object -Unique)
    Assert ($names.Count -ge 6) "옵션 수 $($names.Count)"
    $readme = Get-Content -Raw -Encoding UTF8 (Join-Path $PSScriptRoot '..\README.md')
    foreach ($n in $names) { Assert ($readme -match "-$n\b") "README 에 -$n 설명 없음" }
}
It '매장 정보(-Shop·shop.txt): 보고서 상단·하단·요약에 표시, HTML 안전, 영어에서도 원문 유지' {
    $dir = Join-Path $OutDir ('shop_' + [guid]::NewGuid().ToString('N')); New-Item -ItemType Directory -Path $dir | Out-Null
    Assert-Eq (Get-ShopText '' $dir) '' '없으면 빈 값'
    [IO.File]::WriteAllText((Join-Path $dir 'shop.txt'), "`r`n  OO컴퓨터 · 010-1234-5678  `r`n둘째 줄", (New-Object System.Text.UTF8Encoding($true)))
    Assert-Eq (Get-ShopText '' $dir) 'OO컴퓨터 · 010-1234-5678' 'shop.txt 첫 줄'
    Assert-Eq (Get-ShopText '직접 입력' $dir) '직접 입력' '-Shop 우선'
    Assert-Eq (Get-ShopText ('가' * 150) $dir).Length 100 '100자 제한'
    $d = New-Scenario @{}; $d.Meta.Shop = 'A&B <컴퓨터>'; $dx = Get-Diagnosis -Data $d
    $h = New-HtmlReport -Data $d -Dx $dx
    Assert ([regex]::Matches($h, '점검: A&amp;B &lt;컴퓨터&gt;').Count -ge 3) '상단·상담 요약·하단, HTML 인코딩'; Assert ($h -match '<footer>점검: ') '하단'
    Assert ((Get-SummaryText $d $dx) -match '점검: A&B <컴퓨터>') '요약'
    $lg = $script:UiLang; $script:UiLang = 'en'
    try { Assert ((New-HtmlReport -Data $d -Dx $dx) -match 'Checked by: A&amp;B &lt;컴퓨터&gt;') '영어: 원문 유지' } finally { $script:UiLang = $lg }
    Assert ((Get-ConsoleRelaunchArgs -Path 'x.ps1' -Days 30 -Shop 'S 1') -join ' ') -match '-Shop "S 1"' '콘솔 재실행에도 전달'
}
It '영어: 시스템 정보가 비어 있어도(수집 실패) 한글이 남지 않음' {
    $d = [ordered]@{ Meta = [ordered]@{ Created = '2026-11-15T10:00:00'; Computer = 'X'; Days = 30; IsAdmin = $true }; System = [ordered]@{} }
    $lg = $script:UiLang; $script:UiLang = 'en'
    try {
        $dx = Get-Diagnosis -Data $d
        foreach ($t in @((New-HtmlReport -Data $d -Dx $dx), (Get-SummaryText $d $dx))) {
            $m = [regex]::Matches($t, '[^<>"]{0,20}[가-힣]+[^<>"]{0,20}'); Assert ($m.Count -eq 0) "한글 남음: $(($m | Select-Object -First 3 | ForEach-Object Value) -join ' | ')"
        }
        Assert-Eq (Tr '(빌드 26100.2314)') '(build 26100.2314)' '소수점 빌드'
    } finally { $script:UiLang = $lg }
}
It '영어: 소스의 모든 Tr "..." 문구(화면·알림)가 번역됨, 짧은 낱말은 다른 낱말 속에서 바뀌지 않음' {
    $src = Get-Content -Raw (Join-Path $PSScriptRoot '..\PCCheck.ps1')
    $lg = $script:UiLang; $script:UiLang = 'en'; $miss = @()
    try {
        foreach ($m in [regex]::Matches($src, '(?:\bTr|Write-TrHost|&\s?\$notify) \(?"((?:[^"`]|`.)*)"|(?:\bTr|Write-TrHost|&\s?\$notify) \(?''([^'']*)''')) {
            $lit = $(if ($m.Groups[1].Success) { $m.Groups[1].Value } else { $m.Groups[2].Value })
            if ($lit -notmatch '[가-힣]') { continue }
            $sample = $lit -replace '\$\((?:[^()]|\((?:[^()]|\([^()]*\))*\))*\)', '12' -replace '\$\w+(\.\w+)*', '12' -replace '\{\d+\}', '12' -replace '`n', "`n"
            if ((Tr $sample) -match '[가-힣]') { $miss += $lit }
        }
        Assert ($miss.Count -eq 0) "번역 없음 $($miss.Count): $(($miss | Select-Object -First 3) -join ' | ')"
        Assert ((Tr '예상하지 못한 오류가 발생했습니다.') -notmatch 'yes') "짧은 낱말 '예' 가 낱말 속에서 바뀜"
        Assert-Eq (Tr '예') 'yes' '단독 낱말은 번역'
    } finally { $script:UiLang = $lg }
}
It '영어 콘솔 모드: 결과 출력에 한글이 남지 않음 (점수 단위 포함)' {
    $lg = $script:UiLang; $script:UiLang = 'en'
    try {
        foreach ($k in $scenarios.Keys) {
            $d = New-Scenario $scenarios[$k].Data; $dx = Get-Diagnosis -Data $d
            $out = (Write-ConsoleResult $dx ([pscustomobject]@{ Html = 'x.html' }) 6>&1 | Out-String)
            $m = [regex]::Matches($out, '.{0,20}[가-힣]+.{0,20}'); Assert ($m.Count -eq 0) "[$k] 한글 남음: $(($m | Select-Object -First 3 | ForEach-Object Value) -join ' | ')"
        }
    } finally { $script:UiLang = $lg }
}
It '메인 화면: Enter 키로 검사 시작 (기본 단추), GUI 자동 검사에서도 확인' {
    $src = Get-Content -Raw (Join-Path $PSScriptRoot '..\PCCheck.ps1')
    Assert ($src -match [regex]::Escape('$f.AcceptButton = $start')) '기본 단추 지정'
    Assert ($src -match [regex]::Escape('$f.AcceptButton -ne $start')) 'CI GUI 흐름 검사에 포함'
}
It '창 제목: 매장 이름 표시 (없으면 프로그램 이름·버전만)' {
    Assert-Eq (Get-WindowTitle '') "$($script:AppName) v$($script:AppVersion)" '기본'
    Assert-Eq (Get-WindowTitle 'OO컴퓨터') "$($script:AppName) v$($script:AppVersion) — OO컴퓨터" '매장'
    $src = Get-Content -Raw (Join-Path $PSScriptRoot '..\PCCheck.ps1')
    Assert ($src -match [regex]::Escape('$f.Text = Get-WindowTitle $script:ShopText')) '메인 창에서 사용'
}
It '디스크 오류: USB·카드 리더에서 난 오류는 PC 내부 디스크 문제로 세지 않음' {
    Assert-Eq (Get-EventDiskNumber 'The device, \Device\Harddisk2\DR2, has a bad block.') 2 '번호 읽기'
    Assert ($null -eq (Get-EventDiskNumber 'no disk here')) '없으면 null'
    $disks = @([ordered]@{ Name = 'Samsung SSD'; DeviceId = '0'; Bus = 'NVMe'; Health = 'Healthy' }, [ordered]@{ Name = 'Card Reader'; DeviceId = '2'; Bus = 'USB'; Health = 'Healthy' })
    $ev = @(1..6 | ForEach-Object { [ordered]@{ T = (T $_); Source = 'disk'; Id = 11; DiskNum = 2; Msg = 'x' } })
    $dx = Get-Diagnosis -Data (New-Scenario @{ Disks = $disks; DiskEvents = $ev })
    Assert (-not (@($dx.Findings) | Where-Object { $_.Title -match '^디스크 오류 기록' })) '내부 디스크 오류로 안 셈'
    Assert-Eq @($dx.Findings | Where-Object { $_.Title -match 'USB·카드 리더 디스크 오류 6 건' }).Count 1 '참고로 표시'
    Assert-Eq $dx.Counts.Disk 0 '디스크 오류 수 0'
    $ev2 = @(1..6 | ForEach-Object { [ordered]@{ T = (T $_); Source = 'disk'; Id = 11; DiskNum = 0; Msg = 'x' } })
    Assert-Eq (Get-Diagnosis -Data (New-Scenario @{ Disks = $disks; DiskEvents = $ev2 })).Counts.Disk 6 '내부 디스크는 그대로'
    $ev3 = @(1..3 | ForEach-Object { [ordered]@{ T = (T $_); Source = 'disk'; Id = 153; DiskNum = 5; Msg = 'x' } })
    Assert-Eq (Get-Diagnosis -Data (New-Scenario @{ Disks = $disks; DiskEvents = $ev3 })).Counts.Disk 0 '목록에 없는 디스크(빈 카드 리더)도 외부'
    $ev4 = @([ordered]@{ T = (T 1); Source = 'disk'; Id = 7; DiskNum = $null; Msg = 'x' })
    Assert-Eq (Get-Diagnosis -Data (New-Scenario @{ Disks = $disks; DiskEvents = $ev4 })).Counts.Disk 1 '번호 모르면 내부로 (보수적)'
    $lg = $script:UiLang; $script:UiLang = 'en'
    try { $f = @($dx.Findings | Where-Object { $_.Title -match 'USB' })[0]; Assert ((Tr "$($f.Title) $($f.Detail)") -notmatch '[가-힣]') '영어' } finally { $script:UiLang = $lg }
}
It '그래픽 오류: 같은 멈춤의 Display 4101 과 LiveKernelEvent 141 은 한 번만 셈' {
    $t0 = (Get-Date).AddDays(-2)
    $ev = @([ordered]@{ T = (Format-T $t0); Source = 'Display'; Id = 4101; Xid = $null; Msg = 'x' },
            [ordered]@{ T = (Format-T $t0.AddSeconds(40)); Source = 'LiveKernelEvent'; Id = 1001; Xid = $null; Msg = 'LiveKernelEvent 141' },
            [ordered]@{ T = (Format-T $t0.AddHours(5)); Source = 'LiveKernelEvent'; Id = 1001; Xid = $null; Msg = 'LiveKernelEvent 117' })
    Assert-Eq @(Merge-GpuEvents $ev).Count 2 '중복 1건 제거, 따로 난 오류 보고는 유지'
    $dx = Get-Diagnosis -Data (New-Scenario @{ GpuEvents = $ev })
    Assert-Eq $dx.Counts.Gpu 2 '진단 집계 2건'
    Assert-Eq @(Merge-GpuEvents @()).Count 0 '빈 목록'
}
It '최근 추세: 최근 7일 문제가 이전보다 2배 이상 잦으면 안내' {
    $mk = { param($daysAgo) @($daysAgo | ForEach-Object { [ordered]@{ T = (T $_); Code = ''; PowerButton = $false } }) }
    $up = New-Scenario @{ Shutdowns = (& $mk @(1, 2, 3, 4, 20)) }; $up.Meta.Days = 30
    $tr = Get-ProblemTrend $up; Assert-Eq $tr.Recent 4 '최근 4'; Assert-Eq $tr.Earlier 1 '이전 1'; Assert $tr.Rising '증가'
    Assert (@((Get-Diagnosis -Data $up).Findings | Where-Object { $_.Title -match '잦아짐' }).Count -eq 1) '안내 표시'
    $flat = New-Scenario @{ Shutdowns = (& $mk @(1, 2, 3, 10, 12, 15, 18, 20, 22, 25)) }; $flat.Meta.Days = 30
    Assert (-not (Get-ProblemTrend $flat).Rising) '고르게 나면 증가 아님'
    $few = New-Scenario @{ Shutdowns = (& $mk @(1, 2)) }; $few.Meta.Days = 30
    Assert (-not (Get-ProblemTrend $few).Rising) '2건뿐이면 판단 안 함'
    $short = New-Scenario @{}; $short.Meta.Days = 7; Assert ($null -eq (Get-ProblemTrend $short)) '기간 7일이면 비교 안 함'
    $bs = New-Scenario @{ BugChecks = @([ordered]@{ T = (T 1); Code = '0x116' }); Shutdowns = @([ordered]@{ T = (T 1); Code = '0x116'; PowerButton = $false }) }; $bs.Meta.Days = 30
    Assert-Eq (Get-ProblemTrend $bs).Recent 1 '블루스크린 1번은 1건 (BugCheck + 41 중복 제외)'
    $lg = $script:UiLang; $script:UiLang = 'en'
    try { $f = @((Get-Diagnosis -Data $up).Findings | Where-Object { $_.Title -match '잦아짐' })[0]; Assert ((Tr "$($f.Title) $($f.Detail)") -notmatch '[가-힣]') "영어: $(Tr $f.Detail)" } finally { $script:UiLang = $lg }
}
It '날짜별 차트: 진단 집계와 같은 기준 (블루스크린 41·그래픽 중복·USB 디스크 제외)' {
    $t0 = (Get-Date).AddDays(-2)
    $d = New-Scenario @{
        Shutdowns = @([ordered]@{ T = (T 1); Code = ''; PowerButton = $false }, [ordered]@{ T = (T 2); Code = '0x116'; PowerButton = $false })
        BugChecks = @([ordered]@{ T = (T 2); Code = '0x116' })
        GpuEvents = @([ordered]@{ T = (Format-T $t0); Source = 'Display'; Id = 4101; Xid = $null; Msg = 'x' }, [ordered]@{ T = (Format-T $t0.AddSeconds(30)); Source = 'LiveKernelEvent'; Id = 1001; Xid = $null; Msg = 'x' })
        Disks = @([ordered]@{ Name = 'SSD'; DeviceId = '0'; Bus = 'NVMe'; Health = 'Healthy' }); DiskEvents = @([ordered]@{ T = (T 1); Source = 'disk'; Id = 11; DiskNum = 3; Msg = 'x' })
    }
    $sr = Get-TimelineSeries $d; $dx = Get-Diagnosis -Data $d
    Assert-Eq @($sr['갑자기 꺼짐'].T).Count $dx.Counts.PowerLoss '꺼짐 = 집계'
    Assert-Eq @($sr['그래픽'].T).Count $dx.Counts.Gpu '그래픽 = 집계'
    Assert-Eq @($sr['디스크 오류'].T).Count $dx.Counts.Disk '디스크 = 집계'
    Assert-Eq @($sr['갑자기 꺼짐'].T).Count 1 '블루스크린 41 제외'
    Assert ((Get-TimelineSvg $d) -match '<svg') '차트 생성'
}
It '그래픽 오류 직후 전원 버튼 강제 종료는 파워 부족 패턴으로 보지 않음' {
    $t0 = (Get-Date).AddDays(-2)
    $gpu = @([ordered]@{ T = (Format-T $t0); Source = 'Display'; Id = 4101; Xid = $null; Msg = 'x' })
    $btn = Get-Diagnosis -Data (New-Scenario @{ GpuEvents = $gpu; Shutdowns = @([ordered]@{ T = (Format-T $t0.AddMinutes(3)); Code = ''; PowerButton = $true }) })
    Assert (-not (@($btn.Findings) | Where-Object { $_.Title -match '^그래픽 오류 직후 꺼짐' })) '파워 패턴 아님'
    Assert-Eq @($btn.Findings | Where-Object { $_.Title -match '강제 종료 1 회' }).Count 1 '멈춤 후 강제 종료로 표시'
    $real = Get-Diagnosis -Data (New-Scenario @{ GpuEvents = $gpu; Shutdowns = @([ordered]@{ T = (Format-T $t0.AddMinutes(3)); Code = ''; PowerButton = $false }) })
    Assert-Eq @($real.Findings | Where-Object { $_.Title -match '^그래픽 오류 직후 꺼짐' }).Count 1 '진짜 전원 차단은 그대로'
    $lg = $script:UiLang; $script:UiLang = 'en'
    try { $f = @($btn.Findings | Where-Object { $_.Title -match '강제 종료' })[0]; Assert ((Tr "$($f.Title) $($f.Detail)") -notmatch '[가-힣]') '영어' } finally { $script:UiLang = $lg }
}
It '블루스크린 코드표: 흔한 코드가 모두 등록되고 설명은 영어로 번역됨' {
    $codes = '0xA', '0x1E', '0x3B', '0x50', '0x7E', '0x7F', '0x9F', '0xC2', '0xD1', '0xEF', '0xF4', '0x101', '0x109', '0x116', '0x117', '0x119', '0x124', '0x133', '0x139', '0x13A', '0x154', '0x18B', '0x19', '0x1A', '0x24', '0x7A', '0x77', '0xC000021A', '0x113', '0x10D', '0x144', '0x15F', '0x1CA'
    $lg = $script:UiLang
    foreach ($c in $codes) {
        $b = Get-BugInfo $c; Assert ($b.N -ne '기타') "$c 미등록"
        $script:UiLang = 'en'; try { Assert ((Tr $b.D) -notmatch '[가-힣]') "$c 설명 번역 없음: $($b.D)" } finally { $script:UiLang = $lg }
    }
    $dx = Get-Diagnosis -Data (New-Scenario @{ BugChecks = @([ordered]@{ T = (T 1); Code = '0x113' }, [ordered]@{ T = (T 2); Code = '0x113' }) })
    Assert-Eq @($dx.Causes)[0].Key 'GPU_DRIVER' '0x113 → 그래픽 드라이버'
}
It 'NVIDIA Xid 표: 설명이 모두 영어로 번역되고 흔한 코드 등록' {
    foreach ($x in 8, 13, 31, 32, 43, 48, 61, 62, 63, 64, 79, 94, 95, 119, 120, 154) { Assert ($script:XidDb.ContainsKey($x)) "Xid $x 미등록" }
    $lg = $script:UiLang; $script:UiLang = 'en'
    try { foreach ($k in $script:XidDb.Keys) { $dd = $script:XidDb[$k].D; Assert ((Tr $dd) -notmatch '[가-힣]') "Xid $k 번역 없음: $dd" } } finally { $script:UiLang = $lg }
}
It '영어: 내장 표(블루스크린·해결 순서·원인·정밀 검사·단계 이름)가 모두 번역됨' {
    $lg = $script:UiLang; $script:UiLang = 'en'; $miss = @()
    try {
        foreach ($k in $script:BugDb.Keys) { if ((Tr $script:BugDb[$k].D) -match '[가-힣]') { $miss += "BUG $k" } }
        foreach ($k in $script:Playbook.Keys) { foreach ($st in $script:Playbook[$k]) { if ((Tr $st) -match '[가-힣]') { $miss += "PB $k" } } }
        foreach ($k in $script:Causes.Keys) { foreach ($t in @($script:Causes[$k].Values)) { if ($t -is [string] -and (Tr $t) -match '[가-힣]') { $miss += "CAUSE $k" } } }
        foreach ($t in $script:ExternalTools) { foreach ($x in $t.Label, $t.Desc, $t.Help) { if ($x -and (Tr $x) -match '[가-힣]') { $miss += "TOOL $($t.Key)" } } }
        foreach ($p in $script:StagePlan) { if ((Tr $p.Name) -match '[가-힣]') { $miss += "STAGE $($p.Key)" } }
        Assert ($miss.Count -eq 0) "번역 없음: $(($miss | Select-Object -Unique) -join ', ')"
    } finally { $script:UiLang = $lg }
}
It '검사 소요 시간: 보고서 하단에 총 시간과 느린 단계 표시 (JSON 재분석 후에도, 영어 번역)' {
    $d = New-Scenario @{}; $d.Meta.ScanSec = 12.3; $d.Meta.StepSec = [ordered]@{ '시스템 정보' = 1.2; 'Windows 안정성 지수' = 8.4 }
    $h = New-HtmlReport -Data $d -Dx (Get-Diagnosis -Data $d)
    Assert ($h -match '검사 소요 12.3초 \(가장 오래 걸린 단계: Windows 안정성 지수 8.4초\)') '표시'
    $j = RoundTrip $d; Assert ((New-HtmlReport -Data $j -Dx (Get-Diagnosis -Data $j)) -match '검사 소요 12.3초') 'JSON 재분석 후에도'
    $d.Meta.StepSec = [ordered]@{ 'a' = 1 }; Assert ((New-HtmlReport -Data $d -Dx (Get-Diagnosis -Data $d)) -notmatch '가장 오래') '5초 미만이면 단계 표시 안 함'
    Assert ((New-HtmlReport -Data (New-Scenario @{}) -Dx (Get-Diagnosis -Data (New-Scenario @{}))) -notmatch '검사 소요') '정보 없으면 표시 안 함'
    $d.Meta.StepSec = [ordered]@{ 'Windows 안정성 지수' = 8.4 }
    $lg = $script:UiLang; $script:UiLang = 'en'
    try { Assert ((New-HtmlReport -Data $d -Dx (Get-Diagnosis -Data $d)) -match 'Scan took 12.3 s \(slowest step: Windows stability index 8.4 s\)') '영어' } finally { $script:UiLang = $lg }
}
It 'CI 배포 ZIP: 브라우저로 볼 수 있는 README.html 포함, 워크플로는 ASCII 만 (5.1 인라인 스크립트 규칙)' {
    $wf = Get-Content -Raw -Encoding UTF8 (Join-Path $PSScriptRoot '..\..\.github\workflows\pc-check.yml')
    Assert ($wf -match 'ConvertFrom-Markdown -Path \./README\.md') 'README 변환'; Assert ($wf -match "README\.html") 'README.html 저장'
    Assert (-not ($wf.ToCharArray() | Where-Object { [int]$_ -gt 127 })) '워크플로에 비 ASCII 문자 없음'
    if (Get-Command ConvertFrom-Markdown -ErrorAction SilentlyContinue) { Assert ((ConvertFrom-Markdown -Path (Join-Path $PSScriptRoot '..\README.md')).Html -match '<table') '변환 결과에 표' }
}
It 'CI: 지원 종료 예정(Node 20) 액션 버전을 쓰지 않음' {
    $wf = Get-Content -Raw (Join-Path $PSScriptRoot '..\..\.github\workflows\pc-check.yml')
    Assert ($wf -notmatch 'actions/checkout@v[1-4]\b') 'checkout 은 v5 이상 (Node 24)'
    Assert ($wf -notmatch 'actions/upload-artifact@v[1-5]\b') 'upload-artifact 는 v6 이상 (v5 는 아직 Node 20)'
    Assert ($wf -match 'actions/checkout@v\d+') 'checkout 사용'
}
It 'CI 릴리스: 태그(pc-check-v*) 또는 수동 실행(release)에서만, 테스트 통과 후, 쓰기 권한은 릴리스 작업에만' {
    $wf = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\..\.github\workflows\pc-check.yml'))
    $rel = [regex]::Match($wf, '(?s)\n  release:.*$').Value
    Assert ($rel) '릴리스 작업 있음'
    Assert ($rel -match 'needs:\s*windows') '테스트 작업 통과 후'
    Assert ($rel -match "startsWith\(github\.ref, 'refs/tags/pc-check-v'\)") '태그에서만'
    Assert ($rel -match "github\.event_name == 'workflow_dispatch' && inputs\.release") '수동 실행(release=true)으로도'
    Assert ($wf -match '(?s)workflow_dispatch:\s+inputs:\s+release:.*?default: false') '수동 실행 기본값은 릴리스 안 함'
    Assert ($rel -match 'contents:\s*write') '릴리스 작업만 쓰기'
    Assert ([regex]::Match($wf, '(?s)^.*?\njobs:').Value -match 'contents:\s*read') '기본 권한은 읽기'
    Assert ($rel -match 'PCCheck\.zip' -and $rel -match 'CHANGELOG\.md') 'ZIP 과 변경 이력을 올림'
}
It '-HideName: PC 이름을 같은 PC 면 같은 코드로 가리고 보고서·요약에 원래 이름이 남지 않음' {
    $d = New-Scenario @{ AppCrashes = @([ordered]@{ T = (T 1); App = 'game.exe'; Msg = 'C:\Users\honggd\AppData\Local\game.exe crashed' }) }
    $d.Meta.Computer = 'HONGGILDONG-PC'
    $d.Blackbox = @([ordered]@{ File = 'PCCheck_blackbox_HONGGILDONG-PC_20261114_100000.csv'; Level = 'ok'; Title = 'x'; Detail = 'y' })
    $d = Hide-ComputerName $d 'honggd'
    Assert ($d.Meta.Computer -match '^PC-[0-9a-f]{6}$') "코드 $($d.Meta.Computer)"
    $c1 = $d.Meta.Computer; $d = Hide-ComputerName $d 'honggd'; Assert-Eq $d.Meta.Computer $c1 '두 번 적용해도 그대로'
    $e = New-Scenario @{}; $e.Meta.Computer = 'honggildong-pc'; $e = Hide-ComputerName $e; Assert-Eq $e.Meta.Computer $c1 '같은 PC 는 같은 코드 (대소문자 무관)'
    $all = ConvertTo-Json -InputObject $d -Depth 8
    Assert ($all -notmatch 'HONGGILDONG') '블랙박스 파일 이름 등 자료 전체에서 PC 이름 제거'
    Assert ($all -notmatch 'honggd') '경로 속 사용자 이름 제거'; Assert ($all -match 'Users\\\\user\\\\') '경로는 user 로'
    $dx = Get-Diagnosis -Data $d
    foreach ($t in @((New-HtmlReport -Data $d -Dx $dx), (Get-SummaryText $d $dx), (ConvertTo-Json -InputObject $d -Depth 6))) { Assert ($t -notmatch 'HONGGILDONG') '원래 이름 없음' }
    Assert ((Get-ConsoleRelaunchArgs -Path 'x.ps1' -Days 30 -HideName) -contains '-HideName') '콘솔 재실행에도 전달'
}
It '-HideName: 짧은 PC 이름(PC)이 다른 낱말(PCIe·PCCheck) 속에서는 바뀌지 않음' {
    $d = New-Scenario @{ Whea = @([ordered]@{ T = (T 1); Id = 17; Level = 3; Comp = 'PCI Express Root Port'; Msg = 'PCIe corrected error' }) }
    $d.Meta.Computer = 'PC'
    $d.Blackbox = @([ordered]@{ File = 'PCCheck_blackbox_PC_20261114_100000.csv'; Level = 'ok'; Title = 'x'; Detail = 'y' })
    $x = Hide-ComputerName $d
    $all = ConvertTo-Json -InputObject $x -Depth 8
    Assert ($all -match 'PCIe corrected error') 'PCIe 유지'; Assert ($all -match 'PCI Express') 'PCI 유지'
    Assert ($all -match 'PCCheck_blackbox_PC-[0-9a-f]{6}_2026') '파일 이름 속 PC 이름만 바뀜'
    Assert ($x.Meta.Computer -match '^PC-[0-9a-f]{6}$') '이름 바뀜'
}
It '덤프와 이벤트의 같은 블루스크린은 한 번만 셈' {
    $dx = Get-Diagnosis -Data (New-Scenario @{
        BugChecks = @([ordered]@{ T = (T 1); Code = '0x116' })
        Dumps = @([ordered]@{ T = (T 1 2); Name = 'a.dmp'; SizeKB = 900; Code = '0x116' })
        Shutdowns = @([ordered]@{ T = (T 1 1); Code = '0x116'; PowerButton = $false }) })
    Assert-Eq $dx.Counts.Bsod 1 '블루스크린 수'
    Assert-Eq $dx.Counts.PowerLoss 0 '전원 끊김 수'
}

It '가상 머신에서는 RAM 혼용 경고 생략, 안내 표시' {
    $over = @{ Dimms = @([ordered]@{ Slot = 'A'; SizeGB = 8; Part = 'X' }, [ordered]@{ Slot = 'B'; SizeGB = 16; Part = 'Y' }) }
    $d = New-Scenario $over; $d.System.IsVM = $true
    $dx = Get-Diagnosis -Data $d
    Assert (-not (@($dx.Findings) | Where-Object { $_.Title -match '섞어' })) '혼용 경고 없어야 함'
    Assert (@($dx.Findings) | Where-Object { $_.Title -match '가상 머신' }) '가상 머신 안내'
    $d2 = New-Scenario $over
    Assert (@((Get-Diagnosis -Data $d2).Findings) | Where-Object { $_.Title -match '섞어' }) '실제 PC 에서는 혼용 경고'
}
It 'AMD/Intel: Windows GPU 센서 고온 판정 (NVIDIA 정보 없을 때만)' {
    $d = New-Scenario @{ GpuSensors = @([ordered]@{ Index = 0; TempC = 94; FanRPM = 3000 }) }
    Assert (@((Get-Diagnosis -Data $d).Findings) | Where-Object { $_.Title -match '94' }) '고온 경고'
    $d2 = New-Scenario @{ GpuSensors = @([ordered]@{ Index = 0; TempC = 60; FanRPM = 1000 }) }
    Assert (-not (@((Get-Diagnosis -Data $d2).Findings) | Where-Object { $_.Title -match '그래픽카드 온도' })) '정상 온도'
}
It 'GPU 센서 읽기는 지원 안 되는 환경에서도 오류 없이 빈 결과' {
    $r = @(Get-GpuSensors); Assert ($r.Count -ge 0) 'ok'
}
It '디스크 종류·연결 방식: 숫자(BusType 7·9·17, MediaType 3·4)로 와도 이름으로 통일, 수집 단계에서 사용' {
    Assert-Eq (Format-DiskBus 7) 'USB' 'USB'; Assert-Eq (Format-DiskBus '9') 'iSCSI' 'iSCSI'; Assert-Eq (Format-DiskBus 17) 'NVMe' 'NVMe'; Assert-Eq (Format-DiskBus 12) 'SD' 'SD'
    Assert-Eq (Format-DiskBus 'SATA') 'SATA' '이름은 그대로'; Assert-Eq (Format-DiskBus $null) '' '없음'
    Assert-Eq (Format-DiskMedia 3) 'HDD' 'HDD'; Assert-Eq (Format-DiskMedia 4) 'SSD' 'SSD'; Assert-Eq (Format-DiskMedia 'SSD') 'SSD' '이름은 그대로'
    $src = [IO.File]::ReadAllText((Join-Path $root 'PCCheck.ps1'))
    Assert ($src -match 'Media = \(Format-DiskMedia \$_\.MediaType\); Bus = \(Format-DiskBus \$_\.BusType\)') '수집 단계에서 변환'
    $d = New-Scenario @{ Disks = @([ordered]@{ Name = 'v'; Media = (Format-DiskMedia 0); Bus = (Format-DiskBus 9); SizeGB = 100; Health = 'Healthy' }, [ordered]@{ Name = 'u'; Media = (Format-DiskMedia 0); Bus = (Format-DiskBus 7); SizeGB = 16; Health = 'Healthy' }) }
    Assert (Test-Diskless $d) '숫자로 온 iSCSI + USB 도 노하드'
}
It '디스크 숫자 값(이전 버전 JSON): -FromJson 재분석에서도 USB·iSCSI·HDD 판정과 보고서 표시가 이름으로' {
    $d = New-Scenario @{ Disks = @([ordered]@{ Name = 'v'; Media = '0'; Bus = '9'; SizeGB = 100; Health = 'Healthy' }, [ordered]@{ Name = 'u'; Media = '0'; Bus = '7'; SizeGB = 16; Health = 'Unhealthy' }) }
    $j = RoundTrip $d
    Assert (Test-Diskless $j) '노하드 (iSCSI 9 + USB 7)'
    $dx = Get-Diagnosis -Data $j
    Assert (-not (@($dx.Causes) | Where-Object { $_.Key -eq 'DISK' })) 'USB(7) 고장은 디스크 원인 아님'
    $h = New-HtmlReport -Data $j -Dx $dx
    Assert ($h -match 'iSCSI' -and $h -match 'USB') '보고서에 이름으로 표시'
    $hd = New-Scenario @{ Disks = @([ordered]@{ Name = 'h'; Media = '3'; Bus = '11'; SizeGB = 1000; Health = '0'; TempC = 58 }) }
    Assert (@((Get-Diagnosis -Data (RoundTrip $hd)).Findings) | Where-Object { $_.Title -match '^HDD 온도 높음' }) 'HDD(3) 온도 기준'
}
It '견고성: 숫자 칸에 [N/A]·문자·빈 값이 있어도(손으로 고친·다른 도구 JSON) 진단·보고서·요약이 멈추지 않음' {
    $fails = @()
    $fields = @{ Disks = @('Health', 'WearPct', 'ReadErr', 'TempC', 'SizeGB'); Dimms = @('SizeGB', 'ConfiguredMHz'); NvSmi = @('Temp', 'Util', 'PowerLimitW'); GpuSensors = @('TempC') }
    foreach ($arr in $fields.Keys) { foreach ($f in $fields[$arr]) { foreach ($v in @('[N/A]', 'abc', '', $null)) {
        $d = New-Scenario @{}
        $o = [ordered]@{ T = (T 1); Name = 'X'; Vendor = 'NVIDIA'; Health = 'Healthy'; Bus = 'SATA'; Media = 'SSD'; SizeGB = 8; ConfiguredMHz = 3200; DDR = 'DDR4'; Temp = 50; TempC = 50 }
        $o[$f] = $v; $d[$arr] = @($o)
        try { $dx = Get-Diagnosis -Data $d; $null = New-HtmlReport -Data $d -Dx $dx; $null = Get-SummaryText $d $dx } catch { $fails += "$arr.$f='$v': $($_.Exception.Message)" }
    } } }
    foreach ($v in '[N/A]', 'abc') { $d = New-Scenario @{}; $d.Thermal = @($v); try { $null = Get-Diagnosis -Data $d } catch { $fails += "Thermal='$v'" } }
    foreach ($v in '[N/A]', 'abc') {
        $cases = @(
            @('Meta.Days', { param($d) $d.Meta.Days = $v }), @('Meta.ScanSec', { param($d) $d.Meta.ScanSec = $v }),
            @('System.CrashDump', { param($d) $d.System.CrashDump = $v }), @('System.PageFiles', { param($d) $d.System.PageFiles = $v }),
            @('GpuEvents.Xid', { param($d) $d.GpuEvents = @([ordered]@{ T = (T 1); Source = 'nvlddmkm'; Id = 13; Xid = $v; Msg = 'x' }) }),
            @('Blackbox.MaxGpuPowerW', { param($d) $d.Blackbox = @([ordered]@{ Level = 'ok'; Cause = ''; Title = 't'; End = (T 1); MaxGpuPowerW = $v }) }),
            @('Blackbox.Cause', { param($d) $d.Blackbox = @([ordered]@{ Level = 'bad'; Cause = $v; Title = 't'; End = (T 1) }) }),
            @('LogCoverage', { param($d) $d.LogCoverage = $v }),
            @('Encryption', { param($d) $d.Encryption = $v }),
            @('DiskEvents.52', { param($d) $d.DiskEvents = @([ordered]@{ T = (T 1); Source = 'disk'; Id = $v; DiskNum = $v; Msg = $v }, [ordered]@{ T = $v; Source = $v; Id = 52; DiskNum = $v; Msg = 'x' }) }),
            @('System.Microcode', { param($d) $d.System.CPU = 'Intel(R) Core(TM) i9-14900K'; $d.System.CpuSig = $v; $d.System.Microcode = $v; $d.System.MicrocodeBios = $v }),
            @('Devices', { param($d) $d.Devices = @($v, [ordered]@{ Name = $v; Class = 'Display'; Code = $v; Present = $v; Service = 'BasicDisplay'; Bus = 'PCI'; Ids = $v }, [ordered]@{ Name = 'x'; Class = $v; Code = 43; Present = $true; Service = $v; Bus = $v; Ids = 'VEN_10DE&DEV_2206' }, [ordered]@{ Name = $null; Class = 'USB'; Code = 43; Present = $null; Service = $null; Bus = 'USB'; Ids = $null }) }),
            @('Gpus.Basic', { param($d) $d.Gpus = @([ordered]@{ Name = $v; Vendor = $v; VramGB = $v; Driver = $v; DriverDate = $v; Status = $v; Basic = $v }, [ordered]@{ Name = 'NVIDIA GPU [VEN_10DE&DEV_2786]'; Vendor = 'NVIDIA'; DriverDate = $v; Basic = $true }) }),
            @('Encryption.Protection', { param($d) $d.Encryption = [ordered]@{ Source = $v; Drive = $v; Protection = $v; Conversion = $v; RecoveryPassword = $v } }),
            @('Encryption.On', { param($d) $d.Encryption = [ordered]@{ Source = 'wmi'; Drive = $v; Protection = 'on'; Conversion = $v; RecoveryPassword = $v } }),
            @('LogCoverage.System', { param($d) $d.LogCoverage = [ordered]@{ System = [ordered]@{ Oldest = $v; Records = $v; SizeMB = $v; MaxMB = $v; Full = $v }; Clears = @([ordered]@{ T = $v; Channel = 'System' }, $v) } }),
            @('Meta.EventQueries', { param($d) $d.Meta.EventQueries = @($v, [ordered]@{ Log = 'System'; Provider = $v; Ids = $v; Status = $v; Count = $v; Capped = $v }) }))
        foreach ($c in $cases) { $d = New-Scenario @{}; & $c[1] $d; try { $dx = Get-Diagnosis -Data $d; $null = New-HtmlReport -Data $d -Dx $dx; $null = Get-SummaryText $d $dx } catch { $fails += "$($c[0])='$v': $($_.Exception.Message)" } }
    }
    Assert-Eq $fails.Count 0 ($fails -join ' / ')
    Assert-Eq (Get-Num '12.5') 12.5 '숫자'; Assert ($null -eq (Get-Num '[N/A]')) '숫자 아님'; Assert ($null -eq (Get-Num $true)) 'bool 은 숫자 아님'
    $d = New-Scenario @{}; $d.Disks[0].WearPct = '95'
    Assert (@((Get-Diagnosis -Data $d).Findings) | Where-Object { $_.Title -match 'SSD 수명 소진' }) '문자 숫자 95 는 그대로 판정'
}
It '디스크 SMART 확장 (CrystalDiskInfo 방식): 쓰기 오류·오래 쓴 HDD 판정, 최고 허용 온도(드라이브 보고)는 표시만 (영어)' {
    $d = New-Scenario @{}
    $d.Disks = @([ordered]@{ Name = 'WDC WD10EZEX'; Media = 'HDD'; Bus = 'SATA'; SizeGB = 1000; Health = 'Healthy'; TempC = 40; TempMaxC = 63; PowerOnHours = 43800; WriteErr = 2; ReadErr = 0 })
    $dx = Get-Diagnosis -Data $d
    $t = (@($dx.Findings) | ForEach-Object { $_.Title }) -join ' / '
    Assert ($t -match '디스크 쓰기 오류 \(WDC WD10EZEX\)') "쓰기 오류: $t"
    Assert ($t -match '오래 사용한 하드디스크 \(WDC WD10EZEX, 약 5 년\)') "오래 쓴 HDD: $t"
    Assert ($t -notmatch '최고 온도|최고 허용|뜨거웠') "최고 허용 온도는 판정하지 않음 (드라이브가 알려 준 경고 온도일 뿐): $t"
    Assert (@($dx.Causes) | Where-Object { $_.Key -eq 'DISK' }) '쓰기 오류는 디스크 원인'
    $h = New-HtmlReport -Data $d -Dx $dx
    Assert ($h -match '쓰기오류' -and $h -match '최고 허용\(드라이브 보고\)' -and $h -match '<td>63 &#176;C</td>' -and $h -match '<td>2</td>') '보고서 표 (최고 허용 온도·쓰기 오류)'
    Assert ($h -match '실제로 그 온도까지 올라갔다는 뜻이 아님') '최고 허용 설명'
    $nt = New-Scenario @{}; $nt.Disks[0].TempMaxC = $null
    Assert ((New-HtmlReport -Data $nt -Dx (Get-Diagnosis -Data $nt)) -notmatch '실제로 그 온도까지') '값이 없으면 설명도 없음'
    $ssd = New-Scenario @{}; $ssd.Disks[0].PowerOnHours = 50000; $ssd.Disks[0].TempMaxC = 70
    Assert (-not (@((Get-Diagnosis -Data $ssd).Findings) | Where-Object { $_.Title -match '오래 사용한|최고 온도' })) 'SSD 5만 시간·70°C 는 안내 없음'
    $src = [IO.File]::ReadAllText((Join-Path $root 'PCCheck.ps1'))
    Assert ($src -match 'WriteErr = \$r\.WriteErrorsUncorrected; TempMaxC = \$r\.TemperatureMax') '수집'
    $old = $script:UiLang; $script:UiLang = 'en'
    try { $he = New-HtmlReport -Data $d -Dx (Get-Diagnosis -Data $d); $ko = @([regex]::Matches($he, '[^<>"]{0,15}[가-힣]+[^<>"]{0,15}') | ForEach-Object { $_.Value }); Assert-Eq $ko.Count 0 "영어: $($ko -join ' | ')" } finally { $script:UiLang = $old }
}
It '디스크 읽기 속도 (CrystalDiskMark 대신, 읽기 전용): 기존 파일을 시간·양 제한으로 읽어 MB/s, 매우 느리면 경고, 파일은 그대로 (영어)' {
    [void][IO.Directory]::CreateDirectory($OutDir); $f = Join-Path $OutDir 'readspeed.bin'
    $fs = [IO.File]::Create($f); $fs.SetLength(40MB); $fs.Dispose(); $before = (Get-Item -LiteralPath $f).LastWriteTimeUtc
    $r = Measure-FileReadSpeed $f 32 2
    Assert ($r -and $r.MBps -gt 0 -and $r.MB -eq 32) "측정: $($r.MB) MB, $($r.MBps) MB/s"
    Assert-Eq (Get-Item -LiteralPath $f).Length 40MB '파일 크기 그대로'; Assert-Eq (Get-Item -LiteralPath $f).LastWriteTimeUtc $before '파일 수정 안 함'
    Assert ($null -eq (Measure-FileReadSpeed (Join-Path $OutDir 'none.bin'))) '없는 파일 → 빈 값'
    $d = New-Scenario @{ DiskRead = [ordered]@{ File = 'x.dll'; MB = 64; MBps = 12.5 } }
    $dx = Get-Diagnosis -Data $d
    Assert (@($dx.Findings) | Where-Object { $_.Title -eq '시스템 디스크 읽기가 매우 느림 (12.5 MB/s)' }) '느림 경고'
    $ok = New-Scenario @{ DiskRead = [ordered]@{ File = 'x.dll'; MB = 128; MBps = 2100 } }
    Assert (-not (@((Get-Diagnosis -Data $ok).Findings) | Where-Object { $_.Title -match '느림' })) '빠르면 경고 없음'
    Assert ((@(Get-PartsSummary $ok) | Where-Object { $_[0] -eq '저장장치' })[1] -match '읽기 2100 MB/s') '부품 요약에 속도'
    $src = [IO.File]::ReadAllText((Join-Path $root 'PCCheck.ps1')); Assert ($src -match '\$D\.DiskRead = Measure-SystemDiskRead') '수집'
    $old = $script:UiLang; $script:UiLang = 'en'
    try { foreach ($x in $d, $ok) { $h = New-HtmlReport -Data $x -Dx (Get-Diagnosis -Data $x); $ko = @([regex]::Matches($h, '[^<>"]{0,15}[가-힣]+[^<>"]{0,15}') | ForEach-Object { $_.Value }); Assert-Eq $ko.Count 0 "영어: $($ko -join ' | ')" } } finally { $script:UiLang = $old }
}
It '디스크 종합 상태 (CrystalDiskInfo 방식): 좋음·주의·나쁨 한 단어로, 보고서 표·부품 요약에 (영어)' {
    $g = { param($h) $o = [ordered]@{ Name = 'D'; Media = 'SSD'; Bus = 'NVMe'; SizeGB = 500; Health = 'Healthy'; TempC = 40; WearPct = 3; ReadErr = 0 }; foreach ($k in $h.Keys) { $o[$k] = $h[$k] }; $o }
    Assert-Eq (Get-DiskStatus (& $g @{})) '좋음' '정상'
    Assert-Eq (Get-DiskStatus (& $g @{ Health = 'Warning' })) '주의' '상태 경고'
    Assert-Eq (Get-DiskStatus (& $g @{ WearPct = 85 })) '주의' '마모 85%'
    Assert-Eq (Get-DiskStatus (& $g @{ ReadErr = 2 })) '주의' '읽기 오류'
    Assert-Eq (Get-DiskStatus (& $g @{ WriteErr = 1 })) '주의' '쓰기 오류'
    Assert-Eq (Get-DiskStatus (& $g @{ Media = 'HDD'; TempC = 57 })) '주의' 'HDD 57°C'
    Assert-Eq (Get-DiskStatus (& $g @{ Health = 'Unhealthy' })) '나쁨' '상태 이상'
    Assert-Eq (Get-DiskStatus (& $g @{ WearPct = 99 })) '주의' '마모 99% 는 수명(보증 쓰기량) 추정일 뿐 고장 상태 아님 → 주의'
    Assert-Eq (Get-DiskStatus ([ordered]@{ Name = 'iSCSI'; Health = 'Unknown' })) '' '정보 없음'
    $d = New-Scenario @{}; $d.Disks[0].WearPct = 85
    $h = New-HtmlReport -Data $d -Dx (Get-Diagnosis -Data $d)
    Assert ($h -match '<th>종합</th>' -and $h -match '<td>주의</td>') '보고서 표'
    Assert ((@(Get-PartsSummary $d) | Where-Object { $_[0] -eq '저장장치' })[1] -match '\[주의\]') '부품 요약'
    $old = $script:UiLang; $script:UiLang = 'en'
    try { $he = New-HtmlReport -Data $d -Dx (Get-Diagnosis -Data $d); Assert ($he -match '<td>Warning</td>' -and $he -match '\[Warning\]') '영어 표시'; $ko = @([regex]::Matches($he, '[^<>"]{0,15}[가-힣]+[^<>"]{0,15}') | ForEach-Object { $_.Value }); Assert-Eq $ko.Count 0 "영어: $($ko -join ' | ')" } finally { $script:UiLang = $old }
}
It '디스크 온도: HDD 는 55°C 부터 HDD 안내(NVMe 방열판 아님), SSD 는 70°C 부터 (영어 번역)' {
    $hdd = [ordered]@{ Name = 'WDC WD20EZAZ'; Media = 'HDD'; Bus = 'SATA'; SizeGB = 2000; Health = 'Healthy'; TempC = 58 }
    $d = New-Scenario @{}; $d.Disks = @($d.Disks) + @($hdd)
    $f = @(@((Get-Diagnosis -Data $d).Findings) | Where-Object { $_.Title -match '온도 높음' })
    Assert-Eq $f.Count 1 'HDD 58°C 경고'; Assert ($f[0].Title -match '^HDD 온도 높음 \(58 °C\)' -and $f[0].Detail -notmatch 'NVMe') "HDD 안내: $($f[0].Title) / $($f[0].Detail)"
    $d.Disks[0].TempC = 65
    Assert-Eq @(@((Get-Diagnosis -Data $d).Findings) | Where-Object { $_.Title -match 'SSD 온도' }).Count 0 'SSD 65°C 는 정상'
    $d.Disks[0].TempC = 72
    Assert-Eq @(@((Get-Diagnosis -Data $d).Findings) | Where-Object { $_.Title -match 'SSD 온도 높음' }).Count 1 'SSD 72°C 경고'
    $old = $script:UiLang; $script:UiLang = 'en'
    try { $h = New-HtmlReport -Data $d -Dx (Get-Diagnosis -Data $d); $ko = @([regex]::Matches($h, '[^<>"]{0,15}[가-힣]+[^<>"]{0,15}') | ForEach-Object { $_.Value }); Assert-Eq $ko.Count 0 "영어 보고서 한글: $($ko -join ' | ')" } finally { $script:UiLang = $old }
}
It '디스크 상태: 고장 난 USB 메모리·카드는 안내만, PC 디스크 원인 점수·감점 없음 (영어 번역)' {
    $usbBad = [ordered]@{ Name = 'Generic USB Flash'; Media = 'Unspecified'; Bus = 'USB'; SizeGB = 16; Health = 'Unhealthy'; WearPct = 99 }
    $d = New-Scenario @{}; $d.Disks = @($d.Disks) + @($usbBad)
    $dx = Get-Diagnosis -Data $d
    Assert (-not (@($dx.Causes) | Where-Object { $_.Key -eq 'DISK' })) '디스크 원인 없음'
    Assert-Eq $dx.Health 100 '감점 없음'
    $f = @($dx.Findings) | Where-Object { $_.Title -match '외장 저장장치 상태 이상: Generic USB Flash' }
    Assert ($f -and $f.Level -eq 'warn') '안내 표시'
    $d2 = New-Scenario @{}; $d2.Disks[0].Health = 'Unhealthy'
    Assert (@((Get-Diagnosis -Data $d2).Causes) | Where-Object { $_.Key -eq 'DISK' }) '내장 디스크는 그대로 원인'
    $old = $script:UiLang; $script:UiLang = 'en'
    try { $h = New-HtmlReport -Data $d -Dx (Get-Diagnosis -Data $d); $ko = @([regex]::Matches($h, '[^<>"]{0,15}[가-힣]+[^<>"]{0,15}') | ForEach-Object { $_.Value }); Assert-Eq $ko.Count 0 "영어 보고서 한글: $($ko -join ' | ')" } finally { $script:UiLang = $old }
}
It '노하드 감지: 블랙박스용 USB 메모리·외장 SSD 를 꽂아도 노하드로 인식, USB 만 있는 경우는 아님' {
    $iscsi = [ordered]@{ Name = 'MSFT Virtual HD'; Media = 'Unspecified'; Bus = 'iSCSI'; SizeGB = 120; Health = 'Healthy' }
    $usb = [ordered]@{ Name = 'SanDisk Ultra'; Media = 'Unspecified'; Bus = 'USB'; SizeGB = 32; Health = 'Healthy' }
    $sd = [ordered]@{ Name = 'Card Reader'; Media = 'Unspecified'; Bus = 'SD'; SizeGB = 64; Health = 'Healthy' }
    Assert (Test-Diskless (New-Scenario @{ Disks = @($iscsi, $usb) })) 'iSCSI + USB = 노하드'
    Assert (Test-Diskless (New-Scenario @{ Disks = @($iscsi, $usb, $sd) })) 'iSCSI + USB + SD = 노하드'
    Assert (-not (Test-Diskless (New-Scenario @{ Disks = @($usb) }))) 'USB 만 = 판단 안 함'
    $nvme = [ordered]@{ Name = 'Samsung SSD 990'; Media = 'SSD'; Bus = 'NVMe'; SizeGB = 1000; Health = 'Healthy' }
    Assert (-not (Test-Diskless (New-Scenario @{ Disks = @($nvme, $usb) }))) '내장 SSD 있으면 노하드 아님'
    $d = New-Scenario @{ Disks = @($iscsi, $usb) }
    Assert-Eq (Get-ReportDir $d 'C:\Users\a\Desktop\PC진단' $true 'E:\') 'E:\PC진단_reports' 'USB 를 꽂은 노하드는 보고서를 USB 에'
}
It '노하드(iSCSI·가상 디스크만) 감지 → 블랙박스 안내, 기록 있으면 참고로' {
    $d = New-Scenario @{ Disks = @([ordered]@{ Name = 'CCBoot iSCSI Disk'; Media = 'Unspecified'; Bus = 'iSCSI'; SizeGB = 120; Health = 'Healthy' }) }
    $f = @((Get-Diagnosis -Data $d).Findings | Where-Object { $_.Title -match '노하드' })
    Assert-Eq $f.Count 1 '감지'; Assert-Eq $f[0].Level 'warn' '블랙박스 없으면 경고'
    $d.Blackbox = @([ordered]@{ Level = 'ok'; Title = 'x'; Detail = 'y' })
    Assert-Eq @((Get-Diagnosis -Data $d).Findings | Where-Object { $_.Title -match '노하드' })[0].Level 'info' '블랙박스 있으면 참고'
    Assert (-not (@((Get-Diagnosis -Data (New-Scenario @{})).Findings) | Where-Object { $_.Title -match '노하드' })) '일반 NVMe PC 는 아님'
    $vm = New-Scenario @{ Disks = @([ordered]@{ Name = 'Msft Virtual Disk'; Bus = 'Virtual'; Health = 'Healthy' }) }; $vm.System.IsVM = $true
    Assert (-not (@((Get-Diagnosis -Data $vm).Findings) | Where-Object { $_.Title -match '노하드' })) '가상 머신은 제외'
    $script:UiLang = 'en'; try { Assert ((Tr "$($f[0].Title) $($f[0].Detail)") -notmatch '[가-힣]') '영어' } finally { $script:UiLang = 'ko' }
}
It '덤프 저장 꺼짐·페이지 파일 없음 안내' {

    $d = New-Scenario @{}; $d.System.CrashDump = 0; $d.System.PageFiles = 0
    $t = @((Get-Diagnosis -Data $d).Findings | ForEach-Object { $_.Title })
    Assert ($t -match '덤프 저장이 꺼져') '덤프'; Assert ($t -match '페이지 파일') '페이지 파일'
    $d2 = New-Scenario @{}; $d2.System.CrashDump = 7; $d2.System.PageFiles = 1
    Assert (-not (@((Get-Diagnosis -Data $d2).Findings | ForEach-Object { $_.Title }) -match '덤프 저장|페이지 파일')) '정상 설정은 안내 없음'
}
It '단일 항목 목록 (5.1 배열 풀림 회귀 방지)' {

    $d = RoundTrip (New-Scenario @{ Whea = @([ordered]@{ T = (T 1); Id = 47; Level = 3; Comp = 'Memory'; Msg = 'x' }); DriverInstalls = @([ordered]@{ T = (T 3); Msg = 'NVIDIA' }); GpuEvents = @([ordered]@{ T = (T 2); Source = 'Display'; Id = 4101; Xid = $null; Msg = 'TDR' }) })
    $dx = Get-Diagnosis -Data $d
    Assert-Eq $dx.Counts.Whea 1 'WHEA 1건'; Assert-Eq $dx.Counts.Gpu 1 'GPU 1건'
    Assert (@($dx.Findings) | Where-Object { $_.Title -match '설치 직후' }) '드라이버 설치 직후 판정'
}

It '권장 파워 용량: Ti·SUPER·XT 변형은 기본 모델보다 먼저, 최신 모델 포함' {
    $cases = @(@('NVIDIA GeForce RTX 3080 Ti', 350), @('NVIDIA GeForce RTX 3080', 320), @('NVIDIA GeForce RTX 3070 Ti', 290), @('NVIDIA GeForce RTX 3060 Ti', 200),
               @('NVIDIA GeForce RTX 4070 SUPER', 220), @('NVIDIA GeForce RTX 5070 Ti', 300), @('NVIDIA GeForce RTX 5060', 145), @('AMD Radeon RX 9070 XT', 304),
               @('AMD Radeon RX 6800 XT', 300), @('AMD Radeon RX 6800', 250), @('AMD Radeon RX 7900 XTX', 355), @('Intel(R) Arc(TM) B580 Graphics', 190), @('Intel(R) Arc(TM) A770 Graphics', 225))
    foreach ($c in $cases) {
        $d = New-Scenario @{}; $d.Gpus = @([ordered]@{ Name = $c[0]; Vendor = $(if ($c[0] -match 'NVIDIA') { 'NVIDIA' } elseif ($c[0] -match 'AMD') { 'AMD' } else { 'Intel' }) })
        Assert-Eq (Get-PsuEstimate $d).GpuW $c[1] $c[0]
    }
}
It '권장 파워 용량: 그래픽카드 2장이면 합계로 계산 (가장 큰 한 장만 보지 않음), 내장 그래픽은 0' {
    $g = { param($n, $v) [ordered]@{ Name = $n; Vendor = $v; VramGB = 8; Driver = '1'; DriverDate = (T 10); Status = 'OK' } }
    $d = New-Scenario @{}; $d.Gpus = @((& $g 'NVIDIA GeForce RTX 4070' 'NVIDIA'), (& $g 'NVIDIA GeForce RTX 3060' 'NVIDIA'), (& $g 'Intel(R) UHD Graphics 770' 'Intel'))
    $e = Get-PsuEstimate $d
    Assert-Eq $e.GpuW 370 '200 + 170 (내장 0)'
    $d.NvSmi = @([ordered]@{ PowerLimitW = 220 }, [ordered]@{ PowerLimitW = 170 })
    Assert-Eq (Get-PsuEstimate $d).GpuW 390 '전력 제한값 합계'
    $one = New-Scenario @{}; $one.Gpus = @((& $g 'NVIDIA GeForce RTX 4070' 'NVIDIA'))
    Assert-Eq (Get-PsuEstimate $one).GpuW 200 '한 장은 그대로'
}
It '노트북: 갑자기 꺼짐이 파워 원인이면 데스크톱 파워 교체 대신 어댑터·배터리 안내 (내장 그래픽 노트북 포함, 영어)' {
    $mk = { param([bool]$lap) $d = New-Scenario @{ Shutdowns = @(1..5 | ForEach-Object { [ordered]@{ T = (T $_); Code = ''; PowerButton = $false } }) }; $d.System.IsLaptop = $lap; $d.Gpus = @([ordered]@{ Name = 'Intel(R) Iris(R) Xe Graphics'; Vendor = 'Intel'; VramGB = 1; Driver = '1'; DriverDate = (T 10); Status = 'OK' }); $d }
    $dx = Get-Diagnosis -Data (& $mk $true)
    $p = @($dx.Causes) | Where-Object { $_.Key -eq 'PSU' }
    Assert ($p) '전원 원인'; Assert-Eq $p.Name '전원(어댑터·배터리)' '노트북 이름'
    Assert ((@($p.Steps) -join ' ') -match '어댑터' -and (@($p.Steps) -join ' ') -notmatch '8핀') '노트북 안내 (그래픽카드 8핀 아님)'
    Assert (-not (@($dx.Findings) | Where-Object { $_.Title -match '권장 파워' })) '권장 파워 없음'
    $dd = Get-Diagnosis -Data (& $mk $false)
    Assert-Eq (@($dd.Causes) | Where-Object { $_.Key -eq 'PSU' }).Name '파워(전원 공급)' '데스크톱은 그대로'
    $src = [IO.File]::ReadAllText((Join-Path $root 'PCCheck.ps1'))
    Assert ($src -match 'IsLaptop = \[bool\]\(\$cs\.PCSystemType -eq 2\)') '수집 단계'
    $old = $script:UiLang; $script:UiLang = 'en'
    try { $h = New-HtmlReport -Data (& $mk $true) -Dx $dx; $ko = @([regex]::Matches($h, '[^<>"]{0,15}[가-힣]+[^<>"]{0,15}') | ForEach-Object { $_.Value }); Assert-Eq $ko.Count 0 "영어: $($ko -join ' | ')" } finally { $script:UiLang = $old }
}
It '노트북 배터리 마모 (BatteryInfoView 방식): 설계 대비 40% 이상이면 경고·꺼짐 원인 가산, 20% 이상 안내, 값 없으면 무시 (영어)' {
    Assert-Eq (Get-BatteryWearPct ([ordered]@{ DesignmWh = 50000; FullmWh = 27500 })) 45 '45%'
    Assert ($null -eq (Get-BatteryWearPct ([ordered]@{ DesignmWh = 0; FullmWh = 1 }))) '설계 용량 0 → 무시'
    Assert-Eq (Get-BatteryWearPct ([ordered]@{ DesignmWh = 50000; FullmWh = 52000 })) 0 '새 배터리(설계보다 큼) → 0'
    $d = New-Scenario @{ Shutdowns = @(1..3 | ForEach-Object { [ordered]@{ T = (T $_); Code = ''; PowerButton = $false } }) }; $d.System.IsLaptop = $true
    $d.Batteries = @([ordered]@{ Name = 'BAT0'; DesignmWh = 50000; FullmWh = 27500; Cycles = 812 })
    $dx = Get-Diagnosis -Data $d
    $f = @($dx.Findings) | Where-Object { $_.Title -match '배터리 마모 심함' }
    Assert ($f -and $f.Title -match '45% 감소 · 충전 812 회') "경고: $($f.Title)"
    $p = @($dx.Causes) | Where-Object { $_.Key -eq 'PSU' }; Assert ((@($p.Reasons) -join ' ') -match '배터리 마모 45%') '꺼짐 원인 근거'
    $d.Batteries = @([ordered]@{ Name = 'BAT0'; DesignmWh = 50000; FullmWh = 40000 })
    Assert (@((Get-Diagnosis -Data $d).Findings) | Where-Object { $_.Title -match '^배터리 마모 \(설계 대비 20% 감소\)' -and $_.Level -eq 'info' }) '20% 안내'
    $src = [IO.File]::ReadAllText((Join-Path $root 'PCCheck.ps1')); Assert ($src -match '\$D\.Batteries = @\(Get-BatteryInfo\)') '수집'
    $d.Batteries = @([ordered]@{ Name = 'BAT0'; DesignmWh = 50000; FullmWh = 27500; Cycles = 812 })
    $old = $script:UiLang; $script:UiLang = 'en'
    try { $h = New-HtmlReport -Data $d -Dx (Get-Diagnosis -Data $d); $ko = @([regex]::Matches($h, '[^<>"]{0,15}[가-힣]+[^<>"]{0,15}') | ForEach-Object { $_.Value }); Assert-Eq $ko.Count 0 "영어: $($ko -join ' | ')" } finally { $script:UiLang = $old }
}
It '부품 요약 (AIDA64 방식): CPU·메인보드·RAM·그래픽카드·저장장치·전원·Windows 를 보고서 위쪽 표로 (노트북은 배터리, 영어)' {
    $d = New-Scenario @{}
    $rows = @(Get-PartsSummary $d)
    $m = @{}; foreach ($r in $rows) { $m[$r[0]] = $r[1] }
    Assert ($m['CPU'] -match 'Ryzen 7 7800X3D') 'CPU'; Assert ($m['메인보드'] -match 'ASUS TUF B650 · BIOS 2613') '메인보드'
    Assert-Eq $m['RAM'] '32 GB (16+16 GB, DDR5-4800)' 'RAM'
    Assert-Eq $m['그래픽카드'] 'NVIDIA GeForce RTX 4070 (12 GB)' 'GPU'
    Assert ($m['저장장치'] -match 'Samsung SSD 980 PRO 1000 GB \(SSD NVMe\)') "디스크 $($m['저장장치'])"
    Assert ($m['전원'] -match '^권장 파워 \d+ W 이상$') "전원 $($m['전원'])"
    $h = New-HtmlReport -Data $d -Dx (Get-Diagnosis -Data $d)
    Assert ($h.IndexOf('부품 요약') -gt 0 -and $h.IndexOf('부품 요약') -lt $h.IndexOf('가장 의심되는 원인')) '원인보다 위'
    $lap = New-Scenario @{}; $lap.System.IsLaptop = $true; $lap.Batteries = @([ordered]@{ DesignmWh = 50000; FullmWh = 40000 })
    Assert-Eq (@(Get-PartsSummary $lap) | Where-Object { $_[0] -eq '전원' })[1] '노트북 (배터리 마모 20%)' '노트북 전원'
    Assert-Eq @(Get-PartsSummary (New-EmptyData)).Count 0 '빈 자료면 표 없음'
    $old = $script:UiLang; $script:UiLang = 'en'
    try { foreach ($x in $d, $lap) { $he = New-HtmlReport -Data $x -Dx (Get-Diagnosis -Data $x); $ko = @([regex]::Matches($he, '[^<>"]{0,15}[가-힣]+[^<>"]{0,15}') | ForEach-Object { $_.Value }); Assert-Eq $ko.Count 0 "영어: $($ko -join ' | ')" } } finally { $script:UiLang = $old }
}
It '권장 파워 용량: 노트북 그래픽카드(Laptop GPU·Max-Q)는 데스크톱 파워를 권하지 않음' {
    foreach ($nm in 'NVIDIA GeForce RTX 4090 Laptop GPU', 'NVIDIA GeForce RTX 2080 with Max-Q Design', 'AMD Radeon RX 6800M Mobile') {
        $d = New-Scenario @{}; $d.Gpus = @([ordered]@{ Name = $nm; Vendor = 'NVIDIA'; VramGB = 16; Driver = '1'; DriverDate = (T 10); Status = 'OK' })
        $d.NvSmi = @([ordered]@{ PowerLimitW = 150 })
        $e = Get-PsuEstimate $d
        Assert-Eq $e.RecommendW 0 "$nm 권장 없음"; Assert ($e.IsLaptop) '노트북 표시'
        Assert (-not (@((Get-Diagnosis -Data $d).Findings) | Where-Object { $_.Title -match '권장 파워' })) "$nm 보고서에 권장 파워 없음"
    }
    $d = New-Scenario @{}; $d.Gpus = @([ordered]@{ Name = 'NVIDIA GeForce RTX 4090'; Vendor = 'NVIDIA'; VramGB = 24; Driver = '1'; DriverDate = (T 10); Status = 'OK' })
    Assert ((Get-PsuEstimate $d).RecommendW -ge 750) '데스크톱은 그대로'
}
It '권장 파워 용량: Intel Core Ultra CPU 전력 반영' {
    foreach ($c in @(@('Intel(R) Core(TM) Ultra 9 285K', 253), @('Intel(R) Core(TM) Ultra 7 265KF', 253), @('Intel(R) Core(TM) Ultra 5 245K', 160), @('Intel(R) Core(TM) Ultra 7 155H', 125), @('Intel(R) Core(TM) Ultra 5 125U', 95), @('AMD Ryzen 7 9800X3D 8-Core Processor', 120))) {
        $d = New-Scenario @{}; $d.System.CPU = $c[0]; Assert-Eq (Get-PsuEstimate $d).CpuW $c[1] $c[0]
    }
}
It '권장 파워 용량: 측정값 우선, 모델 대표값, 파워 의심 시 경고' {
    $d = New-Scenario @{}; $d.System.CPU = 'Intel(R) Core(TM) i9-14900K'; $d.Gpus = @([ordered]@{ Name = 'NVIDIA GeForce RTX 4090'; Vendor = 'NVIDIA' })
    $e = Get-PsuEstimate $d; Assert-Eq $e.GpuW 450 'RTX 4090 대표값'; Assert-Eq $e.CpuW 253 'i9 K'; Assert-Eq $e.RecommendW 1050 '(450+253+75)×1.3=1011 → 1050'
    $d.NvSmi = @([ordered]@{ PowerLimitW = 600 }); Assert-Eq (Get-PsuEstimate $d).GpuW 600 '측정값 우선'
    $d2 = New-Scenario @{}; $d2.Gpus = @([ordered]@{ Name = 'Intel(R) UHD Graphics 770'; Vendor = 'Intel' })
    Assert-Eq (Get-PsuEstimate $d2).GpuW 0 '내장 그래픽은 계산 안 함'
    Assert (-not (@((Get-Diagnosis -Data $d2).Findings) | Where-Object { $_.Title -match '권장 파워' })) '내장 그래픽이면 표시 없음'
    $f = @((Get-Diagnosis -Data (New-Scenario @{})).Findings | Where-Object { $_.Title -match '권장 파워' })[0]
    Assert-Eq $f.Level 'info' '평소엔 참고'
    $f2 = @((Get-Diagnosis -Data (New-Scenario $scenarios['파워 부족: 블루스크린 없이 반복 꺼짐 + 그래픽 오류 직후'].Data)).Findings | Where-Object { $_.Title -match '권장 파워' })[0]
    Assert-Eq $f2.Level 'warn' '파워 의심이면 경고'
    $script:UiLang = 'en'; try { Assert ((Tr "$($f.Title) $($f.Detail)") -notmatch '[가-힣]') "영어: $(Tr $f.Detail)" } finally { $script:UiLang = 'ko' }
}

It '다음 정밀 검사 추천 (원인별 도구, 노하드면 블랙박스)' {
    Assert-Eq (Get-RecommendedTool (Get-Diagnosis -Data (New-Scenario $scenarios['VRAM 불량: Xid 48/63 + TDR 블루스크린'].Data))) 'vram' 'VRAM'
    Assert-Eq (Get-RecommendedTool (Get-Diagnosis -Data (New-Scenario $scenarios['RAM 불량: 메모리 진단 실패 + 다양한 블루스크린'].Data))) 'ram' 'RAM'
    Assert-Eq (Get-RecommendedTool (Get-Diagnosis -Data (New-Scenario $scenarios['파워 부족: 블루스크린 없이 반복 꺼짐 + 그래픽 오류 직후'].Data))) 'auto' '파워'
    Assert-Eq (Get-RecommendedTool (Get-Diagnosis -Data (New-Scenario @{}))) '' '정상 PC 는 추천 없음'
    Assert-Eq (Get-RecommendedTool ([pscustomobject]@{ Causes = @([pscustomobject]@{ Key = 'DRIVER'; Score = 40 }); Counts = @{ Bsod = 0 }; Findings = @() })) '' '블루스크린 없으면 BlueScreenView 추천 안 함'
    Assert-Eq (Get-RecommendedTool ([pscustomobject]@{ Causes = @([pscustomobject]@{ Key = 'DRIVER'; Score = 40 }); Counts = @{ Bsod = 2 }; Findings = @() })) 'bsv' '블루스크린 있으면 추천'
    Assert-Eq (Get-RecommendedTool ([pscustomobject]@{ Causes = @([pscustomobject]@{ Key = 'GPU_DRIVER'; Score = 40 }); Counts = @{ Bsod = 0 }; Findings = @() })) 'vram' 'TDR 만 있으면 VRAM 검사'
    $dl = New-Scenario @{ Disks = @([ordered]@{ Name = 'iSCSI'; Bus = 'iSCSI'; Health = 'Healthy' }) }
    Assert-Eq (Get-RecommendedTool (Get-Diagnosis -Data $dl)) 'auto' '노하드'
    foreach ($k in 'vram', 'ram', 'auto', 'bsv') { Assert (@($script:ExternalTools | Where-Object { $_.Key -eq $k }).Count -eq 1) "도구 존재: $k" }
}

Write-Host "`n[유틸]" -ForegroundColor Cyan
It '그래픽 드라이버 설치 기록 판별 (칩셋·오디오·SATA 제외)' {
    foreach ($y in @(
        'Driver Management concluded the process to install driver nv_dispi.inf_amd64_1f2e3d for Device Instance ID PCI\VEN_10DE&DEV_2786 with the following status: 0x0.',
        'Driver Management concluded the process to install driver u0401234.inf_amd64_aa for Device Instance ID PCI\VEN_1002&DEV_744C with the following status: 0x0.',
        'Driver Management concluded the process to install driver iigd_dch.inf_amd64_bb for Device Instance ID PCI\VEN_8086&DEV_A780',
        'NVIDIA GeForce RTX 4070 driver installed', 'Intel(R) Arc(TM) A770 Graphics')) { Assert (Test-DisplayDriverMessage $y) "그래픽: $y" }
    foreach ($n in @(
        'Driver Management concluded the process to install driver hdaudio.inf for NVIDIA High Definition Audio',
        'Driver Management concluded the process to install driver amd_sata.inf for AMD SATA Controller',
        'Driver Management concluded the process to install driver amdgpio2.inf for AMD GPIO Controller',
        'Driver Management concluded the process to install driver nvhda.inf for Device Instance ID HDAUDIO\FUNC_01&VEN_10DE (NVIDIA Audio)',
        'Driver Management concluded the process to install driver netrtwlane.inf for Realtek Wi-Fi Architecture', '', $null)) { Assert (-not (Test-DisplayDriverMessage $n)) "그래픽 아님: $n" }
}
It 'GitHub 릴리스에서 Windows 파일 고르기' {
    $mk = { param($n) [pscustomobject]@{ name = $n } }
    Assert-Eq (Select-WindowsAsset @((& $mk 'memtest_vulkan-v0.5.0_DesktopLinux_X86_64.tar.xz'), (& $mk 'memtest_vulkan-v0.5.0.zip'))).name 'memtest_vulkan-v0.5.0.zip' 'zip'
    Assert-Eq (Select-WindowsAsset @((& $mk 'memtest_vulkan-v0.6.0-linux-x86_64.zip'), (& $mk 'memtest_vulkan-v0.6.0-windows-x86_64.zip'), (& $mk 'memtest_vulkan-v0.6.0-linux-aarch64.zip'))).name 'memtest_vulkan-v0.6.0-windows-x86_64.zip' 'windows 표시'
    Assert-Eq (Select-WindowsAsset @((& $mk 'memtest_vulkan.exe'), (& $mk 'memtest_vulkan-linux.zip'))).name 'memtest_vulkan.exe' 'exe 우선'
    Assert ($null -eq (Select-WindowsAsset @((& $mk 'a-linux.tar.xz')))) '없으면 null'
}


It 'memtest_vulkan 최신판: 해시(SHA-256)가 없으면 검증 안 된 파일 대신 고정 버전' {
    $script:FakeRel = $null
    function Invoke-RestMethod { return $script:FakeRel }
    try {
        $script:FakeRel = [pscustomobject]@{ assets = @([pscustomobject]@{ name = 'memtest_vulkan-v0.9.0.exe'; browser_download_url = 'https://example.invalid/x.exe'; digest = $null }) }
        $a = Get-MemtestAsset
        Assert-Eq $a.Source 'pinned' '해시 없으면 고정 버전'; Assert ($a.Sha256 -match '^[0-9a-f]{64}$') '고정 버전 해시'
        $script:FakeRel = [pscustomobject]@{ assets = @([pscustomobject]@{ name = 'memtest_vulkan-v0.9.0.exe'; browser_download_url = 'https://example.invalid/x.exe'; digest = ('sha256:' + ('a' * 64)) }) }
        $a = Get-MemtestAsset
        Assert-Eq $a.Source 'api' '해시 있으면 최신판'; Assert-Eq $a.Sha256 ('a' * 64) '해시 전달'
    } finally { Remove-Item Function:\Invoke-RestMethod -ErrorAction SilentlyContinue }
}
It 'Windows 안 RAM 검사 패턴 (MemTest86 방식): 8종 — 기본 4가지(주소·교차·walking 1·난수)와 그 반전' {
    Initialize-RamTest
    Assert-Eq ([PCCheckRamTest]::PatternCount) 8 '패턴 수'
    Assert-Eq ([PCCheckRamTest]::PatternValue(4, 3)) 8 'walking 1 (3번째 비트)'
    Assert-Eq ([PCCheckRamTest]::PatternValue(4, 64)) 1 'walking 1 은 64칸마다 반복'
    Assert-Eq ([PCCheckRamTest]::PatternValue(5, 0)) -2 'walking 0'
    Assert-Eq ([PCCheckRamTest]::PatternValue(2, 0)) 0x5555555555555555 '교차'
    Assert-Eq ([PCCheckRamTest]::PatternValue(3, 0)) ([PCCheckRamTest]::PatternValue(2, 1)) '반전 교차'
    Assert-Eq ([PCCheckRamTest]::PatternValue(1, 5)) (-6) '반전 주소'
}
It 'RAM 검사 크기: 여유 메모리의 70% 이되 1.5GB 는 남기고 최소 256MB, 읽기 실패면 512MB' {
    $script:FakeFreeKB = 0
    function Get-CimInstance { param($ClassName, $Namespace, $Filter, $ErrorAction) if ($null -eq $script:FakeFreeKB) { throw 'wmi' }; return [pscustomobject]@{ FreePhysicalMemory = $script:FakeFreeKB } }
    try {
        $script:FakeFreeKB = 16GB / 1KB; Assert-Eq (Get-RamTestSizeMB) ([int](16384 * 0.7)) '16GB 여유 → 70%'
        $script:FakeFreeKB = 4GB / 1KB; Assert-Eq (Get-RamTestSizeMB) (4096 - 1536) '4GB 여유 → 1.5GB 남김'
        $script:FakeFreeKB = 1GB / 1KB; Assert-Eq (Get-RamTestSizeMB) 256 '여유가 적으면 최소 256MB'
        $script:FakeFreeKB = $null; Assert-Eq (Get-RamTestSizeMB) 512 '읽기 실패 512MB'
    } finally { Remove-Item Function:\Get-CimInstance -ErrorAction SilentlyContinue }
}
It '정밀 검사 버튼: 도구 실행이 실패하면 실패로 알리고 공식 다운로드 페이지를 대신 엶 (온도 모니터 → HWiNFO)' {
    $script:Opened = @()
    function Start-Process { param($FilePath) $script:Opened += $FilePath }
    function Show-MonitorDialog { throw '화면을 열 수 없음' }
    try {
        $r = Invoke-Tool 'monitor'
        Assert (-not $r.Ok) '실패'; Assert ($r.Error -match '화면을 열 수 없음') '오류 내용'
        Assert-Eq ($script:Opened -join ',') 'https://www.hwinfo.com/download/' '공식 페이지'
        Assert ($r.Error -match '공식 다운로드 페이지') '안내'
    } finally { Remove-Item Function:\Start-Process, Function:\Show-MonitorDialog -ErrorAction SilentlyContinue }
}
It '블루스크린 매개변수 해석 (WhoCrashed 방식): 이벤트·미니덤프에서 4개 읽고 흔한 코드는 쉬운 말로, 보고서 표에 (영어)' {
    $p = Get-BugParamsFromText 'The computer has rebooted from a bugcheck.  The bugcheck was: 0x00000124 (0x0000000000000000, 0xffffa58c3a1b8028, 0x00000000be000000, 0x0000000000800400). A dump was saved'
    Assert-Eq ($p -join ',') '0x0000000000000000,0xffffa58c3a1b8028,0x00000000be000000,0x0000000000800400' '이벤트 매개변수'
    Assert ((Get-BugParamHint '0x124' $p) -match '^CPU 내부 하드웨어 오류') '0x124 P1=0 → CPU'
    Assert ((Get-BugParamHint '0x124' @('0x4', '0', '0', '0')) -match '^PCIe 장치 오류') '0x124 P1=4 → PCIe'
    Assert-Eq (Get-BugParamHint '0x101' @('0x30', '0', '0xfffff', '0x5')) 'CPU 코어 5 번이 응답하지 않음 — CPU·전압·오버클럭' '0x101 코어 번호'
    Assert ((Get-BugParamHint '0x9F' @('0x3', '0', '0', '0')) -match '절전·깨우기') '0x9F P1=3'
    Assert ((Get-BugParamHint '0x1A' @('0x41790', '0', '0', '0')) -match '페이지 표 손상') '0x1A 41790'
    Assert ((Get-BugParamHint '0x3B' @('0xc0000005', '0', '0', '0')) -match 'Access violation') '0x3B 접근 위반'
    Assert-Eq (Get-BugParamHint '0x116' @('0xffff', '0', '0', '0')) '' '해석 없는 코드는 빈 값'
    Assert-Eq (Get-BugParamHint '0x124' @()) '' '매개변수 없으면 빈 값'
    $f = Join-Path $OutDir 'bp64.dmp'; [void][IO.Directory]::CreateDirectory($OutDir)
    $buf = New-Object byte[] 0x60; [Text.Encoding]::ASCII.GetBytes('PAGEDU64').CopyTo($buf, 0); [BitConverter]::GetBytes([uint32]0x124).CopyTo($buf, 0x38); [BitConverter]::GetBytes([uint64]4).CopyTo($buf, 0x40); [BitConverter]::GetBytes([uint64]0xABC).CopyTo($buf, 0x48)
    [IO.File]::WriteAllBytes($f, $buf)
    Assert-Eq ((Read-MinidumpBugParams $f) -join ',') '0x4,0xabc,0x0,0x0' '미니덤프 64비트 매개변수'
    $d = New-Scenario @{ BugChecks = @([ordered]@{ T = (T 1); Code = '0x124'; Params = @('0x4', '0x0', '0x0', '0x0') }) }
    $h = New-HtmlReport -Data $d -Dx (Get-Diagnosis -Data $d)
    Assert ($h -match '매개변수 해석' -and $h -match 'PCIe 장치 오류') '보고서 표'
    $old = $script:UiLang; $script:UiLang = 'en'
    try {
        foreach ($x in @(@('0x124', @('0x0')), @('0x124', @('0x3')), @('0x124', @('0x4')), @('0x101', @('0', '0', '0', '0x2')), @('0x9F', @('0x3')), @('0x9F', @('0x4')), @('0x133', @('0x0')), @('0x133', @('0x1')), @('0x1A', @('0x41790')), @('0x1A', @('0x61941')), @('0x1E', @('0xc0000005')), @('0x1E', @('0x80000003')))) {
            $t = Tr (Get-BugParamHint $x[0] $x[1]); Assert ($t -and $t -notmatch '[가-힣]') "영어 $($x[0]): $t"
        }
    } finally { $script:UiLang = $old }
}
It '덤프 파일 표: 미니덤프에서 읽은 매개변수 해석과 원인 드라이버 확인 안내 (영어)' {
    $d = New-Scenario @{ Dumps = @([ordered]@{ T = (T 1); Name = '112626-1.dmp'; SizeKB = 900; Code = '0x124'; Params = @('0x0', '0x0', '0x0', '0x0') }) }
    $h = New-HtmlReport -Data $d -Dx (Get-Diagnosis -Data $d)
    Assert ($h -match '112626-1\.dmp' -and $h -match 'CPU 내부 하드웨어 오류') '덤프 표 해석'
    Assert ($h -match 'BlueScreenView\)에서 빨간 줄로') '드라이버 확인 안내'
    Assert ((New-HtmlReport -Data (New-Scenario @{}) -Dx (Get-Diagnosis -Data (New-Scenario @{}))) -notmatch '빨간 줄로') '덤프 없으면 안내 없음'
    $old = $script:UiLang; $script:UiLang = 'en'
    try { $he = New-HtmlReport -Data $d -Dx (Get-Diagnosis -Data $d); $ko = @([regex]::Matches($he, '[^<>"]{0,15}[가-힣]+[^<>"]{0,15}') | ForEach-Object { $_.Value }); Assert-Eq $ko.Count 0 "영어: $($ko -join ' | ')" } finally { $script:UiLang = $old }
}
It 'Format-BugCode 정규화' {
    Assert-Eq (Format-BugCode '0x00000116') '0x116' 'hex 문자열'
    Assert-Eq (Format-BugCode 278) '0x116' '정수'
    Assert-Eq (Format-BugCode '278') '0x116' '10진 문자열'
    Assert-Eq (Format-BugCode 0) '' '0'
    Assert-Eq (Format-BugCode $null) '' 'null'
    Assert-Eq (Format-BugCode '0x1a') '0x1A' '대소문자'
}
It '미니덤프 헤더에서 코드 읽기 (64/32비트)' {
    $p = Join-Path ([IO.Path]::GetTempPath()) ('t' + [guid]::NewGuid().ToString('N') + '.dmp')
    $b = New-Object byte[] 0x80; [Text.Encoding]::ASCII.GetBytes('PAGEDU64').CopyTo($b, 0); [BitConverter]::GetBytes([uint32]0x124).CopyTo($b, 0x38)
    [IO.File]::WriteAllBytes($p, $b); Assert-Eq (Read-MinidumpBugCode $p) '0x124' '64bit'
    $b = New-Object byte[] 0x80; [Text.Encoding]::ASCII.GetBytes('PAGEDUMP').CopyTo($b, 0); [BitConverter]::GetBytes([uint32]0x50).CopyTo($b, 0x20)
    [IO.File]::WriteAllBytes($p, $b); Assert-Eq (Read-MinidumpBugCode $p) '0x50' '32bit'
    [IO.File]::WriteAllBytes($p, [byte[]](1, 2, 3)); Assert-Eq (Read-MinidumpBugCode $p) '' '손상 파일'
    Remove-Item $p
}
It 'Get-FirstLine 자르기/빈 줄 건너뛰기' {
    Assert-Eq (Get-FirstLine "`r`n  hello`r`nworld") 'hello' '첫 줄'
    Assert ((Get-FirstLine ('x' * 500)).Length -le 221) '길이 제한'
}
It '모든 블루스크린 가중치 키가 원인 목록에 있음' {
    foreach ($k in $script:BugDb.Keys) { foreach ($w in $script:BugDb[$k].W.Keys) { Assert ($script:Causes.Contains($w)) "$k → $w" } }
    foreach ($k in $script:XidDb.Keys) { foreach ($w in $script:XidDb[$k].W.Keys) { Assert ($script:Causes.Contains($w)) "Xid $k → $w" } }
    foreach ($k in $script:Causes.Keys) { Assert ($script:Playbook.ContainsKey($k)) "해결 순서 누락: $k" }
}

Write-Host "`n[보고서]" -ForegroundColor Cyan
It 'HTML/JSON 저장, 특수문자 이스케이프, 타임라인' {
    $data = New-Scenario $scenarios['VRAM 불량: Xid 48/63 + TDR 블루스크린'].Data
    $data.System.CPU = '<script>alert(1)</script> & CPU'
    $dx = Get-Diagnosis -Data $data
    $r = Save-Results -Data $data -Dx $dx -Dir $OutDir
    Assert (Test-Path $r.Html) 'html 존재'; Assert (Test-Path $r.Json) 'json 존재'; Assert (Test-Path $r.Txt) 'txt 요약 존재'
    $tx = [IO.File]::ReadAllText($r.Txt); Assert ($tx -match '상태 점수') 'txt 내용'; Assert ($tx -match '지금 할 일') '다음 행동'
    $h = [IO.File]::ReadAllText($r.Html)
    Assert ($h -notmatch '<script>alert') '스크립트 주입 차단'
    Assert ($h -match '&lt;script&gt;') '이스케이프됨'
    Assert ($h -match '<svg viewBox') '타임라인 SVG'
    Assert ($h -match '그래픽카드 하드웨어/VRAM') '원인 표시'
    Assert ($h -match 'copySummary') '요약 복사 버튼'
    Assert ($h -match '지금 할 일') '다음 행동 안내'

    $bytes = [IO.File]::ReadAllBytes($r.Html); Assert ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB) 'UTF-8 BOM'
    $j = Get-Content -Raw -Encoding UTF8 $r.Json | ConvertFrom-Json
    Assert-Eq (Top (Get-Diagnosis -Data $j)) 'GPU_HW' '저장된 JSON 재분석'
}
It '증상·고객 메모: 보고서 상단·요약에 표시, HTML 이스케이프' {
    $d = New-Scenario @{}; $d.Meta.Note = '홍길동 / 게임 중 꺼짐 <b>x</b>'
    $dx = Get-Diagnosis -Data $d
    $h = New-HtmlReport -Data $d -Dx $dx
    Assert ($h -match "class='note'") '메모 표시'; Assert ($h -match '&lt;b&gt;x&lt;/b&gt;') '이스케이프'; Assert ($h -notmatch '<b>x</b>') '태그 주입 없음'
    Assert ((Get-SummaryText $d $dx) -match '메모: 홍길동') '요약 포함'
    Assert ((New-HtmlReport -Data (New-Scenario @{}) -Dx $dx) -notmatch "class='note'") '메모 없으면 표시 안 함'
    $script:UiLang = 'en'
    try { $he = New-HtmlReport -Data $d -Dx $dx; Assert ($he -match 'Note: 홍길동 / 게임 중 꺼짐') "영어에서도 메모 원문 유지"; Assert ((Get-SummaryText $d $dx) -match 'Note: 홍길동 / 게임 중 꺼짐') '요약도 원문' }
    finally { $script:UiLang = 'ko' }
}
It '영어 모드: 저장 파일 이름에 한글 없음 (PCCheck_...)' {
    $dir = Join-Path ([IO.Path]::GetTempPath()) ("pcc_en_" + [guid]::NewGuid().ToString('N'))
    $old = $script:UiLang; $script:UiLang = 'en'
    try {
        $d = New-Scenario @{}; $r = Save-Results -Data $d -Dx (Get-Diagnosis -Data $d) -Dir $dir
        foreach ($f in $r.Html, $r.Json, $r.Txt) { Assert ((Split-Path $f -Leaf) -match '^PCCheck_([^_]+_)?\d{8}_\d{6}\.') "영문 이름 $f"; Assert (Test-Path $f) '파일 존재' }
    } finally { $script:UiLang = $old }
    Assert ((Get-OutputPrefix) -eq 'PC진단') '한국어는 기존 이름 유지'
}
It '보고서 탭 제목: PC 이름·날짜 포함 (여러 보고서를 열어도 구분, 영어·HideName 반영)' {
    $d = New-Scenario @{}; $d.Meta.Computer = 'SHOP-PC7'; $d.Meta.Created = '2026-11-14T10:00:00'
    $h = New-HtmlReport -Data $d -Dx (Get-Diagnosis -Data $d)
    Assert ($h -match '<title>PC 진단 보고서 — SHOP-PC7 2026-11-14</title>') '한국어 제목'
    $lg = $script:UiLang; $script:UiLang = 'en'
    try { Assert ((New-HtmlReport -Data $d -Dx (Get-Diagnosis -Data $d)) -match '<title>[^<가-힣]+ — SHOP-PC7 2026-11-14</title>') '영어 제목' } finally { $script:UiLang = $lg }
    $x = Hide-ComputerName $d; Assert ((New-HtmlReport -Data $x -Dx (Get-Diagnosis -Data $x)) -notmatch 'SHOP-PC7') 'HideName 이면 제목에도 없음'
}
It '저장 파일 이름: PC 이름 포함 (못 쓰는 문자 제거, HideName 이면 코드)' {
    $dir = Join-Path $OutDir ('fn_' + [guid]::NewGuid().ToString('N'))
    $d = New-Scenario @{}; $d.Meta.Computer = 'SHOP:PC 7'; $d.Meta.Created = '2026-11-14T10:00:00'
    $r = Save-Results -Data $d -Dx (Get-Diagnosis -Data $d) -Dir $dir
    Assert-Eq (Split-Path $r.Html -Leaf) 'PC진단_SHOPPC7_20261114_100000.html' '이름'
    $x = Hide-ComputerName $d; $r2 = Save-Results -Data $x -Dx (Get-Diagnosis -Data $x) -Dir $dir
    Assert ((Split-Path $r2.Html -Leaf) -match '^PC진단_PC-[0-9a-f]{6}_20261114_100000\.html$') "가린 이름 $(Split-Path $r2.Html -Leaf)"
}
It '콘솔 메뉴 요약 복사: 저장된 요약을 클립보드로, 파일 없으면 실패 처리' {
    $dir = Join-Path $OutDir ('cp_' + [guid]::NewGuid().ToString('N'))
    $d = New-Scenario @{}; $r = Save-Results -Data $d -Dx (Get-Diagnosis -Data $d) -Dir $dir
    $script:copied = $null
    function global:Set-Clipboard { param($Value, $ErrorAction) $script:copied = $Value }
    try {
        Assert (Copy-SummaryText $r) '복사 성공'
        Assert ($script:copied -eq [IO.File]::ReadAllText($r.Txt)) '요약 내용 그대로'
        Assert (-not (Copy-SummaryText ([pscustomobject]@{ Txt = (Join-Path $dir 'none.txt') }))) '파일 없으면 false'
    } finally { Remove-Item function:global:Set-Clipboard -ErrorAction SilentlyContinue }
}
It '인쇄용 점검 확인란: 화면에서는 숨기고 인쇄 시에만 표시' {
    $h = New-HtmlReport -Data (New-Scenario @{}) -Dx (Get-Diagnosis -Data (New-Scenario @{}))
    Assert ($h -match 'class="sign"') '확인란'; Assert ($h -match '\.sign\{display:none') '화면 숨김'; Assert ($h -match '@media print\{\.sign\{display:flex\}') '인쇄 표시'
    Assert ($h -match '점검자 서명') '서명 칸'
}
It '요약 텍스트에 핵심 정보 포함' {
    $data = New-Scenario $scenarios['파워 부족: 블루스크린 없이 반복 꺼짐 + 그래픽 오류 직후'].Data
    $t = Get-SummaryText $data (Get-Diagnosis -Data $data)
    Assert ($t -match '상태 점수') '점수'; Assert ($t -match '파워') '원인'; Assert ($t -match 'RTX 4070') 'GPU'
}
It '기간 365일 · 대량 이벤트에서도 빠르게 동작' {
    $many = @(1..2000 | ForEach-Object { [ordered]@{ T = (T ($_ % 360)); Source = 'Display'; Id = 4101; Xid = $null; Msg = 'TDR' } })
    $data = New-Scenario @{ GpuEvents = $many }; $data.Meta.Days = 365
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $dx = Get-Diagnosis -Data $data; [void](New-HtmlReport -Data $data -Dx $dx)
    Assert ($sw.Elapsed.TotalSeconds -lt 30) "소요 $($sw.Elapsed.TotalSeconds)s"
}

It '지난 검사 대비: 이후 새 문제 집계와 보고서 표시, 이력 저장' {
    $old = $script:WorkDir
    $script:WorkDir = Join-Path $OutDir 'wd'
    try {
        $d1 = New-Scenario @{ Shutdowns = @([ordered]@{ T = (T 10); Code = ''; PowerButton = $false }) }
        $d1.Meta.Created = Format-T $now.AddDays(-5)
        $dx1 = Get-Diagnosis -Data $d1
        [void](Save-Results -Data $d1 -Dx $dx1 -Dir $OutDir -Track)
        Assert-Eq @(Read-History).Count 1 '이력 1건'
        # 5일 전 검사 이후 2건 새로 발생
        $d2 = New-Scenario @{ Shutdowns = @([ordered]@{ T = (T 10); Code = ''; PowerButton = $false }, [ordered]@{ T = (T 2); Code = ''; PowerButton = $false }); GpuEvents = @([ordered]@{ T = (T 1); Source = 'Display'; Id = 4101; Xid = $null; Msg = 'x' }) }
        $dx2 = Get-Diagnosis -Data $d2
        $r = Save-Results -Data $d2 -Dx $dx2 -Dir $OutDir -Track
        Assert-Eq $dx2.Previous.NewTotal 2 '새 문제 2건'
        Assert-Eq $dx2.Previous.New.PowerLoss 1 '꺼짐 1'
        Assert ([IO.File]::ReadAllText($r.Html) -match '이후 새 문제 2 건') '보고서 표시'
        Assert-Eq @($dx2.Trend).Count 1 '점수 변화 1회'
        Assert ([IO.File]::ReadAllText($r.Html) -match "점수 변화: \d\d-\d\d $($dx1.Health) → 지금 $($dx2.Health)") '점수 변화 표시'
        $lg = $script:UiLang; $script:UiLang = 'en'
        try { $he = New-HtmlReport -Data $d2 -Dx $dx2; Assert ($he -match "Score history: \d\d-\d\d $($dx1.Health) → now $($dx2.Health)") '영어' } finally { $script:UiLang = $lg }
        # 새 문제 없음
        $d3 = New-Scenario @{}; $d3.Meta.Created = Format-T $now.AddMinutes(5)
        $dx3 = Get-Diagnosis -Data $d3
        $r3 = Save-Results -Data $d3 -Dx $dx3 -Dir $OutDir -Track
        Assert ([IO.File]::ReadAllText($r3.Html) -match '새로 생긴 문제 없음') '없음 표시'
        Assert-Eq @(Read-History).Count 3 '이력 3건'
    } finally { $script:WorkDir = $old }
}

It '백그라운드 실행 공간에 필요한 설정값이 모두 전달됨 (GPU 센서 코드·단계 계획 등)' {
    # 스크립트 수준 설정 중 함수 안에서 $script: 로 쓰는 것은 모두 SharedVars 에 있어야 함 (분석·보고서 전용 제외)
    $src = [IO.File]::ReadAllText((Join-Path $root 'PCCheck.ps1'))
    $rs = New-PCRunspace
    try {
        $ps = [powershell]::Create(); $ps.Runspace = $rs
        [void]$ps.AddScript('[pscustomobject]@{ Gpu = [bool]$script:GpuPerfSource; Stages = @($script:StagePlan).Count; Ram = [bool]$script:RamTestSource; Pin = [bool]$script:MemtestPinned; Cols = [bool]$script:BlackboxColsV1 }')
        $r = @($ps.Invoke())[0]; $ps.Dispose()
        Assert $r.Gpu 'GPU 센서 코드'; Assert-Eq $r.Stages 6 '단계 계획'; Assert $r.Ram 'RAM 검사 코드'; Assert $r.Pin '고정 버전'; Assert $r.Cols 'v1 열'
    } finally { $rs.Dispose() }
    Assert ($src -notmatch "foreach \(\`$v in 'AppName'") '설정 목록이 한 곳(SharedVars)에만 있음'
}
It '백그라운드 수집: 진행 상황 전달 후 데이터 반환' {
    $job = $null; $done = $false
    try {
        $job = Start-CollectAsync -Days 3
        $sw = [Diagnostics.Stopwatch]::StartNew(); $seen = 0
        while (-not $job.Sync.Done -and $sw.Elapsed.TotalSeconds -lt 120) { if ($job.Sync.I -gt $seen) { $seen = $job.Sync.I }; Start-Sleep -Milliseconds 100 }
        Assert $job.Sync.Done '120초 안에 완료'
        $data = Complete-CollectAsync $job; $done = $true
        Assert ($null -eq $job.Sync.Error) "오류: $($job.Sync.Error)"
        Assert ($null -ne $data) '데이터 반환'
        Assert-Eq $job.Sync.N 13 '단계 수 전달'
        Assert-Eq $data.Meta.Days 3 '기간 전달'
        [void](Get-Diagnosis -Data $data)
    } finally {   # 시간 초과·Assert 실패 때도 백그라운드 수집을 멈추고 정리 (프로세스 종료 때 남지 않게)
        if ($job -and -not $done) { try { $job.PS.Stop() } catch {}; try { $job.PS.Dispose(); $job.Runspace.Dispose() } catch {} }
    }
}

Write-Host "`n[블랙박스]" -ForegroundColor Cyan
function New-BbFile([string]$name, [object[]]$rows, [switch]$Stop, [string]$Tail) {
    $p = Join-Path $OutDir $name
    New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
    $l = @('# PCCheck blackbox,v1,TEST,2026-11-14T10:00:00,2.1.0', $script:BlackboxColsV1)
    $t = Get-Date '2026-11-14T10:00:00'
    foreach ($r in $rows) { $t = $t.AddSeconds(2); $l += ('{0},{1},40,{2},{3},{4},2500,3000,{5},{6},{7}' -f (Format-T $t), $r[0], $r[1], $r[2], $r[3], $r[4], $r[5], $r[6]) }
    if ($Stop) { $l += ('{0},,,,,,,,,,STOP' -f (Format-T $t.AddSeconds(2))) }
    if ($Tail) { $l += $Tail }
    [IO.File]::WriteAllLines($p, [string[]]$l); return $p
}
It '갑자기 끊김 + 고부하 + 정상 온도 → 파워' {
    $p = New-BbFile 'a.csv' (@(1..20 | ForEach-Object { ,@(100, 72, 99, 280, 1, 1, '') }))
    $a = Read-BlackboxAnalysis $p
    Assert $a.Abrupt '끊김'; Assert-Eq $a.Cause 'PSU' '원인'; Assert-Eq $a.Level 'bad' '수준'
}
It '갑자기 끊김 + 고온 → 과열' {
    $p = New-BbFile 'b.csv' (@(1..10 | ForEach-Object { ,@(30, (80 + $_), 95, 250, 0, 1, '') }))
    Assert-Eq (Read-BlackboxAnalysis $p).Cause 'THERMAL' '원인'
}
It '정상 종료 + 오류 기록 → 경고, 정상 종료 무오류 → 이상 없음' {
    $p = New-BbFile 'c.csv' (@(@(90, 70, 99, 250, 1, 1, ''), @(90, 70, 99, 250, 1, 1, 'Xid 79 ; WHEA 18'))) -Stop
    $a = Read-BlackboxAnalysis $p; Assert-Eq $a.Level 'warn' '경고'; Assert-Eq $a.Cause 'GPU_HW' 'GPU'; Assert-Eq $a.Events['Xid 79'] 1 '이벤트'
    $p2 = New-BbFile 'd.csv' (@(1..30 | ForEach-Object { ,@(100, 70, 99, 250, 1, 1, '') })) -Stop
    Assert-Eq (Read-BlackboxAnalysis $p2).Level 'ok' '정상'
}
It '전원 차단으로 잘린 마지막 줄은 무시' {
    $p = New-BbFile 'e.csv' (@(1..5 | ForEach-Object { ,@(100, 70, 99, 250, 1, 1, '') })) -Tail '2026-11-14T10:01:00,10'
    $a = Read-BlackboxAnalysis $p; Assert-Eq $a.Rows 5 '행 수'; Assert $a.Abrupt '끊김'
}
It '블랙박스 결과가 진단·보고서에 반영' {
    $a = Read-BlackboxAnalysis (New-BbFile 'f.csv' (@(1..20 | ForEach-Object { ,@(100, 72, 99, 280, 1, 1, '') })))
    $d = New-Scenario @{ Blackbox = @($a) }
    $dx = Get-Diagnosis -Data $d
    Assert-Eq (Top $dx) 'PSU' '파워 1순위'
    Assert ((New-HtmlReport -Data $d -Dx $dx) -match '블랙박스 기록') '보고서 표시'
    Assert-Eq (Top (Get-Diagnosis -Data (RoundTrip $d))) 'PSU' 'JSON 왕복'
}
function New-Bb2File([string]$name, [object[]]$rows, [switch]$Stop) {
    # v2 형식: 단계·CPU 성능·감속 원인·RAM 오류 포함. 행: @(Stage, CpuPct, CpuPerf, GpuT, GpuUtil, GpuW, Throttle, RamErr, Event[, GpuTestErr[, RamRegionMB, RamThreads]])
    $p = Join-Path $OutDir $name
    $l = @('# PCCheck blackbox,v2,TEST,2026-11-14T10:00:00,2.1.0', $script:BlackboxCols)
    $t = Get-Date '2026-11-14T10:00:00'
    foreach ($r in $rows) {
        $t = $t.AddSeconds(1); $ge = $(if ($r.Count -gt 9) { $r[9] } else { '' }); $rg = $(if ($r.Count -gt 10) { $r[10] } else { '' }); $rth = $(if ($r.Count -gt 11) { $r[11] } else { '' })
        $l += ('{0},{1},{2},{3},40,45,{4},{5},{6},2500,3000,{7},1,1,0,{8},{10},{11},{12},{9}' -f (Format-T $t), $r[0], $r[1], $r[2], $r[3], $r[4], $r[5], $r[6], $r[7], $r[8], $ge, $rg, $rth)
    }
    if ($Stop) { $l += ((@((Format-T $t.AddSeconds(1))) + @('') * ($script:BlackboxCols.Split(',').Count - 2) + @('STOP')) -join ',') }
    [IO.File]::WriteAllLines($p, [string[]]$l); return $p
}
function Rep($n, $row) { return @(1..$n | ForEach-Object { , $row }) }
It '블랙박스: 긴 기록(2만 줄)도 빠르게 분석, 한 줄 기록도 정상' {
    $p = Join-Path $OutDir 'bb_long.csv'
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('# PCCheck blackbox,v2,TEST,2026-11-14T10:00:00,2.2.0'); [void]$sb.AppendLine($script:BlackboxCols)
    $t = Get-Date '2026-11-14T10:00:00'
    for ($i = 0; $i -lt 20000; $i++) { [void]$sb.AppendLine(('{0},manual,50,99,40,45,70,90,250,2500,3000,,1,1,0,0,0,,,' -f (Format-T $t.AddSeconds($i)))) }
    [IO.File]::WriteAllText($p, $sb.ToString())
    $sw = [Diagnostics.Stopwatch]::StartNew(); $a = Read-BlackboxAnalysis $p; $sw.Stop()
    Assert-Eq $a.Rows 20000 '줄 수'; Assert-Eq $a.LastStage 'manual' '마지막 단계'
    Assert ($sw.Elapsed.TotalSeconds -lt 30) "분석 시간 $([int]$sw.Elapsed.TotalSeconds)초"
    $one = New-Bb2File 'bb_one.csv' @(, @('cpu', 90, 99, 60, 10, 100, '', 0, ''))
    $b = Read-BlackboxAnalysis $one; Assert-Eq $b.Rows 1 '한 줄'; Assert-Eq $b.LastStage 'cpu' '한 줄 단계'
}
It '상담용 요약: 블랙박스 판정·지난 검사 대비 포함 (영어 번역)' {
    $bbp = New-Bb2File 'bb_sum.csv' (Rep 10 @('full', 95, 99, 80, 99, 300, '', 0, ''))
    $d = New-Scenario @{ Blackbox = @(Read-BlackboxAnalysis $bbp) }; $dx = Get-Diagnosis -Data $d
    $dx.Previous = [ordered]@{ Created = '2026-11-10T09:00:00'; Health = 60; New = @{}; NewTotal = 2 }
    $t = Get-SummaryText $d $dx
    Assert ($t -match '블랙박스\(최근\): ') "블랙박스 줄: $t"; Assert ($t -match '지난 검사\(2026-11-10 09:00:00\) 이후 새 문제 2 건') '대비 줄'
    $dx.Previous.NewTotal = 0; Assert ((Get-SummaryText $d $dx) -match '이후 새 문제 없음') '없음'
    $old = $script:UiLang; $script:UiLang = 'en'
    try { $e = Get-SummaryText $d $dx; Assert ($e -notmatch '[가-힣]') "영어 한글 남음: $(([regex]::Matches($e, '.{0,15}[가-힣]+.{0,15}') | Select-Object -First 3 | ForEach-Object Value) -join ' | ')"; Assert ($e -match 'No new problems since the last scan') '영문' } finally { $script:UiLang = $old }
}
It '블랙박스: 메모리 검사 오류 뒤 꺼지면 원인과 제목이 일치 (RAM·VRAM)' {
    $a = Read-BlackboxAnalysis (New-Bb2File 'bb_ramerr.csv' (Rep 10 @('full', 95, 99, 70, 99, 300, '', 3, '')))
    Assert-Eq $a.Cause 'RAM' 'RAM 원인'; Assert ($a.Title -match 'RAM 검사 오류 3 건 뒤 꺼짐') "제목 $($a.Title)"
    $g = Read-BlackboxAnalysis (New-Bb2File 'bb_vramerr.csv' (Rep 10 @('gpu', 10, 99, 70, 99, 250, '', 0, '', 5)))
    Assert-Eq $g.Cause 'GPU_HW' 'VRAM 원인'; Assert ($g.Title -match 'VRAM 검사 오류 5 건 뒤 꺼짐') "제목 $($g.Title)"
    $lg = $script:UiLang; $script:UiLang = 'en'
    try { foreach ($t in $a.Title, $g.Title) { Assert ((Tr $t) -notmatch '[가-힣]') "영어: $(Tr $t)" } } finally { $script:UiLang = $lg }
}
It '지난 검사 대비: 노하드는 이후 끝난 블랙박스 이상 기록도 새 문제로 셈' {
    $bad = Read-BlackboxAnalysis (New-Bb2File 'bb_new.csv' (Rep 10 @('full', 95, 99, 70, 99, 300, '', 0, '')))   # 2026-11-14 기록, 갑자기 끊김
    Assert-Eq $bad.Level 'bad' '이상 기록'
    $d = New-Scenario @{ Blackbox = @($bad) }
    $n = Get-NewSince $d (Get-Date '2026-11-13T00:00:00'); Assert-Eq $n.Blackbox 1 '이후 이상 1건'
    $n2 = Get-NewSince $d (Get-Date '2026-11-15T00:00:00'); Assert-Eq $n2.Blackbox 0 '이전 기록은 제외'
    $dx = Get-Diagnosis -Data $d; $dx.Previous = [ordered]@{ Created = '2026-11-13T00:00:00'; Health = 80; New = $n; NewTotal = 1 }
    $h = New-HtmlReport -Data $d -Dx $dx; Assert ($h -match '블랙박스 이상 1') '보고서 항목'
    $lg = $script:UiLang; $script:UiLang = 'en'
    try { Assert ((New-HtmlReport -Data $d -Dx $dx) -match 'Blackbox failure 1') '영어' } finally { $script:UiLang = $lg }
}
It '검사 이력: USB 블랙박스 폴더에도 저장해 노하드 재부팅 후에도 지난 검사 대비 유지' {
    $oldWd = $script:WorkDir; $oldEx = $script:ExtraHistoryDirs
    $usb = Join-Path $OutDir ('usb_' + [guid]::NewGuid().ToString('N')); New-Item -ItemType Directory -Path $usb | Out-Null
    try {
        $script:WorkDir = Join-Path $OutDir ('wd1_' + [guid]::NewGuid().ToString('N')); $script:ExtraHistoryDirs = @($usb)
        $d1 = New-Scenario @{}; $d1.Meta.Created = Format-T $now.AddDays(-3)   # 테스트 기준 시각 (실제 시계를 쓰면 d2 보다 '미래'가 됨)
        [void](Save-Results -Data $d1 -Dx (Get-Diagnosis -Data $d1) -Dir $OutDir -Track)
        Assert (Test-Path (Join-Path $usb 'history.json')) 'USB 사본 저장'
        # 재부팅으로 기본 위치가 비워진 상황
        $script:WorkDir = Join-Path $OutDir ('wd2_' + [guid]::NewGuid().ToString('N'))
        Assert-Eq @(Read-History).Count 1 'USB 에서 이력 읽음'
        $d2 = New-Scenario @{}; $dx2 = Get-Diagnosis -Data $d2
        [void](Save-Results -Data $d2 -Dx $dx2 -Dir $OutDir -Track)
        Assert ($null -ne $dx2.Previous) '지난 검사 대비 동작'
        Assert-Eq @(Read-History).Count 2 '중복 없이 2건'
    } finally { $script:WorkDir = $oldWd; $script:ExtraHistoryDirs = $oldEx }
}
It '노하드: 저장 위치를 정하지 않았고 USB 가 있으면 보고서를 USB 에 저장 (바탕화면은 재부팅 시 지워짐)' {
    $dl = New-Scenario @{ Disks = @([ordered]@{ Name = 'iSCSI Disk'; Bus = 'iSCSI'; Health = 'Healthy' }) }
    $nm = New-Scenario @{}
    Assert (Test-Diskless $dl) '노하드 판정'; Assert (-not (Test-Diskless $nm)) '일반 PC'
    Assert-Eq (Get-ReportDir $dl 'C:\Desk\PC진단' $true 'E:\') 'E:\PC진단_reports' 'USB 로'
    Assert-Eq (Get-ReportDir $dl 'D:\내폴더' $false 'E:\') 'D:\내폴더' '직접 정한 위치는 그대로'
    Assert-Eq (Get-ReportDir $dl 'C:\Desk\PC진단' $true '') 'C:\Desk\PC진단' 'USB 없으면 그대로'
    Assert-Eq (Get-ReportDir $nm 'C:\Desk\PC진단' $true 'E:\') 'C:\Desk\PC진단' '일반 PC 는 그대로'
}
It '블랙박스: 직접 고른 폴더에 기록해도 다음 검사에서 찾음' {
    $oldWd = $script:WorkDir; $script:WorkDir = Join-Path $OutDir ('wdbb_' + [guid]::NewGuid().ToString('N'))
    try {
        $dir = Join-Path $OutDir ('custom_' + [guid]::NewGuid().ToString('N'))
        $job = Start-Blackbox -Dir $dir -IntervalSec 0.2 -NoEvents
        $sw = [Diagnostics.Stopwatch]::StartNew(); while ($job.Sync.Rows -lt 2 -and $sw.Elapsed.TotalSeconds -lt 30) { Start-Sleep -Milliseconds 100 }
        Stop-Blackbox $job
        Assert (@(Get-BlackboxDirMemory) -contains $dir) '폴더 기억'
        $found = @(Find-BlackboxFiles 30)
        Assert (@($found | Where-Object { $_.File -eq [IO.Path]::GetFileName($job.Path) }).Count -eq 1) "찾음 ($($found.Count))"
        foreach ($i in 1..12) { Add-BlackboxDirMemory "X$i" }; Assert-Eq @(Get-BlackboxDirMemory).Count 10 '최근 10개만'
    } finally { $script:WorkDir = $oldWd }
}
It '블랙박스 실시간 오류 감시: 최신 AMD 드라이버(amdwddmg) 오류도 기록 (AMD 로 표시, 그래픽카드 판정)' {
    Assert ((Get-HwEventFilter (Get-Date)).ProviderName -contains 'amdwddmg') '감시 목록'
    function Get-WinEvent { param($FilterHashtable, $MaxEvents, $ErrorAction) return @([pscustomobject]@{ ProviderName = 'amdwddmg'; Id = 4101; Message = 'x' }) }
    try { Assert-Eq ((Get-RecentHwEvents (Get-Date).AddMinutes(-1)) -join ',') 'AMD 4101' 'AMD 로 표시' }
    finally { Remove-Item Function:\Get-WinEvent -ErrorAction SilentlyContinue }
    $a = Read-BlackboxAnalysis (New-Bb2File 'bb_amd.csv' (@(,@('gpu', 5, 99, 60, 99, 200, '', 0, 'AMD 4101')) + (Rep 3 @('gpu', 5, 99, 60, 99, 200, '', 0, ''))) -Stop)
    Assert-Eq $a.Cause 'GPU_HW' 'AMD 오류는 그래픽카드 판정'
}
It '블랙박스 실시간 오류 감시: Intel 그래픽 드라이버(igfx·Arc) 오류도 기록하고 그래픽카드 판정' {
    $f = (Get-HwEventFilter (Get-Date)).ProviderName; Assert ($f -contains 'igfx' -and $f -contains 'igfxn') '감시 목록'
    function Get-WinEvent { param($FilterHashtable, $MaxEvents, $ErrorAction) return @([pscustomobject]@{ ProviderName = 'igfxn'; Id = 4101; Level = 2; Message = 'x' }, [pscustomobject]@{ ProviderName = 'igfx'; Id = 9999; Level = 3; Message = 'warning' }) }
    try { Assert-Eq ((Get-RecentHwEvents (Get-Date).AddMinutes(-1)) -join ',') 'INTEL 4101' 'INTEL 로 표시, 경고(Level 3)는 제외' }
    finally { Remove-Item Function:\Get-WinEvent -ErrorAction SilentlyContinue }
    $a = Read-BlackboxAnalysis (New-Bb2File 'bb_intel.csv' (@(,@('gpu', 5, 99, 60, 99, 200, '', 0, 'INTEL 4101')) + (Rep 3 @('gpu', 5, 99, 60, 99, 200, '', 0, ''))) -Stop)
    Assert-Eq $a.Cause 'GPU_HW' 'Intel 오류는 그래픽카드 판정 (디스크 아님)'
}
It '블랙박스 실시간 오류 감시: USB 를 뽑을 때의 disk 157(갑자기 제거됨)은 디스크 오류로 세지 않음' {
    function Get-WinEvent { param($FilterHashtable, $MaxEvents, $ErrorAction) return @([pscustomobject]@{ ProviderName = 'disk'; Id = 157; Message = 'Disk 2 has been surprise removed.' }, [pscustomobject]@{ ProviderName = 'disk'; Id = 7; Message = 'bad block' }, [pscustomobject]@{ ProviderName = 'Microsoft-Windows-WHEA-Logger'; Id = 18; Message = 'x' }) }
    try { Assert-Eq ((Get-RecentHwEvents (Get-Date).AddMinutes(-1)) -join ',') 'DISK 7,WHEA 18' '157 제외, 다른 오류는 그대로' }
    finally { Remove-Item Function:\Get-WinEvent -ErrorAction SilentlyContinue }
}
It '블랙박스: 도구 실패 표시(GPUFAIL·RAMFAIL)만 있으면 디스크·파워 탓으로 보지 않고, RAM 검사가 안 돌면 전 단계 통과 아님' {
    $stages = @('idle', 'cpu', 'ram', 'gpu', 'full', 'pulse')
    $mkRows = { param($ev, $evStage) $rows = @(); foreach ($st in $stages) { $rows += (Rep 3 @($st, 50, 99, 60, 50, 150, '', 0, '')) }; $i = [array]::IndexOf($stages, $evStage) * 3; $rows[$i] = @($evStage, 50, 99, 60, 50, 150, '', 0, $ev); , $rows }
    $a = Read-BlackboxAnalysis (New-Bb2File 'bb_gf.csv' (& $mkRows 'GPUFAIL' 'gpu') -Stop)
    Assert ($a.Cause -notin 'DISK', 'PSU') "GPUFAIL 만: 원인 $($a.Cause)"; Assert ($a.Title -notmatch '오류 기록') "제목 $($a.Title)"; Assert ($a.Title -notmatch '전 단계 통과') 'GPU 미시험'
    $a = Read-BlackboxAnalysis (New-Bb2File 'bb_rf.csv' (& $mkRows 'RAMFAIL' 'ram') -Stop)
    Assert ($a.Cause -notin 'DISK', 'PSU') "RAMFAIL 만: 원인 $($a.Cause)"; Assert ($a.Title -notmatch '전 단계 통과') 'RAM 미시험'; Assert ($a.Detail -match 'RAM 단계는 시험되지 않음') '안내'
    $ok = Read-BlackboxAnalysis (New-Bb2File 'bb_ok6.csv' (& $mkRows '' 'idle') -Stop)
    Assert ($ok.Title -match '전 단계 통과') "정상 기록은 통과 ($($ok.Title))"
    $ab = Read-BlackboxAnalysis (New-Bb2File 'bb_rfab.csv' (@(,@('ram', 5, 99, 40, 1, 20, '', 0, 'RAMFAIL')) + (Rep 4 @('ram', 5, 99, 40, 1, 20, '', 0, ''))))
    Assert ($ab.Cause -ne 'RAM') "RAM 검사 안 돈 RAM 단계에서 꺼짐은 RAM 탓 아님 ($($ab.Cause) / $($ab.Title))"
    $w = Read-BlackboxAnalysis (New-Bb2File 'bb_whea.csv' (& $mkRows 'WHEA-18' 'cpu') -Stop)
    Assert-Eq $w.Cause 'CPU_OC' '실제 하드웨어 오류는 그대로'
    Assert (Test-RamTestStalled ([pscustomobject]@{ TestedMB = 0 }) 25) '20초 지나도 0MB → 미시험'
    Assert (-not (Test-RamTestStalled ([pscustomobject]@{ TestedMB = 0 }) 5)) '시작 직후는 아님'
    Assert (-not (Test-RamTestStalled ([pscustomobject]@{ TestedMB = 640 }) 60)) '시험 중'
    $old = $script:UiLang; $script:UiLang = 'en'; try { Assert ((Tr $a.Detail) -notmatch '[가-힣]') "영어: $(Tr $a.Detail)" } finally { $script:UiLang = $old }
}
It '블랙박스: 매장 USB 에 다른 PC 의 기록이 있어도 이 PC(또는 -HideName 코드) 기록만 진단에 사용' {
    Assert (Test-BlackboxFileForPc 'PCCheck_blackbox_GAME-01_20991201_101010.csv' 'game-01') '같은 PC (대소문자 무관)'
    Assert (-not (Test-BlackboxFileForPc 'PCCheck_blackbox_GAME-02_20991201_101010.csv' 'GAME-01')) '다른 PC 제외'
    Assert (Test-BlackboxFileForPc "PCCheck_blackbox_$(Get-AnonName 'GAME-01')_20991201_101010.csv" 'GAME-01') '-HideName 코드'
    Assert (Test-BlackboxFileForPc 'PCCheck_blackbox_20991201_101010.csv' 'GAME-01') '이름 없는 옛 형식은 포함'
    Assert (Test-BlackboxFileForPc 'PCCheck_blackbox_GAME-02_20991201_101010.csv' '') 'PC 이름을 모르면 포함'
    $oldWd = $script:WorkDir; $oldR = $script:BlackboxSearchRoots
    $usb = Join-Path $OutDir ('shopusb_' + [guid]::NewGuid().ToString('N'))
    try {
        $script:WorkDir = Join-Path $OutDir ('wds_' + [guid]::NewGuid().ToString('N'))
        $dir = Join-Path $usb 'PCCheck_blackbox'; [void][IO.Directory]::CreateDirectory($dir)
        foreach ($n in 'GAME-01', 'GAME-02') { $f = Join-Path $dir "PCCheck_blackbox_$($n)_20991201_10101$(if ($n -eq 'GAME-01') { 0 } else { 1 }).csv"; [IO.File]::Copy((New-Bb2File "bb_$n.csv" (Rep 5 @('idle', 5, 99, 40, 1, 20, '', 0, ''))), $f); [IO.File]::SetLastWriteTime($f, (Get-Date)) }
        $script:BlackboxSearchRoots = @($usb)
        $found = @(Find-BlackboxFiles 30 -PcName 'GAME-01')
        Assert-Eq (@($found | ForEach-Object { $_.File }) -join ',') 'PCCheck_blackbox_GAME-01_20991201_101010.csv' '이 PC 기록만'
    } finally { $script:WorkDir = $oldWd; $script:BlackboxSearchRoots = $oldR }
}
It '노트북: 블랙박스가 파워 탓으로 판정해도 어댑터·배터리 안내를 덧붙임 (데스크톱은 그대로, 영어)' {
    $bb = Read-BlackboxAnalysis (New-Bb2File 'bb_lap.csv' (Rep 5 @('full', 100, 99, 70, 99, 150, '', 0, '')))
    Assert-Eq $bb.Cause 'PSU' '파워 판정'
    $d = New-Scenario @{ Blackbox = @($bb) }; $d.System.IsLaptop = $true
    $f = @(@((Get-Diagnosis -Data $d).Findings) | Where-Object { $_.Title -match '블랙박스' })[0]
    Assert ($f.Detail -match '노트북: 파워 대신 전원 어댑터·배터리') "노트북 안내: $($f.Detail)"
    $d.System.IsLaptop = $false
    $f2 = @(@((Get-Diagnosis -Data $d).Findings) | Where-Object { $_.Title -match '블랙박스' })[0]
    Assert ($f2.Detail -notmatch '노트북') '데스크톱은 그대로'
    $old = $script:UiLang; $script:UiLang = 'en'; try { Assert ((Tr $f.Detail) -notmatch '[가-힣]') "영어: $(Tr $f.Detail)" } finally { $script:UiLang = $old }
}
It '견고성: 깨진 블랙박스 파일(빈 파일·머리말만·머리말 없음·숫자 아님·시간 아님·칸 초과·STOP 만·이진)도 예외 없이 판정' {
    $cols = $script:BlackboxCols; $n = $cols.Split(',').Count
    $good = '2026-11-14T10:00:01,full,' + ((@('50') * ($n - 3)) -join ',') + ','
    $cases = [ordered]@{
        empty = @(); headerOnly = @('# PCCheck blackbox,v2,PC,2026-11-14T10:00:00,2.7.0', $cols); noHeader = @($good, $good)
        garbageNums = @('# h', $cols, ('2026-11-14T10:00:01,full,' + ((@('[N/A]') * ($n - 3)) -join ',') + ','))
        badTime = @('# h', $cols, ('notatime,full,' + ((@('50') * ($n - 3)) -join ',') + ','), $good); extraCols = @('# h', $cols, ($good + ',x,y,z'))
        onlyStop = @('# h', $cols, ('2026-11-14T10:00:01' + (',' * ($n - 2)) + 'STOP')); binary = @([string][char]0 + 'abc')
    }
    $fails = @()
    foreach ($k in $cases.Keys) {
        $p = Join-Path $OutDir "bbfz_$k.csv"; [void][IO.Directory]::CreateDirectory($OutDir); [IO.File]::WriteAllLines($p, [string[]]$cases[$k])
        try { $a = Read-BlackboxAnalysis $p; if (-not $a.Title) { $fails += "$k 제목 없음" }; $d = New-Scenario @{ Blackbox = @($a) }; $dx = Get-Diagnosis -Data $d; $null = New-HtmlReport -Data $d -Dx $dx } catch { $fails += "$k`: $($_.Exception.Message)" }
    }
    Assert-Eq $fails.Count 0 ($fails -join ' / ')
}
It 'CPU 부하 연산 검증 (Prime95·OCCT 방식): 정상 CPU 는 오류 0, 결과가 달라지면 오류로 세고 블랙박스가 CPU 불안정으로 판정 (영어)' {
    $j = Start-CpuStress -Threads 2
    try {
        Assert $j.Native '컴파일된 부하'
        $sw = [Diagnostics.Stopwatch]::StartNew(); while ($j.Sync.Loops -lt 6 -and $sw.Elapsed.TotalSeconds -lt 60) { Start-Sleep -Milliseconds 100 }
        Assert-Eq (Get-CpuStressErrors $j) 0 '정상 CPU 는 같은 결과'
        $before = $j.Sync.Loops; $j.Sync.InjectError = $true
        $sw.Restart(); while ($j.Sync.Loops -lt $before + 4 -and $sw.Elapsed.TotalSeconds -lt 60) { Start-Sleep -Milliseconds 100 }
        Assert-Eq (Get-CpuStressErrors $j) 1 '틀린 결과 1건 검출'
    } finally { Stop-CpuStress $j }
    $rows = @(,@('cpu', 100, 99, 40, 1, 20, '', 0, 'CPUERR')) + (Rep 4 @('cpu', 100, 99, 40, 1, 20, '', 0, ''))
    $ab = Read-BlackboxAnalysis (New-Bb2File 'bb_cpuerr.csv' $rows)
    Assert-Eq $ab.Cause 'CPU_OC' '꺼짐 + CPU 오류 → CPU'; Assert ($ab.Title -match 'CPU 연산 오류 1 건 뒤 꺼짐') "제목 $($ab.Title)"
    $ok = Read-BlackboxAnalysis (New-Bb2File 'bb_cpuerr2.csv' $rows -Stop)
    Assert-Eq $ok.Cause 'CPU_OC' '정상 종료 + CPU 오류 → CPU (디스크 아님)'; Assert ($ok.Detail -match 'CPU 연산 오류 1 건') '안내'
    $old = $script:UiLang; $script:UiLang = 'en'
    try { foreach ($x in $ab.Title, $ab.Detail, $ok.Detail, (Tr ' · CPU 연산 오류 3 건')) { Assert ((Tr $x) -notmatch '[가-힣]') "영어: $(Tr $x)" } } finally { $script:UiLang = $old }
}
It '정밀 테스트 통과 확인서 (OCCT 인증 방식): 전 단계 통과 기록이 있으면 보고서에 날짜·단계별 최고값·오류 0·매장·서명란, 없으면 표시 안 함 (영어)' {
    $rows = @(); foreach ($st in 'idle', 'cpu', 'ram', 'gpu', 'full', 'pulse') { $rows += (Rep 3 @($st, 50, 99, 66, 50, 180, '', 0, '')) }
    $bb = Read-BlackboxAnalysis (New-Bb2File 'bb_cert.csv' $rows -Stop)
    Assert ($bb.Title -match '전 단계 통과') '통과 기록'
    $d = New-Scenario @{ Blackbox = @($bb) }; $d.Meta.Shop = 'OO컴퓨터 · 010-0000-0000'
    $c = Get-PassCertificateHtml $d
    Assert ($c -match '정밀 테스트 통과 확인서' -and $c -match '2026-11-14 10:00:1\d 에 끝난' -and $c -match 'CPU 연산 오류 0 &#183; RAM 검사 오류 0 &#183; VRAM 검사 오류 0') "확인서: $c"
    Assert ($c -match '단계별 최고값' -and $c -match '점검: OO컴퓨터' -and $c -match '확인자 서명') '단계표·매장·서명란'
    $h = New-HtmlReport -Data $d -Dx (Get-Diagnosis -Data $d)
    Assert ($h.IndexOf('정밀 테스트 통과 확인서') -gt 0 -and $h.IndexOf('정밀 테스트 통과 확인서') -lt $h.IndexOf('가장 의심되는 원인')) '보고서 위쪽'
    $fail = Read-BlackboxAnalysis (New-Bb2File 'bb_cert2.csv' (Rep 5 @('full', 100, 99, 70, 99, 150, '', 0, '')))
    Assert-Eq (Get-PassCertificateHtml (New-Scenario @{ Blackbox = @($fail) })) '' '통과 기록 없으면 없음'
    Assert-Eq (Get-PassCertificateHtml (New-Scenario @{})) '' '블랙박스 없으면 없음'
    $old = $script:UiLang; $script:UiLang = 'en'
    try { $he = New-HtmlReport -Data $d -Dx (Get-Diagnosis -Data $d); $ko = @([regex]::Matches($he, '[^<>"]{0,15}[가-힣]+[^<>"]{0,15}') | ForEach-Object { $_.Value } | Where-Object { $_ -notmatch 'OO컴퓨터' }); Assert-Eq $ko.Count 0 "영어: $($ko -join ' | ')"; Assert ($he -match 'Detailed test pass certificate') '영어 제목' } finally { $script:UiLang = $old }
}
It '블랙박스 창: 기록 시작을 빠르게 두 번 눌러도 기록기가 하나만 (GPU 도구 준비 전에 단추를 먼저 막음)' {
    $src = [IO.File]::ReadAllText((Join-Path $root 'PCCheck.ps1'))
    $h = [regex]::Match($src, '(?s)\$startB\.Add_Click\(\{.*?Install-MemtestVulkan').Value
    Assert ($h -match 'if \(\$st\.Box -or -not \$startB\.Enabled\) \{ return \}') '이미 기록 중이면 무시'
    Assert ($h.IndexOf('$startB.Enabled = $false') -ge 0 -and $h.IndexOf('$startB.Enabled = $false') -lt $h.IndexOf('::DoEvents()')) 'DoEvents 전에 단추 비활성화'
}
It '블랙박스: 폴더 이름에 [ ] 가 있어도 기록을 찾음 (와일드카드로 해석하지 않음)' {
    $oldWd = $script:WorkDir; $oldR = $script:BlackboxSearchRoots
    $usb = Join-Path $OutDir ('usb[1]_' + [guid]::NewGuid().ToString('N'))
    try {
        $script:WorkDir = Join-Path $OutDir ('wdb_' + [guid]::NewGuid().ToString('N'))
        $sub = Join-Path $usb 'PCCheck_blackbox'; New-Item -ItemType Directory -Force -Path $sub | Out-Null
        $f = Join-Path $sub 'PCCheck_blackbox_PC_20990102_000000.csv'
        [IO.File]::Copy((New-Bb2File 'bb_br.csv' (Rep 5 @('idle', 5, 99, 40, 1, 20, '', 0, ''))), $f)
        [IO.File]::SetLastWriteTime($f, (Get-Date))
        $script:BlackboxSearchRoots = @($usb)
        $found = @(Find-BlackboxFiles 30 -PcName 'PC')
        Assert (@($found | Where-Object { $_.File -eq 'PCCheck_blackbox_PC_20990102_000000.csv' }).Count -eq 1) "대괄호 폴더 기록 찾음 ($($found.Count))"
    } finally { $script:WorkDir = $oldWd; $script:BlackboxSearchRoots = $oldR }
}
It 'shop.txt: 메모장 ANSI(CP949)·UTF-8(BOM 유무)·UTF-16 으로 저장해도 한글이 깨지지 않음' {
    $d = Join-Path $OutDir ('shopenc_' + [guid]::NewGuid().ToString('N')); [void][IO.Directory]::CreateDirectory($d)
    $f = Join-Path $d 'shop.txt'; $txt = "OO컴퓨터 · 010-1234-5678`r`n둘째"
    $old = [Threading.Thread]::CurrentThread.CurrentCulture
    try {
        [Threading.Thread]::CurrentThread.CurrentCulture = New-Object Globalization.CultureInfo('ko-KR')
        $cases = @(@('CP949', [Text.Encoding]::GetEncoding(949).GetBytes(($txt -replace ' · ', ' - '))), @('UTF8', (New-Object Text.UTF8Encoding($false)).GetBytes($txt)), @('UTF8BOM', ([byte[]](0xEF, 0xBB, 0xBF) + (New-Object Text.UTF8Encoding($false)).GetBytes($txt))), @('UTF16', ([byte[]](0xFF, 0xFE) + [Text.Encoding]::Unicode.GetBytes($txt))))
        foreach ($c in $cases) {
            [IO.File]::WriteAllBytes($f, [byte[]]$c[1])
            $want = $(if ($c[0] -eq 'CP949') { 'OO컴퓨터 - 010-1234-5678' } else { 'OO컴퓨터 · 010-1234-5678' })
            Assert-Eq (Get-ShopText '' $d) $want "$($c[0])"
        }
    } finally { [Threading.Thread]::CurrentThread.CurrentCulture = $old }
}
It 'USB 드라이브: 이동식 디스크뿐 아니라 USB 외장 SSD(로컬 디스크로 보임)도 찾음, 내부 디스크는 제외' {
    $oldWin = $script:IsWin; $script:UsbRootsCache = $null
    function Get-CimInstance { param($ClassName, $Filter, $ErrorAction) return @([pscustomobject]@{ DeviceID = 'E:' }) }
    function Get-Disk { param($ErrorAction) return @([pscustomobject]@{ Number = 0; BusType = 17 }, [pscustomobject]@{ Number = 1; BusType = $script:FakeUsbBus }) }
    function Get-Partition { [CmdletBinding()] param([Parameter(ValueFromPipeline = $true)]$InputObject) process { if ($InputObject.Number -eq 0) { [pscustomobject]@{ DriveLetter = 'C' } } else { [pscustomobject]@{ DriveLetter = [char]0 }; [pscustomobject]@{ DriveLetter = 'f' } } } }
    try {
        $script:IsWin = $true
        foreach ($bus in 'USB', 7) {
            $script:FakeUsbBus = $bus; $script:UsbRootsCache = $null
            $r = @(Get-UsbDriveRoots)
            Assert-Eq ($r -join ',') 'E:\,F:\' "USB 드라이브 BusType=$bus ($($r -join ','))"
        }
        $script:ExtraHistoryDirs = $null
        Assert (@(Get-HistoryPaths).Count -ge 1) '이력 경로 계산 오류 없음'
    } finally {
        $script:IsWin = $oldWin; $script:UsbRootsCache = $null
        Remove-Item Function:\Get-CimInstance, Function:\Get-Disk, Function:\Get-Partition -ErrorAction SilentlyContinue
    }
}
It '실시간 온도 모니터: CPU·GPU 온도·사용률·전력·VRAM 표시, 최고값, 고온 경고, 센서 없으면 안내 (영어도 한글 없음)' {
    $old = $script:UiLang
    try {
        $script:UiLang = 'ko'
        $smp = [ordered]@{ CpuPct = 37; CpuPerfPct = 112; MemPct = 61; BoardTempC = 52.5; GpuTempC = 71; GpuUtilPct = 98; GpuPowerW = 245.3; GpuClockMHz = 2610; GpuMemMB = 9800; GpuThrottle = 'PWRCAP' }
        $max = @{}; Update-MonitorMax $max $smp
        Assert-Eq (Get-CpuMHz 3600 112) 4032 'CPU 실제 클럭 = 기준 × 성능%'; Assert ($null -eq (Get-CpuMHz 0 112)) '기준 클럭 없음'; Assert ($null -eq (Get-CpuMHz 3600 $null)) '성능% 없음'
        Assert ((Get-MonitorText ([ordered]@{ CpuPct = 50; CpuPerfPct = 112; CpuMHz = 4032 }) @{}) -match '클럭 112% \(약 4\.03 GHz\)') 'GHz 표시'
        Assert ((Get-MonitorText ([ordered]@{ CpuPct = 5; BatteryPct = 64; OnAC = $false }) @{}) -match '배터리 64% · 배터리로 사용 중') '노트북 배터리 사용'
        Assert ((Get-MonitorText ([ordered]@{ CpuPct = 5; BatteryPct = 100; OnAC = $true }) @{}) -match '배터리 100% · 어댑터 연결') '어댑터 연결'
        Assert ((Get-MonitorText ([ordered]@{ CpuPct = 5 }) @{}) -notmatch '배터리') '데스크톱은 표시 없음'
        Update-MonitorMax $max ([ordered]@{ CpuPct = 5; BoardTempC = 40; GpuTempC = 60; GpuPowerW = 80 })
        Assert-Eq $max.GpuTempC 71 '최고값 유지'; Assert-Eq $max.BoardTempC 52.5 '보드 최고'
        Assert-Eq $max.MinGpuTempC 60 '최저'; Assert-Eq ([double]$max.SumGpuTempC / $max.NGpuTempC) 65.5 '평균'
        $fan = Get-MonitorText ([ordered]@{ CpuPct = 5; GpuTempC = 50; GpuUtilPct = 3; GpuFanRPM = 1450 }) @{ GpuTempC = 50 }
        Assert ($fan -match '팬 1450 RPM') "GPU 팬: $fan"
        Assert ((Get-MonitorText ([ordered]@{ CpuPct = 5; GpuTempC = 50 }) @{ GpuTempC = 50; NGpuTempC = 1 }) -notmatch '평균') '표본 1개면 평균 없음'
        $t = Get-MonitorText $smp $max
        foreach ($k in 'CPU 사용률 37%', '클럭 112%', 'CPU·메인보드 온도 52.5 °C', '그래픽카드 온도 71 °C (최고 71 · 평균 65.5 · 최저 60 °C)', '전력 245.3 W', '클럭 2610 MHz', 'VRAM 사용 9800 MB', 'PWRCAP', 'RAM 사용 61%') { Assert ($t.Contains($k)) "표시: $k" }
        Assert ($t -notmatch '높음') '정상 온도는 경고 없음'
        $hot = Get-MonitorText ([ordered]@{ CpuPct = 100; BoardTempC = 95; GpuTempC = 88 }) @{ BoardTempC = 95; GpuTempC = 88 }
        Assert-Eq ([regex]::Matches($hot, '높음 \(쿨링 점검\)').Count) 2 'CPU·GPU 고온 경고'
        $none = Get-MonitorText ([ordered]@{ CpuPct = 3 }) @{}
        Assert ($none -match 'Windows 기본 센서가 없습니다' -and $none -match '읽을 수 없음') '센서 없으면 안내'
        $script:UiLang = 'en'
        foreach ($x in (Get-MonitorText $smp $max), (Get-MonitorText ([ordered]@{ CpuPct = 100; BoardTempC = 95; GpuTempC = 88 }) @{}), (Get-MonitorText ([ordered]@{}) @{}), (Get-MonitorText ([ordered]@{ BatteryPct = 50; OnAC = $false; CpuMHz = 3000; CpuPerfPct = 90 }) @{}), (Get-MonitorText ([ordered]@{ BatteryPct = 50; OnAC = $true }) @{})) { Assert ($x -notmatch '[가-힣]') "영어: $x" }
        Assert ((Get-MonitorText $smp $max) -match 'GPU temp 71 °C \(max 71 · avg 65.5 · min 60 °C\)') '영어 문구'
        $m = $script:ExternalTools | Where-Object { $_.Key -eq 'monitor' }
        Assert ($m) '정밀 검사 버튼에 포함'; Assert-Eq @($script:ExternalTools).Count 6 '버튼 수 유지 (3x2 배치)'
        Assert ((Tr $m.Label) -notmatch '[가-힣]' -and (Tr $m.Desc) -notmatch '[가-힣]') '버튼 이름 영어 번역'
        $src = [IO.File]::ReadAllText((Join-Path $root 'PCCheck.ps1'))
        Assert ($src -match 'Show-MonitorDialog -SmokeTest') 'GUI 자동 검사에서 창 배치 확인'
        # 111회 CI: 영어 'Open HWiNFO (voltages/fans)' 가 190px 에서 잘림 (198px 필요) — 버튼 폭과 겹침 확인
        $btn = @([regex]::Matches([regex]::Match($src, '(?s)function Show-MonitorDialog.*?\n\}').Value, "Windows\.Forms\.Button '[^']+' (\d+) (\d+) (\d+) (\d+)") | ForEach-Object { , @([int]$_.Groups[1].Value, [int]$_.Groups[3].Value, [int]$_.Groups[2].Value) })
        Assert-Eq $btn.Count 6 '버튼 6개 (상시 GPU 기록 2개 포함)'
        Assert ($btn[2][1] -ge 230) "HWiNFO 버튼 폭 $($btn[2][1])"
        for ($i = 1; $i -lt $btn.Count; $i++) { if ($btn[$i][2] -eq $btn[$i - 1][2]) { Assert ($btn[$i][0] -ge $btn[$i - 1][0] + $btn[$i - 1][1]) "버튼 $i 겹침 없음" } }   # 같은 줄끼리
        foreach ($b in $btn) { Assert (($b[0] + $b[1]) -le 644) "창 안에 들어감 $($b -join ',')" }
    } finally { $script:UiLang = $old }
}
It '보고서 온도 수집: 관리자 권한이 없어(ACPI 거부) 도 열 영역 카운터로 온도를 남김' {
    function Get-CimInstance { param($ClassName, $Namespace, $Filter, $ErrorAction) if ($ClassName -eq 'MSAcpi_ThermalZoneTemperature') { if ($script:FakeAcpi) { return $script:FakeAcpi } else { throw 'access denied' } } else { return @([pscustomobject]@{ Temperature = 361 }, [pscustomobject]@{ Temperature = 310 }) } }
    try {
        $script:FakeAcpi = $null
        $r = @(Get-ThermalReadings); Assert-Eq ($r -join ',') '87.9,36.9' '카운터 값 (모든 영역)'
        $script:FakeAcpi = @([pscustomobject]@{ CurrentTemperature = 3132 })
        Assert-Eq (@(Get-ThermalReadings) -join ',') '40.1' 'ACPI 우선'
        $src = [IO.File]::ReadAllText((Join-Path $root 'PCCheck.ps1'))
        Assert ($src -match '\$D\.Thermal = @\(Get-ThermalReadings\)') '수집 단계에서 사용'
    } finally { Remove-Item Function:\Get-CimInstance -ErrorAction SilentlyContinue; $script:FakeAcpi = $null }
}
It '실시간 측정: NVIDIA 카드가 여러 장이면 가장 뜨거운 카드 기준 (nvidia-smi 여러 줄)' {
    $num = { param($x) $r = 0.0; if ([double]::TryParse(($x -replace '[^\d\.]', ''), [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$r)) { $r } else { $null } }
    $b = Select-HottestNvRow @('45, 3, 20.5, 210, 400', '91, 100, 310.2, 2520, 11000') $num
    Assert-Eq ($b -join '|') '91|100|310.2|2520|11000' '둘째 카드'
    $b = Select-HottestNvRow @('62, 50, 150.1, 1800, 3000') $num
    Assert-Eq $b[0] 62 '한 장'
    $b = Select-HottestNvRow @('[N/A], 0, [N/A], 300, 100', '55, 1, 30, 300, 200') $num
    Assert-Eq $b[0] 55 '온도 없는 줄보다 있는 줄'
    Assert ($null -eq (Select-HottestNvRow @('No devices were found') $num)) '형식 아님'
    $src = [IO.File]::ReadAllText((Join-Path $root 'PCCheck.ps1'))
    Assert ([regex]::Match($src, '(?s)function Get-LiveSample.*?\n\}').Value -match 'Select-HottestNvRow') '실시간 측정에서 사용'
}
It '온도 모니터 기록 저장 (HWiNFO 로깅 방식): CSV 한 줄에 모든 측정값, 지역 설정과 무관한 소수점, 사용자가 고른 파일에만' {
    $line = ConvertTo-MonitorCsvLine ([ordered]@{ Time = '2026-11-26T10:00:00'; CpuPct = 37; CpuMHz = 4032; BoardTempC = 52.5; GpuTempC = 71; GpuPowerW = 245.3; GpuFanRPM = 1450; GpuThrottle = 'PWRCAP' })
    Assert-Eq ($line.Split(',').Count) ($script:MonitorCsvCols.Split(',').Count) '열 개수 = 머리말'
    Assert ($line.StartsWith('2026-11-26T10:00:00,37,,4032,') -and $line -match ',52\.5,71,' -and $line.EndsWith(',1450,PWRCAP,,')) "줄: $line"
    $old = [Threading.Thread]::CurrentThread.CurrentCulture
    try { [Threading.Thread]::CurrentThread.CurrentCulture = New-Object Globalization.CultureInfo('de-DE'); Assert ((ConvertTo-MonitorCsvLine ([ordered]@{ BoardTempC = 52.5 })) -match ',52\.5,') '독일어 Windows 에서도 소수점 .' } finally { [Threading.Thread]::CurrentThread.CurrentCulture = $old }
    $src = [IO.File]::ReadAllText((Join-Path $root 'PCCheck.ps1'))
    $dlg = [regex]::Match($src, '(?s)function Show-MonitorDialog.*?\n\}').Value
    Assert ($dlg -match 'SaveFileDialog' -and $dlg -match 'Log\.Dispose') '저장 창으로 고른 파일, 닫을 때 정리'
}
It '온도 모니터: 측정은 별도 실행 공간에서 (멈춘 드라이버로 화면이 얼지 않게), 끝나기 전에는 빈 값' {
    $rs = New-PCRunspace
    try {
        $j = Start-LiveSampleJob $rs
        $sw = [Diagnostics.Stopwatch]::StartNew(); $smp = $null
        while ($null -eq $smp -and $sw.Elapsed.TotalSeconds -lt 30) { $smp = Receive-LiveSampleJob $j; if ($null -eq $smp) { Start-Sleep -Milliseconds 100 } }
        Assert ($null -ne $smp) '측정값 받음'
        Assert ($smp.Contains('CpuPct') -and $smp.Contains('GpuTempC')) '측정 항목'
        $slow = @{ PS = $null; Handle = [pscustomobject]@{ IsCompleted = $false } }
        Assert ($null -eq (Receive-LiveSampleJob $slow)) '진행 중이면 기다리지 않고 빈 값'
        $bad = [powershell]::Create(); $bad.Runspace = $rs; [void]$bad.AddScript('throw "nvidia-smi 오류"'); $bj = @{ PS = $bad; Handle = $bad.BeginInvoke() }
        $sw = [Diagnostics.Stopwatch]::StartNew(); while (-not $bj.Handle.IsCompleted -and $sw.Elapsed.TotalSeconds -lt 10) { Start-Sleep -Milliseconds 50 }
        $e = Receive-LiveSampleJob $bj
        Assert ($null -ne $e -and $e.Count -eq 0) '오류로 끝난 측정은 빈 측정값 (계속 기다리지 않음)'
        Assert ((Get-MonitorText $e @{}) -match 'CPU') '빈 측정값으로도 표시'
        $src = [IO.File]::ReadAllText((Join-Path $root 'PCCheck.ps1'))
        $dlg = [regex]::Match($src, '(?s)function Show-MonitorDialog.*?\n\}').Value
        Assert ($dlg -match 'Start-LiveSampleJob' -and $dlg -notmatch '\$smp = Get-LiveSample') '화면 스레드에서 직접 측정하지 않음'
    } finally {
        # 측정 작업을 먼저 정리한 뒤 실행 공간을 닫음 (실행 중인 작업 아래에서 닫지 않게)
        foreach ($x in @($j, $bj)) { if ($x -and $x.PS) { try { if (-not $x.Handle.IsCompleted) { $x.PS.Stop() } } catch {}; try { $x.PS.Dispose() } catch {} } }
        $rs.Dispose()
    }
}
It '실시간 측정: GPU 센서가 여럿(내장+외장)이면 가장 뜨거운 값으로 (과열 보호가 늦지 않게)' {
    function Get-GpuSensors { return @([ordered]@{ Index = 0; TempC = 41.0; FanRPM = $null }, [ordered]@{ Index = 1; TempC = 93.5; FanRPM = 2100 }) }
    try {
        $smp = Get-LiveSample
        Assert-Eq $smp.GpuTempC 93.5 '가장 뜨거운 그래픽카드'
        Assert-Eq $smp.GpuFanRPM 2100 '그 카드의 팬 회전수'
        $st = @{ Hot = 0 }; foreach ($i in 1..3) { $r = Test-OverheatGuard $st 96 }; Assert $r '과열 보호 동작'
    } finally { Remove-Item Function:\Get-GpuSensors -ErrorAction SilentlyContinue }
}
It '온도 모니터: CPU 를 많이 써도 보드 온도가 전혀 변하지 않으면(고정값 센서) 실제 CPU 온도가 아닐 수 있다고 표시' {
    $old = $script:UiLang
    try {
        $script:UiLang = 'ko'
        $max = @{}; foreach ($i in 1..12) { Update-MonitorMax $max ([ordered]@{ CpuPct = 100; BoardTempC = 27.8 }) }
        Assert ($max.BoardStatic) '고정값 감지'
        Assert ((Get-MonitorText ([ordered]@{ CpuPct = 100; BoardTempC = 27.8 }) $max) -match '실제 CPU 온도가 아닐 수 있음') '표시'
        $max2 = @{}; foreach ($i in 1..12) { Update-MonitorMax $max2 ([ordered]@{ CpuPct = 100; BoardTempC = (40 + $i) }) }
        Assert (-not $max2.BoardStatic) '변하는 센서는 정상'
        $max3 = @{}; foreach ($i in 1..12) { Update-MonitorMax $max3 ([ordered]@{ CpuPct = 5; BoardTempC = 35 }) }
        Assert (-not $max3.BoardStatic) 'CPU 를 안 쓸 때는 판단 안 함'
        $max4 = @{}; foreach ($i in 1..5) { Update-MonitorMax $max4 ([ordered]@{ CpuPct = 100; BoardTempC = 27.8 }) }
        Assert (-not $max4.BoardStatic) '표본이 적으면 판단 안 함'
        $script:UiLang = 'en'
        Assert ((Get-MonitorText ([ordered]@{ CpuPct = 100; BoardTempC = 27.8 }) $max) -notmatch '[가-힣]') '영어'
    } finally { $script:UiLang = $old }
}
It 'CPU·메인보드 온도 센서: 관리자 ACPI 우선, 없으면 일반 권한 열 영역 카운터, 이상값 무시' {
    function Get-CimInstance { param($ClassName, $Namespace, $Filter, $ErrorAction) if ($ClassName -eq 'MSAcpi_ThermalZoneTemperature') { if ($script:FakeAcpi) { return $script:FakeAcpi } else { throw 'access denied' } } else { return @([pscustomobject]@{ Temperature = 318 }, [pscustomobject]@{ Temperature = 0 }) } }
    try {
        $script:FakeAcpi = $null
        $r = Get-BoardTemp; Assert-Eq $r.Source 'ThermalZone' '일반 권한 카운터'; Assert-Eq $r.TempC 44.9 '켈빈 → 섭씨'
        $script:FakeAcpi = @([pscustomobject]@{ CurrentTemperature = 3282 }, [pscustomobject]@{ CurrentTemperature = 2732 }, [pscustomobject]@{ CurrentTemperature = 9999 })
        $r = Get-BoardTemp; Assert-Eq $r.Source 'ACPI' 'ACPI 우선'; Assert-Eq $r.TempC 55.1 '가장 높은 정상값 (0도·이상값 제외)'
    } finally { Remove-Item Function:\Get-CimInstance -ErrorAction SilentlyContinue; $script:FakeAcpi = $null }
}
It '폴더 이름에 [ ] 가 있어도: shop.txt·USB 이력·보고서 파일을 찾음' {
    $d = Join-Path $OutDir ('shop[2]_' + [guid]::NewGuid().ToString('N')); [void][IO.Directory]::CreateDirectory($d)
    [IO.File]::WriteAllText((Join-Path $d 'shop.txt'), "괄호컴퓨터`r`n", (New-Object Text.UTF8Encoding($true)))
    Assert-Eq (Get-ShopText '' $d) '괄호컴퓨터' 'shop.txt 읽음'
    $old = $script:ExtraHistoryDirs
    try { $script:ExtraHistoryDirs = @($d); Assert (@(Get-HistoryPaths) -contains (Join-Path $d 'history.json')) 'USB 이력 경로 포함' } finally { $script:ExtraHistoryDirs = $old }
    $src = [IO.File]::ReadAllText((Join-Path $root 'PCCheck.ps1'))
    $bad = @([regex]::Matches($src, '(?m)(Test-Path|Get-ChildItem|Remove-Item) \$(Dir|f|d|p|exe|dir|file|zip|tmp|_)\b') | ForEach-Object { $_.Value })
    Assert-Eq $bad.Count 0 "와일드카드로 해석되는 경로: $($bad -join ', ')"
}
It 'GPU 도구 출력 경로: 기록 폴더에 [ ] 가 있으면 작업 폴더로 (Start-Process 시작 실패 방지)' {
    $oldWd = $script:WorkDir
    try {
        $script:WorkDir = Join-Path $OutDir ('wdg_' + [guid]::NewGuid().ToString('N'))
        $plain = Join-Path $OutDir 'PCCheck_blackbox/PCCheck_blackbox_PC_20990101_000000.csv'
        Assert-Eq (Get-GpuLogPath $plain) ([IO.Path]::ChangeExtension($plain, '.gpu.log')) '일반 폴더는 기록 옆'
        $br = Join-Path $OutDir 'usb[1]/PCCheck_blackbox/PCCheck_blackbox_PC_20990101_000000.csv'
        $g = Get-GpuLogPath $br
        Assert (-not [Management.Automation.WildcardPattern]::ContainsWildcardCharacters($g)) "와일드카드 문자 없음 ($g)"
        Assert ($g.StartsWith($script:WorkDir)) '작업 폴더 안'
        Assert ($g.EndsWith('PCCheck_blackbox_PC_20990101_000000.gpu.log')) '파일 이름 유지'
        Assert ([IO.Directory]::Exists((Split-Path $g))) '폴더 만들어 둠'
    } finally { $script:WorkDir = $oldWd }
}
It '블랙박스: USB 안 하위 폴더에 기록한 것도 (기억이 지워진 뒤에도) 찾음' {
    $oldWd = $script:WorkDir; $oldR = $script:BlackboxSearchRoots
    $usb = Join-Path $OutDir ('usbroot_' + [guid]::NewGuid().ToString('N'))
    try {
        $script:WorkDir = Join-Path $OutDir ('wdr_' + [guid]::NewGuid().ToString('N'))
        $sub = Join-Path (Join-Path $usb '테스트') 'PCCheck_blackbox'; New-Item -ItemType Directory -Force -Path $sub | Out-Null
        $f = Join-Path $sub 'PCCheck_blackbox_PC_20990101_000000.csv'
        Copy-Item (New-Bb2File 'bb_sub.csv' (Rep 5 @('idle', 5, 99, 40, 1, 20, '', 0, ''))) $f
        (Get-Item $f).LastWriteTime = Get-Date
        $script:BlackboxSearchRoots = @($usb)
        Assert-Eq @(Get-BlackboxDirMemory).Count 0 '기억 없음 (재부팅 상황)'
        $found = @(Find-BlackboxFiles 30 -PcName 'PC')
        Assert (@($found | Where-Object { $_.File -eq 'PCCheck_blackbox_PC_20990101_000000.csv' }).Count -eq 1) "하위 폴더 기록 찾음 ($($found.Count))"
    } finally { $script:WorkDir = $oldWd; $script:BlackboxSearchRoots = $oldR }
}
It '노하드 + 블랙박스 기록 없음: 기록이 비어도 양호라고 하지 않고 판단 보류' {
    $dl = New-Scenario @{ Disks = @([ordered]@{ Name = 'iSCSI'; DeviceId = '0'; Bus = 'iSCSI'; Health = 'Healthy' }) }
    $dx = Get-Diagnosis -Data $dl
    Assert ($dx.Grade -match '판단 보류') "등급 $($dx.Grade)"
    $bb = Read-BlackboxAnalysis (New-Bb2File 'bb_hold.csv' (Rep 5 @('pulse', 50, 99, 60, 90, 200, '', 0, '')) -Stop)
    $dl2 = New-Scenario @{ Disks = $dl.Disks; Blackbox = @($bb) }
    Assert ((Get-Diagnosis -Data $dl2).Grade -notmatch '판단 보류') '블랙박스가 있으면 정상 판정'
    Assert-Eq (Get-Diagnosis -Data (New-Scenario @{})).Grade '양호' '일반 PC 는 그대로'
    Assert-Eq (Get-GradeClass $dx) 'warn' '판단 보류는 주의 색 (초록 아님)'
    Assert-Eq (Get-GradeClass (Get-Diagnosis -Data (New-Scenario @{}))) 'ok' '양호는 초록'
    Assert ((New-HtmlReport -Data $dl -Dx $dx) -match 'class="ring warn"') '보고서 점수 원도 주의 색'
    $lg = $script:UiLang; $script:UiLang = 'en'
    try { Assert ((Tr "상태: $($dx.Grade)") -notmatch '[가-힣]') "영어: $(Tr $dx.Grade)" } finally { $script:UiLang = $lg }
}
It '최근 추세: 검사 시각보다 나중으로 찍힌 기록(시계가 과거로 돌아간 PC)은 최근 급증으로 세지 않음' {
    $d = New-Scenario @{ Shutdowns = @(1..4 | ForEach-Object { [ordered]@{ T = (T (-30 - $_)); Code = ''; PowerButton = $false } }) }
    $tr = Get-ProblemTrend $d
    Assert ($tr -and -not $tr.Rising) "미래 기록 4건은 급증 아님 (최근 $($tr.Recent))"
    Assert-Eq $tr.Recent 0 '최근 0'
    $d2 = New-Scenario @{ Shutdowns = @(1..4 | ForEach-Object { [ordered]@{ T = (T ($_ / 2)); Code = ''; PowerButton = $false } }) }
    Assert ((Get-ProblemTrend $d2).Rising) '실제 최근 4건은 급증'
}
It '지난 검사 대비: 시계가 과거로 돌아가(CMOS 배터리 방전) 이번보다 나중 시각인 기록은 비교에서 제외, 깨진 점수도 오류 없이' {
    $d = New-Scenario @{}; $d.Meta.Computer = 'PC1'
    $fut = @([pscustomobject]@{ Computer = 'PC1'; Created = (T -5); Health = 40; Fp = '' })
    $dx = Get-Diagnosis -Data $d; Add-Comparison $d $dx $fut
    Assert ($null -eq $dx.Previous) '미래 기록은 지난 검사 아님'
    $mix = @([pscustomobject]@{ Computer = 'PC1'; Created = (T 3); Health = 'abc'; Fp = '' }, [pscustomobject]@{ Computer = 'PC1'; Created = (T -5); Health = 40; Fp = '' })
    $dx = Get-Diagnosis -Data $d; Add-Comparison $d $dx $mix
    Assert ($dx.Previous -and $dx.Previous.Health -eq 0) '과거 기록(점수 깨짐 → 0)을 지난 검사로'
    Assert-Eq @($dx.Trend).Count 1 '추세에도 미래 기록 없음'
    $null = New-HtmlReport -Data $d -Dx $dx
}
It '지난 검사 대비: 같은 이름이라도 하드웨어가 다른 PC 의 기록과 섞지 않음' {
    $a = New-Scenario @{}; $b = New-Scenario @{}; $b.System.CPU = 'Different CPU'
    Assert ((Get-HwFingerprint $a) -ne (Get-HwFingerprint $b)) '지문 다름'; Assert-Eq (Get-HwFingerprint $a) (Get-HwFingerprint (New-Scenario @{})) '같은 PC 는 같은 지문'
    $hist = @([ordered]@{ Created = '2026-11-10T09:00:00'; Computer = $a.Meta.Computer; Fp = (Get-HwFingerprint $b); Health = 40 })
    $dx = Get-Diagnosis -Data $a; Add-Comparison $a $dx $hist
    Assert ($null -eq $dx['Previous']) '다른 PC 기록은 비교 안 함'
    $hist2 = @([ordered]@{ Created = '2026-11-10T09:00:00'; Computer = $a.Meta.Computer; Fp = (Get-HwFingerprint $a); Health = 40 })
    $dx2 = Get-Diagnosis -Data $a; Add-Comparison $a $dx2 $hist2; Assert ($null -ne $dx2['Previous']) '같은 PC 는 비교'
    $g = New-Scenario @{}; $g.Gpus = @([ordered]@{ Name = 'NVIDIA GeForce RTX 5080'; Vendor = 'NVIDIA' }); $g.System.RamGB = 64
    Assert-Eq (Get-HwFingerprint $g) (Get-HwFingerprint $a) '그래픽카드·RAM 교체 후에도 같은 PC (수리 전후 비교 유지)'
    $m1 = New-Scenario @{}; $m1.System.MachineId = (Get-MachineIdHash '4C4C4544-0042-3510-8048-B4C04F4E3132'); $m2 = New-Scenario @{}; $m2.System.MachineId = (Get-MachineIdHash '4C4C4544-0042-3510-8048-B4C04F4E9999')
    Assert ((Get-HwFingerprint $m1) -ne (Get-HwFingerprint $m2)) '같은 모델이라도 보드 ID 가 다르면 다른 PC'
    Assert-Eq (Get-MachineIdHash 'FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF') '' '기본값 UUID 무시'
    Assert-Eq (Get-MachineIdHash '03000200-0400-0500-0006-000700080009') '' '흔한 기본값 무시'
    Assert ((Get-MachineIdHash '4C4C4544-0042-3510-8048-B4C04F4E3132') -notmatch '4C4C') '원래 값 저장 안 함'
    $hist3 = @([ordered]@{ Created = '2026-11-10T09:00:00'; Computer = $a.Meta.Computer; Health = 40 })
    $dx3 = Get-Diagnosis -Data $a; Add-Comparison $a $dx3 $hist3; Assert ($null -ne $dx3['Previous']) '지문 없는 예전 기록은 이름만으로'
}
It '해시: FIPS 정책 PC 에서도 동작 (예비 해시는 결정적·12자리), 이력 오류가 나도 보고서 저장' {
    Assert-Eq (Get-ShortHash 'abc') 'ba7816bf8f01' 'SHA-256 앞 6바이트'
    $f1 = Get-FallbackHash 'board|cpu'; Assert-Eq $f1.Length 12 '12자리'; Assert-Eq (Get-FallbackHash 'board|cpu') $f1 '같은 입력 같은 값'
    Assert ((Get-FallbackHash 'board|cpu2') -ne $f1) '다른 입력 다른 값'
    Assert-Eq (Get-FallbackHash '') (Get-FallbackHash '') '빈 문자열'
    $oldWd = $script:WorkDir; $script:WorkDir = Join-Path $OutDir ('wdf_' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $script:WorkDir | Out-Null
    [IO.File]::WriteAllText((Join-Path $script:WorkDir 'history.json'), '{ not json')   # 깨진 이력 파일
    try { $d = New-Scenario @{}; $r = Save-Results -Data $d -Dx (Get-Diagnosis -Data $d) -Dir $OutDir -Track; Assert (Test-Path $r.Html) '이력이 깨져도 보고서 저장' } finally { $script:WorkDir = $oldWd }
}
It '저장: 보고서 생성이 실패해도 원자료(JSON)는 남아 -FromJson 으로 다시 만들 수 있음' {
    $dir = Join-Path $OutDir ('sv_' + [guid]::NewGuid().ToString('N'))
    $orig = ${function:New-HtmlReport}
    try {
        Set-Item function:script:New-HtmlReport { param($Data, $Dx) throw 'boom' }
        $d = New-Scenario @{}; $err = $null
        try { [void](Save-Results -Data $d -Dx (Get-Diagnosis -Data $d) -Dir $dir) } catch { $err = $_.Exception.Message }
        Assert ($err -match '원자료는 저장됨') "오류 안내: $err"
        Assert (@(Get-ChildItem $dir -Filter '*.json').Count -eq 1) 'JSON 저장됨'
    } finally { Set-Item function:script:New-HtmlReport $orig }
    $j = ConvertFrom-PCJson (Get-Content -Raw -Encoding UTF8 (Get-ChildItem $dir -Filter '*.json')[0].FullName)
    Assert ((New-HtmlReport -Data $j -Dx (Get-Diagnosis -Data $j)) -match '<html') 'JSON 으로 다시 생성'
}
It '분석 실패: 예상 못한 오류가 나도 원자료(JSON)는 저장' {
    $dir = Join-Path $OutDir ('dg_' + [guid]::NewGuid().ToString('N'))
    $d = New-Scenario @{}
    Assert-Eq (Invoke-SafeDiagnosis $d $dir).Grade '양호' '정상일 때는 그대로'
    $orig = ${function:Get-Diagnosis}
    try {
        Set-Item function:script:Get-Diagnosis { param($Data) throw 'boom' }
        $err = $null; try { [void](Invoke-SafeDiagnosis $d $dir) } catch { $err = $_.Exception.Message }
        Assert ($err -match '원자료는 저장됨: .+\.json') "안내: $err"
        Assert (@(Get-ChildItem $dir -Filter '*.json').Count -eq 1) 'JSON 저장'
    } finally { Set-Item function:script:Get-Diagnosis $orig }
}
It '빠른 자동 테스트: 같은 6단계를 약 10분으로, 원래 계획은 그대로' {
    $q = Get-QuickPlan
    Assert-Eq (($q | ForEach-Object { $_.Key }) -join ',') (($script:StagePlan | ForEach-Object { $_.Key }) -join ',') '같은 단계'
    # 5.1 의 Measure-Object -Property 는 해시 테이블 키를 읽지 못하므로 직접 합산
    $sq = 0; foreach ($p in $q) { $sq += $p.Sec }; Assert-Eq $sq 600 '10분'
    $sp = 0; foreach ($p in $script:StagePlan) { $sp += $p.Sec }; Assert-Eq $sp 2220 '원래 계획 37분 유지 (복사본 사용)'
    $g = Get-StageAt $q 70; Assert-Eq $g.Key 'cpu' '70초면 CPU 단계'
    $g = Get-StageAt $q 590; Assert-Eq $g.Key 'pulse' '마지막 출렁임'; Assert (Get-StageAt $q 601).Done '끝'
}
It '무인 실행 결과: 파일 경로와 점수·등급·1순위 원인을 돌려줌 (자동화용)' {
    $d = New-Scenario $scenarios['VRAM 불량: Xid 48/63 + TDR 블루스크린'].Data
    $r = Save-Results -Data $d -Dx (Get-Diagnosis -Data $d) -Dir (Join-Path $OutDir ('sl_' + [guid]::NewGuid().ToString('N')))
    Assert (Test-Path $r.Html) '보고서'; Assert ($r.Health -lt 90) "점수 $($r.Health)"; Assert-Eq $r.TopCause 'GPU_HW' '1순위 원인 키'
    Assert ([string]$r.TopCauseName) '원인 이름'; Assert ([string]$r.Grade) '등급'
    $c = New-Scenario @{}; $r2 = Save-Results -Data $c -Dx (Get-Diagnosis -Data $c) -Dir (Join-Path $OutDir ('sl2_' + [guid]::NewGuid().ToString('N')))
    Assert-Eq $r2.TopCause '' '정상 PC 는 원인 없음'; Assert-Eq $r2.Health 100 '100점'
}
It '자동 테스트 종료 예상 시각 표시 (영어 번역)' {
    $now = Get-Date '2026-11-14T14:00:00'
    Assert-Eq (Get-EtaText 1920 $now) '약 14:32 종료' '32분 뒤'
    Assert-Eq (Get-EtaText -30 $now) '약 14:00 종료' '음수는 0'
    $lg = $script:UiLang; $script:UiLang = 'en'
    try { Assert-Eq (Tr (Get-EtaText 600 $now)) 'ends ~14:10' '영어' } finally { $script:UiLang = $lg }
}
It '자동 테스트 완료: 기록을 바로 분석해 판정을 보여 줌 (영어 번역)' {
    $ok = New-Bb2File 'bb_done.csv' (Rep 5 @('pulse', 50, 99, 60, 90, 200, '', 0, '')) -Stop
    $t = Get-BlackboxDoneText $ok
    Assert ($t -match '결과: 블랙박스') "판정 $t"; Assert ($t -match '보고서에도 반영') '안내'
    $ram = New-Bb2File 'bb_done2.csv' (Rep 5 @('ram', 50, 99, 40, 1, 20, '', 2, '')) -Stop
    Assert ((Get-BlackboxDoneText $ram) -match 'RAM') '오류면 상세 포함'
    Assert ((Get-BlackboxDoneText (Join-Path $OutDir 'none.csv')) -match '다시 검사하면') '파일 없으면 기본 안내'
    $lg = $script:UiLang; $script:UiLang = 'en'
    try { $e = Tr (Get-BlackboxDoneText $ok); Assert ($e -notmatch '[가-힣]') "영어: $e" } finally { $script:UiLang = $lg }
}
It '-HideName: 새 블랙박스 기록 파일 이름·머리말에도 실제 PC 이름 대신 코드' {
    $old = $script:HideName; $oldEnv = $env:COMPUTERNAME; $env:COMPUTERNAME = 'HONGGILDONG-PC'
    try {
        $script:HideName = $true
        $job = Start-Blackbox -Dir (Join-Path $OutDir ('bbh_' + [guid]::NewGuid().ToString('N'))) -IntervalSec 0.2 -NoEvents
        $sw = [Diagnostics.Stopwatch]::StartNew(); while ($job.Sync.Rows -lt 1 -and $sw.Elapsed.TotalSeconds -lt 30) { Start-Sleep -Milliseconds 100 }
        Stop-Blackbox $job
        Assert ((Split-Path $job.Path -Leaf) -match '^PCCheck_blackbox_PC-[0-9a-f]{6}_') "파일 이름 $(Split-Path $job.Path -Leaf)"
        Assert ([IO.File]::ReadAllText($job.Path) -notmatch 'HONGGILDONG') '파일 내용에 실제 이름 없음'
        $script:HideName = $false
        $job2 = Start-Blackbox -Dir (Join-Path $OutDir ('bbh2_' + [guid]::NewGuid().ToString('N'))) -IntervalSec 0.2 -NoEvents; Stop-Blackbox $job2
        Assert ((Split-Path $job2.Path -Leaf) -match 'HONGGILDONG-PC') '기본은 실제 이름'
    } finally { $script:HideName = $old; $env:COMPUTERNAME = $oldEnv }
}
It '단계 계획: 경과 시간별 단계와 출렁임 부하' {
    $g = Get-StageAt $script:StagePlan 0; Assert-Eq $g.Key 'idle' '시작'; Assert (-not $g.Cpu) '대기는 부하 없음'
    $g = Get-StageAt $script:StagePlan 130; Assert-Eq $g.Key 'cpu' 'CPU'; Assert $g.Cpu 'CPU 켬'
    $g = Get-StageAt $script:StagePlan (120 + 600 + 10); Assert-Eq $g.Key 'ram' 'RAM'; Assert $g.Ram 'RAM 켬'
    $pulse0 = 120 + 600 + 360 + 420 + 480
    Assert (Get-StageAt $script:StagePlan ($pulse0 + 1)).Cpu '출렁임 켬'
    Assert (-not (Get-StageAt $script:StagePlan ($pulse0 + 11)).Cpu) '출렁임 끔'
    Assert (Get-StageAt $script:StagePlan 99999).Done '완료'
    Assert-Eq (Get-StageAt $script:StagePlan 0).TotalSec 2220 '전체 37분'
}
It '단계별: 출렁임에서 꺼짐 → 파워 품질 / 전체 부하 → 파워 용량 / GPU 단독 → 그래픽카드' {
    $rows = (Rep 5 @('idle', 3, 100, 40, 1, 30, '', 0, '')) + (Rep 5 @('cpu', 100, 98, 45, 1, 35, '', 0, '')) + (Rep 5 @('full', 100, 97, 70, 99, 280, 'PWRCAP', 0, '')) + (Rep 5 @('pulse', 100, 97, 72, 99, 290, '', 0, ''))
    $a = Read-BlackboxAnalysis (New-Bb2File 'p.csv' $rows)
    Assert $a.Abrupt '끊김'; Assert-Eq $a.LastStage 'pulse' '단계'; Assert-Eq $a.Cause 'PSU' '파워'; Assert ($a.Title -match '출렁임') '제목'
    Assert-Eq @($a.Stages).Count 4 '단계 요약'
    $a2 = Read-BlackboxAnalysis (New-Bb2File 'q.csv' ((Rep 5 @('cpu', 100, 98, 45, 1, 35, '', 0, '')) + (Rep 3 @('full', 100, 97, 70, 99, 280, '', 0, ''))))
    Assert ($a2.Title -match '전체 부하') '전체'; Assert-Eq $a2.Cause 'PSU' '파워'
    $a3 = Read-BlackboxAnalysis (New-Bb2File 'r.csv' (Rep 4 @('gpu', 5, 100, 75, 99, 250, '', 0, '')))
    Assert-Eq $a3.Cause 'GPU_HW' 'GPU'
    $a4 = Read-BlackboxAnalysis (New-Bb2File 's.csv' (Rep 4 @('cpu', 100, 98, 50, 1, 30, '', 0, '')))
    Assert-Eq $a4.Cause 'CPU_OC' 'CPU'
}
It 'RAM 검사 오류 → RAM (꺼지지 않아도), 감속 신호·CPU 스로틀링 메모' {
    $a = Read-BlackboxAnalysis (New-Bb2File 't.csv' ((Rep 3 @('ram', 50, 100, 40, 1, 30, '', 0, '')) + (Rep 3 @('ram', 50, 100, 40, 1, 30, '', 2, ''))) -Stop)
    Assert-Eq $a.Level 'bad' '위험'; Assert-Eq $a.Cause 'RAM' 'RAM'; Assert-Eq $a.RamErrors 2 '오류 수'
    $a2 = Read-BlackboxAnalysis (New-Bb2File 'u.csv' (Rep 6 @('gpu', 5, 100, 70, 99, 250, 'HWSLOW+PBRAKE', 0, '')) -Stop)
    Assert-Eq $a2.Level 'warn' '경고'; Assert ($a2.Throttle -contains 'HWSLOW') '감속'; Assert ($a2.Detail -match '하드웨어 감속') '메모'
    $a3 = Read-BlackboxAnalysis (New-Bb2File 'v.csv' (Rep 6 @('cpu', 100, 45, 60, 1, 30, '', 0, '')) -Stop)
    Assert ($a3.Detail -match '클럭') '스로틀링'; Assert-Eq $a3.Cause 'THERMAL' '과열'
    $all = (Rep 2 @('idle', 3, 100, 40, 1, 30, '', 0, '')) + (Rep 2 @('cpu', 100, 98, 45, 1, 35, '', 0, '')) + (Rep 2 @('ram', 50, 100, 40, 1, 30, '', 0, '')) + (Rep 2 @('gpu', 5, 100, 70, 99, 250, '', 0, '')) + (Rep 2 @('full', 100, 97, 72, 99, 280, '', 0, '')) + (Rep 2 @('pulse', 100, 97, 72, 99, 280, '', 0, ''))
    $a4 = Read-BlackboxAnalysis (New-Bb2File 'w.csv' $all -Stop)
    Assert-Eq $a4.Level 'ok' '통과'; Assert ($a4.Title -match '전 단계 통과') '통과 제목'
}
It 'memtest_vulkan 출력 해석과 VRAM 오류·시작 실패 판정' {
    $lg = Join-Path $OutDir 'gpu.log'
    [IO.File]::WriteAllText($lg, "Testing 1: NVIDIA`nError found. Mode NEXT_RE_READ, total errors 0x10 out of 0x1000`nError found. Mode INITIAL_READ`nRuntime error: ERROR_DEVICE_LOST while getting () in context wait_for_fences`n")
    $g = Get-GpuLoadStatus $lg; Assert-Eq $g.Errors 2 '오류 줄'; Assert $g.DeviceLost '장치 끊김'; Assert $g.Testing '시작됨'
    [IO.File]::WriteAllText($lg, "memtest_vulkan: early exit during init: The library failed to load`n")
    Assert (Get-GpuLoadStatus $lg).InitFailed '시작 실패'
    Assert-Eq (Get-GpuLoadStatus (Join-Path $OutDir 'none.log')).Errors 0 '파일 없음'
    $a = Read-BlackboxAnalysis (New-Bb2File 'g1.csv' ((Rep 3 @('gpu', 5, 100, 70, 99, 250, '', 0, '', 0)) + (Rep 3 @('gpu', 5, 100, 70, 99, 250, '', 0, '', 4))) -Stop)
    Assert-Eq $a.Level 'bad' 'VRAM 오류 = 위험'; Assert-Eq $a.Cause 'GPU_HW' '그래픽카드'; Assert-Eq $a.GpuTestErrors 4 '오류 수'
    $all = @(); foreach ($k in 'idle', 'cpu', 'ram', 'gpu', 'full', 'pulse') { $all += (Rep 2 @($k, 100, 98, 60, 99, 250, '', 0, '')) }
    $all[6] = @('gpu', 5, 100, 40, 0, 20, '', 0, 'GPUFAIL')
    $b = Read-BlackboxAnalysis (New-Bb2File 'g2.csv' $all -Stop)
    Assert ($b.Title -notmatch '전 단계 통과') 'GPU 미시험이면 전 단계 통과 아님'; Assert ($b.Detail -match 'GPU 단계는 시험되지 않음') '안내'
}
It 'VRAM 검사 무결성: memtest_vulkan 판정 줄은 대소문자 구분(진행 줄 Passed 는 통과 아님), 시작 실패·중간 종료 구분, 검사 장치 확인, 도구 자식 프로세스까지 종료' {
    $nl = "`n"
    $head = "https://github.com/GpuZelenograd/memtest_vulkan v0.5.0 by GpuZelenograd${nl}To finish testing use Ctrl+C${nl}${nl}1: Bus=0x01:00 DevId=0x2504   12GB NVIDIA GeForce RTX 3060${nl}2: Bus=0x00:00 DevId=0x4680   16GB Intel(R) UHD Graphics 770${nl}${nl}    ...testing default device confirmed${nl}"
    $start = "Standard 5-minute test of 1: Bus=0x01:00 DevId=0x2504   12GB NVIDIA GeForce RTX 3060${nl}"
    $it1 = "      1 iteration. Passed  0.0288 seconds  written:    3.2GB 352.9GB/sec        checked:    6.5GB 331.9GB/sec${nl}"
    $it2 = "     36 iteration. Passed  1.0283 seconds  written:  113.8GB 346.1GB/sec        checked:  227.5GB 325.2GB/sec${nl}"
    $pass = "Standard 5-minute test PASSed! Just press Ctrl+C unless you plan long test run.${nl}Extended endless test started; testing more than 2 hours is usually unneeded${nl}use Ctrl+C to stop it when you decide it's enough${nl}"
    # 진행 줄의 'Passed' 는 통과가 아님 (예전 판은 대소문자 무시로 읽어 시작하자마자 통과로 기록)
    $s = Get-MemtestStatus ($head + $start + $it1 + $it2)
    Assert ($s.Testing -and -not $s.Passed -and -not $s.Failed -and -not $s.InitFailed -and -not $s.Aborted -and $s.Errors -eq 0) "진행 중: $($s | ConvertTo-Json -Compress)"
    Assert ($s.DevId -eq '2504' -and $s.DevName -eq 'NVIDIA GeForce RTX 3060') "검사 장치: $($s.DevId) / $($s.DevName)"
    Assert-Eq (Get-MemtestStatus ("Standard 5-minute test of 1: Bus=0x03:00 DevId=0x744C API 1.4.329  0x800175  24GB AMD Radeon RX 7900 XTX`r`n")).DevName 'AMD Radeon RX 7900 XTX' '자세히 모드 줄·CRLF'
    $s = Get-MemtestStatus ($head + $start + $it1 + $it2 + $pass)
    Assert ($s.Passed -and -not $s.Failed -and -not $s.Aborted) '표준 5분 테스트 PASSed'
    # 오류: ERRORS FOUND 판정·오류 블록 수
    $eb = "Error found. Mode NEXT_RE_READ, total errors 0x20 out of 0x2C000000 (0.00000007%)${nl}Errors address range: 0x30000000..=0x30000FFF  iteration:1${nl}"
    $s = Get-MemtestStatus ($start + $it1 + $eb + $eb + "Standard 5-minute test fail - ERRORS FOUND${nl}")
    Assert ($s.Failed -and -not $s.Passed -and $s.Errors -eq 2) "오류 판정: $($s | ConvertTo-Json -Compress)"
    # 시작 실패: Vulkan 로더 없음·장치 없음 (시작 전 'Runtime error' 한 줄만으로는 아직 실패 아님 — 도구가 메모리를 줄여 다시 시도)
    Assert (Get-MemtestStatus "x${nl}${nl}memtest_vulkan: early exit during init: The library failed to load${nl}").InitFailed '로더 없음'
    $s = Get-MemtestStatus "Runtime error: No device at given index${nl}Using in-process testing method${nl}"
    Assert (-not $s.InitFailed -and -not $s.Aborted) '다시 시도 중이면 아직 실패 아님'
    $s = Get-MemtestStatus "Runtime error: No device at given index${nl}${nl}memtest_vulkan: INIT OR FIRST testing failed due to runtime error${nl}"
    Assert ($s.InitFailed -and -not $s.Aborted) '장치 없음 = 시작 실패'
    # 중간 종료: 시작 뒤 장치 끊김·검사 프로세스 비정상 종료 (예전 판은 'early exit during init' 을 시작 실패로 읽었음)
    $s = Get-MemtestStatus ($start + $it1 + "Runtime error: ERROR_DEVICE_LOST while getting () in context wait_for_fences${nl}Seems child exited for no reason, code 69${nl}${nl}memtest_vulkan: First test passed, but THEN runtime error occured${nl}")
    Assert ($s.Aborted -and $s.DeviceLost -and -not $s.InitFailed -and -not $s.Passed) "장치 끊김 중간 종료: $($s | ConvertTo-Json -Compress)"
    $s = Get-MemtestStatus ($start + $it1 + "Unexpected code 101${nl}Destroying vk instance...${nl}${nl}memtest_vulkan: early exit during init: Exit code of test process can't be interpreted${nl}")
    Assert ($s.Aborted -and -not $s.InitFailed) '검사 프로세스 비정상 종료 = 중간 종료'
    Assert (-not (Get-MemtestStatus ($start + $it1 + "${nl}memtest_vulkan: no any errors, testing PASSed.${nl}")).Passed) '부모의 종료 판정(PASSed.)은 표준 5분 테스트 통과 아님'
    Assert ((Get-MemtestStatus ($start + $it1 + "${nl}memtest_vulkan: no any errors, testing PASSed.${nl}")).Aborted) '판정 전에 끝나면 중간 종료'
    Assert (Get-MemtestStatus "Testing 1: Bus=0x01:00 DevId=0x2504   12GB NVIDIA${nl}").Testing '예전 판(0.4.1 이하) 시작 줄'
    Assert-Eq (Get-MemtestStatus '').Errors 0 '빈 출력'; Assert (-not (Get-MemtestStatus $null).Passed) 'null'
    # 파일 읽기 (표준 출력 + .err, 쓰는 중인 파일)
    $lg = Join-Path $OutDir 'gpu18.log'
    [IO.File]::WriteAllText($lg, $start + $it1); [IO.File]::WriteAllText($lg + '.err', "Runtime error: ERROR_DEVICE_LOST while getting () in context wait_for_fences${nl}")
    $g = Get-GpuLoadStatus $lg; Assert ($g.Testing -and $g.DeviceLost -and $g.DevId -eq '2504') "파일: $($g | ConvertTo-Json -Compress)"
    # 검사 장치: 그래픽카드가 있는데 내장 그래픽·소프트웨어 장치를 검사하면 $false (Vulkan 이 그래픽카드를 못 볼 때)
    $pc = @('PCI\VEN_10DE&DEV_2504&SUBSYS_397D1462&REV_A1\4&1', 'PCI\VEN_8086&DEV_4680&SUBSYS_7D251462&REV_0C\3&11583659&0&10')
    Assert (Test-VramDeviceMatch '2504' 'NVIDIA GeForce RTX 3060' $pc) '그래픽카드 검사'
    Assert (-not (Test-VramDeviceMatch '4680' 'Intel(R) UHD Graphics 770' $pc)) '내장 그래픽만 검사'
    Assert (-not (Test-VramDeviceMatch '0000' 'Microsoft Direct3D12 (NVIDIA GeForce RTX 3060)' $pc)) '소프트웨어 장치(Direct3D12)'
    Assert (Test-VramDeviceMatch '4680' 'Intel(R) UHD Graphics 770' @($pc[1])) '내장 그래픽만 있는 PC 는 내장 그래픽 검사가 맞음'
    Assert ((Test-VramDeviceMatch '9999' 'Unknown' $pc) -and (Test-VramDeviceMatch '4680' 'x' @()) -and (Test-VramDeviceMatch '4680' 'x' $null)) '모르는 장치·목록 없음은 넘겨짚지 않음'
    $amd = @('PCI\VEN_1002&DEV_744C&SUBSYS_1\1', 'PCI\VEN_1002&DEV_164E&SUBSYS_2\2')
    Assert ((Test-VramDeviceMatch '744C' 'AMD Radeon RX 7900 XTX' $amd) -and -not (Test-VramDeviceMatch '164E' 'AMD Radeon(TM) Graphics' $amd)) 'AMD 그래픽카드 + AMD 내장 그래픽'
    Assert (Test-VramDeviceMatch '4680' 'x' @('PCI\VEN_8086&DEV_4680&SUBSYS_2\2', 'PCI\VEN_1414&DEV_008E\1')) '가상 그래픽은 그래픽카드 아님'
    # 도구 끝내기: 부모를 먼저 끝내고 memtest 자식 프로세스도 끝냄 (부모만 끝내면 자식이 GPU 를 계속 돌림), 콘솔 창 프로세스는 건드리지 않음
    $script:Killed = New-Object System.Collections.ArrayList
    $fake = [pscustomobject]@{ Id = 4242; HasExited = $false }
    $fake | Add-Member -MemberType ScriptMethod -Name Kill -Value { [void]$script:Killed.Add("parent $($this.Id)"); $this.HasExited = $true }
    function Get-CimInstance { param([string]$ClassName, [string]$Filter, $ErrorAction) if ($Filter -match 'ParentProcessId=4242') { @([pscustomobject]@{ Name = 'memtest_vulkan-v0.5.0.exe'; ProcessId = 5151 }, [pscustomobject]@{ Name = 'conhost.exe'; ProcessId = 6161 }) } }
    function Stop-Process { param([int]$Id, [switch]$Force, $ErrorAction) [void]$script:Killed.Add("child $Id") }
    Stop-GpuLoad $fake
    Assert-Eq ($script:Killed -join ',') 'parent 4242,child 5151' '부모 먼저, memtest 자식만'
    $script:Killed.Clear(); Stop-GpuLoad $fake
    Assert-Eq ($script:Killed -join ',') 'child 5151' '부모가 이미 끝났어도 남은 자식은 끝냄'
    Stop-GpuLoad $null
    Assert ((Test-GpuLoadExited $fake) -and -not (Test-GpuLoadExited $null)) '끝남 확인'
}
It 'VRAM 검사 무결성 (리뷰 반영): 장치 끊김 뒤 꺼짐은 그래픽카드 근거 유지, 그래픽카드가 아닌 장치의 검사 오류는 시스템 RAM 쪽, 서버 관리 칩은 그래픽카드 아님, 끝내는 사이 새로 뜬 검사 프로세스도 끝냄, 실제 기록기·감시 연결 (영어)' {
    # 1) 'GPULOST ; GPUSTOP' 뒤 40줄 넘게 지나 꺼짐 — 대기로 바꾸지 않고 그래픽카드 탓 (GPU 단독·전체 부하 단계 모두)
    $g = (Rep 3 @('cpu', 100, 98, 60, 0, 30, '', 0, '')) + (Rep 50 @('gpu', 5, 100, 70, 99, 250, '', 0, ''))
    $l1 = @($g); $l1[3] = @('gpu', 5, 100, 70, 99, 250, '', 0, 'GPUSTART'); $l1[10] = @('gpu', 5, 100, 70, 0, 20, '', 0, 'GPULOST ; GPUSTOP')
    $a1 = Read-BlackboxAnalysis (New-Bb2File 'v18r1.csv' $l1)
    Assert ($a1.Abrupt -and $a1.Cause -eq 'GPU_HW' -and $a1.Title -eq '블랙박스: 그래픽카드 연결 끊김 뒤 꺼짐 (그래픽카드·보조전원 의심)') "GPU 단계: $($a1.Cause) $($a1.Title)"
    $f = (Rep 3 @('gpu', 5, 100, 70, 99, 250, '', 0, '')) + (Rep 50 @('full', 100, 98, 70, 99, 300, '', 0, ''))
    $l2 = @($f); $l2[0] = @('gpu', 5, 100, 70, 99, 250, '', 0, 'GPUSTART'); $l2[5] = @('full', 100, 98, 70, 0, 100, '', 0, 'GPULOST ; GPUSTOP')
    $a2 = Read-BlackboxAnalysis (New-Bb2File 'v18r2.csv' $l2)
    Assert ($a2.Cause -eq 'GPU_HW' -and $a2.Title -match '그래픽카드 연결 끊김 뒤 꺼짐') "전체 부하 단계: $($a2.Cause) $($a2.Title)"
    $l3 = @($g); $l3[3] = @('gpu', 5, 100, 70, 99, 250, '', 0, 'GPUSTART'); $l3[10] = @('gpu', 5, 100, 40, 0, 20, '', 0, 'GPUSTOP')
    Assert ((Read-BlackboxAnalysis (New-Bb2File 'v18r3.csv' $l3)).Title -match '대기') '끊김 없이 일찍 끝난 것은 그대로 대기와 같음'
    # 2) 그래픽카드가 아닌 장치(VRAMDEV)를 검사하다 나온 오류 — 그래픽카드 A/S 가 아니라 시스템 RAM 쪽 (정상 종료·꺼짐 모두), 장치 끊김만이면 원인 없는 경고
    $v = Rep 40 @('gpu', 5, 100, 60, 99, 250, '', 0, '')
    $v1 = @($v); $v1[0] = @('gpu', 5, 100, 60, 99, 250, '', 0, 'GPUSTART ; VRAMDEV'); for ($i = 30; $i -lt 40; $i++) { $v1[$i] = @('gpu', 5, 100, 60, 99, 250, '', 0, '', 2) }; $v1[30] = @('gpu', 5, 100, 60, 99, 250, '', 0, 'VRAMERR', 2)
    $b1 = Read-BlackboxAnalysis (New-Bb2File 'v18r4.csv' $v1 -Stop)
    Assert ($b1.Level -eq 'bad' -and $b1.Cause -eq 'RAM' -and $b1.Title -eq '블랙박스: 내장 그래픽 메모리 검사에서 오류 2 건 (시스템 RAM 의심)' -and $b1.Detail -notmatch 'A/S' -and $b1.Detail -match '내장 그래픽이 쓰는 시스템 RAM') "VRAMDEV 오류: $($b1.Cause) $($b1.Title) / $($b1.Detail)"
    $b2 = Read-BlackboxAnalysis (New-Bb2File 'v18r5.csv' $v1)
    Assert ($b2.Abrupt -and $b2.Cause -eq 'RAM' -and $b2.Title -eq '블랙박스: 내장 그래픽 메모리 검사 오류 2 건 뒤 꺼짐 (시스템 RAM 의심)') "VRAMDEV 오류 뒤 꺼짐: $($b2.Cause) $($b2.Title)"
    $v3 = @($v); $v3[0] = @('gpu', 5, 100, 60, 99, 250, '', 0, 'GPUSTART ; VRAMDEV'); $v3[30] = @('gpu', 5, 100, 60, 99, 250, '', 0, 'VRAMERR')
    $b3 = Read-BlackboxAnalysis (New-Bb2File 'v18r6.csv' $v3 -Stop); Assert ($b3.Cause -eq 'RAM' -and $b3.Title -eq '블랙박스: 내장 그래픽 메모리 검사에서 오류 발견 (시스템 RAM 의심)') "판정 줄만: $($b3.Title)"
    $v4 = @($v); $v4[0] = @('gpu', 5, 100, 60, 99, 250, '', 0, 'GPUSTART ; VRAMDEV'); $v4[20] = @('gpu', 5, 100, 60, 0, 20, '', 0, 'GPULOST ; GPUSTOP')
    $b4 = Read-BlackboxAnalysis (New-Bb2File 'v18r7.csv' $v4 -Stop)
    Assert ($b4.Level -eq 'warn' -and $b4.Cause -ne 'GPU_HW' -and (@($b4.Notes) -join ' ') -match '검사하던 장치 연결 끊김') "VRAMDEV 장치 끊김: $($b4.Level) $($b4.Cause) $($b4.Title)"
    $c1 = @($v); $c1[0] = @('gpu', 5, 100, 60, 99, 250, '', 0, 'GPUSTART'); for ($i = 30; $i -lt 40; $i++) { $c1[$i] = @('gpu', 5, 100, 60, 99, 250, '', 0, '', 2) }
    Assert-Eq (Read-BlackboxAnalysis (New-Bb2File 'v18r8.csv' $c1 -Stop)).Cause 'GPU_HW' '그래픽카드를 검사한 오류는 그대로 그래픽카드'
    # 3) 서버 관리 칩(ASPEED·Matrox)은 Vulkan 이 없어 그래픽카드 아님 — 내장 그래픽 검사가 맞음
    Assert (Test-VramDeviceMatch '4680' 'Intel(R) UHD Graphics 770' @('PCI\VEN_1A03&DEV_2000&SUBSYS_1\1', 'PCI\VEN_8086&DEV_4680&SUBSYS_2\2')) 'ASPEED + 내장 그래픽'
    Assert (Test-VramDeviceMatch '164E' 'AMD Radeon(TM) Graphics' @('PCI\VEN_102B&DEV_0536&SUBSYS_1\1', 'PCI\VEN_1002&DEV_164E&SUBSYS_2\2')) 'Matrox + AMD 내장 그래픽'
    Assert (-not (Test-VramDeviceMatch '4680' 'Intel(R) UHD Graphics 770' @('PCI\VEN_1A03&DEV_2000&SUBSYS_1\1', 'PCI\VEN_10DE&DEV_2504&SUBSYS_3\3', 'PCI\VEN_8086&DEV_4680&SUBSYS_2\2'))) '그래픽카드도 있으면 여전히 다른 장치 검사'
    # 4) 끝내기: 첫 목록 뒤에 부모가 새로 띄운 검사 프로세스도 끝냄 (부모 → 기다림 → 자식)
    $script:Killed = New-Object System.Collections.ArrayList; $script:CimCalls = 0
    $fake = [pscustomobject]@{ Id = 4343; HasExited = $false }
    $fake | Add-Member -MemberType ScriptMethod -Name Kill -Value { [void]$script:Killed.Add("parent $($this.Id)"); $this.HasExited = $true }
    $fake | Add-Member -MemberType ScriptMethod -Name WaitForExit -Value { param($ms) [void]$script:Killed.Add('wait'); $true }
    function Get-CimInstance { param([string]$ClassName, [string]$Filter, $ErrorAction) $script:CimCalls++; if ($script:CimCalls -gt 1 -and $Filter -match 'ParentProcessId=4343') { @([pscustomobject]@{ Name = 'memtest_vulkan-v0.5.0.exe'; ProcessId = 7171 }) } }
    function Stop-Process { param([int]$Id, [switch]$Force, $ErrorAction) [void]$script:Killed.Add("child $Id") }
    Stop-GpuLoad $fake
    Assert-Eq ($script:Killed -join ',') 'parent 4343,wait,child 7171' '끝내는 사이 새로 뜬 검사 프로세스도'
    # 5) 실제 기록기: 그래픽 장치 목록·도구 출력 파일을 넘기면 다른 장치 검사(VRAMDEV)·판정(VRAMERR)·오류 수를 기록
    $log = Join-Path $OutDir ('memtest_' + [guid]::NewGuid().ToString('N') + '.log')
    [IO.File]::WriteAllText($log, "Standard 5-minute test of 1: Bus=0x00:02 DevId=0x4680   16GB Intel(R) UHD Graphics 770`r`n      1 iteration. Passed  0.0391 seconds  written:    0.5GB 202.6GB/sec        checked:    1.0GB 186.0GB/sec`r`nError found. Mode NEXT_RE_READ, total errors 0x1 out of 0x10000000 (0.00000037%)`r`nStandard 5-minute test fail - ERRORS FOUND`r`n")
    $job = Start-Blackbox -Dir (Join-Path $OutDir ('bbw_' + [guid]::NewGuid().ToString('N'))) -IntervalSec 0.1 -NoEvents
    try {
        $job.Sync.VideoIds = @('PCI\VEN_10DE&DEV_2504&SUBSYS_1\1', 'PCI\VEN_8086&DEV_4680&SUBSYS_2\2'); $job.Sync.GpuLog = $log
        $sw = [Diagnostics.Stopwatch]::StartNew(); while ($job.Sync.GpuSeen -notmatch 'VRAMERR' -and $sw.Elapsed.TotalSeconds -lt 30) { Start-Sleep -Milliseconds 100 }
        $sw.Restart(); $r0 = $job.Sync.Rows; while ($job.Sync.Rows -le $r0 + 1 -and $sw.Elapsed.TotalSeconds -lt 10) { Start-Sleep -Milliseconds 100 }
    } finally { Stop-Blackbox $job }
    $w = Read-BlackboxAnalysis $job.Path
    Assert ($w.Events.ContainsKey('VRAMDEV') -and $w.Events.ContainsKey('VRAMERR') -and $w.GpuTestErrors -eq 1) "기록기 연결: $(@($w.Events.Keys) -join ',') / 오류 $($w.GpuTestErrors)"
    Assert ($w.Cause -eq 'RAM' -and $w.Title -match '내장 그래픽 메모리 검사') "기록기 판정: $($w.Cause) $($w.Title)"
    # 6) 화면 연결: 도구를 띄우기 전에 그래픽 장치 목록, 실패한 뒤 다시 띄우지 않음, 감시는 시작 뒤 끝남 = GPUSTOP·시작 전 = GPUFAIL
    $src = [IO.File]::ReadAllText((Join-Path $root 'PCCheck.ps1'))
    $sl = [regex]::Match($src, '\$setLoad = \{[\s\S]*?Start-GpuLoad -LogPath \$gl').Value
    Assert ($sl.Contains('Sync.VideoIds = @(Get-VideoControllerIds)') -and $sl.Contains('-not $st.GpuFailed')) "도구 시작 연결: $sl"
    $wd = [regex]::Match($src, 'if \(\$st\.Gpu -and \(Test-GpuLoadExited \$st\.Gpu\)\) \{[\s\S]*?\n\s*\}').Value
    Assert ($wd.Contains('$gk = $(if ($gs.Testing) { ''GPUSTOP'' } else { ''GPUFAIL'' })') -and $wd.Contains('Add-BlackboxEvent $sy $gk') -and $wd.Contains('$st.GpuFailed = $true') -and $wd.Contains('Stop-GpuLoad $st.Gpu')) "감시 연결: $wd"
    # 5-2) 실제 기록기, 그래픽카드를 검사한 경우: 다른 장치 아님(VRAMDEV 없음), 판정 PASSed 뒤 장치 끊김·중간 종료 — 사건은 한 번씩만
    $log2 = Join-Path $OutDir ('memtest_' + [guid]::NewGuid().ToString('N') + '.log')
    [IO.File]::WriteAllText($log2, "Standard 5-minute test of 1: Bus=0x01:00 DevId=0x2504   12GB NVIDIA GeForce RTX 3060`r`n      1 iteration. Passed  0.0391 seconds  written:    0.5GB 202.6GB/sec        checked:    1.0GB 186.0GB/sec`r`nStandard 5-minute test PASSed! Just press Ctrl+C unless you plan long test run.`r`nRuntime error: ERROR_DEVICE_LOST`r`nmemtest_vulkan: First test passed, but THEN runtime error occured`r`n")
    $job2 = Start-Blackbox -Dir (Join-Path $OutDir ('bbw_' + [guid]::NewGuid().ToString('N'))) -IntervalSec 0.1 -NoEvents
    try {
        $job2.Sync.VideoIds = @('PCI\VEN_10DE&DEV_2504&SUBSYS_1\1', 'PCI\VEN_8086&DEV_4680&SUBSYS_2\2'); $job2.Sync.GpuLog = $log2
        $sw = [Diagnostics.Stopwatch]::StartNew(); while ($job2.Sync.GpuSeen -notmatch 'GPUSTOP' -and $sw.Elapsed.TotalSeconds -lt 30) { Start-Sleep -Milliseconds 100 }
        $sw.Restart(); $r0 = $job2.Sync.Rows; while ($job2.Sync.Rows -le $r0 + 6 -and $sw.Elapsed.TotalSeconds -lt 10) { Start-Sleep -Milliseconds 100 }
    } finally { Stop-Blackbox $job2 }
    $csv2 = [IO.File]::ReadAllText($job2.Path)
    foreach ($k in 'VRAMPASS', 'GPULOST', 'GPUSTOP') { Assert-Eq ([regex]::Matches($csv2, "\b$k\b").Count) 1 "기록기 $k 한 번" }
    foreach ($k in 'VRAMDEV', 'VRAMERR', 'GPUFAIL') { Assert-Eq ([regex]::Matches($csv2, "\b$k\b").Count) 0 "기록기 $k 없음" }
    # 6-2) 도구 시작 순서: 장치 목록 → 출력 파일 → 도구 시작 → 시작에 성공했을 때만 GPUSTART
    $sg = [regex]::Match($src, '\$setLoad = \{[\s\S]*?\n\s*catch \{').Value
    $iv = $sg.IndexOf('Sync.VideoIds = @(Get-VideoControllerIds)'); $il = $sg.IndexOf('Sync.GpuLog = $gl'); $is = $sg.IndexOf('$st.Gpu = Start-GpuLoad -LogPath $gl')
    $ig = $sg.IndexOf('if ($st.Box -and $st.Gpu -and $st.Box.Sync.GpuSeen -notmatch ''GPUSTART'') { Add-BlackboxEvent $st.Box.Sync ''GPUSTART''')
    Assert ($iv -ge 0 -and $iv -lt $il -and $il -lt $is -and $is -lt $ig) "도구 시작 순서: $iv $il $is $ig"
    # 7) 권장 방법 대비 (1시간 채운 긴 계획): 다른 장치 검사·도구 중간 종료면 전체 부하 미달, 판정을 본 뒤 끝난 VRAM 검사는 충족으로 두고 '도구 중간 종료' 표시
    $vr = { param($a) @(Get-RecommendationCheck $a) | Where-Object { $_.Test -eq 'VRAM 검사' } }
    $fr = { param($a) @(Get-RecommendationCheck $a) | Where-Object { $_.Test -match '전체 부하' } }
    $long = @([ordered]@{ Key = 'gpu'; Rows = 900 }, [ordered]@{ Key = 'full'; Rows = 3600 }, [ordered]@{ Key = 'pulse'; Rows = 600 })
    $p0 = [ordered]@{ Stages = $long; Events = @{ GPUSTART = 1; VRAMPASS = 1 } }
    Assert ((& $fr $p0).Ok -and (& $vr $p0).Ok) "정상 긴 계획은 충족: $((& $fr $p0).Got) / $((& $vr $p0).Got)"
    $p1 = [ordered]@{ Stages = $long; Events = @{ GPUSTART = 1; VRAMPASS = 1; VRAMDEV = 1 } }
    Assert (-not (& $fr $p1).Ok -and (& $fr $p1).Got -match 'GPU 미시험' -and -not (& $vr $p1).Ok) "다른 장치 검사: $((& $fr $p1).Got)"
    $p2 = [ordered]@{ Stages = $long; Events = @{ GPUSTART = 1; VRAMPASS = 1; GPUSTOP = 1 } }
    Assert (-not (& $fr $p2).Ok -and (& $fr $p2).Got -match 'GPU 도구 중간 종료') "전체 부하 도구 중간 종료: $((& $fr $p2).Got)"
    Assert ((& $vr $p2).Ok -and (& $vr $p2).Got -match 'PASSed · 도구 중간 종료') "판정 뒤 끝난 VRAM 은 충족: $((& $vr $p2).Got)"
    $p3 = [ordered]@{ Stages = $long; Events = @{ GPUSTART = 1; GPUSTOP = 1 } }
    Assert (-not (& $vr $p3).Ok -and (& $vr $p3).Got -match '도구 중간 종료') "판정 전에 끝나면 VRAM 미달: $((& $vr $p3).Got)"
    $old = $script:UiLang; $script:UiLang = 'en'
    try {
        foreach ($x in $a1, $a2, $b1, $b2, $b3, $b4, $w) { $t = Tr "$($x.Title) $($x.Detail)"; Assert ($t -notmatch '[가-힣]') "영어: $t" }
        Assert-Eq (Tr $a1.Title) 'Black box: shut off after the graphics card dropped off (graphics card or its power cables suspected)' '영어 제목'
        foreach ($x in $p1, $p2, $p3) { foreach ($r in @(Get-RecommendationCheck $x)) { foreach ($v in $r.Test, $r.Need, $r.Got, $r.Result) { $u = Tr $v; Assert ($u -notmatch '[가-힣]') "영어 표: $u" } } }
    } finally { $script:UiLang = $old }
}
It 'VRAM 검사 무결성: 새 형식 기록은 표준 5분 테스트 판정을 봐야 권장 충족, 중간 종료·다른 장치 검사는 미달·전 단계 통과 아님, 예전 기록은 시간 기준 (JSON·영어)' {
    $all = { param($ev) $r = @(); foreach ($k in 'idle', 'cpu', 'ram', 'gpu', 'full', 'pulse') { $r += (Rep 40 @($k, 100, 98, 60, 99, 250, '', 0, '')) }; foreach ($k in $ev.Keys) { $r[$k] = @($r[$k][0], 100, 98, 60, 99, 250, '', 0, $ev[$k]) }; , $r }
    $vr = { param($a) @(Get-RecommendationCheck $a) | Where-Object { $_.Test -eq 'VRAM 검사' } }
    $fr = { param($a) @(Get-RecommendationCheck $a) | Where-Object { $_.Test -match '전체 부하' } }
    # 새 형식(GPUSTART) + 판정 PASSed → 통과·충족
    $a = Read-BlackboxAnalysis (New-Bb2File 'v18a.csv' (& $all @{ 120 = 'GPUSTART'; 150 = 'VRAMPASS' }) -Stop)
    Assert ($a.Level -eq 'ok' -and $a.Title -match '전 단계 통과' -and $a.VramPassed -and $a.VramVerdict) "PASSed: $($a.Title)"
    Assert ((& $vr $a).Ok -and (& $vr $a).Got -match 'PASSed$') "VRAM 충족: $((& $vr $a).Got)"
    Assert (-not ($a.Detail -match 'GPUSTART|VRAMPASS')) '진행 표시는 오류 아님'
    # 새 형식 + 판정 없음(시간만 채움) → 미달 '표준 5분 테스트 미완료' (빠른 테스트처럼)
    $b = Read-BlackboxAnalysis (New-Bb2File 'v18b.csv' (& $all @{ 120 = 'GPUSTART' }) -Stop)
    Assert ($b.Level -eq 'ok' -and -not $b.VramPassed -and -not $b.VramVerdict) "판정 없음: $($b.Title)"
    $row = & $vr $b; Assert (-not $row.Ok -and $row.Got -match '표준 5분 테스트 미완료') "판정 없음은 미달: $($row.Got)"
    # 새 형식 + ERRORS FOUND → VRAM 불량, 권장 방법은 채움
    $c = Read-BlackboxAnalysis (New-Bb2File 'v18c.csv' (& $all @{ 120 = 'GPUSTART'; 150 = 'VRAMERR' }) -Stop)
    Assert ($c.Level -eq 'bad' -and $c.Cause -eq 'GPU_HW' -and $c.Title -eq '블랙박스: VRAM 검사에서 오류 발견 (ERRORS FOUND)') "ERRORS FOUND: $($c.Title)"
    Assert ((& $vr $c).Ok -and (& $vr $c).Got -match 'ERRORS FOUND') '판정을 봤으면 권장 방법은 충족'
    $c2 = Read-BlackboxAnalysis (New-Bb2File 'v18c2.csv' ((& $all @{ 120 = 'GPUSTART'; 150 = 'VRAMERR' }) | ForEach-Object { , (@($_) + @(3)) }) -Stop)
    Assert-Eq $c2.Title '블랙박스: VRAM 검사에서 오류 3 건' '오류 수가 있으면 수로'
    $c3 = Read-BlackboxAnalysis (New-Bb2File 'v18c3.csv' (& $all @{ 120 = 'GPUSTART'; 150 = 'GPULOST' }) -Stop)
    Assert-Eq $c3.Title '블랙박스: VRAM 검사 중 그래픽카드 연결 끊김 (ERROR_DEVICE_LOST)' "장치 끊김만: $($c3.Title)"
    # 도구 중간 종료 → 전 단계 통과 아님(일부 단계 확인 못 함), VRAM·전체 부하 미달
    $d = Read-BlackboxAnalysis (New-Bb2File 'v18d.csv' (& $all @{ 120 = 'GPUSTART'; 130 = 'GPUSTOP' }) -Stop)
    Assert ($d.Level -eq 'warn' -and $d.Title -match '일부 단계를 확인하지 못함' -and $d.Detail -match 'VRAM 검사 도구가 테스트 중에 끝나') "중간 종료: $($d.Title) / $($d.Detail)"
    Assert (-not (& $vr $d).Ok -and (& $vr $d).Got -match '도구 중간 종료' -and (& $vr $d).Got -notmatch '미완료') "VRAM 미달: $((& $vr $d).Got)"
    Assert ((& $fr $d).Got -match 'GPU 도구 중간 종료') "전체 부하 표시: $((& $fr $d).Got)"
    # 그래픽카드가 아닌 장치를 검사 → 판정을 봤어도 미달, 전체 부하는 GPU 미시험
    $e = Read-BlackboxAnalysis (New-Bb2File 'v18e.csv' (& $all @{ 120 = 'GPUSTART'; 125 = 'VRAMDEV'; 150 = 'VRAMPASS' }) -Stop)
    Assert ($e.Level -eq 'warn' -and $e.Title -notmatch '전 단계 통과' -and $e.Detail -match '내장 그래픽') "다른 장치: $($e.Title)"
    Assert (-not (& $vr $e).Ok -and (& $vr $e).Got -match '그래픽카드가 아닌 장치를 검사') "VRAM 미달: $((& $vr $e).Got)"
    Assert (-not (& $fr $e).Ok -and (& $fr $e).Got -match 'GPU 미시험') "전체 부하 GPU 미시험: $((& $fr $e).Got)"
    # 예전 기록(GPUSTART 없음): VRAMPASS 는 믿지 않고 시간 기준 (6분 이상 + 시작 실패 없음)
    $o = Read-BlackboxAnalysis (New-Bb2File 'v18o.csv' (& $all @{ 121 = 'VRAMPASS' }) -Stop)
    Assert (-not $o.VramPassed) '예전 VRAMPASS 는 통과로 보지 않음'
    $an = [ordered]@{ Stages = @([ordered]@{ Key = 'gpu'; Rows = 420 }); VramPassed = $true; Events = @{ VRAMPASS = 1 } }
    Assert ((& $vr $an).Ok -and (& $vr $an).Got -notmatch 'PASSed') "예전 기록 7분은 시간으로 충족: $((& $vr $an).Got)"
    $an.Stages = @([ordered]@{ Key = 'gpu'; Rows = 120 })
    Assert (-not (& $vr $an).Ok) '예전 기록 2분은 VRAMPASS 가 있어도 미달'
    $i = 0; foreach ($x in @($a, $b, $d, $e)) { $i++; $j = ConvertTo-Json -InputObject $x -Depth 6 | ConvertFrom-Json; Assert-Eq (& $vr $j).Ok (& $vr $x).Ok "JSON 으로 다시 읽어도 ($i)"; Assert-Eq (& $vr $j).Got (& $vr $x).Got "JSON 표시 ($i)" }
    # 꺼짐: 도구가 일찍 끝난 뒤 GPU 단독 단계에서 꺼지면 GPU 탓이 아님, 꺼지기 직전에 끝났으면 그대로 GPU 단독
    $g = (Rep 3 @('cpu', 100, 98, 60, 0, 30, '', 0, '')) + (Rep 40 @('gpu', 5, 100, 70, 99, 250, '', 0, ''))
    $g1 = @($g); $g1[3] = @('gpu', 5, 100, 70, 99, 250, '', 0, 'GPUSTART'); $g1[5] = @('gpu', 5, 100, 40, 0, 20, '', 0, 'GPUSTOP')
    Assert ((Read-BlackboxAnalysis (New-Bb2File 'v18g1.csv' $g1)).Title -match '대기') '일찍 끝났으면 대기와 같음'
    $g2 = @($g); $g2[3] = @('gpu', 5, 100, 70, 99, 250, '', 0, 'GPUSTART'); $g2[40] = @('gpu', 5, 100, 70, 99, 250, '', 0, 'GPUSTOP ; GPULOST')
    $x2 = Read-BlackboxAnalysis (New-Bb2File 'v18g2.csv' $g2); Assert ($x2.Cause -eq 'GPU_HW' -and $x2.Title -notmatch '대기') "꺼지기 직전에 끝났으면 GPU 탓 그대로 (장치 끊김이면 끊김 뒤 꺼짐): $($x2.Title)"
    $g3 = @($g); $g3[3] = @('gpu', 5, 100, 70, 99, 250, '', 0, 'GPUSTART ; VRAMDEV')
    Assert ((Read-BlackboxAnalysis (New-Bb2File 'v18g3.csv' $g3)).Title -match '대기') '그래픽카드가 아닌 장치를 검사했으면 GPU 탓 아님'
    # 영어
    $old = $script:UiLang; $script:UiLang = 'en'
    try {
        foreach ($x in $a, $b, $c, $c3, $d, $e) {
            $t = Tr "$($x.Title) $($x.Detail)"; Assert ($t -notmatch '[가-힣]') "영어: $t"
            foreach ($r in @(Get-RecommendationCheck $x)) { foreach ($v in $r.Test, $r.Need, $r.Got, $r.Result) { $t = Tr $v; Assert ($t -notmatch '[가-힣]') "영어 표: $t" } }
            foreach ($t in @((Tr (Get-RecommendationCheckText $x)), (Tr (Get-RecommendationCheckHtml $x)))) { Assert ($t -notmatch '[가-힣]') "영어 안내: $t" }
        }
        Assert ((Tr (& $vr $b).Got) -match 'standard 5-minute test not finished') '영어 미완료'
    } finally { $script:UiLang = $old }
}
It '수리 후 전 단계 통과 기록이 더 새로우면 이전 실패는 참고로만 (점수 감점 없음)' {
    $bad = Read-BlackboxAnalysis (New-Bb2File 'h1.csv' (Rep 4 @('full', 100, 97, 70, 99, 280, '', 0, '')))
    $all = @(); foreach ($k in 'idle', 'cpu', 'ram', 'gpu', 'full', 'pulse') { $all += (Rep 2 @($k, 100, 98, 60, 99, 250, '', 0, '')) }
    $ok = Read-BlackboxAnalysis (New-Bb2File 'h2.csv' $all -Stop)
    $ok.Start = '2026-11-15T10:00:00'; $ok.End = '2026-11-15T10:40:00'   # 실패(11-14) 다음 날 통과
    $dx = Get-Diagnosis -Data (New-Scenario @{ Blackbox = @($bad, $ok) })
    Assert (-not (@($dx.Causes) | Where-Object { $_.Key -eq 'PSU' })) '파워 감점 없음'
    Assert (@($dx.Findings) | Where-Object { $_.Title -match '이후 테스트 통과' }) '해결 표시'
    $dx2 = Get-Diagnosis -Data (New-Scenario @{ Blackbox = @($bad) })
    Assert-Eq (Top $dx2) 'PSU' '통과 기록 없으면 그대로 파워'
    $script:UiLang = 'en'; try { Assert ((Tr "$($bad.Title) (이후 테스트 통과)") -notmatch '[가-힣]') '영어' } finally { $script:UiLang = 'ko' }
}
It 'GPU 도구 미실행 상태의 단계에서 꺼지면 실제 부하 기준으로 판정' {
    $r1 = @(,@('gpu', 5, 100, 40, 0, 20, '', 0, 'GPUFAIL')) + (Rep 3 @('gpu', 5, 100, 40, 0, 20, '', 0, ''))
    $a = Read-BlackboxAnalysis (New-Bb2File 'k1.csv' $r1)
    Assert ($a.Title -notmatch 'GPU 단독') 'GPU 탓 아님'; Assert ($a.Title -match '대기') '대기와 같음'
    $r2 = @(,@('full', 100, 97, 40, 0, 20, '', 0, 'GPUFAIL')) + (Rep 3 @('full', 100, 97, 40, 0, 20, '', 0, ''))
    Assert ((Read-BlackboxAnalysis (New-Bb2File 'k2.csv' $r2)).Title -match 'CPU 단독') '전체 → CPU 단독'
    Assert ((Read-BlackboxAnalysis (New-Bb2File 'k3.csv' (Rep 3 @('gpu', 5, 100, 70, 99, 250, '', 0, '')))).Title -match 'GPU 단독') 'GPU 정상 실행이면 그대로'
}
It '직접 설정 모드 기록: 단계 이름이 내부 키(manual) 대신 표시' {
    $a = Read-BlackboxAnalysis (New-Bb2File 'm1.csv' (Rep 3 @('manual', 100, 98, 60, 99, 250, '', 0, '')))
    Assert-Eq @($a.Stages)[0].Name '직접 설정' '이름'; Assert ($a.Detail -match '\[직접 설정 단계\]') '판정 문구'
    $script:UiLang = 'en'; try { Assert ((Tr $a.Detail) -match '\[Manual stage\]') '영어' } finally { $script:UiLang = 'ko' }
}
It '블랙박스 그래프: 요약 계열(최대 300점)·단계 구간·끊긴 지점 표시, JSON 왕복 후에도 그림' {
    $rows = @(); foreach ($k in 'idle', 'cpu', 'ram', 'gpu', 'full') { $rows += (Rep 150 @($k, 90, 98, 65, 90, 230, '', 0, '')) }
    $a = Read-BlackboxAnalysis (New-Bb2File 'ch1.csv' $rows)
    Assert (@($a.Series.Sec).Count -le 300) "점 수 $(@($a.Series.Sec).Count)"
    $svg = Get-BlackboxChartSvg $a
    Assert ($svg -match '<polyline') '선'; Assert ($svg -match '기록 끊김') '끊김 표시'; Assert ($svg -match 'VRAM 단독 부하') '단계 이름'
    $d = New-Scenario @{ Blackbox = @($a) }
    $h = New-HtmlReport -Data (RoundTrip $d) -Dx (Get-Diagnosis -Data (RoundTrip $d))
    Assert ($h -match 'bbc') 'JSON 왕복 보고서에 그래프'
    Assert-Eq (Get-BlackboxChartSvg ([ordered]@{ Series = $null })) '' '계열 없으면 빈 값'
    # 좁은 구간 이름은 줄이거나 생략 (전체 30분 중 10초짜리 구간)
    $narrow = [ordered]@{ Abrupt = $false; Series = [ordered]@{ Sec = @(0, 10, 1800); Temp = @(50, 50, 50); Pow = @(1, 1, 1); Cpu = @(1, 1, 1); Stage = @('pulse', 'idle', 'idle') } }
    Assert ((Get-BlackboxChartSvg $narrow) -notmatch '전력 출렁임') '좁은 구간 이름 생략'
    # 값이 중간 높이로 그려지는지 (정수 Min 함정 회귀 방지): 50°C → 0~100 축의 가운데 근처
    $flat = [ordered]@{ Abrupt = $false; Series = [ordered]@{ Sec = @(0, 60); Temp = @(50, 50); Pow = @(100, 100); Cpu = @(50, 50); Stage = @('cpu', 'cpu') } }
    $m = [regex]::Match((Get-BlackboxChartSvg $flat), "points='34,([\d\.]+) ")
    Assert ($m.Success -and [double]$m.Groups[1].Value -gt 60 -and [double]$m.Groups[1].Value -lt 100) "가운데 높이: $($m.Groups[1].Value)"
}
It '블랙박스 단계별 최고값 표: 꺼진 단계 표시' {
    $rows = (Rep 3 @('cpu', 100, 98, 50, 1, 30, '', 0, '')) + (Rep 3 @('full', 100, 97, 78, 99, 281, '', 0, ''))
    $a = Read-BlackboxAnalysis (New-Bb2File 'st1.csv' $rows)
    $t = Get-BlackboxStageTable $a
    Assert ($t -match '여기서 꺼짐') '꺼진 단계'; Assert ($t -match '281 W') '최고 전력'; Assert ($t -match '통과') '앞 단계 통과'
    Assert-Eq (Get-BlackboxStageTable ([ordered]@{ Stages = @() })) '' '단계 없으면 빈 값'
    $script:UiLang = 'en'; try { Assert ((Tr $t) -notmatch '[가-힣]') "영어: $(Tr $t)" } finally { $script:UiLang = 'ko' }
}
It '과열 보호: 95°C 이상 3회 연속이면 중지, 중간에 내려가면 초기화, 판정은 과열' {
    $st = @{ Hot = 0 }
    Assert (-not (Test-OverheatGuard $st 96)) '1회'; Assert (-not (Test-OverheatGuard $st 97)) '2회'; Assert (Test-OverheatGuard $st 95) '3회 → 중지'
    $st2 = @{ Hot = 0 }; [void](Test-OverheatGuard $st2 96); [void](Test-OverheatGuard $st2 80); [void](Test-OverheatGuard $st2 96)
    Assert (-not (Test-OverheatGuard $st2 $null)) '온도 없음/하강 시 초기화'
    $a = Read-BlackboxAnalysis (New-Bb2File 'oh.csv' ((Rep 3 @('gpu', 5, 100, 96, 99, 250, 'HWTHERM', 0, '')) + @(,@('gpu', 5, 100, 97, 99, 250, '', 0, 'OVERHEAT_STOP'))) -Stop)
    Assert-Eq $a.Level 'bad' '위험'; Assert-Eq $a.Cause 'THERMAL' '과열'; Assert ($a.Title -match '과열 보호') '제목'
    $script:UiLang = 'en'; try { Assert ((Tr "$($a.Title) $($a.Detail)") -notmatch '[가-힣]') "영어: $(Tr $a.Detail)" } finally { $script:UiLang = 'ko' }
}
It 'NVIDIA 감속 원인 해석' {
    Assert-Eq (ConvertFrom-NvThrottle '0x0000000000000004') 'PWRCAP' '전력 제한'
    Assert-Eq (ConvertFrom-NvThrottle '0x88') 'HWSLOW+PBRAKE' '하드웨어'
    Assert-Eq (ConvertFrom-NvThrottle '0x60') 'SWTHERM+HWTHERM' '온도'
    Assert-Eq (ConvertFrom-NvThrottle '[N/A]') '' '없음'
}
It 'Windows 안 RAM 검사: 실제 패턴 쓰기/읽기, 오류 0' {
    Start-RamTest -MB 128
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ((Get-RamTestState).Passes -lt 1 -and $sw.Elapsed.TotalSeconds -lt 120) { Start-Sleep -Milliseconds 200 }
    $during = [GC]::GetTotalMemory($false)
    $st = Get-RamTestState; Stop-RamTest
    $after = [GC]::GetTotalMemory($false)
    Assert ($during - $after -gt 100MB) "중지 후 메모리 반환 ($([int]($during / 1MB)) MB → $([int]($after / 1MB)) MB)"
    Assert ($st.Passes -ge 1) "1회 이상 완료 ($($st.TestedMB) MB)"
    Assert-Eq $st.Errors 0 'RAM 오류 없음'; Assert-Eq $st.RegionMB 128 '영역'; Assert-Eq $st.Threads 1 '128MB 는 1 스레드 (스레드마다 256MB 이상)'
    Assert (-not (Get-RamTestState).Running) '중지됨'
}
It '실제 기록기: 줄 기록 후 중지 표시, CPU 부하 시작/중지' {
    $job = Start-Blackbox -Dir (Join-Path $OutDir 'bb') -IntervalSec 0.3 -NoEvents
    $cpu = Start-CpuStress -Threads 2
    # 첫 기록은 센서 준비(최초 1회 컴파일) 때문에 늦을 수 있으므로 3줄 이상 쌓일 때까지 대기 (최대 30초)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($job.Sync.Rows -lt 3 -and $sw.Elapsed.TotalSeconds -lt 30) { Start-Sleep -Milliseconds 200 }
    Stop-CpuStress $cpu
    Stop-Blackbox $job
    Assert ($null -eq $job.Sync.Error) "오류: $($job.Sync.Error)"
    $lines = @(Get-Content $job.Path)
    Assert ($lines.Count -ge 6) "줄 수 $($lines.Count)"
    Assert ($lines[-1] -match ',STOP$') '중지 표시'
    $a = Read-BlackboxAnalysis $job.Path; Assert (-not $a.Abrupt) '정상 종료'
}
It '기록기: 순간 쓰기 오류는 다시 시도, 계속되면 기록 오류로 표시 (갑자기 꺼짐으로 오판 안 함)' {
    $job = $null; $stopped = $false
    try {
        $job = Start-Blackbox -Dir (Join-Path $OutDir 'bb3') -IntervalSec 0.1 -NoEvents
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while ($job.Sync.Rows -lt 2 -and $sw.Elapsed.TotalSeconds -lt 30) { Start-Sleep -Milliseconds 100 }
        $bad = Join-Path (Join-Path $OutDir 'no_such_dir_x') 'y.csv'
        $job.Sync.Path = $bad
        $sw.Restart(); while (-not $job.Sync.Warn -and $sw.Elapsed.TotalSeconds -lt 10) { Start-Sleep -Milliseconds 50 }
        Assert ([string]$job.Sync.Warn) '순간 오류 감지'
        $job.Sync.Path = $job.Path; $r0 = $job.Sync.Rows
        $sw.Restart(); while ($job.Sync.Rows -le $r0 -and $sw.Elapsed.TotalSeconds -lt 10) { Start-Sleep -Milliseconds 50 }
        Assert ($job.Sync.Rows -gt $r0) '다시 기록 계속'; Assert ($null -eq $job.Sync.Error) '오류로 멈추지 않음'
        $job.Sync.Path = $bad
        $sw.Restart(); while (-not $job.Sync.Done -and $sw.Elapsed.TotalSeconds -lt 30) { Start-Sleep -Milliseconds 100 }
        Assert $job.Sync.Done '계속되는 오류면 중지'; Assert ([string]$job.Sync.Error) '오류 보고'
        Stop-Blackbox $job; $stopped = $true
        $a = Read-BlackboxAnalysis $job.Path
        Assert (-not $a.Abrupt) '전원 차단으로 오판 안 함'; Assert ($a.Events.ContainsKey('LOGERR')) '기록 오류 표시'
        Assert (@($a.Notes) -match '기록 오류').Count '안내'
    } finally { if ($job -and -not $stopped) { Stop-Blackbox $job } }   # Assert 가 실패해도 기록기 실행 공간을 남기지 않음
}
It '화면 → 기록기 사건 전달: 연달아 생겨도, 쓰기 실패해도 잃지 않음' {
    $sy = [hashtable]::Synchronized(@{ Pending = '' })
    Add-BlackboxEvent $sy 'GPUFAIL'; Add-BlackboxEvent $sy 'OVERHEAT_STOP'
    Assert-Eq (Get-BlackboxPending $sy) 'GPUFAIL ; OVERHEAT_STOP' '둘 다 전달'; Assert-Eq $sy.Pending '' '꺼내면 비움'
    # 실제 기록기: 쓰기 실패 중 생긴 사건이 복구 후 기록되는지
    $job = Start-Blackbox -Dir (Join-Path $OutDir 'bb4') -IntervalSec 0.1 -NoEvents
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($job.Sync.Rows -lt 2 -and $sw.Elapsed.TotalSeconds -lt 30) { Start-Sleep -Milliseconds 100 }
    $job.Sync.Path = Join-Path (Join-Path $OutDir 'no_such_dir_z') 'z.csv'
    Add-BlackboxEvent $job.Sync 'OVERHEAT_STOP'
    $sw.Restart(); while (-not $job.Sync.Warn -and $sw.Elapsed.TotalSeconds -lt 10) { Start-Sleep -Milliseconds 50 }
    Start-Sleep -Milliseconds 300
    $job.Sync.Path = $job.Path; $r0 = $job.Sync.Rows
    $sw.Restart(); while ($job.Sync.Rows -le $r0 + 1 -and $sw.Elapsed.TotalSeconds -lt 10) { Start-Sleep -Milliseconds 50 }
    Stop-Blackbox $job
    $a = Read-BlackboxAnalysis $job.Path
    Assert-Eq $a.Events['OVERHEAT_STOP'] 1 '실패 중 사건도 정확히 한 번 기록'
}
It '기록 중 창 닫기: 확인 질문 (기록 중일 때만, 영어 번역)' {
    Assert-Eq (Get-BlackboxCloseQuestion @{ Box = $null }) '' '기록 안 하면 묻지 않음'
    Assert-Eq (Get-BlackboxCloseQuestion $null) '' 'null 안전'
    $q = Get-BlackboxCloseQuestion @{ Box = @{ Sync = @{ Rows = 42 } } }
    Assert ($q -match '42 줄' -and $q -match '닫을까요') '질문'
    $old = $script:UiLang; $script:UiLang = 'en'
    try { $e = Tr $q; Assert ($e -notmatch '[가-힣]') "영어: $e"; Assert ($e -match '42 rows') '줄 수 유지' } finally { $script:UiLang = $old }
}
It 'CPU 부하: 컴파일된 고부하 연산으로 동작, 일시정지(출렁임)·중지' {
    $c = Start-CpuStress -Threads 2
    try {
        Assert $c.Native '컴파일된 부하 사용'
        $sw = [Diagnostics.Stopwatch]::StartNew(); while ($c.Sync.Loops -lt 2 -and $sw.Elapsed.TotalSeconds -lt 20) { Start-Sleep -Milliseconds 50 }
        Assert ($c.Sync.Loops -ge 2) "연산 진행 ($($c.Sync.Loops))"
        $c.Sync.Pause = $true; Start-Sleep -Milliseconds 800; $p0 = $c.Sync.Loops; Start-Sleep -Milliseconds 800
        Assert ($c.Sync.Loops - $p0 -le 2) "일시정지 중 거의 멈춤 ($($c.Sync.Loops - $p0))"
        $c.Sync.Pause = $false; $p1 = $c.Sync.Loops; $sw.Restart(); while ($c.Sync.Loops -le $p1 -and $sw.Elapsed.TotalSeconds -lt 20) { Start-Sleep -Milliseconds 50 }
        Assert ($c.Sync.Loops -gt $p1) '다시 시작'
    } finally { Stop-CpuStress $c }
    $s0 = $c.Sync.Loops; Start-Sleep -Milliseconds 500; Assert-Eq $c.Sync.Loops $s0 '중지 후 멈춤'
}
It '블랙박스 실시간 오류 감시: 정보 이벤트(USB 연결 시 Ntfs 98 등)는 제외' {
    $f = Get-HwEventFilter (Get-Date).AddMinutes(-1)
    Assert ($f.ContainsKey('Level')) '심각도 필터 있음'
    Assert (-not (@($f.Level) -contains 4)) '정보(4) 제외'
    Assert ((@($f.Level) -contains 2) -and (@($f.Level) -contains 1)) '오류·위험 포함'
    Assert (@($f.ProviderName) -contains 'Microsoft-Windows-WHEA-Logger') 'WHEA 감시'
}
It '기록 화면: 쓰기 재시도 중이면 경고 문구 (영어 번역 포함)' {
    Assert-Eq (Get-BlackboxWarnText @{ Warn = '' }) '' '정상이면 없음'
    Assert-Eq (Get-BlackboxWarnText $null) '' 'null 안전'
    $w = Get-BlackboxWarnText @{ Warn = 'IO error' }; Assert ($w -match '다시 시도 중') '경고'
    $old = $script:UiLang; $script:UiLang = 'en'
    try { $e = Tr ("기록 중 · 3 분 · 10 줄" + $w); Assert ($e -notmatch '[가-힣]') "영어: $e"; Assert ($e -match 'retrying') '영문 문구' } finally { $script:UiLang = $old }
}
It '화면 쪽 사건(GPU 도구 실패)이 기록에 남아 GPU 단계 미시험으로 판정' {
    $job = Start-Blackbox -Dir (Join-Path $OutDir 'bb2') -IntervalSec 0.3 -NoEvents
    $job.Sync.Stage = 'gpu'; Add-BlackboxEvent $job.Sync 'GPUFAIL'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($job.Sync.Rows -lt 2 -and $sw.Elapsed.TotalSeconds -lt 30) { Start-Sleep -Milliseconds 200 }
    Stop-Blackbox $job
    $a = Read-BlackboxAnalysis $job.Path
    Assert ($a.Events.ContainsKey('GPUFAIL')) '사건 기록'; Assert ($a.Detail -match 'GPU 단계는 시험되지 않음') '판정 안내'
    Assert-Eq $job.Sync.Pending '' '한 번만 기록'
}

It '지역 설정 무관: 시간·소수 형식 (핀란드어 시간 구분자, 독일어 소수점)' {
    $old = [Threading.Thread]::CurrentThread.CurrentCulture
    try {
        [Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::GetCultureInfo('fi-FI')
        $t = Format-T (Get-Date '2026-11-14T10:20:30')
        Assert-Eq $t '2026-11-14T10:20:30' '시간 형식'
        Assert-Eq (ConvertTo-Date $t).Minute 20 '다시 읽기'
        [Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::GetCultureInfo('de-DE')
        Assert-Eq (ConvertTo-CsvField 72.5) '72.5' '소수점'
        Assert-Eq (ConvertTo-CsvField 'a,b') 'a;b' '쉼표 치환'
        Assert-Eq (ConvertTo-CsvField $null) '' 'null'
        Assert-Eq (ConvertTo-CsvField 3) '3' '정수'
        # 핀란드어 설정 + 영어 보고서: '이후 테스트 통과' 안내 시간도 번역 규칙에 맞아야 함
        [Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::GetCultureInfo('fi-FI')
        $bad = Read-BlackboxAnalysis (New-Bb2File 'fi1.csv' (Rep 4 @('full', 100, 97, 70, 99, 280, '', 0, '')))
        $allF = @(); foreach ($k in 'idle', 'cpu', 'ram', 'gpu', 'full', 'pulse') { $allF += (Rep 2 @($k, 100, 98, 60, 99, 250, '', 0, '')) }
        $ok = Read-BlackboxAnalysis (New-Bb2File 'fi2.csv' $allF -Stop); $ok.End = '2026-11-15T10:40:00'
        $script:UiLang = 'en'
        try { $f = @((Get-Diagnosis -Data (New-Scenario @{ Blackbox = @($bad, $ok) })).Findings | Where-Object { $_.Title -match '이후 테스트 통과' })[0]; Assert ((Tr $f.Detail) -notmatch '[가-힣]') "영어 번역: $(Tr $f.Detail)"; Assert ($f.Detail -match '10:40') '시간 구분자 :' }
        finally { $script:UiLang = 'ko' }
    } finally { [Threading.Thread]::CurrentThread.CurrentCulture = $old }
}

Write-Host "`n[영어]" -ForegroundColor Cyan

It '영어: 2.7.0 에서 추가한 안내(외장 저장장치·HDD 온도·노트북·LPDDR·RAM 미시험)가 보고서·요약 모두 번역됨' {
    $old = $script:UiLang; $script:UiLang = 'en'
    try {
        $d = New-Scenario @{}
        $d.Disks = @([ordered]@{ Name = 'Generic USB'; Media = 'Unspecified'; Bus = 'USB'; SizeGB = 16; Health = 'Unhealthy' }, [ordered]@{ Name = 'WDC'; Media = 'HDD'; Bus = 'SATA'; SizeGB = 2000; Health = 'Healthy'; TempC = 60 })
        $d.Gpus = @([ordered]@{ Name = 'NVIDIA GeForce RTX 4090 Laptop GPU'; Vendor = 'NVIDIA'; VramGB = 16; Driver = '1'; DriverDate = (T 10); Status = 'OK' })
        $d.Dimms = @([ordered]@{ Slot = 'A'; SizeGB = 8; ConfiguredMHz = 4266; RatedMHz = 4266; Maker = 'S'; Part = 'K'; DDR = 'LPDDR4' })
        $stages = @('idle', 'cpu', 'ram', 'gpu', 'full', 'pulse'); $rows = @(); foreach ($st in $stages) { $rows += (Rep 2 @($st, 50, 99, 60, 50, 150, '', 0, '')) }; $rows[4] = @('ram', 50, 99, 60, 50, 150, '', 0, 'RAMFAIL')
        $d.Blackbox = @(Read-BlackboxAnalysis (New-Bb2File 'bb_en27.csv' $rows -Stop))
        $dx = Get-Diagnosis -Data $d
        foreach ($x in (New-HtmlReport -Data $d -Dx $dx), (Get-SummaryText $d $dx)) {
            $ko = @([regex]::Matches($x, '[^<>"]{0,15}[가-힣]+[^<>"]{0,15}') | ForEach-Object { $_.Value })
            Assert-Eq $ko.Count 0 "한글: $($ko -join ' | ')"
        }
        $titles = (@($dx.Findings) | ForEach-Object { Tr $_.Title }) -join ' / '
        Assert ($titles -match 'External storage health problem' -and $titles -match 'HDD temperature high') "제목: $titles"
    } finally { $script:UiLang = $old }
}
It '영어 보고서·요약에 한글이 남지 않음 (모든 시나리오)' {
    $script:UiLang = 'en'
    try {
        $left = @{}
        $all = @($scenarios.Keys | ForEach-Object { New-Scenario $scenarios[$_].Data })
        $x = New-Scenario @{ Shutdowns = @([ordered]@{ T = (T 1); Code = ''; PowerButton = $true; Sleep = $true }); DriverInstalls = @([ordered]@{ T = (T 9); Msg = 'NVIDIA driver' }); GpuEvents = @([ordered]@{ T = (T 8); Source = 'Display'; Id = 4101; Xid = 79; Msg = 'x' }); OcTools = @('MSIAfterburner'); GpuSensors = @([ordered]@{ Index = 0; TempC = 95; FanRPM = 2000 }) }
        $x.System.CrashDump = 0; $x.System.PageFiles = 0; $x.System.IsVM = $true; $x.System.FastStartup = 1; $x.System.CPU = 'Intel(R) Core(TM) i9-14900K'; $x.System.BIOSDate = (T 2000); $x.Meta.IsAdmin = $false
        $x.Devices = @([ordered]@{ Name = 'NVIDIA GeForce RTX 3080'; Class = 'Display'; Code = 43; Present = $true; Service = 'nvlddmkm'; Bus = 'PCI'; Ids = 'VEN_10DE&DEV_2206' }, [ordered]@{ Name = 'Microsoft Basic Display Adapter'; Class = 'Display'; Code = 0; Present = $true; Service = 'BasicDisplay'; Bus = 'PCI'; Ids = 'VEN_8086&DEV_A780' },
            [ordered]@{ Name = 'SM Bus Controller'; Class = ''; Code = 28; Present = $true; Service = ''; Bus = 'PCI'; Ids = 'VEN_8086&DEV_7A23' }, [ordered]@{ Name = 'Intel(R) Ethernet'; Class = 'Net'; Code = 10; Present = $true; Service = 'e1d'; Bus = 'PCI'; Ids = 'VEN_8086&DEV_15F3' })
        $x.Gpus += [ordered]@{ Name = 'Intel GPU [VEN_8086&DEV_A780]'; Vendor = 'Intel'; Basic = $true }
        $x.Gpus[0].DriverDate = (T 800); $x.Errors = @([ordered]@{ Step = 'disk'; Msg = 'x' }); $x.MemDiag = @([ordered]@{ T = (T 1); Id = 1202; Failed = $true; Msg = 'x' })
        $x.Disks = @([ordered]@{ Name = 'SSD'; Media = 'SSD'; Bus = 'NVMe'; SizeGB = 1; Health = 'Warning'; TempC = 75; WearPct = 95; ReadErr = 3 }); $x.Thermal = @(95)
        $x.Dimms = @([ordered]@{ Slot = 'A'; SizeGB = 8; ConfiguredMHz = 3600; RatedMHz = 2133; Part = 'X'; DDR = 'DDR4' }, [ordered]@{ Slot = 'B'; SizeGB = 16; ConfiguredMHz = 3600; RatedMHz = 2133; Part = 'Y'; DDR = 'DDR4' })
        $x.Whea = @(17, 18, 19, 47 | ForEach-Object { [ordered]@{ T = (T 2); Id = $_; Level = 3; Comp = 'x'; Msg = 'x' } })
        $x.BugChecks = @('0x116', '0x1A', '0x124', '0x9F', '0x12345' | ForEach-Object { [ordered]@{ T = (T 3); Code = $_ } })
        $x.Blackbox = @(
            (Read-BlackboxAnalysis (New-BbFile 'en1.csv' (@(1..5 | ForEach-Object { ,@(100, 72, 99, 280, 1, 1, '') })))),
            (Read-BlackboxAnalysis (New-BbFile 'en2.csv' (@(1..5 | ForEach-Object { ,@(10, 95, 5, 80, 0, 0, '') })))),
            (Read-BlackboxAnalysis (New-BbFile 'en3.csv' (@(1..5 | ForEach-Object { ,@(10, 50, 5, 80, 0, 0, '') })))),
            (Read-BlackboxAnalysis (New-BbFile 'en4.csv' (@(@(10, 50, 5, 80, 0, 0, 'WHEA 19'))) -Stop)),
            (Read-BlackboxAnalysis (New-BbFile 'en5.csv' (@(@(10, 50, 5, 80, 0, 0, ''))) -Stop)))
        foreach ($k in 'idle', 'cpu', 'ram', 'gpu', 'full', 'pulse') { $x.Blackbox += (Read-BlackboxAnalysis (New-Bb2File "en-$k.csv" (Rep 6 @($k, 100, 50, 60, 99, 250, 'HWSLOW+HWTHERM', 0, 'WHEA 19')))) }
        $x.Blackbox += (Read-BlackboxAnalysis (New-Bb2File 'en-r.csv' (Rep 3 @('ram', 50, 100, 40, 1, 30, '', 3, '')) -Stop))
        $x.Blackbox += (Read-BlackboxAnalysis (New-Bb2File 'en-o.csv' (Rep 2 @('gpu', 5, 100, 70, 99, 250, 'SWTHERM', 0, '')) -Stop))
        $allSt = @(); foreach ($k in 'idle', 'cpu', 'ram', 'gpu', 'full', 'pulse') { $allSt += (Rep 2 @($k, 100, 98, 60, 99, 250, '', 0, '')) }
        $x.Blackbox += (Read-BlackboxAnalysis (New-Bb2File 'en-a.csv' $allSt -Stop))
        $x.Blackbox += (Read-BlackboxAnalysis (New-Bb2File 'en-g.csv' (Rep 3 @('gpu', 5, 100, 70, 99, 250, '', 0, 'GPUFAIL ; GPULOST', 3)) -Stop))

        $all += $x
        # 가상 머신이 아닌 Intel 13·14세대 (위 $x 는 가상 머신 안내용이라 Intel 안내가 빠짐): 예전·근본 수정·최신 마이크로코드 + CPU 오류 + BitLocker
        foreach ($mc in '0x129', '0x12B', '0x12F') {
            $iv = New-Scenario @{ Whea = @([ordered]@{ T = (T 2); Id = 19; Level = 3; Comp = 'Processor Core'; Msg = 'x' }) }
            $iv.System.CPU = 'Intel(R) Core(TM) i9-14900K'; $iv.System.CpuSig = '0xB0671'; $iv.System.Microcode = $mc; $iv.System.MicrocodeBios = '0x11D'
            $iv.Encryption = [ordered]@{ Source = 'wmi'; Drive = 'C:'; Protection = 'on'; Conversion = 1; RecoveryPassword = $true }
            $all += $iv
        }
        foreach ($d in $all) {
            $dx = Get-Diagnosis -Data $d
            $dx.Previous = [ordered]@{ Created = (T 3); Health = 50; New = [ordered]@{ PowerLoss = 1; Bsod = 0; Gpu = 0; Whea = 0; Disk = 0 }; NewTotal = 1 }
            foreach ($txt in @((New-HtmlReport -Data $d -Dx $dx), (Get-SummaryText $d $dx))) {
                foreach ($m in [regex]::Matches($txt, '[^<>"]{0,25}[가-힣]+[^<>"]{0,25}')) { $left[$m.Value.Trim()] = 1 }
            }
        }
        $dx2 = Get-Diagnosis -Data (New-Scenario @{}); $dx2.Previous = [ordered]@{ Created = (T 3); Health = 90; New = [ordered]@{ PowerLoss = 0; Bsod = 0; Gpu = 0; Whea = 0; Disk = 0 }; NewTotal = 0 }
        foreach ($m in [regex]::Matches((New-HtmlReport -Data (New-Scenario @{}) -Dx $dx2), '[^<>"]{0,25}[가-힣]+[^<>"]{0,25}')) { $left[$m.Value.Trim()] = 1 }
        foreach ($t in $script:ExternalTools) { foreach ($s in $t.Label, $t.Desc, $t.Help) { if ((Tr $s) -match '[가-힣]') { $left[(Tr $s)] = 1 } } }
        Assert-Eq $left.Count 0 ("남은 한글: " + (($left.Keys | Select-Object -First 40) -join ' ¦ '))
    } finally { $script:UiLang = 'ko' }
}

Write-Host "`n[소스 규칙]" -ForegroundColor Cyan



It 'PCCheck.ps1 은 UTF-8 BOM (PowerShell 5.1 한글 깨짐 방지)' {
    $b = [IO.File]::ReadAllBytes((Join-Path $root 'PCCheck.ps1')); Assert ($b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF) 'BOM'
}
It '구문 오류 없음' {
    $tk = $null; $er = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'PCCheck.ps1'), [ref]$tk, [ref]$er)
    Assert-Eq @($er).Count 0 (($er | ForEach-Object { "$($_.Extent.StartLineNumber): $($_.Message)" }) -join '; ')
}
It 'PowerShell 7 전용 문법 미사용 (??, ?., 삼항)' {
    $tk = $null; $er = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'PCCheck.ps1'), [ref]$tk, [ref]$er)
    $bad = @($tk | Where-Object { $_.Kind -in 'QuestionQuestion', 'QuestionQuestionEquals', 'QuestionDot', 'QuestionLBracket', 'AndAnd', 'OrOr' })
    $tern = @($ast.FindAll({ param($n) $n.GetType().Name -eq 'TernaryExpressionAst' }, $true))
    Assert-Eq ($bad.Count + $tern.Count) 0 (($bad | ForEach-Object { "$($_.Extent.StartLineNumber):$($_.Text)" }) -join ', ')
}
It '쉼표 우선순위 함정 없음 (a + (b), c 형태)' {
    $tk = $null; $er = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'PCCheck.ps1'), [ref]$tk, [ref]$er)
    $bad = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.BinaryExpressionAst] -and $n.Operator -in 'Plus', 'Minus', 'Multiply' -and $n.Right -is [System.Management.Automation.Language.ArrayLiteralAst] }, $true))
    Assert-Eq $bad.Count 0 (($bad | ForEach-Object { "$($_.Extent.StartLineNumber): $($_.Extent.Text)" }) -join '; ')
}
It 'Measure-Object -Property 미사용 (5.1 은 해시 테이블 키를 못 읽어 오류 — 79회 CI 실패 원인)' {
    foreach ($f in (Join-Path $PSScriptRoot '..\PCCheck.ps1'), $PSCommandPath) {
        $bad = @(Select-String -Path $f -Pattern 'Measure-Object\s+-Prop\w*\s+[A-Za-z$(]' | Where-Object { $_.Line -notmatch "Select-String -Path" })
        Assert ($bad.Count -eq 0) "$(Split-Path $f -Leaf) 줄 $(($bad | ForEach-Object LineNumber) -join ',')"
    }
}
It 'Where-Object 축약형(Where-Object Key -eq ...) 미사용 — 5.1 에서 해시 테이블 항목은 조용히 빠짐' {
    $bad = @(Select-String -Path (Join-Path $PSScriptRoot '..\PCCheck.ps1') -Pattern 'Where-Object\s+[A-Za-z]\w*\s+-(eq|ne|match|like|gt|lt|ge|le|in|contains)\b')
    Assert ($bad.Count -eq 0) "줄 $(($bad | ForEach-Object LineNumber) -join ',') — 스크립트 블록 { `$_.Key -eq ... } 사용"
}
It '정수 리터럴 [math]::Min/Max 함정 없음 (소수가 정수로 잘림)' {
    # [math]::Min(1, 0.39) 은 정수 버전이 골라져 0 이 됨 → 소수가 섞이는 식에는 1.0 처럼 실수 리터럴을 써야 함
    $src = [IO.File]::ReadAllLines((Join-Path $root 'PCCheck.ps1'))
    $bad = @(); for ($i = 0; $i -lt $src.Length; $i++) { if ($src[$i] -notmatch 'int-ok' -and ($src[$i] -match '\[math\]::M(in|ax)\(\d+, [^)]*(\d\.\d|/ |\$eff|\$bw|\$v\b|\$score)' -or ($src[$i] -match '\[math\]::M(in|ax)\(\d+,' -and $src[$i] -match '\.Total(Milliseconds|Seconds|Minutes|Hours|Days)\b'))) { $bad += "$($i + 1)" } }   # 시간 간격(Total…)은 실수 — 큰 값이면 정수 변환 오류
    Assert-Eq $bad.Count 0 "줄: $($bad -join ', ')"
}
It '프로그램 버전과 변경 이력 최신 버전이 같음' {
    $cl = [IO.File]::ReadAllText((Join-Path $root 'CHANGELOG.md'))
    $m = [regex]::Match($cl, '(?m)^## (\d+\.\d+\.\d+)')
    Assert $m.Success '변경 이력에 버전 제목'; Assert-Eq $m.Groups[1].Value $script:AppVersion '버전 일치'
}
It '배치 파일은 ASCII + CRLF' {

    $bat = Get-ChildItem $root -Filter *.bat
    Assert ($bat.Count -ge 1) 'bat 존재'
    foreach ($f in $bat) { $b = [IO.File]::ReadAllBytes($f.FullName); Assert (@($b | Where-Object { $_ -gt 127 }).Count -eq 0) "$($f.Name) ASCII"; Assert ([Text.Encoding]::ASCII.GetString($b) -match "`r`n") "$($f.Name) CRLF" }
}

It '날짜 형식은 지역 설정(태국 불기 등)과 무관' {
    $old = [Threading.Thread]::CurrentThread.CurrentCulture
    try {
        [Threading.Thread]::CurrentThread.CurrentCulture = New-Object Globalization.CultureInfo('th-TH')
        Assert-Eq (Get-FileStamp ([datetime]'2026-03-04T05:06:07')) '20260304_050607' '불기 연도 아님'
    } finally { [Threading.Thread]::CurrentThread.CurrentCulture = $old }
    $src = [IO.File]::ReadAllText((Join-Path $root 'PCCheck.ps1'))
    Assert (-not ($src -match '\{\d:yyyy')) '-f 날짜 서식 없음'
    $bad = @([regex]::Matches($src, "ToString\('[yMdHms:_ -]+'\)") | ForEach-Object { $_.Value })
    Assert-Eq $bad.Count 0 "InvariantCulture 없는 날짜 ToString: $($bad -join ', ')"
}
It '정밀 검사 원클릭: 블랙박스 버튼 없음, 원클릭·VRAM·OCCT 는 모두 기록 창(자동 시작)으로' {
    $keys = @($script:ExternalTools | ForEach-Object { $_.Key })
    Assert ($keys -notcontains 'blackbox') "블랙박스 버튼 없음: $($keys -join ',')"; Assert-Eq $keys[0] 'auto' '원클릭이 첫 버튼'; Assert-Eq $keys.Count 6 '3x2 배치 유지'
    foreach ($k in 'auto', 'vram', 'occt') { $t = $script:ExternalTools | Where-Object { $_.Key -eq $k }; Assert ("$($t.Run)" -match 'Show-BlackboxDialog .*-AutoStart') "$k 는 기록 창 자동 시작: $($t.Run)" }
    Assert ("$(($script:ExternalTools | Where-Object { $_.Key -eq 'vram' }).Run)" -match '-Preset vram') 'VRAM 단독 설정'
    Assert ("$(($script:ExternalTools | Where-Object { $_.Key -eq 'occt' }).Run)" -match '-Preset record') 'OCCT 는 기록만'
    $src = [IO.File]::ReadAllText((Join-Path $root 'PCCheck.ps1'))
    Assert ($src -match "Add_Shown\(\{ \`$startB\.PerformClick\(\) \}\)") '창이 뜨면 바로 시작'
}
It '테스트 계획: 표준·빠른·장시간 시간과 제조사 권장 시간' {
    Assert-Eq (Get-PlanMinutes (Get-TestPlan 0)) 37 '표준 37분'; Assert-Eq (Get-PlanMinutes (Get-TestPlan 1)) 10 '빠른 10분'; Assert-Eq (Get-PlanMinutes (Get-TestPlan 2)) 112 '장시간 112분'
    $long = Get-TestPlan 2; Assert-Eq (($long | Where-Object { $_.Key -eq 'full' }).Sec) 3600 'OCCT 인증 최소 1시간 부하'
    $std = Get-TestPlan 0; Assert (($std | Where-Object { $_.Key -eq 'cpu' }).Sec -ge 600) 'Prime95 짧은 점검 10분'; Assert (($std | Where-Object { $_.Key -eq 'gpu' }).Sec -ge 360) 'memtest_vulkan 6분 이상'
    Assert-Eq (($std | Where-Object { $_.Key -eq 'ram' }).MinPasses) 4 'MemTest86 기본 4회'
    Assert-Eq (((Get-TestPlan 1) | Where-Object { $_.Key -eq 'ram' }).MinPasses) 1 '빠른 테스트는 1회'
    Assert-Eq (($script:StagePlan | Where-Object { $_.Key -eq 'ram' }).MinPasses) 4 '원래 계획은 그대로 (복사본)'
    $v = @(Get-VramPlan); Assert-Eq $v.Count 1 'VRAM 단독 한 단계'; Assert-Eq $v[0].Key 'gpu' 'gpu 단계'; Assert ($v[0].Sec -ge 360) 'memtest_vulkan 최소 6분'
}
It 'RAM 반복 횟수가 모자라면 RAM 단계를 늘림 (최대치까지)' {
    $p = Get-TestPlan 0; $end = 120 + 600 + 360
    $h = Get-StageHold $p ($end + 0.2) 0 1; Assert ($h -gt 0) "늘림 $h"; Assert-Eq (Get-StageAt $p ($end + 0.2 - $h)).Key 'ram' '여전히 RAM'
    Assert-Eq (Get-StageHold $p ($end + 0.2) 0 4) 0 '4회 채우면 그대로'
    Assert-Eq (Get-StageHold $p 500 0 0) 0 '다른 단계는 영향 없음'
    $h = 0.0; foreach ($el in $end..($end + 1500)) { $h = Get-StageHold $p $el $h 0 }
    Assert ($h -le 1200) "최대 20분 $h"; Assert-Eq (Get-StageAt $p (($end + 1500) - $h)).Key 'gpu' '최대치 뒤 다음 단계로'
    $q = Get-TestPlan 1; $qe = 60 + 120 + 120
    Assert-Eq (Get-StageHold $q ($qe + 0.1) 0 1) 0 '빠른 테스트는 1회면 충분'
}
It '권장 방법 대비: 반복·통과 기록을 읽고 오류로 세지 않음, 표·안내 (영어 번역)' {
    $rows = (Rep 3 @('cpu', 100, 99, 45, 1, 35, '', 0, '')) + (Rep 4 @('ram', 20, 99, 40, 1, 30, '', 0, 'RAMPASS')) + @(,@('gpu', 5, 99, 70, 99, 200, '', 0, 'GPUSTART')) + @(,@('gpu', 5, 99, 70, 99, 200, '', 0, 'VRAMPASS'))
    $a = Read-BlackboxAnalysis (New-Bb2File 'bb_rc.csv' $rows -Stop)
    Assert-Eq $a.RamPasses 4 'RAM 반복 4회'; Assert $a.VramPassed 'VRAM PASSed'; Assert-Eq $a.Level 'ok' "오류 아님: $($a.Title)"
    $c = @(Get-RecommendationCheck $a)
    Assert-Eq (($c | ForEach-Object { $_.Ref }) -join ',') 'Prime95,MemTest86,memtest_vulkan' '있는 단계만'
    Assert (-not $c[0].Ok) 'CPU 3초는 미달'; Assert $c[1].Ok 'RAM 4회 충족'; Assert $c[2].Ok 'VRAM PASSed 충족'
    $full = [ordered]@{ Stages = @(@{ Key = 'cpu'; Rows = 600 }, @{ Key = 'ram'; Rows = 400 }, @{ Key = 'gpu'; Rows = 420 }, @{ Key = 'full'; Rows = 3600 }, @{ Key = 'pulse'; Rows = 600 }); RamPasses = 4; VramPassed = $false }
    Assert (@(Get-RecommendationCheck $full | Where-Object { -not $_.Ok }).Count -eq 0) '장시간 계획은 모두 충족'
    Assert ((Get-RecommendationCheckText $full) -match '충족 \(4/4\)') (Get-RecommendationCheckText $full)
    $std = [ordered]@{ Stages = @(@{ Key = 'full'; Rows = 480 }, @{ Key = 'pulse'; Rows = 240 }) }
    Assert ((Get-RecommendationCheckText $std) -match '권장 미달: 전체 부하') '표준은 OCCT 1시간 미달 표시'
    Assert ((Get-RecommendationCheckHtml $a) -match '제조사 권장 방법 대비') '표'
    Assert-Eq (Get-RecommendationCheckHtml ([ordered]@{ Stages = @() })) '' '단계 없으면 표 없음'
    Assert ((Get-BlackboxDoneText (New-Bb2File 'bb_rc2.csv' $rows -Stop)) -match '제조사 권장') '완료 안내에 포함'
    $old = $script:UiLang; $script:UiLang = 'en'
    try {
        foreach ($x in @((Get-RecommendationCheckText $a), (Get-RecommendationCheckText $full), (Get-RecommendationCheckHtml $a))) { $e = Tr $x; Assert ($e -notmatch '[가-힣]') "영어: $e" }
        foreach ($o in 0, 1, 2) { $e = Tr "$(@('표준', '빠른', '장시간')[$o]) (약 $(Get-PlanMinutes (Get-TestPlan $o))분)"; Assert ($e -notmatch '[가-힣]') "영어: $e" }
        $e = Tr "VRAM 단독 검사 (memtest_vulkan, 약 7 분)"; Assert ($e -notmatch '[가-힣]') "영어: $e"
    } finally { $script:UiLang = $old }
}
It '보고서·확인서에 권장 방법 대비 표' {
    $rows = (Rep 3 @('idle', 3, 100, 40, 1, 30, '', 0, '')) + (Rep 3 @('cpu', 100, 99, 45, 1, 35, '', 0, '')) + (Rep 3 @('ram', 20, 99, 40, 1, 30, '', 0, 'RAMPASS')) + (Rep 3 @('gpu', 5, 99, 70, 99, 200, '', 0, '')) + (Rep 3 @('full', 100, 99, 70, 99, 250, '', 0, '')) + (Rep 3 @('pulse', 100, 99, 70, 99, 250, '', 0, ''))
    $a = Read-BlackboxAnalysis (New-Bb2File 'bb_rc3.csv' $rows -Stop)
    Assert ($a.Title -match '전 단계 통과') $a.Title
    $d = New-Scenario @{ Blackbox = @($a) }
    $h = New-HtmlReport -Data $d -Dx (Get-Diagnosis -Data $d)
    Assert ($h -match '제조사 권장 방법 대비') '보고서 표'; Assert ($h -match '권장 미달') '짧은 기록은 미달 표시'
    Assert ((Get-PassCertificateHtml (RoundTrip $d)) -match '제조사 권장 방법 대비') '확인서 (JSON 왕복 후)'
}
It 'OCCT 자동 실행: occt.txt → 매장 바로가기 → 기본 설치 위치 순서로 찾고, 없으면 빈 값' {
    $d = Join-Path $OutDir ('occt_' + [guid]::NewGuid().ToString('N')); [void][IO.Directory]::CreateDirectory($d)
    $lnk = Join-Path $d '2.그래픽테스트.lnk'; [IO.File]::WriteAllText($lnk, 'x')
    $exe = Join-Path $d 'OCCT.exe'; [IO.File]::WriteAllText($exe, 'x')
    Assert-Eq (Find-OcctLauncher $d @((Join-Path $d 'none.lnk'), $lnk, $exe)) $lnk '바로가기가 있으면 바로가기'
    Assert-Eq (Find-OcctLauncher $d @((Join-Path $d 'none.lnk'), $exe)) $exe '없으면 다음 후보'
    Assert-Eq (Find-OcctLauncher $d @((Join-Path $d 'none.lnk'))) '' '아무것도 없으면 빈 값 (공식 사이트)'
    $other = Join-Path $d 'my occt.exe'; [IO.File]::WriteAllText($other, 'x')
    [IO.File]::WriteAllText((Join-Path $d 'occt.txt'), "# 주석`r`n`"$other`"`r`n")
    Assert-Eq (Find-OcctLauncher $d @($lnk)) $other 'occt.txt 첫 줄이 먼저 (따옴표·주석 무시)'
    Assert ($script:OcctCandidates -contains 'D:\Util\하드웨어 테스트\2.그래픽테스트.lnk') '매장 바로가기 기본 후보'
    Assert-Eq ([array]::IndexOf($script:OcctCandidates, 'D:\Util\하드웨어 테스트\GPU\OCCT.exe')) 1 '바로가기 다음은 그 대상 OCCT.exe'
    Assert-Eq ((Get-ExternalWatchNames 'D:\Util\하드웨어 테스트\2.그래픽테스트.lnk' ([pscustomobject]@{ Target = 'D:\Util\하드웨어 테스트\GPU\OCCT.exe'; Args = '' })) -join ',') 'OCCT' '매장 바로가기 → OCCT 를 지켜봄'
    $old = $env:PCCHECK_T; $env:PCCHECK_T = $d
    try { Assert ((Find-OcctLauncher (Join-Path $d 'x') @('%PCCHECK_T%\OCCT.exe')) -like "$d*OCCT.exe") '환경 변수 경로' } finally { $env:PCCHECK_T = $old }
}
It 'OCCT 자동 실행: 지켜볼 프로세스 이름과 끝 판정 (잠깐 사라지는 것은 기다림)' {
    Assert-Eq ((Get-ExternalWatchNames 'D:\a\2.그래픽테스트.lnk' ([pscustomobject]@{ Target = 'C:\OCCT\OCCT.exe' })) -join ',') 'OCCT' '대상이 OCCT'
    Assert-Eq ((Get-ExternalWatchNames 'D:\a\gpu.lnk' ([pscustomobject]@{ Target = 'C:\FurMark\FurMark.exe' })) -join ',') 'FurMark' '다른 도구도 대상 이름으로'
    Assert-Eq ((Get-ExternalWatchNames 'C:\x\OCCT_v13.exe' $null) -join ',') 'OCCT_v13,OCCT' '실행 파일 + OCCT'
    $s = @{}; $t0 = Get-Date '2026-12-07T10:00:00'
    Assert (-not (Test-ExternalTestDone $s @() $t0)) '아직 안 뜸 → 계속 기록'
    Assert (-not (Test-ExternalTestDone $s @() $t0.AddSeconds(60))) '오래 안 떠도 끝내지 않음'
    Assert (-not (Test-ExternalTestDone $s @('OCCT') $t0.AddSeconds(61))) '실행 중'
    Assert (-not (Test-ExternalTestDone $s @() $t0.AddSeconds(62))) '방금 사라짐'
    Assert (-not (Test-ExternalTestDone $s @('OCCT') $t0.AddSeconds(65))) '다시 뜸 (재시작)'
    Assert (-not (Test-ExternalTestDone $s @() $t0.AddSeconds(66))) '사라짐'
    Assert (-not (Test-ExternalTestDone $s @() $t0.AddSeconds(70))) '4초'
    Assert (Test-ExternalTestDone $s @() $t0.AddSeconds(77)) '10초 넘게 없으면 끝'
    Assert-Eq @(Get-RunningNames @()).Count 0 '이름 없으면 빈 목록'
}
It 'OCCT 자동 실행: 버튼·창 연결, 시작 기록은 오류로 세지 않음 (영어 번역)' {
    $t = $script:ExternalTools | Where-Object { $_.Key -eq 'occt' }
    Assert ("$($t.Run)" -match 'Find-OcctLauncher') '먼저 이 PC 에서 찾음'; Assert ("$($t.Run)" -match '-ExternalPath \$l') '찾으면 기록 창이 실행'
    Assert ("$($t.Run)" -match 'ocbase\.com') '없으면 공식 사이트'
    $src = [IO.File]::ReadAllText((Join-Path $root 'PCCheck.ps1'))
    Assert ($src.IndexOf('$st.Ext = Start-ExternalTest') -gt $src.IndexOf('$st.Box = Start-Blackbox -Dir')) '기록을 먼저 켠 뒤 실행'
    $rows = (Rep 3 @('external', 100, 99, 70, 99, 250, '', 0, 'EXTSTART')) + (Rep 3 @('external', 100, 99, 70, 99, 250, '', 0, ''))
    $a = Read-BlackboxAnalysis (New-Bb2File 'bb_ext.csv' $rows -Stop)
    Assert-Eq $a.Level 'ok' "시작 표시는 오류 아님: $($a.Title)"; Assert-Eq (@(Get-RecommendationCheck $a)[0].Ref) 'OCCT' 'OCCT 1시간 기준 표시'
    $old = $script:UiLang; $script:UiLang = 'en'
    try {
        foreach ($x in @('OCCT 을(를) 실행하고 기록합니다. 테스트가 끝나 프로그램을 닫으면 기록도 자동으로 끝납니다 (OCCT 안정성 인증 기준은 1시간 이상).', 'OCCT 이(가) 끝나 기록을 마쳤습니다.', 'OCCT 실행 중 · 기록 12 분 · 720 줄 (시작 기다리는 중)', "테스트 프로그램을 실행하지 못했습니다. 직접 실행하세요 (기록은 계속됩니다).`nx", $t.Desc)) { $e = Tr $x; Assert ($e -notmatch '[가-힣]') "영어: $e" }
    } finally { $script:UiLang = $old }
}
$script:NvHdr = 'timestamp, index, name, temperature.gpu, utilization.gpu [%], power.draw [W], enforced.power.limit [W], clocks.gr [MHz], memory.used [MiB], memory.total [MiB], fan.speed [%], pstate, clocks_event_reasons.active, pcie.link.gen.current, pcie.link.width.current'
function New-NvLogFile([string]$name, [object[]]$rows, [switch]$Stop, [string]$Header = $script:NvHdr, [int]$Step = 2, [string]$Dir = $OutDir) {
    # 행: @(온도, 사용률, 전력, 감속 hex, PCIe 폭) 또는 문자열(그대로 한 줄). 2초 간격
    $p = Join-Path $Dir $name; $l = @($Header); $t = Get-Date '2026-12-09T10:00:00'
    foreach ($r in $rows) {
        if ($r -is [string]) { $l += $r; continue }
        $t = $t.AddSeconds($(if ($r.Count -gt 5) { $r[5] } else { $Step }))
        $l += ('{0}, 0, NVIDIA GeForce RTX 3060, {1}, {2}, {3}, 170.00, 1800, 2000, 12288, 40, P2, {4}, 4, {5}' -f $t.ToString('yyyy/MM/dd HH:mm:ss.fff', [Globalization.CultureInfo]::InvariantCulture), $r[0], $r[1], $r[2], $r[3], $r[4])
    }
    if ($Stop) { $l += '# STOP,2026-12-09T11:00:00' }
    [IO.File]::WriteAllLines($p, [string[]]$l); return $p
}
It 'GPU 상시 기록 분석: 정상 기록 (최고·평균, 정상 종료)' {
    $rows = (Rep 5 @(50, 10, '30.50', '0x0000000000000000', 16)) + (Rep 5 @(75, 98, '210.25', '0x0000000000000004', 16))
    $a = Read-NvLogAnalysis (New-NvLogFile 'nv_ok.csv' $rows -Stop)
    Assert-Eq $a.Rows 10 '줄 수'; Assert $a.Clean '정상 종료'; Assert-Eq $a.MaxTempC 75 '최고 온도'; Assert-Eq $a.MaxPowerW 210.25 '최고 전력'; Assert-Eq $a.AvgPowerW 120.4 '평균 전력'
    Assert-Eq $a.Level 'ok' $a.Title; Assert ($a.Title -match '이상 없음') $a.Title; Assert-Eq $a.Gpus 1 'GPU 1장'; Assert-Eq $a.GpuName 'NVIDIA GeForce RTX 3060' '이름'
    Assert-Eq @($a.Throttle).Count 0 '전력 제한(PWRCAP)은 정상'; Assert-Eq $a.Minutes 0.3 '18초'
    Assert-Eq $a.Last.UtilPct 98 '마지막 상태'
    $e = Read-NvLogAnalysis (New-NvLogFile 'nv_empty.csv' @()); Assert-Eq $e.Level 'info' '빈 기록'
}
It 'GPU 상시 기록 분석: GPU 끊김·하드웨어 감속·고온·PCIe 폭 감소·기록 공백' {
    $lost = Read-NvLogAnalysis (New-NvLogFile 'nv_lost.csv' ((Rep 3 @(70, 99, 200, '0x0', 16)) + @('Unable to determine the device handle for GPU 00000000:01:00.0: GPU is lost.  Reboot the system to recover this GPU')))
    Assert-Eq $lost.Level 'bad' 'GPU 끊김'; Assert-Eq $lost.Cause 'GPU_HW' '그래픽카드'; Assert-Eq $lost.GpuLost 1 '횟수'; Assert (-not $lost.Clean) '기록 끊김'
    $slow = Read-NvLogAnalysis (New-NvLogFile 'nv_slow.csv' (Rep 3 @(70, 99, 200, '0x0000000000000008', 16)))
    Assert-Eq $slow.Level 'warn' '감속'; Assert-Eq $slow.Cause 'PSU' '전원'; Assert-Eq ($slow.Throttle -join ',') 'HWSLOW' '원인 코드'
    $hot = Read-NvLogAnalysis (New-NvLogFile 'nv_hot.csv' (Rep 40 @(91, 99, 200, '0x0', 16)))
    Assert-Eq $hot.Cause 'THERMAL' '고온'; Assert ($hot.Notes -match '88 °C 이상 약 1 분') "고온 시간 $($hot.Notes -join '/')"
    $pc = Read-NvLogAnalysis (New-NvLogFile 'nv_pcie.csv' ((Rep 3 @(60, 10, 50, '0x0', 16)) + (Rep 3 @(65, 95, 200, '0x0', 8))))
    Assert $pc.PcieDrop 'PCIe 폭 감소'; Assert-Eq $pc.Level 'warn' '경고'; Assert-Eq $pc.Cause 'GPU_HW' '슬롯·그래픽카드'
    $gap = Read-NvLogAnalysis (New-NvLogFile 'nv_gap.csv' ((Rep 3 @(50, 5, 30, '0x0', 16)) + @(, @(50, 5, 30, '0x0', 16, 120)) + (Rep 2 @(50, 5, 30, '0x0', 16))))
    Assert-Eq $gap.Gaps 1 '공백 1번'
    $old = Read-NvLogAnalysis (New-NvLogFile 'nv_old.csv' @('2026/12/09 10:00:02.000, 0, GTX 1060, 60, 50, 90.1, 1500, 1000, 6144', '2026/12/09 10:00:04.000, 0, GTX 1060, 61, 51, 91.2, 1500, 1000, 6144') -Header 'timestamp, index, name, temperature.gpu, utilization.gpu [%], power.draw [W], clocks.gr [MHz], memory.used [MiB], memory.total [MiB]')
    Assert-Eq $old.MaxTempC 61 '항목이 적은 옛 드라이버 기록'; Assert-Eq $old.Level 'ok' '감속 항목 없어도 정상'
    $two = Read-NvLogAnalysis (New-NvLogFile 'nv_two.csv' @('2026/12/09 10:00:02.000, 0, A, 60, 50, 90, 0x0, 1500, 1000, 6144, 30, P2, 0x0, 4, 16', '2026/12/09 10:00:02.000, 1, B, 80, 90, 250, 0x0, 1500, 1000, 6144, 30, P2, 0x0, 4, 16'))
    Assert-Eq $two.Gpus 2 '두 장'; Assert-Eq $two.MaxTempC 80 '뜨거운 카드 기준'
}
It 'GPU 상시 기록: 꺼지는 순간까지 기록됐으면 원인 분석에 반영 (정상 종료·한참 뒤 꺼짐은 제외, 영어)' {
    $a = Read-NvLogAnalysis (New-NvLogFile 'nv_cut.csv' (Rep 5 @(72, 99, 230, '0x0', 16)))
    $sd = @([ordered]@{ T = '2026-12-09T10:05:00'; Code = '0x00000000'; PowerButton = $false; Sleep = $false })
    Assert (Get-NvLogShutdownMatch $a $sd) '10:00 끝 → 10:05 꺼짐 기록'
    Assert (-not (Get-NvLogShutdownMatch $a @([ordered]@{ T = '2026-12-09T13:00:00' }))) '3시간 뒤는 무관'
    Assert (-not (Get-NvLogShutdownMatch $a @([ordered]@{ T = '2026-12-09T09:00:00' }))) '그 전 꺼짐은 무관'
    $c = Read-NvLogAnalysis (New-NvLogFile 'nv_clean.csv' (Rep 5 @(72, 99, 230, '0x0', 16)) -Stop)
    Assert (-not (Get-NvLogShutdownMatch $c $sd)) '정상 종료한 기록은 제외'
    $d = New-Scenario @{ NvLogs = @($a); Shutdowns = $sd }
    $dx = Get-Diagnosis -Data $d
    $f = @(@($dx.Findings) | Where-Object { $_.Title -match 'GPU 상시 기록: 그래픽카드 고부하 중 갑자기 꺼짐' })
    Assert-Eq $f.Count 1 "발견 사항: $(@($dx.Findings | ForEach-Object { $_.Title }) -join ' / ')"; Assert ($f[0].Detail -match '230 W') '마지막 전력'
    Assert-Eq (Top $dx) 'PSU' '파워 1순위'
    $h = New-HtmlReport -Data (RoundTrip $d) -Dx (Get-Diagnosis -Data (RoundTrip $d))
    Assert ($h -match 'GPU 상시 기록 \(nvidia-smi\)') '보고서 표'; Assert ($h -match 'nv_cut\.csv') '파일 이름'
    $old = $script:UiLang; $script:UiLang = 'en'
    try {
        foreach ($x in @($f[0].Title, $f[0].Detail, $a.Title, $a.Detail, (Read-NvLogAnalysis (New-NvLogFile 'nv_en.csv' (Rep 40 @(91, 99, 200, '0x0000000000000008', 8)))).Detail)) { $e = Tr $x; Assert ($e -notmatch '[가-힣]') "영어: $e" }
        $lost = Read-NvLogAnalysis (New-NvLogFile 'nv_en2.csv' (@('GPU is lost') + (Rep 3 @(91, 99, 200, '0x0', 16)) + @(, @(50, 5, 30, '0x0', 16, 120))))
        foreach ($x in @($lost.Title, $lost.Detail)) { $e = Tr $x; Assert ($e -notmatch '[가-힣]') "영어: $e" }
        $e = Tr (New-HtmlReport -Data $d -Dx $dx); Assert ($e -match 'GPU continuous log \(nvidia-smi\)') '영어 보고서 제목'
    } finally { $script:UiLang = $old }
}
It 'GPU 상시 기록: USB·바탕화면에서 이 PC 기록만 찾고, 기록 상태·시작 명령 확인' {
    $oldWd = $script:WorkDir; $oldR = $script:BlackboxSearchRoots
    $usb = Join-Path $OutDir ('nvusb_' + [guid]::NewGuid().ToString('N'))
    try {
        $script:WorkDir = Join-Path $OutDir ('wdn_' + [guid]::NewGuid().ToString('N'))
        $dir = Join-Path $usb 'PCCheck_blackbox'; [void][IO.Directory]::CreateDirectory($dir)
        foreach ($n in 'GAME-01', 'GAME-02') { [void](New-NvLogFile "PCCheck_nvlog_$($n)_20261209_100000.csv" (Rep 3 @(50, 5, 30, '0x0', 16)) -Dir $dir) }
        $script:BlackboxSearchRoots = @($usb)
        Assert-Eq (@(Find-NvLogFiles 30 -PcName 'GAME-01' | ForEach-Object { $_.File }) -join ',') 'PCCheck_nvlog_GAME-01_20261209_100000.csv' '이 PC 기록만'
        Assert-Eq @(Find-BlackboxFiles 30 -PcName 'GAME-01').Count 0 '블랙박스 기록과 섞이지 않음'
        Assert (-not (Test-BlackboxFileForPc 'PCCheck_nvlog_GAME-02_20261209_100000.csv' 'GAME-01')) '다른 PC 제외'
        Assert (-not (Get-NvLogState).Running) '상태 파일 없으면 기록 중 아님'
        [void][IO.Directory]::CreateDirectory($script:WorkDir)
        [IO.File]::WriteAllText((Get-NvLogStatePath), (ConvertTo-Json ([ordered]@{ Pid = $PID; Path = 'x.csv'; Start = (Format-T (Get-Date)) })))
        $s = Get-NvLogState; Assert (-not $s.Running) 'nvidia-smi 가 아닌 프로그램은 기록 중으로 보지 않음'; Assert-Eq $s.Path 'x.csv' '경로'
        [IO.File]::WriteAllText((Get-NvLogStatePath), 'broken'); Assert (-not (Get-NvLogState).Running) '깨진 상태 파일'
        Resume-NvLogIfEnabled   # 켜 둔 적 없으면 아무것도 안 함 (예외 없음)
    } finally { $script:WorkDir = $oldWd; $script:BlackboxSearchRoots = $oldR }
    $src = [IO.File]::ReadAllText((Join-Path $root 'PCCheck.ps1'))
    Assert ($src -match '--format=csv,nounits -l \$IntervalSec -f') 'nvidia-smi 로깅 명령'
    Assert ($src -match 'if \(-not \$SmokeTest\) \{ \$script:NvResumeJob = Start-NvLogResumeJob \}') '화면을 열 때 이어서 기록 — 화면과 따로 (화면 시험 제외)'
    Assert-Eq $script:NvLogFieldSets.Count 3 '드라이버 버전별 항목 목록'; Assert ($script:NvLogFieldSets[1] -match 'clocks_throttle_reasons') '옛 드라이버용'
}
It 'GPU 상시 기록 분석: 하루치(4만 줄)도 빠르게' {
    $p = Join-Path $OutDir 'nv_long.csv'; $sb = New-Object System.Text.StringBuilder; [void]$sb.AppendLine($script:NvHdr); $t = Get-Date '2026-12-09T00:00:00'
    for ($i = 0; $i -lt 40000; $i++) { [void]$sb.AppendLine(('{0}, 0, RTX, 60, 50, 150.5, 170, 1800, 2000, 12288, 40, P2, 0x0000000000000000, 4, 16' -f $t.AddSeconds($i * 2).ToString('yyyy/MM/dd HH:mm:ss.fff', [Globalization.CultureInfo]::InvariantCulture))) }
    [IO.File]::WriteAllText($p, $sb.ToString())
    $sw = [Diagnostics.Stopwatch]::StartNew(); $a = Read-NvLogAnalysis $p; $sw.Stop()
    Assert-Eq $a.Rows 40000 '줄 수'; Assert ($sw.Elapsed.TotalSeconds -lt 60) "분석 시간 $([int]$sw.Elapsed.TotalSeconds)초"
    Write-Host "      (4만 줄 분석 $([math]::Round($sw.Elapsed.TotalSeconds, 1))초)"
}
function New-NvMultiFile([string]$name, [int]$gpus, [int]$samples, [double]$temp) {
    # GPU 여러 장: 같은 시각에 GPU 마다 한 줄씩 (nvidia-smi 와 같게)
    $p = Join-Path $OutDir $name; $l = @($script:NvHdr); $t = Get-Date '2026-12-09T10:00:00'
    for ($s = 0; $s -lt $samples; $s++) { $t = $t.AddSeconds(2); for ($g = 0; $g -lt $gpus; $g++) { $l += ('{0}, {1}, RTX, {2}, 90, 200, 300.00, 1800, 2000, 12288, 40, P2, 0x0, 4, 16' -f $t.ToString('yyyy/MM/dd HH:mm:ss.fff', [Globalization.CultureInfo]::InvariantCulture), $g, $temp) } }
    [IO.File]::WriteAllLines($p, [string[]]$l); return $p
}
It 'GPU 상시 기록 분석: nvidia-smi 가 쓰는 중인 파일도 읽음 (반쯤 쓴 마지막 줄은 건너뜀)' {
    $p = New-NvLogFile 'nv_live.csv' (Rep 3 @(60, 50, 100, '0x0', 16))
    $w = New-Object IO.FileStream($p, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite)   # nvidia-smi -f 처럼 쓰기로 열어 둔 상태
    try {
        $b = [Text.Encoding]::ASCII.GetBytes('2026/12/09 10:00:08.000, 0, NVI'); $w.Write($b, 0, $b.Length); $w.Flush()
        $a = Read-NvLogAnalysis $p
        Assert-Eq $a.Rows 3 '쓰는 중이어도 읽힘'; Assert-Eq $a.MaxTempC 60 '값'; Assert (-not $a.Clean) '아직 중지 안 함'
    } finally { $w.Dispose() }
    $src = [IO.File]::ReadAllText((Join-Path $root 'PCCheck.ps1'))
    Assert ($src -match '\[IO\.FileShare\]::ReadWrite -bor \[IO\.FileShare\]::Delete') '쓰기 공유로 열기'
    Assert ($src -notmatch '\[IO\.File\]::ReadLines\(\$Path\)') 'File.ReadLines (쓰기 공유 안 함) 사용 안 함'
}
It "GPU 상시 기록 분석: 센서 하나의 '[Unknown Error]' 는 GPU 끊김이 아님, 끊김만 있는 기록은 '끊김'" {
    $u = Read-NvLogAnalysis (New-NvLogFile 'nv_unk.csv' ((Rep 3 @(60, 50, 100, '0x0', 16)) + @('2026/12/09 10:00:08.000, 0, NVIDIA GeForce RTX 3060, 61, 50, [Unknown Error], 170.00, 1800, 2000, 12288, [Unknown Error], P2, 0x0, 4, 16')))
    Assert-Eq $u.GpuLost 0 '끊김 아님'; Assert-Eq $u.Level 'ok' $u.Title; Assert-Eq $u.Rows 4 '줄은 그대로 셈'; Assert-Eq $u.MaxTempC 61 '다른 값은 읽음'; Assert-Eq $u.MaxPowerW 100 '못 읽은 전력은 건너뜀'
    $only = Read-NvLogAnalysis (New-NvLogFile 'nv_lostonly.csv' @('Unable to determine the device handle for GPU 00000000:01:00.0: Unknown Error'))
    Assert-Eq $only.Rows 0 '측정 줄 없음'; Assert-Eq $only.Level 'bad' '빈 기록이 아니라 끊김'; Assert-Eq $only.Cause 'GPU_HW' '그래픽카드'
    $f = Read-NvLogAnalysis (New-NvLogFile 'nv_lostfield.csv' ((Rep 2 @(60, 50, 100, '0x0', 16)) + @('2026/12/09 10:00:06.000, 0, [GPU is lost], [GPU is lost], [GPU is lost], [GPU is lost], [GPU is lost], [GPU is lost], [GPU is lost], [GPU is lost], [GPU is lost], [GPU is lost], [GPU is lost], [GPU is lost], [GPU is lost]')))
    Assert-Eq $f.GpuLost 1 "'[GPU is lost]' 값은 끊김"; Assert-Eq $f.Rows 2 '측정 줄에는 안 넣음'
}
It 'GPU 상시 기록 분석: 과열 때 함께 켜지는 HWSLOW 는 전원 문제로 보지 않고, 한 번 순간 신호는 무시' {
    $th = Read-NvLogAnalysis (New-NvLogFile 'nv_hwtherm.csv' (Rep 5 @(91, 99, 200, '0x0000000000000048', 16)))
    Assert-Eq $th.Cause 'THERMAL' "HWSLOW+HWTHERM 은 과열: $($th.Title)"
    $th2 = Read-NvLogAnalysis (New-NvLogFile 'nv_hwtherm2.csv' (Rep 5 @(86, 99, 200, '0x0000000000000048', 16)))
    Assert-Eq $th2.Cause 'THERMAL' "90 °C 아래여도 하드웨어 온도 감속이 이어지면 과열: $($th2.Title)"
    $one = Read-NvLogAnalysis (New-NvLogFile 'nv_hwone.csv' ((Rep 20 @(60, 40, 100, '0x0', 16)) + @(, @(60, 40, 100, '0x0000000000000008', 16))))
    Assert-Eq $one.Level 'ok' "한 번 순간 감속(클럭 변경 등)은 정상: $($one.Title)"; Assert ($one.Notes -match '하드웨어 감속 신호') '참고로는 남김'
    $pb = Read-NvLogAnalysis (New-NvLogFile 'nv_pbrake.csv' ((Rep 5 @(60, 90, 150, '0x0', 16)) + (Rep 2 @(60, 90, 150, '0x0000000000000088', 16))))
    Assert-Eq $pb.Cause 'PSU' "전원 브레이크 신호: $($pb.Title)"
}
It 'GPU 상시 기록 분석: 절전 공백만 있으면 이상 없음 (길이는 공백 빼고), GPU 여러 장은 시각 기준' {
    $gap = Read-NvLogAnalysis (New-NvLogFile 'nv_gap2.csv' ((Rep 3 @(50, 5, 30, '0x0', 16)) + @(, @(50, 5, 30, '0x0', 16, 3600)) + (Rep 2 @(50, 5, 30, '0x0', 16))))
    Assert-Eq $gap.Gaps 1 '공백 1번'; Assert-Eq $gap.Level 'ok' "절전 공백은 경고 아님: $($gap.Title)"; Assert ($gap.Title -match '이상 없음') $gap.Title
    Assert-Eq $gap.Minutes 0.2 '공백(1시간)은 기록 길이에서 뺌'; Assert-Eq $gap.GapMin 60 '공백 길이'; Assert ($gap.Detail -match '기록 공백 1 번') '참고로 남김'
    $d = New-Scenario @{ NvLogs = @($gap) }
    Assert (-not @(@((Get-Diagnosis -Data $d).Findings) | Where-Object { $_.Title -match 'GPU 상시' -and $_.Level -ne 'info' }).Count) '진단 점수에 반영 안 함'
    $two = Read-NvLogAnalysis (New-NvMultiFile 'nv_two_hot.csv' 2 30 90)
    Assert-Eq $two.Gpus 2 '두 장'; Assert-Eq $two.HotSec 60 '고온 시간은 시각 기준 (두 장이어도 30번 × 2초)'; Assert-Eq $two.Minutes 1 '길이'
    $three = Read-NvLogAnalysis (New-NvMultiFile 'nv_three.csv' 3 31 89)
    Assert-Eq $three.HotSec 62 '세 장이어도 측정 간격 2초'; Assert-Eq $three.Rows 93 '줄 수'; Assert-Eq $three.Gaps 0 '공백 없음'
}
It 'GPU 상시 기록: 블루스크린·절전·전원 버튼 꺼짐은 파워 문제로 보지 않음' {
    $a = Read-NvLogAnalysis (New-NvLogFile 'nv_cut3.csv' (Rep 5 @(72, 99, 230, '0x0', 16)))
    Assert (-not (Get-NvLogShutdownMatch $a @([ordered]@{ T = '2026-12-09T10:05:00'; Code = '0x116'; PowerButton = $false; Sleep = $false }))) '블루스크린 (코드 있음) 은 따로'
    Assert (-not (Get-NvLogShutdownMatch $a @([ordered]@{ T = '2026-12-09T10:05:00'; Code = ''; PowerButton = $false; Sleep = $true }))) '절전 중 꺼짐은 따로'
    $pbs = @([ordered]@{ T = '2026-12-09T10:05:00'; Code = ''; PowerButton = $true; Sleep = $false })
    Assert (Get-NvLogShutdownMatch $a $pbs) '전원 버튼 꺼짐은 찾되'
    $dx = Get-Diagnosis -Data (New-Scenario @{ NvLogs = @($a); Shutdowns = $pbs })
    Assert (-not @(@($dx.Findings) | Where-Object { $_.Title -match 'GPU 상시 기록: .*갑자기 꺼짐' }).Count) '갑자기 꺼짐(파워)으로 보지 않음'
    $f = @(@($dx.Findings) | Where-Object { $_.Title -eq 'GPU 상시 기록: 멈춘 뒤 전원 버튼으로 끈 기록' }); Assert-Eq $f.Count 1 '멈춤 후 강제 종료로 안내'; Assert-Eq $f[0].Level 'info' '참고'
    $old = $script:UiLang; $script:UiLang = 'en'
    try { foreach ($x in @($f[0].Title, $f[0].Detail)) { $e = Tr $x; Assert ($e -notmatch '[가-힣]') "영어: $e" } } finally { $script:UiLang = $old }
}
It 'GPU 상시 기록: 꺼짐 하나에는 꺼지기 직전 기록 하나만 (사이에 다른 기록·정상 종료가 있으면 제외, 기록 중인 파일 제외)' {
    $a = Read-NvLogAnalysis (New-NvLogFile 'nv_cut4.csv' (Rep 5 @(72, 99, 230, '0x0', 16)))
    $b = [ordered]@{ File = 'nv_later.csv'; Start = '2026-12-09T10:02:00'; End = '2026-12-09T10:03:00'; Clean = $false; Level = 'ok'; Title = 'GPU 상시 기록: 1 분 동안 이상 없음'; Last = [ordered]@{ TempC = 50; PowerW = 40; UtilPct = 5 }; MaxPowerW = 60; LimitW = 170 }
    $sd = @([ordered]@{ T = '2026-12-09T10:05:00'; Code = ''; PowerButton = $false; Sleep = $false })
    Assert (-not (Get-NvLogShutdownMatch $a $sd @($a, $b))) '그 뒤 다른 기록이 있으면 이 기록은 꺼지기 직전 기록이 아님'
    Assert (Get-NvLogShutdownMatch $b $sd @($a, $b)) '마지막 기록만'
    Assert (-not (Get-NvLogShutdownMatch $a $sd @($a) @([ordered]@{ T = '2026-12-09T10:01:00' }))) '그 사이 정상 종료(6006)가 있으면 재부팅으로 끝난 기록'
    $r = [ordered]@{}; foreach ($k in $a.Keys) { $r[$k] = $a[$k] }; $r.Recording = $true
    Assert (-not (Get-NvLogShutdownMatch $r $sd @($r))) '지금 기록 중인 파일은 끊긴 것이 아님'
    Assert-Eq (Get-NvLogEndText $r) '지금 기록 중' '기록 중 표시'; Assert-Eq (Get-NvLogEndText $a) '기록 끊김' '끊김 표시'
    $dx = Get-Diagnosis -Data (New-Scenario @{ NvLogs = @($a, $b); Shutdowns = $sd })
    $f = @(@($dx.Findings) | Where-Object { $_.Title -match 'GPU 상시 기록: .*갑자기 꺼짐' })
    Assert-Eq $f.Count 1 "꺼짐 1번 = 발견 1건: $(@($f | ForEach-Object { $_.Title }) -join ' / ')"
    Assert ($f[0].Title -match '낮은 부하') "전력 제한값 대비 낮은 전력(40/170 W)은 낮은 부하: $($f[0].Title)"
    $h = Tr (New-HtmlReport -Data (New-Scenario @{ NvLogs = @($r) }) -Dx (Get-Diagnosis -Data (New-Scenario @{ NvLogs = @($r) })))
    Assert ($h -match '지금 기록 중') '보고서 표에 기록 중'
    $old = $script:UiLang; $script:UiLang = 'en'; try { Assert-Eq (Tr '지금 기록 중') 'recording now' '영어' } finally { $script:UiLang = $old }
    Assert ((New-EmptyData).Contains('CleanShutdowns')) '정상 종료 기록 수집'
}
It 'GPU 상시 기록: 고부하 판정은 카드 전력 제한값 기준 (내내 한가하던 기록은 낮은 부하)' {
    $idle = Read-NvLogAnalysis (New-NvLogFile 'nv_idle.csv' (Rep 5 @(45, 8, 40, '0x0', 16)))
    Assert-Eq $idle.LimitW 170 '전력 제한값 읽음'
    $dx = Get-Diagnosis -Data (New-Scenario @{ NvLogs = @($idle); Shutdowns = @([ordered]@{ T = '2026-12-09T10:05:00'; Code = ''; PowerButton = $false; Sleep = $false }) })
    Assert (@(@($dx.Findings) | Where-Object { $_.Title -eq 'GPU 상시 기록: 낮은 부하에서 갑자기 꺼짐' }).Count) "내내 40 W 이던 기록: $(@($dx.Findings | ForEach-Object { $_.Title }) -join ' / ')"
    $hv = Read-NvLogAnalysis (New-NvLogFile 'nv_heavy.csv' (Rep 5 @(70, 40, 150, '0x0', 16)))
    $dx2 = Get-Diagnosis -Data (New-Scenario @{ NvLogs = @($hv); Shutdowns = @([ordered]@{ T = '2026-12-09T10:05:00'; Code = ''; PowerButton = $false; Sleep = $false }) })
    Assert (@(@($dx2.Findings) | Where-Object { $_.Title -match '고부하 중 갑자기 꺼짐' }).Count) '사용률이 낮아도 제한값의 75% 이상 전력이면 고부하'
}
It 'GPU 상시 기록: nvidia-smi 는 시간 제한을 두고 실행, 항목 시험·이어서 기록 설정' {
    if ($env:OS -eq 'Windows_NT') { $ok = @("$env:SystemRoot\System32\cmd.exe", '/c "echo nvok& exit 3"'); $slow = @("$env:SystemRoot\System32\ping.exe", '-n 30 127.0.0.1') }
    else { $ok = @('/bin/sh', '-c "echo nvok; exit 3"'); $slow = @('/bin/sleep', '30') }
    $r = Invoke-NvSmiQuery $ok[0] $ok[1] 60000
    Assert (-not $r.TimedOut) '제때 끝남'; Assert-Eq $r.ExitCode 3 '종료 코드'; Assert ($r.Out -match 'nvok') "출력: $($r.Out)"
    $sw = [Diagnostics.Stopwatch]::StartNew(); $r2 = Invoke-NvSmiQuery $slow[0] $slow[1] 1500; $sw.Stop()
    Assert $r2.TimedOut '응답 없으면 끝냄'; Assert ($sw.Elapsed.TotalSeconds -lt 15) "기다린 시간 $([int]$sw.Elapsed.TotalSeconds)초"
    $orig = ${function:Invoke-NvSmiQuery}
    try {
        Set-Item function:script:Invoke-NvSmiQuery { param($Nv, $Arguments, $TimeoutMs) if ($Arguments -match 'clocks_event_reasons') { [pscustomobject]@{ TimedOut = $false; ExitCode = 2; Out = 'Field "clocks_event_reasons.active" is not a valid field to query.' } } else { [pscustomobject]@{ TimedOut = $false; ExitCode = 0; Out = '2026/12/09 10:00:00.000, 0, RTX' } } }
        Assert-Eq (Get-NvLogFieldSet 'nv.exe') $script:NvLogFieldSets[1] '옛 드라이버는 다음 목록'
        Set-Item function:script:Invoke-NvSmiQuery { param($Nv, $Arguments, $TimeoutMs) [pscustomobject]@{ TimedOut = $true; ExitCode = -1; Out = '' } }
        $err = ''; try { [void](Get-NvLogFieldSet 'nv.exe') } catch { $err = $_.Exception.Message }; Assert ($err -match '응답하지 않습니다') "멈춘 드라이버: $err"
        Set-Item function:script:Invoke-NvSmiQuery { param($Nv, $Arguments, $TimeoutMs) [pscustomobject]@{ TimedOut = $false; ExitCode = 9; Out = 'No devices were found' } }
        $err = ''; try { [void](Get-NvLogFieldSet 'nv.exe') } catch { $err = $_.Exception.Message }; Assert ($err -match '읽지 못했습니다') "모두 실패하면 시작 안 함: $err"
    } finally { Set-Item function:script:Invoke-NvSmiQuery $orig }
    Assert-Eq (ConvertFrom-NvLogAuto 'E:\PCCheck_blackbox').Dir 'E:\PCCheck_blackbox' '옛 형식 (폴더 한 줄)'
    $j = ConvertFrom-NvLogAuto (ConvertTo-Json ([ordered]@{ Dir = 'E:\x'; FieldSet = $script:NvLogFieldSets[2] }) -Compress); Assert-Eq $j.Dir 'E:\x' '새 형식'; Assert-Eq $j.FieldSet $script:NvLogFieldSets[2] '항목 기억'
    Assert-Eq (ConvertFrom-NvLogAuto '{"Dir":"E:\\x","FieldSet":"timestamp\" & calc"}').FieldSet '' '모르는 항목 목록은 쓰지 않음 (명령줄에 들어가므로)'
    $oldWd = $script:WorkDir; $oldR = $script:BlackboxSearchRoots
    $usb = Join-Path $OutDir ('nvauto_' + [guid]::NewGuid().ToString('N'))
    try {
        $script:WorkDir = Join-Path $OutDir ('wda_' + [guid]::NewGuid().ToString('N'))
        $script:BlackboxSearchRoots = @($usb)
        Assert-Eq (Get-NvLogAutoConfig) $null '켜 둔 적 없음'
        $dir = Join-Path $usb 'PCCheck_blackbox'; [void][IO.Directory]::CreateDirectory($dir)
        [IO.File]::WriteAllText((Join-Path $dir (Get-NvLogMarkerName)), (ConvertTo-Json ([ordered]@{ Dir = 'Z:\old'; FieldSet = $script:NvLogFieldSets[0] }) -Compress))
        $c = Get-NvLogAutoConfig
        Assert-Eq $c.Dir $dir '작업 폴더가 지워진 노하드 PC: USB 표시 파일로 (찾은 곳에)'; Assert-Eq $c.FieldSet $script:NvLogFieldSets[0] '항목'
        [void][IO.Directory]::CreateDirectory($script:WorkDir); [IO.File]::WriteAllText((Get-NvLogAutoPath), 'D:\local')
        Assert-Eq (Get-NvLogAutoConfig).Dir 'D:\local' '작업 폴더 설정이 먼저'
    } finally { $script:WorkDir = $oldWd; $script:BlackboxSearchRoots = $oldR }
    $src = [IO.File]::ReadAllText((Join-Path $root 'PCCheck.ps1'))
    Assert ($src -match "(?s)WaitForExit\(1500\).*?WriteAllText\(\(Get-NvLogStatePath\)") '바로 끝난 nvidia-smi 는 기록 중으로 저장하지 않음'
    Assert ($src -match "New-Object Threading\.Mutex\(\`$false, 'Local\\PCCheck_nvlog'\)") '두 번 열어도 기록 하나'
    $old = $script:UiLang; $script:UiLang = 'en'
    try {
        foreach ($x in @('nvidia-smi 가 응답하지 않습니다 (그래픽 드라이버 멈춤). 재부팅한 뒤 다시 시도하세요.', 'nvidia-smi 가 그래픽카드 정보를 읽지 못했습니다.', 'GPU 상시 기록을 시작하는 중입니다. 잠시 후 다시 시도하세요.', 'nvidia-smi 가 바로 종료되었습니다 (코드 1).', 'GPU 상시 기록: 부하 중 PCIe 연결 폭 줄어듦')) { $e = Tr $x; Assert ($e -notmatch '[가-힣]') "영어: $e" }
    } finally { $script:UiLang = $old }
}
It 'GPU 상시 기록: 재부팅 뒤 이어서 기록이 별도 실행 공간에서도 동작 (기억한 항목·폴더 전달)' {
    $oldWd = $script:WorkDir; $oF = ${function:Find-NvidiaSmi}; $oS = ${function:Start-NvLog}
    try {
        $script:WorkDir = Join-Path $OutDir ('wdr_' + [guid]::NewGuid().ToString('N')); [void][IO.Directory]::CreateDirectory($script:WorkDir)
        $dir = Join-Path $OutDir ('nvr_' + [guid]::NewGuid().ToString('N')); [void][IO.Directory]::CreateDirectory($dir)
        [IO.File]::WriteAllText((Get-NvLogAutoPath), (ConvertTo-Json ([ordered]@{ Dir = $dir; FieldSet = $script:NvLogFieldSets[1] }) -Compress))
        Set-Item function:script:Find-NvidiaSmi { return 'nvidia-smi.exe' }
        Set-Item function:script:Start-NvLog { param($Dir, $IntervalSec = 2, $FieldSet = '') [IO.File]::WriteAllText((Join-Path $script:WorkDir 'resume-probe.txt'), "$FieldSet|$Dir|$(@($script:NvLogFieldSets).Count)") }
        $j = Start-NvLogResumeJob; Assert $j '실행 공간 시작'
        try { [void]$j.PS.EndInvoke($j.Handle) } finally { $j.PS.Dispose(); $j.Rs.Dispose() }
        $p = Join-Path $script:WorkDir 'resume-probe.txt'
        Assert (Test-Path -LiteralPath $p) '이어서 기록을 시작함'
        Assert-Eq ([IO.File]::ReadAllText($p)) "$($script:NvLogFieldSets[1])|$dir|3" '기억한 항목 목록·폴더 그대로 (다시 시험하지 않음)'
    } finally { $script:WorkDir = $oldWd; Set-Item function:script:Find-NvidiaSmi $oF; Set-Item function:script:Start-NvLog $oS }
    # 이어서 기록에 쓰는 함수들이 읽는 $script: 변수는 모두 실행 공간에 넘어가야 함 (빠지면 실행 공간에서 $null)
    $fnames = @([regex]::Matches([IO.File]::ReadAllText((Join-Path $root 'PCCheck.ps1')), '(?m)^function ([\w-]+)') | ForEach-Object { $_.Groups[1].Value }); $seen = @{}; $q = New-Object System.Collections.Queue; $q.Enqueue('Resume-NvLogIfEnabled')   # 이 프로그램의 함수만 따라감 (Windows 의 Get-Disk 같은 기본 모듈 함수 제외)
    while ($q.Count) {
        $n = $q.Dequeue(); if ($seen.ContainsKey($n)) { continue }; $fi = Get-Item "function:$n" -ErrorAction SilentlyContinue; if (-not $fi) { continue }; $seen[$n] = $fi.Definition
        foreach ($m in [regex]::Matches($fi.Definition, '(?<![\w-])([A-Z][a-z]+-[A-Za-z]+)')) { if ($fnames -contains $m.Groups[1].Value) { $q.Enqueue($m.Groups[1].Value) } }
    }
    $ok = @($script:SharedVars) + @('HideName', 'BlackboxSearchRoots', 'UsbRootsCache')   # 앞의 둘은 실행 공간에 직접 넘김, 마지막은 캐시
    $miss = @($seen.Values | ForEach-Object { [regex]::Matches($_, '\$script:(\w+)') | ForEach-Object { $_.Groups[1].Value } } | Where-Object { $ok -notcontains $_ } | Select-Object -Unique)
    Assert-Eq ($miss -join ',') '' '실행 공간에 없는 변수'
    Assert ($seen.ContainsKey('Get-NvLogFieldSet') -and $seen.ContainsKey('Get-BlackboxSearchDirs')) "호출 함수 추적: $($seen.Keys -join ',')"
}
It 'GPU 상시 기록 분석: 감속 신호는 측정 단위 (GPU 여러 장의 한 번 신호는 무시), 시계가 뒤로 가도 끝·마지막 상태는 파일 끝 기준' {
    $mk = { param($name, $gpus, $hexAt, $hex, $temp)
        $p = Join-Path $OutDir $name; $l = @($script:NvHdr); $t = Get-Date '2026-12-09T10:00:00'
        for ($s = 0; $s -lt 31; $s++) { $t = $t.AddSeconds(2); for ($g = 0; $g -lt $gpus; $g++) { $h = $(if ($hexAt -contains $s) { $hex } else { '0x0' }); $l += ('{0}, {1}, RTX, {2}, 90, 200, 300.00, 1800, 2000, 12288, 40, P2, {3}, 4, 16' -f $t.ToString('yyyy/MM/dd HH:mm:ss.fff', [Globalization.CultureInfo]::InvariantCulture), $g, $temp, $h) } }
        [IO.File]::WriteAllLines($p, [string[]]$l); Read-NvLogAnalysis $p }
    Assert-Eq (& $mk 'nv_m_slow.csv' 3 @(20) '0x0000000000000008' 60).Level 'ok' 'GPU 3장 한 번 HWSLOW'
    Assert-Eq (& $mk 'nv_m_pb.csv' 2 @(20) '0x0000000000000080' 60).Level 'ok' 'GPU 2장 한 번 PBRAKE'
    Assert-Eq (& $mk 'nv_m_th.csv' 3 @(20) '0x0000000000000040' 80).Level 'ok' 'GPU 3장 한 번 HWTHERM'
    Assert-Eq (& $mk 'nv_m_slow3.csv' 3 @(5, 10, 20) '0x0000000000000008' 60).Cause 'PSU' '세 번 측정에서 나오면 전원 신호'
    $b = Read-NvLogAnalysis (New-NvLogFile 'nv_back.csv' ((Rep 10 @(89, 99, 160, '0x0', 16)) + @(, @(50, 5, 30, '0x0', 16, -120)) + (Rep 5 @(50, 5, 30, '0x0', 16))))
    Assert-Eq $b.End '2026-12-09T09:58:30' '끝 = 파일 마지막 줄'; Assert-Eq $b.Last.TempC 50 '마지막 상태는 시계가 돌아간 뒤 값'; Assert-Eq $b.Last.PowerW 30 '전력'
    Assert-Eq $b.Minutes 0.5 '뒤로 간 구간은 길이에 더하지 않음 (18초 + 10초)'; Assert-Eq $b.Gaps 0 '공백 아님'
}
It 'GPU 상시 기록: 기록 뒤 첫 꺼짐이 블루스크린·절전이면 그 뒤 꺼짐과 잇지 않음, 빠른 시작 종료·다른 부팅도 확인' {
    $a = Read-NvLogAnalysis (New-NvLogFile 'nv_cut5.csv' (Rep 5 @(70, 99, 200, '0x0', 16)))
    $pl = [ordered]@{ T = '2026-12-09T10:16:00'; Code = ''; PowerButton = $false; Sleep = $false }
    Assert (Get-NvLogShutdownMatch $a @($pl)) '꺼짐만 있으면 연결'
    Assert (-not (Get-NvLogShutdownMatch $a @($pl, [ordered]@{ T = '2026-12-09T10:01:00'; Code = '0x116'; PowerButton = $false; Sleep = $false }))) '블루스크린으로 끝난 기록 → 다음 부팅의 꺼짐과 무관'
    Assert (-not (Get-NvLogShutdownMatch $a @([ordered]@{ T = '2026-12-09T10:05:00'; Code = ''; PowerButton = $false; Sleep = $true }, $pl))) '절전 중 꺼짐 뒤의 꺼짐도 무관'
    Assert (-not (Get-NvLogShutdownMatch $a @($pl) @($a) @([ordered]@{ T = '2026-12-09T10:00:30' }))) '종료 시작(109, 빠른 시작 종료) 뒤면 무관'
    Assert (-not (Get-NvLogShutdownMatch $a @($pl) @($a) @() @([ordered]@{ T = '2026-12-09T10:05:00' }))) '그 사이 다른 부팅이 있으면 무관'
    Assert (Get-NvLogShutdownMatch $a @($pl) @($a) @() @([ordered]@{ T = '2026-12-09T10:15:30' })) '꺼짐을 기록한 그 부팅은 괜찮음'
    $dx = Get-Diagnosis -Data (New-Scenario @{ NvLogs = @($a); Shutdowns = @($pl, [ordered]@{ T = '2026-12-09T10:01:00'; Code = '0x116'; PowerButton = $false; Sleep = $false }) })
    Assert (-not @(@($dx.Findings) | Where-Object { $_.Title -match 'GPU 상시 기록: .*갑자기 꺼짐' }).Count) '블루스크린을 파워 꺼짐으로 보지 않음'
    Assert ((New-EmptyData).Contains('Boots')) '부팅 기록 수집'
    $src = [IO.File]::ReadAllText((Join-Path $root 'PCCheck.ps1'))
    Assert ($src -match "Get-EventsSafe 'System' 109 'Microsoft-Windows-Kernel-Power'") '종료 시작 이벤트'; Assert ($src -match "Get-EventsSafe 'System' 27 'Microsoft-Windows-Kernel-Boot'") '부팅 이벤트'
}
It 'GPU 상시 기록 분석: 시각이 깨진 줄이 GPU 여러 장 측정 사이에 있어도 끝 시각이 그대로' {
    $p = Join-Path $OutDir 'nv_badts.csv'
    $row = { param($ts, $g) "$ts, $g, RTX, 60, 50, 100, 300.00, 1800, 2000, 12288, 40, P2, 0x0, 4, 16" }
    [IO.File]::WriteAllLines($p, [string[]]@($script:NvHdr, (& $row '2026/12/09 10:00:02.000' 0), (& $row '2026/12/09 10:00:02.000' 1), (& $row '2026/12/09 10:00:04.000' 0), (& $row '2026/12/09 1?:00:04.000' 1), (& $row '2026/12/09 10:00:04.000' 1)))
    $a = Read-NvLogAnalysis $p
    Assert-Eq $a.End '2026-12-09T10:00:04' '끝 시각 (0001-01-01 아님)'; Assert-Eq $a.Rows 4 '깨진 줄만 건너뜀'; Assert-Eq $a.Last.Time '2026-12-09T10:00:04' '마지막 상태 시각'
}
It 'GPU 상시 기록: 기록 중 시계가 뒤로 가도 그 기록을 시작한 부팅을 중간 부팅으로 보지 않음' {
    # 부팅 10:09:30 (시계 10분 빠름) → 기록 10:10:00~ → 시계가 10분 뒤로 → 10:08:00 까지 기록하다 꺼짐 → 다음 부팅 41 은 10:13:00
    $p = Join-Path $OutDir 'nv_back2.csv'; $l = @($script:NvHdr); $inv = [Globalization.CultureInfo]::InvariantCulture
    foreach ($ts in @('10:10:00', '10:10:02', '10:10:04', '10:01:00', '10:01:02', '10:08:00')) { $l += "2026/12/09 $ts.000, 0, RTX, 70, 99, 220, 250.00, 1800, 2000, 12288, 40, P2, 0x0, 4, 16" }
    [IO.File]::WriteAllLines($p, [string[]]$l); $a = Read-NvLogAnalysis $p
    Assert-Eq $a.End '2026-12-09T10:08:00' '끝 = 파일 끝'; Assert-Eq $a.Start '2026-12-09T10:10:00' '시작'
    $sd = @([ordered]@{ T = '2026-12-09T10:13:00'; Code = ''; PowerButton = $false; Sleep = $false })
    Assert (Get-NvLogShutdownMatch $a $sd @($a) @() @([ordered]@{ T = '2026-12-09T10:09:30' })) '이 기록을 시작한 부팅은 중간 부팅이 아님'
    Assert (-not (Get-NvLogShutdownMatch $a $sd @($a) @() @([ordered]@{ T = '2026-12-09T10:10:30' }))) '시작 뒤의 다른 부팅은 여전히 제외'
}
It '근거 없는 판정 바로잡기: 디스크 마모 98% 는 나쁨 아님 (보증 쓰기량 추정), 상태 이상만 나쁨' {
    Assert-Eq (Get-DiskStatus ([ordered]@{ Media = 'SSD'; Health = 'Healthy'; WearPct = 98 })) '주의' '마모 98 + 정상 → 주의'
    Assert-Eq (Get-DiskStatus ([ordered]@{ Media = 'SSD'; Health = 'Healthy'; WearPct = 100 })) '주의' '마모 100 + 정상 → 주의'
    Assert-Eq (Get-DiskStatus ([ordered]@{ Media = 'SSD'; Health = 'Unhealthy'; WearPct = 98 })) '나쁨' '상태 이상 → 나쁨'
    Assert-Eq (Get-DiskStatus ([ordered]@{ Media = 'SSD'; Health = 'Healthy'; WearPct = 79 })) '좋음' '마모 79 → 좋음'
    $d = New-Scenario @{}; $d.Disks[0].WearPct = 95
    $f = @(@((Get-Diagnosis -Data $d).Findings) | Where-Object { $_.Title -match 'SSD 수명 소진' })
    Assert ($f.Count -eq 1 -and $f[0].Detail -match '고장이라는 뜻은 아니지만') "안내 문구: $($f[0].Detail)"
    $old = $script:UiLang; $script:UiLang = 'en'
    try { $e = Tr "$($f[0].Title) $($f[0].Detail)"; Assert ($e -notmatch '[가-힣]') "영어: $e" } finally { $script:UiLang = $old }
}
It '블루스크린 매개변수: 부호 확장된 NTSTATUS (0xffffffffc0000005) 도 해석 (WinDbg·이벤트 표기)' {
    Assert-Eq (ConvertTo-NtStatus '0xffffffffc0000005') ([uint32]3221225477) '부호 확장'
    Assert-Eq (ConvertTo-NtStatus '0xc0000005') ([uint32]3221225477) '32비트'
    Assert-Eq (ConvertTo-NtStatus '0x00000000c0000005') ([uint32]3221225477) '0 으로 채운 64비트'
    Assert-Eq (ConvertTo-NtStatus ([uint64]18446744072635809797)) ([uint32]3221225477) '부호 없는 64비트 숫자'
    Assert-Eq (ConvertTo-NtStatus ([int]-1073741819)) ([uint32]3221225477) '음수 Int32'
    Assert ($null -eq (ConvertTo-NtStatus '-1073741819')) '16진수가 아닌 문자열'
    Assert-Eq (ConvertTo-NtStatus '0x5') ([uint32]5) '작은 값'
    Assert ($null -eq (ConvertTo-NtStatus 'zz')) '숫자 아님'; Assert ($null -eq (ConvertTo-NtStatus $null)) '빈 값'; Assert ($null -eq (ConvertTo-NtStatus '')) '빈 문자열'
    Assert ((Get-BugParamHint '0x1e' @('0xffffffffc0000005', '0xfffff8023c5a1b2b', '0x0000000000000000', '0xffffffffffffffff')) -match 'Access violation') '0x1E 부호 확장'
    Assert ((Get-BugParamHint '0x3b' @('0x00000000c0000005', '0xfffff80245a3c1d0', '0xffffb30f6d2a6920', '0x0000000000000000')) -match 'Access violation') '0x3B 0 확장'
    Assert ((Get-BugParamHint '0x7e' @('0xffffffff80000003', '0x0', '0x0', '0x0')) -match '디버그 중단점') '0x80000003 부호 확장'
    Assert-Eq (Get-BugParamHint '0x1e' @('0xffffffffc0000094', '0x0', '0x0', '0x0')) '' '모르는 상태 값은 빈 값'
}
It '노트북 배터리: 어댑터 연결 여부 (낮음·매우 낮음은 배터리 사용, 모르면 잔량만, PowerOnline 우선)' {
    foreach ($s in 1, 4, 5) { Assert-Eq (ConvertTo-OnAc $s $null) $false "상태 $s → 배터리로 사용" }
    foreach ($s in 2, 3, 6, 7, 8, 9) { Assert-Eq (ConvertTo-OnAc $s $null) $true "상태 $s → 어댑터" }
    foreach ($s in @(10, 11, $null, '[N/A]', '')) { Assert ($null -eq (ConvertTo-OnAc $s $null)) "상태 '$s' → 모름" }
    Assert-Eq (ConvertTo-OnAc 1 $true) $true 'PowerOnline 우선 (연결)'; Assert-Eq (ConvertTo-OnAc 2 $false) $false 'PowerOnline 우선 (분리)'
    Assert-Eq (ConvertTo-OnAc '4' $null) $false '문자 숫자'
    $t = Get-MonitorText ([ordered]@{ CpuPct = 5; BatteryPct = 64; OnAC = $null }) @{}
    Assert ($t -match '배터리 64%' -and $t -notmatch '어댑터|배터리로 사용') "모르면 잔량만: $t"
    Assert ((Get-MonitorText ([ordered]@{ CpuPct = 5; BatteryPct = 12; OnAC = (ConvertTo-OnAc 4 $null) }) @{}) -match '배터리 12% · 배터리로 사용 중') '낮음(4) 은 배터리로 사용 중'
    $old = $script:UiLang; $script:UiLang = 'en'
    try { $e = Get-MonitorText ([ordered]@{ CpuPct = 5; BatteryPct = 64; OnAC = $null }) @{}; Assert ($e -notmatch '[가-힣]') "영어: $e" } finally { $script:UiLang = $old }
}
It '블랙박스: 한 번 순간 신호·기록 오류로 과열·파워를 넘겨짚지 않음 (GPU 상시 기록 분석과 같은 규칙)' {
    Assert (Get-GpuPsuSignal 2 0) 'PBRAKE 2번 → 전원 신호'; Assert (Get-GpuPsuSignal 0 3) '순수 HWSLOW 3번 → 전원 신호'
    Assert (-not (Get-GpuPsuSignal 1 2)) '1+2 번은 아님'; Assert (-not (Get-GpuPsuSignal 0 0)) '없음'
    $a = Read-BlackboxAnalysis (New-Bb2File 'p13a.csv' ((Rep 20 @('cpu', 100, 98, 50, 1, 30, '', 0, '')) + @(, @('cpu', 100, 45, 50, 1, 30, '', 0, ''))) -Stop)
    Assert-Eq $a.Level 'ok' '한 번 클럭 하락은 이상 없음'; Assert (-not (@($a.Notes) -match '클럭').Count) '클럭 메모 없음'
    $a1 = Read-BlackboxAnalysis (New-Bb2File 'p13b.csv' (Rep 6 @('cpu', 100, 45, 60, 1, 30, '', 0, '')) -Stop)
    Assert-Eq $a1.Cause 'THERMAL' '지속 하락은 과열'; Assert-Eq $a1.Level 'warn' '경고'
    Assert ($a1.Detail -match 'CPU 부하 중 측정 6번에서 클럭이 60% 아래 \(최저 45%\)') "문구(초가 아니라 측정 횟수): $($a1.Detail)"
    Assert ($a1.Title -match '온도 제한·클럭 하락' -and $a1.Title -notmatch '이상 없음|전 단계 통과') "경고면 제목도 경고: $($a1.Title)"
    $a1b = Read-BlackboxAnalysis (New-Bb2File 'p13b2.csv' ((Rep 40 @('cpu', 100, 98, 50, 1, 30, '', 0, '')) + (Rep 6 @('cpu', 100, 50, 50, 1, 30, '', 0, ''))) -Stop)
    Assert-Eq $a1b.Level 'ok' '측정 46번 중 6번(20% 미만)은 참고 안 함'
    $a1c = Read-BlackboxAnalysis (New-Bb2File 'p13b3.csv' ((Rep 20 @('cpu', 100, 98, 50, 1, 30, '', 0, '')) + (Rep 6 @('cpu', 100, 50, 50, 1, 30, '', 0, ''))) -Stop)
    Assert-Eq $a1c.Cause 'THERMAL' '측정 26번 중 6번(20% 이상, 5번 이상)은 과열'
    $a2 = Read-BlackboxAnalysis (New-Bb2File 'p13c.csv' ((Rep 20 @('gpu', 5, 100, 70, 99, 250, '', 0, '')) + @(, @('gpu', 5, 100, 70, 99, 250, 'HWSLOW', 0, ''))) -Stop)
    Assert-Eq $a2.Level 'ok' '한 번 감속은 이상 없음'; Assert ($a2.Detail -match '하드웨어 감속') '참고 메모는 남김'; Assert-Eq $a2.Cause '' '원인 없음'
    $a3 = Read-BlackboxAnalysis (New-Bb2File 'p13d.csv' (Rep 5 @('gpu', 5, 100, 88, 99, 250, 'HWSLOW+HWTHERM', 0, '')) -Stop)
    Assert-Eq $a3.Cause 'THERMAL' '과열과 함께 켜진 감속은 과열 (파워 아님)'; Assert-Eq $a3.Level 'warn' '경고'
    Assert ($a3.Title -match '온도 제한' -and $a3.Title -notmatch '이상 없음|전 단계 통과') "제목: $($a3.Title)"
    $a4 = Read-BlackboxAnalysis (New-Bb2File 'p13e.csv' ((Rep 10 @('gpu', 5, 100, 70, 99, 250, '', 0, '')) + (Rep 3 @('gpu', 5, 100, 70, 99, 250, 'HWSLOW', 0, ''))) -Stop)
    Assert-Eq $a4.Cause 'PSU' '낮은 온도의 순수 감속 3번은 파워'; Assert-Eq $a4.Level 'warn' '경고'
    $a4b = Read-BlackboxAnalysis (New-Bb2File 'p13e2.csv' ((Rep 10 @('gpu', 5, 100, 86, 99, 250, '', 0, '')) + (Rep 3 @('gpu', 5, 100, 86, 99, 250, 'HWSLOW', 0, ''))) -Stop)
    Assert-Eq $a4b.Cause 'THERMAL' '85°C 이상에서 이어진 감속은 파워가 아니라 과열'; Assert-Eq $a4b.Level 'warn' '이상 없음으로 사라지지 않음'
    $a5 = Read-BlackboxAnalysis (New-Bb2File 'p13f.csv' ((Rep 10 @('gpu', 5, 100, 80, 99, 250, '', 0, '')) + @(, @('gpu', 5, 100, 83, 99, 250, 'SWTHERM', 0, ''))) -Stop)
    Assert-Eq $a5.Level 'ok' '한 번 온도 제한은 참고'
    $a5b = Read-BlackboxAnalysis (New-Bb2File 'p13f2.csv' ((Rep 10 @('gpu', 5, 100, 80, 99, 250, '', 0, '')) + (Rep 3 @('gpu', 5, 100, 84, 99, 250, 'SWTHERM', 0, ''))) -Stop)
    Assert-Eq $a5b.Cause 'THERMAL' '3번 이상 온도 제한은 과열 경고'; Assert ($a5b.Title -notmatch '이상 없음') "제목: $($a5b.Title)"
    $a6 = Read-BlackboxAnalysis (New-Bb2File 'p13g.csv' ((Rep 5 @('cpu', 100, 98, 50, 1, 30, '', 0, '')) + @(, @('cpu', 100, 98, 50, 1, 30, '', 0, 'LOGERR'))) -Stop)
    Assert-Eq $a6.Level 'warn' '기록 오류는 경고'; Assert-Eq $a6.Cause '' '원인 없음 (파워 아님)'
    Assert ($a6.Title -match '일부 단계를 확인하지 못함') "제목: $($a6.Title)"
    $d = New-Scenario @{}; $d.Blackbox = @($a6); $dx = Get-Diagnosis -Data $d
    Assert (-not (@($dx.Causes) | Where-Object { $_.Key -eq 'PSU' })) '기록 오류로 파워 점수 없음'
    Assert (@($dx.Findings) | Where-Object { $_.Category -eq 'META' -and $_.Title -match '블랙박스' }) '원인 없는 안내로 표시'
    $old = $script:UiLang; $script:UiLang = 'en'
    try { foreach ($x in $a1, $a2, $a3, $a4, $a4b, $a5b, $a6) { $e = Tr "$($x.Title) $($x.Detail)"; Assert ($e -notmatch '[가-힣]') "영어: $e" } } finally { $script:UiLang = $old }
}
It '권장 방법 대비: GPU 부하 도구가 시작되지 못했으면 VRAM 시간 충족 아님 (JSON 으로 다시 읽어도)' {
    $an = [ordered]@{ Stages = @([ordered]@{ Key = 'gpu'; Rows = 420 }); VramPassed = $false; Events = @{ GPUFAIL = 1 } }
    $row = @(Get-RecommendationCheck $an) | Where-Object { $_.Test -eq 'VRAM 검사' }
    Assert (-not $row.Ok) 'GPU 도구 시작 실패면 미달'; Assert ($row.Got -match '7 분 · 시작 실패') "표시: $($row.Got)"; Assert-Eq $row.Result '권장 미달' '판정'
    $j = ConvertTo-Json -InputObject $an -Depth 5 | ConvertFrom-Json
    Assert (-not (@(Get-RecommendationCheck $j) | Where-Object { $_.Test -eq 'VRAM 검사' }).Ok) 'JSON 으로 다시 읽어도 미달'
    $an2 = [ordered]@{ Stages = @([ordered]@{ Key = 'gpu'; Rows = 420 }); VramPassed = $false; Events = @{} }
    Assert ((@(Get-RecommendationCheck $an2) | Where-Object { $_.Test -eq 'VRAM 검사' }).Ok) '정상 7분은 충족'
    $an3 = [ordered]@{ Stages = @([ordered]@{ Key = 'gpu'; Rows = 300 }); VramPassed = $true; Events = @{ GPUSTART = 1; VRAMPASS = 1 } }
    Assert ((@(Get-RecommendationCheck $an3) | Where-Object { $_.Test -eq 'VRAM 검사' }).Ok) 'PASSed 는 충족'
    $old = $script:UiLang; $script:UiLang = 'en'
    try { $e = Tr $row.Got; Assert ($e -notmatch '[가-힣]') "영어: $e" } finally { $script:UiLang = $old }
}
It 'Windows 기록 범위: Get-WinEvent 실패 이유 분류, 읽기 결과 기록(상한·권한), WHEA 17 분리 질의' {
    $mk = { param($id, $ex) New-Object System.Management.Automation.ErrorRecord($ex, $id, [System.Management.Automation.ErrorCategory]::ObjectNotFound, $null) }
    Assert-Eq (Get-EventQueryStatus (& $mk 'NoMatchingEventsFound,Microsoft.PowerShell.Commands.GetWinEventCommand' (New-Object Exception 'x'))) 'none' '기록 없음'
    Assert-Eq (Get-EventQueryStatus (& $mk 'NoMatchingLogsFound,Microsoft.PowerShell.Commands.GetWinEventCommand' (New-Object Exception 'x'))) 'missing' '로그 없음'
    Assert-Eq (Get-EventQueryStatus (& $mk 'NoMatchingProvidersFound,Microsoft.PowerShell.Commands.GetWinEventCommand' (New-Object Exception 'x'))) 'missing' '공급자 없음'
    Assert-Eq (Get-EventQueryStatus (& $mk 'System.UnauthorizedAccessException,Microsoft.PowerShell.Commands.GetWinEventCommand' (New-Object UnauthorizedAccessException 'denied'))) 'denied' '권한 없음'
    Assert-Eq (Get-EventQueryStatus (& $mk 'X' (New-Object Exception 'wrap', (New-Object UnauthorizedAccessException 'in')))) 'denied' '안쪽 예외가 권한 없음'
    Assert-Eq (Get-EventQueryStatus (& $mk 'System.Diagnostics.Eventing.Reader.EventLogException,Microsoft.PowerShell.Commands.GetWinEventCommand' (New-Object Exception 'x'))) 'error' '그 밖'
    Assert-Eq (Get-EventQueryStatus $null) 'ok' '성공'
    $x = New-EventXPath 'Microsoft-Windows-WHEA-Logger' ((Get-Date).AddDays(-30)) @(17)
    Assert ($x -match "^\*\[System\[Provider\[@Name='Microsoft-Windows-WHEA-Logger'\] and EventID!=17 and TimeCreated\[timediff\(@SystemTime\) <= (\d+)\]\]\]$") "XPath: $x"
    Assert ([int64]$Matches[1] -ge 2591990000 -and [int64]$Matches[1] -le 2592100000) '30일 = 2592000000 ms'
    $old = $script:EventQueryStats
    try {
        function Get-WinEvent { param($FilterHashtable, $MaxEvents, $ErrorAction, $LogName, $FilterXPath)
            $script:LastWinEventArgs = @{ H = $FilterHashtable; X = $FilterXPath; M = $MaxEvents }
            if ($script:FakeWinEvent -eq 'denied') { throw (New-Object System.Management.Automation.ErrorRecord((New-Object UnauthorizedAccessException 'Attempted to perform an unauthorized operation.'), 'System.UnauthorizedAccessException,Microsoft.PowerShell.Commands.GetWinEventCommand', [System.Management.Automation.ErrorCategory]::NotSpecified, $null)) }
            if ($script:FakeWinEvent -eq 'none') { throw (New-Object System.Management.Automation.ErrorRecord((New-Object Exception 'No events were found that match the specified selection criteria.'), 'NoMatchingEventsFound,Microsoft.PowerShell.Commands.GetWinEventCommand', [System.Management.Automation.ErrorCategory]::ObjectNotFound, $null)) }
            return @(1..$MaxEvents | ForEach-Object { [pscustomobject]@{ Id = 17; TimeCreated = (Get-Date).AddMinutes(-$_) } })
        }
        $script:EventQueryStats = [System.Collections.Generic.List[object]]::new()
        $script:FakeWinEvent = 'full'; $r = @(Get-EventsSafe 'System' 17 'Microsoft-Windows-WHEA-Logger' ((Get-Date).AddDays(-30)) 5)
        Assert-Eq $r.Count 5 '읽은 기록'; Assert-Eq $script:LastWinEventArgs.H.Id 17 '해시 필터 ID'
        $script:FakeWinEvent = 'denied'; $r2 = @(Get-EventsSafe 'System' @(7, 11) 'disk' ((Get-Date).AddDays(-30)))
        Assert-Eq $r2.Count 0 '권한 없으면 빈 배열'
        $script:FakeWinEvent = 'none'; $null = Get-EventsSafe 'System' 6008 'EventLog' ((Get-Date).AddDays(-30))
        $script:FakeWinEvent = 'full'; $null = Get-EventsSafe 'System' $null 'Microsoft-Windows-WHEA-Logger' ((Get-Date).AddDays(-30)) 3 'XQ'
        Assert-Eq $script:LastWinEventArgs.X 'XQ' 'XPath 질의 사용'; Assert ($null -eq $script:LastWinEventArgs.H) 'XPath 일 때 해시 필터 없음'
        $st = @($script:EventQueryStats.ToArray())
        Assert-Eq $st.Count 4 '질의마다 기록'
        Assert ($st[0].Capped -and $st[0].Status -eq 'ok' -and $st[0].Count -eq 5) '상한 도달'
        Assert-Eq $st[1].Status 'denied' '권한 없음 기록'; Assert-Eq $st[1].Ids '7,11' 'ID 목록'
        Assert (-not $st[2].Capped -and $st[2].Status -eq 'none') '기록 없음은 정상'
        $script:EventQueryStats = $null; $null = Get-EventsSafe 'System' 41 'x' ((Get-Date).AddDays(-1))   # 수집 밖에서는 기록하지 않음 (오류 없이)
    } finally { $script:EventQueryStats = $old; Remove-Item function:Get-WinEvent -ErrorAction SilentlyContinue; $script:FakeWinEvent = $null }
    $src = [IO.File]::ReadAllText((Join-Path $root 'PCCheck.ps1'))
    Assert ($src -match "Get-EventsSafe 'System' 17 'Microsoft-Windows-WHEA-Logger' \`$since\) \+ @\(Get-EventsSafe 'System' \`$null 'Microsoft-Windows-WHEA-Logger' \`$since 500 \(New-EventXPath 'Microsoft-Windows-WHEA-Logger' \`$since @\(17\)\)\)") 'WHEA 17 과 나머지를 따로'
    Assert ($src -match "Get-EventsSafe 'System' 104 'Microsoft-Windows-Eventlog'") '기록 지움(104) 수집'
}
It 'Windows 기록 범위: 실제로 남은 기간 계산 (지워짐·설치 뒤·크기 한도), 예전 JSON 은 그대로' {
    $base = { param($cov, $inst) $d = New-Scenario @{}; $d.LogCoverage = $cov; if ($inst) { $d.System.InstallDate = $inst }; $d }
    Assert ($null -eq (Get-LogCoverage (New-Scenario @{}))) '기록 범위 없음(예전 JSON) → $null'
    $c = Get-LogCoverage (& $base ([ordered]@{ System = [ordered]@{ Oldest = (T 3); Records = 900; SizeMB = 1.1; MaxMB = 20; Full = $false }; Clears = @([ordered]@{ T = (T 3); Channel = 'System' }) }))
    Assert-Eq $c.Reason 'cleared' '지워짐'; Assert-Eq $c.CoveredDays 3 '3일'; Assert-Eq $c.Requested 30 '요청 30일'
    Assert-Eq $c.ClearT ((Get-Date '2026-11-11T12:00:00').ToString('yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture)) '지운 시각'
    $c2 = Get-LogCoverage (& $base ([ordered]@{ System = [ordered]@{ Oldest = (T 10); Records = 5000; SizeMB = 4; MaxMB = 20; Full = $false }; Clears = @() }) (T 10 30))
    Assert-Eq $c2.Reason 'install' '설치 뒤'; Assert-Eq $c2.CoveredDays 10 '10일'
    $c3 = Get-LogCoverage (& $base ([ordered]@{ System = [ordered]@{ Oldest = (T 12); Records = 60000; SizeMB = 20; MaxMB = 20; Full = $true }; Clears = @() }))
    Assert-Eq $c3.Reason 'size' '크기 한도'; Assert-Eq $c3.CoveredDays 12 '12일'
    $c4 = Get-LogCoverage (& $base ([ordered]@{ System = [ordered]@{ Oldest = (T 90); Records = 9000; SizeMB = 8; MaxMB = 20; Full = $false }; Clears = @([ordered]@{ T = (T 5); Channel = 'Setup' }, [ordered]@{ T = (T 40); Channel = 'System' }) }))
    Assert-Eq $c4.CoveredDays 30 '오래된 기록이 충분하면 요청 기간 전체 (다른 로그·기간 밖 지움은 무시)'; Assert-Eq $c4.Reason '' '이유 없음'
    $c5 = Get-LogCoverage (& $base ([ordered]@{ System = [ordered]@{ Oldest = (T 60); SizeMB = 8; MaxMB = 20 }; Clears = @([ordered]@{ T = (T 2); Channel = 'Application' }) }))
    Assert (($c5.Reason -eq '') -and $c5.CoveredDays -eq 30 -and $c5.AppClearT -and -not $c5.ClearT) 'Application 기록만 지운 것은 System 기록 범위를 줄이지 않음 (따로 표시)'
    $c6 = Get-LogCoverage (& $base ([ordered]@{ System = [ordered]@{ Oldest = (T 0.2); SizeMB = 0.1; MaxMB = 20 }; Clears = @([ordered]@{ T = (T 0.2); Channel = 'System' }) }))
    Assert-Eq $c6.CoveredDays 0 '하루 미만'
    $j = RoundTrip (& $base ([ordered]@{ System = [ordered]@{ Oldest = (T 3); Records = 900; SizeMB = 1.1; MaxMB = 20; Full = $false }; Clears = @([ordered]@{ T = (T 3); Channel = 'System' }) }))
    Assert-Eq (Get-LogCoverage $j).CoveredDays 3 'JSON 으로 다시 읽어도'
}
It 'Windows 기록 범위: 7일 안에 지워지면 판단 보류, 오래전에 지워지면 남은 기간만 문제 없음 (영어)' {
    $d = New-Scenario @{}; $d.LogCoverage = [ordered]@{ System = [ordered]@{ Oldest = (T 2); Records = 300; SizeMB = 0.5; MaxMB = 20; Full = $false }; Clears = @([ordered]@{ T = (T 2); Channel = 'System' }) }
    $dx = Get-Diagnosis -Data $d
    Assert-Eq $dx.Grade '판단 보류 (Windows 기록이 지워짐)' '최근에 지워짐 → 판단 보류'; Assert-Eq (Get-ResultExitCode $dx) 1 '종료 코드 1'
    $f = @(@($dx.Findings) | Where-Object { $_.Title -match '^Windows 기록이 최근' })
    Assert ($f.Count -eq 1 -and $f[0].Level -eq 'warn' -and $f[0].Penalty -eq 0) '감점 없는 경고'; Assert ($f[0].Title -match '최근 2 일 분량만 남아 있음 \(요청 30 일\)') "제목: $($f[0].Title)"
    Assert ($f[0].Detail -match '에 기록이 지워짐') '이유'
    Assert (-not (@($dx.Findings) | Where-Object { $_.Category -eq 'OK' })) "'문제 없음' 카드 없음"
    $bb = New-Scenario @{}; $bb.LogCoverage = $d.LogCoverage; $bb.Blackbox = @([ordered]@{ Level = 'ok'; Cause = ''; Title = '블랙박스: 테스트 37 분 동안 이상 없음'; End = (T 1) })
    Assert-Eq (Get-Diagnosis -Data $bb).Grade '양호' '블랙박스로 직접 확인했으면 판단 보류 아님'
    $d2 = New-Scenario @{}; $d2.LogCoverage = [ordered]@{ System = [ordered]@{ Oldest = (T 20); Records = 3000; SizeMB = 3; MaxMB = 20; Full = $false }; Clears = @([ordered]@{ T = (T 20); Channel = 'System' }) }
    $dx2 = Get-Diagnosis -Data $d2
    Assert-Eq $dx2.Grade '양호' '오래전에 지워짐 → 양호'
    Assert (@($dx2.Findings) | Where-Object { $_.Level -eq 'info' -and $_.Title -match '최근 20 일 분량만' }) '안내'
    $ok = @(@($dx2.Findings) | Where-Object { $_.Category -eq 'OK' })[0]
    Assert-Eq $ok.Title '최근 20 일간 심각한 문제 기록 없음 (남아 있는 기록 기준)' '남은 기간만'
    $d3 = New-Scenario @{}; $d3.LogCoverage = [ordered]@{ System = [ordered]@{ Oldest = (T 12); Records = 60000; SizeMB = 20; MaxMB = 20; Full = $true }; Clears = @() }
    $dx3 = Get-Diagnosis -Data $d3
    Assert (@($dx3.Findings) | Where-Object { $_.Level -eq 'info' -and $_.Detail -match '기록 크기 한도\(20 MB\)' }) '크기 한도 안내'
    $h = New-HtmlReport -Data $d3 -Dx $dx3
    Assert ($h -match 'Windows 기록 범위' -and $h -match '가장 오래된 기록 2026-11-02 12:00 &#183; 기록 60000 건 &#183; 20/20 MB &#183; 가득 참') '시스템 정보 줄'
    $d4 = New-Scenario @{}; $d4.Meta.EventQueries = @([ordered]@{ Log = 'System'; Provider = 'disk'; Ids = '7,11,51,153'; Status = 'denied'; Count = 0; Capped = $false }, [ordered]@{ Log = 'System'; Provider = 'Microsoft-Windows-WHEA-Logger'; Ids = '17'; Status = 'ok'; Count = 500; Max = 500; Capped = $true })
    $dx4 = Get-Diagnosis -Data $d4
    Assert (@($dx4.Findings) | Where-Object { $_.Title -eq '일부 Windows 기록을 읽지 못함 (1 건)' -and $_.Detail -match 'System/disk \(ID 7,11,51,153\): 권한 없음' }) '읽기 실패 안내'
    Assert (@($dx4.Findings) | Where-Object { $_.Title -eq '일부 기록은 최근 것만 읽음 (1 종류)' -and $_.Detail -match 'WHEA-Logger \(ID 17\): 최근 500 건까지' }) '상한 안내'
    Assert-Eq $dx4.Grade '양호' '안내만 (감점 없음)'
    $old = $script:UiLang; $script:UiLang = 'en'
    try {
        foreach ($x in @($dx, $dx2, $dx3, $dx4)) { foreach ($fi in @($x.Findings)) { $e = Tr "$($fi.Title) $($fi.Detail)"; Assert ($e -notmatch '[가-힣]') "영어: $e" } }
        Assert-Eq (Tr $ok.Title) 'No serious problems recorded in the last 20 days (based on the remaining records)' '영어 제목'
        Assert-Eq (Tr $dx.Grade) 'On hold (Windows logs were cleared)' '영어 등급'
        $he = New-HtmlReport -Data $d3 -Dx (Get-Diagnosis -Data $d3); $ko = @([regex]::Matches($he, '[^<>"]{0,15}[가-힣]+[^<>"]{0,15}') | ForEach-Object { $_.Value }); Assert-Eq $ko.Count 0 "영어 보고서: $($ko -join ' | ')"
        Assert ($he -match 'oldest record 2026-11-02 12:00 &#183; 60000 records &#183; 20/20 MB &#183; full') '영어 시스템 정보 줄'
    } finally { $script:UiLang = $old }
}
It 'RAM 검사 v2: moving inversions 패턴·스레드 나눔, 정지 판정은 진행량 기준 (큰 영역의 첫 쓰기 중 오판 방지)' {
    Initialize-RamTest
    Assert-Eq ([PCCheckRamTest]::BaseCount) 4 '기본 패턴 4가지'
    Assert-Eq ('{0:X16}' -f [PCCheckRamTest]::SplitMix64(0)) 'E220A8397B1DCDAF' 'SplitMix64 기준값'
    Assert-Eq ([PCCheckRamTest]::Base(3, 12345, 7)) ([PCCheckRamTest]::Base(3, 12345, 7)) '같은 위치는 같은 난수 (다시 계산)'
    Assert ([PCCheckRamTest]::Base(3, 12345, 7) -ne [PCCheckRamTest]::Base(3, 12346, 7)) '다른 위치는 다른 난수'
    Assert ([PCCheckRamTest]::Base(3, 12345, 7) -ne [PCCheckRamTest]::Base(3, 12345, 8)) '반복마다 다른 난수'
    Assert-Eq ([PCCheckRamTest]::PatternValue(7, 99)) (-bnot [PCCheckRamTest]::PatternValue(6, 99)) '반전 난수'
    Assert-Eq ([PCCheckRamTest]::PlanThreads(256, 0, 32)) 16 '최대 16 스레드'
    Assert-Eq ([PCCheckRamTest]::PlanThreads(40, 0, 4)) 4 '코어 수만큼'
    Assert-Eq ([PCCheckRamTest]::PlanThreads(40, 32, 4)) 10 '스레드마다 256MB 이상'
    Assert-Eq ([PCCheckRamTest]::PlanThreads(3, 0, 8)) 1 '작은 영역은 1 스레드'
    Assert (-not (Test-RamTestStalled ([pscustomobject]@{ Progress = 64; TestedMB = 0 }) 60)) '큰 영역 첫 쓰기 중(확인 전)은 정지 아님'
    Assert (Test-RamTestStalled ([pscustomobject]@{ Progress = 0; TestedMB = 0 }) 25) '진행 0 → 미시험'
    $s0 = Get-RamTestState
    foreach ($k in 'Running', 'Errors', 'Passes', 'Progress', 'Threads', 'RegionMB', 'FailMask', 'FirstErrorSec', 'LastError', 'Samples') { Assert ($s0.PSObject.Properties.Name -contains $k) "상태 항목 $k" }
    $src = [IO.File]::ReadAllText((Join-Path $root 'PCCheck.ps1'))
    $cs = $src.Substring($src.IndexOf("`$script:RamTestSource = @'")); $cs = $cs.Substring(0, $cs.IndexOf("'@"))
    Assert ($cs -notmatch '\$"|\?\.|nameof\(|out var ') 'C# 5 문법만 (Windows PowerShell 5.1 EXE)'
}
It 'RAM 검사 v2: 2 스레드 512MB 실제 시험 (오류 0), 한 값을 바꾸면 오류 1 건·오류 비트·위치 기록' {
    try {
        Start-RamTest -MB 512 -Threads 2
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while ((Get-RamTestState).Passes -lt 1 -and $sw.Elapsed.TotalSeconds -lt 120) { Start-Sleep -Milliseconds 200 }
        $st = Get-RamTestState; Stop-RamTest
        Assert-Eq $st.Threads 2 '스레드'; Assert-Eq $st.RegionMB 512 '영역'; Assert ($st.Passes -ge 1) "반복 $($st.Passes)"; Assert-Eq $st.Errors 0 '오류 없음'
        Assert ($st.Progress -ge 512 * 16) "진행량 $($st.Progress)"; Assert-Eq $st.FailMask '' '오류 비트 없음'; Assert ($null -eq $st.FirstErrorSec) '첫 오류 없음'
        Assert (-not (Get-RamTestState).Running) '중지됨'
        [PCCheckRamTest]::InjectMask = 0x10; [PCCheckRamTest]::InjectIndex = 1000
        Start-RamTest -MB 128
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while ((Get-RamTestState).Passes -lt 1 -and $sw.Elapsed.TotalSeconds -lt 120) { Start-Sleep -Milliseconds 200 }
        $st = Get-RamTestState; Stop-RamTest
        Assert-Eq $st.Errors 1 '바꾼 값 하나만 오류'; Assert-Eq $st.FailMask '0x0000000000000010' '오류 비트'
        Assert ($null -ne $st.FirstErrorSec) '첫 오류 시각'; Assert (@($st.Samples)[0] -match '^t0 blk0 idx1000 pat0B want 00000000000003E8 got 00000000000003F8') "표본 $(@($st.Samples)[0])"
        Assert-Eq ([PCCheckRamTest]::InjectIndex) -1 '한 번만'
        [PCCheckRamTest]::InjectMask = [long]::MinValue; [PCCheckRamTest]::InjectIndex = 5 * [PCCheckRamTest]::BlockLongs + 7
        Start-RamTest -MB 512 -Threads 2
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while ((Get-RamTestState).Passes -lt 1 -and $sw.Elapsed.TotalSeconds -lt 120) { Start-Sleep -Milliseconds 200 }
        $st = Get-RamTestState; Stop-RamTest
        Assert-Eq $st.Errors 1 '두 번째 스레드 구역'; Assert-Eq $st.FailMask '0x8000000000000000' '맨 위 비트'
        Assert (@($st.Samples)[0] -match "^t1 blk5 idx$(5 * 8388608 + 7) pat0B") "표본 $(@($st.Samples)[0])"
    } finally { [PCCheckRamTest]::InjectIndex = -1; Stop-RamTest }
}
It 'RAM 검사 v2: 블랙박스 칸(영역·스레드)과 권장 방법 대비 (1GB 미만은 권장 미달, 예전 기록은 반복 횟수만, 영어)' {
    $cl = $script:BlackboxCols -split ','
    Assert-Eq $cl[-1] 'Event' 'Event 는 맨 끝 (끝 줄 STOP 위치)'; Assert ($cl -contains 'RamRegionMB' -and $cl -contains 'RamThreads') '새 칸'
    $rows = (Rep 3 @('cpu', 100, 99, 45, 1, 35, '', 0, '')) + (Rep 4 @('ram', 90, 99, 40, 1, 30, '', 0, 'RAMPASS', '', 16384, 8))
    $a = Read-BlackboxAnalysis (New-Bb2File 'bb_ram2.csv' $rows -Stop)
    Assert-Eq $a.RamRegionMB 16384 '영역'; Assert-Eq $a.RamThreads 8 '스레드'; Assert-Eq $a.RamPasses 4 '반복'
    $c = @(Get-RecommendationCheck $a | Where-Object { $_.Ref -eq 'MemTest86' })[0]
    Assert $c.Ok 'RAM 16GB 4회 충족'; Assert-Eq $c.Got '4 회 반복 · 16 GB · 8 스레드' 'RAM 줄'
    $small = [ordered]@{ Stages = @(@{ Key = 'ram'; Rows = 400 }); RamPasses = 4; RamRegionMB = 512; RamThreads = 2 }
    $c2 = @(Get-RecommendationCheck $small)[0]
    Assert (-not $c2.Ok) '512MB 는 권장 미달 (캐시 몫이 큼)'; Assert ($c2.Got -match '0\.5 GB · 2 스레드 · 여유 메모리 부족') $c2.Got; Assert-Eq $c2.Result '권장 미달' '판정'
    $old = [ordered]@{ Stages = @(@{ Key = 'ram'; Rows = 400 }); RamPasses = 4 }
    $c3 = @(Get-RecommendationCheck $old)[0]; Assert $c3.Ok '예전 기록은 반복 횟수만'; Assert-Eq $c3.Got '4 회 반복' '예전 기록'
    $j = RoundTrip ([ordered]@{ Stages = @(@{ Key = 'ram'; Rows = 400 }); RamPasses = 4; RamRegionMB = $null; RamThreads = $null })
    Assert (@(Get-RecommendationCheck $j)[0].Ok) 'JSON 에서 영역이 null 이면 예전과 같게'
    $j2 = RoundTrip $small; Assert (-not @(Get-RecommendationCheck $j2)[0].Ok) 'JSON 으로 다시 읽어도 권장 미달'
    # 예전 v2 기록(새 칸 없음)도 칸 이름으로 그대로 읽힘
    $oldCols = 'Time,Stage,CpuPct,CpuPerfPct,MemPct,BoardTempC,GpuTempC,GpuUtilPct,GpuPowerW,GpuClockMHz,GpuMemMB,GpuThrottle,CpuStress,GpuStress,RamTest,RamErrors,GpuTestErr,Event'
    $p = Join-Path $OutDir 'bb_ram_old.csv'
    [IO.File]::WriteAllLines($p, [string[]]@('# PCCheck blackbox,v2,TEST,2026-11-14T10:00:00,2.11.1', $oldCols, '2026-11-14T10:00:01,ram,50,99,40,45,40,1,30,2500,3000,,0,0,1,0,,RAMPASS', ('2026-11-14T10:00:02' + (',' * 17) + 'STOP')))
    $o = Read-BlackboxAnalysis $p
    Assert-Eq $o.Rows 1 '예전 기록 줄'; Assert ($null -eq $o.RamRegionMB -and $null -eq $o.RamThreads) '예전 기록은 영역 정보 없음'; Assert-Eq $o.RamPasses 1 '반복'; Assert $o.Stopped '정상 종료'
    $e = Read-BlackboxAnalysis (New-Bb2File 'bb_ram3.csv' ((Rep 3 @('ram', 90, 99, 40, 1, 30, '', 0, '', '', 8192, 8)) + (Rep 3 @('ram', 90, 99, 40, 1, 30, '', 5, '', '', 8192, 8))) -Stop)
    Assert-Eq $e.Cause 'RAM' 'RAM 오류'; Assert ($e.Detail -match '메모리 오류 확인 — RAM 불량 또는 XMP/EXPO·메모리 컨트롤러 불안정') $e.Detail
    Assert ($e.Detail -notmatch '가능성이 매우 높습니다') '단정하지 않음'
    $live = ' · RAM 검사 0.5 GB · 2 스레드 · 반복 3 회 · 오류 1 건 (오류 비트 0x0000000000000010)'
    $oldL = $script:UiLang; $script:UiLang = 'en'
    try {
        foreach ($x in @($c.Got, $c2.Got, $e.Title, $e.Detail, (Get-RecommendationCheckText $small), (Get-RecommendationCheckHtml $a), $live)) { $t = Tr $x; Assert ($t -notmatch '[가-힣]') "영어: $t" }
        Assert-Eq (Tr $live) ' · RAM test 0.5 GB · 2 threads · 3 passes · 1 errors (error bits 0x0000000000000010)' '화면 줄'
        Assert-Eq (Tr $c.Got) '4 passes · 16 GB · 8 threads' 'RAM 줄 영어'
    } finally { $script:UiLang = $oldL }
}
It 'BitLocker: 상태 해석 (WMI·탐색기 속성), 복구 키는 있는지만 (값·보호기 ID 는 저장 안 함)' {
    $c = { param($src, $ps, $cs, $rp, $sv) ConvertTo-EncryptionInfo $src $ps $cs $rp $sv }
    Assert-Eq (& $c 'wmi' 1 1 $true $null).Protection 'on' '보호 켜짐'; Assert-Eq (& $c 'wmi' 1 1 $true $null).RecoveryPassword $true '복구 키 있음'
    Assert-Eq (& $c 'wmi' 0 1 $null $null).Protection 'suspended' '암호화됐는데 보호 꺼짐 = 일시 중단'
    Assert-Eq (& $c 'wmi' 0 0 $null $null).Protection 'off' '암호화 안 됨'
    # 보호 0 + 암호화 진행 중·일시 중지: TPM 보호기가 이미 걸려 있으면 BIOS 작업 때 복구 화면이 뜸 → 켜짐 (탐색기 값 3 '암호화 중'과 같게)
    Assert-Eq (& $c 'wmi' 0 2 $null $null).Protection 'on' '암호화 진행 중 → 켜짐'; Assert-Eq (& $c 'wmi' 0 4 $null $null).Protection 'on' '암호화 일시 중지 → 켜짐'
    Assert-Eq (& $c 'wmi' 0 3 $null $null).Protection 'off' '해독 중 → 꺼짐'; Assert-Eq (& $c 'shell' $null $null $null 3).Protection 'on' '탐색기 3 (암호화 중)'
    Assert-Eq (& $c 'wmi' 2 1 $null $null).Protection 'unknown' '알 수 없음'
    Assert-Eq (& $c 'wmi' '[N/A]' 'x' 'yes' $null).Protection 'unknown' '이상한 값'; Assert ($null -eq (& $c 'wmi' 1 1 'yes' $null).RecoveryPassword) '참/거짓이 아니면 모름'
    Assert-Eq (& $c 'shell' $null $null $null 1).Protection 'on' '탐색기 1'; Assert ($null -eq (& $c 'shell' $null $null $true 1).RecoveryPassword) '탐색기로는 복구 키를 모름'
    Assert-Eq (& $c 'shell' $null $null $null 5).Protection 'suspended' '탐색기 5'; Assert-Eq (& $c 'shell' $null $null $null 2).Protection 'off' '탐색기 2'
    Assert-Eq (& $c 'shell' $null $null $null 0).Protection 'unknown' '탐색기 0'; Assert-Eq (& $c '' $null $null $null $null).Protection 'unknown' '읽지 못함'
    try {
        function Get-CimInstance { param($Namespace, $ClassName, $Filter, $ErrorAction) $script:CimFilter = $Filter; if ($script:FakeEnc -eq 'none') { throw 'Access denied' }; return [pscustomobject]@{ DriveLetter = 'C:'; ProtectionStatus = 1; ConversionStatus = 1 } }
        function Invoke-CimMethod { param($InputObject, $MethodName, $Arguments, $ErrorAction) $script:CimArgs = $Arguments; if ($script:FakeEnc -eq 'methodfail') { throw 'GetKeyProtectors failed' }; return [pscustomobject]@{ ReturnValue = 0; VolumeKeyProtectorID = $(if ($script:FakeEnc -eq 'nokey') { @() } else { @('{11111111-2222-3333-4444-555555555555}') }) } }
        $script:FakeEnc = 'key'; $e = Get-SystemEncryption
        Assert-Eq $e.Source 'wmi' 'WMI'; Assert-Eq $e.Protection 'on' '켜짐'; Assert-Eq $e.RecoveryPassword $true '복구 키 있음'
        Assert ($script:CimFilter -match "^DriveLetter='[A-Za-z]:'$") "시스템 드라이브만 ($script:CimFilter)"; Assert-Eq ([int]$script:CimArgs.KeyProtectorType) 3 '숫자 암호 보호기만 셈'
        Assert ((ConvertTo-Json -InputObject $e -Depth 4) -notmatch '11111111') '보호기 ID 는 저장하지 않음'
        $script:FakeEnc = 'nokey'; Assert-Eq (Get-SystemEncryption).RecoveryPassword $false '복구 키 없음'
        $script:FakeEnc = 'methodfail'; $em = Get-SystemEncryption; Assert ($em.Source -eq 'wmi' -and $em.Protection -eq 'on' -and $null -eq $em.RecoveryPassword) '보호기를 못 읽으면 복구 키는 모름'
        Assert-Eq (Get-EncryptionText $em $true) '켜짐 (복구 키 확인 못 함)' '관리자로 실행했으면 관리자 권한 필요라고 하지 않음'
        $script:FakeEnc = 'none'; $e2 = Get-SystemEncryption; Assert ($e2.Source -in '', 'shell') "WMI 실패 → 탐색기 또는 모름 ($($e2.Source))"
    } finally { Remove-Item function:Get-CimInstance, function:Invoke-CimMethod -ErrorAction SilentlyContinue; $script:FakeEnc = $null }
    $src = [IO.File]::ReadAllText((Join-Path $root 'PCCheck.ps1'))
    Assert ($src -notmatch 'GetKeyProtectorNumericalPassword|Suspend-BitLocker|Disable-BitLocker|Add-BitLockerKeyProtector|-MethodName (DisableKeyProtectors|ProtectKeyWith)') '복구 키 값을 읽거나 설정을 바꾸지 않음'
}
It 'BitLocker: 켜져 있으면 BIOS 작업 전 복구 키 안내 (감점·등급 영향 없음), 보고서 배너·시스템 정보·요약 (영어)' {
    $on = { param($rp, $src = 'wmi') $d = New-Scenario @{}; $d.Encryption = [ordered]@{ Source = $src; Drive = 'C:'; Protection = 'on'; Conversion = 1; RecoveryPassword = $rp }; $d }
    $d1 = & $on $true; $dx1 = Get-Diagnosis -Data $d1
    $f1 = @(@($dx1.Findings) | Where-Object { $_.Title -match '^BitLocker' })
    Assert ($f1.Count -eq 1 -and $f1[0].Level -eq 'info' -and $f1[0].Category -eq 'META' -and $f1[0].Penalty -eq 0) '복구 키 있음 → 참고'
    Assert-Eq $dx1.Grade '양호' '등급 그대로'
    $d2 = & $on $false; $dx2 = Get-Diagnosis -Data $d2
    $f2 = @(@($dx2.Findings) | Where-Object { $_.Title -match '^BitLocker' })
    Assert ($f2.Count -eq 1 -and $f2[0].Level -eq 'warn' -and $f2[0].Penalty -eq 0) '복구 키 없음 → 주의 (감점 없음)'
    Assert ($f2[0].Detail -match "manage-bde -protectors -add C: -RecoveryPassword") '만드는 방법'
    Assert-Eq $dx2.Grade '양호' '감점 없음 → 양호'; Assert-Eq $dx2.Health $dx1.Health '점수 같음'; Assert-Eq (Get-ResultExitCode $dx2) 0 '종료 코드 0'
    $d3 = & $on $null 'shell'; $d3.Meta.IsAdmin = $false; $f3 = @(@((Get-Diagnosis -Data $d3).Findings) | Where-Object { $_.Title -match '^BitLocker' })
    Assert ($f3[0].Level -eq 'info' -and $f3[0].Detail -match '관리자 권한 없이') '탐색기로 확인하면 참고'
    # 관리자로 실행했는데 WMI 나 보호기 읽기가 실패 → '관리자 권한 없이' 라고 하지 않음
    $f4 = @(foreach ($s4 in 'shell', 'wmi') { $d4 = & $on $null $s4; @((Get-Diagnosis -Data $d4).Findings) | Where-Object { $_.Title -match '^BitLocker' } })
    Assert ($f4.Count -eq 2) "관리자 실패 두 경우 ($($f4.Count))"
    foreach ($x4 in $f4) { Assert ($x4.Level -eq 'info' -and $x4.Detail -notmatch '관리자 권한 없이' -and $x4.Detail -match '\(복구 키가 있는지는 확인하지 못함\)') $x4.Detail }
    $f1d = @(@($dx1.Findings) | Where-Object { $_.Title -match '^BitLocker' })[0].Detail; Assert ($f1d -notmatch '확인하지 못함') '복구 키를 확인했으면 덧붙이지 않음'
    foreach ($p in 'off', 'unknown') { $d = New-Scenario @{}; $d.Encryption = [ordered]@{ Source = 'wmi'; Protection = $p }; Assert (-not (@((Get-Diagnosis -Data $d).Findings) | Where-Object { $_.Title -match 'BitLocker' })) "$p → 안내 없음" }
    $ds = New-Scenario @{}; $ds.Encryption = [ordered]@{ Source = 'wmi'; Protection = 'suspended'; RecoveryPassword = $true }
    Assert (@((Get-Diagnosis -Data $ds).Findings) | Where-Object { $_.Title -eq 'BitLocker 일시 중단 상태' -and $_.Level -eq 'info' }) '일시 중단 → 참고'
    Assert (-not (@((Get-Diagnosis -Data (New-Scenario @{})).Findings) | Where-Object { $_.Title -match 'BitLocker' })) '예전 JSON → 안내 없음'
    # 보고서 배너(해결 순서 위)·시스템 정보 줄·상담용 요약
    $h2 = New-HtmlReport -Data $d2 -Dx $dx2
    Assert ($h2 -match "<h2>가장 의심되는 원인</h2>\s*<p class='note'>BitLocker 켜짐 (·|&#183;) 복구 키 없음: BIOS 업데이트" -and $h2 -match '교체 전에 복구 키를 만들어 백업하세요') '복구 키가 없으면 배너도 만들어 백업 (· 는 HTML 에서 &#183;)'
    Assert ($h2 -notmatch '48자리 복구 키를 먼저 확인') '없는 복구 키를 확인하라고 하지 않음'
    Assert ($h2 -match '<tr><td>BitLocker</td><td>켜짐 \(복구 키 없음\)</td></tr>') '시스템 정보 줄'
    $s2 = Get-SummaryText $d2 $dx2; Assert ($s2 -match 'BitLocker 켜짐 · 복구 키 없음: BIOS' -and $s2 -notmatch '48자리 복구 키를 먼저 확인') '요약에 한 줄 (복구 키 없음)'
    $h1 = New-HtmlReport -Data $d1 -Dx $dx1
    Assert ($h1 -match "<h2>가장 의심되는 원인</h2>\s*<p class='note'>BitLocker 켜짐: BIOS 업데이트") '복구 키 있음 → 확인 배너는 해결 순서 위'
    Assert ($h1 -notmatch "class='next'" -and ([regex]::Matches($h1, "<p class='note'>(\S+ )?BitLocker 켜짐: BIOS")).Count -eq 1) '지금 할 일이 없으면 머리말에는 없음'
    # '지금 할 일'(첫 단계가 BIOS 초기화일 수 있음)이 머리말에 나오면 바로 아래에 BitLocker 한 줄, 요약에서도 그 앞에
    $dv = New-Scenario $scenarios['VRAM 불량: Xid 48/63 + TDR 블루스크린'].Data; $dv.Encryption = [ordered]@{ Source = 'wmi'; Drive = 'C:'; Protection = 'on'; Conversion = 1; RecoveryPassword = $true }
    $dxv = Get-Diagnosis -Data $dv; $hv = New-HtmlReport -Data $dv -Dx $dxv
    Assert ($hv -match "<p class='next'>[^\n]*</p>\s*<p class='note'>\S+ BitLocker 켜짐: BIOS 업데이트") '머리말: 지금 할 일 바로 아래'
    Assert-Eq ([regex]::Matches($hv, "<p class='note'>(\S+ )?BitLocker 켜짐: BIOS")).Count 2 '머리말 + 해결 순서 위'
    $sv = Get-SummaryText $dv $dxv; $iB = $sv.IndexOf('BitLocker 켜짐: BIOS'); $iN = $sv.IndexOf('지금 할 일:')
    Assert ($iB -ge 0 -and $iN -gt $iB) "요약: BitLocker 줄이 지금 할 일 앞 ($iB, $iN)"
    $doff = New-Scenario @{}; $doff.Encryption = [ordered]@{ Source = 'wmi'; Protection = 'off' }; $hoff = New-HtmlReport -Data $doff -Dx (Get-Diagnosis -Data $doff)
    Assert ($hoff -notmatch "class='note'>BitLocker" -and $hoff -match '<tr><td>BitLocker</td><td>꺼짐</td></tr>') '꺼짐이면 배너 없음'
    $hold = New-HtmlReport -Data (New-Scenario @{}) -Dx (Get-Diagnosis -Data (New-Scenario @{})); Assert ($hold -notmatch 'BitLocker') '예전 JSON 은 줄 없음'
    Assert-Eq (Get-EncryptionText ([ordered]@{ Source = ''; Protection = 'unknown' }) $false) '알 수 없음 (관리자 권한 필요)' '관리자 아님'
    Assert-Eq (Get-EncryptionText ([ordered]@{ Source = ''; Protection = 'unknown' }) $true) '알 수 없음' '관리자'
    Assert-Eq (Get-EncryptionText ([ordered]@{ Source = 'shell'; Protection = 'on'; RecoveryPassword = $null }) $false) '켜짐 (복구 키 확인은 관리자 권한 필요)' '관리자 아님 → 관리자 권한 필요'
    Assert-Eq (Get-EncryptionText ([ordered]@{ Source = 'shell'; Protection = 'on'; RecoveryPassword = $null }) $true) '켜짐 (복구 키 확인 못 함)' '관리자인데 탐색기로만 읽음'
    Assert-Eq (Get-EncryptionText ([ordered]@{ Source = 'wmi'; Protection = 'on'; Conversion = 2; RecoveryPassword = $true }) $true) '켜짐 (복구 키 있음) · 암호화 진행 중' '암호화 진행 중 표시'
    # 기록이 지워진 PC 에서도 BitLocker 안내(설정 안내)는 판단 보류를 막지 않음
    $dc = & $on $false; $dc.LogCoverage = [ordered]@{ System = [ordered]@{ Oldest = (T 2); Records = 300; SizeMB = 0.5; MaxMB = 20; Full = $false }; Clears = @([ordered]@{ T = (T 2); Channel = 'System' }) }
    Assert-Eq (Get-Diagnosis -Data $dc).Grade '판단 보류 (Windows 기록이 지워짐)' 'META 안내는 판단 보류를 막지 않음'
    $j = RoundTrip $d2; Assert (@((Get-Diagnosis -Data $j).Findings) | Where-Object { $_.Title -match '^BitLocker 복구 키' }) 'JSON 으로 다시 읽어도'
    $old = $script:UiLang; $script:UiLang = 'en'
    try {
        foreach ($x in @($f1[0], $f2[0], $f3[0]) + $f4) { $e = Tr "$($x.Title) $($x.Detail)"; Assert ($e -notmatch '[가-힣]') "영어: $e" }
        Assert-Eq (Tr $f2[0].Title) 'No BitLocker recovery password - create and back up a recovery key before any BIOS work' '영어 제목'
        Assert ((Tr $f2[0].Detail) -match "Create one from an administrator command prompt with 'manage-bde -protectors -add C: -RecoveryPassword'") (Tr $f2[0].Detail)
        foreach ($t in '켜짐 (복구 키 있음)', '켜짐 (복구 키 없음)', '켜짐 (복구 키 확인은 관리자 권한 필요)', '켜짐 (복구 키 확인 못 함)', '켜짐 (복구 키 있음) · 암호화 진행 중', '켜짐 (복구 키 없음) · 암호화 진행 중', '일시 중단', '꺼짐', '알 수 없음 (관리자 권한 필요)', '알 수 없음', (Get-EncryptionBanner $d1), (Get-EncryptionBanner $d2)) { $e = Tr $t; Assert ($e -notmatch '[가-힣]') "영어: $e" }
        Assert-Eq (Tr (Get-EncryptionBanner $d2)) 'BitLocker is on with no recovery key: create and back up a recovery key before BIOS updates, CMOS resets or board replacement' '영어 배너 (복구 키 없음)'
        $he = New-HtmlReport -Data $d2 -Dx (Get-Diagnosis -Data $d2); $ko = @([regex]::Matches($he, '[^<>"]{0,15}[가-힣]+[^<>"]{0,15}') | ForEach-Object { $_.Value }); Assert-Eq $ko.Count 0 "영어 보고서: $($ko -join ' | ')"
        Assert ($he -match 'BitLocker is on with no recovery key: create and back up') '영어 배너'
        $hve = New-HtmlReport -Data $dv -Dx $dxv; $kov = @([regex]::Matches($hve, '[^<>"]{0,15}[가-힣]+[^<>"]{0,15}') | ForEach-Object { $_.Value }); Assert-Eq $kov.Count 0 "영어 보고서 (머리말 BitLocker): $($kov -join ' | ')"
        Assert ($hve -match "<p class='note'>\S+ BitLocker is on: confirm the 48-digit recovery key") '영어 머리말 줄'
    } finally { $script:UiLang = $old }
}
It '번역 표: 정규식 치환값($1)은 작은따옴표 안에만 (큰따옴표면 표를 만들 때 빈 값이 됨)' {
    # PowerShell 구문 분석으로: 큰따옴표 안의 $1 은 변수(빈 값)로 읽힘 — 작은따옴표 안은 글자 그대로
    $tk = $null; $pe = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'PCCheck.ps1'), [ref]$tk, [ref]$pe)
    $en = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$script:EnPairs' }, $true)
    Assert ($null -ne $en) '번역 표 찾음'
    $bad = @($en.FindAll({ param($n) $n -is [System.Management.Automation.Language.VariableExpressionAst] -and $n.VariablePath.UserPath -match '^\d+$' }, $true) | ForEach-Object { $_.Parent.Extent.Text })
    Assert-Eq $bad.Count 0 "큰따옴표 안 치환값: $($bad -join ' | ')"
    $old = $script:UiLang; $script:UiLang = 'en'
    try {
        $td = Tr "관리자 명령 프롬프트에서 'manage-bde -protectors -add D: -RecoveryPassword' 로 복구 키를 만들고 Microsoft 계정·USB·종이에 백업하세요 (이 프로그램은 설정을 바꾸지 않습니다)."
        Assert ($td -match "Create one from an administrator command prompt with 'manage-bde -protectors -add D: -RecoveryPassword'" -and $td -notmatch '[가-힣]') "드라이브 문자 유지 (영어로 번역됨): $td"
    } finally { $script:UiLang = $old }
}
It '블랙박스: 85 °C 이상에서 이어진 하드웨어 감속은 과열 경고 — 통과·확인서·이전 실패 해결로 보지 않음 (GPU 상시 기록도 같은 규칙)' {
    $base = (Rep 10 @('idle', 5, 98, 50, 1, 30, '', 0, '')) + (Rep 10 @('cpu', 100, 98, 60, 1, 30, '', 0, '')) + (Rep 10 @('ram', 30, 98, 50, 1, 30, '', 0, ''))
    $okRun = Read-BlackboxAnalysis (New-Bb2File 'p13h0.csv' ($base + (Rep 60 @('gpu', 5, 100, 70, 99, 250, '', 0, '')) + (Rep 60 @('full', 100, 98, 72, 99, 250, '', 0, '')) + (Rep 60 @('pulse', 100, 98, 72, 99, 250, '', 0, ''))) -Stop)
    Assert ($okRun.Level -eq 'ok' -and $okRun.Title -match '전 단계 통과') "대조: 정상 6단계는 전 단계 통과 ($($okRun.Title))"
    $hot = Read-BlackboxAnalysis (New-Bb2File 'p13h.csv' ($base + (Rep 60 @('gpu', 5, 100, 92, 99, 250, 'HWSLOW', 0, '')) + (Rep 60 @('full', 100, 98, 92, 99, 250, 'PWRCAP+HWSLOW', 0, '')) + (Rep 60 @('pulse', 100, 98, 91, 99, 250, 'HWSLOW', 0, ''))) -Stop)
    Assert-Eq $hot.Level 'warn' '92 °C 하드웨어 감속이 이어지면 경고'; Assert-Eq $hot.Cause 'THERMAL' '과열 (파워 아님)'
    Assert ($hot.Title -notmatch '전 단계 통과|이상 없음') "제목: $($hot.Title)"
    $d = New-Scenario @{}; $d.Blackbox = @($hot)
    Assert-Eq (Get-PassCertificateHtml $d) '' '통과 확인서 없음'
    $bad = Read-BlackboxAnalysis (New-Bb2File 'p13h_bad.csv' (Rep 6 @('full', 100, 98, 80, 99, 300, '', 0, '')))
    Assert-Eq $bad.Level 'bad' '대조: 갑자기 끊긴 기록'; $bad.End = '2026-11-13T10:00:00'
    $d2 = New-Scenario @{}; $d2.Blackbox = @($bad, $hot); $dx = Get-Diagnosis -Data $d2
    Assert (-not (@($dx.Findings) | Where-Object { $_.Title -match '이후 테스트 통과' })) '앞선 실패 기록이 해결로 바뀌지 않음'
    Assert (@($dx.Causes) | Where-Object { $_.Key -eq 'THERMAL' }) '과열 원인 점수'
    $d3 = New-Scenario @{}; $d3.Blackbox = @($bad, $okRun); $dx3 = Get-Diagnosis -Data $d3
    Assert (@($dx3.Findings) | Where-Object { $_.Title -match '이후 테스트 통과' }) '대조: 정상 통과면 앞선 실패는 해결로 표시'
    $sw = Read-BlackboxAnalysis (New-Bb2File 'p13h_sw.csv' ((Rep 10 @('gpu', 5, 100, 80, 99, 250, '', 0, '')) + (Rep 3 @('gpu', 5, 100, 88, 99, 250, 'HWSLOW+SWTHERM', 0, ''))) -Stop)
    Assert-Eq $sw.Cause 'THERMAL' 'HWSLOW+SWTHERM 3번 (한 줄은 한 번만 셈)'
    $nv = Read-NvLogAnalysis (New-NvLogFile 'nv_hot_slow.csv' (Rep 3 @(86, 99, 200, '0x0000000000000008', 16)))
    Assert-Eq $nv.Cause 'THERMAL' "GPU 상시 기록도 85 °C 이상 하드웨어 감속 3번은 과열: $($nv.Title)"; Assert-Eq $nv.Level 'warn' '경고'
    $nv2 = Read-NvLogAnalysis (New-NvLogFile 'nv_hot_slow2.csv' (Rep 3 @(70, 99, 200, '0x0000000000000008', 16)))
    Assert-Eq $nv2.Cause 'PSU' '대조: 낮은 온도의 순수 하드웨어 감속은 전원'
    $old = $script:UiLang; $script:UiLang = 'en'
    try { foreach ($x in $hot, $sw, $nv) { $e = Tr "$($x.Title) $($x.Detail)"; Assert ($e -notmatch '[가-힣]') "영어: $e" } } finally { $script:UiLang = $old }
}
It '권장 방법 대비: GPU 부하 도구가 시작되지 못했으면 전체 부하(CPU+GPU) 1시간도 충족 아님' {
    $st = @(@{ Key = 'cpu'; Rows = 900 }, @{ Key = 'ram'; Rows = 600 }, @{ Key = 'gpu'; Rows = 900 }, @{ Key = 'full'; Rows = 3600 }, @{ Key = 'pulse'; Rows = 600 })
    $an = [ordered]@{ Stages = $st; RamPasses = 4; VramPassed = $false; Events = @{ GPUFAIL = 1 } }
    $row = @(Get-RecommendationCheck $an) | Where-Object { $_.Test -match '전체 부하' }
    Assert (-not $row.Ok) 'GPU 미시험이면 전체 부하 미달'; Assert ($row.Got -match '70 분 · GPU 미시험') "표시: $($row.Got)"; Assert-Eq $row.Result '권장 미달' '판정'
    Assert ((Get-RecommendationCheckText $an) -match '전체 부하') '완료 안내에도 미달로 표시'
    $j = ConvertTo-Json -InputObject $an -Depth 5 | ConvertFrom-Json
    Assert (-not (@(Get-RecommendationCheck $j) | Where-Object { $_.Test -match '전체 부하' }).Ok) 'JSON 으로 다시 읽어도 미달'
    $an2 = [ordered]@{ Stages = $st; RamPasses = 4; VramPassed = $true; Events = @{ VRAMPASS = 1 } }
    $r2 = @(Get-RecommendationCheck $an2) | Where-Object { $_.Test -match '전체 부하' }
    Assert ($r2.Ok -and $r2.Got -notmatch '미시험') "대조: 정상이면 충족 ($($r2.Got))"
    $old = $script:UiLang; $script:UiLang = 'en'
    try { $e = Tr $row.Got; Assert ($e -notmatch '[가-힣]' -and $e -match 'GPU not tested') "영어: $e" } finally { $script:UiLang = $old }
}
It 'Windows 기록 범위 (검토 반영): Application 만 지움은 안내만, 작은 경고가 있어도·짧은 기간에도 판단 보류, WHEA 질의 구분, 지난 검사 비교·추세, 정밀 검사 추천 (영어)' {
    # 1) Application 만 지움: 꺼짐·블루스크린·WHEA 는 System 기록에 그대로 → 판단 보류 아님, 안내만
    $da = New-Scenario @{}; $da.LogCoverage = [ordered]@{ System = [ordered]@{ Oldest = (T 90); Records = 9000; SizeMB = 12; MaxMB = 20; Full = $false }; Clears = @([ordered]@{ T = (T 2); Channel = 'Application' }) }
    $dxa = Get-Diagnosis -Data $da
    Assert-Eq $dxa.Grade '양호' 'Application 만 지움 → 양호'; Assert-Eq (Get-ResultExitCode $dxa) 0 '종료 코드 0'
    Assert (-not (@($dxa.Findings) | Where-Object { $_.Title -match '^Windows 기록이 최근' })) 'System 기록 범위 경고 없음'
    $fa = @(@($dxa.Findings) | Where-Object { $_.Title -match '^프로그램 기록\(Application\)이 .+ 에 지워짐$' })
    Assert ($fa.Count -eq 1 -and $fa[0].Level -eq 'info' -and $fa[0].Penalty -eq 0 -and $fa[0].Detail -match 'LiveKernelEvent') '프로그램 기록 지움 안내'
    Assert (@($dxa.Findings) | Where-Object { $_.Category -eq 'OK' -and $_.Title -eq '최근 30 일간 심각한 문제 기록 없음' }) '문제 없음 카드 (요청 기간 전체)'
    $db = New-Scenario @{}; $db.LogCoverage = [ordered]@{ System = [ordered]@{ Oldest = (T 2); Records = 300; SizeMB = 0.5; MaxMB = 20 }; Clears = @([ordered]@{ T = (T 5); Channel = 'Application' }, [ordered]@{ T = (T 2); Channel = 'System' }) }
    Assert (-not (@((Get-Diagnosis -Data $db).Findings) | Where-Object { $_.Title -match '^프로그램 기록' })) 'System 기록 범위가 더 짧으면 Application 안내는 따로 안 함'
    # 2) 지운 PC 에 작은 경고(덤프 꺼짐)가 있어도 판단 보류 — 기록을 지우는 정리 프로그램이 함께 끄는 경우가 많음
    $dc = New-Scenario @{}; $dc.LogCoverage = [ordered]@{ System = [ordered]@{ Oldest = (T 2); Records = 300; SizeMB = 0.5; MaxMB = 20 }; Clears = @([ordered]@{ T = (T 2); Channel = 'System' }) }; $dc.System.CrashDump = 0
    $dxc = Get-Diagnosis -Data $dc
    Assert (@($dxc.Findings) | Where-Object { $_.Title -match '덤프' -and $_.Level -eq 'warn' }) '대조: 덤프 꺼짐 경고가 있음'
    Assert-Eq $dxc.Grade '판단 보류 (Windows 기록이 지워짐)' '작은 경고가 있어도 판단 보류'; Assert-Eq (Get-ResultExitCode $dxc) 1 '종료 코드 1'
    # 3) 짧은 기간(-Days 1·2)에서도 기간 안에 지웠으면 판단 보류
    $dd = New-Scenario @{}; $dd.Meta.Days = 1; $dd.LogCoverage = [ordered]@{ System = [ordered]@{ Oldest = (T 0.1); Records = 50; SizeMB = 0.1; MaxMB = 20 }; Clears = @([ordered]@{ T = (T 0.1); Channel = 'System' }) }
    $dxd = Get-Diagnosis -Data $dd
    Assert-Eq $dxd.Grade '판단 보류 (Windows 기록이 지워짐)' '-Days 1, 2시간 전에 지움 → 판단 보류'
    Assert (@($dxd.Findings) | Where-Object { $_.Level -eq 'warn' -and $_.Title -eq 'Windows 기록이 최근 하루도 안 되는 분량만 남아 있음 (요청 1 일)' }) '짧은 기간에도 경고'
    $de = New-Scenario @{}; $de.Meta.Days = 2; $de.LogCoverage = [ordered]@{ System = [ordered]@{ Oldest = (T 1.5) }; Clears = @([ordered]@{ T = (T 1.5); Channel = 'System' }) }
    Assert-Eq (Get-Diagnosis -Data $de).Grade '판단 보류 (Windows 기록이 지워짐)' '-Days 2, 36시간 전에 지움 → 판단 보류'
    $dk = New-Scenario @{}; $dk.LogCoverage = [ordered]@{ System = [ordered]@{ Oldest = (T 8) }; Clears = @([ordered]@{ T = (T 8); Channel = 'System' }) }
    $dxk = Get-Diagnosis -Data $dk; Assert-Eq $dxk.Grade '양호' '대조: 8일 전에 지움 → 양호 (안내만)'
    Assert (@($dxk.Findings) | Where-Object { $_.Level -eq 'info' -and $_.Title -match '최근 8 일 분량만' }) '대조: 안내'
    # 4) WHEA 17 과 '17 제외' 질의를 이름으로 구분
    $df = New-Scenario @{}; $df.Meta.EventQueries = @([ordered]@{ Log = 'System'; Provider = 'Microsoft-Windows-WHEA-Logger'; Ids = '17'; Status = 'ok'; Count = 500; Max = 500; Capped = $true }, [ordered]@{ Log = 'System'; Provider = 'Microsoft-Windows-WHEA-Logger'; Ids = '!17'; Status = 'ok'; Count = 500; Max = 500; Capped = $true })
    $cap = @(@((Get-Diagnosis -Data $df).Findings) | Where-Object { $_.Title -eq '일부 기록은 최근 것만 읽음 (2 종류)' })
    Assert ($cap.Count -eq 1 -and $cap[0].Detail -match 'WHEA-Logger \(ID 17\): 최근 500 건까지' -and $cap[0].Detail -match 'WHEA-Logger \(ID 17 제외\): 최근 500 건까지') "WHEA 질의 구분: $($cap[0].Detail)"
    $oldS = $script:EventQueryStats
    try {
        function Get-WinEvent { param($LogName, $FilterXPath, $FilterHashtable, $MaxEvents, $ErrorAction) return @() }
        $script:EventQueryStats = [System.Collections.Generic.List[object]]::new()
        $null = Get-EventsSafe 'System' $null 'Microsoft-Windows-WHEA-Logger' ((Get-Date).AddDays(-30)) 500 (New-EventXPath 'Microsoft-Windows-WHEA-Logger' ((Get-Date).AddDays(-30)) @(17))
        $null = Get-EventsSafe 'System' 17 'Microsoft-Windows-WHEA-Logger' ((Get-Date).AddDays(-30))
        $qs = @($script:EventQueryStats.ToArray()); Assert-Eq $qs[0].Ids '!17' 'XPath 로 뺀 ID 를 기록'; Assert-Eq $qs[1].Ids '17' 'ID 17 질의'
    } finally { $script:EventQueryStats = $oldS; Remove-Item function:Get-WinEvent -ErrorAction SilentlyContinue }
    # 5) 지난 검사 뒤에 기록이 지워졌으면 '새 문제 없음 ✓' 이라고 하지 않음
    $hist = @([ordered]@{ Created = (T 10); Computer = 'TESTPC'; Health = 55 })
    $dg = New-Scenario @{}; $dg.Meta.Computer = 'TESTPC'; $dg.LogCoverage = [ordered]@{ System = [ordered]@{ Oldest = (T 3); Records = 300; SizeMB = 0.5; MaxMB = 20 }; Clears = @([ordered]@{ T = (T 3); Channel = 'System' }) }
    $dxg = Get-Diagnosis -Data $dg; Add-Comparison $dg $dxg $hist
    Assert ($dxg.Previous -and $dxg.Previous.NewTotal -eq 0 -and $dxg.Previous.Gap) '기록 공백 표시'
    $hg = New-HtmlReport -Data $dg -Dx $dxg
    Assert ($hg -notmatch '새로 생긴 문제 없음' -and $hg -match '55점\) 이후 기록 일부가 남아 있지 않아 비교할 수 없음' -and $hg -match 'Windows 기록이 2026-11-11 12:00 부터만 남아 있어') '보고서: 비교할 수 없음'
    $sg = Get-SummaryText $dg $dxg; Assert ($sg -match '이후 기록 일부가 남아 있지 않아 비교할 수 없음' -and $sg -notmatch '이후 새 문제 없음') '요약: 비교할 수 없음'
    $dg2 = New-Scenario @{}; $dg2.Meta.Computer = 'TESTPC'; $dg2.LogCoverage = [ordered]@{ System = [ordered]@{ Oldest = (T 20); Records = 3000; SizeMB = 3; MaxMB = 20 }; Clears = @([ordered]@{ T = (T 20); Channel = 'System' }) }
    $dxg2 = Get-Diagnosis -Data $dg2; Add-Comparison $dg2 $dxg2 $hist
    Assert ($dxg2.Previous.NewTotal -eq 0 -and -not $dxg2.Previous.Gap -and (New-HtmlReport -Data $dg2 -Dx $dxg2) -match '새로 생긴 문제 없음') '대조: 지난 검사보다 먼저 지웠으면 그대로 비교'
    $dg3 = New-Scenario @{}; $dg3.Meta.Computer = 'TESTPC'; $dxg3 = Get-Diagnosis -Data $dg3; Add-Comparison $dg3 $dxg3 $hist
    Assert ($dxg3.Previous.NewTotal -eq 0 -and -not $dxg3.Previous.Gap) '대조: 예전 JSON(기록 범위 없음)은 그대로'
    # 6) 추세: 기록이 없는 기간을 '그 전 0 건' 으로 세지 않음
    $sd = @(2, 4, 6 | ForEach-Object { [ordered]@{ T = (T $_); Code = ''; PowerButton = $false } })
    $dt = New-Scenario @{}; $dt.Shutdowns = $sd; $dt.LogCoverage = [ordered]@{ System = [ordered]@{ Oldest = (T 9); Records = 900; SizeMB = 1; MaxMB = 20 }; Clears = @([ordered]@{ T = (T 9); Channel = 'System' }) }
    Assert ($null -eq (Get-ProblemTrend $dt)) '그 전 기록이 2일뿐이면 추세 없음'
    Assert (-not (@((Get-Diagnosis -Data $dt).Findings) | Where-Object { $_.Title -match '최근 들어 문제가 잦아짐' })) '잦아짐 안내 없음'
    $dt2 = New-Scenario @{}; $dt2.Shutdowns = $sd; $tr2 = Get-ProblemTrend $dt2
    Assert ($tr2.Rising -and $tr2.EarlierDays -eq 23) '대조: 기록이 다 있으면 그 전 23일과 비교'
    $dt3 = New-Scenario @{}; $dt3.Shutdowns = $sd; $dt3.LogCoverage = [ordered]@{ System = [ordered]@{ Oldest = (T 20) }; Clears = @([ordered]@{ T = (T 20); Channel = 'System' }) }
    Assert-Eq (Get-ProblemTrend $dt3).EarlierDays 13 '남은 기간만 그 전으로 (20-7=13일)'
    # 7) 판단 보류(기록 지워짐)면 블랙박스 정밀 검사 추천
    Assert-Eq (Get-RecommendedTool $dxc) 'auto' '판단 보류 → 정밀 검사 원클릭 추천'
    Assert ((Get-SummaryText $dc $dxc) -match '다음 정밀 검사 추천') '요약에 추천 줄'
    Assert-Eq (Get-RecommendedTool $dxa) '' '대조: 양호면 추천 없음'
    $old = $script:UiLang; $script:UiLang = 'en'
    try {
        foreach ($x in @($dxa, $dxc, $dxd)) { foreach ($fi in @($x.Findings)) { $e = Tr "$($fi.Title) $($fi.Detail)"; Assert ($e -notmatch '[가-힣]') "영어: $e" } }
        $e = Tr $cap[0].Detail; Assert ($e -notmatch '[가-힣]' -and $e -match 'WHEA-Logger \(excluding ID 17\)') "영어: $e"
        $he = New-HtmlReport -Data $dg -Dx $dxg; $ko = @([regex]::Matches($he, '[^<>"]{0,15}[가-힣]+[^<>"]{0,15}') | ForEach-Object { $_.Value }); Assert-Eq $ko.Count 0 "영어 보고서: $($ko -join ' | ')"
        Assert ($he -match 'Cannot compare with the last scan') '영어 비교 줄'
        $se = Get-SummaryText $dg $dxg; Assert ($se -notmatch '[가-힣]' -and $se -match 'Cannot compare with the last scan') "영어 요약: $se"
    } finally { $script:UiLang = $old }
}
It 'RAM 검사 v2 (검토 반영): 멈춤이 늦어져도 다시 시작한 검사를 옛 실행이 덮어쓰지 않음, 새 기록은 지난 오류·반복을 넘겨받지 않음' {
    Initialize-RamTest
    try {
        Start-RamTest -MB 256 -Threads 1
        $sw = [Diagnostics.Stopwatch]::StartNew(); while ((Get-RamTestState).RegionMB -le 0 -and $sw.Elapsed.TotalSeconds -lt 30) { Start-Sleep -Milliseconds 100 }
        Assert ((Get-RamTestState).RegionMB -gt 0) '첫 검사 시작'
        # Stop() 의 Join(15초)이 시간 초과된 경우 흉내: 멈춤 신호와 Running=false 만 — 옛 실행은 아직 살아 있음
        [PCCheckRamTest]::StopFlag = $true; [PCCheckRamTest]::Running = $false
        Start-RamTest -MB 256 -Threads 1
        Start-Sleep -Milliseconds 1500   # 옛 실행이 블록 경계에서 끝나고 finally 를 지나갈 시간
        Assert ((Get-RamTestState).Running) '옛 실행이 끝나도 새 검사는 Running'
        $sw.Restart(); while ((Get-RamTestState).RegionMB -le 0 -and $sw.Elapsed.TotalSeconds -lt 30) { Start-Sleep -Milliseconds 100 }
        $p1 = (Get-RamTestState).Progress; Start-Sleep -Milliseconds 800; $s = Get-RamTestState
        Assert ($s.Running -and $s.RegionMB -eq 256 -and $s.Progress -gt $p1) "새 검사가 계속 진행 ($p1 → $($s.Progress), 영역 $($s.RegionMB))"
        # 검사 중에는 초기화하지 않음
        [PCCheckRamTest]::ResetCounters(); Assert ((Get-RamTestState).RegionMB -eq 256) '검사 중에는 초기화 안 함'
        Stop-RamTest
        # 지난 검사의 오류가 남은 채로 새 기록을 시작하면 0 부터
        [PCCheckRamTest]::InjectMask = 0x10; [PCCheckRamTest]::InjectIndex = 1000
        Start-RamTest -MB 128 -Threads 1
        $sw.Restart(); while ((Get-RamTestState).Errors -lt 1 -and $sw.Elapsed.TotalSeconds -lt 60) { Start-Sleep -Milliseconds 100 }
        Stop-RamTest
        Assert ((Get-RamTestState).Errors -ge 1) '대조: 멈춘 뒤에도 지난 오류 수는 남아 있음 (화면 표시용)'
        $job = Start-Blackbox -Dir (Join-Path $OutDir ('bbr_' + [guid]::NewGuid().ToString('N'))) -IntervalSec 0.2 -NoEvents
        try {
            $s2 = Get-RamTestState
            Assert ($s2.Errors -eq 0 -and $s2.Passes -eq 0 -and $s2.RegionMB -eq 0 -and @($s2.Samples).Count -eq 0 -and -not $s2.FailMask) "새 기록 시작 → 지난 오류·반복 초기화 (오류 $($s2.Errors))"
        } finally { Stop-Blackbox $job }
    } finally { [PCCheckRamTest]::InjectIndex = -1; Stop-RamTest }
}
It '블랙박스 (RAM 검사 v2 검토 반영): 오류 21억 건이 넘어도 RAM 판정, 직접 설정 RAM 검사만 돌던 중 꺼짐은 RAM 쪽으로' {
    # 칸: Time,Stage,CpuPct,CpuPerfPct,MemPct,BoardTempC,GpuTempC,GpuUtilPct,GpuPowerW,GpuClockMHz,GpuMemMB,GpuThrottle,CpuStress,GpuStress,RamTest,RamErrors,GpuTestErr,RamRegionMB,RamThreads,Event
    $mk = { param($t, $stage, $cpu, $cs, $gs, $rt, $re) (@((Format-T $t), $stage, $cpu, 100, 60, 40, 45, 3, 20, 300, 500, '', $cs, $gs, $rt, $re, '', 8192, 8, '') -join ',') }
    $wr = { param($name, $rows) $p = Join-Path $OutDir $name; [IO.File]::WriteAllLines($p, [string[]](@('# PCCheck blackbox,v2,TEST,2026-11-14T10:00:00,2.12.0', $script:BlackboxCols) + @($rows))); $p }
    $t0 = Get-Date '2026-11-14T10:00:00'
    $stop = (@((Format-T $t0.AddSeconds(200))) + @('') * ($script:BlackboxCols.Split(',').Count - 2) + @('STOP')) -join ','
    # 1) 오류 수가 Int32 를 넘어도 분석이 실패하지 않음 (불량 모듈은 몇 분 만에 넘음)
    $big = Read-BlackboxAnalysis (& $wr 'p7big.csv' (@(1..120 | ForEach-Object { & $mk ($t0.AddSeconds($_)) 'ram' 98 0 0 1 $(if ($_ -gt 30) { 3000000000 } else { 0 }) }) + @($stop)))
    Assert ($big.RamErrors -eq 3000000000) "오류 수 그대로 ($($big.RamErrors))"
    Assert ($big.Level -eq 'bad' -and $big.Cause -eq 'RAM' -and $big.Title -match 'RAM 검사에서 오류 3000000000 건') "RAM 판정 유지 ($($big.Title))"
    Assert ((Get-BlackboxDoneText (& $wr 'p7big2.csv' (@(1..120 | ForEach-Object { & $mk ($t0.AddSeconds($_)) 'ram' 98 0 0 1 5100000000 }) + @($stop)))) -match '결과: 블랙박스: RAM 검사에서 오류 5100000000 건') '완료 안내에도 판정'
    # 2) 직접 설정에서 RAM 검사만 돌던 중 꺼짐 (모든 코어를 써서 CPU 98%) → RAM 쪽 (파워 단정 아님)
    $man = Read-BlackboxAnalysis (& $wr 'p7man.csv' @(1..120 | ForEach-Object { & $mk ($t0.AddSeconds($_)) 'manual' 98 0 0 1 0 }))
    Assert ($man.Abrupt -and $man.Cause -eq 'RAM' -and $man.Title -match 'RAM 검사 중 꺼짐') "RAM 검사만 → RAM ($($man.Cause) $($man.Title))"
    $manC = Read-BlackboxAnalysis (& $wr 'p7man2.csv' @(1..120 | ForEach-Object { & $mk ($t0.AddSeconds($_)) 'manual' 98 1 0 1 0 }))
    Assert ($manC.Cause -eq 'PSU' -and $manC.Title -match '고부하') "대조: CPU 부하도 걸려 있으면 파워 ($($manC.Title))"
    $manI = Read-BlackboxAnalysis (& $wr 'p7man3.csv' @(1..120 | ForEach-Object { & $mk ($t0.AddSeconds($_)) 'manual' 5 0 0 0 0 }))
    Assert ($manI.Title -match '낮은 부하') "대조: 아무 부하 없으면 낮은 부하 ($($manI.Title))"
    $old = $script:UiLang; $script:UiLang = 'en'
    try { foreach ($x in @($big, $man)) { $e = Tr "$($x.Title) $($x.Detail)"; Assert ($e -notmatch '[가-힣]') "영어: $e" } } finally { $script:UiLang = $old }
}
It 'Intel 13·14세대 마이크로코드: 레지스트리 리비전(8바이트·4바이트·DWORD)·CPU 서명(ProcessorId·Identifier) 해석' {
    Assert-Eq (ConvertFrom-UpdateRevision ([byte[]](0, 0, 0, 0, 0x2B, 1, 0, 0))) 0x12B '8바이트: 뒤 4바이트 (0x12B)'
    Assert-Eq (ConvertFrom-UpdateRevision ([byte[]](0, 0, 0, 0, 9, 8, 0, 0))) 0x809 '실제 reg 출력 0000000009080000 → 0x809'
    Assert-Eq (ConvertFrom-UpdateRevision ([byte[]](0, 0, 0, 0, 0x1E, 0, 0, 0))) 0x1E 'Mozilla 예 000000001E000000 → 0x1E'
    Assert-Eq (ConvertFrom-UpdateRevision ([byte[]](0x2F, 1, 0, 0))) 0x12F '새 Windows 11 4바이트 2F010000 → 0x12F'
    Assert-Eq (ConvertFrom-UpdateRevision ([byte[]](0x1D, 1, 0, 0))) 0x11D '1D 01 00 00 → 0x11D'
    Assert-Eq (ConvertFrom-UpdateRevision ([byte[]](0x15, 0x12, 0x20, 0x0A, 0, 0, 0, 0))) 0x0A201215 '뒤가 0 이면 앞 4바이트 (AMD)'
    Assert-Eq (ConvertFrom-UpdateRevision 303) 0x12F 'DWORD (Current Record Version)'
    foreach ($x in @($null, ([byte[]](0, 0, 0, 0, 0, 0, 0, 0)), ([byte[]](255, 255, 255, 255)), -1, 0, 'abc', ([byte[]](1, 2)))) { Assert ($null -eq (ConvertFrom-UpdateRevision $x)) "모름: $x" }
    Assert-Eq (Get-CpuSignature 'BFEBFBFF000B0671' '') 0xB0671 'ProcessorId 뒤 8자리 (i9-13900K)'
    Assert-Eq (Get-CpuSignature 'BFEBFBFF000B06F2' '') 0xB06F2 'C0 (i5-13400)'
    Assert-Eq (Get-CpuSignature '178BFBFF00A20F12' '') 0xA20F12 'AMD'
    Assert-Eq (Get-CpuSignature '' 'Intel64 Family 6 Model 183 Stepping 1') 0xB0671 'Identifier 에서 (모델 183 = 0xB7)'
    Assert-Eq (Get-CpuSignature '0000000000000000' 'Intel64 Family 6 Model 191 Stepping 2') 0xB06F2 'ProcessorId 가 0 이면 Identifier'
    Assert-Eq (Get-CpuSignature $null 'AMD64 Family 25 Model 33 Stepping 2') 0xA20F12 'AMD 확장 패밀리'
    Assert ($null -eq (Get-CpuSignature '' '')) '모름'; Assert ($null -eq (Get-CpuSignature 'xyz' 'Family 6 Model 999 Stepping 1')) '잘못된 값'
    $old = [pscustomobject]@{ Identifier = 'Intel64 Family 6 Model 183 Stepping 1'; 'Update Revision' = [byte[]](0, 0, 0, 0, 0x2B, 1, 0, 0); 'Previous Update Revision' = [byte[]](0, 0, 0, 0, 0x1D, 1, 0, 0) }
    $mi = Get-MicrocodeInfo '' $old
    Assert-Eq $mi.Sig '0xB0671' '서명'; Assert-Eq $mi.Rev '0x12B' '실행 중'; Assert-Eq $mi.BiosRev '0x11D' 'BIOS'
    # 두 형식이 함께 있으면 새 값(Current/Firmware Record Version)이 우선 — 예전 값은 일부러 다르게 (0x12B·0x11D)
    $new = [pscustomobject]@{ 'Current Record Version' = 303; 'Firmware Record Version' = 299; 'Update Revision' = [byte[]](0x2B, 1, 0, 0); 'Previous Update Revision' = [byte[]](0, 0, 0, 0, 0x1D, 1, 0, 0) }
    $mi2 = Get-MicrocodeInfo 'BFEBFBFF000B0671' $new
    Assert-Eq $mi2.Rev '0x12F' '새 Windows 11: Current Record Version'; Assert-Eq $mi2.BiosRev '0x12B' 'Firmware Record Version'; Assert-Eq $mi2.Sig '0xB0671' 'ProcessorId'
    $none = Get-MicrocodeInfo 'BFEBFBFF000B0671' $null
    Assert ($none.Rev -eq '' -and $none.BiosRev -eq '' -and $none.Sig -eq '0xB0671') '레지스트리를 못 읽으면 빈 값'
    $src = [IO.File]::ReadAllText((Join-Path $root 'PCCheck.ps1'))
    Assert ($src -match 'Get-MicrocodeInfo \(\[string\]\$cpu\.ProcessorId\) \$cpuReg') '수집 단계에서 사용'
    Assert ($src -match "Get-ItemProperty 'HKLM:\\HARDWARE\\DESCRIPTION\\System\\CentralProcessor\\0'") '읽기 전용 레지스트리'
}
It 'Intel 13·14세대 마이크로코드: 0x12B 전이면 BIOS 업데이트 경고, 0x12B~0x12F 전은 권장, 최신이면 보호됨, 최신인데 CPU 오류면 열화·보증 안내 (영어)' {
    $mk = { param($cpu, $sig, $rev, $over) if (-not $over) { $over = @{} }; $d = New-Scenario $over; $d.System.CPU = $cpu; $d.System.CpuSig = $sig; $d.System.Microcode = $rev; $d }
    $f13 = { param($dx) , @(@($dx.Findings) | Where-Object { $_.Title -match '13·14세대' }) }   # 한 개여도 배열로 (풀리면 사전의 Count·[0] 이 됨)
    $a = & $mk '13th Gen Intel(R) Core(TM) i9-13900K' '0xB0671' '0x129'
    Assert-Eq (Get-RaptorVminStatus $a).State 'old' '0x129 는 근본 수정 전'
    $dx = Get-Diagnosis -Data $a; $f = & $f13 $dx
    Assert ($f.Count -eq 1 -and $f[0].Level -eq 'warn' -and $f[0].Title -match 'BIOS 업데이트 필요 \(마이크로코드 0x129 → 0x12F 이상\)') "old: $($f.Title)"
    Assert ($f[0].Detail -match '근본 수정\(0x12B\)이 없습니다' -and $f[0].Detail -notmatch 'RMA') '오류가 없으면 보증 안내 없음'
    Assert (-not (@($dx.Causes) | Where-Object { $_.Key -eq 'CPU_OC' })) '오류가 없으면 원인 점수 없음'
    $b = & $mk 'Intel(R) Core(TM) i7-14700K' '0xB0671' '0x12B'; $fb = & $f13 (Get-Diagnosis -Data $b)
    Assert ($fb[0].Level -eq 'info' -and $fb[0].Title -match '마이크로코드 0x12B \(근본 수정 적용, 0x12F 이상 권장\)') "partial: $($fb.Title)"
    $c = & $mk 'Intel(R) Core(TM) i9-14900KF' '0xB0671' '0x12F'; $dc = Get-Diagnosis -Data $c; $fc = & $f13 $dc
    Assert ($fc[0].Level -eq 'info' -and $fc[0].Title -match '마이크로코드 0x12F \(보호 적용됨\)') "ok: $($fc.Title)"; Assert-Eq $dc.Grade '양호' '최신이면 양호'
    Assert-Eq (Get-RaptorVminStatus (& $mk 'Intel(R) Core(TM) i9-14900K' '0xB0671' '0x137')).State 'ok' '더 새 리비전(0x137)도 보호됨'
    $w = & $mk 'Intel(R) Core(TM) i9-14900K' '0xB0671' '0x12F' @{ Whea = @([ordered]@{ T = (T 1); Id = 19; Level = 3; Comp = 'Processor Core'; Msg = 'corrected' }) }
    $dw = Get-Diagnosis -Data $w; $fw = & $f13 $dw
    Assert ($fw[0].Level -eq 'warn' -and $fw[0].Title -match '마이크로코드 0x12F 인데도 CPU 오류') "최신인데 WHEA 19: $($fw.Title)"
    Assert ($fw[0].Detail -match 'RMA' -and $fw[0].Detail -match '최대 5년') '보증 안내'; Assert (@($dw.Causes) | Where-Object { $_.Key -eq 'CPU_OC' }) 'CPU 원인 점수 (+10)'
    $ill = & $mk 'Intel(R) Core(TM) i9-14900K' '0xB0671' '0x12F' @{ BugChecks = @([ordered]@{ T = (T 1); Code = '0x1e'; Params = @('0xffffffffc000001d', '0x0', '0x0', '0x0') }) }
    Assert ((& $f13 (Get-Diagnosis -Data $ill))[0].Title -match '인데도 CPU 오류') '잘못된 CPU 명령(0xC000001D)도 CPU 오류 근거'
    Assert ((Get-BugParamHint '0x1e' @('0xffffffffc000001d')) -match '잘못된 CPU 명령') '블루스크린 매개변수 해석'
    $gpu = & $mk 'Intel(R) Core(TM) i9-14900K' '0xB0671' '0x12F' @{ BugChecks = @([ordered]@{ T = (T 1); Code = '0x116' }) }
    Assert ((& $f13 (Get-Diagnosis -Data $gpu))[0].Level -eq 'info') '그래픽 블루스크린(0x116)은 CPU 열화 근거 아님'
    $ow = & $mk '13th Gen Intel(R) Core(TM) i9-13900K' '0xB0671' '0x11D' @{ BugChecks = @([ordered]@{ T = (T 1); Code = '0x124' }) }
    $ow.Encryption = [ordered]@{ Source = 'wmi'; Drive = 'C:'; Protection = 'on'; Conversion = 1; RecoveryPassword = $true }
    $ow.System.BIOSDate = (T 1500)
    $dow = Get-Diagnosis -Data $ow; $fo = & $f13 $dow
    Assert ($fo[0].Detail -match '업데이트 뒤에도 계속되면 CPU 보증\(RMA\)' -and $fo[0].Detail -match 'BitLocker') "오류 + 예전 마이크로코드 + BitLocker: $($fo[0].Detail)"
    Assert (-not (@($dow.Findings) | Where-Object { $_.Title -match 'BIOS 가 오래됨' })) 'BIOS 업데이트 안내가 겹치지 않게'
    $amd = New-Scenario @{ BugChecks = @([ordered]@{ T = (T 1); Code = '0x124' }) }; $amd.System.BIOSDate = (T 1500)
    Assert (@((Get-Diagnosis -Data $amd).Findings) | Where-Object { $_.Title -match 'BIOS 가 오래됨' }) '대조: 다른 CPU 는 오래된 BIOS 안내 그대로'
    $un = & $mk '13th Gen Intel(R) Core(TM) i9-13900K' '' ''; $fu = & $f13 (Get-Diagnosis -Data (RoundTrip $un))
    Assert ($fu[0].Title -eq 'Intel 13·14세대 CPU' -and $fu[0].Detail -match '0x12F 이상') '마이크로코드를 모르면(예전 JSON) BIOS 업데이트 안내만'
    $mis = & $mk 'Intel(R) Core(TM) i9-14900K' '0xB06F2' '0x3E'
    Assert (-not (Get-RaptorVminStatus $mis).Applies) '서명이 다르면(0xB06F2) 0x12B 와 비교하지 않음'
    $hx = & $mk '13th Gen Intel(R) Core(TM) i7-13650HX' '0xB0671' '0x12B'
    Assert (-not (Get-RaptorVminStatus $hx).Applies) 'HX 노트북은 같은 서명이어도 대상 아님'
    $rep = & $mk 'Intel(R) Core(TM) i7-14700K' '0xB0671' '0x12B'; $rep.System.MicrocodeBios = '0x11D'; $rep.System.Cores = 20; $rep.System.Threads = 28
    $h = New-HtmlReport -Data $rep -Dx (Get-Diagnosis -Data $rep)
    Assert ($h -match 'CPU 서명 / 마이크로코드</td><td>0xB0671 / 0x12B \(BIOS 가 넣은 것은 0x11D') '시스템 정보 줄'
    Assert ($h -match '\(20C/28T\) &#183; 마이크로코드 0x12B') '부품 요약 CPU 줄'
    Assert ((New-HtmlReport -Data (New-Scenario @{}) -Dx (Get-Diagnosis -Data (New-Scenario @{}))) -notmatch 'CPU 서명') '예전 JSON 은 줄 없음'
    Assert-Eq (Get-MicrocodeText ([ordered]@{ CpuSig = '0xB0671'; Microcode = '0x12F'; MicrocodeBios = '0x12F' })) '0xB0671 / 0x12F' '같으면 BIOS 표시 없음'
    $old = $script:UiLang; $script:UiLang = 'en'
    try {
        foreach ($d in $a, $b, $c, $w, $ow, $un) { foreach ($x in (& $f13 (Get-Diagnosis -Data $d))) { $e = Tr "$($x.Title) $($x.Detail)"; Assert ($e -notmatch '[가-힣]') "영어: $e" } }
        $e = Tr (Get-BugParamHint '0x1e' @('0xffffffffc000001d')); Assert ($e -notmatch '[가-힣]') "영어: $e"
        $he = New-HtmlReport -Data $rep -Dx (Get-Diagnosis -Data $rep); $ko = @([regex]::Matches($he, '[^<>"]{0,15}[가-힣]+[^<>"]{0,15}') | ForEach-Object { $_.Value }); Assert-Eq $ko.Count 0 "영어 보고서: $($ko -join ' | ')"
        Assert ($he -match 'CPU signature / microcode' -and $he -match 'BIOS provided 0x11D') '영어 줄'
    } finally { $script:UiLang = $old }
}
It '저장장치 이벤트: 디스크 번호(장치 경로·Disk N·디스크 N·Ntfs 드라이브 문자), USB 의 153 은 외장으로, 내부 디스크 52(SMART 고장 예측)는 즉시 백업 (영어)' {
    Assert-Eq (Get-EventDiskNumber 'The device, \Device\Harddisk2\DR2, has a bad block.') 2 '장치 경로'
    Assert-Eq (Get-EventDiskNumber 'The IO operation at logical block address 0x1234 for Disk 3 (PDO name: \Device\00000034) was retried.') 3 'disk 153 영어 본문'
    Assert-Eq (Get-EventDiskNumber '디스크 3(PDO 이름: \Device\0000004a)의 논리 블록 주소 0x2b0 에서 IO 작업을 다시 시도했습니다.') 3 'disk 153 한국어 본문'
    foreach ($x in 'nothing', 'Disk 0x12 failed', '\Device\HarddiskVolume3', '', $null, 'The name of the file is "\Users\kim\Backup Disk 2"', '\자료\외장디스크1') { Assert ($null -eq (Get-EventDiskNumber $x)) "번호 없음: $x" }
    Assert-Eq (Resolve-EventDiskNumber @('\Device\Harddisk1\DR1', '0x3f2', 1) 'IO 작업을 다시 시도했습니다.' $null) 1 '속성의 장치 경로가 먼저 (언어와 무관)'
    $map = @{ 'C:' = 0; 'E:' = 2 }
    Assert-Eq (Resolve-EventDiskNumber @('E:', '\Device\HarddiskVolume7', '0x0') 'A corruption was discovered in the file system structure on volume E:.' $map) 2 'Ntfs 55: 드라이브 문자 → 디스크 번호'
    Assert ($null -eq (Resolve-EventDiskNumber @('F:') 'x' $map)) '표에 없는 문자는 모름'; Assert ($null -eq (Resolve-EventDiskNumber $null '' $null)) '아무것도 없음'
    Assert ((Test-SkipLiveDiskEvent 1 @(1, 3)) -and (Test-SkipLiveDiskEvent '3' @(1, 3))) 'USB 번호면 뺌'
    Assert (-not (Test-SkipLiveDiskEvent 0 @(1)) -and -not (Test-SkipLiveDiskEvent $null @(1)) -and -not (Test-SkipLiveDiskEvent 1 @()) -and -not (Test-SkipLiveDiskEvent 'x' @(1))) '내부·모름·목록 없음은 그대로 셈'
    $disks = @([ordered]@{ Name = 'Samsung SSD 980 PRO'; DeviceId = '0'; Media = 'SSD'; Bus = 'NVMe'; SizeGB = 1000; Health = 'Healthy' }, [ordered]@{ Name = 'SanDisk Ultra USB'; DeviceId = '1'; Media = 'Unspecified'; Bus = 'USB'; SizeGB = 32; Health = 'Healthy' })
    $usb = New-Scenario @{ Disks = $disks; DiskEvents = @(1..3 | ForEach-Object { [ordered]@{ T = (T $_); Source = 'disk'; Id = 153; DiskNum = (Get-EventDiskNumber 'for Disk 1 (PDO name: \Device\00000034) was retried'); Msg = 'retried' } }) }
    $du = Get-Diagnosis -Data $usb
    Assert (-not (@($du.Causes) | Where-Object { $_.Key -eq 'DISK' })) 'USB 디스크의 153 은 디스크 원인 아님'
    Assert (@($du.Findings) | Where-Object { $_.Title -match 'USB·카드 리더 디스크 오류 3 건' }) '외장 안내'
    $p52 = New-Scenario @{ Disks = $disks; DiskEvents = @([ordered]@{ T = (T 2); Source = 'disk'; Id = 52; DiskNum = 0; Msg = 'The driver has detected that device \Device\Harddisk0\DR0 has predicted that it will fail.' }) }
    $d52 = Get-Diagnosis -Data $p52; $f52 = @(@($d52.Findings) | Where-Object { $_.Title -match '스스로 고장을 예측' })
    Assert ($f52.Count -eq 1 -and $f52[0].Level -eq 'bad') "내부 디스크 52 는 나쁨: $($f52.Title)"; Assert-Eq (Top $d52) 'DISK' '디스크가 1순위'
    $u52 = New-Scenario @{ Disks = $disks; DiskEvents = @([ordered]@{ T = (T 2); Source = 'disk'; Id = 52; DiskNum = 1; Msg = 'predicted that it will fail' }) }
    $du52 = Get-Diagnosis -Data $u52
    Assert (-not (@($du52.Findings) | Where-Object { $_.Title -match '스스로 고장을 예측' }) -and -not (@($du52.Causes) | Where-Object { $_.Key -eq 'DISK' })) 'USB 의 52 는 외장 안내만'
    $src = [IO.File]::ReadAllText((Join-Path $root 'PCCheck.ps1'))
    Assert ($src -match "@\(7, 11, 51, 52, 153, 154\) 'disk'") '52·154 수집'
    Assert ($src -match 'Resolve-EventDiskNumber @\(\$_\.Properties \| ForEach-Object \{ \$_\.Value \}\) \$tx \$letters') '수집에서 속성·드라이브 문자로 번호'
    Assert ($src -match 'Get-RecentHwEvents \$lastPoll \$sync\.SkipDisks \$sync\.LetterMap') '블랙박스가 외장 디스크 번호를 넘김'
    Assert ($src -match 'DiskNum = \$dn; Ext = \[bool\]\(\$null -ne \$dn -and \$extNums -contains \$dn\)') '수집 때 외장 여부(Ext) 기록'
    $old = $script:UiLang; $script:UiLang = 'en'
    try { foreach ($x in $f52) { $e = Tr "$($x.Title) $($x.Detail)"; Assert ($e -notmatch '[가-힣]') "영어: $e" }; $rs = @(@($d52.Causes) | ForEach-Object { @($_.Reasons) }); Assert ($rs.Count -ge 1) '원인 이유 있음'; foreach ($w in $rs) { $e = Tr ([string]$w); Assert ($e -notmatch '[가-힣]') "영어 이유: $e" } } finally { $script:UiLang = $old }
}
function New-AtaHex([object[]]$Records) {
    # 512바이트 SMART 섹터(16진 글자) — 기록 i 를 2 + 12*i 에 (나머지 0)
    $b = New-Object byte[] 512; $b[0] = 0x0A
    for ($i = 0; $i -lt $Records.Count; $i++) { $r = @($Records[$i]); for ($k = 0; $k -lt $r.Count; $k++) { $b[2 + 12 * $i + $k] = [byte]$r[$k] } }
    return ([BitConverter]::ToString($b) -replace '-', '')
}
$script:AtaFxData = '0A00010F00756320C671090000000303006160000000000000000432006363D2040000000000053300646408000000000000070F00503C5D0AB0050000000932006060100E00000000000A13006464000000000000000C320063634C040000000000BB3200646400000000000000BC3200646400000000000000C22200252D25000000000000C43200646401000000000000C51200646402000000000000C61000646400000000000000C73E00C8C80000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000082000000007B03000100017A020000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000026'
$script:AtaFxThr = '0A00010600000000000000000000030000000000000000000000041400000000000000000000052400000000000000000000071E000000000000000000000900000000000000000000000A61000000000000000000000C1400000000000000000000BB0000000000000000000000BC0000000000000000000000C20000000000000000000000C40000000000000000000000C50000000000000000000000C60000000000000000000000C700000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000A3'
function New-AtaDisk([string]$Media = 'HDD', [string]$Data = $script:AtaFxData, [string]$Thr = $script:AtaFxThr, [string]$Name = 'ST2000DM008-2FR102', $Predict = $false) {
    return [ordered]@{ Name = $Name; DeviceId = '1'; Media = $Media; Bus = 'SATA'; SizeGB = 1863; Health = 'Healthy'; TempC = 36; ReadErr = 0; SmartKey = 'k1'; Smart = [ordered]@{ Data = $Data; Thr = $Thr; Predict = $Predict } }
}
It 'SATA SMART: CrystalDiskInfo 와 같은 섹터 해석·판정 (주의·이유 줄, 가장자리 경우 11가지, 하드디스크·SSD 구분)' {
    $db = ConvertFrom-HexBytes $script:AtaFxData; $tb = ConvertFrom-HexBytes $script:AtaFxThr
    Assert ($db -is [byte[]] -and $db.Length -eq 512 -and $tb.Length -eq 512) '512바이트 두 섹터'
    $sha = { param($b) $h = New-Object Security.Cryptography.SHA256Managed; (($h.ComputeHash($b) | ForEach-Object { $_.ToString('x2') }) -join '') }
    Assert-Eq (& $sha $db) 'f2c28a9f0585612826980af6b2251fe6926306400b8d494fdd44c19b08bd370e' '자료 섹터 픽스처 (CrystalDiskInfo 덤프와 같은 바이트)'
    Assert-Eq (& $sha $tb) '6d43da1d330b753fbbbfea6d7063c4a0e0d7afc59bc96894c4daadf6fc2caa74' '임계 섹터 픽스처'
    Assert-Eq (ConvertTo-HexString $db) $script:AtaFxData '16진 왕복'
    Assert ($null -eq (ConvertFrom-HexBytes 'XYZ') -and $null -eq (ConvertFrom-HexBytes '') -and $null -eq (ConvertFrom-HexBytes 'ABC')) '잘못된 16진은 $null'
    $p = ConvertFrom-AtaSmart $db $tb
    Assert-Eq @($p.Attrs).Count 15 '속성 15개 (번호 0 은 건너뜀)'
    $by = @{}; foreach ($a in $p.Attrs) { $by[$a.Id] = $a }
    # 오프셋 표: 05 는 기록 3(38), 원시값 8, 임계 36 · 01 원시값 6바이트 0x00000971C620 · C5 원시값 2 · C2 현재 37 최악 45
    Assert ($by['05'].Cur -eq 100 -and $by['05'].Worst -eq 100 -and $by['05'].Thr -eq 36 -and $by['05'].Raw -eq 8) "05: $($by['05'] | ConvertTo-Json -Compress)"
    Assert ($by['01'].Raw -eq 158451232 -and $by['01'].Thr -eq 6 -and $by['01'].Cur -eq 117 -and $by['01'].Worst -eq 99) '01 원시값 6바이트'
    Assert ($by['07'].Raw -eq 95423069 -and $by['0A'].Thr -eq 97 -and $by['C5'].Raw16 -eq 2 -and $by['C2'].Cur -eq 37 -and $by['C2'].Worst -eq 45 -and $by['04'].Raw -eq 1234) '그 밖의 항목'
    $s = Get-AtaSmartInfo (New-AtaDisk)
    Assert-Eq $s.Status '주의' "CrystalDiskInfo 판정 주의: $($s.Status)"
    Assert-Eq (@($s.Reasons) -join "`n") "주의 [05] 재할당된 섹터 수 : 8`n주의 [C5] 보류 중인 섹터 수 : 2" '이유 줄 (CrystalDiskInfo 형식)'
    Assert ($s.R05 -eq 8 -and $s.RC5 -eq 2 -and $s.RC6 -eq 0 -and $s.RC7 -eq 0 -and $s.Type -eq 'HDD' -and -not $s.Bad.Count) '개수·종류'
    # 가장자리 경우 (조사 표 그대로: 하드디스크 기준 · SSD 기준)
    $cases = @(
        @('HDD', @(, @(5, 0x33, 0, 0x64, 0x64, 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0)), @(, @(5, 0x24)), '좋음', '원시값 FF FF FF FF 는 건너뜀'),
        @('HDD', @(, @(5, 0x33, 0, 0x64, 0x64, 0, 0, 1, 0, 0, 0, 0)), @(, @(5, 0x24)), '좋음', '아래 16비트만 봄 (65536 → 0)'),
        @('HDD', @(, @(5, 0x33, 0, 0x24, 0x24, 8, 0, 0, 0, 0, 0, 0)), @(, @(5, 0x24)), '주의', '현재 = 임계는 나쁨 아님 (<), 원시값 8 은 주의'),
        @('HDD', @(, @(5, 0x33, 0, 0x23, 0x23, 8, 0, 0, 0, 0, 0, 0)), @(, @(5, 0x24)), '나쁨', '현재 35 < 임계 36'),
        @('HDD', @(, @(0x0A, 0x13, 0, 0x60, 0x60, 0, 0, 0, 0, 0, 0, 0)), @(, @(0x0A, 0x61)), '나쁨', '0A 임계 아래는 알 수 없음보다 우선'),
        @('HDD', @(, @(0xC2, 0x22, 0, 0x1E, 0x1E, 0x46, 0, 0, 0, 0, 0, 0)), @(, @(0xC2, 0x2D)), '알 수 없음', '온도 C2 는 판정 제외, 05·C5·C6 없음'),
        @('HDD', @(, @(1, 0x0F, 0, 1, 1, 0, 0, 0, 0, 0, 0, 0)), @(, @(1, 0)), '알 수 없음', '임계 0 은 판정 안 함'),
        @('HDD', @(, @(1, 0x0F, 0, 0x64, 0x64, 0, 0, 0, 0, 0, 0, 0)), @(, @(1, 0xFE)), '나쁨', '임계 0xFE 도 숫자로 비교'),
        @('HDD', @(@(5, 0x33, 0, 0x64, 0x64, 0, 0, 0, 0, 0, 0, 0), @(5, 0x33, 0, 0x64, 0x64, 0, 0, 0, 0, 0, 0, 0)), @(, @(5, 0x24)), '알 수 없음', '같은 번호 두 번'),
        @('SSD', @(, @(0xAB, 0x32, 0, 5, 5, 0, 0, 0, 0, 0, 0, 0)), @(, @(0xAB, 0x0A)), '나쁨', 'SSD 는 모든 항목'),
        @('SSD', @(, @(5, 0x33, 0, 0x64, 0x64, 8, 0, 0, 0, 0, 0, 0)), @(, @(5, 0x0A)), '좋음', 'SSD 는 원시값 주의 없음'))
    foreach ($c in $cases) {
        $st = (Get-AtaSmartInfo (New-AtaDisk $c[0] (New-AtaHex $c[1]) (New-AtaHex $c[2]))).Status
        Assert-Eq $st $c[3] "$($c[4]) ($($c[0]))"
    }
    # 하드디스크 원시값 FF FF FF FF 는 개수로 쓰지 않음 · 두 섹터가 똑같으면 잘못된 자료 · 임계 섹터 없음(하드디스크) · 짧은 자료
    Assert ($null -eq (Get-AtaSmartInfo (New-AtaDisk 'HDD' (New-AtaHex @(, @(5, 0x33, 0, 0x64, 0x64, 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0))) (New-AtaHex @(, @(5, 0x24))))).R05) 'FF 는 개수 아님'
    $same = New-AtaHex @(, @(5, 0x24, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
    Assert-Eq (Get-AtaSmartInfo (New-AtaDisk 'HDD' $same $same)).Status '알 수 없음' '두 섹터가 같으면 믿지 않음'
    Assert-Eq (Get-AtaSmartInfo (New-AtaDisk 'HDD' $script:AtaFxData '')).Status '알 수 없음' '하드디스크인데 임계값 없음'
    Assert-Eq (Get-AtaSmartInfo (New-AtaDisk 'HDD' 'ABCD' $script:AtaFxThr)).Status '' '짧은 자료는 없는 것과 같음'
    Assert-Eq (Get-AtaSmartInfo ([ordered]@{ Name = 'x' })).Status '' 'SMART 없음'
    Assert-Eq (Get-AtaSmartInfo (New-AtaDisk 'HDD' '' '' 'x' $true)).Status '나쁨' '속성 없이 자체 고장 예측만'
    # 종류 모름(Unspecified): 회전 항목(03·0A)이 있으면 하드디스크, 이름에 SSD 면 SSD, 둘 다 아니면 두 기준이 같은 것만
    Assert-Eq (Get-AtaSmartInfo (New-AtaDisk 'Unspecified')).Type 'HDD' '스핀 업 항목 → 하드디스크'
    Assert-Eq (Get-AtaSmartInfo (New-AtaDisk '0')).Status '주의' '숫자 0(Unspecified)도'
    $one = New-AtaHex @(, @(5, 0x33, 0, 0x64, 0x64, 8, 0, 0, 0, 0, 0, 0)); $oneT = New-AtaHex @(, @(5, 0x0A))
    $u = Get-AtaSmartInfo (New-AtaDisk 'Unspecified' $one $oneT 'Samsung SSD 870 EVO 500GB'); Assert ($u.Type -eq 'SSD' -and $u.Status -eq '좋음') "이름에 SSD: $($u.Type) $($u.Status)"
    $u = Get-AtaSmartInfo (New-AtaDisk 'Unspecified' $one $oneT 'KINGSTON SA400S37240G'); Assert ($u.Type -eq '' -and $u.Status -eq '좋음') "모르면 원시값 주의 없음: $($u.Type) $($u.Status)"
    $u = Get-AtaSmartInfo (New-AtaDisk 'Unspecified' (New-AtaHex @(, @(0xAB, 0x32, 0, 5, 5, 0, 0, 0, 0, 0, 0, 0))) (New-AtaHex @(, @(0xAB, 0x0A))) 'KINGSTON SA400S37240G')
    Assert ($u.Status -eq '알 수 없음' -and -not @($u.Bad).Count) "모르면 SSD 기준으로만 나쁨인 항목(AB)은 나쁨도 좋음도 아님: $($u.Status)"
    # 이유 목록 (CrystalDiskInfo 와 같게): 하드디스크는 BE 를 더하고 16 을 뺌, SSD 는 온도(C2)까지 모든 항목
    $s2 = Get-AtaSmartInfo (New-AtaDisk 'HDD' (New-AtaHex @(@(5, 0x33, 0, 0x23, 0x23, 0, 0, 0, 0, 0, 0, 0), @(0xBE, 0x22, 0, 0x10, 0x10, 0x46, 0, 0, 0, 0, 0, 0), @(0xC5, 0x12, 0, 0x64, 0x64, 0, 0, 0, 0, 0, 0, 0))) (New-AtaHex @(@(5, 0x24), @(0xBE, 0x2D), @(0xC5, 0))))
    Assert ($s2.Status -eq '나쁨' -and (@($s2.Bad) -join ',') -eq '05' -and (@($s2.Reasons) -join ' / ') -eq '나쁨 (05) 재할당된 섹터 수 / 나쁨 (BE) 공기 흐름 온도') "하드디스크 이유 BE: $(@($s2.Reasons) -join ' / ')"
    $s3 = Get-AtaSmartInfo (New-AtaDisk 'HDD' (New-AtaHex @(@(5, 0x33, 0, 0x64, 0x64, 0, 0, 0, 0, 0, 0, 0), @(0x16, 0x23, 0, 0x10, 0x10, 0, 0, 0, 0, 0, 0, 0), @(0xC5, 0x12, 0, 0x64, 0x64, 0, 0, 0, 0, 0, 0, 0))) (New-AtaHex @(@(5, 0x24), @(0x16, 0x19), @(0xC5, 0))))
    Assert ($s3.Status -eq '나쁨' -and (@($s3.Bad) -join ',') -eq '16' -and -not @($s3.Reasons).Count) "16 은 상태엔 들어가고 이유 목록엔 없음: $(@($s3.Reasons) -join ' / ')"
    $d16 = New-AtaDisk 'HDD' (New-AtaHex @(@(5, 0x33, 0, 0x64, 0x64, 0, 0, 0, 0, 0, 0, 0), @(0x16, 0x23, 0, 0x10, 0x10, 0, 0, 0, 0, 0, 0, 0), @(0xC5, 0x12, 0, 0x64, 0x64, 0, 0, 0, 0, 0, 0, 0))) (New-AtaHex @(@(5, 0x24), @(0x16, 0x19), @(0xC5, 0)))
    $b16 = @((Get-Diagnosis -Data (New-Scenario @{ Disks = @($d16) })).Findings | Where-Object { $_.Title -match '임계값 아래' })
    Assert ($b16.Count -eq 1 -and $b16[0].Detail -match '^나쁨 \(16\) 헬륨 잔량\. ') "이유 줄이 없으면 번호·이름으로: $($b16.Detail)"
    $s4 = Get-AtaSmartInfo (New-AtaDisk 'SSD' (New-AtaHex @(@(0xAB, 0x32, 0, 5, 5, 0, 0, 0, 0, 0, 0, 0), @(0xC2, 0x22, 0, 0x10, 0x10, 0x46, 0, 0, 0, 0, 0, 0), @(0x05, 0x33, 0, 0x64, 0x64, 8, 0, 0, 0, 0, 0, 0))) (New-AtaHex @(@(0xAB, 0x0A), @(0xC2, 0x20), @(5, 0x0A))))
    Assert ($s4.Status -eq '나쁨' -and (@($s4.Bad) -join ',') -eq 'AB' -and (@($s4.Reasons) -join ' / ') -eq '나쁨 (AB) 제조사 고유 항목 / 나쁨 (C2) 온도') "SSD 이유는 온도까지 (주의 줄 없음): $(@($s4.Reasons) -join ' / ')"
    # SandForce 01 버그(현재 0·원시값 0)는 건너뜀
    Assert-Eq (Get-AtaSmartInfo (New-AtaDisk 'SSD' (New-AtaHex @(, @(1, 0x0F, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))) (New-AtaHex @(, @(1, 0x32))))).Status '좋음' 'SandForce 01'
    # 표 칸·원시값 표시
    Assert-Eq (Format-AtaSmartCell (New-AtaDisk)) '주의 (재할당 8 · 대기 2 · 복구 불가 0)' 'SMART 칸'
    Assert-Eq (Format-AtaSmartCell (New-AtaDisk 'HDD' (New-AtaHex @(, @(5, 0x33, 0, 0x23, 0x23, 8, 0, 0, 0, 0, 0, 0))) (New-AtaHex @(, @(5, 0x24))))) '나쁨 (05)' '나쁨 칸'
    Assert-Eq (Format-AtaSmartCell ([ordered]@{ Name = 'x'; Bus = 'SATA' }) $false) '알 수 없음 (관리자 권한 필요)' '관리자 아님'
    Assert-Eq (Format-AtaSmartCell ([ordered]@{ Name = 'x'; Bus = 'NVMe' }) $false) '' 'NVMe 는 이 칸 대상 아님'
    Assert ((Format-AtaRaw $by['01']) -eq '00000971C620' -and (Format-AtaRaw $by['05']) -eq '8' -and (Format-AtaRaw $by['C2']) -eq '37 °C') '원시값 표시'
}
It 'SATA SMART: root/wmi 자료를 디스크 번호로 묶기 (InstanceName 의 _0·대소문자, 임계 자료 없는 디스크는 속성 없이), 수집 결과 형식' {
    $db = ConvertFrom-HexBytes $script:AtaFxData; $tb = ConvertFrom-HexBytes $script:AtaFxThr
    $drives = @([pscustomobject]@{ Index = 0; PNPDeviceID = 'SCSI\DISK&VEN_TEST&PROD_HDD0\4&1A2B3C4D&0&000000' }, [pscustomobject]@{ Index = 1; PNPDeviceID = 'IDE\DISKTESTHDD1_____________________1.00____\5&ABC&0&0.0.0' },
        [pscustomobject]@{ Index = 2; PNPDeviceID = 'SCSI\DISK&VEN_NVME&PROD_X\5&1&0&000000' }, [pscustomobject]@{ Index = 3; PNPDeviceID = 'SCSI\DISK&VEN_TEST&PROD_HDD0\4&1A2B3C4D&0&000003' })
    $data = @([pscustomobject]@{ InstanceName = 'SCSI\Disk&Ven_TEST&Prod_HDD0\4&1a2b3c4d&0&000000_0'; Active = $true; VendorSpecific = $db },
        [pscustomobject]@{ InstanceName = 'IDE\DiskTESTHDD1_____________________1.00____\5&abc&0&0.0.0_0'; Active = $true; VendorSpecific = $db },
        [pscustomobject]@{ InstanceName = 'SCSI\Disk&Ven_NVMe&Prod_X\5&1&0&000000_0'; Active = $true; VendorSpecific = [byte[]](1..512 | ForEach-Object { 7 }) },
        [pscustomobject]@{ InstanceName = 'SCSI\Disk&Ven_TEST&Prod_HDD0\4&1a2b3c4d&0&000001_0'; Active = $true; VendorSpecific = $db })
    $thr = @([pscustomobject]@{ InstanceName = 'SCSI\Disk&Ven_TEST&Prod_HDD0\4&1a2b3c4d&0&000000_0'; Active = $true; VendorSpecific = $tb },
        [pscustomobject]@{ InstanceName = 'IDE\DiskTESTHDD1_____________________1.00____\5&abc&0&0.0.0'; Active = $true; VendorSpecific = $tb })
    $st = @([pscustomobject]@{ InstanceName = 'SCSI\Disk&Ven_TEST&Prod_HDD0\4&1a2b3c4d&0&000000_0'; Active = $true; PredictFailure = $false },
        [pscustomobject]@{ InstanceName = 'SCSI\Disk&Ven_NVMe&Prod_X\5&1&0&000000_0'; Active = $true; PredictFailure = $true })
    $j = Join-AtaSmartData $drives $data $thr $st
    Assert ($j['0'].Data -eq $script:AtaFxData -and $j['0'].Thr -eq $script:AtaFxThr -and $j['0'].Predict -eq $false) '대소문자·_0 무시하고 묶음'
    Assert ($j['1'].Data -and $null -eq $j['1'].Predict) '이름 끝 번호가 없어도 (상태 자료 없음)'
    Assert ($j['2'].Data -eq '' -and $j['2'].Predict -eq $true) '임계 자료 없는 디스크(NVMe 등)는 속성 없이 자체 판정만'
    Assert (-not $j.ContainsKey('3')) '다른 장치 번호(000001 ≠ 000003)는 묶지 않음'
    Assert-Eq (Join-AtaSmartData @() $data $thr $st).Count 0 '디스크 목록이 없으면 빈 결과'
    Assert-Eq (Join-AtaSmartData $drives $null $null $null).Count 0 'root/wmi 를 못 읽으면 빈 결과'
    # 같은 디스크 알아보기: 일련번호 해시 (원래 값은 저장하지 않음)
    $k = Get-DiskKey 'ST2000DM008-2FR102' ' ZFL0ABCD '
    Assert ($k -match '^[0-9a-f]{12}$' -and $k -eq (Get-DiskKey 'st2000dm008-2fr102' 'zfl0abcd') -and $k -ne (Get-DiskKey 'ST2000DM008-2FR102' 'ZFL0ABCE')) "해시: $k"
    Assert-Eq (Get-DiskKey 'X' '  ') '' '일련번호 없으면 추적 안 함'
    $src = (Get-Command Invoke-Collect).Definition
    Assert ($src -match 'Get-AtaSmartData' -and $src -match 'SmartKey = \(Get-DiskKey') '수집 단계에서 SMART·디스크 해시를 붙임'
    Assert ((Get-Command Get-AtaSmartData).Definition -notmatch 'Set-|Invoke-CimMethod|Remove-') '읽기만 함'
}
It 'SATA SMART: 진단·종합 상태·보고서 (불량 섹터 주의, 임계값 아래 나쁨, 자체 고장 예측, USB 제외, JSON 왕복, 영어)' {
    $d = New-Scenario @{ Disks = @((New-AtaDisk)) }
    $dx = Get-Diagnosis -Data $d
    $f = @($dx.Findings | Where-Object { $_.Title -match '불량 섹터 기록' })
    Assert ($f.Count -eq 1 -and $f[0].Level -eq 'warn' -and $f[0].Title -eq '불량 섹터 기록 (ST2000DM008-2FR102): 재할당 8 · 대기 2 · 복구 불가 0') "주의 안내: $($f.Title)"
    Assert ($f[0].Detail -match '주의 \[05\] 재할당된 섹터 수 : 8' -and $f[0].Detail -match 'CrystalDiskInfo') '근거 줄'
    Assert-Eq (Get-DiskStatus (New-AtaDisk)) '주의' '종합 상태 주의'
    Assert-Eq (Top $dx) 'DISK' '디스크가 1순위'
    $dx2 = Get-Diagnosis -Data (RoundTrip $d); Assert-Eq @($dx2.Findings | Where-Object { $_.Title -match '불량 섹터 기록' }).Count 1 'JSON 왕복'
    # 임계값 아래 → 나쁨
    $badD = New-AtaDisk 'HDD' (New-AtaHex @(@(5, 0x33, 0, 0x23, 0x23, 8, 0, 0, 0, 0, 0, 0), @(0xC5, 0x12, 0, 0x64, 0x64, 0, 0, 0, 0, 0, 0, 0))) (New-AtaHex @(@(5, 0x24), @(0xC5, 0)))
    $dx3 = Get-Diagnosis -Data (New-Scenario @{ Disks = @($badD) })
    $b = @($dx3.Findings | Where-Object { $_.Title -match '임계값 아래' })
    Assert ($b.Count -eq 1 -and $b[0].Level -eq 'bad' -and $b[0].Detail -match '나쁨 \(05\) 재할당된 섹터 수') "나쁨: $($b.Title) / $($b.Detail)"
    Assert-Eq (Get-DiskStatus $badD) '나쁨' '종합 나쁨'
    # 자체 고장 예측(속성 없이): 디스크 52 기록이 이미 있으면 그 안내로만 (중복 감점 없음)
    $pd = New-AtaDisk 'SSD' '' '' 'WDC WDS500G2B0A' $true
    $dx4 = Get-Diagnosis -Data (New-Scenario @{ Disks = @($pd) })
    Assert (@($dx4.Findings | Where-Object { $_.Title -match '스스로 고장을 예측함' }).Count -eq 1) '자체 고장 예측'
    $ev52 = @([ordered]@{ T = (T 1); Source = 'disk'; Id = 52; DiskNum = 1; Ext = $false; Msg = 'predict' })
    $dx5 = Get-Diagnosis -Data (New-Scenario @{ Disks = @($pd); DiskEvents = $ev52 })
    Assert-Eq @($dx5.Findings | Where-Object { $_.Title -match '스스로 고장을 예측함' }).Count 1 '52 기록과 겹치면 한 번만'
    # USB 디스크는 PC 고장 원인으로 보지 않음 · SSD 는 원시값 주의 없음
    $usb = New-AtaDisk; $usb.Bus = 'USB'
    Assert (-not @((Get-Diagnosis -Data (New-Scenario @{ Disks = @($usb) })).Findings | Where-Object { $_.Title -match '불량 섹터' }).Count) 'USB 제외'
    Assert (-not @((Get-Diagnosis -Data (New-Scenario @{ Disks = @((New-AtaDisk 'SSD')) })).Findings | Where-Object { $_.Title -match '불량 섹터' }).Count) 'SSD 는 원시값 주의 없음'
    # 보고서: SMART 칸·속성 표·판정 기준
    $html = New-HtmlReport -Data $d -Dx $dx
    Assert ($html -match 'SMART 속성: ST2000DM008-2FR102' -and $html -match '재할당 8 &#183; 대기 2' -and $html -match '00000971C620' -and $html -match '판정 기준: CrystalDiskInfo') '보고서 표'
    Assert ($html -match '<th>SMART</th>' -and $html -match '<th>속성 이름</th><th>현재값</th><th>최악값</th><th>임계값</th><th>원시값</th>') '디스크 표 SMART 칸·속성 표 머리글'
    $h0d = New-Scenario @{}; $h0 = New-HtmlReport -Data $h0d -Dx (Get-Diagnosis -Data $h0d)
    Assert ($h0 -notmatch '<th>SMART</th>' -and $h0 -notmatch 'SMART 속성') 'SATA SMART 자료가 없으면 칸·표 없음 (NVMe)'
    $na = New-Scenario @{ Disks = @([ordered]@{ Name = 'WDC WD10EZEX'; Media = 'HDD'; Bus = 'SATA'; SizeGB = 931; Health = 'Healthy' }) }; $na.Meta.IsAdmin = $false
    $hna = New-HtmlReport -Data $na -Dx (Get-Diagnosis -Data $na)
    Assert ($hna -match '<th>SMART</th>' -and $hna -match '알 수 없음 \(관리자 권한 필요\)') '관리자 아니면 SATA 디스크 SMART 칸에 권한 필요'
    $good = [ordered]@{ Name = 'x'; Media = 'HDD'; Bus = 'SATA'; Smart = [ordered]@{ Data = (New-AtaHex @(, @(5, 0x33, 0, 0x64, 0x64, 0, 0, 0, 0, 0, 0, 0))); Thr = (New-AtaHex @(, @(5, 0x24))); Predict = $false } }
    Assert-Eq (Get-DiskStatus $good) '좋음' 'Windows 상태 없이 SMART 만 좋음'
    $old = $script:UiLang; $script:UiLang = 'en'
    try {
        foreach ($x in @($dx, $dx3, $dx4)) { foreach ($fi in @($x.Findings | Where-Object { $_.Category -eq 'DISK' })) { $t = Tr "$($fi.Title) $($fi.Detail)"; Assert ($t -notmatch '[가-힣]') "영어: $t" } }
        foreach ($x in @((Get-AtaSmartInfo (New-AtaDisk)).Reasons + (Get-AtaSmartInfo $badD).Reasons + (Get-AtaSmartInfo $pd).Reasons)) { $t = Tr $x; Assert ($t -notmatch '[가-힣]') "영어 이유: $t" }
        foreach ($x in @((Format-AtaSmartCell (New-AtaDisk)), (Format-AtaSmartCell $badD), '알 수 없음 (관리자 권한 필요)')) { $t = Tr $x; Assert ($t -notmatch '[가-힣]') "영어 칸: $t" }
        Assert-Eq (Tr '주의 [05] 재할당된 섹터 수 : 8') 'Warning [05] Reallocated Sectors Count : 8' '영어 이유 형식'
        $eh = New-HtmlReport -Data $d -Dx $dx
        $sec = [regex]::Match($eh, 'SMART attributes:[\s\S]*?</table>').Value
        Assert ($sec -and $sec -notmatch '[가-힣]' -and $sec -match 'Reallocated Sectors Count' -and $sec -match 'Spin-Up Time') "영어 속성 표: $($sec.Substring(0, [math]::Min(300, $sec.Length)))"
        foreach ($rp in @(@($d, $dx), @((New-Scenario @{ Disks = @($badD) }), $dx3), @((New-Scenario @{ Disks = @($pd) }), $dx4), @($na, (Get-Diagnosis -Data $na)))) {
            $he = New-HtmlReport -Data $rp[0] -Dx $rp[1]; $ko = @([regex]::Matches($he, '[^<>"]{0,15}[가-힣]+[^<>"]{0,15}') | ForEach-Object { $_.Value }); Assert-Eq $ko.Count 0 "영어 보고서: $($ko -join ' | ')"
            $se = Tr (Get-SummaryText $rp[0] $rp[1]); Assert ($se -notmatch '[가-힣]') "영어 요약: $se"
        }
        foreach ($n in '01', '03', '04', '05', '07', '09', '0A', '0C', '16', 'BB', 'BC', 'BE', 'C2', 'C4', 'C5', 'C6', 'C7', 'AB') { Assert ((Get-AtaAttrName $n -Ui) -notmatch '[가-힣]') "영어 이름 $n"; Assert ((Tr "나쁨 ($n) $(Get-AtaAttrName $n)") -notmatch '[가-힣]') "영어 나쁨 줄 $n" }
    } finally { $script:UiLang = $old }
}
It 'SATA SMART: 지난 검사 대비 불량 섹터 증가 추적 (이력에 해시·개수만, 기준값 붙이기, 증가는 위험·감소는 참고, 케이블 오류 증가)' {
    $d = New-Scenario @{ Disks = @((New-AtaDisk)) }
    $rows = @(Get-DiskHistoryRows $d)
    Assert ($rows.Count -eq 1 -and $rows[0].K -eq 'k1' -and $rows[0].R05 -eq 8 -and $rows[0].RC5 -eq 2 -and $rows[0].RC6 -eq 0 -and $rows[0].RC7 -eq 0) "이력 행: $($rows | ConvertTo-Json -Compress)"
    Assert (-not (($rows | ConvertTo-Json -Compress) -match 'ST2000|Data|Thr')) '이력에는 해시·개수만'
    # 기준값: 같은 디스크의 이번보다 앞선 가장 최근 기록 (나중 시각·다른 디스크 기록은 무시)
    $h = @(
        [pscustomobject]@{ Created = (T 20); Computer = 'A'; Disks = @([pscustomobject]@{ K = 'k1'; R05 = 0; RC5 = 0; RC6 = 0; RC7 = 0 }) },
        [pscustomobject]@{ Created = (T 10); Computer = 'B'; Disks = @([pscustomobject]@{ K = 'k1'; R05 = 4; RC5 = 3; RC6 = 0; RC7 = 0 }, [pscustomobject]@{ K = 'zz'; R05 = 99 }) },
        [pscustomobject]@{ Created = (T -1); Computer = 'A'; Disks = @([pscustomobject]@{ K = 'k1'; R05 = 50 }) },
        [pscustomobject]@{ Created = (T 5); Computer = 'A'; Counts = @{} })
    Add-DiskBaseline $d $h
    $pv = $d.Disks[0].SmartPrev
    Assert ($pv -and $pv.R05 -eq 4 -and $pv.RC5 -eq 3 -and $pv.T -eq (T 10)) "기준값: $($pv | ConvertTo-Json -Compress)"
    $s = Get-AtaSmartInfo $d.Disks[0]
    Assert-Eq (@($s.Grew) -join ' / ') '(05) 재할당된 섹터 수 [4->8]' '05 증가'
    Assert-Eq (@($s.Fell) -join ' / ') '(C5) 보류 중인 섹터 수 [3->2]' 'C5 감소'
    $dx = Get-Diagnosis -Data $d
    $g = @($dx.Findings | Where-Object { $_.Title -match '늘어나는 중' })
    Assert ($g.Count -eq 1 -and $g[0].Level -eq 'bad' -and $g[0].Detail -match '\[4->8\]') "증가 = 위험: $($g.Title) / $($g.Detail)"
    Assert (-not @($dx.Findings | Where-Object { $_.Title -match '불량 섹터 기록' }).Count) '증가 안내가 있으면 주의 안내는 합침'
    Assert (@($dx.Findings | Where-Object { $_.Title -match '줄어듦' -and $_.Level -eq 'info' }).Count -eq 1) '감소는 참고'
    $dxr = Get-Diagnosis -Data (RoundTrip $d); Assert-Eq @($dxr.Findings | Where-Object { $_.Title -match '늘어나는 중' }).Count 1 'JSON 왕복 (-FromJson 도 같은 결과)'
    # 첫 검사(기준 없음)는 증가 판단 안 함 · 일련번호 없는 디스크는 추적 안 함
    $d2 = New-Scenario @{ Disks = @((New-AtaDisk)) }; Add-DiskBaseline $d2 @()
    Assert ($null -eq (Get-Prop $d2.Disks[0] 'SmartPrev') -and -not @((Get-AtaSmartInfo $d2.Disks[0]).Grew).Count) '첫 검사'
    $d3 = New-Scenario @{ Disks = @((New-AtaDisk)) }; $d3.Disks[0].SmartKey = ''; Add-DiskBaseline $d3 $h
    Assert ($null -eq (Get-Prop $d3.Disks[0] 'SmartPrev')) '해시 없으면 추적 안 함'
    # JSON 에서 읽은 자료(개체)에도 붙음 (-HideName 은 JSON 을 거침)
    $d4 = RoundTrip (New-Scenario @{ Disks = @((New-AtaDisk)) }); Add-DiskBaseline $d4 $h
    Assert-Eq (Get-Prop (Get-Prop @($d4.Disks)[0] 'SmartPrev') 'R05') 4 'JSON 개체에도'
    # 케이블 오류(C7) 증가 → SATA 케이블 안내 (SSD 도)
    $c7 = New-AtaDisk 'SSD' (New-AtaHex @(@(5, 0x33, 0, 0x64, 0x64, 0, 0, 0, 0, 0, 0, 0), @(0xC7, 0x3E, 0, 0xC8, 0xC8, 12, 0, 0, 0, 0, 0, 0))) (New-AtaHex @(@(5, 0x0A), @(0xC7, 0)))
    $c7.SmartPrev = [ordered]@{ T = (T 7); R05 = 0; RC5 = $null; RC6 = $null; RC7 = 2 }
    $dx7 = Get-Diagnosis -Data (New-Scenario @{ Disks = @($c7) })
    $cf = @($dx7.Findings | Where-Object { $_.Title -match 'SATA 케이블' })
    Assert ($cf.Count -eq 1 -and $cf[0].Level -eq 'warn' -and $cf[0].Detail -match '10 회') "케이블: $($cf.Title) / $($cf.Detail)"
    # 이력 저장: Add-History 가 디스크 행을 남김
    $oldWd = $script:WorkDir; $oldEx = $script:ExtraHistoryDirs
    try {
        $script:WorkDir = Join-Path $OutDir ('wd_ata_' + [guid]::NewGuid().ToString('N')); $script:ExtraHistoryDirs = @()
        Add-History $d $dx
        $hj = @(Read-History)
        Assert (@($hj | Where-Object { @(Get-Arr (Get-Prop $_ 'Disks')).Count -and [string](Get-Prop @(Get-Prop $_ 'Disks')[0] 'K') -eq 'k1' }).Count -ge 1) '이력에 디스크 행'
    } finally { $script:WorkDir = $oldWd; $script:ExtraHistoryDirs = $oldEx }
    $old = $script:UiLang; $script:UiLang = 'en'
    try {
        foreach ($x in @($dx, $dx7)) { foreach ($fi in @($x.Findings | Where-Object { $_.Title -match 'SATA|늘어나는|줄어듦|불량' })) { $t = Tr "$($fi.Title) $($fi.Detail)"; Assert ($t -notmatch '[가-힣]') "영어: $t" } }
        Assert-Eq (Tr "$($g[0].Title) $($g[0].Detail)") "Bad sectors are increasing (ST2000DM008-2FR102) Increased since the last scan ($(((T 10) -replace 'T', ' ').Substring(0, 16))): (05) Reallocated Sectors Count [4->8]. The hard disk keeps getting worse — back up now and replace it." '영어 증가 안내'
        foreach ($rp in @(@($d, $dx), @((New-Scenario @{ Disks = @($c7) }), $dx7))) {
            $he = New-HtmlReport -Data $rp[0] -Dx $rp[1]; $ko = @([regex]::Matches($he, '[^<>"]{0,15}[가-힣]+[^<>"]{0,15}') | ForEach-Object { $_.Value }); Assert-Eq $ko.Count 0 "영어 보고서: $($ko -join ' | ')"
        }
    } finally { $script:UiLang = $old }
}
It 'SATA SMART (리뷰 반영): 믿을 수 없는 자료(같은 번호 두 번·두 섹터가 같음·하드디스크 임계값 없음)는 임계값 아래·원시값 주의를 보지 않고 알 수 없음 (자체 고장 예측만 나쁨), 종류 모름은 두 기준이 다르면 알 수 없음 (영어)' {
    $r8 = @(5, 0x33, 0, 0x64, 0x64, 8, 0, 0, 0, 0, 0, 0); $c5 = @(0xC5, 0x12, 0, 0x64, 0x64, 0, 0, 0, 0, 0, 0, 0); $t56 = New-AtaHex @(@(5, 0x24), @(0xC5, 0))
    $one8 = New-AtaHex @(, $r8)
    $cases = @(
        @((New-AtaDisk 'HDD' (New-AtaHex @($r8, $c5, $c5)) $t56), '같은 번호 두 번 (재할당 8)'),
        @((New-AtaDisk 'HDD' $one8 $one8), '두 섹터가 같음 (재할당 8)'),
        @((New-AtaDisk 'HDD' $one8 ''), '하드디스크인데 임계값 없음 (재할당 8)'),
        @((New-AtaDisk 'HDD' (New-AtaHex @(@(5, 0x33, 0, 0x23, 0x23, 0, 0, 0, 0, 0, 0, 0), $c5, $c5)) $t56), '같은 번호 두 번 + 05 현재 35 < 임계 36'),
        @((New-AtaDisk 'Unspecified' $one8 '' 'KINGSTON SA400S37240G'), '종류 모름인데 임계값 없음'))
    foreach ($c in $cases) {
        $s = Get-AtaSmartInfo $c[0]
        Assert ($s.Status -eq '알 수 없음' -and -not $s.Caution -and -not @($s.Bad).Count -and -not @($s.Reasons).Count) "판정 ($($c[1])): $($s.Status) 주의=$($s.Caution) 나쁨=$(@($s.Bad) -join ',') 이유=$(@($s.Reasons) -join ' / ')"
        Assert-Eq (Format-AtaSmartCell $c[0]) '알 수 없음' "SMART 칸 ($($c[1]))"
        Assert ((Get-DiskStatus $c[0]) -ne '나쁨' -and (Get-DiskStatus $c[0]) -ne '주의') "종합 상태 ($($c[1])): $(Get-DiskStatus $c[0])"
        $dx = Get-Diagnosis -Data (New-Scenario @{ Disks = @($c[0]) })
        Assert (-not (@($dx.Findings) | Where-Object { $_.Title -match '불량 섹터|임계값 아래|SMART' })) "CrystalDiskInfo 주의·나쁨 안내 없음 ($($c[1])): $(@($dx.Findings | ForEach-Object { $_.Title }) -join ' | ')"
        Assert (-not (@($dx.Causes) | Where-Object { $_.Key -eq 'DISK' })) "디스크 원인 점수 없음 ($($c[1]))"
    }
    # 같은 번호가 두 번이면 원시값도 믿지 않음 — 이력·증가 추적에 쓰지 않음 (두 섹터가 같거나 임계값만 없으면 원시값은 그대로)
    $dd = New-AtaDisk 'HDD' (New-AtaHex @($r8, $c5, $c5)) $t56
    $s = Get-AtaSmartInfo $dd; Assert ($null -eq $s.R05 -and $null -eq $s.RC5) '같은 번호 두 번: 개수 없음'
    Assert-Eq @(Get-DiskHistoryRows ([ordered]@{ Disks = @($dd) })).Count 0 '이력에 남기지 않음'
    $dd.SmartPrev = [ordered]@{ T = '2026-11-11T12:00:00'; R05 = 2; RC5 = 0; RC6 = 0; RC7 = 0 }
    Assert (-not @((Get-AtaSmartInfo $dd).Grew).Count) '깨졌을 수 있는 자료로 증가 판정 안 함'
    Assert-Eq (Get-AtaSmartInfo (New-AtaDisk 'HDD' $one8 '')).R05 8 '임계값만 없으면 개수는 씀'
    Assert ($null -eq (Get-AtaSmartInfo (New-AtaDisk 'HDD' $one8 $one8)).R05) '두 섹터가 같으면 개수도 쓰지 않음'
    $di = New-AtaDisk 'HDD' $one8 $one8; $di.SmartPrev = [ordered]@{ T = '2026-11-11T12:00:00'; R05 = 2; RC5 = 0; RC6 = 0; RC7 = 0 }
    Assert (-not @((Get-AtaSmartInfo $di).Grew).Count -and -not @(Get-DiskHistoryRows ([ordered]@{ Disks = @($di) })).Count) '두 섹터가 같으면 증가 판정·이력 없음'
    # 종류 모름: 이름이 SSD 면(CrystalDiskInfo 이름 규칙) 회전 항목(03)이 있어도 SSD — 예전 SSD(인텔·키오시아 등)는 03·0A 도 보고
    $leg = New-AtaHex @(@(3, 0x03, 0, 0x64, 0x64, 0, 0, 0, 0, 0, 0, 0), @(4, 0x32, 0, 0x64, 0x64, 9, 0, 0, 0, 0, 0, 0), @(5, 0x33, 0, 0x64, 0x64, 4, 0, 0, 0, 0, 0, 0), @(9, 0x32, 0, 0x64, 0x64, 0x10, 0, 0, 0, 0, 0, 0), @(0xE8, 0x33, 0, 0x64, 0x64, 0, 0, 0, 0, 0, 0, 0))
    $legT = New-AtaHex @(@(3, 0), @(4, 0), @(5, 0x24), @(9, 0), @(0xE8, 0x0A))
    foreach ($nmx in 'INTEL SSDSA2CW120G3', 'KIOXIA-EXCERIA SATA SSD', 'OCZ-VERTEX4', 'SOLIDIGM SSDSC2KB480G8') {
        $sx = Get-AtaSmartInfo (New-AtaDisk 'Unspecified' $leg $legT $nmx)
        Assert ($sx.Type -eq 'SSD' -and $sx.Status -eq '좋음' -and -not $sx.Caution) "이름 규칙 ($nmx): $($sx.Type) $($sx.Status)"
    }
    $hx = Get-AtaSmartInfo (New-AtaDisk 'Unspecified' $leg $legT 'ST2000DM008-2FR102'); Assert ($hx.Type -eq 'HDD' -and $hx.Status -eq '주의') "이름이 SSD 가 아니면 회전 항목으로 하드디스크: $($hx.Type) $($hx.Status)"
    Assert-Eq (Get-AtaSmartInfo (New-AtaDisk 'HDD' $leg $legT 'INTEL SSDSA2CW120G3')).Type 'HDD' 'Windows 가 알려 준 종류가 먼저'
    # 자체 고장 예측은 자료를 못 믿어도 나쁨 (이유는 자체 판정만)
    $pp = Get-AtaSmartInfo (New-AtaDisk 'HDD' (New-AtaHex @(@(5, 0x33, 0, 0x23, 0x23, 8, 0, 0, 0, 0, 0, 0), $c5, $c5)) $t56 'ST2000DM008-2FR102' $true)
    Assert ($pp.Status -eq '나쁨' -and -not @($pp.Bad).Count -and (@($pp.Reasons) -join ' / ') -eq '나쁨 드라이브 자체 판정: 고장 예측 (SMART)') "예측: $($pp.Status) / $(@($pp.Reasons) -join ' / ')"
    # 종류 모름: 하드디스크 항목(05) 임계값 아래는 두 기준 모두 나쁨, SSD 기준으로만 나쁨(AA)이면 알 수 없음, 둘 다면 나쁨
    $k = 'KINGSTON SA400S37240G'
    $u1 = Get-AtaSmartInfo (New-AtaDisk 'Unspecified' (New-AtaHex @(, @(5, 0x33, 0, 0x23, 0x23, 0, 0, 0, 0, 0, 0, 0))) (New-AtaHex @(, @(5, 0x24))) $k)
    Assert ($u1.Type -eq '' -and $u1.Status -eq '나쁨' -and (@($u1.Bad) -join ',') -eq '05') "05: $($u1.Status)"
    $aa = @(0xAA, 0x32, 0, 5, 5, 0, 0, 0, 0, 0, 0, 0); $e7 = @(0xE7, 0x32, 0, 0x64, 0x64, 0, 0, 0, 0, 0, 0, 0)
    $u2d = New-AtaDisk 'Unspecified' (New-AtaHex @(@(1, 0x0F, 0, 0x64, 0x64, 0, 0, 0, 0, 0, 0, 0), @(9, 0x32, 0, 0x64, 0x64, 0, 0, 0, 0, 0, 0, 0), $aa, $e7)) (New-AtaHex @(@(1, 6), @(9, 0), @(0xAA, 10), @(0xE7, 0))) $k
    $u2 = Get-AtaSmartInfo $u2d; Assert ($u2.Status -eq '알 수 없음' -and -not @($u2.Bad).Count) "AA 만: $($u2.Status)"
    Assert-Eq (Format-AtaSmartCell $u2d) '알 수 없음' 'SMART 칸 (종합 상태는 Windows 상태를 따름)'
    $u2s = Get-AtaSmartInfo (New-AtaDisk 'SSD' (New-AtaHex @(@(1, 0x0F, 0, 0x64, 0x64, 0, 0, 0, 0, 0, 0, 0), $aa)) (New-AtaHex @(@(1, 6), @(0xAA, 10))) $k); Assert-Eq $u2s.Status '나쁨' 'SSD 로 알면 그대로 나쁨'
    $u3 = Get-AtaSmartInfo (New-AtaDisk 'Unspecified' (New-AtaHex @(@(5, 0x33, 0, 0x23, 0x23, 0, 0, 0, 0, 0, 0, 0), $aa)) (New-AtaHex @(@(5, 0x24), @(0xAA, 10))) $k)
    Assert ($u3.Status -eq '나쁨' -and (@($u3.Bad) -join ',') -eq '05') "05 + AA: $($u3.Status) $(@($u3.Bad) -join ',')"
    $old = $script:UiLang; $script:UiLang = 'en'
    try { Assert-Eq (Tr (Format-AtaSmartCell $cases[0][0])) 'Unknown' '영어 칸' } finally { $script:UiLang = $old }
}
It 'SATA SMART (리뷰 반영): 지난 검사 뒤 불량 섹터·케이블 오류가 늘면 비교 상자도 새 문제로 (새 문제 없음 ✓ 아님), 같은 해시 디스크가 둘이면 비교하지 않음 (영어)' {
    $mk = { param($disks) $x = New-Scenario @{ Disks = @($disks) }; $x.Meta.Computer = 'SHOP-PC1'; $x }
    $d = & $mk (New-AtaDisk)
    $h = @([pscustomobject]@{ Created = (T 3); Computer = 'SHOP-PC1'; Health = 89; Disks = @([pscustomobject]@{ K = 'k1'; R05 = 4; RC5 = 2; RC6 = 0; RC7 = 0 }) })
    Add-DiskBaseline $d $h; $dx = Get-Diagnosis -Data $d; Add-Comparison $d $dx $h
    Assert (@($dx.Findings | Where-Object { $_.Title -match '늘어나는 중' }).Count -eq 1) '증가 안내'
    Assert ($dx.Previous.NewTotal -eq 1 -and $dx.Previous.New.Smart -eq 1) "새 문제 수: $($dx.Previous.NewTotal) / $($dx.Previous.New | ConvertTo-Json -Compress)"
    $html = New-HtmlReport -Data $d -Dx $dx
    Assert ($html -match "class='cmp bad'" -and $html -notmatch '새로 생긴 문제 없음' -and $html -match '디스크 SMART 오류 증가 1') '보고서 비교 상자'
    $sum = Get-SummaryText $d $dx; Assert ($sum -match '이후 새 문제 1 건' -and $sum -notmatch '새 문제 없음') "요약: $sum"
    # 케이블 오류(C7)만 늘어도 (SSD 도)
    $c7 = New-AtaDisk 'SSD' (New-AtaHex @(@(5, 0x33, 0, 0x64, 0x64, 0, 0, 0, 0, 0, 0, 0), @(0xC7, 0x3E, 0, 0xC8, 0xC8, 12, 0, 0, 0, 0, 0, 0))) (New-AtaHex @(@(5, 0x0A), @(0xC7, 0)))
    $d7 = & $mk $c7; $h7 = @([pscustomobject]@{ Created = (T 3); Computer = 'SHOP-PC1'; Health = 95; Disks = @([pscustomobject]@{ K = 'k1'; R05 = 0; RC7 = 2 }) })
    Add-DiskBaseline $d7 $h7; $dx7 = Get-Diagnosis -Data $d7; Add-Comparison $d7 $dx7 $h7
    Assert-Eq $dx7.Previous.New.Smart 1 '케이블 오류 증가도 새 문제'
    # 대조: 늘지 않았으면 0 · 비교 기준이 지난 검사보다 오래된 기록이면 '지난 검사 이후'로 세지 않음 · USB 디스크는 세지 않음
    $d0 = & $mk (New-AtaDisk); $h0 = @([pscustomobject]@{ Created = (T 3); Computer = 'SHOP-PC1'; Health = 89; Disks = @([pscustomobject]@{ K = 'k1'; R05 = 8; RC5 = 2; RC6 = 0; RC7 = 0 }) })
    Add-DiskBaseline $d0 $h0; $dx0 = Get-Diagnosis -Data $d0; Add-Comparison $d0 $dx0 $h0
    Assert ($dx0.Previous.NewTotal -eq 0 -and (New-HtmlReport -Data $d0 -Dx $dx0) -match '새로 생긴 문제 없음') '그대로면 새 문제 없음'
    $do = & $mk (New-AtaDisk); $ho = @([pscustomobject]@{ Created = (T 10); Computer = 'SHOP-PC1'; Health = 89; Disks = @([pscustomobject]@{ K = 'k1'; R05 = 4; RC5 = 2; RC6 = 0; RC7 = 0 }) }, [pscustomobject]@{ Created = (T 3); Computer = 'SHOP-PC1'; Health = 90 })
    Add-DiskBaseline $do $ho; Assert-Eq (Get-NewSince $do (ConvertTo-Date (T 3))).Smart 0 '더 오래된 기준과의 증가는 지난 검사 이후로 세지 않음'
    Assert (@((Get-AtaSmartInfo $do.Disks[0]).Grew).Count) '증가 안내 자체는 그대로'
    $du = New-AtaDisk; $du.Bus = 'USB'; $du.SmartPrev = [ordered]@{ T = (T 3); R05 = 4; RC5 = 2; RC6 = 0; RC7 = 0 }
    Assert-Eq (Get-NewSince (& $mk $du) (ConvertTo-Date (T 3))).Smart 0 'USB 디스크는 세지 않음'
    # 같은 해시(복제된 일련번호)를 쓰는 디스크가 둘: 다른 디스크의 값과 비교하지 않음 (기록 안에서 겹쳐도)
    $a = New-AtaDisk 'SSD' (New-AtaHex @(, @(0xC7, 0x3E, 0, 0xC8, 0xC8, 3, 0, 0, 0, 0, 0, 0))) (New-AtaHex @(, @(0xC7, 0))) 'SSD 128GB'; $a.SmartKey = 'a4dc1ef525ae'
    $b2 = New-AtaDisk 'SSD' (New-AtaHex @(, @(0xC7, 0x3E, 0, 0xC8, 0xC8, 0, 0, 0, 0, 0, 0, 0))) (New-AtaHex @(, @(0xC7, 0))) 'SSD 128GB'; $b2.SmartKey = 'a4dc1ef525ae'; $b2.DeviceId = '2'
    $dd = & $mk @($b2, $a); $hd = @([pscustomobject]@{ Created = (T 3); Computer = 'SHOP-PC1'; Health = 95; Disks = @([pscustomobject]@{ K = 'a4dc1ef525ae'; RC7 = 0 }, [pscustomobject]@{ K = 'a4dc1ef525ae'; RC7 = 3 }) })
    Add-DiskBaseline $dd $hd
    Assert (-not (@($dd.Disks) | Where-Object { $null -ne (Get-Prop $_ 'SmartPrev') })) '같은 해시 디스크 둘은 기준값 없음'
    Assert (-not @((Get-Diagnosis -Data $dd).Findings | Where-Object { $_.Title -match 'SATA 케이블' }).Count) '잘못된 케이블 오류 증가 없음'
    $d1 = & $mk $a; Add-DiskBaseline $d1 $hd
    Assert ($null -eq (Get-Prop $d1.Disks[0] 'SmartPrev')) '지금은 하나여도 그 기록 안에서 겹치면 비교하지 않음'
    $h1 = @($hd) + @([pscustomobject]@{ Created = (T 1); Computer = 'SHOP-PC1'; Health = 95; Disks = @([pscustomobject]@{ K = 'a4dc1ef525ae'; RC7 = 1 }) })
    $d1b = & $mk $a; Add-DiskBaseline $d1b $h1; Assert-Eq (Get-Prop (Get-Prop $d1b.Disks[0] 'SmartPrev') 'RC7') 1 '하나만 있는 최근 기록과는 비교'
    $old = $script:UiLang; $script:UiLang = 'en'
    try {
        $he = New-HtmlReport -Data $d -Dx $dx
        Assert ($he -match 'Disk SMART errors increased 1') '영어 비교 상자'
        $ko = @([regex]::Matches($he, '[^<>"]{0,15}[가-힣]+[^<>"]{0,15}') | ForEach-Object { $_.Value }); Assert-Eq $ko.Count 0 "영어 보고서에 한글 없음: $($ko -join ' | ')"
    } finally { $script:UiLang = $old }
}
$script:NvFx = '003601640A03000000000000000000000000000000000000000000000000000067452301000000000000000000000000785634020000000000000000000000003FB49600000000000000000000000000F8BF85000000000000000000000000004101000000000000000000000000000020030000000000000000000000000000DC0500000000000000000000000000000C0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000036013B010000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000'   # CrystalDiskInfo 형식 시험 로그 (조사 자료, SHA-256 a157956d…)
$script:NvRea = '004701640A010000000000000000000000000000000000000000000000000000002D3101000000000000000000000000C0F35E0100000000000000000000000087D61200000000000000000000000000B1CB7400000000000000000000000000E1100000000000000000000000000000DE050000000000000000000000000000E20900000000000000000000000000002500000000000000000000000000000000000000000000000000000000000000050000000000000000000000000000000C00000000000000450100000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000'   # 조사 자료의 구성 시험 로그 (54°C · 읽기 2천만 · 쓰기 2천3백만 단위 · 고온 12분)
function New-NvHex([hashtable]$Set, [string]$Base = $script:NvFx) {
    # 512바이트 NVMe 건강 로그(16진) — Base 에서 위치 → 바이트 값만 바꿈
    $b = ConvertFrom-HexBytes $Base
    foreach ($k in $Set.Keys) { $b[[int]$k] = [byte]$Set[$k] }
    return (ConvertTo-HexString $b)
}
function New-NvDisk([string]$Log = $script:NvFx, [string]$Name = 'Samsung SSD 990 PRO 2TB', $WcK = 357, $CcK = 358, [int]$Err = 0) {
    # Windows 는 NVMe 마모를 0, 온도·사용 시간을 비워 주는 경우가 많음 (조사 자료의 실제 사례)
    return [ordered]@{ Name = $Name; DeviceId = '0'; Media = 'SSD'; Bus = 'NVMe'; SizeGB = 1863; Health = 'Healthy'; TempC = $null; WearPct = 0; ReadErr = 0; SmartKey = 'n1'; Nvme = [ordered]@{ Log = $Log; Err = $Err; WcK = $WcK; CcK = $CcK } }
}
It 'NVMe 건강 로그: 읽기 전용 질의 요청·응답 확인 (Microsoft 예제·yagura 시험 자료), C# 코드는 질의만, 로그 해석 (CrystalDiskInfo·구성 시험 자료, 128비트 카운터)' {
    $toB = { param($w) $b = New-Object byte[] 48; for ($i = 0; $i -lt 12; $i++) { [Array]::Copy([BitConverter]::GetBytes([int]$w[$i]), 0, $b, $i * 4, 4) }; , $b }
    $w = @(Get-NvmeRequest 50 2 2 512); Assert-Eq $w.Count 12 'DWORD 12개'
    $rq = & $toB $w
    Assert-Eq (ConvertTo-HexString $rq) '320000000000000003000000020000000200000000000000280000000002000000000000000000000000000000000000' '건강 로그 요청 = Microsoft 예제 (장치 단위 50·NVMe 3·로그 2·건강 정보 2·위치 40·길이 512)'
    Assert-Eq (ConvertTo-HexString (& $toB @(Get-NvmeRequest 49 1 1 4096))) '310000000000000003000000010000000100000000000000280000000010000000000000000000000000000000000000' 'Identify 요청 = Microsoft 예제'
    # C# 코드: IOCTL_STORAGE_QUERY_PROPERTY(묻기만) 하나뿐, 장치를 접근 권한 0 으로 열기 (쓰기·명령 보내기 없음)
    if (-not ('PCCheckNvme' -as [type])) { Add-Type -TypeDefinition $script:NvmeSource }
    Assert-Eq ([PCCheckNvme]::QueryProperty) ([uint32]0x002D1400) 'IOCTL_STORAGE_QUERY_PROPERTY'
    Assert-Eq @([regex]::Matches($script:NvmeSource, '0x[0-9A-Fa-f]+')).Count 1 '다른 IOCTL 번호 없음'
    Assert ($script:NvmeSource.Contains('disk.ToString(), 0, 3, IntPtr.Zero, 3, 0, IntPtr.Zero)')) '접근 권한 0·읽기/쓰기 공유·이미 있는 장치만'
    Assert ($script:NvmeSource -notmatch 'WriteFile|GENERIC_|0x40000000|0xC0000000|ProtocolCommand|PROTOCOL_COMMAND|SCSI_PASS|ATA_PASS') '쓰기·명령 전달 없음'
    Assert ($script:SharedVars -contains 'NvmeSource') '수집 실행 공간에 전달'
    # 응답 확인 (yagura 시험): 받아들임 1가지·거부 6가지
    $ok = New-Object byte[] 560; [Array]::Copy($rq, $ok, 48); $ok[0] = 48; $ok[4] = 48; $ok[48] = 7; $ok[559] = 9
    $lg = Get-NvmeReplyData $ok 512
    Assert ($lg -and $lg.Count -eq 512 -and $lg[0] -eq 7 -and $lg[511] -eq 9) '응답 받아들임'
    $x = [byte[]]$ok.Clone(); $x[0] = 40; Assert ($null -eq (Get-NvmeReplyData $x 512)) 'Version 40 거부'
    $x = [byte[]]$ok.Clone(); $x[24] = 8; Assert ($null -eq (Get-NvmeReplyData $x 512)) '자료 위치가 머리 안 거부'
    $x = [byte[]]$ok.Clone(); $x[28] = 100; $x[29] = 0; Assert ($null -eq (Get-NvmeReplyData $x 512)) '짧은 길이 거부'
    $x = New-Object byte[] 100; [Array]::Copy($ok, $x, 100); Assert ($null -eq (Get-NvmeReplyData $x 512)) '잘린 응답 거부'
    $x = [byte[]]$ok.Clone(); $x[4] = 40; Assert ($null -eq (Get-NvmeReplyData $x 512)) '응답 머리 크기(Size 48)가 다르면 거부'
    $x = [byte[]]$ok.Clone(); $x[24] = 100; Assert ($null -eq (Get-NvmeReplyData $x 512)) '자료가 응답 밖으로 나가면 거부 (예외 없이)'
    Assert ($null -eq (Get-NvmeReplyData $null 512)) '응답 없음'
    # 실제 호출: 없는 디스크는 오류 번호만 (Windows 가 아니면 호출 자체가 안 돼도 예외 없이 -3)
    $r = Get-NvmeHealthRaw 999
    Assert ($r.Log -eq '' -and $r.Err -ne 0 -and $null -eq $r.WcK) "없는 디스크: $($r | ConvertTo-Json -Compress)"
    if ($script:IsWin) { Assert-Eq $r.Err 2 '없는 디스크 = 파일 없음' }
    $r0 = Get-NvmeHealthRaw 0
    Assert (($r0.Log.Length -eq 1024 -and $r0.Err -eq 0) -or ($r0.Log -eq '' -and $r0.Err -ne 0)) "디스크 0: 읽었거나 이유 ($($r0.Err))"
    # 로그 해석: CrystalDiskInfo 형식 시험 로그 (조사 자료와 같은 바이트)
    $fx = ConvertFrom-HexBytes $script:NvFx
    $sha = ([BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash([byte[]]$fx)) -replace '-', '').ToLower()
    Assert-Eq $sha 'a157956db93f3009de88c2cbe18f2e9246f11b5bb40747f563955a68d076639a' '조사 자료와 같은 시험 로그'
    $h = ConvertFrom-NvmeHealthLog $fx
    Assert ($h.Crit -eq 0 -and $h.TempC -eq 37 -and $h.Spare -eq 100 -and $h.SpareThr -eq 10 -and $h.Used -eq 3 -and $h.ReadUnits -eq 0x01234567 -and $h.WriteUnits -eq 0x02345678 -and $h.PowerCycles -eq 800 -and $h.PowerOnHours -eq 1500 -and $h.Unsafe -eq 12 -and $h.MediaErr -eq 0 -and $h.ErrLog -eq 0 -and $h.WarnMin -eq 0 -and $h.CritMin -eq 0) "CrystalDiskInfo 시험 로그: $($h | ConvertTo-Json -Compress)"
    $h2 = ConvertFrom-NvmeHealthLog (ConvertFrom-HexBytes $script:NvRea)
    Assert ($h2.TempC -eq 54 -and $h2.Used -eq 1 -and $h2.ReadUnits -eq 20000000 -and $h2.WriteUnits -eq 23000000 -and $h2.PowerCycles -eq 1502 -and $h2.PowerOnHours -eq 2530 -and $h2.Unsafe -eq 37 -and $h2.ErrLog -eq 5 -and $h2.WarnMin -eq 12 -and $h2.CritMin -eq 0) "구성 시험 로그: $($h2 | ConvertTo-Json -Compress)"
    Assert ((Format-NvmeTB $h2.ReadUnits) -eq '10.24' -and (Format-NvmeTB $h2.WriteUnits) -eq '11.78' -and (Format-NvmeTB $h.WriteUnits) -eq '18.94') '읽은·쓴 양 TB (1 단위 = 512000 바이트)'
    # 128비트 카운터: 위 64비트도 (2^64 + 1) · 온도 0 = 알려 주지 않음 · 짧은 로그 = 없음
    $z = New-NvHex @{ 160 = 1; 168 = 1 } ('00' * 512); $h3 = ConvertFrom-NvmeHealthLog (ConvertFrom-HexBytes $z)
    Assert ($h3.MediaErr -gt 1.8e19 -and $null -eq $h3.TempC) "128비트: $($h3.MediaErr)"
    Assert ($null -eq (ConvertFrom-NvmeHealthLog (New-Object byte[] 100))) '짧은 로그'
    # 펌웨어가 모두 FF 를 주어도(128비트 최댓값) 진단·보고서·영어가 예외 없이
    $ff = New-NvDisk ('FF' * 512); $dff = New-Scenario @{ Disks = @($ff) }; $xff = Get-Diagnosis -Data $dff
    Assert ((Get-NvmeInfo $ff).Status -eq '나쁨' -and @($xff.Findings | Where-Object { $_.Title -match '^NVMe 미디어 오류 기록 \(.+\): \d+ 회$' }).Count -eq 1) "모두 FF: $(@($xff.Findings | ForEach-Object { $_.Title }) -join ' | ')"
    $hff = New-HtmlReport -Data $dff -Dx $xff; $sec = [regex]::Match($hff, 'NVMe 건강 정보[\s\S]*?</table>').Value; Assert ($sec -and $sec -notmatch 'E\+\d' -and $sec -match '<td>미디어&#183;무결성 오류</td><td>\d{30,}</td>') "모두 FF 보고서 (지수 표기 없음): $sec"
    $old = $script:UiLang; $script:UiLang = 'en'
    try { $he = New-HtmlReport -Data $dff -Dx $xff; $ko = @([regex]::Matches($he, '[^<>"]{0,15}[가-힣]+[^<>"]{0,15}') | ForEach-Object { $_.Value }); Assert-Eq $ko.Count 0 "모두 FF 영어 보고서: $($ko -join ' | ')" } finally { $script:UiLang = $old }
}
It 'NVMe 건강 판정: CrystalDiskInfo 와 같은 결과 (위험 경고 비트·예비 공간 기준·남은 수명·가상 디스크, 미디어 오류·온도는 상태에 안 넣음 — 시험 자료 20가지)' {
    $cases = @(
        @('healthy', @{}, '좋음'), @('cw_bit0', @{ 0 = 0x01 }, '나쁨'), @('cw_bit1', @{ 0 = 0x02 }, '나쁨'), @('cw_bit2', @{ 0 = 0x04 }, '나쁨'),
        @('cw_bit3', @{ 0 = 0x08 }, '나쁨'), @('cw_bit4', @{ 0 = 0x10 }, '나쁨'), @('cw_bit5', @{ 0 = 0x20 }, '나쁨'), @('cw_0C', @{ 0 = 0x0C }, '나쁨'),
        @('spare_below_thr', @{ 3 = 9; 4 = 10 }, '나쁨'), @('spare_eq_thr', @{ 3 = 10; 4 = 10 }, '주의'), @('spare_eq_thr_100', @{ 3 = 100; 4 = 100 }, '좋음'),
        @('spare_thr_0', @{ 3 = 0; 4 = 0 }, '좋음'), @('spare_thr_over_100', @{ 4 = 101 }, '좋음'), @('pu_89', @{ 5 = 89 }, '좋음'), @('pu_90', @{ 5 = 90 }, '주의'),
        @('pu_100', @{ 5 = 100 }, '주의'), @('pu_255', @{ 5 = 255 }, '주의'), @('media_errors_5', @{ 160 = 5 }, '좋음'), @('hot_87C', @{ 1 = 0x68; 2 = 1 }, '좋음'))
    foreach ($c in $cases) { $st = (Get-NvmeInfo (New-NvDisk (New-NvHex $c[1]))).Status; Assert-Eq $st $c[2] "CrystalDiskInfo $($c[0])" }
    foreach ($vm in 'QEMU NVMe Ctrl', 'VMware Virtual NVMe Disk', 'Parallels NVMe') { Assert-Eq (Get-NvmeInfo (New-NvDisk (New-NvHex @{ 0 = 4 }) $vm)).Status '알 수 없음' "가상 디스크 $vm" }
    Assert-Eq (@((Get-NvmeInfo (New-NvDisk (New-NvHex @{ 0 = 4 }) 'QEMU NVMe Ctrl')).Bits) -join ',') '신뢰성 저하' '가상 디스크도 경고 비트는 보임'
    Assert-Eq (@((Get-NvmeInfo (New-NvDisk (New-NvHex @{ 0 = 0x0C }))).Bits) -join ',') '신뢰성 저하,읽기 전용 전환' 'cw_0C 이유 두 줄'
    $o = Get-NvmeInfo (New-NvDisk (New-NvHex @{ 0 = 0xC0 })); Assert ($o.Status -eq '나쁨' -and (@($o.Bits) -join ',') -eq '기타 경고 0xC0') "예약 비트: $(@($o.Bits) -join ',')"
    Assert-Eq (Get-NvmeInfo (New-NvDisk (New-NvHex @{ 5 = 255 }))).Life 0 '100 − 255 는 0 으로'
    $n = Get-NvmeInfo (New-NvDisk); Assert ($n.Life -eq 97 -and $n.WarnC -eq 84 -and $n.CritC -eq 85) "남은 수명·드라이브 온도 기준: $($n.Life) $($n.WarnC) $($n.CritC)"
    $n0 = Get-NvmeInfo (New-NvDisk $script:NvFx 'x' 0 0); Assert ($null -eq $n0.WarnC -and $null -eq $n0.CritC) '온도 기준 0 = 알려 주지 않음'
    Assert-Eq (Get-NvmeInfo ([ordered]@{ Name = 'x'; Bus = 'NVMe' })).Status '' '로그 없음'
    Assert-Eq (Get-NvmeInfo (New-NvDisk 'XYZ')).Status '' '깨진 로그'
}
It 'NVMe 건강 로그: 진단·종합 상태·보고서 (위험 경고·예비 공간·미디어 오류·온도 경고·고온 기록, Windows 마모 0 대신 로그 사용률, 드라이브 경고 온도, 못 읽은 이유, JSON 왕복, 영어)' {
    $ok = New-NvDisk; $d = New-Scenario @{ Disks = @($ok) }; $dx = Get-Diagnosis -Data $d
    Assert (-not @($dx.Findings | Where-Object { $_.Title -match 'NVMe' }).Count) "건강하면 NVMe 안내 없음: $(@($dx.Findings | ForEach-Object { $_.Title }) -join ' | ')"
    Assert ((Get-DiskStatus $ok) -eq '좋음' -and (Format-DiskSmartCell $ok) -eq '좋음 (수명 97%)') "종합·칸: $(Format-DiskSmartCell $ok)"
    Assert ((Get-DiskWear $ok) -eq 3 -and (Get-DiskTempC $ok) -eq 37 -and (Get-DiskTempLimit $ok) -eq 84 -and (Get-DiskPowerOnHours $ok) -eq 1500) 'Windows 값이 비거나 0 이면 로그 값 (마모 3·온도 37·경고 온도 84·사용 1500 시간)'
    $wt = New-NvDisk; $wt.TempC = 41; $wt.WearPct = 7; $wt.PowerOnHours = 99
    Assert ((Get-DiskWear $wt) -eq 3 -and (Get-DiskTempC $wt) -eq 41 -and (Get-DiskPowerOnHours $wt) -eq 99) '온도·사용 시간은 Windows 값 먼저, 마모는 로그 먼저'
    # 위험 경고 (신뢰성 저하) → 위험·디스크 1순위
    $rel = New-NvDisk (New-NvHex @{ 0 = 0x04 }); $dx1 = Get-Diagnosis -Data (New-Scenario @{ Disks = @($rel) })
    $b = @($dx1.Findings | Where-Object { $_.Title -match '위험 경고' })
    Assert ($b.Count -eq 1 -and $b[0].Level -eq 'bad' -and $b[0].Title -eq 'NVMe 가 스스로 위험 경고 (Samsung SSD 990 PRO 2TB): 신뢰성 저하' -and $b[0].Detail -match '예비 공간 100% · 교체 기준 10% · 수명 사용률 3%') "위험 경고: $($b.Title) / $($b.Detail)"
    Assert ((Top $dx1) -eq 'DISK' -and (Get-DiskStatus $rel) -eq '나쁨' -and (Format-DiskSmartCell $rel) -eq '나쁨 (신뢰성 저하)') "1순위·종합·칸: $(Format-DiskSmartCell $rel)"
    # 예비 공간 < 기준 (경고 비트 없이도) · 비트와 같이 와도 한 번만
    $sp = New-NvDisk (New-NvHex @{ 3 = 9; 4 = 10 }); $dx2 = Get-Diagnosis -Data (New-Scenario @{ Disks = @($sp) })
    Assert (@($dx2.Findings | Where-Object { $_.Title -eq 'NVMe 가 스스로 위험 경고 (Samsung SSD 990 PRO 2TB): 예비 공간 부족' }).Count -eq 1 -and (Format-DiskSmartCell $sp) -eq '나쁨 (예비 공간 9% · 교체 기준 10%)') "예비 공간 부족: $(Format-DiskSmartCell $sp)"
    $sp2 = New-NvDisk (New-NvHex @{ 0 = 1; 3 = 9; 4 = 10 }); Assert (@((Get-Diagnosis -Data (New-Scenario @{ Disks = @($sp2) })).Findings | Where-Object { $_.Title -match '위험 경고 \(.+\): 예비 공간 부족$' }).Count -eq 1) '비트와 같이 와도 한 번'
    # 예비 공간 = 기준 → 주의
    $eq = New-NvDisk (New-NvHex @{ 3 = 10; 4 = 10 }); $dx3 = Get-Diagnosis -Data (New-Scenario @{ Disks = @($eq) })
    $e = @($dx3.Findings | Where-Object { $_.Title -match '교체 기준에 닿음' })
    Assert ($e.Count -eq 1 -and $e[0].Level -eq 'warn' -and $e[0].Title -eq 'NVMe 예비 공간이 교체 기준에 닿음 (Samsung SSD 990 PRO 2TB): 10%' -and (Get-DiskStatus $eq) -eq '주의') "기준에 닿음: $($e.Title)"
    # 온도 경고 비트만 → 과열 안내 (교체 안내 아님), 칸은 CrystalDiskInfo 처럼 나쁨
    $hot = New-NvDisk (New-NvHex @{ 0 = 0x02 }); $dx4 = Get-Diagnosis -Data (New-Scenario @{ Disks = @($hot) })
    Assert (@($dx4.Findings | Where-Object { $_.Title -match '온도 경고 상태' -and $_.Level -eq 'warn' -and $_.Category -eq 'DISK' }).Count -eq 1 -and -not @($dx4.Findings | Where-Object { $_.Title -match '스스로 위험 경고' }).Count -and (Format-DiskSmartCell $hot) -eq '나쁨 (온도 이상)') '온도 경고 비트'
    Assert (-not @($dx4.Causes | Where-Object { $_.Key -eq 'DISK' }).Count) '온도 경고 비트만으로는 디스크 원인 점수 없음 (과열 점수만)'
    # 미디어 오류 → 주의 · 고온 기록 → 참고
    $me = New-NvDisk (New-NvHex @{ 160 = 3; 192 = 12; 196 = 2 }); $dx5 = Get-Diagnosis -Data (New-Scenario @{ Disks = @($me) })
    Assert (@($dx5.Findings | Where-Object { $_.Title -eq 'NVMe 미디어 오류 기록 (Samsung SSD 990 PRO 2TB): 3 회' -and $_.Level -eq 'warn' }).Count -eq 1) '미디어 오류'
    Assert (@($dx5.Findings | Where-Object { $_.Title -eq 'NVMe 고온 동작 기록 (Samsung SSD 990 PRO 2TB): 경고 온도 이상 12 분 · 위험 온도 이상 2 분' -and $_.Level -eq 'info' }).Count -eq 1) '고온 기록은 참고'
    Assert-Eq (Get-DiskStatus $me) '좋음' '미디어 오류는 CrystalDiskInfo 처럼 상태에 안 넣음'
    # 드라이브 경고 온도: 80°C 는 84°C 기준 아래 (예전 70°C 기준이면 경고), 86°C 는 경고 · 기준이 없거나 이상하면 70°C
    $t80 = New-NvDisk; $t80.TempC = 80; Assert (-not @((Get-Diagnosis -Data (New-Scenario @{ Disks = @($t80) })).Findings | Where-Object { $_.Title -match 'SSD 온도 높음' }).Count) '80°C < 84°C'
    $t86 = New-NvDisk; $t86.TempC = 86; Assert (@((Get-Diagnosis -Data (New-Scenario @{ Disks = @($t86) })).Findings | Where-Object { $_.Title -eq 'SSD 온도 높음 (86 °C)' }).Count -eq 1) '86°C ≥ 84°C'
    Assert-Eq (Get-DiskStatus $t86) '주의' '종합 주의'
    foreach ($k in 0, 300, 400) { $tx = New-NvDisk $script:NvFx 'x' $k; Assert-Eq (Get-DiskTempLimit $tx) 70 "경고 온도 $k K → 기본 70°C" }
    Assert-Eq (Get-DiskTempLimit ([ordered]@{ Name = 'x'; Media = 'HDD'; Bus = 'SATA' })) 55 '하드디스크 55°C'
    # 못 읽은 이유 · USB 제외 · 가상 디스크
    $e5 = New-NvDisk '' -Err 5; $e50 = New-NvDisk '' -Err 50
    Assert ((Format-DiskSmartCell $e5) -eq '알 수 없음 (관리자 권한 필요)' -and (Format-DiskSmartCell $e50) -eq '알 수 없음 (드라이버가 NVMe 건강 정보를 알려 주지 않음)' -and (Get-DiskStatus $e50) -eq '좋음' -and (Get-DiskWear $e50) -eq 0) '못 읽은 이유'
    $usb = New-NvDisk (New-NvHex @{ 0 = 4 }); $usb.Bus = 'USB'; Assert (-not @((Get-Diagnosis -Data (New-Scenario @{ Disks = @($usb) })).Findings | Where-Object { $_.Title -match 'NVMe' }).Count) 'USB 외장 NVMe 는 PC 원인 아님'
    $vm = New-NvDisk (New-NvHex @{ 0 = 4; 160 = 5 }) 'QEMU NVMe Ctrl'; Assert (-not @((Get-Diagnosis -Data (New-Scenario @{ Disks = @($vm) })).Findings | Where-Object { $_.Title -match 'NVMe' }).Count) '가상 디스크는 판정 안 함'
    $dxr = Get-Diagnosis -Data (RoundTrip (New-Scenario @{ Disks = @($rel) })); Assert-Eq @($dxr.Findings | Where-Object { $_.Title -match '스스로 위험 경고' }).Count 1 'JSON 왕복 (-FromJson)'
    # 보고서: SMART 칸·온도·마모·경고 온도·사용 시간, NVMe 건강 표, 부품 요약 누적 쓰기
    $html = New-HtmlReport -Data $d -Dx $dx
    Assert ($html -match '<th>SMART</th>' -and $html -match '좋음 \(수명 97%\)' -and $html -match 'NVMe 건강 정보: Samsung SSD 990 PRO 2TB — 좋음' -and $html -match '<td>쓴 양</td><td>18\.94 TB</td>' -and $html -match '<td>예비 공간 \(교체 기준\)</td><td>100% \(10%\)</td>' -and $html -match '<td>위험 경고</td><td>정상 \(0x00\)</td>' -and $html -match '84 &#176;C / 85 &#176;C') '보고서 NVMe 표'
    Assert ($html -match '<td>37 &#176;C</td>' -and $html -match '<td>3 %</td>' -and $html -match '<td>1500</td>') '디스크 표에 로그 온도·마모·사용 시간'
    $ps = @(Get-PartsSummary $d | Where-Object { $_[0] -eq '저장장치' })[0][1]
    Assert ($ps -match 'Samsung SSD 990 PRO 2TB 1863 GB \(SSD NVMe\) \[좋음\] · 누적 쓰기 18\.94 TB') "부품 요약: $ps"
    $h1 = New-HtmlReport -Data (New-Scenario @{ Disks = @($rel) }) -Dx $dx1; Assert ($h1 -match '<td>위험 경고</td><td>0x04 신뢰성 저하</td>' -and $h1 -match 'NVMe 건강 정보: Samsung SSD 990 PRO 2TB — 나쁨') '위험 경고 표'
    $h0d = New-Scenario @{}; $h0 = New-HtmlReport -Data $h0d -Dx (Get-Diagnosis -Data $h0d); Assert ($h0 -notmatch 'NVMe 건강 정보' -and $h0 -notmatch '<th>SMART</th>') '로그가 없으면 표·칸 없음'
    $old = $script:UiLang; $script:UiLang = 'en'
    try {
        foreach ($x in @($dx1, $dx2, $dx3, $dx4, $dx5)) { foreach ($fi in @($x.Findings | Where-Object { $_.Category -eq 'DISK' })) { $t = Tr "$($fi.Title) $($fi.Detail)"; Assert ($t -notmatch '[가-힣]') "영어: $t" } }
        foreach ($x in @($ok, $rel, $sp, $eq, $hot, $e5, $e50, (New-NvDisk (New-NvHex @{ 0 = 0xFF })))) { $t = Tr (Format-DiskSmartCell $x); Assert ($t -notmatch '[가-힣]') "영어 칸: $t" }
        Assert-Eq (Tr (Format-DiskSmartCell $ok)) 'Good (97% life left)' '영어 칸 형식'
        Assert-Eq (Tr "$($b[0].Title)") 'NVMe drive raised a critical warning (Samsung SSD 990 PRO 2TB): reliability degraded' '영어 위험 경고'
        Assert-Eq (Tr $ps) 'Samsung SSD 990 PRO 2TB 1863 GB (SSD NVMe) [Good] · 18.94 TB written' '영어 부품 요약'
        foreach ($rp in @(@($d, $dx), @((New-Scenario @{ Disks = @($rel) }), $dx1), @((New-Scenario @{ Disks = @($sp) }), $dx2), @((New-Scenario @{ Disks = @($eq) }), $dx3), @((New-Scenario @{ Disks = @($hot) }), $dx4), @((New-Scenario @{ Disks = @($me) }), $dx5), @((New-Scenario @{ Disks = @($e5, $e50) }), (Get-Diagnosis -Data (New-Scenario @{ Disks = @($e5, $e50) }))))) {
            $he = New-HtmlReport -Data $rp[0] -Dx $rp[1]; $ko = @([regex]::Matches($he, '[^<>"]{0,15}[가-힣]+[^<>"]{0,15}') | ForEach-Object { $_.Value }); Assert-Eq $ko.Count 0 "영어 보고서: $($ko -join ' | ')"
            $se = Tr (Get-SummaryText $rp[0] $rp[1]); Assert ($se -notmatch '[가-힣]') "영어 요약: $se"
        }
        $he = New-HtmlReport -Data (New-Scenario @{ Disks = @((New-NvDisk (New-NvHex @{ 0 = 0xFF }))) }) -Dx (Get-Diagnosis -Data (New-Scenario @{ Disks = @((New-NvDisk (New-NvHex @{ 0 = 0xFF }))) }))
        Assert ($he -match 'NVMe health information: Samsung SSD 990 PRO 2TB — Bad' -and $he -match 'Data written' -and $he -match 'other warning 0xC0' -and $he -notmatch '[가-힣]') '영어 NVMe 표 (모든 경고 비트)'
    } finally { $script:UiLang = $old }
}
It 'NVMe 건강 로그: 지난 검사 대비 미디어 오류·고온 시간 증가 (이력에 해시·개수만, 기준값 붙이기, 증가는 위험·고온 증가는 경고, JSON 왕복, 영어)' {
    $nd = New-NvDisk (New-NvHex @{ 160 = 3; 192 = 12 }); $d = New-Scenario @{ Disks = @($nd) }
    $rows = @(Get-DiskHistoryRows $d)
    Assert ($rows.Count -eq 1 -and $rows[0].K -eq 'n1' -and $rows[0].ME -eq 3 -and $rows[0].WT -eq 12 -and $rows[0].CT -eq 0 -and $null -eq $rows[0].R05) "이력 행: $($rows | ConvertTo-Json -Compress)"
    Assert (-not (($rows | ConvertTo-Json -Compress) -match 'Samsung|Log|0036')) '이력에는 해시·개수만'
    Assert (-not @(Get-DiskHistoryRows (New-Scenario @{ Disks = @((New-NvDisk '' -Err 5)) })).Count) '로그를 못 읽었으면 행 없음'
    $h = @([pscustomobject]@{ Created = (T 10); Computer = 'A'; Disks = @([pscustomobject]@{ K = 'n1'; ME = 1; WT = 2; CT = 0 }) })
    Add-DiskBaseline $d $h
    $pv = $d.Disks[0].SmartPrev; Assert ($pv.ME -eq 1 -and $pv.WT -eq 2 -and $pv.CT -eq 0 -and $pv.T -eq (T 10)) "기준값: $($pv | ConvertTo-Json -Compress)"
    $ni = Get-NvmeInfo $d.Disks[0]; Assert ($ni.MeGrew -eq 2 -and $ni.WtGrew -eq 10 -and $ni.CtGrew -eq 0 -and $ni.PrevT -eq (T 10)) "증가: $($ni.MeGrew) $($ni.WtGrew) $($ni.CtGrew)"
    $dx = Get-Diagnosis -Data $d
    $g = @($dx.Findings | Where-Object { $_.Title -match '미디어 오류가 늘어나는 중' })
    $pt = ((T 10) -replace 'T', ' ').Substring(0, 16)
    Assert ($g.Count -eq 1 -and $g[0].Level -eq 'bad' -and $g[0].Detail -eq "지난 검사 ($pt) 뒤 늘어남: 미디어 오류 [1->3]. SSD 가 계속 나빠지고 있습니다 — 바로 백업하고 교체하세요.") "증가 = 위험: $($g.Title) / $($g.Detail)"
    Assert (-not @($dx.Findings | Where-Object { $_.Title -match '미디어 오류 기록' }).Count) '증가 안내가 있으면 기록 안내는 합침'
    $w = @($dx.Findings | Where-Object { $_.Title -match '지난 검사 뒤 고온' })
    Assert ($w.Count -eq 1 -and $w[0].Level -eq 'warn' -and $w[0].Title -eq 'NVMe 가 지난 검사 뒤 고온으로 동작함 (Samsung SSD 990 PRO 2TB): 경고 온도 이상 10 분 · 위험 온도 이상 0 분' -and -not @($dx.Findings | Where-Object { $_.Title -match '고온 동작 기록' }).Count) "고온 증가: $($w.Title)"
    Assert-Eq (Top $dx) 'DISK' '디스크 1순위'
    $dxr = Get-Diagnosis -Data (RoundTrip $d); Assert-Eq @($dxr.Findings | Where-Object { $_.Title -match '미디어 오류가 늘어나는 중' }).Count 1 'JSON 왕복'
    # 지난 기록에 NVMe 값이 없으면(SATA 값만·첫 검사) 증가 판단 안 함 · 줄어든 값은 무시
    $d2 = New-Scenario @{ Disks = @((New-NvDisk (New-NvHex @{ 160 = 3 }))) }; Add-DiskBaseline $d2 @([pscustomobject]@{ Created = (T 3); Disks = @([pscustomobject]@{ K = 'n1'; R05 = 0 }) })
    $n2 = Get-NvmeInfo $d2.Disks[0]; Assert ($n2.MeGrew -eq 0 -and $n2.WtGrew -eq 0) 'NVMe 값 없는 기록'
    $d3 = New-Scenario @{ Disks = @((New-NvDisk (New-NvHex @{ 160 = 3 }))) }; Add-DiskBaseline $d3 @([pscustomobject]@{ Created = (T 3); Disks = @([pscustomobject]@{ K = 'n1'; ME = 9; WT = 50; CT = 1 }) })
    $n3 = Get-NvmeInfo $d3.Disks[0]; Assert ($n3.MeGrew -eq 0 -and $n3.WtGrew -eq 0 -and $n3.CtGrew -eq 0) '줄어든 값 (디스크 교체·초기화)'
    $old = $script:UiLang; $script:UiLang = 'en'
    try {
        Assert-Eq (Tr "$($g[0].Title) $($g[0].Detail)") "NVMe media errors are increasing (Samsung SSD 990 PRO 2TB) Increased since the last scan ($pt): media errors [1->3]. The SSD keeps getting worse — back up now and replace it." '영어 증가 안내'
        Assert-Eq (Tr $w[0].Title) 'NVMe ran hot since the last scan (Samsung SSD 990 PRO 2TB): 10 min above warning · 0 min above critical temperature' '영어 고온 증가'
        $he = New-HtmlReport -Data $d -Dx $dx; $ko = @([regex]::Matches($he, '[^<>"]{0,15}[가-힣]+[^<>"]{0,15}') | ForEach-Object { $_.Value }); Assert-Eq $ko.Count 0 "영어 보고서: $($ko -join ' | ')"
    } finally { $script:UiLang = $old }
}
It 'NVMe 건강 로그 (리뷰 반영): 한 드라이브의 열은 과열 점수에 한 번만, Windows 실패 예측과 위험 경고는 한 번만·SMART 칸은 로그 판정, 못 읽은 이유를 드라이버 탓으로 단정하지 않음, 디스크 표 온도·경고 온도, 미디어 오류 증가도 새 문제 (영어)' {
    # 온도 경고 비트 + 지금 78°C (드라이브 경고 온도 75°C) + 고온 시간 증가 → 과열 점수는 'SSD 고온' 한 번 (6), 벌점 있는 고온 안내도 하나
    $hk = { param($n, $k) $x = New-NvDisk (New-NvHex @{ 0 = 0x02; 1 = 0x5F; 2 = 0x01; 192 = 30 }) $n 348; $x.SmartKey = $k; $x.SmartPrev = [ordered]@{ T = (T 3); ME = 0; WT = 12; CT = 0 }; $x }
    $h1 = & $hk 'Samsung SSD 990 PRO 2TB' 'n1'
    Assert ((Get-DiskTempC $h1) -eq 78 -and (Get-DiskTempLimit $h1) -eq 75 -and (Get-NvmeInfo $h1).WtGrew -eq 18 -and @((Get-NvmeInfo $h1).Bits) -contains '온도 이상') '시험 자료: 78°C · 경고 75°C · 고온 18분 증가 · 온도 경고 비트'
    $dx = Get-Diagnosis -Data (New-Scenario @{ Disks = @($h1) })
    $th = @($dx.Findings | Where-Object { $_.Title -match '온도|고온' })
    Assert (@($th | Where-Object { $_.Penalty -gt 0 }).Count -eq 1 -and @($th | Where-Object { $_.Title -eq 'SSD 온도 높음 (78 °C)' -and $_.Penalty -eq 3 }).Count -eq 1) "벌점 있는 고온 안내는 하나: $(@($th | ForEach-Object { "$($_.Title)=$($_.Penalty)" }) -join ' | ')"
    Assert (-not @($th | Where-Object { $_.Title -match 'NVMe 온도 경고 상태' }).Count) '온도 경고 비트는 지금 고온 안내에 합침'
    Assert (@($th | Where-Object { $_.Title -match '지난 검사 뒤 고온' -and $_.Level -eq 'info' -and $_.Penalty -eq 0 }).Count -eq 1) '고온 시간 증가는 참고로 남김'
    $h2 = & $hk 'WD_BLACK SN850X 1TB' 'n2'; $h2.DeviceId = '1'
    $d2 = New-Scenario @{ Disks = @($h1, $h2) }; $dx2 = Get-Diagnosis -Data $d2
    $c = @($dx2.Causes | Where-Object { $_.Key -eq 'THERMAL' })
    Assert ($c.Count -eq 1 -and $c[0].Score -eq 12 -and (@($c[0].Reasons) -join ';') -match 'SSD 고온' -and (@($c[0].Reasons) -join ';') -notmatch 'NVMe') "뜨거운 드라이브 둘 = 6 + 6: $($c.Score) / $(@($c.Reasons) -join ';')"
    # 리뷰 사례: 블루스크린 없이 꺼진 기록 1건 + 뜨거운 NVMe 하나 → 전원이 1순위 그대로 (열을 세 번 세면 과열이 1순위로 뒤집혔음)
    $ds = New-Scenario @{ Disks = @((& $hk 'Samsung SSD 990 PRO 2TB' 'n1')); Shutdowns = @([ordered]@{ T = (T 2); Code = ''; PowerButton = $false }) }
    Assert-Eq (Top (Get-Diagnosis -Data $ds)) 'PSU' '한 드라이브의 열이 여러 번 세여 원인 순위를 뒤집지 않음'
    # 지금 온도가 기준 아래면 온도 경고 비트가 과열 점수 (드라이브 둘 = 12, 원인 목록에 나옴) · 고온 시간 증가도 마찬가지
    $b1 = New-NvDisk (New-NvHex @{ 0 = 0x02 }); $b2 = New-NvDisk (New-NvHex @{ 0 = 0x02 }) 'WD_BLACK SN850X 1TB'; $b2.SmartKey = 'n2'; $b2.DeviceId = '1'
    $dxb = Get-Diagnosis -Data (New-Scenario @{ Disks = @($b1, $b2) }); $cb = @($dxb.Causes | Where-Object { $_.Key -eq 'THERMAL' })
    Assert ($cb.Count -eq 1 -and $cb[0].Score -eq 12 -and (@($cb[0].Reasons) -join ';') -match 'NVMe 온도 경고' -and -not @($dxb.Causes | Where-Object { $_.Key -eq 'DISK' }).Count) "온도 경고 비트 = 과열 6 (디스크 원인 아님): $(@($cb.Reasons) -join ';')"
    $g1 = New-NvDisk (New-NvHex @{ 192 = 30 }); $g1.SmartPrev = [ordered]@{ T = (T 3); ME = 0; WT = 12; CT = 0 }
    $g2 = New-NvDisk (New-NvHex @{ 192 = 30 }) 'WD_BLACK SN850X 1TB'; $g2.SmartKey = 'n2'; $g2.DeviceId = '1'; $g2.SmartPrev = [ordered]@{ T = (T 3); ME = 0; WT = 12; CT = 0 }
    $cg = @((Get-Diagnosis -Data (New-Scenario @{ Disks = @($g1, $g2) })).Causes | Where-Object { $_.Key -eq 'THERMAL' })
    Assert ($cg.Count -eq 1 -and $cg[0].Score -eq 12 -and (@($cg[0].Reasons) -join ';') -match 'NVMe 고온 동작') "고온 시간 증가 = 과열 6: $(@($cg.Reasons) -join ';')"
    # NVMe 위험 경고 + Windows 실패 예측(같은 경고에서 옴) → 위험 안내 하나, 디스크 점수 50, SMART 칸은 로그의 이유 (관리자가 아니어도)
    $pr = New-NvDisk (New-NvHex @{ 0 = 0x04 }); $pr.Smart = [ordered]@{ Data = ''; Thr = ''; Predict = $true }
    $dp = New-Scenario @{ Disks = @($pr) }; $dxp = Get-Diagnosis -Data $dp
    $bd = @($dxp.Findings | Where-Object { $_.Level -eq 'bad' -and $_.Category -eq 'DISK' })
    Assert ($bd.Count -eq 1 -and $bd[0].Title -eq 'NVMe 가 스스로 위험 경고 (Samsung SSD 990 PRO 2TB): 신뢰성 저하') "위험 경고와 실패 예측은 한 번: $(@($bd | ForEach-Object { $_.Title }) -join ' | ')"
    Assert-Eq (@($dxp.Causes | Where-Object { $_.Key -eq 'DISK' })[0].Score) 50 '디스크 점수도 한 번'
    Assert ((Format-DiskSmartCell $pr) -eq '나쁨 (신뢰성 저하)' -and (Format-DiskSmartCell $pr $false) -eq '나쁨 (신뢰성 저하)') "SMART 칸: $(Format-DiskSmartCell $pr)"
    $ps = New-NvDisk (New-NvHex @{ 3 = 9; 4 = 10 }); $ps.Smart = [ordered]@{ Data = ''; Thr = ''; Predict = $true }; Assert-Eq (Format-DiskSmartCell $ps) '나쁨 (예비 공간 9% · 교체 기준 10%)' '예비 공간 이유도 보임'
    # 온도 경고 비트만 + 실패 예측 → '즉시 백업' 안내 없이 과열 안내만 · 로그에 경고가 없는데 Windows 가 예측하면 그 안내는 남김 · 로그를 못 읽었으면 예측 안내 그대로
    $pt = New-NvDisk (New-NvHex @{ 0 = 0x02 }); $pt.Smart = [ordered]@{ Data = ''; Thr = ''; Predict = $true }; $fx = @((Get-Diagnosis -Data (New-Scenario @{ Disks = @($pt) })).Findings)
    Assert (-not @($fx | Where-Object { $_.Title -match '스스로 고장을 예측함' }).Count -and @($fx | Where-Object { $_.Title -match 'NVMe 온도 경고 상태' }).Count -eq 1) '온도 경고만이면 과열 안내만'
    $p0 = New-NvDisk; $p0.Smart = [ordered]@{ Data = ''; Thr = ''; Predict = $true }
    Assert (@((Get-Diagnosis -Data (New-Scenario @{ Disks = @($p0) })).Findings | Where-Object { $_.Title -match '스스로 고장을 예측함' }).Count -eq 1) '로그 경고 없음 + 예측 = 예측 안내'
    $pn = New-NvDisk '' -Err 5; $pn.Smart = [ordered]@{ Data = ''; Thr = ''; Predict = $true }
    Assert (@((Get-Diagnosis -Data (New-Scenario @{ Disks = @($pn) })).Findings | Where-Object { $_.Title -match '스스로 고장을 예측함' }).Count -eq 1) '로그 못 읽음 + 예측 = 예측 안내'
    # 못 읽은 이유: 권한(5) · 드라이버가 지원 안 함(1·50·87·빈 응답 -1·형식 다름 -2) · 그 밖(장치 없음 2·질의를 실행하지 못함 -3)은 드라이버 탓으로 단정하지 않음
    foreach ($e in -3, 2, 1117) { Assert-Eq (Format-DiskSmartCell (New-NvDisk '' -Err $e)) '알 수 없음 (NVMe 건강 정보를 읽지 못함)' "오류 $e" }
    foreach ($e in 1, 50, 87, -1, -2) { Assert-Eq (Format-DiskSmartCell (New-NvDisk '' -Err $e)) '알 수 없음 (드라이버가 NVMe 건강 정보를 알려 주지 않음)' "오류 $e" }
    $rr = Get-NvmeHealthRaw 999
    Assert-Eq (Format-NvmeCell ([ordered]@{ Name = 'x'; Bus = 'NVMe'; Nvme = $rr })) '알 수 없음 (NVMe 건강 정보를 읽지 못함)' "없는 디스크·질의 실패 ($($rr.Err))"
    if (-not $script:IsWin) { Assert-Eq $rr.Err -3 '질의를 실행하지 못하면 -3 (빈 응답 -1 과 구분)' }
    # 디스크 표 (NVMe 건강 표가 아니라): 로그 온도 37°C · 드라이브 경고 온도 84°C
    $dt = New-Scenario @{ Disks = @((New-NvDisk)) }; $ht = New-HtmlReport -Data $dt -Dx (Get-Diagnosis -Data $dt)
    $ix = $ht.IndexOf('NVMe 건강 정보'); Assert ($ix -gt 0) 'NVMe 건강 표 있음'
    $row = @([regex]::Matches($ht.Substring(0, $ix), '<tr><td>Samsung SSD 990 PRO 2TB</td>(?:(?!</tr>).)*</tr>') | ForEach-Object { $_.Value })
    Assert ($row.Count -eq 1 -and $row[0] -match '<td>37 &#176;C</td>' -and $row[0] -match '<td>84 &#176;C</td>' -and $row[0] -match '<td>좋음 \(수명 97%\)</td>') "디스크 표 행: $row"
    # 종합 상태도 드라이브 경고 온도 기준 (80°C < 84°C = 좋음 · 경고 온도를 모르면 70°C 기준이라 75°C 는 주의) · 최고 허용 칸은 경고 온도, 모르면 Windows 값
    $s80 = New-NvDisk; $s80.TempC = 80; Assert-Eq (Get-DiskStatus $s80) '좋음' '80°C < 84°C 종합'
    $s75 = New-NvDisk $script:NvFx 'Samsung SSD 990 PRO 2TB' 0; $s75.TempC = 75; $s75.TempMaxC = 70; Assert-Eq (Get-DiskStatus $s75) '주의' '경고 온도를 모르면 70°C 기준'
    $d75 = New-Scenario @{ Disks = @($s75) }; $h75 = New-HtmlReport -Data $d75 -Dx (Get-Diagnosis -Data $d75)
    Assert ($h75 -match '<tr><td>Samsung SSD 990 PRO 2TB</td>(?:(?!</tr>).)*<td>75 &#176;C</td><td>70 &#176;C</td>') '경고 온도를 모르면 최고 허용 칸은 Windows 값'
    # 위험 온도 이상 시간만 늘어도 고온 경고·과열 점수 (드라이브 둘 = 12)
    $ct1 = New-NvDisk (New-NvHex @{ 192 = 0; 196 = 5 }); $ct1.SmartPrev = [ordered]@{ T = (T 3); ME = 0; WT = 0; CT = 0 }
    $ct2 = New-NvDisk (New-NvHex @{ 192 = 0; 196 = 5 }) 'WD_BLACK SN850X 1TB'; $ct2.SmartKey = 'n2'; $ct2.DeviceId = '1'; $ct2.SmartPrev = [ordered]@{ T = (T 3); ME = 0; WT = 0; CT = 0 }
    $dct = Get-Diagnosis -Data (New-Scenario @{ Disks = @($ct1, $ct2) })
    Assert ((Get-NvmeInfo $ct1).CtGrew -eq 5 -and (Get-NvmeInfo $ct1).WtGrew -eq 0) '위험 온도 시간 5분 증가'
    Assert (@($dct.Findings | Where-Object { $_.Level -eq 'warn' -and $_.Title -eq 'NVMe 가 지난 검사 뒤 고온으로 동작함 (Samsung SSD 990 PRO 2TB): 경고 온도 이상 0 분 · 위험 온도 이상 5 분' }).Count -eq 1 -and -not @($dct.Findings | Where-Object { $_.Title -match '고온 동작 기록' }).Count) "위험 온도 시간 증가 = 경고: $(@($dct.Findings | ForEach-Object { $_.Title }) -join ' | ')"
    Assert (@($dct.Causes | Where-Object { $_.Key -eq 'THERMAL' -and $_.Score -eq 12 }).Count -eq 1) '위험 온도 시간 증가 = 과열 점수'
    # 지난 검사 뒤 NVMe 미디어 오류가 늘면 비교 상자도 새 문제 · 고온 시간만 늘면 SMART 오류로 세지 않음
    $mk = { param($disks) $x = New-Scenario @{ Disks = @($disks) }; $x.Meta.Computer = 'SHOP-PC1'; $x }
    $dm = & $mk (New-NvDisk (New-NvHex @{ 160 = 3 })); $hm = @([pscustomobject]@{ Created = (T 3); Computer = 'SHOP-PC1'; Health = 95; Disks = @([pscustomobject]@{ K = 'n1'; ME = 1; WT = 0; CT = 0 }) })
    Add-DiskBaseline $dm $hm; $dxm = Get-Diagnosis -Data $dm; Add-Comparison $dm $dxm $hm
    Assert ($dxm.Previous.NewTotal -eq 1 -and $dxm.Previous.New.Smart -eq 1 -and (New-HtmlReport -Data $dm -Dx $dxm) -match '디스크 SMART 오류 증가 1') "미디어 오류 증가 = 새 문제: $($dxm.Previous.New | ConvertTo-Json -Compress)"
    $dw = & $mk (New-NvDisk (New-NvHex @{ 192 = 30 })); $hw = @([pscustomobject]@{ Created = (T 3); Computer = 'SHOP-PC1'; Health = 95; Disks = @([pscustomobject]@{ K = 'n1'; ME = 0; WT = 12; CT = 0 }) })
    Add-DiskBaseline $dw $hw; Assert ((Get-NvmeInfo $dw.Disks[0]).WtGrew -eq 18 -and (Get-NewSince $dw (ConvertTo-Date (T 3))).Smart -eq 0) '고온 시간 증가는 SMART 오류 아님'
    $old = $script:UiLang; $script:UiLang = 'en'
    try {
        Assert-Eq (Tr (Format-DiskSmartCell (New-NvDisk '' -Err -3))) 'Unknown (could not read the NVMe health data)' '영어 못 읽음'
        $de = New-Scenario @{ Disks = @((New-NvDisk '' -Err -3), (New-NvDisk '' -Err 2)) }
        foreach ($rp in @(@($d2, $dx2), @($dp, $dxp), @($dm, $dxm), @($de, (Get-Diagnosis -Data $de)))) {
            $he = New-HtmlReport -Data $rp[0] -Dx $rp[1]; $ko = @([regex]::Matches($he, '[^<>"]{0,15}[가-힣]+[^<>"]{0,15}') | ForEach-Object { $_.Value }); Assert-Eq $ko.Count 0 "영어 보고서: $($ko -join ' | ')"
            $se = Tr (Get-SummaryText $rp[0] $rp[1]); Assert ($se -notmatch '[가-힣]') "영어 요약: $se"
        }
    } finally { $script:UiLang = $old }
}
It '블랙박스 실시간 오류: 기록용 USB 자체의 디스크·Ntfs 오류는 빼고, 내부 디스크·번호 모르는 오류는 그대로 셈' {
    function Get-WinEvent { param($FilterHashtable, $MaxEvents, $ErrorAction)
        $pv = { param($v) [pscustomobject]@{ Value = $v } }
        @([pscustomobject]@{ ProviderName = 'disk'; Id = 153; Level = 3; Properties = @((& $pv '\Device\Harddisk1\DR1'), (& $pv '0x10'), (& $pv 1)); Message = 'The IO operation at logical block address 0x10 for Disk 1 (PDO name: \Device\00000034) was retried.' },
          [pscustomobject]@{ ProviderName = 'disk'; Id = 153; Level = 3; Properties = @((& $pv '\Device\Harddisk0\DR0')); Message = 'for Disk 0 was retried.' },
          [pscustomobject]@{ ProviderName = 'Ntfs'; Id = 55; Level = 2; Properties = @((& $pv 'E:'), (& $pv '\Device\HarddiskVolume9')); Message = 'A corruption was discovered in the file system structure on volume E:.' },
          [pscustomobject]@{ ProviderName = 'disk'; Id = 7; Level = 2; Properties = @(); Message = 'bad block' },
          [pscustomobject]@{ ProviderName = 'Microsoft-Windows-WHEA-Logger'; Id = 19; Level = 3; Properties = @(); Message = 'corrected' })
    }
    $all = @(Get-RecentHwEvents (Get-Date).AddMinutes(-1))
    Assert-Eq ($all -join ',') 'DISK 153,DISK 153,DISK 55,DISK 7,WHEA 19' '목록이 없으면 지금처럼 모두'
    $sk = @(Get-RecentHwEvents (Get-Date).AddMinutes(-1) @(1) @{ 'E:' = 1; 'C:' = 0 })
    Assert-Eq ($sk -join ',') 'DISK 153,DISK 7,WHEA 19' "USB(디스크 1)의 153·Ntfs 55 만 빠짐: $($sk -join ',')"
}
It '블루스크린 0x7A·0x77: 입출력 상태로 불량 섹터·케이블·연결 끊김 구분 (부호 확장 포함, 힌트만)' {
    Assert ((Get-InpageStatus '0x7a' @('0x2', '0xffffffffc000009c', '0x0', '0x0')) -match '불량 섹터') '부호 확장 0xC000009C'
    Assert ((Get-InpageStatus '0x7a' @('0x2', '0xc000016a')) -match '불량 섹터') '0xC000016A'
    Assert ((Get-InpageStatus '0x7a' @('0x4', '0xc0000185')) -match 'SATA 케이블') '0xC0000185'
    Assert ((Get-InpageStatus '0x77' @('0xc000009d', '0x0')) -match '연결 끊김') '0x77 의 첫 매개변수'
    Assert ((Get-InpageStatus '0x7a' @('0x1', '0xc000000e')) -match '장치 없음') '0xC000000E'
    Assert ((Get-InpageStatus '0x7a' @('0x1', '0xc000009a')) -match '디스크 고장 아님') '0xC000009A'
    Assert-Eq (Get-InpageStatus '0x50' @('0xc000009c')) '' '다른 코드는 빈 값'; Assert-Eq (Get-InpageStatus '0x7a' @('0x1', '0x0')) '' '모르는 상태는 빈 값'
    Assert ((Get-BugParamHint '0x7a' @('0x0000000000000002', '0xffffffffc000009c', '0x0', '0x0')) -match '불량 섹터') '블루스크린 표의 해석으로 표시'
    $d = New-Scenario @{ BugChecks = @([ordered]@{ T = (T 1); Code = '0x7a'; Params = @('0x2', '0xffffffffc0000185', '0x0', '0x0') }) }
    Assert ((New-HtmlReport -Data $d -Dx (Get-Diagnosis -Data $d)) -match '입출력 장치 오류 — SATA 케이블&#183;포트') '보고서 블루스크린 표의 해석 칸'
    $old = $script:UiLang; $script:UiLang = 'en'
    try { foreach ($s in '0xc000009c', '0xc0000185', '0xc000009d', '0xc000000e', '0xc000009a') { $e = Tr (Get-InpageStatus '0x7a' @('0x1', $s)); Assert ($e -and $e -notmatch '[가-힣]') "영어: $e" } } finally { $script:UiLang = $old }
}
It '장치 관리자 문제 장치 기록: 장치 경로의 일련번호·블루투스 기기 이름은 저장하지 않고 버스·제조사/제품 번호만, 종류는 ClassGuid 로도, 코드 뜻' {
    $r = ConvertTo-DeviceRecord 'NVIDIA GeForce RTX 3080' 'Display' '{4d36e968-e325-11ce-bfc1-08002be10318}' ([uint32]43) $true 'nvlddmkm' 'PCI\VEN_10DE&DEV_2206&SUBSYS_38971462&REV_A1\4&2D78AB8F&0&0008'
    Assert ($r.Bus -eq 'PCI' -and $r.Ids -eq 'VEN_10DE&DEV_2206' -and $r.Code -eq 43 -and $r.Present -eq $true -and $r.Class -eq 'Display' -and $r.Service -eq 'nvlddmkm') "기록: $($r | ConvertTo-Json -Compress)"
    Assert (($r | ConvertTo-Json -Compress) -notmatch 'SUBSYS|2D78AB8F') '인스턴스 경로(일련번호가 들어갈 수 있음)는 저장 안 함'
    $u = ConvertTo-DeviceRecord 'USB Mass Storage Device' $null '{36FC9E60-C465-11CF-8056-444553540000}' 10 $null 'USBSTOR' 'USB\VID_0781&PID_5581\4C530001230920113091'
    Assert ($u.Class -eq 'USB' -and $u.Ids -eq 'VID_0781&PID_5581' -and $null -eq $u.Present -and (($u | ConvertTo-Json -Compress) -notmatch '4C530001')) "USB: ClassGuid(대문자)로 종류, 일련번호 제외: $($u | ConvertTo-Json -Compress)"
    $b = ConvertTo-DeviceRecord '홍길동의 AirPods' 'Bluetooth' '' 10 $true 'BthA2dp' 'BTHENUM\{0000110b-0000-1000-8000-00805f9b34fb}_VID&0001004c_PID&200e\7&1234&0&A1B2C3D4E5F6_C00000000'
    Assert ($b.Name -eq '블루투스 연결 장치' -and $b.Bus -eq 'BTHENUM' -and (($b | ConvertTo-Json -Compress) -notmatch '홍길동|A1B2C3D4E5F6')) '블루투스 기기 이름·주소는 저장 안 함'
    $e = ConvertTo-DeviceRecord $null '' '' 'abc' 'x' '' 'PCI\VEN_8086&DEV_A0E8\3&1'
    Assert ($e.Name -eq 'PCI VEN_8086&DEV_A0E8' -and $e.Code -eq 0 -and $null -eq $e.Present -and $e.Class -eq '') "이름 없음: $($e | ConvertTo-Json -Compress)"
    Assert-Eq (ConvertTo-DeviceRecord '' '' '' 5 $true '' '').Name '(이름 없음)' '경로도 이름도 없음'
    Assert-Eq (ConvertTo-DeviceRecord 'x' '' '' 99999999999 $true '' '').Code 0 '범위를 벗어난 코드'
    Assert-Eq (ConvertTo-DeviceRecord ('가' * 300) '' '' 1 $true '' '').Name.Length 120 '긴 이름은 120자'
    Assert-Eq (Get-PnpIdInfo 'HDAUDIO\FUNC_01&VEN_10EC&DEV_0897&SUBSYS_10438882&REV_1003\4&1').Ids 'VEN_10EC&DEV_0897' 'HD 오디오'
    Assert-Eq (Get-PnpIdInfo 'hid\vid_046d&pid_c52b&mi_00\7&1').Ids 'VID_046D&PID_C52B' '소문자 경로'
    Assert ((Get-PnpIdInfo '').Bus -eq '' -and (Get-PnpIdInfo 'ROOT\BasicDisplay\0000').Bus -eq 'ROOT') '빈 경로·ROOT'
    Assert-Eq (Get-CmProblemText 43) '장치가 문제를 보고해 Windows 가 중지함' '코드 43 뜻'
    Assert-Eq (Get-CmProblemText 77) '오류 코드 77' '모르는 코드'
    Assert ((Get-CmProblemText 'abc') -eq '' -and (Get-CmProblemText 99999999999) -eq '') '숫자 아님·범위 밖'
    # 그래픽카드 목록: 기본 디스플레이 드라이버로 동작하는 PCI NVIDIA·AMD·Intel 은 'basic', 디스플레이 장치 없음(ROOT)·가상·원격 화면은 제외 (한국어 이름·display.inf 로도)
    Assert-Eq (Get-VideoControllerKind 'NVIDIA GeForce RTX 4070' 'oem12.inf' 'PCI\VEN_10DE&DEV_2786\4&1') 'normal' '정상 그래픽카드'
    Assert-Eq (Get-VideoControllerKind 'Microsoft Basic Display Adapter' 'display.inf' 'PCI\VEN_10DE&DEV_2786\4&1') 'basic' '기본 드라이버 NVIDIA'
    Assert-Eq (Get-VideoControllerKind 'Microsoft 기본 디스플레이 어댑터' '' 'PCI\VEN_1002&DEV_744C\4&1') 'basic' '한국어 이름 AMD'
    Assert-Eq (Get-VideoControllerKind '어떤 이름' 'display.inf' 'PCI\VEN_8086&DEV_A780\3&1') 'basic' 'display.inf 로 확인 (Intel)'
    Assert-Eq (Get-VideoControllerKind 'Microsoft 기본 디스플레이 어댑터' 'display.inf' 'ROOT\BasicDisplay\0000') 'skip' '디스플레이 장치 없음(ROOT)'
    Assert-Eq (Get-VideoControllerKind 'Microsoft Basic Display Adapter' 'display.inf' 'PCI\VEN_1234&DEV_1111\3&1') 'skip' '가상 머신 화면(QEMU)'
    Assert-Eq (Get-VideoControllerKind 'Microsoft 원격 디스플레이 어댑터' 'rdpidd.inf' 'SWD\REMOTEDISPLAYENUM\1') 'skip' '한국어 원격 디스플레이'
    Assert-Eq (Get-VideoControllerKind 'Parsec Virtual Display Adapter' 'oem3.inf' 'ROOT\DISPLAY\0000') 'skip' '가상 화면'
}
It '장치 관리자 문제 장치 판정: 그래픽카드 코드 43(그래픽 오류 기록이 있으면 위험)·기본 디스플레이 드라이버·저장장치·주변 장치, ROOT·가상·연결 안 된 장치 제외, 가상 머신은 참고만' {
    $dv = { param($n, $cls, $code, $bus, $ids, $svc, $pr = $true) [ordered]@{ Name = $n; Class = $cls; Code = $code; Present = $pr; Service = $svc; Bus = $bus; Ids = $ids } }
    $g43 = & $dv 'NVIDIA GeForce RTX 3080' 'Display' 43 'PCI' 'VEN_10DE&DEV_2206' 'nvlddmkm'
    $r = Get-DeviceProblemFindings @($g43) $false $false $false
    Assert (@($r.Findings).Count -eq 1 -and @($r.Findings)[0].Level -eq 'warn' -and @($r.Findings)[0].Penalty -eq 15 -and @($r.Findings)[0].Category -eq 'GPU_HW') "코드 43 주의 15: $(@($r.Findings) | ConvertTo-Json -Compress)"
    Assert (@($r.Findings)[0].Detail -match '\(장치: NVIDIA GeForce RTX 3080\)$') '장치 이름'
    Assert (@($r.Points | Where-Object { $_.Cause -eq 'GPU_HW' -and $_.Pts -eq 15 }).Count -eq 1 -and @($r.Points | Where-Object { $_.Cause -eq 'GPU_DRIVER' -and $_.Pts -eq 15 }).Count -eq 1) 'GPU_HW·GPU_DRIVER +15'
    $rb = Get-DeviceProblemFindings @($g43) $false $true $false
    Assert (@($rb.Findings)[0].Level -eq 'bad' -and @($rb.Findings)[0].Penalty -eq 25) '그래픽 오류 기록이 있으면 위험 25'
    # 그래픽 드라이버 코드(31·52 등)·USB 연결 그래픽(코드 43, PCI 아님) → 드라이버 문제, 사용 안 함(22)·자원 부족(12)
    $r = Get-DeviceProblemFindings @((& $dv 'AMD Radeon RX 7800 XT' 'Display' 52 'PCI' 'VEN_1002&DEV_747E' 'amdkmdag'), (& $dv 'USB Display' 'Display' 43 'USB' 'VID_17E9&PID_6000' 'dlidusb')) $false $false $false
    Assert ((@($r.Findings | ForEach-Object { $_.Title }) -join '/') -eq '그래픽 드라이버 문제 (코드 52)/그래픽 드라이버 문제 (코드 43)' -and @($r.Points | Where-Object { $_.Cause -eq 'GPU_DRIVER' -and $_.Pts -eq 10 }).Count -eq 2) "드라이버 문제: $(@($r.Findings).Title -join ' / ')"
    Assert (@($r.Findings)[0].Detail -match '^드라이버 디지털 서명을 확인할 수 없음\. ') '코드 뜻으로 시작'
    $r = Get-DeviceProblemFindings @((& $dv 'NVIDIA GeForce RTX 4060' 'Display' 22 'PCI' 'VEN_10DE&DEV_2882' 'nvlddmkm'), (& $dv 'NVIDIA GeForce RTX 4090' 'Display' 12 'PCI' 'VEN_10DE&DEV_2684' 'nvlddmkm')) $false $false $false
    Assert ((@($r.Findings | ForEach-Object { "$($_.Level):$($_.Penalty)" }) -join ',') -eq 'info:0,warn:5' -and @($r.Points).Count -eq 0) "사용 안 함·자원 부족: $(@($r.Findings).Title -join ' / ')"
    # 기본 디스플레이 드라이버 (PCI NVIDIA, 코드 0) → 주의, 원인 점수는 블루스크린·그래픽 오류가 있을 때만
    $bd = & $dv 'Microsoft 기본 디스플레이 어댑터' 'Display' 0 'PCI' 'VEN_10DE&DEV_2684' 'BasicDisplay'
    $r = Get-DeviceProblemFindings @($bd) $false $false $false
    Assert (@($r.Findings).Count -eq 1 -and @($r.Findings)[0].Level -eq 'warn' -and @($r.Findings)[0].Title -eq '그래픽카드가 기본 디스플레이 드라이버로 동작 중 (제조사 드라이버 없음)') "기본 드라이버 경고: $(@($r.Findings).Title)"
    Assert (@($r.Findings)[0].Detail -match '\(장치: NVIDIA GPU \[VEN_10DE&DEV_2684\]\)') '제조사·장치 번호 표시 (한국어 Windows 이름 대신)'
    Assert-Eq @($r.Points).Count 0 '근거 없으면 원인 점수 없음'
    Assert (@((Get-DeviceProblemFindings @($bd) $false $false $true).Points | Where-Object { $_.Cause -eq 'GPU_DRIVER' -and $_.Pts -eq 10 }).Count -eq 1) '블루스크린이 있으면 GPU_DRIVER +10'
    # 판정 제외: ROOT 기본 디스플레이·가상 머신 화면(QEMU 1234·Hyper-V 1414)·VMBUS·연결 안 됨(Present false)·코드 45·정상 그래픽카드·ROOT 네트워크(VPN)·문자·숫자 칸
    $skip = @((& $dv 'Microsoft Basic Display Adapter' 'Display' 0 'ROOT' '' 'BasicDisplay'), (& $dv 'Microsoft Basic Display Adapter' 'Display' 0 'PCI' 'VEN_1234&DEV_1111' 'BasicDisplay'),
        (& $dv 'Hyper-V Video' 'Display' 43 'PCI' 'VEN_1414&DEV_5353' 'x'), (& $dv 'Hyper-V NIC' 'Net' 10 'VMBUS' '' 'netvsc'), (& $dv 'old GPU' 'Display' 43 'PCI' 'VEN_10DE&DEV_1B80' 'nvlddmkm' $false),
        (& $dv 'gone' 'Display' 45 'PCI' 'VEN_10DE&DEV_1B80' 'nvlddmkm'), (& $dv 'NVIDIA GeForce RTX 4070' 'Display' 0 'PCI' 'VEN_10DE&DEV_2786' 'nvlddmkm'), (& $dv 'VPN' 'Net' 10 'ROOT' '' 'tap'), $null, 'abc', 5)
    $r = Get-DeviceProblemFindings $skip $false $true $true
    Assert-Eq @($r.Findings).Count 0 "제외 대상은 판정 없음: $(@($r.Findings).Title -join ' / ')"
    Assert-Eq @($r.Points).Count 0 '제외 대상은 원인 점수 없음'
    Assert-Eq ((@(Get-DeviceProblemRows $skip) | ForEach-Object { $_.N }) -join ',') 'Hyper-V Video,Hyper-V NIC,VPN' '표에는 문제가 있는 장치만 (판정 제외 장치 포함, 코드 0·45·연결 안 됨 제외)'
    # 저장장치 컨트롤러 코드 10 → 주의 + DISK, 네트워크 코드 10 → 주의(원인 점수 없음), 소프트웨어 장치(SWD) 네트워크 → 참고, 코드 28 ×3 → 참고 1개
    $nv = & $dv 'Standard NVM Express Controller' 'SCSIAdapter' 10 'PCI' 'VEN_144D&DEV_A80A' 'stornvme'
    $net = & $dv 'Intel(R) Wi-Fi 6E AX211 160MHz' 'Net' 10 'PCI' 'VEN_8086&DEV_51F0' 'Netwtw10'
    $wan = & $dv 'WAN Miniport (IP)' 'Net' 10 'SWD' '' 'NdisWan'
    $nd = @(1..3 | ForEach-Object { & $dv "PCI device $_" '' 28 'PCI' "VEN_8086&DEV_A0E$_" '' })
    $r = Get-DeviceProblemFindings (@($nv, $net, $wan) + $nd) $false $false $false
    $t = @($r.Findings | ForEach-Object { "$($_.Level):$($_.Title)" })
    Assert-Eq ($t -join ' / ') 'warn:저장장치가 작동하지 않음 (코드 10) / warn:작동하지 않는 장치 1 개 / info:드라이버가 설치되지 않은 장치 3 개 / info:그 밖의 문제 장치 1 개' '발견 사항'
    Assert-Eq (@($r.Points | ForEach-Object { "$($_.Cause)+$($_.Pts)" }) -join ',') 'DISK+10' '원인 점수는 저장장치만 (네트워크 없음)'
    Assert-Eq @($r.Findings)[1].Penalty 3 '주변 장치 1개 감점 3'
    Assert (@($r.Findings)[1].Detail -match '^Intel\(R\) Wi-Fi 6E AX211 160MHz \(네트워크 · 코드 10: 장치를 시작할 수 없음\) — ') "주변 장치 목록: $(@($r.Findings)[1].Detail)"
    Assert (@($r.Findings)[2].Detail -match '^PCI device 1 \(알 수 없음 · 코드 28\), PCI device 2') "드라이버 없음 목록: $(@($r.Findings)[2].Detail)"
    # 주변 장치 7개 → 감점 최대 6, 목록은 5개 + '외 2 개'
    $many = @(1..7 | ForEach-Object { & $dv "USB $_" 'USB' 43 'USB' 'VID_0000&PID_0002' '' })
    $r = Get-DeviceProblemFindings $many $false $false $false
    Assert (@($r.Findings).Count -eq 1 -and @($r.Findings)[0].Penalty -eq 6 -and @($r.Findings)[0].Detail -match 'USB 5 \(USB · 코드 43: [^)]+\) 외 2 개 — ') "많은 주변 장치: $(@($r.Findings) | ConvertTo-Json -Compress)"
    # 가상 머신: 모두 참고, 감점·원인 점수 없음
    $r = Get-DeviceProblemFindings @($g43, $bd, $nv, $net) $true $true $true
    Assert (@($r.Findings).Count -eq 4 -and -not @($r.Findings | Where-Object { $_.Level -ne 'info' -or $_.Penalty -ne 0 })) "가상 머신은 참고만: $(@($r.Findings) | ConvertTo-Json -Compress)"
    Assert-Eq @($r.Points).Count 0 '가상 머신은 원인 점수 없음'
    foreach ($e in @($null, '', 'abc')) { Assert-Eq @((Get-DeviceProblemFindings $e $false $true $true).Findings).Count 0 "빈 목록: '$e'"; Assert-Eq @(Get-DeviceProblemRows $e).Count 0 "빈 표: '$e'" }
    Assert-Eq @((Get-DeviceProblemFindings @() $false $true $true).Findings).Count 0 '빈 배열'
}
It '장치 관리자 문제 장치: 진단 원인·보고서 칸(주의면 펼침)·그래픽카드 표의 기본 드라이버 표시(오래된 드라이버·권장 파워 가정 제외), JSON 재분석, 영어 (한글 없음)' {
    $dv = { param($n, $cls, $code, $bus, $ids, $svc) [ordered]@{ Name = $n; Class = $cls; Code = $code; Present = $true; Service = $svc; Bus = $bus; Ids = $ids } }
    $d = New-Scenario @{ GpuEvents = @([ordered]@{ T = (T 2); Source = 'Display'; Id = 4101; Msg = 'x' }) }
    $d.Gpus = @([ordered]@{ Name = 'NVIDIA GeForce RTX 3080'; Vendor = 'NVIDIA'; VramGB = 10; Driver = '32.0.15.6614'; DriverDate = (T 40); Status = 'Error' },
        [ordered]@{ Name = 'Intel GPU [VEN_8086&DEV_A780]'; Vendor = 'Intel'; VramGB = $null; Driver = '10.0.26100.1'; DriverDate = (T 2000); Status = 'OK'; Basic = $true },
        [ordered]@{ Name = 'AMD GPU [VEN_1002&DEV_164E]'; Vendor = 'AMD'; VramGB = $null; Driver = '10.0.26100.1'; DriverDate = (T 2000); Status = 'OK'; Basic = $true })
    $d.Devices = @((& $dv 'NVIDIA GeForce RTX 3080' 'Display' 43 'PCI' 'VEN_10DE&DEV_2206' 'nvlddmkm'), (& $dv 'Microsoft Basic Display Adapter' 'Display' 0 'PCI' 'VEN_8086&DEV_A780' 'BasicDisplay'),
        (& $dv 'Unknown USB Device (Device Descriptor Request Failed)' 'USB' 43 'USB' 'VID_0000&PID_0002' ''), (& $dv 'SM Bus Controller' '' 28 'PCI' 'VEN_8086&DEV_7A23' ''),
        (& $dv 'Trusted Platform Module 2.0' 'SecurityDevices' 10 'ACPI' '' 'TPM'))
    foreach ($x in @($d, (RoundTrip $d))) {
        $dx = Get-Diagnosis -Data $x
        $t = @($dx.Findings | ForEach-Object { "$($_.Level):$($_.Title)" })
        Assert ($t -contains 'bad:그래픽카드가 Windows 에 의해 중지됨 (코드 43)') "코드 43 + 그래픽 오류 기록 = 위험: $($t -join ' / ')"
        Assert ($t -contains 'warn:그래픽카드가 기본 디스플레이 드라이버로 동작 중 (제조사 드라이버 없음)') '기본 드라이버'
        Assert ($t -contains 'warn:작동하지 않는 장치 1 개') 'USB 코드 43'
        Assert ($t -contains 'info:드라이버가 설치되지 않은 장치 1 개') '드라이버 없음'
        Assert ($t -contains 'info:그 밖의 문제 장치 1 개') 'TPM 코드 10 은 그 밖의 문제'
        Assert (-not ($t -match '그래픽 드라이버가 오래됨')) "기본 드라이버는 오래된 드라이버 안내 없음: $($t -join ' / ')"
        $gh = @($dx.Causes | Where-Object { $_.Key -eq 'GPU_HW' })
        Assert ($gh.Count -eq 1 -and (@($gh[0].Reasons) -contains '그래픽카드 코드 43 (Windows 가 중지함)')) 'GPU_HW 근거'
        $gd = @($dx.Causes | Where-Object { $_.Key -eq 'GPU_DRIVER' })
        Assert ($gd.Count -eq 1 -and (@($gd[0].Reasons) -contains '제조사 그래픽 드라이버 없음 (기본 디스플레이 드라이버)')) 'GPU_DRIVER 근거 (그래픽 오류 기록이 있어 기본 드라이버도 가산)'
        $h = New-HtmlReport -Data $x -Dx $dx
        Assert ($h -match '<details class="sec" open><summary>장치 관리자 문제 장치<span class="cnt">5</span>') '문제 장치 칸 (주의가 있으면 펼침, 5개)'
        Assert ($h -match 'Intel GPU \[VEN_8086&amp;DEV_A780\]</td><td>그래픽</td><td>-</td><td>제조사 드라이버 없음') '기본 드라이버 행'
        Assert ($h -match '<td>Trusted Platform Module 2.0</td><td>보안 장치\(TPM\)</td><td>10</td><td>장치를 시작할 수 없음</td>') 'TPM 행'
        Assert ($h -match '<td>Intel GPU \[VEN_8086&amp;DEV_A780\] \(기본 드라이버\)</td>') '그래픽카드 표에 기본 드라이버 표시'
        Assert ((Get-SummaryText $x $dx) -match 'Intel GPU \[VEN_8086&DEV_A780\] \(기본 드라이버\)') '요약에도 표시'
        Assert-Eq (Get-PsuEstimate $x).GpuW 320 '권장 파워: 기본 드라이버 AMD(내장일 수 있음)·Intel 은 그래픽카드 가정 없음'
    }
    # 정상 그래픽카드뿐이면 칸 없음, 문제 장치가 참고뿐이면 접힘
    $n = New-Scenario @{}; $n.Devices = @((& $dv 'NVIDIA GeForce RTX 4070' 'Display' 0 'PCI' 'VEN_10DE&DEV_2786' 'nvlddmkm'))
    Assert ((New-HtmlReport -Data $n -Dx (Get-Diagnosis -Data $n)) -notmatch '장치 관리자 문제 장치') '문제 장치가 없으면 칸 없음'
    $n.Devices = @((& $dv 'SM Bus Controller' '' 28 'PCI' 'VEN_8086&DEV_7A23' ''))
    Assert ((New-HtmlReport -Data $n -Dx (Get-Diagnosis -Data $n)) -match '<details class="sec"><summary>장치 관리자 문제 장치<span class="cnt">1</span>') '참고뿐이면 접힘'
    $bn = New-Scenario @{}; $bn.Gpus = @([ordered]@{ Name = 'NVIDIA GPU [VEN_10DE&DEV_2786]'; Vendor = 'NVIDIA'; VramGB = $null; Driver = '10.0.26100.1'; DriverDate = (T 2000); Status = 'OK'; Basic = $true })
    Assert-Eq (Get-PsuEstimate $bn).GpuW 200 '기본 드라이버 NVIDIA 는 별도 그래픽카드로 가정'
    # 영어
    $old = $script:UiLang; $script:UiLang = 'en'
    try {
        $dx = Get-Diagnosis -Data $d
        $h = New-HtmlReport -Data $d -Dx $dx; $s = Get-SummaryText $d $dx
        foreach ($txt in @($h, $s)) { $ko = @([regex]::Matches($txt, '[^<>"]{0,20}[가-힣]+[^<>"]{0,20}') | ForEach-Object { $_.Value }); Assert-Eq $ko.Count 0 "영어에 한글: $(($ko | Select-Object -First 5) -join ' | ')" }
        Assert ($h -match 'Device Manager problem devices' -and $h -match 'Graphics card stopped by Windows \(Code 43\)' -and $h -match 'Intel GPU \[VEN_8086&amp;DEV_A780\] \(basic driver\)' -and $h -match 'Security device \(TPM\)') '영어 문구'
        foreach ($c in 1, 3, 10, 12, 14, 18, 19, 21, 22, 24, 28, 29, 31, 32, 37, 38, 39, 40, 41, 43, 44, 45, 47, 48, 49, 52, 99) { $e = Tr (Get-CmProblemText $c); Assert ($e -and $e -notmatch '[가-힣]') "코드 $c 뜻 번역: $e" }
        foreach ($k in 'Display', 'Net', 'Bluetooth', 'MEDIA', 'AudioEndpoint', 'Camera', 'Image', 'SCSIAdapter', 'HDC', 'DiskDrive', 'System', 'HIDClass', 'Keyboard', 'Mouse', 'Monitor', 'SecurityDevices', 'Printer', 'Ports', '') { $e = Tr (Get-DeviceClassText $k); Assert ($e -and $e -notmatch '[가-힣]') "종류 '$k' 번역: $e" }
        $all = @((& $dv 'a' 'Display' 52 'PCI' 'VEN_1002&DEV_747E' 'x'), (& $dv 'b' 'Display' 22 'PCI' 'VEN_10DE&DEV_2882' 'x'), (& $dv 'c' 'Display' 12 'PCI' 'VEN_10DE&DEV_2684' 'x'), (& $dv 'd' 'HDC' 43 'PCI' 'VEN_8086&DEV_7AE2' 'x'),
            (& $dv '블루투스 연결 장치' 'Bluetooth' 10 'BTHENUM' '' 'x'), (& $dv '알 수 없는 장치' '' 28 'ACPI' '' ''), (& $dv '(이름 없음)' 'Ports' 3 'ACPI' '' '')) + @(1..6 | ForEach-Object { & $dv "u$_" 'USB' 43 'USB' 'VID_0000&PID_0002' '' })
        foreach ($f in @((Get-DeviceProblemFindings $all $false $true $true).Findings) + @((Get-DeviceProblemFindings $all $false $true $true).Points)) {
            foreach ($txt in @((Get-Prop $f 'Title'), (Get-Prop $f 'Detail'), (Get-Prop $f 'Reason'))) { if ($txt) { $e = Tr $txt; Assert ($e -notmatch '[가-힣]') "번역 누락: $e" } }
        }
        foreach ($nm in '알 수 없는 USB 장치(장치 설명자 요청 실패)', 'Microsoft 기본 디스플레이 어댑터', 'PCI 단순 통신 컨트롤러', 'SM 버스 컨트롤러', '기본 시스템 장치') { Assert ((Tr $nm) -notmatch '[가-힣]') "한국어 Windows 장치 이름: $(Tr $nm)" }
    } finally { $script:UiLang = $old }
}
It '장치 관리자 리뷰 반영: USB·SD 저장장치는 디스크 원인 아님, 내장 그래픽·노트북 코드 43 안내, 코드 43 이면 VRAM 검사 추천 안 함, 소리 입출력·휴대 장치 이름 보호, 기록 지움은 판단 보류, 영어 장치 이름' {
    $dv = { param($n, $cls, $code, $bus, $ids, $svc) [ordered]@{ Name = $n; Class = $cls; Code = $code; Present = $true; Service = $svc; Bus = $bus; Ids = $ids } }
    $pts = { param($r) @($r.Points | ForEach-Object { "$($_.Cause)+$($_.Pts)" }) -join ',' }
    # USB 외장 케이스(UAS)·USB 메모리(USBSTOR)·SD 카드 → 주변 장치 (디스크 원인 점수 없음), 내부 NVMe 는 그대로 디스크
    $uas = ConvertTo-DeviceRecord 'USB Attached SCSI (UAS) Mass Storage Device' 'SCSIAdapter' '{4d36e97b-e325-11ce-bfc1-08002be10318}' ([uint32]10) $true 'UASPStor' 'USB\VID_174C&PID_55AA\MSFT30123456789ABC'
    Assert ($uas.Bus -eq 'USB' -and $uas.Class -eq 'SCSIAdapter' -and $uas.Code -eq 10) "UAS 기록: $($uas | ConvertTo-Json -Compress)"
    $stick = ConvertTo-DeviceRecord 'Generic Flash Disk USB Device' '' '{4d36e967-e325-11ce-bfc1-08002be10318}' ([uint32]43) $true 'disk' 'USBSTOR\DISK&VEN_GENERIC&PROD_FLASH_DISK&REV_8.07\1234567890&0'
    Assert ($stick.Bus -eq 'USBSTOR' -and $stick.Class -eq 'DiskDrive') "USB 메모리 기록: $($stick | ConvertTo-Json -Compress)"
    $sd = & $dv 'SD Card' 'DiskDrive' 10 'SD' '' 'disk'
    $bridge = & $dv 'UAS bridge' 'SCSIAdapter' 10 'XYZ' '' 'UASPStor'
    $r = Get-DeviceProblemFindings @($uas, $stick, $sd, $bridge) $false $true $true
    Assert-Eq (@($r.Findings | ForEach-Object { "$($_.Level):$($_.Category):$($_.Title)" }) -join ' / ') 'warn:DRIVER:작동하지 않는 장치 4 개' 'USB·SD 저장장치는 주변 장치'
    Assert-Eq (& $pts $r) '' 'USB·SD 저장장치는 원인 점수 없음'
    Assert (@($r.Findings)[0].Detail -match 'USB 장치는 다른 포트·케이블로') '주변 장치 안내 (다른 포트·케이블)'
    Assert-Eq (& $pts (Get-DeviceProblemFindings @((& $dv 'Standard NVM Express Controller' 'SCSIAdapter' 10 'PCI' 'VEN_144D&DEV_A80A' 'stornvme'), (& $dv 'Standard SATA AHCI Controller' 'HDC' 43 'PCI' 'VEN_8086&DEV_7AE2' 'storahci')) $false $false $false)) 'DISK+10,DISK+10' '내부 NVMe·SATA 컨트롤러는 그대로 디스크'
    $d = New-Scenario @{}; $d.Devices = @($uas)
    foreach ($x in @($d, (RoundTrip $d))) {
        $dx = Get-Diagnosis -Data $x
        Assert ($dx.Grade -eq '양호' -and -not @($dx.Causes | Where-Object { $_.Key -eq 'DISK' })) "UAS 코드 10 은 양호·디스크 원인 없음: $($dx.Health) $($dx.Grade) $(@($dx.Causes | ForEach-Object { $_.Key }) -join ',')"
    }
    # 기록이 지워진 PC: USB 코드 43 장치·기본 디스플레이 드라이버 경고가 있어도 '양호'라고 하지 않음 (판단 보류)
    foreach ($dev in @((& $dv 'Unknown USB Device (Device Descriptor Request Failed)' 'USB' 43 'USB' 'VID_0000&PID_0002' ''), (& $dv 'Microsoft Basic Display Adapter' 'Display' 0 'PCI' 'VEN_8086&DEV_A780' 'BasicDisplay'), $uas)) {
        $c = New-Scenario @{}; $c.LogCoverage = [ordered]@{ System = [ordered]@{ Oldest = (T 2); Records = 300; SizeMB = 0.5; MaxMB = 20; Full = $false }; Clears = @([ordered]@{ T = (T 2); Channel = 'System' }) }
        $c.Devices = @($dev)
        $dx = Get-Diagnosis -Data $c
        Assert-Eq $dx.Grade '판단 보류 (Windows 기록이 지워짐)' "기록 지움 + $($dev.Name) (건강 $($dx.Health))"; Assert-Eq (Get-ResultExitCode $dx) 1 '종료 코드 1'
    }
    # 내장 그래픽 판별: Intel(Arc 외장 제외)·AMD APU 번호대
    foreach ($ids in 'VEN_8086&DEV_46A8', 'VEN_8086&DEV_A780', 'VEN_8086&DEV_7D55', 'VEN_8086&DEV_64A0', 'VEN_1002&DEV_15BF', 'VEN_1002&DEV_164E', 'VEN_1002&DEV_1681', 'VEN_1002&DEV_13C0', 'VEN_1002&DEV_98E4') { Assert (Test-IntegratedGpuId $ids) "내장: $ids" }
    foreach ($ids in 'VEN_8086&DEV_56A0', 'VEN_8086&DEV_56A5', 'VEN_8086&DEV_E20B', 'VEN_8086&DEV_4905', 'VEN_1002&DEV_744C', 'VEN_1002&DEV_73BF', 'VEN_1002&DEV_7550', 'VEN_1002&DEV_67DF', 'VEN_10DE&DEV_2786', 'VID_8086&PID_0001', '', 'abc', $null) { Assert (-not (Test-IntegratedGpuId $ids)) "외장: '$ids'" }
    # 내장 그래픽 코드 43 → 그래픽 드라이버만 (GPU_HW·슬롯 안내 없음), 그래픽 오류 기록이 있으면 위험
    $ig = & $dv 'Intel(R) Iris(R) Xe Graphics' 'Display' 43 'PCI' 'VEN_8086&DEV_46A8' 'igfxn'
    $r = Get-DeviceProblemFindings @($ig) $false $true $false $true
    Assert (@($r.Findings).Count -eq 1 -and @($r.Findings)[0].Category -eq 'GPU_DRIVER' -and @($r.Findings)[0].Title -eq '내장 그래픽이 Windows 에 의해 중지됨 (코드 43)' -and @($r.Findings)[0].Level -eq 'bad' -and @($r.Findings)[0].Penalty -eq 25) "내장 그래픽 코드 43: $(@($r.Findings) | ConvertTo-Json -Compress)"
    Assert (@($r.Findings)[0].Detail -notmatch '슬롯|다른 PC' -and @($r.Findings)[0].Detail -match 'BIOS 업데이트.*\(장치: Intel\(R\) Iris\(R\) Xe Graphics\)$') "슬롯 안내 없음: $(@($r.Findings)[0].Detail)"
    Assert-Eq (& $pts $r) 'GPU_DRIVER+15' '내장 그래픽은 드라이버 원인만'
    Assert-Eq (@((Get-DeviceProblemFindings @($ig) $false $false $false $false).Findings)[0].Level) 'warn' '그래픽 오류 기록이 없으면 주의 (데스크톱 내장 그래픽도 같음)'
    # 노트북 외장 그래픽(NVIDIA) 코드 43 → 원인은 그대로, 슬롯·다른 PC 대신 서비스센터 안내 / 데스크톱은 슬롯 안내 그대로
    $lg = & $dv 'NVIDIA GeForce RTX 4060 Laptop GPU' 'Display' 43 'PCI' 'VEN_10DE&DEV_28A0' 'nvlddmkm'
    $r = Get-DeviceProblemFindings @($lg) $false $false $false $true
    Assert (@($r.Findings)[0].Title -eq '그래픽카드가 Windows 에 의해 중지됨 (코드 43)' -and @($r.Findings)[0].Detail -match '서비스센터' -and @($r.Findings)[0].Detail -notmatch '슬롯|다른 PC') "노트북 그래픽 코드 43: $(@($r.Findings)[0].Detail)"
    Assert-Eq (& $pts $r) 'GPU_HW+15,GPU_DRIVER+15' '노트북 외장 그래픽은 원인 둘 다'
    Assert (@((Get-DeviceProblemFindings @($lg) $false $false $false $false).Findings)[0].Detail -match '다른 슬롯이나 다른 PC') '데스크톱은 슬롯 안내'
    # 진단 전체 (노트북): 내장 그래픽 코드 43 은 GPU_HW 근거 없음, 노트북 NVIDIA 코드 43 의 GPU_HW 해결 순서는 노트북용 (그래픽카드 뽑기 없음)
    $l = New-Scenario @{ GpuEvents = @([ordered]@{ T = (T 2); Source = 'Display'; Id = 4101; Msg = 'igfxn' }) }; $l.System.IsLaptop = $true; $l.System.CPU = '12th Gen Intel(R) Core(TM) i5-1235U'
    $l.Gpus = @([ordered]@{ Name = 'Intel(R) Iris(R) Xe Graphics'; Vendor = 'Intel'; VramGB = 1; Driver = '31.0.101.5186'; DriverDate = (T 100); Status = 'Error' })
    $l.Devices = @($ig)
    $dx = Get-Diagnosis -Data $l
    Assert (@($dx.Findings | Where-Object { $_.Title -eq '내장 그래픽이 Windows 에 의해 중지됨 (코드 43)' }).Count -eq 1) '내장 그래픽 발견 사항'
    Assert (-not @($dx.Causes | Where-Object { $_.Key -eq 'GPU_HW' -and (@($_.Reasons) -match '코드 43') })) "GPU_HW 에 코드 43 근거 없음: $(@($dx.Causes | ForEach-Object { "$($_.Key)=$($_.Score)" }) -join ',')"
    Assert (@($dx.Causes | Where-Object { $_.Key -eq 'GPU_DRIVER' -and (@($_.Reasons) -contains '내장 그래픽 코드 43 (Windows 가 중지함)') }).Count -eq 1) 'GPU_DRIVER 근거'
    $l.Devices = @($lg); $l.Gpus = @([ordered]@{ Name = 'NVIDIA GeForce RTX 4060 Laptop GPU'; Vendor = 'NVIDIA'; VramGB = 8; Driver = '32.0.15.6614'; DriverDate = (T 40); Status = 'Error' })
    $gh = @((Get-Diagnosis -Data $l).Causes | Where-Object { $_.Key -eq 'GPU_HW' })
    Assert ($gh.Count -eq 1 -and -not (@($gh[0].Steps) -match '뽑았다') -and (@($gh[0].Steps) -match '서비스센터')) "노트북 GPU_HW 해결 순서: $(@($gh[0].Steps) -join ' / ')"
    $l.System.IsLaptop = $false; $dl = Get-Diagnosis -Data $l
    Assert (@(@($dl.Findings) | Where-Object { $_.Detail -match '서비스센터' }).Count -eq 1 -and -not (@(@($dl.Causes | Where-Object { $_.Key -eq 'GPU_HW' })[0].Steps) -match '뽑았다')) '그래픽카드 이름(Laptop GPU)으로도 노트북'
    $l.System.IsLaptop = $false; $l.System.CPU = 'Intel(R) Core(TM) i7-14700K'; $l.Gpus[0].Name = 'NVIDIA GeForce RTX 4060'; $l.Devices = @(& $dv 'NVIDIA GeForce RTX 4060' 'Display' 43 'PCI' 'VEN_10DE&DEV_2882' 'nvlddmkm')
    $gh = @((Get-Diagnosis -Data $l).Causes | Where-Object { $_.Key -eq 'GPU_HW' })
    Assert ($gh.Count -eq 1 -and (@($gh[0].Steps) -match '뽑았다')) '데스크톱 GPU_HW 해결 순서는 그대로'
    # 코드 43 으로 멈춘 그래픽은 VRAM 검사 도구가 열 수 없음 → VRAM 검사 추천 안 함 (블루스크린이 있으면 BlueScreenView, 노하드면 블랙박스는 그대로)
    $g43f = @([pscustomobject]@{ Title = '그래픽카드가 Windows 에 의해 중지됨 (코드 43)' })
    $rt = { param($k, $bsod, $fs, $grade = '주의') Get-RecommendedTool ([pscustomobject]@{ Causes = @([pscustomobject]@{ Key = $k; Score = 40 }); Counts = @{ Bsod = $bsod }; Findings = $fs; Grade = $grade }) }
    Assert-Eq (& $rt 'GPU_HW' 0 @()) 'vram' '기준: GPU_HW → VRAM 검사'
    Assert-Eq (& $rt 'GPU_HW' 0 $g43f) '' '코드 43 이면 GPU_HW 라도 추천 안 함'
    Assert-Eq (& $rt 'GPU_DRIVER' 0 $g43f) '' '코드 43 이면 GPU_DRIVER 도 추천 안 함'
    Assert-Eq (& $rt 'GPU_DRIVER' 0 @([pscustomobject]@{ Title = '내장 그래픽이 Windows 에 의해 중지됨 (코드 43)' })) '' '내장 그래픽 코드 43 도'
    Assert-Eq (& $rt 'GPU_DRIVER' 2 $g43f) 'bsv' '블루스크린이 있으면 BlueScreenView 그대로'
    Assert-Eq (& $rt 'GPU_HW' 0 (@($g43f) + @([pscustomobject]@{ Title = '노하드 PC: 블랙박스 기록 필요' }))) 'auto' '노하드면 블랙박스 그대로'
    $v = New-Scenario @{ GpuEvents = @(1..5 | ForEach-Object { [ordered]@{ T = (T $_); Source = 'Display'; Id = 4101; Msg = 'nvlddmkm' } }) }
    $v.Gpus = @([ordered]@{ Name = 'NVIDIA GeForce RTX 3060'; Vendor = 'NVIDIA'; VramGB = 12; Driver = '32.0.15.6614'; DriverDate = (T 40); Status = 'Error' })
    $v.Devices = @(& $dv 'NVIDIA GeForce RTX 3060' 'Display' 43 'PCI' 'VEN_10DE&DEV_2504' 'nvlddmkm')
    $dx = Get-Diagnosis -Data $v
    Assert (@($dx.Causes)[0].Key -in 'GPU_DRIVER', 'GPU_HW' -and @($dx.Causes)[0].Score -ge 30) "점수 30 이상: $(@($dx.Causes | ForEach-Object { "$($_.Key)=$($_.Score)" }) -join ',')"
    Assert-Eq (Get-RecommendedTool $dx) '' '진단 전체: 코드 43 이면 VRAM 검사 추천 안 함'
    Assert ((Get-SummaryText $v $dx) -notmatch 'VRAM 검사') '요약에도 VRAM 검사 추천 없음'
    # 이름 보호: 블루투스 이어폰 이름이 붙는 소리 입출력·휴대폰 이름은 저장하지 않음 (PNPClass 가 비어도 ClassGuid 로)
    $ae = ConvertTo-DeviceRecord '헤드셋(홍길동의 AirPods Pro Hands-Free AG Audio)' 'AudioEndpoint' '{c166523c-fe0c-4a94-a586-f1a80cfbbf3e}' ([uint32]22) $true '' 'SWD\MMDEVAPI\{0.0.0.00000000}.{0D4E7F3A-1234-4F00-9ABC-DEF012345678}'
    Assert ($ae.Name -eq '소리 입출력 장치' -and $ae.Class -eq 'AudioEndpoint' -and $ae.Bus -eq 'SWD' -and $ae.Code -eq 22) "소리 입출력: $($ae | ConvertTo-Json -Compress)"
    $ae2 = ConvertTo-DeviceRecord '홍길동의 Buds2 Pro' '' '{c166523c-fe0c-4a94-a586-f1a80cfbbf3e}' 22 $true '' 'SWD\MMDEVAPI\{0.0.1.00000000}.{AB}'
    Assert ($ae2.Name -eq '소리 입출력 장치' -and $ae2.Class -eq 'AudioEndpoint') 'PNPClass 가 비어도 ClassGuid 로'
    Assert-Eq (ConvertTo-DeviceRecord '홍길동의 스피커' '' '' 22 $true '' 'SWD\MMDEVAPI\{0.0.0.00000000}.{CD}').Name '소리 입출력 장치' '종류를 몰라도 MMDEVAPI 경로로'
    $ph = ConvertTo-DeviceRecord '홍길동의 Galaxy S24' 'WPD' '{eec5ad98-8080-425f-922a-dabf3de3f69a}' 28 $true 'WUDFRd' 'USB\VID_04E8&PID_6860&MI_00\6&ABC&0&0000'
    Assert ($ph.Name -eq '휴대 장치(휴대폰·카메라 등)' -and $ph.Class -eq 'WPD' -and $ph.Ids -eq 'VID_04E8&PID_6860') "휴대 장치: $($ph | ConvertTo-Json -Compress)"
    Assert-Eq (ConvertTo-DeviceRecord '홍길동의 iPhone' '' '' 28 $true '' 'WPDBUSENUM\{X}').Name '휴대 장치(휴대폰·카메라 등)' 'WPD 버스'
    Assert-Eq (ConvertTo-DeviceRecord 'Realtek PCIe GbE Family Controller' 'Net' '' 10 $true 'rt640x64' 'PCI\VEN_10EC&DEV_8168\01000000684CE00000').Name 'Realtek PCIe GbE Family Controller' '다른 장치 이름은 그대로'
    $p = New-Scenario @{}; $p.Devices = @($ae, $ph)
    foreach ($x in @($p, (RoundTrip $p))) { $h = New-HtmlReport -Data $x -Dx (Get-Diagnosis -Data $x); Assert ($h -notmatch '홍길동' -and $h -match '<td>소리 입출력 장치</td><td>소리 입출력</td>' -and $h -match '<td>휴대 장치\(휴대폰&#183;카메라 등\)</td><td>휴대 장치</td>') '보고서에 사람 이름 없음' }
    # 영어: 새 문구·노트북 해결 순서·한국어 Windows 의 흔한 장치 이름에 한글 없음
    $old = $script:UiLang; $script:UiLang = 'en'
    try {
        $all = @($uas, $stick, $sd, $ig, $lg, $ae, $ph)
        foreach ($lap in $true, $false) {
            $rr = Get-DeviceProblemFindings $all $false $true $true $lap
            foreach ($f in @($rr.Findings) + @($rr.Points)) { foreach ($txt in @((Get-Prop $f 'Title'), (Get-Prop $f 'Detail'), (Get-Prop $f 'Reason'))) { if ($txt) { $e = Tr $txt; Assert ($e -notmatch '[가-힣]') "번역 누락: $e" } } }
        }
        foreach ($st in $script:LaptopGpuSteps) { Assert ((Tr $st) -notmatch '[가-힣]') "노트북 해결 순서 번역: $(Tr $st)" }
        Assert ((Tr (Get-DeviceClassText 'WPD')) -eq 'Portable device') '종류: 휴대 장치'
        $names = [ordered]@{ '이더넷 컨트롤러' = 'Ethernet Controller'; '네트워크 컨트롤러' = 'Network Controller'; '멀티미디어 오디오 컨트롤러' = 'Multimedia Audio Controller'
            '고화질 오디오 버스의 오디오 장치' = 'Audio Device on High Definition Audio Bus'; 'PCI 암호화/암호 해독 컨트롤러' = 'PCI Encryption/Decryption Controller'
            '비디오 컨트롤러(VGA 호환)' = 'Video Controller (VGA Compatible)'; '비디오 컨트롤러' = 'Video Controller'; '3D 비디오 컨트롤러' = '3D Video Controller'
            'USB 대용량 저장 장치' = 'USB Mass Storage Device'; 'PCI 직렬 포트' = 'PCI Serial Port'; '일반 USB 허브' = 'Generic USB Hub'; '표준 SATA AHCI 컨트롤러' = 'Standard SATA AHCI Controller'
            'HID 규격 마우스' = 'HID-compliant mouse'; 'High Definition Audio 장치' = 'High Definition Audio Device'; '소리 입출력 장치' = 'Audio input/output device'
            '휴대 장치(휴대폰·카메라 등)' = 'Portable device (phone, camera, etc.)'; '저장장치 컨트롤러' = 'Storage controller'; 'Intel(R) Smart Sound Technology BUS 컨트롤러' = 'Intel(R) Smart Sound Technology BUS Controller' }
        foreach ($k in $names.Keys) { Assert-Eq (Tr $k) $names[$k] "장치 이름 번역: $k" }
        $n = New-Scenario @{}; $n.Devices = @((& $dv '네트워크 컨트롤러' '' 28 'PCI' 'VEN_8086&DEV_51F0' ''), (& $dv '고화질 오디오 버스의 오디오 장치' '' 28 'HDAUDIO' '' ''), (& $dv 'USB 대용량 저장 장치' 'USB' 43 'USB' 'VID_0781&PID_5567' 'USBSTOR'), $ae, $ph, $ig)
        $dx = Get-Diagnosis -Data $n; $h = New-HtmlReport -Data $n -Dx $dx; $s = Get-SummaryText $n $dx
        foreach ($txt in @($h, $s)) { $ko = @([regex]::Matches($txt, '[^<>"]{0,20}[가-힣]+[^<>"]{0,20}') | ForEach-Object { $_.Value }); Assert-Eq $ko.Count 0 "영어에 한글: $(($ko | Select-Object -First 5) -join ' | ')" }
        Assert ($h -match 'Integrated graphics stopped by Windows \(Code 43\)' -and $h -match 'Network Controller' -and $h -match 'Portable device \(phone, camera, etc\.\)') '영어 문구'
    } finally { $script:UiLang = $old }
}
It 'Intel 13·14세대 CPU 오류 근거: 0x124 매개변수(PCIe·NMI 제외)·해결된 블랙박스 제외·_M 블루스크린·덤프, 기록 지움은 판단 보류 (영어)' {
    $mk = { param($rev, $over) if (-not $over) { $over = @{} }; $d = New-Scenario $over; $d.System.CPU = 'Intel(R) Core(TM) i9-14900K'; $d.System.CpuSig = '0xB0671'; $d.System.Microcode = $rev; $d }
    $f13 = { param($d) , @(@((Get-Diagnosis -Data $d).Findings) | Where-Object { $_.Title -match '13·14세대' -or $_.Title -match '인데도 CPU 오류' }) }
    $ev = { param($d) (& $f13 $d)[0].Title -match '인데도 CPU 오류' }
    # 0x124: 첫 매개변수 4(PCIe)·3(NMI)는 장치·메인보드 쪽 — CPU 열화 근거 아님, 0(Machine Check)·1(CMC)·모름은 근거
    $pcie = & $mk '0x12F' @{ BugChecks = @([ordered]@{ T = (T 3); Code = '0x124'; Params = @('0x4', '0xffffb30f2c8a4028', '0xb2000000', '0x10005') }) }
    Assert (-not (& $ev $pcie)) 'PCIe 오류(매개변수 4)는 CPU 근거 아님'
    Assert (-not (& $ev (& $mk '0x12F' @{ BugChecks = @([ordered]@{ T = (T 3); Code = '0x124'; Params = @('0x3', '0x0', '0x0', '0x0') }) }))) 'NMI(매개변수 3)도 아님'
    Assert (& $ev (& $mk '0x12F' @{ BugChecks = @([ordered]@{ T = (T 3); Code = '0x124'; Params = @('0x0', '0xffffb30f2c8a4028', '0xbe000000', '0x800400') }) })) 'Machine Check(매개변수 0)는 근거'
    Assert (& $ev (& $mk '0x12F' @{ BugChecks = @([ordered]@{ T = (T 3); Code = '0x124' }) })) '매개변수를 모르면 근거 (예전 JSON)'
    # 갑작스런 종료 기록(41)의 0x124 는 매개변수가 없음 — 같은 때 블루스크린 기록에 매개변수가 있으면 그것으로 판단
    $sh = & $mk '0x12F' @{ Shutdowns = @([ordered]@{ T = (T 3); Code = '0x124'; PowerButton = $false; Sleep = $false }); BugChecks = @([ordered]@{ T = (T 3); Code = '0x124'; Params = @('0x4', '0x0', '0x0', '0x0') }) }
    Assert (-not (& $ev $sh)) '같은 사건의 매개변수 4 를 따름'
    Assert (& $ev (& $mk '0x12F' @{ Shutdowns = @([ordered]@{ T = (T 3); Code = '0x124'; PowerButton = $false; Sleep = $false }) })) '41 만 있으면(매개변수 모름) 근거'
    $dm = & $mk '0x12F' @{ Dumps = @([ordered]@{ T = (T 3); Name = 'a.dmp'; Code = '0x124'; Params = @('0x0', '0x0', '0x0', '0x0'); SizeKB = 300 }) }
    Assert (& $ev $dm) '덤프의 Machine Check 도 근거'
    Assert (& $ev (& $mk '0x12F' @{ Dumps = @([ordered]@{ T = (T 3); Name = 'b.dmp'; Code = '0x1000007e'; Params = @('0xffffffffc000001d', '0x0', '0x0', '0x0'); SizeKB = 300 }) })) '덤프의 잘못된 CPU 명령도 근거'
    # _M 형식(0x1000007E·0x1000008E)도 0xC000001D 로 근거 + 보고서 해석
    Assert (& $ev (& $mk '0x12F' @{ BugChecks = @([ordered]@{ T = (T 3); Code = '0x1000007e'; Params = @('0xffffffffc000001d', '0xfffff80312345678', '0x0', '0x0') }) })) '0x1000007E 도 근거'
    Assert ((Get-BugParamHint '0x1000008E' @('0xffffffffc000001d')) -match '잘못된 CPU 명령') '0x1000008E 해석'
    Assert ((Get-BugParamHint '0x1000007E' @('0xffffffffc0000005')) -match 'Access violation') '0x1000007E 접근 위반 해석'
    # 블랙박스 CPU 연산 오류: 뒤에 전 단계 통과 기록이 있으면 해결된 것 — 근거 아님 (보고서가 서로 다른 말을 하지 않게)
    $bad = [ordered]@{ Level = 'bad'; Cause = 'CPU_OC'; Title = '블랙박스: CPU 연산 오류 3 건 뒤 꺼짐 (CPU 불안정 의심)'; Detail = 'x'; End = (T 10); CpuErrors = 3 }
    $pass = [ordered]@{ Level = 'ok'; Cause = ''; Title = '블랙박스: 단계별 정밀 테스트 전 단계 통과 (60 분)'; Detail = 'x'; End = (T 2); CpuErrors = 0 }
    $fixd = & $mk '0x12F'; $fixd.Blackbox = @($bad, $pass)
    Assert (-not (& $ev $fixd)) '해결된 블랙박스 오류는 근거 아님'; Assert (-not (& $ev (RoundTrip $fixd))) 'JSON 으로 다시 읽어도'
    $dfx = Get-Diagnosis -Data $fixd
    Assert (@($dfx.Findings) | Where-Object { $_.Title -match '\(이후 테스트 통과\)' }) '블랙박스는 해결로 표시'
    $still = & $mk '0x12F'; $still.Blackbox = @($bad)
    Assert (& $ev $still) '대조: 통과 기록이 없으면 근거'
    $later = & $mk '0x12F'; $later.Blackbox = @($pass, [ordered]@{ Level = 'bad'; Cause = 'CPU_OC'; Title = 'x'; Detail = 'x'; End = (T 1); CpuErrors = 2 })
    Assert (& $ev $later) '통과 뒤에 다시 생긴 오류는 근거'
    # 근본 수정(0x12B~0x12E) + CPU 오류 + BitLocker: 0x12F 업데이트 먼저·열화·복구 키
    $pe = & $mk '0x12B' @{ Whea = @([ordered]@{ T = (T 1); Id = 19; Level = 3; Comp = 'Processor Core'; Msg = 'x' }) }
    $pe.Encryption = [ordered]@{ Source = 'wmi'; Drive = 'C:'; Protection = 'on'; Conversion = 1; RecoveryPassword = $true }
    $fp = & $f13 $pe
    Assert ($fp.Count -eq 1 -and $fp[0].Level -eq 'warn' -and $fp[0].Title -match '마이크로코드 0x12B 인데도 CPU 오류') "partial + 오류: $($fp.Title)"
    Assert ($fp[0].Detail -match '먼저 마이크로코드 0x12F 이상이 들어간 BIOS' -and $fp[0].Detail -match 'RMA' -and $fp[0].Detail -match 'BitLocker') "자세히: $($fp[0].Detail)"
    $pb = & $mk '0x12B'; $pb.Encryption = $pe.Encryption; $fpb = & $f13 $pb
    Assert ($fpb[0].Level -eq 'info' -and $fpb[0].Detail -match 'BitLocker') "partial + BitLocker: $($fpb[0].Detail)"
    $okb = & $mk '0x12F' @{ Whea = @([ordered]@{ T = (T 1); Id = 18; Level = 2; Comp = 'Processor Core'; Msg = 'x' }) }; $okb.Encryption = $pe.Encryption
    Assert ((& $f13 $okb)[0].Detail -match 'BitLocker') '최신 + 오류 + BitLocker'
    # 예전 마이크로코드(경고)여도 Windows 기록이 최근 지워졌으면 '양호' 대신 판단 보류 (163회 규칙)
    $cl = & $mk '0x129'; $cl.LogCoverage = [ordered]@{ System = [ordered]@{ Oldest = (T 2); Records = 300; SizeMB = 0.5; MaxMB = 20; Full = $false }; Clears = @([ordered]@{ T = (T 2); Channel = 'System' }) }
    $dcl = Get-Diagnosis -Data $cl
    Assert-Eq $dcl.Grade '판단 보류 (Windows 기록이 지워짐)' "기록 지움 + 예전 마이크로코드: $($dcl.Grade) $($dcl.Health)"; Assert-Eq (Get-ResultExitCode $dcl) 1 '초록 아님'
    $old = $script:UiLang; $script:UiLang = 'en'
    try {
        foreach ($d in $pe, $pb, $okb, $dm) { foreach ($x in (& $f13 $d)) { $e = Tr "$($x.Title) $($x.Detail)"; Assert ($e -notmatch '[가-힣]') "영어: $e" } }
        foreach ($h in (Get-BugParamHint '0x1000008E' @('0xffffffffc000001d')), (Get-BugParamHint '0x124' @('0x4'))) { $e = Tr $h; Assert ($e -notmatch '[가-힣]') "영어: $e" }
    } finally { $script:UiLang = $old }
}
It '저장장치 이벤트 (리뷰 반영): eMMC 시스템 디스크는 외장으로 빼지 않음, 수집 때 USB 로 확인한 것만 외장, SMART 예측은 한 번만, 0x7A 자원 부족은 디스크 점수 없음' {
    # Get-Disk·Get-Partition 흉내: BusType 은 이름·숫자 둘 다, 드라이브 문자는 [char] (없으면 NUL)
    function Get-Disk { param($ErrorAction) return $script:FakeDisks }
    function Get-Partition { param($ErrorAction) return $script:FakeParts }
    $oldSd = $env:SystemDrive
    try {
        $script:FakeParts = @([pscustomobject]@{ DriveLetter = [char]'C'; DiskNumber = [uint32]0 }, [pscustomobject]@{ DriveLetter = [char]0; DiskNumber = [uint32]0 }, [pscustomobject]@{ DriveLetter = [char]'e'; DiskNumber = [uint32]1 }, [pscustomobject]@{ DriveLetter = [char]'F'; DiskNumber = [uint32]2 })
        $m = Get-DriveLetterDiskMap
        Assert ($m['C:'] -eq 0 -and $m['E:'] -eq 1 -and $m['F:'] -eq 2 -and $m.Count -eq 3) "드라이브 문자 표 (소문자·NUL 처리): $(($m.Keys | Sort-Object | ForEach-Object { "$_=$($m[$_])" }) -join ',')"
        $env:SystemDrive = 'C:'
        $script:FakeDisks = @([pscustomobject]@{ Number = 0; BusType = 'NVMe' }, [pscustomobject]@{ Number = 1; BusType = [uint16]7 }, [pscustomobject]@{ Number = 2; BusType = 'SD' })
        Assert-Eq ((Get-ExternalDiskNumbers) -join ',') '1,2' 'NVMe 시스템 + USB(7)·SD → 1,2'
        $script:FakeDisks = @([pscustomobject]@{ Number = 0; BusType = 13 }, [pscustomobject]@{ Number = 1; BusType = 'USB' })
        Assert-Eq ((Get-ExternalDiskNumbers) -join ',') '' 'eMMC(13) 시스템 + USB: 내부 디스크가 따로 없으면 빼지 않음 (보고서와 같게)'
        $script:FakeDisks = @([pscustomobject]@{ Number = 0; BusType = 'MMC' }, [pscustomobject]@{ Number = 1; BusType = 'USB' }, [pscustomobject]@{ Number = 3; BusType = 11 })
        Assert-Eq ((Get-ExternalDiskNumbers) -join ',') '1' 'eMMC 시스템 디스크(C: 가 있는 0)는 다른 내부 디스크가 있어도 빼지 않음'
        $script:FakeDisks = @([pscustomobject]@{ Number = 0; BusType = 17 })
        Assert-Eq ((Get-ExternalDiskNumbers) -join ',') '' '외장 없음'
        # 블랙박스 시작이 외장 디스크 번호·드라이브 문자 표를 기록기에 넘김 (-NoEvents 가 아닐 때)
        $script:FakeDisks = @([pscustomobject]@{ Number = 0; BusType = 'NVMe' }, [pscustomobject]@{ Number = 1; BusType = 'USB' })
        $job = Start-Blackbox -Dir (Join-Path $OutDir ('bbskip_' + [guid]::NewGuid().ToString('N'))) -IntervalSec 0.2
        try { Assert-Eq (@($job.Sync.SkipDisks) -join ',') '1' '기록기 외장 목록'; Assert ($job.Sync.LetterMap['E:'] -eq 1) '기록기 드라이브 문자 표' } finally { Stop-Blackbox $job }
    } finally { $env:SystemDrive = $oldSd }
    # Ntfs: 드라이브 문자가 먼저 — 설명의 파일 경로 'Backup Disk 2' 를 번호로 읽지 않음
    $map = @{ 'C:' = 0; 'E:' = 2 }
    Assert-Eq (Resolve-EventDiskNumber @('C:', '\Device\HarddiskVolume3', '0x0') 'A corruption was discovered ... The name of the file is "\Users\kim\Backup Disk 2".' $map) 0 'Ntfs 는 드라이브 문자'
    # 수집 때 외장 여부(Ext): USB 로 확인한 번호만 외장, 지금 목록에 없는 내부 디스크(저장소 공간·사라진 디스크)는 내부로
    $disks = @([ordered]@{ Name = 'NVMe'; DeviceId = '0'; Media = 'SSD'; Bus = 'NVMe'; SizeGB = 1000; Health = 'Healthy' }, [ordered]@{ Name = 'HDD'; DeviceId = '1'; Media = 'HDD'; Bus = 'SATA'; SizeGB = 4000; Health = 'Healthy' })
    $sp = New-Scenario @{ Disks = $disks; DiskEvents = @(1..3 | ForEach-Object { [ordered]@{ T = (T $_); Source = 'Ntfs'; Id = 55; DiskNum = 3; Ext = $false; Msg = 'corruption on volume D:' } }) }
    $s1 = Split-DiskEvents $sp; Assert ($s1.Internal.Count -eq 3 -and $s1.External.Count -eq 0) '목록에 없는 디스크 3(저장소 공간)은 내부'
    Assert (@((Get-Diagnosis -Data $sp).Findings) | Where-Object { $_.Title -match '^디스크 오류 기록 3 건' }) '내부 디스크 오류로 경고'
    $ux = New-Scenario @{ Disks = $disks; DiskEvents = @([ordered]@{ T = (T 1); Source = 'disk'; Id = 153; DiskNum = 4; Ext = $true; Msg = 'retried' }) }
    Assert-Eq (Split-DiskEvents (RoundTrip $ux)).External.Count 1 '수집 때 USB 로 확인한 것은 외장 (JSON 으로 다시 읽어도)'
    $legacy = New-Scenario @{ Disks = $disks; DiskEvents = @([ordered]@{ T = (T 1); Source = 'disk'; Id = 153; DiskNum = 4; Msg = 'retried' }) }
    Assert-Eq (Split-DiskEvents $legacy).External.Count 1 '예전 기록(Ext 없음)은 예전 규칙'
    # SMART 고장 예측(52)은 부팅마다 다시 기록됨 — 전용 안내 한 번만 (일반 '디스크 오류 기록'·케이블 안내로 다시 세지 않음)
    $p52 = New-Scenario @{ Disks = $disks; DiskEvents = @(1..10 | ForEach-Object { [ordered]@{ T = (T $_); Source = 'disk'; Id = 52; DiskNum = 1; Ext = $false; Msg = 'predicted that it will fail' } }) }
    $d52 = Get-Diagnosis -Data $p52
    Assert-Eq @(@($d52.Findings) | Where-Object { $_.Title -match '스스로 고장을 예측' }).Count 1 'SMART 안내 한 번'
    Assert (-not (@($d52.Findings) | Where-Object { $_.Title -match '^디스크 오류 기록' })) "52 만 있으면 일반 디스크 오류 안내 없음: $((@($d52.Findings) | ForEach-Object { $_.Title }) -join ' / ')"
    $mix = New-Scenario @{ Disks = $disks; DiskEvents = @(@([ordered]@{ T = (T 1); Source = 'disk'; Id = 52; DiskNum = 1; Ext = $false; Msg = 'x' }) + @(1..2 | ForEach-Object { [ordered]@{ T = (T $_); Source = 'disk'; Id = 7; DiskNum = 1; Ext = $false; Msg = 'bad block' } })) }
    Assert (@((Get-Diagnosis -Data $mix).Findings) | Where-Object { $_.Title -eq '디스크 오류 기록 2 건' }) '다른 디스크 오류만 셈'
    # 0x7A 자원 부족(0xC000009A): 디스크 고장 아님 — 디스크 점수 없음 (표의 해석과 같은 말), 불량 섹터는 그대로 디스크
    $res = New-Scenario @{ BugChecks = @(1..3 | ForEach-Object { [ordered]@{ T = (T $_); Code = '0x0000007a'; Params = @('0x0000000000000003', '0xffffffffc000009a', '0x0', '0x0') } }) }
    $dres = Get-Diagnosis -Data $res
    Assert (-not (@($dres.Causes) | Where-Object { $_.Key -eq 'DISK' })) "자원 부족 0x7A 는 디스크 원인 아님: $((@($dres.Causes) | ForEach-Object { $_.Key }) -join ',')"
    Assert ((New-HtmlReport -Data $res -Dx $dres) -match '메모리 자원 부족 \(디스크 고장 아님\)') '표의 해석'
    $bs = New-Scenario @{ BugChecks = @([ordered]@{ T = (T 1); Code = '0x7a'; Params = @('0x2', '0xffffffffc000009c', '0x0', '0x0') }) }
    Assert-Eq (Top (Get-Diagnosis -Data $bs)) 'DISK' '불량 섹터 0x7A 는 디스크'
    $dm = New-Scenario @{ Dumps = @([ordered]@{ T = (T 1); Name = 'm.dmp'; Code = '0x7a'; Params = @('0x3', '0xc000009a', '0x0', '0x0'); SizeKB = 300 }) }
    Assert (-not (@((Get-Diagnosis -Data $dm).Causes) | Where-Object { $_.Key -eq 'DISK' })) '덤프의 자원 부족도'
    Assert-Eq (Get-InpageKey '0x7A' @('0x1', '0xc000009a')) 'resource' '상태 키'; Assert-Eq (Get-InpageKey '0x50' @('0xc000009a')) '' '다른 코드'
}
Write-Host "`n결과: 통과 $script:pass · 실패 $script:fail" -ForegroundColor $(if ($script:fail) { 'Red' } else { 'Green' })
Remove-Item $OutDir -Recurse -Force -ErrorAction SilentlyContinue
if ($script:fail) { exit 1 } else { exit 0 }   # 테스트 중 실행한 자식 프로세스의 종료 코드가 남지 않도록
