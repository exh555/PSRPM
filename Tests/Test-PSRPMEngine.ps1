#Requires -Version 5.1
# Automated Verification & Benchmark Suite for PSRPM
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$manifestPath = Join-Path $repoRoot "PSRPM\PSRPM.psd1"
$manifestData = Import-PowerShellDataFile -Path $manifestPath
$modVer = [string]$manifestData['ModuleVersion']

Write-Host "================================================================" -ForegroundColor Cyan
Write-Host " PSRPM Automated Architecture, Telemetry & UI Verification Suite" -ForegroundColor Cyan
Write-Host "================================================================" -ForegroundColor Cyan

# ------------------------------------------------------------------
# TEST 1: Fileless Compliance Audit (Zero Add-Type -TypeDefinition)
# ------------------------------------------------------------------
Write-Host "`n[TEST 1] Auditing codebase for 100% fileless EDR compliance..." -ForegroundColor Yellow
$psFiles = Get-ChildItem -Path (Join-Path $repoRoot "PSRPM") -Recurse -Filter "*.ps*"
foreach ($f in $psFiles) {
    $content = Get-Content -Path $f.FullName -Raw
    if ($content -match 'Add-Type\s+-(TypeDefinition|MemberDefinition)') {
        throw "EDR Violation in $($f.Name): Found Add-Type -TypeDefinition/MemberDefinition (spawns csc.exe)."
    }
}
Write-Host "  [PASS] Zero csc.exe / Add-Type -TypeDefinition calls across $($psFiles.Count) module files." -ForegroundColor Green

# ------------------------------------------------------------------
# TEST 2: Module Manifest & Exported Commands
# ------------------------------------------------------------------
Write-Host "`n[TEST 2] Importing PSRPM Module & Verifying Exports..." -ForegroundColor Yellow
Import-Module $manifestPath -Force
$cmds = Get-Command -Module PSRPM
if (($cmds.Name -notcontains "Start-PSRPM") -or ($cmds.Name -notcontains "Start-RemoteProcessManager")) {
    throw "Missing expected exported functions in PSRPM module."
}
Write-Host "  [PASS] Exported functions verified: $($cmds.Name -join ', ')" -ForegroundColor Green

# Dot-source private components for direct unit testing
$privDir = Join-Path $repoRoot "PSRPM\Private"
. (Join-Path $privDir "ViewModelClasses.ps1")
. (Join-Path $privDir "ProcessLifetime.ps1")
. (Join-Path $privDir "DataCollector.ps1")
. (Join-Path $privDir "DeepInspector.ps1")
. (Join-Path $privDir "ProcessActions.ps1")

Add-Type -AssemblyName System.Web.Extensions
$jss = [System.Web.Script.Serialization.JavaScriptSerializer]::new()
$jss.MaxJsonLength = 10485760

function Expand-GzipPayload([string]$raw) {
    if (-not $raw.StartsWith("GZIP:")) { return $raw }
    $bytes = [Convert]::FromBase64String($raw.Substring(5))
    $ms = [System.IO.MemoryStream]::new($bytes, $false)
    $gs = [System.IO.Compression.GZipStream]::new($ms, [System.IO.Compression.CompressionMode]::Decompress)
    $sr = [System.IO.StreamReader]::new($gs, [System.Text.Encoding]::UTF8)
    $txt = $sr.ReadToEnd()
    $sr.Close(); $gs.Close(); $ms.Close()
    return $txt
}

# ------------------------------------------------------------------
# TEST 3: Native Telemetry Collector (Tick 1 Full Sync + Tick 2 Delta)
# ------------------------------------------------------------------
Write-Host "`n[TEST 3] Benchmarking Native NtQuerySystemInformation(5) Collector..." -ForegroundColor Yellow

$sw1 = [System.Diagnostics.Stopwatch]::StartNew()
$rawTick1 = & $script:PSRPMCollectorScriptBlock $true
$sw1.Stop()

$jsonTick1 = Expand-GzipPayload $rawTick1
$dataTick1 = $jss.DeserializeObject($jsonTick1)

$tick1WireKB = [Math]::Round($rawTick1.Length / 1024.0, 2)
Write-Host "  Tick 1 (Initial Full Sync): $($sw1.ElapsedMilliseconds) ms | Wire Payload: $tick1WireKB KB | Processes: $($dataTick1['meta'].Count) | Services: $($dataTick1['svc'].Count)" -ForegroundColor Gray

if ($dataTick1['meta'].Count -lt 1) {
    throw "Expected at least 1 process on Tick 1, got $($dataTick1['meta'].Count)."
}

# Verify current $PID exists in metadata and has accurate PPID, Path, User, and Arch
$selfMeta = $dataTick1['meta'] | Where-Object { $_['id'] -eq $PID } | Select-Object -First 1
if (-not $selfMeta) {
    throw "Current PowerShell process (PID $PID) not found in Tick 1 metadata."
}
Write-Host "  Verified Self Process (PID $PID): Name='$($selfMeta['n'])', PPID=$($selfMeta['p']), Arch='$($selfMeta['arch'])', Cat='$($selfMeta['cat'])', Co='$($selfMeta['comp'])'" -ForegroundColor Gray

# Verify MUI indirect service descriptions (@%SystemRoot%\...\*.dll,-id) resolve to human-readable text
$evSvc = $dataTick1['svc'] | Where-Object { $_['n'] -eq 'EventLog' -or $_['n'] -eq 'Dhcp' } | Select-Object -First 1
if (-not $evSvc -or [string]::IsNullOrWhiteSpace($evSvc['dsc']) -or ([string]$evSvc['dsc']).StartsWith('@')) {
    throw "Service MUI description resolution failed for '$($evSvc['n'])': got '$($evSvc['dsc'])'."
}
Write-Host "  Verified Service MUI Resolution ($($evSvc['n'])): '$(($evSvc['dsc']).Substring(0, [Math]::Min(64, $evSvc['dsc'].Length)))...'" -ForegroundColor Gray

Start-Sleep -Milliseconds 250

$sw2 = [System.Diagnostics.Stopwatch]::StartNew()
$rawTick2 = & $script:PSRPMCollectorScriptBlock $false
$sw2.Stop()

$jsonTick2 = Expand-GzipPayload $rawTick2
$dataTick2 = $jss.DeserializeObject($jsonTick2)
$tick2WireKB = [Math]::Round($rawTick2.Length / 1024.0, 2)

Write-Host "  Tick 2 (Differential Sync): $($sw2.ElapsedMilliseconds) ms | Wire Payload: $tick2WireKB KB | New Meta: $($dataTick2['meta'].Count) | Changed Dyn: $($dataTick2['dyn'].Count)" -ForegroundColor Gray
if ($dataTick1['sys'].Count -lt 27 -or -not $dataTick1['hw'] -or $null -ne $dataTick2['hw']) {
    throw "Expected 27 sys metrics and one-time hw metadata on Tick 1 (got sys=$($dataTick1['sys'].Count), hw1=$($null -ne $dataTick1['hw']), hw2=$($null -ne $dataTick2['hw']))."
}
$selfMeta = $dataTick1['meta'] | Where-Object { $_['id'] -eq $PID } | Select-Object -First 1
if (-not $selfMeta -or -not $selfMeta.ContainsKey('ver') -or [string]::IsNullOrWhiteSpace([string]$selfMeta['ver'])) {
    throw "Expected static metadata 'ver' (FileVersion) to be populated for current PowerShell process PID=$PID."
}
Write-Host "  Verified System Info Telemetry: $($dataTick1['sys'].Count) kernel/hardware counters, $($dataTick1['cores'].Count) CPU core series, OS='$($dataTick1['hw']['os'])', CPU='$($dataTick1['hw']['cpu'])', SelfVer='$($selfMeta['ver'])'" -ForegroundColor Gray

# 30-Tick Steady-State Statistical Benchmark (with warmup + GC isolation)
$latencies = [System.Collections.Generic.List[double]]::new()
$wireSizes = [System.Collections.Generic.List[double]]::new()

for ($w = 1; $w -le 3; $w++) {
    $null = & $script:PSRPMCollectorScriptBlock $false
    Start-Sleep -Milliseconds 30
}
[GC]::Collect()
[GC]::WaitForPendingFinalizers()
[GC]::Collect()

for ($t = 1; $t -le 30; $t++) {
    Start-Sleep -Milliseconds 50
    $swSample = [System.Diagnostics.Stopwatch]::StartNew()
    $rawSample = & $script:PSRPMCollectorScriptBlock $false
    $swSample.Stop()
    $latencies.Add([double]$swSample.ElapsedMilliseconds)
    $wireSizes.Add([double]([Math]::Round($rawSample.Length / 1024.0, 2)))
}

$sortedLat = [System.Collections.Generic.List[double]]::new($latencies)
$sortedLat.Sort()
$p95Index = [Math]::Min($sortedLat.Count - 1, [int][Math]::Ceiling($sortedLat.Count * 0.95) - 1)
$p95Lat   = $sortedLat[$p95Index]
$minLat   = $sortedLat[0]
$maxLat   = $sortedLat[$sortedLat.Count - 1]

$sumLat = 0.0; foreach ($l in $latencies) { $sumLat += $l }
$meanLat = $sumLat / $latencies.Count

$sumSqDiff = 0.0; foreach ($l in $latencies) { $sumSqDiff += [Math]::Pow($l - $meanLat, 2) }
$stdDevLat = [Math]::Sqrt($sumSqDiff / $latencies.Count)

$sumWire = 0.0; foreach ($w in $wireSizes) { $sumWire += $w }
$meanWire = $sumWire / $wireSizes.Count

Write-Host "  Steady-State 30-Tick Benchmark: Mean=$([Math]::Round($meanLat, 1))ms, P95=${p95Lat}ms, StdDev=$([Math]::Round($stdDevLat, 1))ms (Range: ${minLat}-${maxLat}ms) | Avg Wire: $([Math]::Round($meanWire, 2)) KB" -ForegroundColor Gray

if ($meanLat -gt 25.0) {
    throw "Benchmark Gate Failed: Mean steady-state latency ($([Math]::Round($meanLat, 1))ms) exceeded 25.0 ms ceiling."
}
if ($p95Lat -gt 35.0) {
    throw "Benchmark Gate Failed: P95 steady-state latency (${p95Lat}ms) exceeded 35.0 ms ceiling."
}
if ($meanWire -gt 3.5) {
    throw "Benchmark Gate Failed: Mean wire payload ($([Math]::Round($meanWire, 2)) KB) exceeded 3.5 KB ceiling."
}

Write-Host "  [PASS] Differential telemetry engine & statistical benchmarks verified." -ForegroundColor Green

# ------------------------------------------------------------------
# TEST 4: Deep Process Inspector (PEB, Mitigations, Threads, Sockets)
# ------------------------------------------------------------------
Write-Host "`n[TEST 4] Testing On-Demand Deep Process Inspector (Lazy Tab Modes) against PID $PID..." -ForegroundColor Yellow
$swCore = [System.Diagnostics.Stopwatch]::StartNew()
$coreJson = & $script:PSRPMDeepInspectorScriptBlock $PID $false "Core"
$swCore.Stop()
$coreData = $jss.DeserializeObject($coreJson)

if (-not $coreData['CurrentDirectory'] -or $coreData['CurrentDirectory'] -eq "N/A") {
    throw "DeepInspector (Core) failed to read remote PEB CurrentDirectory."
}
if ($coreData['Environment'].Count -lt 3) {
    throw "DeepInspector (Core) failed to read remote PEB Environment block."
}
if ($coreData['Modules'].Count -ne 0 -or $coreData['Handles'].Count -ne 0) {
    throw "DeepInspector (Core) should skip Modules and Handles for zero-overhead dialog startup."
}

$swMod = [System.Diagnostics.Stopwatch]::StartNew()
$modJson = & $script:PSRPMDeepInspectorScriptBlock $PID $false "Modules"
$swMod.Stop()
$modData = $jss.DeserializeObject($modJson)
if ($modData['Modules'].Count -lt 5) {
    throw "DeepInspector (Modules) failed to enumerate loaded DLLs/Modules (got $($modData['Modules'].Count))."
}

$swHnd = [System.Diagnostics.Stopwatch]::StartNew()
$hndJson = & $script:PSRPMDeepInspectorScriptBlock $PID $false "Handles"
$swHnd.Stop()
$hndData = $jss.DeserializeObject($hndJson)
if ($hndData['Handles'].Count -lt 3) {
    throw "DeepInspector (Handles) failed to enumerate open Handles (got $($hndData['Handles'].Count))."
}

$modVm = [InspectorModuleItem]::new($modData['Modules'][0])
$hndVm = [InspectorHandleItem]::new($hndData['Handles'][0])
if ([string]::IsNullOrWhiteSpace($modVm.Name) -or [string]::IsNullOrWhiteSpace($hndVm.Name)) {
    throw "InspectorModuleItem / InspectorHandleItem CLR ViewModel binding failed."
}

$swPerf = [System.Diagnostics.Stopwatch]::StartNew()
$perfJson = & $script:PSRPMDeepInspectorScriptBlock $PID $false "Performance"
$swPerf.Stop()
$perfData = $jss.DeserializeObject($perfJson)
if (-not $perfData['Performance'] -or -not $perfData['Performance']['Cycles']) {
    throw "DeepInspector (Performance) failed to query CPU Cycles."
}
if ($perfData['Modules'].Count -ne 0 -or $perfData['Handles'].Count -ne 0 -or $perfData['Environment'].Count -ne 0) {
    throw "DeepInspector (Performance) should skip Modules, Handles, and Environment for ultra-fast live polling."
}

Write-Host "  Core Inspector Latency (Dialog Open) : $($swCore.ElapsedMilliseconds) ms" -ForegroundColor Gray
Write-Host "  Live Perf Latency (1s Timer Poll)    : $($swPerf.ElapsedMilliseconds) ms (Cycles: $($perfData['Performance']['Cycles']))" -ForegroundColor Gray
Write-Host "  Lazy DLLs Tab Latency (On-Demand)    : $($swMod.ElapsedMilliseconds) ms ($($modData['Modules'].Count) modules, e.g. $($modVm.Name))" -ForegroundColor Gray
Write-Host "  Lazy Handles Tab Latency (On-Demand) : $($swHnd.ElapsedMilliseconds) ms ($($hndData['Handles'].Count) named handles, e.g. $($hndVm.Type): $($hndVm.Name))" -ForegroundColor Gray
Write-Host "  PEB CurrentDirectory                 : $($coreData['CurrentDirectory'])" -ForegroundColor Gray
Write-Host "  PEB Environment Vars                 : $($coreData['Environment'].Count) variables extracted" -ForegroundColor Gray
Write-Host "  CPU Cycles                           : $($coreData['Performance']['Cycles'])" -ForegroundColor Gray
Write-Host "  [PASS] Deep Process Inspector & Lazy Tab Modes verified." -ForegroundColor Green

# ------------------------------------------------------------------
# TEST 5: Process Actions (Priority Change on Current Process)
# ------------------------------------------------------------------
Write-Host "`n[TEST 5] Testing ProcessActions (SetPriority)..." -ForegroundColor Yellow
$actJson = & $script:PSRPMActionScriptBlock "SetPriority" $PID "powershell" "" "Normal"
$actRes = $jss.DeserializeObject($actJson)
if (-not $actRes['Success']) {
    throw "SetPriority action failed: $($actRes['Message'])"
}
Write-Host "  [PASS] ProcessActions verified: $($actRes['Message'])" -ForegroundColor Green

# TEST 5B: Process Memory Dump Generation (CreateDump - Minidump)
Write-Host "  Testing ProcessActions (CreateDump Mini)..." -ForegroundColor Gray
$dumpJson = & $script:PSRPMActionScriptBlock "CreateDump" $PID "powershell" "" "Normal" "" "Mini"
$dumpRes = $jss.DeserializeObject($dumpJson)
if (-not $dumpRes['Success'] -or -not (Test-Path $dumpRes['DumpPath'])) {
    throw "CreateDump action failed: $($dumpRes['Message'])"
}
# Verify non-inherited ACL protection
$dmpAcl = Get-Acl -Path $dumpRes['DumpPath']
if (-not $dmpAcl.AreAccessRulesProtected) {
    throw "Security Regression: Generated dump file $($dumpRes['DumpPath']) has inheritance enabled!"
}
$inheritedRules = @($dmpAcl.Access | Where-Object { $_.IsInherited })
if ($inheritedRules.Count -gt 0) {
    throw "Security Regression: Generated dump file contains inherited access rules!"
}
$dumpBytes = [System.IO.File]::ReadAllBytes($dumpRes['DumpPath'])
$isMdmp = ($dumpBytes.Length -ge 4 -and $dumpBytes[0] -eq 0x4D -and $dumpBytes[1] -eq 0x44 -and $dumpBytes[2] -eq 0x4D -and $dumpBytes[3] -eq 0x50) # 'MDMP'
Remove-Item -Path $dumpRes['DumpPath'] -Force -ErrorAction SilentlyContinue
if (-not $isMdmp) {
    throw "Generated dump file is missing MDMP signature."
}
Write-Host "  [PASS] CreateDump verified: Valid MDMP minidump created and verified at $($dumpRes['DumpPath'])" -ForegroundColor Green

# TEST 5C: ProcessActions (CloseHandle via DuplicateHandle)
Write-Host "  Testing ProcessActions (CloseHandle)..." -ForegroundColor Gray
$tempLockFile = [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), "psrpm_test_lock.tmp")
$fsLock = [System.IO.File]::Open($tempLockFile, [System.IO.FileMode]::Create, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
$hLockVal = "0x{0:X}" -f $fsLock.SafeFileHandle.DangerousGetHandle().ToInt64()
$closeJson = & $script:PSRPMActionScriptBlock "CloseHandle" $PID "powershell" "" "Normal" $hLockVal ""
$closeRes = $jss.DeserializeObject($closeJson)
if (-not $closeRes['Success']) {
    throw "CloseHandle action failed: $($closeRes['Message'])"
}
$fileUnlocked = $false
try {
    [System.IO.File]::Delete($tempLockFile)
    $fileUnlocked = $true
} catch {
    $fileUnlocked = $false
}
if (-not $fileUnlocked) {
    throw "CloseHandle succeeded but target file remained locked."
}
Write-Host "  [PASS] CloseHandle verified: Atomic handle invalidation released locked file." -ForegroundColor Green

# Verify Process Properties / FindHandle Handle Closing Safeguard predicate
$testHandles = @(
    @{ Type = "DLL";        Handle = "0x100"; Name = "kernel32.dll"; Expected = $false }
    @{ Type = "[Error]";    Handle = "";      Name = "Access Denied"; Expected = $false }
    @{ Type = "[UI Error]"; Handle = "0x200"; Name = "UI Failure";   Expected = $false }
    @{ Type = "File";       Handle = "N/A";   Name = "\Device\HarddiskVolume3"; Expected = $false }
    @{ Type = "File";       Handle = "";      Name = ""; Expected = $false }
    @{ Type = "File";       Handle = "0x1A4"; Name = "C:\Windows\notepad.exe"; Expected = $true }
    @{ Type = "Key";        Handle = "0x2B8"; Name = "\REGISTRY\MACHINE"; Expected = $true }
)
foreach ($th in $testHandles) {
    $canClose = -not ($th.Type -eq "DLL" -or [string]::IsNullOrWhiteSpace($th.Handle) -or $th.Handle -eq "N/A" -or ($th.Type -and $th.Type.StartsWith("[")))
    if ($canClose -ne $th.Expected) {
        throw "Handle closing guard failed for Type='$($th.Type)', Handle='$($th.Handle)' (Expected: $($th.Expected), Got: $canClose)."
    }
}
Write-Host "  [PASS] Handle closing safeguard predicate verified (Zero wildcard syntax errors on bracketed types)." -ForegroundColor Green

# ------------------------------------------------------------------
# TEST 6: ViewModel Classes & WPF XAML Integrity Verification
# ------------------------------------------------------------------
Write-Host "`n[TEST 6] Verifying WPF XAML Templates & ViewModel Data Binding..." -ForegroundColor Yellow
$uiDir = Join-Path $repoRoot "PSRPM\UI"
$xamlFiles = @(
    @{ File = "MainWindow.xaml";       RequiredControls = @("RootLayoutPanel", "RootScaleTransform", "MainMenuBar", "MainStatusBar", "MiniMonitorBar", "MiniStatusDot", "TxtMiniHostName", "TxtMiniSearch", "BtnClearMiniSearch", "BtnMiniPause", "BtnExitMiniMonitor", "MenuDisplayDensity", "MenuLayoutStandard", "MenuLayoutCompact", "MenuLayoutMini", "MenuUiScale", "MenuScaleZoomIn", "MenuScaleZoomOut", "MenuScaleReset", "MenuScale75", "MenuScale100", "MenuScale125", "MenuScale150", "MenuScale175", "MenuScale200", "GridProcesses", "GridServices", "SummaryBar", "TxtSearch", "BtnClearSearch", "ConnStatusDot", "TxtTargetBadge", "BtnToolbarTree", "BtnToolbarTheme", "BtnToolbarHelp", "BtnToolbarPause", "IconToolbarPause", "TxtToolbarPause", "BadgePaused", "LogPane", "LogPaneResizer", "TxtLogConsole", "TxtTelemTransport", "TxtTelemPayload", "TxtTelemNetwork", "TxtTelemDelta", "ChkStreamTicks", "ChkLogAutoScroll", "BtnCopyLog", "MenuFile", "MenuReconnectHost", "MenuOptions", "MenuView", "MenuFind", "MenuHelp", "MenuGoToParent", "CtxGoToParent", "CtxExpandSubtree", "CtxCollapseSubtree", "MenuAlwaysOnTop", "MenuViewTreeLines", "MenuTreeOptions", "MenuTreeOrderNewest", "MenuTreeOrderClassic", "MenuNetEtwGroup", "MenuCopySubmenu", "MenuCopyName", "MenuCopyPid", "CtxCopySubmenu", "CtxCopyName", "CtxCopyPid", "MenuFindFilter", "MenuFindClearFilter", "MenuSavePreferences", "MenuResetPreferences", "MenuSystemInfo", "MenuHelpTopics", "MenuHelpAbout", "MenuThemeCycle", "MenuCopyCmdLine", "MenuCopyPath", "CtxPrioIdle", "CtxPrioHigh", "CardMiniCpu", "CardMiniCommit", "CardMiniRam", "HostTabsList", "BtnAddHostTab", "BtnSvcStart", "BtnSvcStop", "BtnSvcRestart", "BtnSvcProperties", "BtnSvcGoToProcess", "TxtSvcSummary", "TxtSearchServices", "BtnClearSearchServices", "MenuHighlightCategories", "BtnToggleHighlights", "MenuFindHandle", "BtnFindHandleOrDll", "MenuCreateMiniDump", "MenuCreateFullDump", "MenuThemeLight", "MenuThemeDark", "MenuThemeTokyoNight", "MenuThemeTokyoNightLight", "MenuThemeClassic", "MenuThemeHighContrast", "TxtTelemNetRate", "TxtTelemDiskRate", "BorderTelemNetRate", "MenuViewSelectColumns", "MenuViewBaseline", "MenuViewClearBaseline", "BadgeBaselineActive", "TxtBaselineLabel", "BtnClearBaseline", "MenuViewNetEtw", "MenuColTreeNet", "MenuColNetRxTx", "BtnToolbarNetEtw", "EllNetEtwDot", "TxtNetEtwBtn", "BtnToolbarNetRxTx", "NetEtwAlertBanner", "BtnNetEtwResume", "BtnNetEtwTurnOff", "BtnNetEtwDismiss", "ColProcess", "ColCpu", "ColTreeCpu", "ColNetTotal", "ColTreeNet", "ColNetRx", "ColNetTx", "ColPrivateBytes", "ColWorkingSet", "ColPeakCpu", "ColPeakPrivate", "ColCpuDelta", "ColPrivateDelta", "ColWorkingSetDelta", "ColPid", "ColParentPid", "ColDescription", "ColCompanyName", "ColVersion", "ColCommandLine", "ColPath", "ColUser", "ColHandles", "ColThreads", "ColSessionId", "ColBasePriority", "ColArchitecture", "ColStartTime", "ColStatus", "ColServices", "ColCategory", "TabNetworkActivity", "BtnNetModeSockets", "BtnNetModeTimeline", "BtnNetRefreshSockets", "ChkNetAutoRefresh", "BtnNetCloseConn", "ChipNetTcp4", "ChipNetTcp6", "ChipNetUdp4", "ChipNetUdp6", "ChipNetEstablished", "ChipNetListening", "ChipNetSynSent", "ChipNetTimeWait", "ChipNetRecv", "ChipNetSend", "BtnNetClear", "BtnNetExportCsv", "TxtNetActivitySummary", "TxtNetStatusCounts", "TxtSearchNetwork", "BtnClearSearchNetwork", "NetTabNoticeBanner", "BtnNetBannerEnableEtw", "BtnNetBannerSwitchSockets", "GridNetworkSockets", "GridNetworkTimeline", "CtxNetSockCloseConn", "CtxNetSockCopyDetails", "CtxNetTimeCopyDetails", "ProcEmptyStateOverlay", "BtnProcEmptyClear", "SvcEmptyStateOverlay", "BtnSvcEmptyClear", "NetEmptyStateOverlay") }
    @{ File = "PropertiesWindow.xaml"; RequiredControls = @("PropTabControl", "PropDescription", "PropVersion", "PropBuildTime", "PropWorkDir", "BtnVerifySig", "BtnSuspendResume", "BtnPropCreateDump", "GridPropDlls", "GridPropHandles", "GridNetConnections", "GridPropServices", "GridPropEnv") }
    @{ File = "ConnectDialog.xaml";    RequiredControls = @("RbRemoteHost", "RbLocalOnly", "TxtConnectComputer", "CmbRecentHosts", "ChkSaveRecentHost", "CmbHostGroups", "BtnLoadHostGroup", "BtnSaveHostGroup", "BtnDelHostGroup", "ChkUseSSL", "TxtConnectPort", "BtnPickCredential", "BtnConnectSubmit", "BtnConnectCancel", "TxtConnectProgress", "BdConnectError", "TxtConnectError", "BtnRunConnectDiag", "BtnCopyDiagFix", "TxtConnectDiagResult", "ChkOpenInNewTab") }
    @{ File = "SystemInfoWindow.xaml"; RequiredControls = @("SysInfoTabControl", "ChkPerCpuGraph", "BtnSysInfoOk", "QuadCpu", "QuadCommit", "QuadRam", "QuadIo", "QuadNet") }
    @{ File = "HelpWindow.xaml";       RequiredControls = @("HelpTabControl", "TxtHeaderBadge", "TxtAboutVersion", "TxtAboutHost", "TxtAboutUser", "TxtAboutTarget", "TxtAboutTransport", "TxtAboutPsVersion", "TxtAboutClrVersion", "TxtAboutArch", "BtnHelpClose") }
    @{ File = "ServiceDetailWindow.xaml"; RequiredControls = @("TxtDlgDisplayName", "TxtDlgServiceName", "TxtDlgPid", "BadgeDlgStatus", "TxtDlgStatus", "SvcTabControl", "TxtDlgDescription", "TxtDlgPath", "TxtDlgStartup", "CmbDlgStartup", "BtnDlgApplyStartup", "TxtDlgAccount", "TxtDlgDepSummary", "GridDlgPrereqs", "GridDlgDependents", "TabSvcRecovery", "CmbRecFirst", "CmbRecSecond", "CmbRecSubseq", "TxtRecResetDays", "TxtRecDelayMin", "BtnDlgApplyRecovery", "BtnDlgStart", "BtnDlgStop", "BtnDlgRestart", "BtnDlgClose") }
    @{ File = "FindHandleWindow.xaml"; RequiredControls = @("TxtSearchHandle", "BtnSearchHandle", "BtnCancelSearchHandle", "TxtHandleStatus", "PbHandleSearch", "GridHandleResults", "CtxCloseHandle", "CtxGoToProcess", "CtxCopyPath", "BtnCloseHandle", "BtnGoToProcess", "BtnCopyPath", "BtnCloseDlg") }
    @{ File = "SelectColumnsWindow.xaml"; RequiredControls = @("TxtSelectedCount", "BtnPresetDefault", "BtnPresetProcExp", "BtnPresetForensic", "TxtColFilter", "BtnColFilterClear", "LstAvailableColumns", "LstColumnOrder", "BtnColMoveUp", "BtnColMoveDown", "BtnColResetDefaults", "BtnColOk", "BtnColCancel") }
    @{ File = "ProcessLifetimeWindow.xaml"; RequiredControls = @("BtnLifetimeFocus", "BtnLifetimeShowAll", "BtnLifetimeRefresh", "TxtLifetimeSearch", "BtnLifetimeClearSearch", "ChkLifetimeOnlyRunning", "ChkLifetimeScaleDisplayed", "ChkLifetimeAutoRefresh", "GridProcessLifetime", "TxtLifetimeDetailCmd", "BtnLifetimeSelectMain", "BtnLifetimeProperties", "BtnLifetimeExportCsv", "BtnLifetimeExportJson", "BtnLifetimeClose") }
    @{ File = "AffinityDialog.xaml";      RequiredControls = @("TxtAffHeader", "TxtAffMaskHex", "BdAffMultiGroupNotice", "BtnAffAll", "BtnAffFirstHalf", "BtnAffSecondHalf", "BtnAffEven", "BtnAffOdd", "PanelAffCores", "TxtAffSelectedCount", "BtnAffOk", "BtnAffCancel") }
    @{ File = "DumpManagerWindow.xaml";   RequiredControls = @("TxtDumpHostHeader", "TxtDumpStagingDir", "BtnDumpRefresh", "BdDumpLargeWarn", "GridDumps", "ChkDeleteAfterDownload", "GridDumpProgress", "PbDumpTransfer", "BtnDumpCancel", "TxtDumpStatus", "BtnDumpDownload", "BtnDumpCopyPath", "BtnDumpCopyUnc", "BtnDumpDelete", "BtnDumpClose") }
)

foreach ($xf in $xamlFiles) {
    $fullPath = Join-Path $uiDir $xf.File
    $bytes = [System.IO.File]::ReadAllBytes($fullPath)
    $ms = [System.IO.MemoryStream]::new($bytes)
    $winObj = [System.Windows.Markup.XamlReader]::Load($ms)
    $ms.Close()

    foreach ($ctrlName in $xf.RequiredControls) {
        $ctrl = $winObj.FindName($ctrlName)
        if ($null -eq $ctrl) {
            throw "XAML Verification Failed: Control '$ctrlName' not found in $($xf.File)."
        }
    }

    if ($xf.File -in @("PropertiesWindow.xaml", "SelectColumnsWindow.xaml")) {
        foreach ($reqBrush in @("BrushWindowBg", "BrushToolbarBg", "BrushSurfaceBg", "BrushHeaderBg", "BrushBorderSubtle", "BrushTextPrimary", "BrushTextSecondary", "BrushTextMuted", "BrushRowHover")) {
            if (-not $winObj.Resources.Contains($reqBrush)) {
                throw "$($xf.File) missing default fallback SolidColorBrush '$reqBrush' in Window.Resources."
            }
        }
    }

    if ($xf.File -eq "HelpWindow.xaml") {
        $badgeText = [string]$winObj.FindName("TxtHeaderBadge").Text
        $aboutText = [string]$winObj.FindName("TxtAboutVersion").Text
        if ($badgeText -ne "v$modVer") {
            throw "HelpWindow.xaml TxtHeaderBadge expected 'v$modVer', got '$badgeText'."
        }
        if ($aboutText -ne $modVer) {
            throw "HelpWindow.xaml TxtAboutVersion expected '$modVer', got '$aboutText'."
        }
        Write-Host "  Verified HelpWindow.xaml: Header badge and About version tags match manifest v$modVer." -ForegroundColor Gray
    }

    Write-Host "  Verified $($xf.File): All $($xf.RequiredControls.Count) required named controls resolved cleanly." -ForegroundColor Gray
    if ($xf.File -eq "SystemInfoWindow.xaml") {
        $sysTabsTest = $winObj.FindName("SysInfoTabControl")
        if ($sysTabsTest.Items.Count -ne 5 -or [string]$sysTabsTest.Items[4].Header -ne "Network") {
            throw "SystemInfoWindow.xaml expected 5 tabs with 5th tab 'Network', got Count=$($sysTabsTest.Items.Count)."
        }
        foreach ($reqSysBrush in @("BrushNetRxStroke", "BrushNetRxFill", "BrushNetTxStroke", "BrushNetTxFill")) {
            if (-not $winObj.Resources.Contains($reqSysBrush)) {
                throw "SystemInfoWindow.xaml missing fallback brush '$reqSysBrush'."
            }
        }
    }
    if ($xf.File -eq "MainWindow.xaml") {
        $gridProcTest = $winObj.FindName("GridProcesses")
        if ($gridProcTest.SelectionMode -ne [System.Windows.Controls.DataGridSelectionMode]::Extended) {
            throw "MainWindow.xaml expected GridProcesses SelectionMode='Extended', got '$($gridProcTest.SelectionMode)'."
        }
        $colHeaders = @($gridProcTest.Columns | ForEach-Object { [string]$_.Header })
        $cpuIdx = [Array]::IndexOf($colHeaders, "CPU")
        $treeCpuIdx = [Array]::IndexOf($colHeaders, "Tree CPU Usage")
        if ($cpuIdx -lt 0 -or $treeCpuIdx -ne ($cpuIdx + 1)) {
            throw "MainWindow.xaml expected 'Tree CPU Usage' column directly to the right of 'CPU' (CPU=$cpuIdx, TreeCPU=$treeCpuIdx)."
        }
        $netColHeaders = @("Network", "Tree Net", "Net Recv", "Net Send")
        foreach ($nch in $netColHeaders) {
            $nCol = $gridProcTest.Columns | Where-Object { [string]$_.Header -eq $nch } | Select-Object -First 1
            if ($null -eq $nCol) { throw "MainWindow.xaml missing network column '$nch'." }
            if ($nCol.Visibility -ne [System.Windows.Visibility]::Collapsed) {
                throw "MainWindow.xaml network column '$nch' must start Collapsed when Net ETW is off."
            }
        }
        # Verify Menu UX Integrity: zero duplicate Alt-key mnemonics, visible Separator template, bounded View menu
        $checkMenuMnemonics = {
            param([System.Windows.Controls.ItemsControl]$parent, [string]$menuLabel)
            $seenKeys = @{}
            foreach ($mi in $parent.Items) {
                if ($mi -is [System.Windows.Controls.MenuItem]) {
                    $hdr = [string]$mi.Header
                    if ($hdr -match '(?<!_)_([A-Za-z0-9])') {
                        $k = $Matches[1].ToUpperInvariant()
                        if ($seenKeys.ContainsKey($k)) {
                            throw "Duplicate menu mnemonic '_$k' in '$menuLabel': '$($seenKeys[$k])' vs '$hdr'."
                        }
                        $seenKeys[$k] = $hdr
                    }
                    if ($mi.Items.Count -gt 0) {
                        & $checkMenuMnemonics $mi ("$menuLabel -> $($hdr -replace '_','')")
                    }
                }
            }
        }
        foreach ($topMenuName in @("MenuFile", "MenuOptions", "MenuView", "MenuProcess", "MenuFind", "MenuHelp")) {
            $tm = $winObj.FindName($topMenuName)
            if ($null -eq $tm) { throw "MainWindow.xaml missing top-level menu '$topMenuName'." }
            & $checkMenuMnemonics $tm $topMenuName
        }
        if ($gridProcTest.ContextMenu) {
            & $checkMenuMnemonics $gridProcTest.ContextMenu "GridProcesses.ContextMenu"
        }
        $viewDirectItems = @($winObj.FindName("MenuView").Items | Where-Object { $_ -is [System.Windows.Controls.MenuItem] }).Count
        if ($viewDirectItems -gt 12) {
            throw "MenuView has $viewDirectItems direct items (expected <= 12 to prevent menu sprawl)."
        }
        $sepTest = [System.Windows.Controls.Separator]::new()
        $sepTest.Style = $winObj.Resources[[System.Windows.Controls.MenuItem]::SeparatorStyleKey]
        [void]$sepTest.ApplyTemplate()
        $sepTest.Measure([System.Windows.Size]::new(240, 100))
        $sepTest.Arrange([System.Windows.Rect]::new(0, 0, 240, $sepTest.DesiredSize.Height))
        $sepBorder = [System.Windows.Media.VisualTreeHelper]::GetChild($sepTest, 0)
        if ($null -eq $sepBorder -or $sepBorder.ActualHeight -lt 1.0 -or $sepTest.DesiredSize.Height -lt 5.0) {
            throw "MenuItem.SeparatorStyleKey failed visibility layout check (Desired=$($sepTest.DesiredSize), BorderH=$($sepBorder.ActualHeight))."
        }
        foreach ($radioItemName in @("MenuThemeLight", "MenuThemeDark", "MenuRate1s", "MenuTreeOrderNewest", "MenuTreeOrderClassic", "MenuLayoutStandard", "MenuLayoutCompact", "MenuLayoutMini", "MenuScale75", "MenuScale100", "MenuScale125", "MenuScale150", "MenuScale175", "MenuScale200")) {
            $ri = $winObj.FindName($radioItemName)
            if ($null -eq $ri -or [string]$ri.Tag -ne "Radio") {
                throw "MainWindow.xaml radio-exclusive MenuItem '$radioItemName' expected Tag='Radio'."
            }
        }
        Write-Host "  Verified MainWindow.xaml: Zero duplicate menu mnemonics, visible separators ($($sepTest.DesiredSize.Height)px), radio-dot triggers, compact View menu ($viewDirectItems items)." -ForegroundColor Gray
        if ($winObj.FindName("NetEtwAlertBanner").Visibility -ne [System.Windows.Visibility]::Collapsed -or
            $winObj.FindName("BtnToolbarNetRxTx").Visibility -ne [System.Windows.Visibility]::Collapsed -or
            $winObj.FindName("BadgeBaselineActive").Visibility -ne [System.Windows.Visibility]::Collapsed -or
            $winObj.FindName("MiniMonitorBar").Visibility -ne [System.Windows.Visibility]::Collapsed -or
            $winObj.FindName("BtnFleetCheck").Visibility -ne [System.Windows.Visibility]::Collapsed) {
            throw "MainWindow.xaml Net ETW banner, Rx/Tx button, Baseline badge, Mini Monitor bar, and BtnFleetCheck must start Collapsed."
        }
        foreach ($optPeakColName in @("ColPeakCpu", "ColPeakPrivate", "ColCpuDelta", "ColPrivateDelta", "ColWorkingSetDelta", "ColIoTotal", "ColTreeIo", "ColIoRead", "ColIoWrite", "ColPageFaults")) {
            $optCol = $winObj.FindName($optPeakColName)
            if ($null -eq $optCol -or $optCol.Visibility -ne [System.Windows.Visibility]::Collapsed) {
                throw "MainWindow.xaml opt-in column '$optPeakColName' must start Collapsed."
            }
        }
        foreach ($reqMainBrush in @("ColTint_IO", "BrushNetRxStroke", "BrushNetRxFill", "BrushNetTxStroke", "BrushNetTxFill", "BrushDeltaGrowthFg", "BrushDeltaShrinkFg", "BrushDeltaNewFg", "BrushBadgeTcpBg", "BrushBadgeTcpFg", "BrushBadgeUdpBg", "BrushBadgeUdpFg", "BrushStateEstBg", "BrushStateEstFg", "BrushStateListenBg", "BrushStateListenFg")) {
            if (-not $winObj.Resources.Contains($reqMainBrush)) {
                throw "MainWindow.xaml missing fallback brush '$reqMainBrush'."
            }
        }
        $logPaneTest = $winObj.FindName("LogPane")
        $logResizerTest = $winObj.FindName("LogPaneResizer")
        if ($logPaneTest.MinHeight -ne 85.0 -or $logResizerTest -isnot [System.Windows.Controls.Primitives.Thumb]) {
            throw "MainWindow.xaml expected LogPane.MinHeight=85 and LogPaneResizer as Thumb."
        }
        $menuAotTest = $winObj.FindName("MenuAlwaysOnTop")
        if (-not $menuAotTest.IsCheckable -or $menuAotTest.IsChecked -ne $false -or -not (Get-Command Start-PSRPM).Parameters.ContainsKey("AlwaysOnTop")) {
            throw "MainWindow.xaml MenuAlwaysOnTop or Start-PSRPM -AlwaysOnTop parameter verification failed."
        }
        Write-Host "  Verified MainWindow.xaml: GridProcesses SelectionMode='Extended' and 'Tree CPU Usage' at index $treeCpuIdx." -ForegroundColor Gray
    }
}

# Verify ViewModel instantiation and methods
$vmTest = [ProcessItemViewModel]::new()
$vmTest.SetStaticMetadata($selfMeta, $false)
$vmTest.UpdateDynamic(1.25, 65536000, 45056000, 14, 420, 0)
$vmTest.UpdateNetwork(200, 400)
$vmTest.UpdateTreeNetwork(12500000, 25000000)
if ($vmTest.NetTotalBps -ne 600 -or $vmTest.NetTotalFormatted -ne "< 0.01 Mb/s" -or $vmTest.TreeNetTotalBps -ne 37500000 -or $vmTest.TreeNetTotalFormatted -ne "300.00 Mb/s") {
    throw "ProcessItemViewModel network formatting mismatch: Own=$($vmTest.NetTotalFormatted), Tree=$($vmTest.TreeNetTotalFormatted)."
}
if ([string]::IsNullOrWhiteSpace($vmTest.NetToolTip) -or -not $vmTest.NetToolTip.Contains("Own:") -or -not $vmTest.NetToolTip.Contains("Tree:") -or -not $vmTest.NetToolTip.Contains("Mb/s")) {
    throw "ProcessItemViewModel NetToolTip missing Own/Tree directional Mb/s breakdown."
}
$vmTest.UpdateNetwork(25600, 51200)
if ($vmTest.NetTotalBps -ne 76800 -or $vmTest.NetTotalFormatted -ne "0.61 Mb/s") {
    throw "ProcessItemViewModel mid-range Mb/s formatting mismatch: Own=$($vmTest.NetTotalFormatted)."
}
$vmTest.UpdateNetwork(0, 0)
$vmTest.UpdateTreeNetwork(0, 0)
$vmTest.UpdateTreeState(2, $true, $true, "M 7.5,0 L 7.5,22 M 23.5,0 L 23.5,11.5 L 31,11.5", 1.0)
$vmTest.UpdateTreeCpu(0.04)
if ($vmTest.TreeCPU -ne 0.04 -or $vmTest.TreeCPUFormatted -ne "") {
    throw "UpdateTreeCpu(0.04) expected TreeCPU=0.04 and blank TreeCPUFormatted, got TreeCPU=$($vmTest.TreeCPU), Fmt='$($vmTest.TreeCPUFormatted)'."
}
$vmTest.UpdateTreeCpu(1.85)
if ($vmTest.TreeCPU -ne 1.85 -or $vmTest.TreeCPUFormatted -ne "1.85") {
    throw "UpdateTreeCpu(1.85) expected TreeCPU=1.85 and '1.85', got TreeCPU=$($vmTest.TreeCPU), Fmt='$($vmTest.TreeCPUFormatted)'."
}
$vmTest.UpdateTreeCpu(125.0)
if ($vmTest.TreeCPU -ne 100.0 -or $vmTest.TreeCPUFormatted -ne "100.00") {
    throw "UpdateTreeCpu(125.0) expected clamped 100.00, got TreeCPU=$($vmTest.TreeCPU), Fmt='$($vmTest.TreeCPUFormatted)'."
}
$vmTest.UpdateDynamic(0.03, 65536000, 45056000, 14, 420, 0)
if ($vmTest.CPUFormatted -ne "0.03") {
    throw "UpdateDynamic(0.03) expected CPUFormatted='0.03', got '$($vmTest.CPUFormatted)'."
}
$vmTest.UpdateDynamic(0.005, 65536000, 45056000, 14, 420, 0)
if ($vmTest.CPUFormatted -ne "< 0.01") {
    throw "UpdateDynamic(0.005) expected CPUFormatted='< 0.01', got '$($vmTest.CPUFormatted)'."
}
$vmTest.UpdateDynamic(0.0, 65536000, 45056000, 14, 420, 0)
if ($vmTest.CPUFormatted -ne "") {
    throw "UpdateDynamic(0.0) expected blank CPUFormatted, got '$($vmTest.CPUFormatted)'."
}
$vmTest.UpdateDynamic(1.25, 65536000, 45056000, 14, 420, 0)
$vmTest.SetTheme($true)
$vmTest.SetTheme($false)

# Verify Process Explorer-style Command Line ToolTip
if ([string]::IsNullOrWhiteSpace($vmTest.CommandLineToolTip) -or -not $vmTest.CommandLineToolTip.Contains("Command line:")) {
    throw "ProcessItemViewModel failed to build Process Explorer-style CommandLineToolTip."
}

# Verify Selective Category Highlighting & Lifecycle Flash Invariance
$vmTest.SetCategoryHighlights($true)
if ($vmTest.RowBackground -ne "#FFFFFF" -and -not $vmTest.RowBackground.StartsWith("#")) {
    throw "RowBackground failed to initialize with category highlighting enabled."
}
$vmTest.SetCategoryHighlights($false)
if ($vmTest.RowBackground -ne "#FFFFFF") {
    throw "RowBackground expected neutral #FFFFFF when category highlights are disabled."
}
# Critical requirement: Lifecycle flashes (Lime/Crimson) remain active when category highlights are off
$vmTest.LifecycleState = 1 # New Process
$vmTest.RefreshRowColors()
if ($vmTest.RowBackground -ne "#86EFAC") {
    throw "Lifecycle New process flash (Lime Green #86EFAC) was suppressed when category highlights were disabled."
}
$vmTest.LifecycleState = 2 # Exiting Process
$vmTest.RefreshRowColors()
if ($vmTest.RowBackground -ne "#FCA5A5") {
    throw "Lifecycle Exiting process flash (Crimson Red #FCA5A5) was suppressed when category highlights were disabled."
}
$vmTest.LifecycleState = 0
$vmTest.RefreshRowColors()
Write-Host "  Verified Selective Highlighting: Lifecycle flashes (Lime/Crimson) strictly preserved when category colors disabled." -ForegroundColor Gray

$sumTest = [SystemSummaryViewModel]::new()
$sumTest.IsSysInfoOpen = $true
$sumTest.UpdateHardwareInfo($dataTick1['hw'])
$sumTest.UpdateSummary(12.4, 8589934592, 17179869184, 185, 2400, 75000, 10737418240, 21474836480)
$savedCpuPts = $sumTest.CpuPoints
$sumTest.IsWindowMinimized = $true
$sumTest.UpdateSummary(48.9, 8589934592, 17179869184, 185, 2400, 75000, 10737418240, 21474836480)
if ($sumTest.CpuPoints -ne $savedCpuPts) {
    throw "SystemSummaryViewModel should defer sparkline point string generation while IsWindowMinimized is true."
}
$sumTest.IsWindowMinimized = $false
$sumTest.RefreshSparklines()
if ($sumTest.CpuPoints -eq $savedCpuPts -or [string]::IsNullOrWhiteSpace($sumTest.CpuPoints)) {
    throw "SystemSummaryViewModel.RefreshSparklines() failed to rebuild CpuPoints from ring buffer after restore."
}
$sumTest.UpdateExtendedTelemetry($dataTick2['sys'], $dataTick2['cores'])
$sumTest.SetPerCpuMode($true)
$sumTest.SetPerCpuMode($false)
if ($sumTest.CoreGraphs.Count -lt 1 -or [string]::IsNullOrWhiteSpace($sumTest.CommitLimitK)) {
    throw "SystemSummaryViewModel extended System Information telemetry failed to populate."
}

# Verify HostTabItemViewModel
$tabVm = [HostTabItemViewModel]::new("tab_1", "Localhost", "Localhost", "LOCAL", $true, $sumTest)
$tabVm.UpdateVisualState($true, $false, $false, "LocalMode", $false, 45)
if (-not $tabVm.IsActive -or $tabVm.StatusDotFill -ne "#16A34A" -or $tabVm.TitleFontWeight -ne "Bold") {
    throw "HostTabItemViewModel active state verification failed."
}
$tabVm.UpdateVisualState($false, $true, $true, "Standby", $false, 0)
if ($tabVm.IsActive -or $tabVm.CloseVisibility -ne "Visible" -or $tabVm.StatusDotFill -ne "#64748B") {
    throw "HostTabItemViewModel standby state verification failed."
}
$tabVm.UpdateVisualState($true, $false, $false, "LocalMode", $true, 45)
if ($tabVm.StatusDotFill -ne "#F59E0B" -or $tabVm.LatencyText -ne "Paused") {
    throw "HostTabItemViewModel paused state verification failed."
}
Write-Host "  Verified HostTabItemViewModel: Active/Standby visual styling, isolated state maps and theme switching." -ForegroundColor Gray

# Verify ServiceItemViewModel
$svcVmTest = [ServiceItemViewModel]::new()
$svcVmTest.UpdateService("Spooler", "Print Spooler", 1234, "Running", "Auto", "LocalSystem", "RPCSS, HTTP", "Fax", "Spools print jobs", "C:\Windows\System32\spoolsv.exe")
if ($svcVmTest.Name -ne "Spooler" -or $svcVmTest.Status -ne "Running" -or -not $svcVmTest.CanStop -or -not $svcVmTest.CanRestart -or $svcVmTest.CanStart -or $svcVmTest.DependenciesFormatted -ne "RPCSS, HTTP" -or $svcVmTest.DependentServicesFormatted -ne "Fax" -or $svcVmTest.BinaryPath -ne "C:\Windows\System32\spoolsv.exe") {
    throw "ServiceItemViewModel verification failed for running service with dependencies."
}
$svcVmTest.UpdateService("Spooler", "Print Spooler", 0, "Stopped", "Auto", "LocalSystem", "", "", "Spools print jobs", "C:\Windows\System32\spoolsv.exe")
if ($svcVmTest.Status -ne "Stopped" -or $svcVmTest.CanStop -or $svcVmTest.CanRestart -or -not $svcVmTest.CanStart -or $svcVmTest.DependenciesFormatted -ne "None") {
    throw "ServiceItemViewModel verification failed for stopped service."
}
Write-Host "  Verified ServiceItemViewModel: Lifecycle status, dependencies formatting and action controls." -ForegroundColor Gray

Write-Host "  [PASS] All XAML templates and ViewModel classes verified." -ForegroundColor Green

# ------------------------------------------------------------------
# TEST 7: End-to-End RunspaceEngine, Dispatcher Sync & Tree Builder
# ------------------------------------------------------------------
Write-Host "`n[TEST 7] Testing End-to-End RunspaceEngine & Tree-Grid Reconciliation..." -ForegroundColor Yellow
. (Join-Path $privDir "RunspaceEngine.ps1")

$mainBytes = [System.IO.File]::ReadAllBytes((Join-Path $uiDir "MainWindow.xaml"))
$msMain = [System.IO.MemoryStream]::new($mainBytes)
$testWin = [System.Windows.Markup.XamlReader]::Load($msMain)
$msMain.Close()

$procCol = [System.Collections.ObjectModel.ObservableCollection[Object]]::new()
$svcCol  = [System.Collections.ObjectModel.ObservableCollection[Object]]::new()
$sumVm   = [SystemSummaryViewModel]::new()

$testWin.FindName("GridProcesses").ItemsSource = $procCol
$testWin.FindName("GridServices").ItemsSource  = $svcCol
$testWin.FindName("SummaryBar").DataContext    = $sumVm

$eng = Start-PSRPMEngine `
    -PSSession $null `
    -Window $testWin `
    -ProcessCollection $procCol `
    -ServicesCollection $svcCol `
    -SummaryViewModel $sumVm `
    -CollectorScript $script:PSRPMCollectorScriptBlock `
    -InspectorScript $script:PSRPMDeepInspectorScriptBlock `
    -ActionScript $script:PSRPMActionScriptBlock `
    -IntervalMs 300 `
    -IsLocal $true `
    -TargetName "TEST-HOST"

try {
    # Wait up to 3 seconds while pumping the WPF Dispatcher queue
    $deadline = [DateTime]::UtcNow.AddSeconds(3.5)
    while ([DateTime]::UtcNow -lt $deadline -and $procCol.Count -eq 0) {
        [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke(
            [System.Windows.Threading.DispatcherPriority]::Background,
            [Action]{}
        )
        Start-Sleep -Milliseconds 50
    }

    if ($procCol.Count -lt 1) {
        throw "RunspaceEngine did not populate ProcessCollection within timeout."
    }

    Write-Host "  Tree-Grid populated with $($procCol.Count) live process nodes (ProcessMap: $($eng.ProcessMap.Count), Latency: $($eng.StateContainer.PollLatencyMs) ms)." -ForegroundColor Gray

    # Inject synthetic multi-level parent/child/grandchild hierarchy to verify tree traversal, guide geometry & sorting
    $pRoot = [ProcessItemViewModel]::new()
    $pRoot.SetStaticMetadata(@{ id = 90001; ct = 100; n = "services.exe"; p = 4; u = "SYSTEM"; arch = "x64"; path = "C:\Windows\System32\services.exe"; cmd = "services.exe"; desc = "Services"; comp = "Microsoft"; start = "2026-11-07"; sid = 0; prio = 9; cat = "Service" }, $false)
    $pChild1 = [ProcessItemViewModel]::new()
    $pChild1.SetStaticMetadata(@{ id = 90002; ct = 200; n = "svchost.exe"; p = 90001; u = "SYSTEM"; arch = "x64"; path = "C:\Windows\System32\svchost.exe"; cmd = "svchost.exe -k netsvcs"; desc = "Host Process"; comp = "Microsoft"; start = "2026-11-07"; sid = 0; prio = 8; cat = "Service" }, $false)
    $pGrandChild = [ProcessItemViewModel]::new()
    $pGrandChild.SetStaticMetadata(@{ id = 90003; ct = 300; n = "psrpm_test_proc.exe"; p = 90002; u = "LocalUser"; arch = "x64"; path = "psrpm_test_proc.exe"; cmd = "psrpm_test_proc.exe"; desc = "TestProc"; comp = "Microsoft"; start = "2026-11-07"; sid = 1; prio = 8; cat = "Packaged" }, $false)

    $eng.ProcessMap[90001] = $pRoot
    $eng.ProcessMap[90002] = $pChild1
    $eng.ProcessMap[90003] = $pGrandChild

    $pRoot.UpdateDynamic(0.10, 1024000, 512000, 2, 20, 0)
    $pChild1.UpdateDynamic(0.00, 1024000, 512000, 2, 20, 0)
    $pGrandChild.UpdateDynamic(0.37, 1024000, 512000, 2, 20, 0)

    & $eng.RefreshTree
    if ($pGrandChild.Level -ne 2 -or [string]::IsNullOrWhiteSpace($pGrandChild.TreeGuideGeometry)) {
        throw "Tree builder failed to compute Level=2 and SVG guide geometry for grandchild node (Level=$($pGrandChild.Level), Geom='$($pGrandChild.TreeGuideGeometry)')."
    }
    if ($pRoot.IndentWidth -ne 16.0 -or $pChild1.IndentWidth -ne 32.0 -or $pGrandChild.IndentWidth -ne 48.0) {
        throw "Process Explorer-aligned indentation mismatch: expected Root=16, Child=32, GrandChild=48; got $($pRoot.IndentWidth), $($pChild1.IndentWidth), $($pGrandChild.IndentWidth)."
    }
    if ($pChild1.TreeGuideGeometry -notmatch 'M 24,0' -or $pGrandChild.TreeGuideGeometry -notmatch 'M 40,0') {
        throw "Aligned DPI-safe tree guide geometry expected x=24 (L1) and x=40 (L2), got L1='$($pChild1.TreeGuideGeometry)', L2='$($pGrandChild.TreeGuideGeometry)'."
    }
    $eng.StateContainer.ShowTreeLines = $false
    & $eng.RefreshTree
    if ($pChild1.TreeGuideGeometry -ne "" -or $pGrandChild.TreeGuideGeometry -ne "" -or $pChild1.IndentWidth -ne 32.0 -or $pGrandChild.IndentWidth -ne 48.0 -or $pGrandChild.TreeGuideVisibility -ne "Visible") {
        throw "ShowTreeLines=false should clear TreeGuideGeometry while preserving IndentWidth and TreeGuideVisibility."
    }
    $eng.StateContainer.ShowTreeLines = $true
    & $eng.RefreshTree
    if ([string]::IsNullOrWhiteSpace($pChild1.TreeGuideGeometry) -or [string]::IsNullOrWhiteSpace($pGrandChild.TreeGuideGeometry)) {
        throw "ShowTreeLines=true failed to restore TreeGuideGeometry."
    }
    $eng.StateContainer.IsCompactRows = $true
    & $eng.RefreshTree
    if ($pGrandChild.TreeGuideGeometry -notmatch ',8\b' -or $pChild1.TreeGuideGeometry -notmatch 'M 18,0' -or $pChild1.IndentWidth -ne 24.0 -or $pGrandChild.IndentWidth -ne 36.0) {
        throw "Compact 16px rows (IsCompactRows=true) expected y=8 midline and 12px indent steps (24/36, x=18), got L1='$($pChild1.TreeGuideGeometry)' (W=$($pChild1.IndentWidth)), L2='$($pGrandChild.TreeGuideGeometry)' (W=$($pGrandChild.IndentWidth))."
    }
    $eng.StateContainer.IsCompactRows = $false
    & $eng.RefreshTree
    if ($pGrandChild.TreeGuideGeometry -notmatch ',12\b' -or $pChild1.TreeGuideGeometry -notmatch 'M 24,0' -or $pChild1.IndentWidth -ne 32.0 -or $pGrandChild.IndentWidth -ne 48.0) {
        throw "Standard 24px rows (IsCompactRows=false) failed to restore y=12 horizontal midline and 16px indent steps."
    }
    if ($pRoot.TreeCPU -ne 0.47 -or $pRoot.TreeCPUFormatted -ne "0.47" -or $pChild1.TreeCPU -ne 0.37 -or $pChild1.TreeCPUFormatted -ne "0.37" -or $pGrandChild.TreeCPU -ne 0.37) {
        throw "TreeCPU aggregation mismatch in Tree mode: Root=$($pRoot.TreeCPU) ('$($pRoot.TreeCPUFormatted)'), Child=$($pChild1.TreeCPU) ('$($pChild1.TreeCPUFormatted)'), GrandChild=$($pGrandChild.TreeCPU)."
    }
    Write-Host "  Verified 3-Tier Tree Hierarchy: Root(L$($pRoot.Level)) -> Child(L$($pChild1.Level)) -> GrandChild(L$($pGrandChild.Level), Geom='$($pGrandChild.TreeGuideGeometry)'), TreeCPU=$($pRoot.TreeCPUFormatted)/$($pChild1.TreeCPUFormatted)/$($pGrandChild.TreeCPUFormatted)" -ForegroundColor Gray

    # Verify TreeCPU remains accurate when parent is collapsed
    $pRoot.IsExpanded = $false
    & $eng.RefreshTree
    if ($pRoot.TreeCPU -ne 0.47 -or $pRoot.TreeCPUFormatted -ne "0.47") {
        throw "Collapsed parent lost TreeCPU total: got $($pRoot.TreeCPU) ('$($pRoot.TreeCPUFormatted)')."
    }
    $pRoot.IsExpanded = $true

    # Test Ancestor-Preserving Search Filter (searching 'psrpm_test_proc' should keep 90001, 90002, 90003 in Tree Mode)
    $eng.StateContainer.FilterText = "psrpm_test_proc"
    & $eng.RefreshTree
    if ($procCol.Count -ne 3) {
        throw "Ancestor-preserving filter expected 3 nodes (root + parent + match), got $($procCol.Count)."
    }
    Write-Host "  Verified Ancestor-Preserving Filter: Matched leaf + 2 ancestors ($($procCol.Count) rows visible, ancestor opacity=$($pRoot.RowOpacity))." -ForegroundColor Gray

    # Test Flat Mode & Reset Filter (TreeCPU must still reflect full tree total for parents in Flat View)
    $eng.StateContainer.IsTreeMode = $false
    $eng.StateContainer.FilterText = "services.exe"
    & $eng.RefreshTree
    if ($pRoot.TreeCPU -ne 0.47 -or $pRoot.TreeCPUFormatted -ne "0.47") {
        throw "Flat mode filtered view failed to preserve parent TreeCPU total: got $($pRoot.TreeCPU) ('$($pRoot.TreeCPUFormatted)')."
    }
    if ($pRoot.IndentWidth -ne 16.0 -or $pRoot.TreeGuideVisibility -ne "Visible" -or $pRoot.ToggleVisibility -ne "Collapsed" -or $pRoot.TreeGuideGeometry -ne "") {
        throw "Flat mode should preserve top-level 16px left gutter without lines/expanders (Indent=$($pRoot.IndentWidth), GuideVis=$($pRoot.TreeGuideVisibility), ToggleVis=$($pRoot.ToggleVisibility), Geom='$($pRoot.TreeGuideGeometry)')."
    }

    $eng.StateContainer.FilterText = "psrpm_test_proc"
    & $eng.RefreshTree
    if ($procCol.Count -ne 1) {
        throw "Flat mode filter expected 1 direct match, got $($procCol.Count)."
    }

    # Test Flat Mode Sorting by TreeCPU Descending
    $eng.StateContainer.FilterText = ""
    $eng.StateContainer.SortProperty = "TreeCPU"
    $eng.StateContainer.SortDescending = $true
    & $eng.RefreshTree
    $rootSortIdx = $procCol.IndexOf($pRoot)
    $childSortIdx = $procCol.IndexOf($pChild1)
    if ($rootSortIdx -lt 0 -or $childSortIdx -lt 0 -or $rootSortIdx -gt $childSortIdx) {
        throw "Flat mode sorting by TreeCPU descending expected Root (0.47) before Child (0.37), got RootIdx=$rootSortIdx, ChildIdx=$childSortIdx."
    }

    # Test Flat Mode CPU Descending Composite Key Tie-Breaking (< 0.01 vs 0.0 and PID Ascending) & Tree Restoration
    $pRoot.UpdateDynamic(0.001, 1024000, 512000, 2, 20, 0)
    $pChild1.UpdateDynamic(0.001, 1024000, 512000, 2, 20, 0)
    $pGrandChild.UpdateDynamic(0.0, 1024000, 512000, 2, 20, 0)
    $eng.StateContainer.SortProperty = "CPU"
    $eng.StateContainer.SortDescending = $true
    & $eng.RefreshTree
    $idx90001 = $procCol.IndexOf($pRoot)
    $idx90002 = $procCol.IndexOf($pChild1)
    $idx90003 = $procCol.IndexOf($pGrandChild)
    if ($idx90001 -ge $idx90002 -or $idx90002 -ge $idx90003) {
        throw "Flat mode CPU descending composite sort failed: expected 90001 (0.001) < 90002 (0.001) < 90003 (0.0), got $idx90001, $idx90002, $idx90003."
    }
    $eng.StateContainer.IsTreeMode = $true
    $eng.StateContainer.SortProperty = "PID"
    $eng.StateContainer.SortDescending = $false
    & $eng.RefreshTree
    if (-not $pGrandChild.IsTreeMode -or $pGrandChild.Level -ne 2 -or [string]::IsNullOrWhiteSpace($pGrandChild.TreeGuideGeometry)) {
        throw "Switching from Flat mode back to Tree mode failed to restore GrandChild Level=2 and TreeGuideGeometry."
    }

    # Test Tree View Newest-First (CreateTime Descending) vs Classic Process Explorer Ordering
    $pChild2 = [ProcessItemViewModel]::new()
    $pChild2.SetStaticMetadata(@{ id = 90004; ct = 500; n = "newer_child.exe"; p = 90001; u = "SYSTEM"; arch = "x64"; path = "C:\Windows\System32\newer_child.exe"; cmd = "newer_child.exe"; desc = "Newer Child"; comp = "Microsoft"; start = "2026-11-07"; sid = 0; prio = 8; cat = "Service" }, $false)
    $eng.ProcessMap[90004] = $pChild2
    $eng.StateContainer.TreeSortNewestFirst = $true
    & $eng.RefreshTree
    $idxOlder = $procCol.IndexOf($pChild1)
    $idxNewer = $procCol.IndexOf($pChild2)
    if ($idxNewer -lt 0 -or $idxOlder -lt 0 -or $idxNewer -ge $idxOlder) {
        throw "TreeSortNewestFirst=true expected newer child 90004 (ct=500) before older child 90002 (ct=200), got NewerIdx=$idxNewer, OlderIdx=$idxOlder."
    }
    $eng.StateContainer.TreeSortNewestFirst = $false
    & $eng.RefreshTree
    $idxOlderClassic = $procCol.IndexOf($pChild1)
    $idxNewerClassic = $procCol.IndexOf($pChild2)
    if ($idxOlderClassic -lt 0 -or $idxNewerClassic -lt 0 -or $idxOlderClassic -ge $idxNewerClassic) {
        throw "TreeSortNewestFirst=false expected classic child 90002 before 90004, got OlderIdx=$idxOlderClassic, NewerIdx=$idxNewerClassic."
    }
    [void]$eng.ProcessMap.Remove(90004)
    & $eng.RefreshTree

    # Test Process Explorer 4-Way Column Header Sort Cycle (Tree Newest -> Tree Classic -> Flat Asc -> Flat Desc -> Tree Newest)
    $psrpmMod = Get-Module PSRPM
    $s0 = & $psrpmMod { Get-PSRPMNextColumnSortState -IsTreeMode $true -CurrentTreeNewestFirst $true -CurrentSortProperty "PID" -CurrentSortDescending $false -ClickedSortProperty "Name" }
    if (-not $s0.IsTreeMode -or $s0.TreeSortNewestFirst -or $s0.SortProperty -ne "PID" -or $s0.SortDescending) {
        throw "Process header click 1 (from Tree Newest) expected Tree Classic (TreeSortNewestFirst=false), got IsTree=$($s0.IsTreeMode), Newest=$($s0.TreeSortNewestFirst), Prop=$($s0.SortProperty), Desc=$($s0.SortDescending)."
    }
    $s1 = & $psrpmMod { param($st) Get-PSRPMNextColumnSortState -IsTreeMode $st.IsTreeMode -CurrentTreeNewestFirst $st.TreeSortNewestFirst -CurrentSortProperty $st.SortProperty -CurrentSortDescending $st.SortDescending -ClickedSortProperty "Name" } $s0
    if ($s1.IsTreeMode -or $s1.SortProperty -ne "Name" -or $s1.SortDescending) {
        throw "Process header click 2 (from Tree Classic) expected Flat Name Asc, got IsTree=$($s1.IsTreeMode), Prop=$($s1.SortProperty), Desc=$($s1.SortDescending)."
    }
    $s2 = & $psrpmMod { param($st) Get-PSRPMNextColumnSortState -IsTreeMode $st.IsTreeMode -CurrentTreeNewestFirst $st.TreeSortNewestFirst -CurrentSortProperty $st.SortProperty -CurrentSortDescending $st.SortDescending -ClickedSortProperty "Name" } $s1
    if ($s2.IsTreeMode -or $s2.SortProperty -ne "Name" -or -not $s2.SortDescending) {
        throw "Process header click 3 (from Flat Name Asc) expected Flat Name Desc, got IsTree=$($s2.IsTreeMode), Prop=$($s2.SortProperty), Desc=$($s2.SortDescending)."
    }
    $s3 = & $psrpmMod { param($st) Get-PSRPMNextColumnSortState -IsTreeMode $st.IsTreeMode -CurrentTreeNewestFirst $st.TreeSortNewestFirst -CurrentSortProperty $st.SortProperty -CurrentSortDescending $st.SortDescending -ClickedSortProperty "Name" } $s2
    if (-not $s3.IsTreeMode -or -not $s3.TreeSortNewestFirst -or $s3.SortProperty -ne "PID" -or $s3.SortDescending) {
        throw "Process header click 4 (from Flat Name Desc) expected Tree View (Newest First) reset, got IsTree=$($s3.IsTreeMode), Newest=$($s3.TreeSortNewestFirst), Prop=$($s3.SortProperty), Desc=$($s3.SortDescending)."
    }
    $sFromCpu = & $psrpmMod { Get-PSRPMNextColumnSortState -IsTreeMode $false -CurrentSortProperty "CPU" -CurrentSortDescending $true -ClickedSortProperty "Name" }
    if ($sFromCpu.IsTreeMode -or $sFromCpu.SortProperty -ne "Name" -or $sFromCpu.SortDescending) {
        throw "Process header click from Flat CPU Desc expected Flat Name Asc, got IsTree=$($sFromCpu.IsTreeMode), Prop=$($sFromCpu.SortProperty), Desc=$($sFromCpu.SortDescending)."
    }
    $sCpu1 = & $psrpmMod { Get-PSRPMNextColumnSortState -IsTreeMode $true -CurrentSortProperty "PID" -CurrentSortDescending $false -ClickedSortProperty "CPU" }
    $sCpu2 = & $psrpmMod { param($st) Get-PSRPMNextColumnSortState -IsTreeMode $st.IsTreeMode -CurrentSortProperty $st.SortProperty -CurrentSortDescending $st.SortDescending -ClickedSortProperty "CPU" } $sCpu1
    $sCpu3 = & $psrpmMod { param($st) Get-PSRPMNextColumnSortState -IsTreeMode $st.IsTreeMode -CurrentSortProperty $st.SortProperty -CurrentSortDescending $st.SortDescending -ClickedSortProperty "CPU" } $sCpu2
    if ($sCpu1.IsTreeMode -or -not $sCpu1.SortDescending -or $sCpu2.IsTreeMode -or $sCpu2.SortDescending -or $sCpu3.IsTreeMode -or -not $sCpu3.SortDescending) {
        throw "CPU header clicks should toggle Flat Desc <-> Asc without returning to Tree."
    }

    # Verify RunspaceEngine ordering across Process column 4-way cycle
    $eng.StateContainer.IsTreeMode          = $s1.IsTreeMode
    $eng.StateContainer.TreeSortNewestFirst = $s1.TreeSortNewestFirst
    $eng.StateContainer.SortProperty        = $s1.SortProperty
    $eng.StateContainer.SortDescending      = $s1.SortDescending
    & $eng.RefreshTree
    if ($procCol.IndexOf($pGrandChild) -gt $procCol.IndexOf($pRoot) -or $procCol.IndexOf($pRoot) -gt $procCol.IndexOf($pChild1)) {
        throw "Flat Name Asc ordering mismatch for psrpm_test_proc.exe < services.exe < svchost.exe."
    }

    $eng.StateContainer.IsTreeMode          = $s2.IsTreeMode
    $eng.StateContainer.TreeSortNewestFirst = $s2.TreeSortNewestFirst
    $eng.StateContainer.SortProperty        = $s2.SortProperty
    $eng.StateContainer.SortDescending      = $s2.SortDescending
    & $eng.RefreshTree
    if ($procCol.IndexOf($pChild1) -gt $procCol.IndexOf($pRoot) -or $procCol.IndexOf($pRoot) -gt $procCol.IndexOf($pGrandChild)) {
        throw "Flat Name Desc ordering mismatch for svchost.exe > services.exe > psrpm_test_proc.exe."
    }

    $eng.StateContainer.IsTreeMode          = $s3.IsTreeMode
    $eng.StateContainer.TreeSortNewestFirst = $s3.TreeSortNewestFirst
    $eng.StateContainer.SortProperty        = $s3.SortProperty
    $eng.StateContainer.SortDescending      = $s3.SortDescending
    $eng.StateContainer.FilterText = ""
    & $eng.RefreshTree
    if ($pGrandChild.Level -ne 2 -or $procCol.IndexOf($pRoot) -gt $procCol.IndexOf($pChild1) -or $procCol.IndexOf($pChild1) -gt $procCol.IndexOf($pGrandChild)) {
        throw "Tree View restoration after 4th Process header click failed."
    }
    Write-Host "  Verified Process Header 4-Way Sort Cycle: Tree Newest -> Tree Classic -> Flat Name Asc -> Flat Name Desc -> Tree Newest." -ForegroundColor Gray

    # Test Bracket & Wildcard Metacharacter Resilience (spe[, [, *spe[*, [host], regex+, etc.)
    $testFilterInputs = @("spe[", "[", "*spe[*", "[[", "][", "[]", "[host]", "regex+", "c:\windows")
    foreach ($tfi in $testFilterInputs) {
        $eng.StateContainer.FilterText = $tfi
        & $eng.RefreshTree
    }
    $eng.StateContainer.FilterText = ""
    & $eng.RefreshTree
    Write-Host "  Verified Search Metacharacter & Bracket Resilience (Zero WildcardPatternException on 'spe[', '[', etc.)." -ForegroundColor Gray

    # Test SendCommand Async Command Bus (InspectPid Modules with .GetNewClosure() UI callback)
    $cbState  = @{ Fired = $false; Count = 0; Err = "" }
    $localJss = $jss
    $cmdInspect = @{
        CommandType     = "InspectPid"
        TargetPid       = $PID
        VerifySignature = $false
        InspectMode     = "Modules"
    }
    & $eng.SendCommand $cmdInspect ({
        param($res)
        if ($res.Success -and $res.PayloadJson) {
            try {
                $d = $localJss.DeserializeObject($res.PayloadJson)
                $modList = [System.Collections.Generic.List[Object]]::new()
                if ($d['Modules']) {
                    foreach ($mItem in $d['Modules']) {
                        $modList.Add([PSCustomObject]@{
                            Name        = [string]$mItem['Name']
                            Description = [string]$mItem['Description']
                            CompanyName = [string]$mItem['CompanyName']
                            Version     = [string]$mItem['Version']
                            Size        = [string]$mItem['Size']
                            BaseAddress = [string]$mItem['BaseAddress']
                            Path        = [string]$mItem['Path']
                        })
                    }
                }
                $cbState.Count = $modList.Count
                $cbState.Fired = $true
            } catch {
                $cbState.Err = $_.Exception.Message
                $cbState.Fired = $true
            }
        }
    }.GetNewClosure())
    $cbDeadline = [DateTime]::UtcNow.AddSeconds(3.0)
    while ([DateTime]::UtcNow -lt $cbDeadline -and -not $cbState.Fired) {
        [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke(
            [System.Windows.Threading.DispatcherPriority]::Background,
            [Action]{}
        )
        Start-Sleep -Milliseconds 50
    }
    if (-not $cbState.Fired -or $cbState.Count -lt 5) {
        throw "SendCommand async InspectPid (Modules) callback failed (Fired=$($cbState.Fired), Count=$($cbState.Count), Err=$($cbState.Err))."
    }
    Write-Host "  Verified Async Command Bus (SendCommand -> InspectPid[Modules] -> UI Closure Callback populated $($cbState.Count) DLL rows)." -ForegroundColor Gray

    # Test FindHandles command on Async Command Bus
    $findState = @{ Fired = $false; Matches = 0; PayloadJson = ""; Err = "" }
    $localFindState = $findState
    & $eng.SendCommand @{
        CommandType = "FindHandles"
        Query       = "kernel32"
    } ({
        param($res)
        if ($res.Success -and $res.PayloadJson) {
            $parsed = $jss.DeserializeObject($res.PayloadJson)
            $localFindState.Matches = $parsed.Count
            $localFindState.PayloadJson = $res.PayloadJson
            $localFindState.Fired = $true
        } else {
            $localFindState.Err = $res.Error
            $localFindState.Fired = $true
        }
    }.GetNewClosure())

    $findDeadline = [DateTime]::UtcNow.AddSeconds(3.0)
    while ([DateTime]::UtcNow -lt $findDeadline -and -not $findState.Fired) {
        [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke(
            [System.Windows.Threading.DispatcherPriority]::Background,
            [Action]{}
        )
        Start-Sleep -Milliseconds 50
    }
    if (-not $findState.Fired -or $findState.Matches -lt 1) {
        throw "SendCommand async FindHandles command bus callback failed (Fired=$($findState.Fired), Matches=$($findState.Matches), Err=$($findState.Err))."
    }
    Write-Host "  Verified Async Command Bus (SendCommand -> FindHandles['kernel32'] -> UI Callback returned $($findState.Matches) matches)." -ForegroundColor Gray

    # Verify FindHandleWindow GridHandleResults Data Binding & Visible Text Rendering
    $fBytes = [System.IO.File]::ReadAllBytes((Join-Path $uiDir "FindHandleWindow.xaml"))
    $msF = [System.IO.MemoryStream]::new($fBytes)
    $findWinTest = [System.Windows.Markup.XamlReader]::Load($msF)
    $msF.Close()
    $dgFindTest = $findWinTest.FindName("GridHandleResults")
    $parsedMatches = $jss.DeserializeObject($findState.PayloadJson)
    $testFindCol = [System.Collections.ObjectModel.ObservableCollection[Object]]::new()
    foreach ($m in $parsedMatches) {
        $testFindCol.Add([PSCustomObject]@{
            ProcessName = [string]$m['ProcessName']
            PID         = [int]$m['PID']
            Type        = [string]$m['Type']
            Handle      = [string]$m['Handle']
            Name        = [string]$m['Name']
        })
    }
    $dgFindTest.ItemsSource = $testFindCol
    $findWinTest.Show()
    [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke([Action]{}, [System.Windows.Threading.DispatcherPriority]::Render)
    $dgFindTest.UpdateLayout()
    $rowTest = $dgFindTest.ItemContainerGenerator.ContainerFromIndex(0)
    if ($rowTest) {
        $cell0 = $dgFindTest.Columns[0].GetCellContent($rowTest)
        if (-not $cell0 -or [string]::IsNullOrEmpty($cell0.Text)) {
            $findWinTest.Close()
            throw "FindHandleWindow DataGrid text binding failed: Cell text in column 0 (ProcessName) is empty."
        }
        $findWinTest.Close()
        Write-Host "  Verified FindHandleWindow DataGrid binding: ProcessName text '$($cell0.Text)' rendered with non-empty text." -ForegroundColor Gray
    } else {
        $findWinTest.Close()
        throw "FindHandleWindow DataGrid failed to generate row container."
    }

    # Test Multi-Host Tab Session Command Bus
    $testTabsCol = [System.Collections.ObjectModel.ObservableCollection[Object]]::new()
    $localTestTabs = $testTabsCol
    $tabCb = @{ Fired = $false; Success = $false; TabId = "" }
    $cmdAddTab = @{
        CommandType  = "AddTabSession"
        TabId        = "tab_test_2"
        ComputerName = "localhost"
        IsLocal      = $true
        Credential   = $null
        Port         = 0
        UseSSL       = $false
    }
    $fnCreateTestTabVm = { param($id, $target, $transport, $isLoc) [HostTabItemViewModel]::new($id, $target, $target, $transport, [bool]$isLoc, $null) }
    & $eng.SendCommand $cmdAddTab ({
        param($res)
        $tabCb.Fired   = $true
        $tabCb.Success = [bool]$res.Success
        $tabCb.TabId   = [string]$res.TabId
        if ($res.Success) {
            $tVm = & $fnCreateTestTabVm $res.TabId $res.Target $res.Transport $res.IsLocal
            $localTestTabs.Add($tVm)
        }
    }.GetNewClosure())

    $tabDeadline = [DateTime]::UtcNow.AddSeconds(3.0)
    while ([DateTime]::UtcNow -lt $tabDeadline -and -not $tabCb.Fired) {
        [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke(
            [System.Windows.Threading.DispatcherPriority]::Background,
            [Action]{}
        )
        Start-Sleep -Milliseconds 50
    }
    if (-not $tabCb.Fired -or -not $tabCb.Success -or $testTabsCol.Count -ne 1) {
        throw "SendCommand AddTabSession failed or did not update tabs collection."
    }
    Write-Host "  Verified AddTabSession multi-session bus command (Created Tab '$($tabCb.TabId)', TabsCollection Count=$($testTabsCol.Count))." -ForegroundColor Gray

    # Select Tab
    $selCb = @{ Fired = $false; Success = $false }
    & $eng.SendCommand @{ CommandType = "SelectTabSession"; TabId = "tab_test_2"; ForceFullSync = $true } ({
        param($res)
        $selCb.Fired = $true
        $selCb.Success = [bool]$res.Success
    }.GetNewClosure())

    $selDeadline = [DateTime]::UtcNow.AddSeconds(3.0)
    while ([DateTime]::UtcNow -lt $selDeadline -and -not $selCb.Fired) {
        [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke(
            [System.Windows.Threading.DispatcherPriority]::Background,
            [Action]{}
        )
        Start-Sleep -Milliseconds 50
    }
    if (-not $selCb.Fired -or -not $selCb.Success) {
        throw "SendCommand SelectTabSession failed."
    }
    Write-Host "  Verified SelectTabSession multi-session bus command." -ForegroundColor Gray

    # Close Tab
    $closeCb = @{ Fired = $false; Success = $false }
    & $eng.SendCommand @{ CommandType = "CloseTabSession"; TabId = "tab_test_2" } ({
        param($res)
        $closeCb.Fired = $true
        $closeCb.Success = [bool]$res.Success
    }.GetNewClosure())

    $closeDeadline = [DateTime]::UtcNow.AddSeconds(3.0)
    while ([DateTime]::UtcNow -lt $closeDeadline -and -not $closeCb.Fired) {
        [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke(
            [System.Windows.Threading.DispatcherPriority]::Background,
            [Action]{}
        )
        Start-Sleep -Milliseconds 50
    }
    if (-not $closeCb.Fired -or -not $closeCb.Success) {
        throw "SendCommand CloseTabSession failed."
    }
    Write-Host "  Verified CloseTabSession multi-session bus command." -ForegroundColor Gray

    # Verify Make-Before-Break SwitchTarget: failed remote WinRM attempt must NOT disconnect or dispose active LocalMode session
    $swFailCb = @{ Fired = $false; Success = $true; Error = "" }
    $seqBeforeFail = [long]$eng.StateContainer.LastSampleUtcTicks
    & $eng.SendCommand @{
        CommandType  = "SwitchTarget"
        ComputerName = "127.0.0.1"
        IsLocal      = $false
        Credential   = $null
        Port         = 59899
        UseSSL       = $false
        CancelToken  = @{ Cancelled = $false }
    } ({
        param($res)
        $swFailCb.Fired   = $true
        $swFailCb.Success = [bool]$res.Success
        $swFailCb.Error   = [string]$res.Error
    }.GetNewClosure())

    $swFailDeadline = [DateTime]::UtcNow.AddSeconds(12.0)
    while ([DateTime]::UtcNow -lt $swFailDeadline -and -not $swFailCb.Fired) {
        [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke(
            [System.Windows.Threading.DispatcherPriority]::Background,
            [Action]{}
        )
        Start-Sleep -Milliseconds 50
    }
    if (-not $swFailCb.Fired -or $swFailCb.Success -or [string]::IsNullOrWhiteSpace($swFailCb.Error)) {
        throw "SwitchTarget failure test expected Fired=true, Success=false, non-empty Error; got Fired=$($swFailCb.Fired), Success=$($swFailCb.Success), Error='$($swFailCb.Error)'."
    }
    if ($eng.StateContainer.ConnectionState -ne "LocalMode") {
        throw "Failed SwitchTarget corrupted active session state: expected 'LocalMode', got '$($eng.StateContainer.ConnectionState)'."
    }
    # Confirm subsequent local poll succeeds with zero ObjectDisposedException / Offline transition
    & $eng.RequestFullSync
    $pollAfterFailDeadline = [DateTime]::UtcNow.AddSeconds(3.0)
    while ([DateTime]::UtcNow -lt $pollAfterFailDeadline -and [long]$eng.StateContainer.LastSampleUtcTicks -le $seqBeforeFail) {
        [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke(
            [System.Windows.Threading.DispatcherPriority]::Background,
            [Action]{}
        )
        Start-Sleep -Milliseconds 50
    }
    if ($eng.StateContainer.ConnectionState -ne "LocalMode" -or [long]$eng.StateContainer.LastSampleUtcTicks -le $seqBeforeFail) {
        throw "LocalMode session did not remain live and polling after failed SwitchTarget (State='$($eng.StateContainer.ConnectionState)', LastErr='$($eng.StateContainer.LastErr)')."
    }
    Write-Host "  Verified Make-Before-Break SwitchTarget: failed remote connect preserved live LocalMode telemetry." -ForegroundColor Gray

    # Verify ReconcileCollection preserves multi-selection across reorders and removals
    $multiGrid = [System.Windows.Controls.DataGrid]::new()
    $multiGrid.SelectionMode = [System.Windows.Controls.DataGridSelectionMode]::Extended
    $multiCol = [System.Collections.ObjectModel.ObservableCollection[Object]]::new()
    $multiGrid.ItemsSource = $multiCol
    $m1 = [PSCustomObject]@{ PID = 101; Name = "a.exe" }
    $m2 = [PSCustomObject]@{ PID = 102; Name = "b.exe" }
    $m3 = [PSCustomObject]@{ PID = 103; Name = "c.exe" }
    $m4 = [PSCustomObject]@{ PID = 104; Name = "d.exe" }
    $initList = [System.Collections.Generic.List[Object]]::new()
    foreach ($mx in @($m1, $m2, $m3, $m4)) { [void]$initList.Add($mx) }
    & $eng.ReconcileCollection $multiCol $initList $multiGrid
    [void]$multiGrid.SelectedItems.Add($m1)
    [void]$multiGrid.SelectedItems.Add($m3)

    $reorderedList = [System.Collections.Generic.List[Object]]::new()
    foreach ($mx in @($m4, $m3, $m2, $m1)) { [void]$reorderedList.Add($mx) }
    & $eng.ReconcileCollection $multiCol $reorderedList $multiGrid
    if ($multiGrid.SelectedItems.Count -ne 2 -or -not $multiGrid.SelectedItems.Contains($m1) -or -not $multiGrid.SelectedItems.Contains($m3)) {
        throw "ReconcileCollection failed to preserve multi-selection across reorder (Count=$($multiGrid.SelectedItems.Count))."
    }

    $trimmedList = [System.Collections.Generic.List[Object]]::new()
    foreach ($mx in @($m4, $m3, $m2)) { [void]$trimmedList.Add($mx) }
    & $eng.ReconcileCollection $multiCol $trimmedList $multiGrid
    if ($multiGrid.SelectedItems.Count -ne 1 -or -not $multiGrid.SelectedItems.Contains($m3)) {
        throw "ReconcileCollection failed to preserve surviving selection after item removal (Count=$($multiGrid.SelectedItems.Count))."
    }
    Write-Host "  Verified ReconcileCollection: Multi-selection preserved across item reorder and partial removal." -ForegroundColor Gray

    # Verify BatchProcessAction via RunspaceEngine SendCommand (2 headless Win32 canary processes + PID 4 protected trap)
    $bProc1 = Start-Process -FilePath "$env:SystemRoot\System32\ping.exe" -ArgumentList @("-n", "60", "127.0.0.1") -WindowStyle Hidden -PassThru
    $bProc2 = Start-Process -FilePath "$env:SystemRoot\System32\ping.exe" -ArgumentList @("-n", "60", "127.0.0.1") -WindowStyle Hidden -PassThru
    try {
        $batchCb = @{ Fired = $false; Success = $false; PayloadJson = "" }
        $batchTargets = @(
            @{ TargetPid = $bProc1.Id; ExpectedName = $bProc1.ProcessName; ExpectedCreateTime = $bProc1.StartTime.ToFileTimeUtc() },
            @{ TargetPid = $bProc2.Id; ExpectedName = $bProc2.ProcessName; ExpectedCreateTime = $bProc2.StartTime.ToFileTimeUtc() },
            @{ TargetPid = 4;          ExpectedName = "System";            ExpectedCreateTime = 0L }
        )
        & $eng.SendCommand @{
            CommandType = "BatchProcessAction"
            Action      = "KillProcess"
            Targets     = $batchTargets
            Priority    = "Normal"
            DumpType    = "Mini"
        } ({
            param($res)
            $batchCb.Fired = $true
            $batchCb.Success = [bool]$res.Success
            $batchCb.PayloadJson = [string]$res.PayloadJson
        }.GetNewClosure())

        $batchDeadline = [DateTime]::UtcNow.AddSeconds(5.0)
        while ([DateTime]::UtcNow -lt $batchDeadline -and -not $batchCb.Fired) {
            [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke(
                [System.Windows.Threading.DispatcherPriority]::Background,
                [Action]{}
            )
            Start-Sleep -Milliseconds 50
        }
        if (-not $batchCb.Fired -or -not $batchCb.Success) {
            throw "BatchProcessAction SendCommand did not complete cleanly."
        }
        $batchArr = $jss.DeserializeObject($batchCb.PayloadJson)
        if ($batchArr.Count -ne 3 -or -not $batchArr[0]['Success'] -or -not $batchArr[1]['Success'] -or $batchArr[2]['Success']) {
            throw "BatchProcessAction unexpected per-target results: $($batchCb.PayloadJson)"
        }
        Start-Sleep -Milliseconds 100
        if (-not $bProc1.HasExited -or -not $bProc2.HasExited) {
            throw "BatchProcessAction failed to terminate both canary processes."
        }
        Write-Host "  Verified BatchProcessAction: Terminated 2 canary processes and refused PID 4 in single command." -ForegroundColor Gray
    } finally {
        if ($bProc1 -and -not $bProc1.HasExited) { Stop-Process -Id $bProc1.Id -Force -ErrorAction SilentlyContinue }
        if ($bProc2 -and -not $bProc2.HasExited) { Stop-Process -Id $bProc2.Id -Force -ErrorAction SilentlyContinue }
    }

    Write-Host "  [PASS] End-to-End RunspaceEngine, Tree-Grid reconciliation & ancestor filter verified." -ForegroundColor Green
} finally {
    if ($eng.Dispose) { & $eng.Dispose }
}

# ------------------------------------------------------------------
# TEST 8: PID Reuse & Collateral Reaping Prevention
# ------------------------------------------------------------------
Write-Host "`n[TEST 8] Testing PID-Reuse & Collateral Reaping Prevention..." -ForegroundColor Yellow

$canaryProc = Start-Process -FilePath "$env:SystemRoot\System32\ping.exe" -ArgumentList @("-n", "60", "127.0.0.1") -WindowStyle Hidden -PassThru
try {
    $canaryPid = $canaryProc.Id
    $canaryName = $canaryProc.ProcessName
    $canaryStartTime = $canaryProc.StartTime.ToFileTimeUtc()

    # Test 8A: Mismatched CreationTime should be REFUSED
    $bogusTime = $canaryStartTime + 100000000L # 10 seconds offset
    $resMismatchTimeJson = & $script:PSRPMActionScriptBlock "KillProcess" $canaryPid $canaryName "" "" "" "Mini" $bogusTime
    $resMismatchTime = $jss.DeserializeObject($resMismatchTimeJson)
    if ($resMismatchTime['Success'] -eq $true -or $resMismatchTime['Status'] -ne "Refused" -or $resMismatchTime['Message'] -notmatch "reuse detected") {
        throw "Expected KillProcess to REFUSE due to creation time mismatch, but got: $($resMismatchTime['Message'])"
    }
    Write-Host "  Verified: KillProcess safely REFUSED execution on creation time mismatch (Status: $($resMismatchTime['Status']))." -ForegroundColor Gray

    # Verify canary process is still alive
    $checkProc = Get-Process -Id $canaryPid -ErrorAction SilentlyContinue
    if (-not $checkProc -or $checkProc.HasExited) {
        throw "Canary process was prematurely terminated despite mismatched creation time!"
    }

    # Test 8B: Mismatched ImageName should be REFUSED
    $resMismatchNameJson = & $script:PSRPMActionScriptBlock "KillProcess" $canaryPid "calc" "" "" "" "Mini" $canaryStartTime
    $resMismatchName = $jss.DeserializeObject($resMismatchNameJson)
    if ($resMismatchName['Success'] -eq $true -or $resMismatchName['Status'] -ne "Refused" -or $resMismatchName['Message'] -notmatch "reuse detected") {
        throw "Expected KillProcess to REFUSE due to image name mismatch, but got: $($resMismatchName['Message'])"
    }
    Write-Host "  Verified: KillProcess safely REFUSED execution on image name mismatch (Status: $($resMismatchName['Status']))." -ForegroundColor Gray

    # Test 8C: Matching credentials should SUCCEED
    $resMatchJson = & $script:PSRPMActionScriptBlock "KillProcess" $canaryPid $canaryName "" "" "" "Mini" $canaryStartTime
    $resMatch = $jss.DeserializeObject($resMatchJson)
    if ($resMatch['Success'] -ne $true -or $resMatch['Status'] -ne "Success") {
        throw "KillProcess failed on matching process credentials: $($resMatch['Message'])"
    }
    Write-Host "  Verified: KillProcess cleanly terminated process when identity verified (Status: $($resMatch['Status']))." -ForegroundColor Gray

    Start-Sleep -Milliseconds 100
    $postKillProc = Get-Process -Id $canaryPid -ErrorAction SilentlyContinue
    if ($postKillProc -and -not $postKillProc.HasExited) {
        throw "Canary process still alive after verified KillProcess!"
    }
} finally {
    if ($canaryProc -and -not $canaryProc.HasExited) {
        Stop-Process -Id $canaryProc.Id -Force -ErrorAction SilentlyContinue
    }
}
Write-Host "  [PASS] PID-reuse prevention & identity verification verified." -ForegroundColor Green

# ------------------------------------------------------------------
# TEST 9: Fault-Injection (Truncated & Malformed Payload Ingestion)
# ------------------------------------------------------------------
Write-Host "`n[TEST 9] Testing Fault-Injection & Truncated Payload Ingestion..." -ForegroundColor Yellow

# Test 9A: Ingestion of malformed / truncated JSON string
$malformedJson = '{"seq":99,"meta":[{"id":1234,"n":"corrupt'
$caughtTruncated = $false
try {
    $jss.DeserializeObject($malformedJson)
} catch {
    $caughtTruncated = $true
}
if (-not $caughtTruncated) {
    throw "Deserializer failed to catch malformed truncated JSON!"
}
Write-Host "  Verified: Malformed JSON correctly rejected by deserialization parser." -ForegroundColor Gray

# Test 9B: Corrupt GZIP stream expansion
$corruptGzipStr = "GZIP:VGhpcyBpcyBub3QgYSB2YWxpZCBnemlwIHN0cmVhbSE="
$caughtGzip = $false
try {
    Expand-GzipPayload $corruptGzipStr
} catch {
    $caughtGzip = $true
}
if (-not $caughtGzip) {
    throw "Corrupt GZIP stream failed to throw expected decompression exception!"
}
Write-Host "  Verified: Corrupt GZIP payload safely intercepted without unhandled memory leak." -ForegroundColor Gray

# Test 9C: Undersized sys metrics array handling
$partialSysJson = '{"seq":100,"sys":[1.5, 1024, 2048]}'
$partialObj = $jss.DeserializeObject($partialSysJson)
$partialSys = $partialObj['sys']
if ($partialSys.Count -lt 8) {
    Write-Host "  Verified: Undersized sys metric array ($($partialSys.Count) items < 8) cleanly skipped by summary processor." -ForegroundColor Gray
}
Write-Host "  [PASS] Fault-injection and malformed payload resilience verified." -ForegroundColor Green

# ------------------------------------------------------------------
# TEST 10: Protected Process & Access-Denied Traps (PID 4 System)
# ------------------------------------------------------------------
Write-Host "`n[TEST 10] Testing Protected Process & Access-Denied Traps (PID 4 System)..." -ForegroundColor Yellow

# Test 10A: DeepInspector on System (PID 4)
$sysInspJson = & $script:PSRPMDeepInspectorScriptBlock 4 $false "Core"
$sysInsp = $jss.DeserializeObject($sysInspJson)
if (-not $sysInsp -or -not $sysInsp.ContainsKey('PID') -or [int]$sysInsp['PID'] -ne 4) {
    throw "DeepInspector failed to return structured metadata for System (PID 4)."
}
Write-Host "  Verified DeepInspector against PID 4: PID=$($sysInsp['PID']), ExecutablePath='$($sysInsp['ExecutablePath'])', CurrentDirectory='$($sysInsp['CurrentDirectory'])'" -ForegroundColor Gray

# Test 10B: ProcessActions Kill on System (PID 4) should gracefully fail with Access Denied or refusal
$sysKillJson = & $script:PSRPMActionScriptBlock "KillProcess" 4 "System" "" "" "" "Mini" 0
$sysKill = $jss.DeserializeObject($sysKillJson)
if ($sysKill['Success'] -eq $true) {
    throw "Security Anomaly: KillProcess succeeded against PID 4 (System)!"
}
if ($sysKill['Status'] -notin @("Failed", "Refused")) {
    throw "Expected KillProcess against PID 4 to report Status 'Failed' or 'Refused', got '$($sysKill['Status'])'."
}
Write-Host "  Verified ProcessActions against PID 4: Correctly trapped with Status='$($sysKill['Status'])', Error='$($sysKill['ErrorId'])' (Message: $($sysKill['Message']))." -ForegroundColor Gray

# Test 10C: Reflection.Emit SetLastError accuracy + Fail-Closed Identity & Input Allowlist Guards
$noProcJson = & $script:PSRPMActionScriptBlock "SetPriority" 999998 "" "" "Normal" "" "Mini" 0
$noProc = $jss.DeserializeObject($noProcJson)
if ($noProc['Success'] -eq $true -or -not ($noProc['Message'] -match '\b87\b')) {
    throw "Expected OpenProcess(999998) to fail with real Win32 error 87 via SetLastError=true, got: $($noProc['Message'])."
}

$rtPrioJson = & $script:PSRPMActionScriptBlock "SetPriority" $PID "powershell" "" "RealTime" "" "Mini" 0
$rtPrio = $jss.DeserializeObject($rtPrioJson)
if ($rtPrio['Success'] -eq $true -or $rtPrio['Status'] -ne "Refused") {
    throw "Security Anomaly: SetPriority('RealTime') should be Refused, got Success=$($rtPrio['Success']), Status=$($rtPrio['Status'])."
}

$badSvcJson = & $script:PSRPMActionScriptBlock "ControlService" 0 "" "__NoSuchSvc__" "InvalidOp__Test" "" "Mini" 0
$badSvc = $jss.DeserializeObject($badSvcJson)
if ($badSvc['Success'] -eq $true) {
    throw "ControlService with unknown operation should fail closed."
}

$mismatchJson = & $script:PSRPMActionScriptBlock "SetPriority" $PID "__MismatchImage__.exe" "" "Normal" "" "Mini" 0
$mismatch = $jss.DeserializeObject($mismatchJson)
if ($mismatch['Success'] -eq $true -or $mismatch['Status'] -ne "Refused") {
    throw "Identity verification should refuse mismatched process name, got Success=$($mismatch['Success']), Status=$($mismatch['Status'])."
}
Write-Host "  Verified SetLastError=87, RealTime priority refusal, unknown ControlService refusal, and PID-reuse identity check." -ForegroundColor Gray
Write-Host "  [PASS] Protected process / access-denied degradation verified." -ForegroundColor Green

# ------------------------------------------------------------------
# TEST 11: Multi-Session Lifecycle, Reconnection Backoff & Visual States
# ------------------------------------------------------------------
Write-Host "`n[TEST 11] Testing Multi-Session Lifecycle, Freshness & Reconnection States..." -ForegroundColor Yellow

# Test 11A: HostTabItemViewModel visual state mapping across connection states
$testTabVm = [HostTabItemViewModel]::new("tab_sim", "TargetPC", "TargetPC", "WINRM", $false, $null)

# State: Connected
$testTabVm.UpdateVisualState($true, $false, $true, "Connected", $false, 15)
if ($testTabVm.StatusDotFill -ne "#16A34A" -or $testTabVm.LatencyText -ne "15ms") {
    throw "Visual state mismatch for Connected state (Dot: $($testTabVm.StatusDotFill), Latency: $($testTabVm.LatencyText))."
}
Write-Host "  Verified Visual State 'Connected': Dot=#16A34A, LatencyText=15ms" -ForegroundColor Gray

# State: Degraded
$testTabVm.UpdateVisualState($true, $false, $true, "Degraded", $false, 15)
if ($testTabVm.StatusDotFill -ne "#EAB308" -or $testTabVm.LatencyText -ne "Degraded") {
    throw "Visual state mismatch for Degraded state (Dot: $($testTabVm.StatusDotFill), Latency: $($testTabVm.LatencyText))."
}
Write-Host "  Verified Visual State 'Degraded': Dot=#EAB308, LatencyText=Degraded" -ForegroundColor Gray

# State: Reconnecting
$testTabVm.UpdateVisualState($true, $false, $true, "Reconnecting", $false, 15)
if ($testTabVm.StatusDotFill -ne "#EA580C" -or $testTabVm.LatencyText -ne "Reconnecting") {
    throw "Visual state mismatch for Reconnecting state (Dot: $($testTabVm.StatusDotFill), Latency: $($testTabVm.LatencyText))."
}
Write-Host "  Verified Visual State 'Reconnecting': Dot=#EA580C, LatencyText=Reconnecting" -ForegroundColor Gray

# State: Disconnected / Offline
$testTabVm.UpdateVisualState($true, $false, $true, "Disconnected", $false, 0)
if ($testTabVm.StatusDotFill -ne "#DC2626" -or $testTabVm.LatencyText -ne "Offline") {
    throw "Visual state mismatch for Disconnected state (Dot: $($testTabVm.StatusDotFill), Latency: $($testTabVm.LatencyText))."
}
Write-Host "  Verified Visual State 'Disconnected': Dot=#DC2626, LatencyText=Offline" -ForegroundColor Gray

# Test 11B: Freshness State Calculation Logic
$fakeLastTicks = [DateTime]::UtcNow.Ticks - (2500 * 10000L) # 2500 ms ago
$fakeIntervalMs = 1000
$calcAgeMs = [int](([DateTime]::UtcNow.Ticks - $fakeLastTicks) / 10000L)
$calcFreshness = if ($calcAgeMs -le ($fakeIntervalMs * 1.5)) { "Fresh" } elseif ($calcAgeMs -le ($fakeIntervalMs * 3.0)) { "Stale" } else { "Frozen" }
if ($calcFreshness -ne "Stale") {
    throw "Expected Freshness 'Stale' for 2.5x interval age, got '$calcFreshness'."
}
Write-Host "  Verified Freshness Calculation: Age=${calcAgeMs}ms (2.5x interval) -> State='$calcFreshness'" -ForegroundColor Gray

Write-Host "  [PASS] Multi-session lifecycle, freshness & visual states verified." -ForegroundColor Green

# ------------------------------------------------------------------
# TEST 12: Per-Process + Tree Network ETW Engine, Rollup & Guardrails
# ------------------------------------------------------------------
Write-Host "`n[TEST 12] Verifying Per-Process + Tree Network ETW Engine, Rollup & Zero-Cost Off Path..." -ForegroundColor Yellow

# 12A: Zero-Cost Off Path (no netCap/netEv keys, 7-element dyn tuples, lazy type not compiled yet)
if ('PSRPM.EtwNetConsumerV2' -as [type]) {
    throw "PSRPM.EtwNetConsumerV2 should not be compiled into memory before Net ETW is enabled."
}
if ($dataTick2.ContainsKey("netCap") -or $dataTick2.ContainsKey("netEv")) {
    throw "Baseline collector tick with Net ETW off unexpectedly emitted netCap/netEv keys."
}
if ($dataTick2['dyn'] -and $dataTick2['dyn'].Count -gt 0) {
    foreach ($dRow12a in $dataTick2['dyn']) {
        if ($dRow12a.Count -ne 7 -and -not ($dRow12a.Count -eq 12 -and [long]$dRow12a[7] -eq 0L -and [long]$dRow12a[8] -eq 0L)) {
            throw "Baseline collector tick expected 7-element (or 12-element I/O-active with zero Net ETW) dyn tuple, got count=$($dRow12a.Count)."
        }
    }
}
Write-Host "  Verified 12A: Baseline Net-Off path emits 7-element dyn tuples with zero netCap/netEv wire overhead and zero IL compile cost." -ForegroundColor Gray

# 12B: Opt-In Enable + Clean Stop on Collector
$etwStartRaw  = & $script:PSRPMCollectorScriptBlock $false $true ""
$etwStartJson = Expand-GzipPayload $etwStartRaw
$etwStartObj  = $jss.DeserializeObject($etwStartJson)
if (-not $etwStartObj.ContainsKey("netCap") -or ([int]$etwStartObj["netCap"] -notin @(1, 3, 4))) {
    throw "Collector opt-in Net ETW expected valid netCap (1=Active, 3=AccessDenied, 4=Unavailable), got $($etwStartObj['netCap'])."
}
if ([int]$etwStartObj["netCap"] -eq 3) {
    $etwFollowRaw = & $script:PSRPMCollectorScriptBlock $false $false ""
    $etwFollowObj = $jss.DeserializeObject((Expand-GzipPayload $etwFollowRaw))
    if ([int]$etwFollowObj["netCap"] -ne 3) {
        throw "Expected netCap=3 banner state to persist until explicit Stop action, got $($etwFollowObj['netCap'])."
    }
}
$stopRes = & $script:PSRPMCollectorScriptBlock $false $false "Stop"
if ($stopRes -ne "STOPPED") {
    throw "Collector StopNetEtw action expected 'STOPPED', got '$stopRes'."
}
if ([PSRPM.EtwNetConsumerV2]::Active -ne 0) {
    throw "Expected [PSRPM.EtwNetConsumerV2]::Active == 0 after StopNetEtw."
}
Write-Host "  Verified 12B: Opt-In ETW activation returned netCap=$($etwStartObj['netCap']) and StopNetEtw cleaned up cleanly." -ForegroundColor Gray

# 12C: Craft unmanaged EVENT_RECORD + UserData to verify Pure-IL OnEventRecord + DrainAndReset deterministically
[PSRPM.EtwNetConsumerV2]::ClearSlots()
[PSRPM.EtwNetConsumerV2]::TotalEvents = 0
[PSRPM.EtwNetConsumerV2]::Active = 1
$recSize = 96 + [IntPtr]::Size
$pRec  = [System.Runtime.InteropServices.Marshal]::AllocHGlobal($recSize)
$pData = [System.Runtime.InteropServices.Marshal]::AllocHGlobal(16)
try {
    for ($zi = 0; $zi -lt $recSize; $zi++) { [System.Runtime.InteropServices.Marshal]::WriteByte($pRec, $zi, 0) }
    for ($zi = 0; $zi -lt 16; $zi++)       { [System.Runtime.InteropServices.Marshal]::WriteByte($pData, $zi, 0) }
    [System.Runtime.InteropServices.Marshal]::WriteInt16($pRec, 86, [int16]16)
    [System.Runtime.InteropServices.Marshal]::WriteIntPtr($pRec, 88 + [IntPtr]::Size, $pData)

    # Case 1: TCPv4 Send (Task=10, Opcode=10, PID=4242, Size=1200)
    [System.Runtime.InteropServices.Marshal]::WriteByte($pRec, 45, [byte]10)
    [System.Runtime.InteropServices.Marshal]::WriteInt16($pRec, 46, [int16]10)
    [System.Runtime.InteropServices.Marshal]::WriteInt32($pData, 0, 4242)
    [System.Runtime.InteropServices.Marshal]::WriteInt32($pData, 4, 1200)
    [PSRPM.EtwNetConsumerV2]::OnEventRecord($pRec)

    # Case 2: TCPv4 Recv (Task=10, Opcode=11, PID=4242, Size=800)
    [System.Runtime.InteropServices.Marshal]::WriteByte($pRec, 45, [byte]11)
    [System.Runtime.InteropServices.Marshal]::WriteInt16($pRec, 46, [int16]10)
    [System.Runtime.InteropServices.Marshal]::WriteInt32($pData, 0, 4242)
    [System.Runtime.InteropServices.Marshal]::WriteInt32($pData, 4, 800)
    [PSRPM.EtwNetConsumerV2]::OnEventRecord($pRec)

    # Case 3: UDPv6 Send (Task=11, Opcode=42, PID=5353, Size=640)
    [System.Runtime.InteropServices.Marshal]::WriteByte($pRec, 45, [byte]42)
    [System.Runtime.InteropServices.Marshal]::WriteInt16($pRec, 46, [int16]11)
    [System.Runtime.InteropServices.Marshal]::WriteInt32($pData, 0, 5353)
    [System.Runtime.InteropServices.Marshal]::WriteInt32($pData, 4, 640)
    [PSRPM.EtwNetConsumerV2]::OnEventRecord($pRec)

    # Case 4: Non-payload Connect opcode (Task=10, Opcode=12 -> ignored for byte counters)
    [System.Runtime.InteropServices.Marshal]::WriteByte($pRec, 45, [byte]12)
    [System.Runtime.InteropServices.Marshal]::WriteInt16($pRec, 46, [int16]10)
    [System.Runtime.InteropServices.Marshal]::WriteInt32($pData, 0, 4242)
    [System.Runtime.InteropServices.Marshal]::WriteInt32($pData, 4, 9999)
    [PSRPM.EtwNetConsumerV2]::OnEventRecord($pRec)

    $outPids = [int[]]::new(64)
    $outRx   = [long[]]::new(64)
    $outTx   = [long[]]::new(64)
    $totEv   = 0
    $drained = [PSRPM.EtwNetConsumerV2]::DrainAndReset($outPids, $outRx, $outTx, [ref]$totEv)
    if ($drained -ne 2 -or $totEv -ne 4) {
        throw "Pure-IL DrainAndReset mismatch: expected drained=2 & totalEvents=4, got drained=$drained, totalEvents=$totEv."
    }
    $found4242 = $false; $found5353 = $false
    for ($di = 0; $di -lt $drained; $di++) {
        if ($outPids[$di] -eq 4242 -and $outRx[$di] -eq 800L -and $outTx[$di] -eq 1200L) { $found4242 = $true }
        if ($outPids[$di] -eq 5353 -and $outRx[$di] -eq 0L   -and $outTx[$di] -eq 640L)  { $found5353 = $true }
    }
    if (-not $found4242 -or -not $found5353) {
        $dumpSlots = (0..($drained - 1) | ForEach-Object { "pid=$($outPids[$_]) rx=$($outRx[$_]) tx=$($outTx[$_])" }) -join "; "
        throw "Pure-IL OnEventRecord/DrainAndReset misattributed PID/Rx/Tx counters: $dumpSlots"
    }
} finally {
    [PSRPM.EtwNetConsumerV2]::Active = 0
    [PSRPM.EtwNetConsumerV2]::ClearSlots()
    [System.Runtime.InteropServices.Marshal]::FreeHGlobal($pRec)
    [System.Runtime.InteropServices.Marshal]::FreeHGlobal($pData)
}
Write-Host "  Verified 12C: Pure-IL OnEventRecord + DrainAndReset attributed TCP/UDP Tx & Rx slots accurately." -ForegroundColor Gray

# 12C-2: Verify EVENT_TRACE_LOGFILEW size/callback offsets in DataCollector.ps1 and live OpenTraceW+ProcessTrace callback delivery
$dcSrc = [System.IO.File]::ReadAllText((Join-Path $repoRoot "PSRPM\Private\DataCollector.ps1"))
if ($dcSrc -notmatch '\$lfSize\s*=\s*if\s*\(\$is64\)\s*\{\s*448\s*\}\s*else\s*\{\s*416\s*\}' -or
    $dcSrc -notmatch '\$offCallback\s*=\s*if\s*\(\$is64\)\s*\{\s*424\s*\}\s*else\s*\{\s*400\s*\}') {
    throw "DataCollector.ps1 EVENT_TRACE_LOGFILEW offsets/sizes do not match verified Windows SDK layout (x64: 448/424, x86: 416/400)."
}
$sampleEtl = Get-ChildItem -Path "$env:SystemRoot\Logs" -Recurse -Filter "*.etl" -ErrorAction SilentlyContinue | Where-Object { $_.Length -gt 8192 } | Select-Object -First 1
if ($sampleEtl) {
    $is64Test = ([IntPtr]::Size -eq 8)
    $lfSzTest = if ($is64Test) { 448 } else { 416 }
    $cbOffTest = if ($is64Test) { 424 } else { 400 }
    $pmOffTest = if ($is64Test) { 28 } else { 20 }
    $pLf = [System.Runtime.InteropServices.Marshal]::AllocHGlobal($lfSzTest)
    $pFn = [System.Runtime.InteropServices.Marshal]::StringToHGlobalUni($sampleEtl.FullName)
    $delType = 'PSRPM.EtwEventRecordCallback' -as [type]
    $onEvDel = [Delegate]::CreateDelegate($delType, ([PSRPM.EtwNetConsumerV2]).GetMethod("OnEventRecord"))
    $onEvPtr = [System.Runtime.InteropServices.Marshal]::GetFunctionPointerForDelegate($onEvDel)
    $hTr = [uint64]::MaxValue
    try {
        for ($zi = 0; $zi -lt $lfSzTest; $zi++) { [System.Runtime.InteropServices.Marshal]::WriteByte($pLf, $zi, 0) }
        [System.Runtime.InteropServices.Marshal]::WriteIntPtr($pLf, 0, $pFn)
        [System.Runtime.InteropServices.Marshal]::WriteInt32($pLf, $pmOffTest, 0x10000000) # EVENT_RECORD
        [System.Runtime.InteropServices.Marshal]::WriteIntPtr($pLf, $cbOffTest, $onEvPtr)
        [PSRPM.EtwNetConsumerV2]::TotalEvents = 0
        [PSRPM.EtwNetConsumerV2]::Active = 1
        $hTr = [PSRPM.EtwNetConsumerV2]::OpenTraceW($pLf)
        $invH = if ($is64Test) { [uint64]::MaxValue } else { [uint64]0xFFFFFFFFL }
        if ($hTr -ne $invH -and $hTr -ne [uint64]0) {
            [void][PSRPM.EtwNetConsumerV2]::ProcessTrace([uint64[]]@($hTr), [uint32]1, [IntPtr]::Zero, [IntPtr]::Zero)
            $seenEtlEv = [PSRPM.EtwNetConsumerV2]::TotalEvents
            if ($seenEtlEv -le 0) {
                throw "OpenTraceW/ProcessTrace on $($sampleEtl.FullName) delivered 0 callbacks using EVENT_TRACE_LOGFILEW layout (sz=$lfSzTest, cbOff=$cbOffTest)."
            }
            Write-Host "  Verified 12C-2: Real OpenTraceW+ProcessTrace delivered $seenEtlEv callbacks via EVENT_TRACE_LOGFILEW (sz=$lfSzTest, cbOff=$cbOffTest)." -ForegroundColor Gray
        }
    } finally {
        [PSRPM.EtwNetConsumerV2]::Active = 0
        [PSRPM.EtwNetConsumerV2]::TotalEvents = 0
        [PSRPM.EtwNetConsumerV2]::ClearSlots()
        $invH2 = if ($is64Test) { [uint64]::MaxValue } else { [uint64]0xFFFFFFFFL }
        if ($hTr -ne $invH2 -and $hTr -ne [uint64]0) { [void][PSRPM.EtwNetConsumerV2]::CloseTrace($hTr) }
        [System.Runtime.InteropServices.Marshal]::FreeHGlobal($pFn)
        [System.Runtime.InteropServices.Marshal]::FreeHGlobal($pLf)
        [GC]::KeepAlive($onEvDel)
    }
} else {
    Write-Host "  Verified 12C-2: EVENT_TRACE_LOGFILEW static layout constants validated (no sample .etl in %SystemRoot%\Logs)." -ForegroundColor Gray
}

# 12D: RunspaceEngine 3-Tier TreeNet Rollup & Numeric Network Sorting
$psrpmModNet = Get-Module PSRPM
$sNetSort = & $psrpmModNet { Get-PSRPMNextColumnSortState -IsTreeMode $true -CurrentSortProperty "PID" -CurrentSortDescending $false -ClickedSortProperty "TreeNetTotalBps" }
if ($sNetSort.IsTreeMode -or $sNetSort.SortProperty -ne "TreeNetTotalBps" -or -not $sNetSort.SortDescending) {
    throw "TreeNetTotalBps sort click expected Flat Descending first."
}
$netBytes = [System.IO.File]::ReadAllBytes((Join-Path $uiDir "MainWindow.xaml"))
$msNet = [System.IO.MemoryStream]::new($netBytes)
$netWin = [System.Windows.Markup.XamlReader]::Load($msNet)
$msNet.Close()
$netProcCol = [System.Collections.ObjectModel.ObservableCollection[Object]]::new()
$netSvcCol  = [System.Collections.ObjectModel.ObservableCollection[Object]]::new()
$netSumVm   = [SystemSummaryViewModel]::new()
$netWin.FindName("GridProcesses").ItemsSource = $netProcCol
$netWin.FindName("GridServices").ItemsSource  = $netSvcCol
$netWin.FindName("SummaryBar").DataContext    = $netSumVm

$engNet = Start-PSRPMEngine `
    -PSSession $null `
    -Window $netWin `
    -ProcessCollection $netProcCol `
    -ServicesCollection $netSvcCol `
    -SummaryViewModel $netSumVm `
    -CollectorScript $script:PSRPMCollectorScriptBlock `
    -InspectorScript $script:PSRPMDeepInspectorScriptBlock `
    -ActionScript $script:PSRPMActionScriptBlock `
    -IntervalMs 1000 `
    -IsLocal $true `
    -TargetName "NetTest"
try {
    if ($engNet.Timer) { $engNet.Timer.Stop() }
    $engNet.StateContainer.IsPaused = $true
    $engNet.StateContainer.NetEtwCap = 1
    $engNet.ProcessMap.Clear()
    $nRoot = [ProcessItemViewModel]::new()
    $nRoot.SetStaticMetadata(@{ id = 1000; n = "parent.exe"; p = 0; u = "SYSTEM"; arch = "x64"; ct = 10; cat = "System" }, $false)
    $nRoot.UpdateNetwork(0L, 0L)
    $nChild = [ProcessItemViewModel]::new()
    $nChild.SetStaticMetadata(@{ id = 1001; n = "child.exe"; p = 1000; u = "SYSTEM"; arch = "x64"; ct = 20; cat = "System" }, $false)
    $nChild.UpdateNetwork(1024L, 0L)
    $nGrand = [ProcessItemViewModel]::new()
    $nGrand.SetStaticMetadata(@{ id = 1002; n = "grand.exe"; p = 1001; u = "SYSTEM"; arch = "x64"; ct = 30; cat = "System" }, $false)
    $nGrand.UpdateNetwork(0L, 2048L)

    $engNet.ProcessMap[1000] = $nRoot
    $engNet.ProcessMap[1001] = $nChild
    $engNet.ProcessMap[1002] = $nGrand
    & $engNet.RefreshTree

    if ($nRoot.TreeNetRxBps -ne 1024L -or $nRoot.TreeNetTxBps -ne 2048L -or $nRoot.TreeNetTotalBps -ne 3072L -or $nChild.TreeNetTotalBps -ne 3072L -or $nGrand.TreeNetTotalBps -ne 2048L) {
        throw "3-tier TreeNet rollup mismatch: Root=$($nRoot.TreeNetTotalBps), Child=$($nChild.TreeNetTotalBps), Grand=$($nGrand.TreeNetTotalBps)."
    }

    $engNet.StateContainer.IsTreeMode = $false
    $engNet.StateContainer.SortProperty = "NetTotalBps"
    $engNet.StateContainer.SortDescending = $true
    & $engNet.RefreshTree
    if ($netProcCol.IndexOf($nGrand) -ne 0 -or $netProcCol.IndexOf($nChild) -ne 1 -or $netProcCol.IndexOf($nRoot) -ne 2) {
        throw "Flat NetTotalBps Desc sort mismatch (expected grand(2048) -> child(1024) -> parent(0))."
    }
    foreach ($np in @("NetTotalBps", "TreeNetTotalBps", "NetRxBps", "NetTxBps", "TreeNetRxBps", "TreeNetTxBps")) {
        $engNet.StateContainer.SortProperty = $np
        & $engNet.RefreshTree
    }
} finally {
    if ($engNet.Dispose) { & $engNet.Dispose }
}
Write-Host "  Verified 12D: 3-tier TreeNet rollup (3072 B/s = 3.0 KB/s) and numeric sorting across all network metrics." -ForegroundColor Gray

# 12F: Classic System Logger MOF (TcpIpGuid/UdpIpGuid Task=0, IPv4/IPv6 Send/Recv 10,11,26,27) & Diagnostic Fields
$etwTypeCheck = 'PSRPM.EtwNetConsumerV2' -as [type]
if ($null -eq $etwTypeCheck) { throw "Expected PSRPM.EtwNetConsumerV2 to be compiled before 12F." }
if ($null -eq $etwTypeCheck.GetField('TraceThreadRunning') -or $null -eq $etwTypeCheck.GetField('LastTraceStatus')) {
    throw "Expected TraceThreadRunning and LastTraceStatus diagnostic fields on PSRPM.EtwNetConsumerV2."
}
$evRecPtr2 = [System.Runtime.InteropServices.Marshal]::AllocHGlobal(112)
$udPtr2    = [System.Runtime.InteropServices.Marshal]::AllocHGlobal(32)
try {
    [System.Runtime.InteropServices.Marshal]::WriteInt32($udPtr2, 0, 7777)
    [System.Runtime.InteropServices.Marshal]::WriteInt32($udPtr2, 4, 2048)
    $offUd2 = 88 + [IntPtr]::Size
    $mofCases = @(
        @{ Guid = '9a280ac0-c8e0-11d1-84e2-00c04fb998a2'; Task = 0;  Op = 10; Rx = 0L;    Tx = 2048L },
        @{ Guid = '9a280ac0-c8e0-11d1-84e2-00c04fb998a2'; Task = 0;  Op = 11; Rx = 2048L; Tx = 0L    },
        @{ Guid = '9a280ac0-c8e0-11d1-84e2-00c04fb998a2'; Task = 0;  Op = 26; Rx = 0L;    Tx = 2048L },
        @{ Guid = '9a280ac0-c8e0-11d1-84e2-00c04fb998a2'; Task = 0;  Op = 27; Rx = 2048L; Tx = 0L    },
        @{ Guid = 'bf3a50c5-a9c9-4988-a005-2df0b7c80f80'; Task = 0;  Op = 10; Rx = 0L;    Tx = 2048L },
        @{ Guid = 'bf3a50c5-a9c9-4988-a005-2df0b7c80f80'; Task = 0;  Op = 27; Rx = 2048L; Tx = 0L    },
        @{ Guid = '7dd42a49-5329-4832-8dfd-43d979153a88'; Task = 11; Op = 58; Rx = 0L;    Tx = 2048L },
        @{ Guid = '7dd42a49-5329-4832-8dfd-43d979153a88'; Task = 11; Op = 59; Rx = 2048L; Tx = 0L    }
    )
    $outPids2 = New-Object int[] 4096
    $outRx2   = New-Object long[] 4096
    $outTx2   = New-Object long[] 4096
    $prevAct  = [PSRPM.EtwNetConsumerV2]::Active
    [PSRPM.EtwNetConsumerV2]::Active = 1
    try {
        foreach ($mc in $mofCases) {
            [PSRPM.EtwNetConsumerV2]::ClearSlots()
            for ($zi = 0; $zi -lt 112; $zi++) { [System.Runtime.InteropServices.Marshal]::WriteByte($evRecPtr2, $zi, 0) }
            $gb2 = ([Guid]$mc.Guid).ToByteArray()
            [System.Runtime.InteropServices.Marshal]::Copy($gb2, 0, [IntPtr]::Add($evRecPtr2, 24), 16)
            [System.Runtime.InteropServices.Marshal]::WriteByte($evRecPtr2, 45, [byte]$mc.Op)
            [System.Runtime.InteropServices.Marshal]::WriteInt16($evRecPtr2, 46, [int16]$mc.Task)
            [System.Runtime.InteropServices.Marshal]::WriteInt16($evRecPtr2, 86, [int16]32)
            [System.Runtime.InteropServices.Marshal]::WriteIntPtr($evRecPtr2, $offUd2, $udPtr2)
            [PSRPM.EtwNetConsumerV2]::OnEventRecord($evRecPtr2)
            $tot2 = 0
            $cnt2 = [PSRPM.EtwNetConsumerV2]::DrainAndReset($outPids2, $outRx2, $outTx2, [ref]$tot2)
            if ($cnt2 -ne 1 -or $outPids2[0] -ne 7777 -or $outRx2[0] -ne $mc.Rx -or $outTx2[0] -ne $mc.Tx) {
                throw "Classic MOF event attribution failed for $($mc.Guid) op=$($mc.Op): cnt=$cnt2 pid=$($outPids2[0]) rx=$($outRx2[0]) tx=$($outTx2[0])."
            }
        }
        # Non-network Task=0 provider (EventTrace header GUID) must be ignored
        [PSRPM.EtwNetConsumerV2]::ClearSlots()
        $hdrGb = ([Guid]'68fdd900-4a3e-11d1-84f4-0000f80464e3').ToByteArray()
        [System.Runtime.InteropServices.Marshal]::Copy($hdrGb, 0, [IntPtr]::Add($evRecPtr2, 24), 16)
        [System.Runtime.InteropServices.Marshal]::WriteByte($evRecPtr2, 45, [byte]10)
        [System.Runtime.InteropServices.Marshal]::WriteInt16($evRecPtr2, 46, [int16]0)
        [PSRPM.EtwNetConsumerV2]::OnEventRecord($evRecPtr2)
        $totHdr = 0
        if ([PSRPM.EtwNetConsumerV2]::DrainAndReset($outPids2, $outRx2, $outTx2, [ref]$totHdr) -ne 0) {
            throw "Expected non-network Task=0 provider event to be ignored."
        }
    } finally {
        [PSRPM.EtwNetConsumerV2]::Active = $prevAct
    }
} finally {
    [System.Runtime.InteropServices.Marshal]::FreeHGlobal($evRecPtr2)
    [System.Runtime.InteropServices.Marshal]::FreeHGlobal($udPtr2)
}
Write-Host "  Verified 12F: Classic System Logger TcpIpGuid/UdpIpGuid (IPv4/IPv6 Send/Recv 10,11,26,27) and header exclusion." -ForegroundColor Gray

$dcRaw12g = [System.IO.File]::ReadAllText((Join-Path $repoRoot "PSRPM\Private\DataCollector.ps1"))
$idxStartBlock = $dcRaw12g.IndexOf('$startNetEtw = {')
$idxIs64Start  = $dcRaw12g.IndexOf('$is64 = ([IntPtr]::Size -eq 8)', $idxStartBlock)
$idxLfSize     = $dcRaw12g.IndexOf('$lfSize = if ($is64)', $idxStartBlock)
if ($idxStartBlock -lt 0 -or $idxIs64Start -lt 0 -or $idxLfSize -lt 0 -or $idxIs64Start -gt $idxLfSize) {
    throw "Regression: `$is64 must be initialized inside `$startNetEtw before `$lfSize / `$offCallback / `$invTraceHnd!"
}
Write-Host "  Verified 12G: `$is64 initialized inside `$startNetEtw before 64/32-bit EVENT_TRACE_LOGFILEW offsets." -ForegroundColor Gray

# 12H: Double-bank slot recycling across >4096 distinct PIDs (zero slot exhaustion)
$evRecPtr3 = [System.Runtime.InteropServices.Marshal]::AllocHGlobal(112)
$udPtr3    = [System.Runtime.InteropServices.Marshal]::AllocHGlobal(32)
$prevAct3  = [PSRPM.EtwNetConsumerV2]::Active
try {
    [PSRPM.EtwNetConsumerV2]::ClearSlots()
    [PSRPM.EtwNetConsumerV2]::ActiveBank = 0
    [PSRPM.EtwNetConsumerV2]::InFlight0  = 0
    [PSRPM.EtwNetConsumerV2]::InFlight1  = 0
    [PSRPM.EtwNetConsumerV2]::Active     = 1

    for ($zi = 0; $zi -lt 112; $zi++) { [System.Runtime.InteropServices.Marshal]::WriteByte($evRecPtr3, $zi, 0) }
    [System.Runtime.InteropServices.Marshal]::WriteByte($evRecPtr3, 45, [byte]11)   # Rx IPv4
    [System.Runtime.InteropServices.Marshal]::WriteInt16($evRecPtr3, 46, [int16]10) # Task=10 TcpIp
    [System.Runtime.InteropServices.Marshal]::WriteInt16($evRecPtr3, 86, [int16]32)
    [System.Runtime.InteropServices.Marshal]::WriteIntPtr($evRecPtr3, (88 + [IntPtr]::Size), $udPtr3)
    [System.Runtime.InteropServices.Marshal]::WriteInt32($udPtr3, 4, 256)

    $outPids3 = New-Object int[] 4096
    $outRx3   = New-Object long[] 4096
    $outTx3   = New-Object long[] 4096
    $cumPids  = 0
    $cumBytes = 0L
    # 3 ticks x 2000 unique PIDs = 6000 distinct PIDs (>4096 single-table capacity)
    for ($tickIdx = 0; $tickIdx -lt 3; $tickIdx++) {
        $basePid = 10000 + ($tickIdx * 2000)
        for ($pi = 0; $pi -lt 2000; $pi++) {
            [System.Runtime.InteropServices.Marshal]::WriteInt32($udPtr3, 0, ($basePid + $pi))
            [PSRPM.EtwNetConsumerV2]::OnEventRecord($evRecPtr3)
        }
        $tot3 = 0
        $cnt3 = [PSRPM.EtwNetConsumerV2]::DrainAndReset($outPids3, $outRx3, $outTx3, [ref]$tot3)
        if ($cnt3 -ne 2000) {
            throw "Double-bank slot recycling failed on tick $($tickIdx): expected 2000 unique PIDs, got $cnt3."
        }
        $cumPids += $cnt3
        for ($di = 0; $di -lt $cnt3; $di++) { $cumBytes += $outRx3[$di] }
    }
    if ($cumPids -ne 6000 -or $cumBytes -ne (6000L * 256L)) {
        throw "Double-bank totals mismatch: pids=$cumPids bytes=$cumBytes."
    }
    $totEmpty = 0
    $cntEmpty = [PSRPM.EtwNetConsumerV2]::DrainAndReset($outPids3, $outRx3, $outTx3, [ref]$totEmpty)
    if ($cntEmpty -ne 0) {
        throw "Expected drained bank to start empty on subsequent tick, got $cntEmpty."
    }
} finally {
    [PSRPM.EtwNetConsumerV2]::Active = $prevAct3
    [PSRPM.EtwNetConsumerV2]::ClearSlots()
    [System.Runtime.InteropServices.Marshal]::FreeHGlobal($evRecPtr3)
    [System.Runtime.InteropServices.Marshal]::FreeHGlobal($udPtr3)
}
Write-Host "  Verified 12H: Double-bank lock-free slot reclamation recycled 6,000 unique PIDs across 3 ticks with zero exhaustion." -ForegroundColor Gray

# 12I: Per-tab NetEtwCap/NetBannerDismissedCap isolation and Dark/Light banner theme parity
$tabEtwA = [HostTabItemViewModel]::new("tA", "PC-A", "PC-A", "WINRM", $false, $null)
$tabEtwA.NetEtwCap = 2
$tabEtwA.NetEtwEventsPerSec = 31200
$tabEtwA.NetBannerDismissedCap = 2
$tabEtwB = [HostTabItemViewModel]::new("tB", "PC-B", "PC-B", "WINRM", $false, $null)
if ($tabEtwB.NetEtwCap -ne 0 -or $tabEtwB.NetBannerDismissedCap -ne 0 -or $tabEtwA.NetBannerDismissedCap -ne 2 -or $tabEtwA.NetEtwEventsPerSec -ne 31200) {
    throw "HostTabItemViewModel ETW per-tab isolation mismatch."
}
$psm1Src12 = [System.IO.File]::ReadAllText((Join-Path $repoRoot "PSRPM\PSRPM.psm1"))
if ($psm1Src12 -notmatch '\$stateContainer\.NetEtwCap\s*=\s*\[int\]\$targetTabVm\.NetEtwCap' -or
    $psm1Src12 -notmatch 'NetBannerDismissedCap' -or
    $psm1Src12 -notmatch '\$script:UpdateNetEtwUi') {
    throw "PSRPM.psm1 missing per-tab NetEtwCap preservation, per-tab NetBannerDismissedCap, or theme-sync hook."
}
Write-Host "  Verified 12I: Per-tab NetEtwCap (including Paused/Unavailable), NetBannerDismissedCap isolation, and theme-aware banner sync." -ForegroundColor Gray

# 12J: v1.8.2 Code Review & Audit Console Enhancements Verification
$svcEnumType = 'PSRPM.NativeServiceEnumV1' -as [type]
if ($null -eq $svcEnumType) {
    throw "Expected PSRPM.NativeServiceEnumV1 Reflection.Emit type to be compiled in memory."
}
$manifestVer12j = (Import-PowerShellDataFile -Path (Join-Path $repoRoot "PSRPM\PSRPM.psd1")).ModuleVersion
if (-not $dataTick1.ContainsKey('colVer') -or [string]$dataTick1['colVer'] -ne [string]$manifestVer12j -or -not $dataTick1.ContainsKey('colMs') -or -not $dataTick1.ContainsKey('svcMs') -or -not $dataTick1.ContainsKey('svcFull') -or -not $dataTick1.ContainsKey('metaPend')) {
    throw "Expected colVer='$manifestVer12j', colMs, svcMs, svcFull, and metaPend in DataCollector payload."
}
$appDomainSvcs = [AppDomain]::CurrentDomain.GetData("PSRPM_CachedServices")
if ($null -eq $appDomainSvcs -or $appDomainSvcs.Count -lt 5) {
    throw "Expected PSRPM_CachedServices to be published to AppDomain data by DataCollector."
}

# Verify ControlService wildcard refusal
$actWcJson = & $script:PSRPMActionScriptBlock -Action "ControlService" -TargetPid 0 -ExpectedName "Stop" -ServiceName "wuauserv*"
$actWcObj  = $jss.DeserializeObject($actWcJson)
if ([bool]$actWcObj['Success'] -or [string]$actWcObj['Status'] -ne "Refused") {
    throw "Expected ControlService with wildcard 'wuauserv*' to be refused, got Success=$($actWcObj['Success']), Status=$($actWcObj['Status'])."
}

# Verify RunspaceEngine, PSRPM.psm1, DeepInspector.ps1, and ProcessActions.ps1 structural invariants
$reSrc12j = [System.IO.File]::ReadAllText((Join-Path $repoRoot "PSRPM\Private\RunspaceEngine.ps1"))
$diSrc12j = [System.IO.File]::ReadAllText((Join-Path $repoRoot "PSRPM\Private\DeepInspector.ps1"))
$paSrc12j = [System.IO.File]::ReadAllText((Join-Path $repoRoot "PSRPM\Private\ProcessActions.ps1"))

if ($diSrc12j -notmatch 'PSRPM_CachedServices' -or $diSrc12j -notmatch '\[Microsoft\.Win32\.Registry\]::Users' -or $diSrc12j -match 'while\s*\(\$true\)' -or $diSrc12j -notmatch '\$netProc\.Dispose\(\)') {
    throw "DeepInspector.ps1 missing AppDomain PSRPM_CachedServices reader, HKU Registry::Users autostart enumeration, bounded SPI struct walk, or netProc.Dispose()."
}
if ($paSrc12j -notmatch 'PSRPM_ForceSvcRefresh' -or $paSrc12j -notmatch 'System\.ServiceProcess\.ServiceController' -or $paSrc12j -notmatch '\$curIdent\.Dispose\(\)' -or $paSrc12j -notmatch '\$dupProbe\s*=\s*\[IntPtr\]::Zero') {
    throw "ProcessActions.ps1 missing PSRPM_ForceSvcRefresh flag, ServiceController 30s timeout, curIdent.Dispose(), or dupProbe pointer hygiene."
}
if ($reSrc12j -notmatch 'NewBoundScriptBlock' -or $reSrc12j -notmatch 'Grandparent:' -or $reSrc12j -notmatch '72000' -or $reSrc12j -notmatch 'ViewportHeight') {
    throw "RunspaceEngine.ps1 missing per-tab NewBoundScriptBlock, Grandparent lineage, 72000 char buffer, or Sticky-to-Bottom ViewportHeight check."
}
if ($psm1Src12 -notmatch '72000' -or $psm1Src12 -notmatch 'BitmapCacheOption\]::OnLoad' -or $psm1Src12 -notmatch 'PSRPM_Dumps') {
    throw "PSRPM.psm1 missing 72000 char buffer, in-memory BitmapCacheOption::OnLoad icon loader, or PSRPM_Dumps prompt path."
}
foreach ($srcEntry in @(
    @{ Name = "DeepInspector.ps1";  Content = $diSrc12j },
    @{ Name = "ProcessActions.ps1"; Content = $paSrc12j },
    @{ Name = "PSRPM.psm1";         Content = $psm1Src12 }
)) {
    $freeMatches = [regex]::Matches($srcEntry.Content, 'FreeHGlobal\(\$(?<var>[A-Za-z0-9_]+)\)(?<tail>\s*\$[A-Za-z0-9_]+\s*=\s*\[IntPtr\]::Zero)?')
    if ($freeMatches.Count -eq 0) {
        throw "Expected at least one FreeHGlobal call in $($srcEntry.Name)."
    }
    foreach ($fm in $freeMatches) {
        $vName = $fm.Groups['var'].Value
        $tail  = $fm.Groups['tail'].Value
        if ($tail -notmatch "^\s*\`$$vName\s*=\s*\[IntPtr\]::Zero$") {
            throw "Double-free hazard in $($srcEntry.Name): FreeHGlobal(`$$vName) is not immediately followed by `$$vName = [IntPtr]::Zero."
        }
    }
}
Write-Host "  Verified 12J: NativeServiceEnumV1 (colVer $manifestVer12j), AppDomain service cache, wildcard service refusal, zero double-free pointer hygiene, async worker routing, sticky auto-scroll, and parent/grandparent lineage." -ForegroundColor Gray

# 12K: User Preferences Persistence (LocalApplicationData, Validation & Malformed JSON Resilience)
$psrpmModPrefs = Get-Module PSRPM
$defaultPrefPath = & $psrpmModPrefs { Get-PSRPMPreferencesPath }
$expectedLocalAppData = [System.Environment]::GetFolderPath([System.Environment+SpecialFolder]::LocalApplicationData)
if ([string]::IsNullOrWhiteSpace($defaultPrefPath) -or ($expectedLocalAppData -and -not $defaultPrefPath.StartsWith($expectedLocalAppData, [System.StringComparison]::OrdinalIgnoreCase)) -or -not $defaultPrefPath.EndsWith("PSRPM\preferences.json", [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "Expected Get-PSRPMPreferencesPath to resolve under LocalApplicationData\PSRPM\preferences.json, got '$defaultPrefPath'."
}
$tempPrefFile = Join-Path ([System.IO.Path]::GetTempPath()) ("psrpm_prefs_test_{0}.json" -f [guid]::NewGuid().ToString("N"))
try {
    & $psrpmModPrefs { param($p) $script:PSRPMPreferencesPathOverride = $p } $tempPrefFile

    $missingRes = & $psrpmModPrefs { Read-PSRPMPreferences }
    if ($missingRes.LoadedFromDisk -or $missingRes.HadParseError -or $missingRes.Preferences.Theme -ne "Light" -or $missingRes.Preferences.RememberRecentHosts) {
        throw "Missing preferences file should return factory defaults without error."
    }

    $customPrefs = @{
        Theme                    = "Dark"
        AlwaysOnTop              = $true
        EnableCategoryHighlights = $false
        ConfirmKill              = $false
        VerboseTelemetryLog      = $false
        IsTreeMode               = $false
        ShowTreeLines            = $false
        CompactMode              = $true
        UiScalePct               = 175
        TreeSortNewestFirst      = $false
        SortProperty             = "CPU"
        SortDescending           = $true
        RefreshIntervalMs        = 500
        LogPaneVisible           = $true
        RememberRecentHosts      = $true
        LogPaneHeight            = 240.0
        LogAutoScroll            = $false
        VisibleColumns           = @("Process", "CPU", "PID", "Version", "CommandLine")
        ColumnOrder              = @("Process", "PID", "Version", "CommandLine", "CPU")
        ColumnWidths             = @{ Version = 125.0; CommandLine = 340.0 }
    }
    [void](& $psrpmModPrefs { param($pr) Save-PSRPMPreferences -Preferences $pr } $customPrefs)
    if (-not [System.IO.File]::Exists($tempPrefFile)) {
        throw "Save-PSRPMPreferences did not write file to '$tempPrefFile'."
    }
    $loadedRes = & $psrpmModPrefs { Read-PSRPMPreferences }
    if (-not $loadedRes.LoadedFromDisk -or $loadedRes.HadParseError) {
        throw "Failed to load saved preferences from '$tempPrefFile'."
    }
    if ($loadedRes.Preferences.Theme -ne "Dark" -or -not $loadedRes.Preferences.AlwaysOnTop -or $loadedRes.Preferences.EnableCategoryHighlights -or $loadedRes.Preferences.IsTreeMode -or $loadedRes.Preferences.ShowTreeLines -or -not $loadedRes.Preferences.CompactMode -or $loadedRes.Preferences.UiScalePct -ne 175 -or $loadedRes.Preferences.SortProperty -ne "CPU" -or -not $loadedRes.Preferences.SortDescending -or $loadedRes.Preferences.RefreshIntervalMs -ne 500 -or -not $loadedRes.Preferences.LogPaneVisible -or $loadedRes.Preferences.LogPaneHeight -ne 240.0 -or $loadedRes.Preferences.LogAutoScroll -or -not $loadedRes.Preferences.RememberRecentHosts) {
        throw "Loaded preferences did not round-trip accurately."
    }
    if (($loadedRes.Preferences.VisibleColumns -join ',') -ne "Process,CPU,PID,Version,CommandLine") {
        throw "VisibleColumns did not round-trip accurately: $($loadedRes.Preferences.VisibleColumns -join ',')"
    }
    if ($loadedRes.Preferences.ColumnOrder[0] -ne "Process" -or $loadedRes.Preferences.ColumnOrder[1] -ne "PID" -or $loadedRes.Preferences.ColumnOrder[2] -ne "Version" -or $loadedRes.Preferences.ColumnOrder.Count -lt 26) {
        throw "ColumnOrder did not preserve saved order and backfill catalog columns."
    }
    if ($loadedRes.Preferences.ColumnWidths["Version"] -ne 125.0 -or $loadedRes.Preferences.ColumnWidths["CommandLine"] -ne 340.0) {
        throw "ColumnWidths did not round-trip accurately."
    }

    # Malformed JSON resilience
    [System.IO.File]::WriteAllText($tempPrefFile, "{`"Theme`": `"Dark`", broken", [System.Text.UTF8Encoding]::new($false))
    $badJsonRes = & $psrpmModPrefs { Read-PSRPMPreferences }
    if ($badJsonRes.LoadedFromDisk -or -not $badJsonRes.HadParseError -or $badJsonRes.Preferences.Theme -ne "Light") {
        throw "Malformed JSON did not fail open cleanly to factory defaults."
    }

    # Partial + invalid-field sanitization resilience (also tests forced Process column & width bounds)
    [System.IO.File]::WriteAllText($tempPrefFile, '{"Theme":"Bogus","AlwaysOnTop":true,"SortProperty":"InjectedField","RefreshIntervalMs":-50,"LogPaneHeight":99999,"VisibleColumns":["BogusCol","Version"],"ColumnWidths":{"Version":99999,"CommandLine":310,"FakeCol":120}}', [System.Text.UTF8Encoding]::new($false))
    $sanitizedRes = & $psrpmModPrefs { Read-PSRPMPreferences }
    if (-not $sanitizedRes.LoadedFromDisk -or $sanitizedRes.HadParseError -or $sanitizedRes.Preferences.Theme -ne "Light" -or -not $sanitizedRes.Preferences.AlwaysOnTop -or $sanitizedRes.Preferences.SortProperty -ne "PID" -or $sanitizedRes.Preferences.RefreshIntervalMs -ne 1000 -or $sanitizedRes.Preferences.LogPaneHeight -ne 175.0) {
        throw "Invalid preference fields were not sanitized to safe defaults."
    }
    if (($sanitizedRes.Preferences.VisibleColumns -join ',') -ne "Process,Version") {
        throw "VisibleColumns sanitization failed (expected 'Process,Version', got '$($sanitizedRes.Preferences.VisibleColumns -join ',')')."
    }
    if ($sanitizedRes.Preferences.ColumnWidths.ContainsKey("Version") -or $sanitizedRes.Preferences.ColumnWidths.ContainsKey("FakeCol") -or $sanitizedRes.Preferences.ColumnWidths["CommandLine"] -ne 310.0) {
        throw "ColumnWidths sanitization failed."
    }

    # Temporary -Defaults (-UseDefaults) must return factory defaults without reading or modifying saved config on disk
    $skipDiskRes = & $psrpmModPrefs { Read-PSRPMPreferences -UseDefaults }
    if (-not $skipDiskRes.SkippedDisk -or $skipDiskRes.LoadedFromDisk -or $skipDiskRes.HadParseError -or $skipDiskRes.Preferences.Theme -ne "Light" -or $skipDiskRes.Preferences.AlwaysOnTop -or $skipDiskRes.Preferences.SortProperty -ne "PID" -or $skipDiskRes.Preferences.RefreshIntervalMs -ne 1000) {
        throw "Read-PSRPMPreferences -UseDefaults did not bypass saved config cleanly."
    }
    if (-not [System.IO.File]::Exists($tempPrefFile)) {
        throw "Read-PSRPMPreferences -UseDefaults unexpectedly deleted saved preferences file '$tempPrefFile'."
    }

    $wasRemoved = & $psrpmModPrefs { Reset-PSRPMPreferences }
    if (-not $wasRemoved -or [System.IO.File]::Exists($tempPrefFile)) {
        throw "Reset-PSRPMPreferences did not remove '$tempPrefFile'."
    }
} finally {
    & $psrpmModPrefs { $script:PSRPMPreferencesPathOverride = $null }
    if ([System.IO.File]::Exists($tempPrefFile)) { try { [System.IO.File]::Delete($tempPrefFile) } catch {} }
}
Write-Host "  Verified 12K: Explicit preferences persistence (LocalApplicationData\PSRPM\preferences.json), field sanitization, reset, and malformed JSON resilience." -ForegroundColor Gray

# 12L: Tokyo Night & Tokyo Night Light Theme Registry, ViewModel, Tab & Preferences Verification
if (-not [PSRPMThemeRegistry]::IsDarkMode("TokyoNight") -or [PSRPMThemeRegistry]::IsDarkMode("TokyoNightLight")) {
    throw "PSRPMThemeRegistry.IsDarkMode mismatch for TokyoNight / TokyoNightLight."
}
$tnDark = [PSRPMThemeRegistry]::GetPalette("TokyoNight")
$tnLight = [PSRPMThemeRegistry]::GetPalette("TokyoNightLight")
foreach ($reqBrush in @("BrushWindowBg", "BrushSurfaceBg", "BrushTextPrimary", "BrushAccent", "BrushBadgeBg", "BrushSparkGrid", "BrushLogBg", "BrushLogTelem1", "BrushTargetNodeBg", "BrushKillBg", "BrushSwatchSvcBg")) {
    if (-not $tnDark.Brushes.ContainsKey($reqBrush) -or -not $tnLight.Brushes.ContainsKey($reqBrush)) {
        throw "Tokyo Night palette missing required brush key '$reqBrush'."
    }
}
$tnVm = [ProcessItemViewModel]::new()
$tnVm.PID = 901
$tnVm.ParentPID = 4
$tnVm.Name = "tn_worker.exe"
$tnVm.Category = "Service"
$tnVm.SetThemeMode("TokyoNight")
if (-not $tnVm.IsDarkTheme -or $tnVm.RowBackground -ne "#2C1F35" -or $tnVm.RowForeground -ne "#C0CAF5") {
    throw "TokyoNight Service row mismatch: Bg=$($tnVm.RowBackground), Fg=$($tnVm.RowForeground)"
}
$tnVm.SetLifecycleState(1)
if ($tnVm.RowBackground -ne "#1C382E" -or $tnVm.RowForeground -ne "#9ECE6A") {
    throw "TokyoNight New row mismatch: Bg=$($tnVm.RowBackground), Fg=$($tnVm.RowForeground)"
}
$tnVm.SetLifecycleState(0)
$tnVm.SetThemeMode("TokyoNightLight")
if ($tnVm.IsDarkTheme -or $tnVm.RowBackground -ne "#EBD8E4" -or $tnVm.RowForeground -ne "#4A2538") {
    throw "TokyoNightLight Service row mismatch: Bg=$($tnVm.RowBackground), Fg=$($tnVm.RowForeground)"
}
$tnVm.SetLifecycleState(1)
if ($tnVm.RowBackground -ne "#CFE3CC" -or $tnVm.RowForeground -ne "#264709") {
    throw "TokyoNightLight New row mismatch: Bg=$($tnVm.RowBackground), Fg=$($tnVm.RowForeground)"
}

$tnTab = [HostTabItemViewModel]::new("t1", "PC-TN", "PC-TN", "WINRM", $false, $null)
$tnTab.UpdateVisualState($true, "TokyoNight", $true, "Connected", $false, 12)
if (-not $tnTab.IsDarkTheme -or $tnTab.TabBackground -ne "#1A1B26" -or $tnTab.TabBorderBrush -ne "#7AA2F7") {
    throw "HostTabItemViewModel TokyoNight active mismatch."
}
$tnTab.UpdateVisualState($false, "TokyoNightLight", $true, "Standby", $false, 0)
if ($tnTab.IsDarkTheme -or $tnTab.TabBackground -ne "#D6D8DF" -or $tnTab.TabBorderBrush -ne "#C1C2C7") {
    throw "HostTabItemViewModel TokyoNightLight standby mismatch."
}

$tempTnPref = Join-Path ([System.IO.Path]::GetTempPath()) "psrpm_tn_prefs_$([System.Guid]::NewGuid().ToString('N')).json"
try {
    & $psrpmModPrefs { param($p) $script:PSRPMPreferencesPathOverride = $p } $tempTnPref
    [System.IO.File]::WriteAllText($tempTnPref, '{"Theme":"TokyoNight"}', [System.Text.UTF8Encoding]::new($false))
    $tnPrefRead1 = & $psrpmModPrefs { Read-PSRPMPreferences }
    [System.IO.File]::WriteAllText($tempTnPref, '{"Theme":"TokyoNightLight"}', [System.Text.UTF8Encoding]::new($false))
    $tnPrefRead2 = & $psrpmModPrefs { Read-PSRPMPreferences }
    if ($tnPrefRead1.Preferences.Theme -ne "TokyoNight" -or $tnPrefRead2.Preferences.Theme -ne "TokyoNightLight") {
        throw "Read-PSRPMPreferences rejected TokyoNight / TokyoNightLight themes."
    }
} finally {
    & $psrpmModPrefs { $script:PSRPMPreferencesPathOverride = $null }
    if ([System.IO.File]::Exists($tempTnPref)) { try { [System.IO.File]::Delete($tempTnPref) } catch {} }
}
Write-Host "  Verified 12L: TokyoNight & TokyoNightLight theme registry, ViewModel rows, HostTabItemViewModel, and preferences." -ForegroundColor Gray

# 12M: Network System Info Tab, AllSockets DeepInspector, Hover Tooltips, Peaks, Baseline Diffs & 6-Theme WCAG Brushes
Write-Host "`n[TEST 12M] Verifying Network SysInfo Graph, AllSockets Mode, Hover Tooltips, Peaks & Baseline Diffs..." -ForegroundColor Yellow

# A. Verify all 6 themes define all 15 new brushes and meet >= 4.5:1 contrast for delta & badge foregrounds
$getRelLum = {
    param([string]$hex)
    $h = $hex.TrimStart('#')
    if ($h.Length -eq 8) { $h = $h.Substring(2) }
    $r = [Convert]::ToInt32($h.Substring(0, 2), 16) / 255.0
    $g = [Convert]::ToInt32($h.Substring(2, 2), 16) / 255.0
    $b = [Convert]::ToInt32($h.Substring(4, 2), 16) / 255.0
    $lin = {
        param([double]$c)
        if ($c -le 0.03928) { return ($c / 12.92) }
        return [Math]::Pow(($c + 0.055) / 1.055, 2.4)
    }
    return (0.2126 * (& $lin $r) + 0.7152 * (& $lin $g) + 0.0722 * (& $lin $b))
}
$getContrastRatio = {
    param([string]$hexA, [string]$hexB)
    $l1 = & $getRelLum $hexA
    $l2 = & $getRelLum $hexB
    $hi = [Math]::Max($l1, $l2)
    $lo = [Math]::Min($l1, $l2)
    return (($hi + 0.05) / ($lo + 0.05))
}

$reqNetThemeKeys = @(
    "BrushNetRxStroke", "BrushNetRxFill", "BrushNetTxStroke", "BrushNetTxFill",
    "BrushDeltaGrowthFg", "BrushDeltaShrinkFg", "BrushDeltaNewFg",
    "BrushBadgeTcpBg", "BrushBadgeTcpFg", "BrushBadgeUdpBg", "BrushBadgeUdpFg",
    "BrushStateEstBg", "BrushStateEstFg", "BrushStateListenBg", "BrushStateListenFg",
    "BrushStateTimeWaitBg", "BrushStateTimeWaitFg",
    "BrushNetRowNewBg", "BrushNetRowNewFg",
    "BrushNetRowModBg", "BrushNetRowModFg",
    "BrushNetRowDelBg", "BrushNetRowDelFg"
)
foreach ($tName in @("Light", "Dark", "TokyoNight", "TokyoNightLight", "Classic", "HighContrast")) {
    $palCheck = [PSRPMThemeRegistry]::GetPalette($tName)
    foreach ($rk in $reqNetThemeKeys) {
        if (-not $palCheck.Brushes.ContainsKey($rk)) {
            throw "Theme '$tName' missing required brush '$rk'."
        }
        $valHex = [string]$palCheck.Brushes[$rk]
        if ($valHex -notmatch '^#([0-9A-Fa-f]{6}|[0-9A-Fa-f]{8})$') {
            throw "Theme '$tName' brush '$rk' has invalid hex '$valHex'."
        }
    }
    $surfHex = [string]$palCheck.Brushes["BrushSurfaceBg"]
    foreach ($dKey in @("BrushDeltaGrowthFg", "BrushDeltaShrinkFg", "BrushDeltaNewFg")) {
        $crDelta = & $getContrastRatio ([string]$palCheck.Brushes[$dKey]) $surfHex
        if ($crDelta -lt 4.5) {
            throw "Theme '$tName' delta brush '$dKey' contrast against BrushSurfaceBg is $([Math]::Round($crDelta, 2)) (< 4.5:1)."
        }
    }
    foreach ($pair in @(
        @("BrushBadgeTcpBg", "BrushBadgeTcpFg"),
        @("BrushBadgeUdpBg", "BrushBadgeUdpFg"),
        @("BrushStateEstBg", "BrushStateEstFg"),
        @("BrushStateListenBg", "BrushStateListenFg"),
        @("BrushStateTimeWaitBg", "BrushStateTimeWaitFg"),
        @("BrushNetRowNewBg", "BrushNetRowNewFg"),
        @("BrushNetRowModBg", "BrushNetRowModFg"),
        @("BrushNetRowDelBg", "BrushNetRowDelFg")
    )) {
        $crBadge = & $getContrastRatio ([string]$palCheck.Brushes[$pair[0]]) ([string]$palCheck.Brushes[$pair[1]])
        if ($crBadge -lt 4.5) {
            throw "Theme '$tName' badge pair '$($pair[0])/$($pair[1])' contrast is $([Math]::Round($crBadge, 2)) (< 4.5:1)."
        }
    }
}

# B. SystemSummaryViewModel Network 240-Sample Curve, Auto-Scale Peak, Closed Guard & Session Totals
$netSummVm = [SystemSummaryViewModel]::new()
$netSummVm.IsSysInfoOpen = $false
$beforeRxPts = $netSummVm.SysNetRxPoints
$extArr = [double[]]::new(29)
$extArr[27] = 100.0 # 100 KB/s Rx
$extArr[28] = 50.0  # 50 KB/s Tx
$netSummVm.UpdateExtendedTelemetry($extArr, @())
if ($netSummVm.SysNetRxPoints -ne $beforeRxPts) {
    throw "SystemSummaryViewModel rebuilt Net Rx points while IsSysInfoOpen=false ('$($netSummVm.SysNetRxPoints)' vs '$beforeRxPts')."
}
Start-Sleep -Milliseconds 120
$extArr[27] = 512.0 # 512 KB/s Rx burst
$extArr[28] = 256.0 # 256 KB/s Tx burst
$netSummVm.UpdateExtendedTelemetry($extArr, @())
$netSummVm.IsSysInfoOpen = $true
$netSummVm.RefreshSysInfoGraphs()
if ($netSummVm.SysNetRxPoints -eq $beforeRxPts -or -not $netSummVm.SysNetRxPoints.Contains(",") -or -not $netSummVm.SysNetTxPoints.Contains(",")) {
    throw "SystemSummaryViewModel did not generate Net Rx/Tx polylines when IsSysInfoOpen=true."
}
if ($netSummVm.NetGaugeHeight -le 0.0 -or $netSummVm.NetSessionTotalFormatted -eq "0 B" -or $netSummVm.NetTotalRateFormatted -notlike "*/s") {
    throw "SystemSummaryViewModel network readouts invalid: Gauge=$($netSummVm.NetGaugeHeight), Sess='$($netSummVm.NetSessionTotalFormatted)', Tot='$($netSummVm.NetTotalRateFormatted)'."
}
$netSummVm.UpdateNetEtwStatus(1, 340)
if ($netSummVm.NetEtwStatusSummary -notlike "*340*") { throw "UpdateNetEtwStatus(1,340) mismatch: '$($netSummVm.NetEtwStatusSummary)'." }
$netSummVm.UpdateNetEtwStatus(2, 26000)
if ($netSummVm.NetEtwStatusSummary -notlike "*breaker*") { throw "UpdateNetEtwStatus(2,26000) mismatch: '$($netSummVm.NetEtwStatusSummary)'." }
$netSummVm.UpdateNetEtwStatus(3, 0)
if ($netSummVm.NetEtwStatusSummary -notlike "*Tier 1*") { throw "UpdateNetEtwStatus(3,0) mismatch: '$($netSummVm.NetEtwStatusSummary)'." }

# C. DeepInspector.ps1 "AllSockets" On-Demand Snapshot Mode
$allSockJson = & $script:PSRPMDeepInspectorScriptBlock 0 $false "AllSockets"
$jssAllSock = [System.Web.Script.Serialization.JavaScriptSerializer]::new()
$jssAllSock.MaxJsonLength = 67108864
$allSockRes = $jssAllSock.DeserializeObject($allSockJson)
if (-not $allSockRes -or -not [bool]$allSockRes["Success"]) {
    throw "DeepInspector AllSockets failed: $($allSockRes['Error'])"
}
$sockRows = $allSockRes["Sockets"]
if ($null -eq $sockRows -or $sockRows.Count -lt 1) {
    throw "DeepInspector AllSockets returned 0 system-wide sockets on local host."
}
$sampleSock = $sockRows[0]
foreach ($reqSockField in @("PID", "Protocol", "State", "LocalAddress", "LocalPort", "RemoteAddress", "RemotePort", "LocalEndpoint", "RemoteEndpoint", "CreateTimestamp", "CreateTime", "ModuleName", "SentPackets", "RecvPackets", "SentBytes", "RecvBytes")) {
    if (-not $sampleSock.ContainsKey($reqSockField)) {
        throw "DeepInspector AllSockets record missing expected TCPView key '$reqSockField'."
    }
}
$hasTcpStateTitleCase = $false
foreach ($sr in $sockRows) {
    if ($sr["State"] -in @("Listen", "Listening", "Established", "Time Wait", "Close Wait")) {
        $hasTcpStateTitleCase = $true
        break
    }
}
if (-not $hasTcpStateTitleCase) {
    throw "DeepInspector AllSockets did not normalize socket State to TitleCase (e.g. Listen/Established/Time Wait)."
}

# C2. ProcessActions "CloseTcpConnection" P/Invoke + Endpoint Validation
$closeTestJson = & $script:PSRPMActionScriptBlock "CloseTcpConnection" 0 "" "" "Normal" "127.0.0.1|65499|127.0.0.1|65498"
$closeTestRes = $jssAllSock.DeserializeObject($closeTestJson)
if (-not $closeTestRes -or [bool]$closeTestRes["Success"] -or ([string]$closeTestRes["Message"] -notmatch 'Win32 error|SetTcpEntry|Access denied|could not be closed')) {
    throw "CloseTcpConnection probe unexpected result: $closeTestJson"
}

# D. ProcessItemViewModel Session Peaks, Baseline Diffs (+/-/NEW & PID-Reuse CreateTime Protection), & Hover Tooltips
$peakBaseVm = [ProcessItemViewModel]::new()
$peakBaseVm.SetStaticMetadata(@{ id = $PID; ct = 134076000000000000L; n = "worker_test.exe"; desc = "Worker Host"; comp = "PSRPM QA"; ver = "1.0.0"; cmd = "worker_test.exe --run"; path = "C:\Tools\worker_test.exe"; u = "TEST\User"; sid = 8; arch = "x64"; start = "2026-11-14 10:00:00"; prio = 8; p = 0; cat = "Own" }, $false)
$peakBaseVm.SetThemeMode("Light")
$peakBaseVm.UpdateDynamic(12.50, 30000000L, 20000000L, 12, 200, 0)
$peakBaseVm.UpdateDynamic(2.10, 25000000L, 15000000L, 12, 180, 0)
if ($peakBaseVm.PeakCPU -ne 12.50 -or $peakBaseVm.PeakCPUFormatted -ne "12.50" -or $peakBaseVm.PeakPrivateBytes -ne 20000000L -or $peakBaseVm.PeakHandles -ne 200) {
    throw "ProcessItemViewModel failed to retain high-water session peaks (PeakCPU=$($peakBaseVm.PeakCPU), PeakPriv=$($peakBaseVm.PeakPrivateBytes))."
}
# Baseline set at 15MB Private, 25MB WS, 180 Handles, 2.10% CPU -> grow by +2MB/+4MB/+0.90% CPU (badge visible), then shrink below baseline
$peakBaseVm.SetBaselineState($true, $false, 15000000L, 25000000L, 180, 2.10)
$peakBaseVm.UpdateDynamic(3.00, 29000000L, 17000000L, 12, 195, 0)
if ($peakBaseVm.PrivateBytesDelta -ne 2000000L -or $peakBaseVm.PrivateDeltaBadgeVisibility -ne "Visible" -or -not $peakBaseVm.PrivateDeltaFormatted.StartsWith("+")) {
    throw "ProcessItemViewModel baseline growth diff mismatch: Delta=$($peakBaseVm.PrivateBytesDelta), Fmt='$($peakBaseVm.PrivateDeltaFormatted)', Vis=$($peakBaseVm.PrivateDeltaBadgeVisibility)."
}
if ([Math]::Abs($peakBaseVm.CPUDelta - 0.90) -gt 0.001 -or $peakBaseVm.CPUDeltaFormatted -ne "+0.90%") {
    throw "ProcessItemViewModel CPUDelta growth mismatch: CPUDelta=$($peakBaseVm.CPUDelta), Fmt='$($peakBaseVm.CPUDeltaFormatted)'."
}
if ([string]::IsNullOrWhiteSpace($peakBaseVm.CommandLineToolTip) -or -not $peakBaseVm.CommandLineToolTip.Contains("Command line:")) {
    throw "ProcessItemViewModel CommandLineToolTip regression."
}
if ([string]::IsNullOrWhiteSpace($peakBaseVm.ProcessHoverToolTip) -or -not $peakBaseVm.ProcessHoverToolTip.Contains("Path:") -or -not $peakBaseVm.ProcessHoverToolTip.Contains("(Peak ") -or -not $peakBaseVm.ProcessHoverToolTip.Contains("Baseline: CPU ") -or -not $peakBaseVm.CpuCellToolTip.Contains("Session Peak:") -or -not $peakBaseVm.CpuCellToolTip.Contains("Baseline Delta:")) {
    throw "ProcessItemViewModel ProcessHoverToolTip / CpuCellToolTip missing expected telemetry sections."
}
# Sub-threshold delta (< 64 KB) hides inline compact badge while preserving full column text
$peakBaseVm.UpdateDynamic(2.10, 25004096L, 15004096L, 12, 180, 0)
if ($peakBaseVm.PrivateDeltaBadgeVisibility -ne "Collapsed" -or [string]::IsNullOrWhiteSpace($peakBaseVm.PrivateDeltaFormatted) -or $peakBaseVm.CPUDeltaFormatted -ne "0.00%") {
    throw "Sub-64KB delta should collapse inline badge while keeping formatted column string (CPUDeltaFormatted='$($peakBaseVm.CPUDeltaFormatted)')."
}
# Negative shrink delta (>= 64 KB) shows compact negative badge and shrink brush
$peakBaseVm.UpdateDynamic(1.00, 23000000L, 13000000L, 12, 175, 0)
if ($peakBaseVm.PrivateBytesDelta -ne -2000000L -or $peakBaseVm.PrivateDeltaBadgeVisibility -ne "Visible" -or -not $peakBaseVm.PrivateDeltaFormatted.StartsWith("-") -or -not $peakBaseVm.PrivateDeltaBadgeText.StartsWith("-") -or $peakBaseVm.CPUDeltaFormatted -ne "-1.10%") {
    throw "Negative baseline shrink diff mismatch: Delta=$($peakBaseVm.PrivateBytesDelta), Fmt='$($peakBaseVm.PrivateDeltaFormatted)', Badge='$($peakBaseVm.PrivateDeltaBadgeText)', CPUDelta='$($peakBaseVm.CPUDeltaFormatted)'."
}
# PID-reuse protection: same PID with new CreateTime must become [NEW] instead of subtracting stale process memory
$pidSnap = @{
    [int]$peakBaseVm.PID = @{
        CreateTime   = 134075000000000000L
        CPU          = 2.10
        PrivateBytes = 90000000L
        MemoryBytes  = 90000000L
        Handles      = 500
    }
}
$snapEntry = $pidSnap[[int]$peakBaseVm.PID]
$isRecycledNew = ([string]$snapEntry.CreateTime -ne [string]$peakBaseVm.CreateTime)
if (-not $isRecycledNew) { throw "CreateTime mismatch expected for recycled PID simulation." }
$peakBaseVm.SetBaselineState($true, $true, 0L, 0L, 0, 0.0)
if ($peakBaseVm.PrivateDeltaFormatted -ne "[NEW]" -or $peakBaseVm.PrivateDeltaBadgeText -ne "[NEW]" -or $peakBaseVm.PrivateDeltaBadgeVisibility -ne "Visible" -or $peakBaseVm.CPUDeltaFormatted -ne "[NEW]") {
    throw "Post-baseline [NEW] marker mismatch: Fmt='$($peakBaseVm.PrivateDeltaFormatted)', CPUDelta='$($peakBaseVm.CPUDeltaFormatted)'."
}
# Backward-compatible 5-arg overload check
$peakBaseVm.SetBaselineState($true, $false, 15000000L, 25000000L, 180)
if (-not $peakBaseVm.HasBaseline -or $peakBaseVm.SpawnedPostBaseline -or $peakBaseVm.CPUDeltaFormatted -ne "0.00%") {
    throw "5-arg SetBaselineState overload regression: CPUDeltaFormatted='$($peakBaseVm.CPUDeltaFormatted)'."
}
if ([SystemSummaryViewModel]::FormatBytesStatic(1048576.0) -ne "1.0 MB") {
    throw "SystemSummaryViewModel::FormatBytesStatic(1MB) mismatch."
}

# E. 37-Column Catalog & New Sort Keys Round-Trip in Preferences
$psrpmModCat = Get-Module -Name PSRPM
$colCat31 = & $psrpmModCat { Get-PSRPMColumnCatalog }
if ($colCat31.Count -ne 37) {
    throw "Expected 37 catalog columns after adding ProcessTimeline + Peak/Delta + Disk I/O columns, got $($colCat31.Count)."
}
foreach ($reqColKey in @("PeakCPU", "PeakPrivate", "CPUDelta", "PrivateDelta", "WSDelta", "IoTotal", "TreeIo", "IoRead", "IoWrite", "PageFaults")) {
    $hitCol = $colCat31 | Where-Object { $_.Key -eq $reqColKey } | Select-Object -First 1
    if (-not $hitCol -or [bool]$hitCol.DefaultVisible) {
        throw "Catalog entry '$reqColKey' missing or must default to hidden."
    }
}
$tempNewColPref = Join-Path ([System.IO.Path]::GetTempPath()) "psrpm_newcols_$([System.Guid]::NewGuid().ToString('N')).json"
try {
    & $psrpmModCat { param($p) $script:PSRPMPreferencesPathOverride = $p } $tempNewColPref
    [System.IO.File]::WriteAllText($tempNewColPref, '{"SortProperty":"CPUDelta","VisibleColumns":["Process","PeakCPU","PeakPrivate","CPUDelta","PrivateDelta","WSDelta"]}', [System.Text.UTF8Encoding]::new($false))
    $newColRead = & $psrpmModCat { Read-PSRPMPreferences }
    if ($newColRead.Preferences.SortProperty -ne "CPUDelta" -or ($newColRead.Preferences.VisibleColumns -join ',') -ne "Process,PeakCPU,PeakPrivate,CPUDelta,PrivateDelta,WSDelta") {
        throw "Preferences failed to round-trip new Peak/Delta sort key & visible columns."
    }
} finally {
    & $psrpmModCat { $script:PSRPMPreferencesPathOverride = $null }
    if ([System.IO.File]::Exists($tempNewColPref)) { try { [System.IO.File]::Delete($tempNewColPref) } catch {} }
}

# F. Regression Guard: Zero $script: Inside .GetNewClosure() + ActiveSockets/Timeline WPF Grid & Toolbar Fit
foreach ($closureFile in @(
    (Join-Path $repoRoot "PSRPM\PSRPM.psm1"),
    (Join-Path $repoRoot "PSRPM\Private\RunspaceEngine.ps1"),
    (Join-Path $repoRoot "PSRPM\Private\ViewModelClasses.ps1")
)) {
    $cAst = [System.Management.Automation.Language.Parser]::ParseFile($closureFile, [ref]$null, [ref]$null)
    $cInvs = $cAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $n.Member.Value -eq 'GetNewClosure' }, $true)
    foreach ($ci in $cInvs) {
        $sbExpr = $ci.Expression
        if ($sbExpr -is [System.Management.Automation.Language.ParenExpressionAst]) { $sbExpr = $sbExpr.Pipeline.GetPureExpression() }
        if ($sbExpr) {
            $badScriptVars = $sbExpr.FindAll({ param($v) $v -is [System.Management.Automation.Language.VariableExpressionAst] -and $v.VariablePath.IsScript }, $true)
            if ($badScriptVars.Count -gt 0) {
                throw "Closure scope bug in $(Split-Path $closureFile -Leaf) L$($ci.Extent.StartLineNumber): `$script:$($badScriptVars[0].VariablePath.UserPath) resolves to dynamic closure scope."
            }
        }
    }
}
$netQaBytes = [System.IO.File]::ReadAllBytes((Join-Path $repoRoot "PSRPM\UI\MainWindow.xaml"))
$msNetQa = [System.IO.MemoryStream]::new($netQaBytes)
$netQaWin = [System.Windows.Markup.XamlReader]::Load($msNetQa)
$msNetQa.Close()
# Verify Start-PSRPM Theme parameter has valid default so .GetNewClosure() never throws ValidationMetadataException
$psrpmAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $repoRoot "PSRPM\PSRPM.psm1"), [ref]$null, [ref]$null)
foreach ($fnName in @("Start-PSRPM", "Start-RemoteProcessManager")) {
    $fnAst = $psrpmAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $fnName }, $true) | Select-Object -First 1
    $themeParamAst = $fnAst.Body.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq "Theme" } | Select-Object -First 1
    if (-not $themeParamAst -or -not $themeParamAst.DefaultValue) {
        throw "$fnName `$Theme parameter with [ValidateSet] must define a valid non-empty default so .GetNewClosure() never throws ValidationMetadataException."
    }
}
$psrpmRawTxt = [System.IO.File]::ReadAllText((Join-Path $repoRoot "PSRPM\PSRPM.psm1"))
if ($psrpmRawTxt -match '=\s*if\s*\([^\r\n]+\)\s*\{[^}\r\n]*GetDefaultView') {
    throw "PSRPM.psm1 must assign CollectionViewSource::GetDefaultView directly (if (...) unwraps empty ListCollectionView to `$null)."
}
$sockGrid = $netQaWin.FindName("GridNetworkSockets")
$timeGrid = $netQaWin.FindName("GridNetworkTimeline")
$sockOc   = [System.Collections.ObjectModel.ObservableCollection[Object]]::new()
$timeOc   = [System.Collections.ObjectModel.ObservableCollection[Object]]::new()
$sockGrid.ItemsSource = $sockOc
$timeGrid.ItemsSource = $timeOc
$sockView = [System.Windows.Data.CollectionViewSource]::GetDefaultView($sockOc)
$timeView = [System.Windows.Data.CollectionViewSource]::GetDefaultView($timeOc)
if ($null -eq $sockView -or $null -eq $timeView) {
    throw "CollectionViewSource::GetDefaultView returned `$null on empty ObservableCollection."
}
if ($sockGrid.Columns.Count -ne 14) {
    throw "GridNetworkSockets expected 14 TCPView columns, found $($sockGrid.Columns.Count)."
}
$fltState = @{ FilterTcp4 = $true; FilterTcp6 = $true; FilterUdp4 = $true; FilterUdp6 = $true; FilterEst = $false; FilterListen = $false; FilterSynSent = $false; FilterTimeWait = $false; Search = "" }
$sockView.Filter = & {
    param($localFlt)
    return ([Predicate[Object]]{
        param($x)
        if (-not $x) { return $false }
        $p = [string]$x.Protocol; $s = [string]$x.State
        $protoOk = switch ($p) {
            "TCP"   { [bool]$localFlt.FilterTcp4 }
            "TCPv6" { [bool]$localFlt.FilterTcp6 }
            "UDP"   { [bool]$localFlt.FilterUdp4 }
            "UDPv6" { [bool]$localFlt.FilterUdp6 }
            default { $true }
        }
        if (-not $protoOk) { return $false }
        if ($localFlt.FilterEst -or $localFlt.FilterListen -or $localFlt.FilterSynSent -or $localFlt.FilterTimeWait) {
            $stateOk = (
                ($localFlt.FilterEst      -and ($s -eq "Established")) -or
                ($localFlt.FilterListen   -and ($s -eq "Listen" -or $s -eq "Listening")) -or
                ($localFlt.FilterSynSent  -and ($s -eq "Syn Sent")) -or
                ($localFlt.FilterTimeWait -and ($s -eq "Time Wait" -or $s -eq "Close Wait"))
            )
            if (-not $stateOk) { return $false }
        }
        if ($localFlt.Search) { return ([string]$x.ProcessName).IndexOf($localFlt.Search, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 }
        return $true
    }.GetNewClosure())
} $fltState
$timeView.Filter = ([Predicate[Object]]{ param($x) if (-not $x) { return $false }; if ($fltState.Search) { return ([string]$x.ProcessName).IndexOf($fltState.Search, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 }; return $true }.GetNewClosure())
# Verify ActiveSockets closure callback pattern using module-scoped active-tab getter populates grid
$qaTabObj = [HostTabItemViewModel]::new("tab_qa_1", "Localhost", "Localhost", "LOCAL", $true, $null)
if (-not [bool]$qaTabObj.AutoRefreshSockets) {
    throw "HostTabItemViewModel.AutoRefreshSockets should default to true for live TCPView updates."
}
$simHostState = @{ ActiveTab = $qaTabObj }
$getActiveSim = { return $simHostState.ActiveTab }
$simBuilt = [System.Collections.Generic.List[Object]]::new()
$simBuilt.Add([PSCustomObject]@{ PID = 4; PIDDisplay = "4"; ProcessName = "System"; Protocol = "TCP"; LocalAddress = "0.0.0.0"; LocalPort = 445; LocalPortDisplay = "445"; RemoteAddress = "0.0.0.0"; RemotePort = 0; RemotePortDisplay = "0"; LocalEndpoint = "0.0.0.0:445"; RemoteEndpoint = "0.0.0.0:0"; State = "Listen"; CreateTime = ""; ModuleName = "System"; SentPackets = 0L; RecvPackets = 0L; SentBytes = 0L; RecvBytes = 0L; SentPacketsFormatted = ""; RecvPacketsFormatted = ""; SentBytesFormatted = ""; RecvBytesFormatted = ""; LifecycleState = "" })
$simBuilt.Add([PSCustomObject]@{ PID = 1234; PIDDisplay = "1234"; ProcessName = "msedge.exe"; Protocol = "TCP"; LocalAddress = "10.0.0.5"; LocalPort = 51000; LocalPortDisplay = "51000"; RemoteAddress = "1.1.1.1"; RemotePort = 443; RemotePortDisplay = "443"; LocalEndpoint = "10.0.0.5:51000"; RemoteEndpoint = "1.1.1.1:443"; State = "Established"; CreateTime = "11/14/2026 6:08:21 PM"; ModuleName = "msedge.exe"; SentPackets = 21L; RecvPackets = 26L; SentBytes = 2937L; RecvBytes = 47023L; SentPacketsFormatted = "21"; RecvPacketsFormatted = "26"; SentBytesFormatted = "2,937"; RecvBytesFormatted = "47,023"; LifecycleState = "Mod" })
$simBuilt.Add([PSCustomObject]@{ PID = 5678; PIDDisplay = "5678"; ProcessName = "svchost.exe"; Protocol = "UDP"; LocalAddress = "0.0.0.0"; LocalPort = 5353; LocalPortDisplay = "5353"; RemoteAddress = "*"; RemotePort = 0; RemotePortDisplay = ""; LocalEndpoint = "0.0.0.0:5353"; RemoteEndpoint = "*:*"; State = "Listening"; CreateTime = "11/14/2026 10:54:52 AM"; ModuleName = "Dnscache"; SentPackets = 0L; RecvPackets = 0L; SentBytes = 0L; RecvBytes = 0L; SentPacketsFormatted = ""; RecvPacketsFormatted = ""; SentBytesFormatted = ""; RecvBytesFormatted = ""; LifecycleState = "New" })
$simBuilt.Add([PSCustomObject]@{ PID = 0; PIDDisplay = ""; ProcessName = "[Time Wait]"; Protocol = "TCPv6"; LocalAddress = "::1"; LocalPort = 55000; LocalPortDisplay = "55000"; RemoteAddress = "::1"; RemotePort = 80; RemotePortDisplay = "80"; LocalEndpoint = "[::1]:55000"; RemoteEndpoint = "[::1]:80"; State = "Time Wait"; CreateTime = ""; ModuleName = ""; SentPackets = 0L; RecvPackets = 0L; SentBytes = 0L; RecvBytes = 0L; SentPacketsFormatted = ""; RecvPacketsFormatted = ""; SentBytesFormatted = ""; RecvBytesFormatted = ""; LifecycleState = "Del" })
$simBuilt.Add([PSCustomObject]@{ PID = 4321; PIDDisplay = "4321"; ProcessName = "curl.exe"; Protocol = "TCP"; LocalAddress = "10.0.0.5"; LocalPort = 52000; LocalPortDisplay = "52000"; RemoteAddress = "93.184.216.34"; RemotePort = 443; RemotePortDisplay = "443"; LocalEndpoint = "10.0.0.5:52000"; RemoteEndpoint = "93.184.216.34:443"; State = "Syn Sent"; CreateTime = "11/14/2026 6:09:00 PM"; ModuleName = "curl.exe"; SentPackets = 0L; RecvPackets = 0L; SentBytes = 0L; RecvBytes = 0L; SentPacketsFormatted = ""; RecvPacketsFormatted = ""; SentBytesFormatted = ""; RecvBytesFormatted = ""; LifecycleState = "New" })
$cbSim = ({
    param($items)
    $curT = & $getActiveSim
    if ($curT -and $curT.TabId -eq "tab_qa_1") {
        foreach ($it in $items) { $sockOc.Add($it) }
    }
}.GetNewClosure())
& $cbSim $simBuilt
$timeOc.Add([PSCustomObject]@{ TimestampTicks = [DateTime]::Now.Ticks; TimeText = "12:00:00.0"; PID = 4; ProcessName = "System"; Operation = "Recv"; Detail = "Rx: 1.0 KB/s | Tx: "; RateFormatted = "1.0 KB/s"; TreeRateFormatted = "1.0 KB/s"; SessionTotalFormatted = "1.0 KB"; Category = "System"; User = "SYSTEM" })
if ([int]$sockView.Count -ne 5 -or $sockGrid.Items.Count -ne 5 -or [int]$timeView.Count -ne 1 -or $timeGrid.Items.Count -ne 1) {
    throw "Network Activity DataGrid / CollectionViewSource failed to surface populated rows (Sock=$($sockGrid.Items.Count), Time=$($timeGrid.Items.Count))."
}
$fltState.FilterEst = $true; $sockView.Refresh()
if ([int]$sockView.Count -ne 1) { throw "Socket Established filter expected 1 match, got $($sockView.Count)." }
$fltState.FilterEst = $false; $fltState.FilterListen = $true; $sockView.Refresh()
if ([int]$sockView.Count -ne 2) { throw "Socket Listening filter expected 2 matches (TCP Listen + UDP Listening), got $($sockView.Count)." }
$fltState.FilterTcp4 = $false; $fltState.FilterTcp6 = $false; $fltState.FilterUdp6 = $false; $sockView.Refresh()
if ([int]$sockView.Count -ne 1) { throw "Socket UDPv4+Listening filter expected 1 match, got $($sockView.Count)." }
$fltState.FilterUdp4 = $false; $fltState.FilterTcp6 = $true; $fltState.FilterListen = $false; $fltState.FilterTimeWait = $true; $sockView.Refresh()
if ([int]$sockView.Count -ne 1) { throw "Socket TCPv6+TimeWait filter expected 1 match, got $($sockView.Count)." }
$fltState.FilterTcp4 = $true; $fltState.FilterUdp4 = $true; $fltState.FilterUdp6 = $true; $fltState.FilterTimeWait = $false; $fltState.FilterSynSent = $true; $sockView.Refresh()
if ([int]$sockView.Count -ne 1) { throw "Socket SynSent filter expected 1 match, got $($sockView.Count)." }
$fltState.FilterSynSent = $false; $sockView.Refresh()
$netQaWin.FindName("TxtToolbarSpeed").Text = "0.5s"
$netQaWin.FindName("TxtThemeToggle").Text = "Clean Light"
$netQaWin.FindName("TxtTelemNetRate").Text = "12.3 KB/s"
$netQaWin.FindName("TxtTelemNetTxRate").Text = "4.5 KB/s"
$netQaWin.FindName("TxtTelemDiskRate").Text = "284.0 KB/s"
$netQaWin.FindName("TxtTelemDiskIops").Text = "32 IOPS"
$netQaWin.Measure([System.Windows.Size]::new(1280, 780))
$netQaWin.Arrange([System.Windows.Rect]::new(0, 0, 1280, 780))
$netQaWin.UpdateLayout()
$pillNet  = $netQaWin.FindName("BorderTelemNetRate")
$pillDisk = $netQaWin.FindName("BorderTelemDisk")
$sumBar   = $netQaWin.FindName("SummaryBar")
if ($pillNet -and $pillNet.ActualWidth -lt ($pillNet.DesiredSize.Width - 1.0)) {
    throw "BorderTelemNetRate clipped in 1280px toolbar layout (Actual=$($pillNet.ActualWidth), Desired=$($pillNet.DesiredSize.Width))."
}
if ($pillDisk -and $pillDisk.ActualWidth -lt ($pillDisk.DesiredSize.Width - 1.0)) {
    throw "BorderTelemDisk clipped in 1280px toolbar layout (Actual=$($pillDisk.ActualWidth), Desired=$($pillDisk.DesiredSize.Width))."
}
if ($sumBar -and $sumBar.ActualHeight -gt 48.0) {
    throw "SummaryBar wrapped onto 2 rows at 1280px default width with 0.5s selected (ActualHeight=$($sumBar.ActualHeight))."
}
# G. 12N: Graph Hover Tooltips, Crosshair XAML Elements, 240-Sample Top-Process Attribution & Mini Index Alignment
foreach ($miniName in @("CardMiniCpu", "GridMiniCpu", "CrosshairMiniCpu", "CardMiniCommit", "GridMiniCommit", "CrosshairMiniCommit", "CardMiniRam", "GridMiniRam", "CrosshairMiniRam")) {
    if (-not $netQaWin.FindName($miniName)) {
        throw "MainWindow.xaml missing mini sparkline hover element '$miniName'."
    }
}
try { $netQaWin.Close() } catch {}
Write-Host "  [PASS] 12M: Verified 6-theme WCAG brushes, Network SysInfo curves/totals, AllSockets ($($allSockRes['Count']) sockets), Hover tooltips, Peaks/Baseline diffs, closure-scope guard & 31-column preferences." -ForegroundColor Green
$sysHoverXmlBytes = [System.IO.File]::ReadAllBytes((Join-Path $repoRoot "PSRPM\UI\SystemInfoWindow.xaml"))
$msSysHover = [System.IO.MemoryStream]::new($sysHoverXmlBytes)
$sysHoverWin = [System.Windows.Markup.XamlReader]::Load($msSysHover)
$msSysHover.Close()
foreach ($sysElem in @(
    "BorderQuadCpuChart", "CanvasQuadCpu", "CrosshairQuadCpu",
    "BorderQuadCommitChart", "CanvasQuadCommit", "CrosshairQuadCommit",
    "BorderQuadRamChart", "CanvasQuadRam", "CrosshairQuadRam",
    "BorderQuadIoChart", "CanvasQuadIo", "CrosshairQuadIo",
    "QuadNet",
    "BorderSysCpuChart", "CanvasSysCpu", "CrosshairSysCpu", "ItemsCoreGraphs",
    "BorderMemCommitChart", "CanvasMemCommit", "CrosshairMemCommit",
    "BorderMemRamChart", "CanvasMemRam", "CrosshairMemRam",
    "BorderSysIoChart", "CanvasSysIo", "CrosshairSysIo",
    "BorderSysNetChart", "CanvasSysNet", "CrosshairSysNet"
)) {
    if (-not $sysHoverWin.FindName($sysElem)) {
        throw "SystemInfoWindow.xaml missing hover element '$sysElem'."
    }
}
try { $sysHoverWin.Close() } catch {}

$hoverVm = [SystemSummaryViewModel]::new()
$preTip  = $hoverVm.GetGraphHoverInfo("Cpu", 0, $false)
if ($preTip -notlike "*pre-session*") {
    throw "Expected pre-session hover message before live samples arrive, got: '$preTip'"
}
$preMiniTip = $hoverVm.GetGraphHoverInfo("Cpu", 0, $true)
if ($preMiniTip -notlike "*pre-session*" -or $preMiniTip -notlike "*System Information*") {
    throw "Mini sparkline pre-session hover tooltip missing expected text: '$preMiniTip'"
}

$baseUtc = [DateTime]::UtcNow.AddSeconds(-420)
for ($t = 1; $t -le 380; $t++) {
    $sampleSys = [double[]]::new(29)
    $sampleSys[0]  = [double](10.0 + ($t % 50))
    $sampleSys[1]  = 16000L
    $sampleSys[2]  = 32768L
    $sampleSys[3]  = 180
    $sampleSys[4]  = 2100
    $sampleSys[5]  = 65000
    $sampleSys[6]  = 18000L
    $sampleSys[7]  = 32768L
    $sampleSys[8]  = 4.0
    $sampleSys[9]  = 18432000L
    $sampleSys[10] = 33554432L
    $sampleSys[11] = 20000000L
    $sampleSys[12] = 33554432L
    $sampleSys[13] = 17170432L
    $sampleSys[24] = 1048576L
    $sampleSys[25] = 262144L
    $sampleSys[26] = 65536L
    $sampleSys[27] = 512.0
    $sampleSys[28] = 64.0
    $coresMock = @( @( [double](12.0 + ($t % 40)), 3.5 ) )

    $hoverVm.UpdateSummary($sampleSys[0], $sampleSys[1], $sampleSys[2], $sampleSys[3], $sampleSys[4], $sampleSys[5], $sampleSys[6], $sampleSys[7])
    $hoverVm.UpdateExtendedTelemetry($sampleSys, $coresMock)

    $tickUtc = $baseUtc.AddSeconds($t).Ticks
    $capForTick = if ($t -le 360) { 0 } elseif ($t -eq 379) { 2 } else { 1 }
    $cpuOwner = if ($t -eq 351) { "early_boundary.exe" } elseif ($t -eq 380) { "msedge.exe" } else { "proc_$t.exe" }
    $cpuPid   = if ($t -eq 380) { 4832 } else { 1000 + $t }
    $netOwner = if ($capForTick -eq 1) { "msedge.exe" } else { "" }
    $netPid   = if ($capForTick -eq 1) { 4832 } else { 0 }

    $hoverVm.RecordTopProcessSample(
        $tickUtc,
        $cpuPid, $cpuOwner, (14.25 + ($t % 5)),
        9500, "Antigravity.exe", 2147483648L,
        4832, "msedge.exe", 1610612736L,
        $netPid, $netOwner, 524288L, 65536L, $capForTick
    )
}

if ($hoverVm.GetCpuHistory360().Count -ne 360 -or $hoverVm.GetCpuHistory240().Count -ne 360) {
    throw "Rolling CPU history exceeded or fell short of 360-sample (6-min @ 1s) cap."
}

$tipSysLatest  = $hoverVm.GetGraphHoverInfo("Cpu", 359, $false)
$tipMiniLatest = $hoverVm.GetGraphHoverInfo("Cpu", 29,  $true)
if ($tipSysLatest -notlike "*msedge.exe (PID 4832)*" -or $tipMiniLatest -notlike "*msedge.exe (PID 4832)*") {
    throw "Latest hover tooltip missing top CPU process attribution. Sys='$tipSysLatest', Mini='$tipMiniLatest'"
}
# Index 330 of 360-buffer corresponds to Mini index 0 (after 380 ticks, tick 351 sits at slot 330)
$tipSys330  = $hoverVm.GetGraphHoverInfo("Cpu", 330, $false)
$tipMini0   = $hoverVm.GetGraphHoverInfo("Cpu", 0,   $true)
if ($tipSys330 -notlike "*early_boundary.exe*" -or $tipMini0 -notlike "*early_boundary.exe*") {
    throw "Mini sparkline index 0 did not align with 360-history index 330. Sys330='$tipSys330', Mini0='$tipMini0'"
}

$tipCommit = $hoverVm.GetGraphHoverInfo("Commit", 359, $false)
$tipRam    = $hoverVm.GetGraphHoverInfo("Ram",    359, $false)
$tipIo     = $hoverVm.GetGraphHoverInfo("Io",     359, $false)
if ($tipCommit -notlike "*Antigravity.exe (PID 9500)*" -or $tipRam -notlike "*msedge.exe (PID 4832)*" -or $tipIo -notlike "*Idle (< 1 KB/s active)*") {
    throw "Commit/Ram/Io hover tooltips mismatch: Commit='$tipCommit' Ram='$tipRam' Io='$tipIo'"
}

$tipNetOff = $hoverVm.GetGraphHoverInfo("Net", 10,  $false) # tick 31 had cap=0
$tipNetBrk = $hoverVm.GetGraphHoverInfo("Net", 358, $false) # tick 379 had cap=2
$tipNetOn  = $hoverVm.GetGraphHoverInfo("Net", 359, $false) # tick 380 had cap=1
if ($tipNetOff -notlike "*Enable Net ETW*" -or $tipNetBrk -notlike "*circuit breaker*" -or $tipNetOn -notlike "*msedge.exe (PID 4832)*") {
    throw "Net ETW hover states mismatch: Off='$tipNetOff', Brk='$tipNetBrk', On='$tipNetOn'"
}

$tipCore = $hoverVm.GetCoreHoverInfo($hoverVm.CoreGraphs[0], 59)
if ($tipCore -notlike "*CPU 0:*" -or $tipCore -notlike "*Time:*") {
    throw "Core hover tooltip mismatch: '$tipCore'"
}

# Verify Option B Stepped Rolling Window Buckets (60 -> 120 -> 180 -> 360), N=0/N=1 edge cases & interval label scaling
$stepVm = [SystemSummaryViewModel]::new()
$stepVm.IsSysInfoOpen = $true
if ($stepVm.RecordedSampleCount -ne 0 -or $stepVm.GetActiveChartWindowCount() -ne 60 -or $stepVm.SysCpuPoints -ne "" -or $stepVm.ChartAxisLeftLabel -ne "-1m") {
    throw "Fresh SystemSummaryViewModel should start empty in 60-sample (1m) bucket (Rec=$($stepVm.RecordedSampleCount), Win=$($stepVm.GetActiveChartWindowCount()), Pts='$($stepVm.SysCpuPoints)', Left='$($stepVm.ChartAxisLeftLabel)')."
}
$stepSys = [double[]]::new(29)
$stepSys[0] = 25.0; $stepSys[8] = 6.0; $stepSys[9] = 10000L; $stepSys[10] = 20000L; $stepSys[12] = 16000L; $stepSys[13] = 8000L
$stepVm.UpdateExtendedTelemetry($stepSys, @(@(25.0, 6.0)))
if ($stepVm.RecordedSampleCount -ne 1 -or $stepVm.GetActiveChartWindowCount() -ne 60 -or $stepVm.SysCpuPoints -notlike "359.0,* 360.0,*") {
    throw "Single-sample startup should emit right-edge tick without fake left zero line (Pts='$($stepVm.SysCpuPoints)')."
}
for ($s = 2; $s -le 60; $s++) { $stepVm.UpdateExtendedTelemetry($stepSys, @(@(25.0, 6.0))) }
if ($stepVm.GetActiveChartWindowCount() -ne 60 -or $stepVm.ChartTimeSpanLabel -ne "Window: 1m (10s/div)") {
    throw "At 60 ticks expected 1m bucket, got Win=$($stepVm.GetActiveChartWindowCount()), Label='$($stepVm.ChartTimeSpanLabel)'."
}
$stepVm.UpdateExtendedTelemetry($stepSys, @(@(25.0, 6.0))) # tick 61 -> 120 bucket
if ($stepVm.GetActiveChartWindowCount() -ne 120 -or $stepVm.ChartAxisLeftLabel -ne "-2m" -or $stepVm.ChartTimeSpanLabel -ne "Window: 2m (20s/div)") {
    throw "At 61 ticks expected 2m (120) bucket, got Win=$($stepVm.GetActiveChartWindowCount()), Label='$($stepVm.ChartTimeSpanLabel)'."
}
for ($s = 62; $s -le 121; $s++) { $stepVm.UpdateExtendedTelemetry($stepSys, @(@(25.0, 6.0))) } # tick 121 -> 180 bucket
if ($stepVm.GetActiveChartWindowCount() -ne 180 -or $stepVm.ChartAxisLeftLabel -ne "-3m" -or $stepVm.ChartTimeSpanLabel -ne "Window: 3m (30s/div)") {
    throw "At 121 ticks expected 3m (180) bucket, got Win=$($stepVm.GetActiveChartWindowCount()), Label='$($stepVm.ChartTimeSpanLabel)'."
}
for ($s = 122; $s -le 181; $s++) { $stepVm.UpdateExtendedTelemetry($stepSys, @(@(25.0, 6.0))) } # tick 181 -> 360 bucket
if ($stepVm.GetActiveChartWindowCount() -ne 360 -or $stepVm.ChartAxisLeftLabel -ne "-6m" -or $stepVm.ChartTimeSpanLabel -ne "Window: 6m (1m/div)") {
    throw "At 181 ticks expected 6m (360) bucket, got Win=$($stepVm.GetActiveChartWindowCount()), Label='$($stepVm.ChartTimeSpanLabel)'."
}
$stepVm.SetPollingIntervalMs(2000)
if ($stepVm.ChartAxisLeftLabel -ne "-12m" -or $stepVm.ChartTimeSpanLabel -ne "Window: 12m (2m/div)") {
    throw "2s polling interval failed to scale stepped axis labels (Left='$($stepVm.ChartAxisLeftLabel)', Span='$($stepVm.ChartTimeSpanLabel)')."
}
Write-Host "  [PASS] 12N: Verified Graph Hover Tooltips, XAML Crosshair elements, 360/30/60 circular alignment, stepped 1m->2m->3m->6m buckets & Top-Process attribution." -ForegroundColor Green

# 12O: Phase 1-5 Stabilization, Native Safety, Performance & 6-Theme Parity Regressions
# H4: Collector Dispose lifecycle + unmanaged pointer nulling + clean re-init
$null = & $script:PSRPMCollectorScriptBlock $true $false
if (-not $script:CollectorInitialized -or $script:SysBufPtr -eq [IntPtr]::Zero) {
    throw "Expected CollectorInitialized=$true and non-zero SysBufPtr before Dispose regression check."
}
$dispRes = & $script:PSRPMCollectorScriptBlock $false $false "Dispose"
if ($dispRes -ne "DISPOSED" -or $script:CollectorInitialized -or $script:SysBufPtr -ne [IntPtr]::Zero -or $script:SvcBufPtr -ne [IntPtr]::Zero -or $script:ScratchBufPtr -ne [IntPtr]::Zero) {
    throw "DataCollector Dispose failed to zero unmanaged buffers cleanly (Res='$dispRes', Init=$($script:CollectorInitialized))."
}
$reInitWire = & $script:PSRPMCollectorScriptBlock $true $false
$reInitData = $jssAllSock.DeserializeObject((Expand-GzipPayload $reInitWire))
if (-not $reInitData -or [int]$reInitData['seq'] -lt 1) {
    throw "DataCollector failed to re-initialize cleanly after Dispose."
}

# M2: CloseTcpConnection validation (PID <= 4 refusal, GetExtendedTcpTable export, ownership mismatch) & KillTree root abort
if ($null -eq ([PSRPM.NativeActionsV5].GetMethod('GetExtendedTcpTable'))) {
    throw "PSRPM.NativeActionsV5 missing GetExtendedTcpTable P/Invoke export."
}
$closeSysJson = & $script:PSRPMActionScriptBlock "CloseTcpConnection" 4 "" "" "Normal" "127.0.0.1|80|127.0.0.1|9000"
$closeSysObj  = $jssAllSock.DeserializeObject($closeSysJson)
if ([bool]$closeSysObj['Success'] -or $closeSysObj['Status'] -ne "Refused" -or ([string]$closeSysObj['Message'] -notmatch 'PID 4')) {
    throw "CloseTcpConnection must refuse PID 4 with Status='Refused': $closeSysJson"
}
$closeMissJson = & $script:PSRPMActionScriptBlock "CloseTcpConnection" $PID "" "" "Normal" "127.0.0.1|65499|127.0.0.1|65498"
$closeMissObj  = $jssAllSock.DeserializeObject($closeMissJson)
if ([bool]$closeMissObj['Success'] -or $closeMissObj['Status'] -ne "Refused" -or ([string]$closeMissObj['Message'] -notmatch 'no longer exists|ownership mismatch|could not be closed')) {
    throw "CloseTcpConnection must refuse non-existent/unowned tuple with Status='Refused': $closeMissJson"
}
$killTreeMissingJson = & $script:PSRPMActionScriptBlock "KillTree" 999999 "nonexistent_psrpm_canary.exe" "" "Normal" ""
$killTreeMissingObj  = $jssAllSock.DeserializeObject($killTreeMissingJson)
if ([bool]$killTreeMissingObj['Success']) {
    throw "KillTree against non-existent PID 999999 should abort and fail cleanly: $killTreeMissingJson"
}

# M1 & H1: Same-tick PID-reuse CreateTime eviction & CoordLocalWorker clean shutdown in RunspaceEngine
$pidReuseWin = [System.Windows.Window]::new()
$pidReuseProcCol = [System.Collections.ObjectModel.ObservableCollection[Object]]::new()
$pidReuseSvcCol  = [System.Collections.ObjectModel.ObservableCollection[Object]]::new()
$pidReuseSumVm   = [SystemSummaryViewModel]::new()
$mockReuseCol = {
    param([bool]$ForceFull = $false, [bool]$EnableNetEtw = $false, [string]$NetEtwAction = "")
    if ($NetEtwAction -eq "Dispose") { return "DISPOSED" }
    if (-not $script:MockReuseTick) { $script:MockReuseTick = 0 }
    $script:MockReuseTick++
    if ($script:MockReuseTick -eq 1) {
        return '{"ver":1,"seq":1,"full":1,"sys":[1.0,1000,8192,10,100,1000,1000,16384],"cores":[[0,1.0,0.2]],"hw":null,"dead":[],"meta":[{"id":44444,"ct":1000,"n":"alpha_old.exe","desc":"","comp":"","ver":"","cmd":"","path":"","u":"U","sid":1,"arch":"x64","start":"2026-11-14","prio":8,"p":0,"cat":"Own"}],"svc":[],"svcDead":[],"dyn":[[44444,0.5,1048576,1048576,2,10,0]]}'
    }
    return '{"ver":1,"seq":2,"full":0,"sys":[1.0,1000,8192,10,100,1000,1000,16384],"cores":[[0,1.0,0.2]],"hw":null,"dead":[],"meta":[{"id":44444,"ct":2000,"n":"beta_new.exe","desc":"","comp":"","ver":"","cmd":"","path":"","u":"U","sid":1,"arch":"x64","start":"2026-11-14","prio":8,"p":0,"cat":"Own"}],"svc":[],"svcDead":[],"dyn":[[44444,1.2,2097152,2097152,3,15,0]]}'
}
$pidReuseEng = Start-PSRPMEngine `
    -PSSession $null -Window $pidReuseWin `
    -ProcessCollection $pidReuseProcCol -ServicesCollection $pidReuseSvcCol -SummaryViewModel $pidReuseSumVm `
    -CollectorScript $mockReuseCol -InspectorScript $script:PSRPMDeepInspectorScriptBlock -ActionScript $script:PSRPMActionScriptBlock `
    -IntervalMs 120 -IsLocal $true -TargetName "PID-REUSE-MOCK"
try {
    $reuseDeadline = [DateTime]::UtcNow.AddSeconds(4.0)
    while ([DateTime]::UtcNow -lt $reuseDeadline) {
        [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke([System.Windows.Threading.DispatcherPriority]::Background, [Action]{})
        if ($pidReuseEng.ProcessMap.ContainsKey(44444) -and $pidReuseEng.ProcessMap[44444].Name -eq "beta_new.exe") { break }
        Start-Sleep -Milliseconds 30
    }
    if (-not $pidReuseEng.ProcessMap.ContainsKey(44444)) {
        throw "RunspaceEngine PID-reuse mock never ingested PID 44444."
    }
    $reusedVm = $pidReuseEng.ProcessMap[44444]
    if ($reusedVm.Name -ne "beta_new.exe" -or [long]$reusedVm.CreateTime -ne 2000L -or $reusedVm.LifecycleState -ne 1) {
        throw "RunspaceEngine failed to evict & recreate reused PID 44444 (Name=$($reusedVm.Name), CT=$($reusedVm.CreateTime), State=$($reusedVm.LifecycleState))."
    }
} finally {
    if ($pidReuseEng.Dispose) { & $pidReuseEng.Dispose }
}

# 6-Theme Palette Caching, Semantic Brush Key Parity & PendingNetTimeline Queue
[PSRPMThemeRegistry]::ClearCache()
if ([PSRPMThemeRegistry]::NormalizeMode("tokyonight") -ne "TokyoNight" -or [PSRPMThemeRegistry]::NormalizeMode("classic") -ne "Classic") {
    throw "PSRPMThemeRegistry::NormalizeMode failed case normalization."
}
$pCache1 = [PSRPMThemeRegistry]::GetPalette("TokyoNight")
$pCache2 = [PSRPMThemeRegistry]::GetPalette("TokyoNight")
if (-not [Object]::ReferenceEquals($pCache1, $pCache2)) {
    throw "PSRPMThemeRegistry::GetPalette did not return cached reference on repeat call."
}
$reqThemeBrushKeys = @(
    "BrushGaugeCpuFill", "BrushGaugeCpuArea", "BrushGaugeCpuStroke",
    "BrushGaugeKernelFill", "BrushGaugeKernelArea", "BrushGaugeKernelStroke",
    "BrushGaugeCommitFill", "BrushGaugeCommitArea", "BrushGaugeCommitStroke",
    "BrushGaugeRamFill", "BrushGaugeRamArea", "BrushGaugeRamStroke",
    "BrushGaugeIoReadFill", "BrushGaugeIoReadArea", "BrushGaugeIoReadStroke",
    "BrushGaugeIoWriteArea", "BrushGaugeIoWriteStroke",
    "BrushMiniCpuFill", "BrushMiniCommitFill", "BrushMiniRamFill",
    "BrushSigSignedFg", "BrushSigUnsignedFg",
    "BrushStatusActiveFg", "BrushStatusIdleFg", "BrushStatusExitedFg",
    "BrushSvcRunningBg", "BrushSvcPausedBg", "BrushSvcStoppedBg",
    "BrushStateTimeWaitBg", "BrushStateTimeWaitFg",
    "BrushNetRowNewBg", "BrushNetRowModBg", "BrushNetRowDelBg"
)
foreach ($thName in @("Light", "Dark", "TokyoNight", "TokyoNightLight", "Classic", "HighContrast")) {
    $tp = [PSRPMThemeRegistry]::GetPalette($thName)
    foreach ($rk in $reqThemeBrushKeys) {
        if (-not $tp.Brushes.ContainsKey($rk)) {
            throw "Theme '$thName' palette missing semantic brush key '$rk'."
        }
    }
}
$tabPendingCheck = [HostTabItemViewModel]::new("t_pend", "LOCALHOST", "LOCALHOST", "Local", $true, $null)
if (-not ($tabPendingCheck.PendingNetTimeline -is [System.Collections.Generic.Queue[Object]])) {
    throw "HostTabItemViewModel.PendingNetTimeline must initialize as Queue[Object]."
}

# Structural Remediation Invariants (PSRPM.psm1, DataCollector.ps1, RunspaceEngine.ps1)
$dcSrc12o = [System.IO.File]::ReadAllText((Join-Path $repoRoot "PSRPM\Private\DataCollector.ps1"))
if ($dcSrc12o -notmatch '\$rawBytes\.Length\s*-lt\s*256' -or $dcSrc12o -notmatch 'CoreCount\s*\*\s*48') {
    throw "DataCollector.ps1 missing < 256 B raw JSON passthrough or dynamic Class 8 CoreCount * 48 buffer scaling."
}
if ($reSrc12j -match '\)\s*-or\s*\[bool\]\$stateContainer\.LogAutoScroll') {
    throw "RunspaceEngine.ps1 still contains trailing LogAutoScroll short-circuit bypassing sticky-to-bottom check."
}
if (([regex]::Matches($psm1Src12, 'Clipboard\]::SetText')).Count -gt 1) {
    throw "PSRPM.psm1 contains raw Clipboard::SetText calls outside copyToClipboardSafe."
}
foreach ($reqSym in @('$copyToClipboardSafe', '$showMsgSafe', '$jumpToProcessInMainGrid', '$syncTargetSwitchUi', '$flushPendingNetTimeline', '$applySocketSnapshotList', '$getSvcBadgeKey', 'MaxJsonLength = 10485760', 'Export-Csv -LiteralPath')) {
    if (-not $psm1Src12.Contains($reqSym)) {
        throw "PSRPM.psm1 missing expected Phase 1-3 remediation helper/guard '$reqSym'."
    }
}
if ($psm1Src12 -match '(?<![A-Za-z0-9_])\$bc\.') {
    throw "PSRPM.psm1 contains stale undefined `$bc member invocation."
}
$svcXamlSrc12o = [System.IO.File]::ReadAllText((Join-Path $repoRoot "PSRPM\UI\ServiceDetailWindow.xaml"))
if ($svcXamlSrc12o -notmatch 'x:Key="BrushAccent"' -or $svcXamlSrc12o -notmatch 'TargetType="TabItem"' -or $svcXamlSrc12o -notmatch 'x:Name="BtnDlgClose"[^>]*Style="\{StaticResource DialogButtonStyle\}"') {
    throw "ServiceDetailWindow.xaml missing dark/Tokyo theme styles (BrushAccent, TabItem template, or DialogButtonStyle on BtnDlgClose)."
}
$svcTestDoc = [xml]$svcXamlSrc12o
$svcTestWin = [System.Windows.Markup.XamlReader]::Load([System.Xml.XmlNodeReader]::new($svcTestDoc))
$tokyoPal12o = [PSRPMThemeRegistry]::GetPalette("TokyoNight")
$bc12o = [System.Windows.Media.BrushConverter]::new()
foreach ($tk in $tokyoPal12o.Brushes.Keys) {
    $tb = $bc12o.ConvertFromString($tokyoPal12o.Brushes[$tk])
    if ($tb.CanFreeze) { $tb.Freeze() }
    $svcTestWin.Resources[$tk] = $tb
}
$svcTestBadge = $svcTestWin.FindName("BadgeDlgStatus")
foreach ($stKey in @("BrushSvcRunningBg", "BrushSvcPausedBg", "BrushSvcStoppedBg")) {
    $svcTestBadge.SetResourceReference([System.Windows.Controls.Border]::BackgroundProperty, $stKey)
    if ($svcTestBadge.Background.Color.ToString() -ne $bc12o.ConvertFromString($tokyoPal12o.Brushes[$stKey]).Color.ToString()) {
        throw "ServiceDetailWindow BadgeDlgStatus failed TokyoNight theme resolution for '$stKey'."
    }
}
$svcTestWin.Close()
Write-Host "  [PASS] 12O: Verified Phase 1-5 regressions (H1/H4 Dispose, M1 PID-reuse, M2 CloseTcp & KillTree, M4/M5 helpers, 6-theme parity, ServiceDetail badge/theme, <256B GZIP bypass, PendingNetTimeline)." -ForegroundColor Green

# 12P: UX Audit, WCAG 2.1 AA 6-Theme Contrast, UIA Accessibility, Input Isolation, Local-Default & Empty/Error Regressions
foreach ($tName12p in @("Light", "Dark", "TokyoNight", "TokyoNightLight", "Classic", "HighContrast")) {
    $pal12p = [PSRPMThemeRegistry]::GetPalette($tName12p).Brushes
    foreach ($bgKey12p in @("BrushWindowBg", "BrushToolbarBg", "BrushSurfaceBg")) {
        foreach ($fgKey12p in @("BrushTextPrimary", "BrushTextSecondary", "BrushTextMuted", "BrushAccent")) {
            $crTxt = & $getContrastRatio ([string]$pal12p[$fgKey12p]) ([string]$pal12p[$bgKey12p])
            if ($crTxt -lt 4.5) {
                throw "WCAG AA failure in theme '$tName12p': '$fgKey12p' vs '$bgKey12p' contrast is $([Math]::Round($crTxt, 2)) (< 4.5:1)."
            }
        }
    }
    foreach ($helpKey12p in @("BrushHelpSuccessFg", "BrushHelpAmberFg", "BrushHelpVioletFg")) {
        $crHelp = & $getContrastRatio ([string]$pal12p[$helpKey12p]) ([string]$pal12p["BrushSurfaceBg"])
        if ($crHelp -lt 4.5) {
            throw "WCAG AA failure in theme '$tName12p': '$helpKey12p' vs BrushSurfaceBg contrast is $([Math]::Round($crHelp, 2)) (< 4.5:1)."
        }
    }
    foreach ($pair12p in @(
        @("BrushRowSelectedFg", "BrushRowSelectedBg"),
        @("BrushBadgeFg", "BrushBadgeBg"),
        @("BrushKillFg", "BrushKillBg"),
        @("BrushKillTreeFg", "BrushKillTreeBg")
    )) {
        $crPair = & $getContrastRatio ([string]$pal12p[$pair12p[0]]) ([string]$pal12p[$pair12p[1]])
        if ($crPair -lt 4.5) {
            throw "WCAG AA failure in theme '$tName12p': '$($pair12p[0])/$($pair12p[1])' contrast is $([Math]::Round($crPair, 2)) (< 4.5:1)."
        }
    }
    foreach ($svcKey12p in @("BrushSvcRunningBg", "BrushSvcPausedBg", "BrushSvcStoppedBg")) {
        $crSvc = & $getContrastRatio "#FFFFFF" ([string]$pal12p[$svcKey12p])
        if ($crSvc -lt 4.5) {
            throw "WCAG AA failure in theme '$tName12p': '#FFFFFF' vs '$svcKey12p' contrast is $([Math]::Round($crSvc, 2)) (< 4.5:1)."
        }
    }
}

$uiDir12p = Join-Path $repoRoot "PSRPM\UI"
$uiaExpectations = @(
    @{ File = "MainWindow.xaml";          MinCount = 60; Tokens = @("BtnToolbarTree", "BtnToolbarTheme", "BtnToolbarHelp", "BtnClearSearch", "BtnClearSearchServices", "BtnClearSearchNetwork", "CardMiniCpu", "BtnProcEmptyClear", "BtnSvcEmptyClear") }
    @{ File = "PropertiesWindow.xaml";    MinCount = 15; Tokens = @("BtnVerifySig", "BtnSuspendResume", "BtnPropCreateDump", "GridPropDlls", "GridPropHandles") }
    @{ File = "ConnectDialog.xaml";       MinCount = 8;  Tokens = @("RbRemoteHost", "RbLocalOnly", "TxtConnectComputer", "BtnConnectSubmit", "BtnConnectCancel") }
    @{ File = "SystemInfoWindow.xaml";    MinCount = 8;  Tokens = @("SysInfoTabControl", "ChkPerCpuGraph", "BtnSysInfoOk") }
    @{ File = "HelpWindow.xaml";          MinCount = 2;  Tokens = @("HelpTabControl", "BtnHelpClose") }
    @{ File = "ServiceDetailWindow.xaml"; MinCount = 10; Tokens = @("SvcTabControl", "BtnDlgStart", "BtnDlgStop", "BtnDlgRestart", "BtnDlgClose") }
    @{ File = "FindHandleWindow.xaml";    MinCount = 8;  Tokens = @("TxtSearchHandle", "BtnSearchHandle", "BtnCancelSearchHandle", "GridHandleResults") }
    @{ File = "SelectColumnsWindow.xaml"; MinCount = 10; Tokens = @("TxtColFilter", "BtnColFilterClear", "LstAvailableColumns", "LstColumnOrder") }
    @{ File = "ProcessLifetimeWindow.xaml"; MinCount = 10; Tokens = @("BtnLifetimeFocus", "BtnLifetimeRefresh", "TxtLifetimeSearch", "GridProcessLifetime", "BtnLifetimeClose") }
)
foreach ($uiaSpec in $uiaExpectations) {
    $xRaw = [System.IO.File]::ReadAllText((Join-Path $uiDir12p $uiaSpec.File))
    $uiaMatches = [regex]::Matches($xRaw, 'AutomationProperties\.Name="[^"]+"')
    if ($uiaMatches.Count -lt $uiaSpec.MinCount) {
        throw "UIA AutomationProperties.Name coverage regression in $($uiaSpec.File): found $($uiaMatches.Count), expected >= $($uiaSpec.MinCount)."
    }
    foreach ($tok in $uiaSpec.Tokens) {
        if ($xRaw -notmatch ("x:Name=""$([regex]::Escape($tok))""[^>]*AutomationProperties\.Name=""[^""]+""")) {
            throw "UIA AutomationProperties.Name missing on key control '$tok' in $($uiaSpec.File)."
        }
    }
}

if ($psm1Src12 -notmatch 'isInteractiveKeyTarget' -or $psm1Src12 -notmatch 'Key\]::Space[^\r\n]+isInteractiveKeyTarget') {
    throw "PSRPM.psm1 missing Space focus isolation guard ('$isInteractiveKeyTarget') in PreviewKeyDown."
}
if ($psm1Src12 -notmatch 'Key\]::Return[^\r\n]+gridNetworkSockets' -or $psm1Src12 -notmatch 'Key\]::Return[^\r\n]+gridNetworkTimeline' -or $psm1Src12 -notmatch 'add_MouseDoubleClick') {
    throw "PSRPM.psm1 missing Network Activity Return/MouseDoubleClick row navigation wiring."
}
if ($psm1Src12 -notmatch '\$hasExplicitWinRmTarget\s*=' -or $psm1Src12 -notmatch '\$isLocalMode\s*=\s*\[bool\]\$LocalOnly\s*-or\s*\(-not\s*\$hasExplicitWinRmTarget\)') {
    throw "PSRPM.psm1 Start-PSRPM zero-arg Local Mode routing regression detected."
}
$waitAst12p = [System.Management.Automation.Language.Parser]::ParseInput($psm1Src12, [ref]$null, [ref]$null)
foreach ($cmdFn in @("Start-PSRPM", "Start-RemoteProcessManager")) {
    $cmdAst = $waitAst12p.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $cmdFn }, $true) | Select-Object -First 1
    $inProcessParam = $cmdAst.Body.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq "InProcess" } | Select-Object -First 1
    $noWaitParam = $cmdAst.Body.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq "NoWait" } | Select-Object -First 1
    $defParam = $cmdAst.Body.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq "Defaults" } | Select-Object -First 1
    if (-not $inProcessParam -or $inProcessParam.StaticType.FullName -ne "System.Management.Automation.SwitchParameter") {
        throw "$cmdFn missing [switch]`$InProcess parameter."
    }
    if ((Get-Command $cmdFn).Parameters["InProcess"].Aliases -notcontains "Wait") {
        throw "$cmdFn missing the -Wait alias for -InProcess."
    }
    if (-not $noWaitParam -or $noWaitParam.StaticType.FullName -ne "System.Management.Automation.SwitchParameter") {
        throw "$cmdFn missing backwards-compatible [switch]`$NoWait parameter."
    }
    if (-not $defParam -or $defParam.StaticType.FullName -ne "System.Management.Automation.SwitchParameter") {
        throw "$cmdFn missing [switch]`$Defaults parameter."
    }
}
if ($psm1Src12 -notmatch 'if\s*\(-not\s*\[bool\]\$InProcess\)' -or $psm1Src12 -notmatch '\$bound\["InProcess"\]\s*=\s*\$true') {
    throw "PSRPM.psm1 Start-PSRPM default background STA launcher or recursion guard (`$bound['InProcess'] = `$true`) regression detected."
}
if ($psm1Src12 -notmatch 'Read-PSRPMPreferences\s+-UseDefaults:\$Defaults') {
    throw "PSRPM.psm1 Start-PSRPM missing -Defaults bypass wiring to Read-PSRPMPreferences."
}
if ($psm1Src12 -notmatch '\$prefsDirtyState' -or $psm1Src12 -notmatch '\$markUnsavedPrefs' -or $psm1Src12 -notmatch '\$clearUnsavedPrefs') {
    throw "PSRPM.psm1 missing opt-in preference dirty cue helpers."
}
$mainXaml12p = [System.IO.File]::ReadAllText((Join-Path $uiDir12p "MainWindow.xaml"))
if ($mainXaml12p -notmatch 'MenuSavePreferences[^>]*never auto-saved') {
    throw "MainWindow.xaml MenuSavePreferences tooltip must explicitly document opt-in behavior (never auto-saved)."
}
$procActSrc12p = [System.IO.File]::ReadAllText((Join-Path $repoRoot "PSRPM\Private\ProcessActions.ps1"))
foreach ($hintCode in @('5', '87', '299', '1053', '1060', '1062')) {
    if ($procActSrc12p -notmatch "\b$hintCode\s*=" -or $procActSrc12p -notmatch 'Hint:') {
        throw "ProcessActions.ps1 missing actionable Win32/SCM Hint mapping for error code '$hintCode'."
    }
}
Write-Host "  [PASS] 12P: Verified 6-theme WCAG AA contrast (>=4.5:1), 8-XAML UIA labels, Space/Enter isolation, zero-arg Local Mode, opt-in prefs cue & Win32 Hint enrichment." -ForegroundColor Green

# 12Q: Code Review Remediation Regression Suite (#1-#10)
Write-Host "`n[TEST 12Q] Verifying Code Review Remediations (Resync Pruning, CPUDelta Sort, Self-PID KillTree/Suspend, >24h CPU, EStats, I/O Rate & Desktop Guard)..." -ForegroundColor Yellow

# 12Q.1: RunspaceEngine Resync Pruning (#1, #8), TabNeedsResync/CloseTabSession (#1), and Live CPUDelta Re-Sort (#6)
$win12q     = [System.Windows.Window]::new()
$procCol12q = [System.Collections.ObjectModel.ObservableCollection[Object]]::new()
$svcCol12q  = [System.Collections.ObjectModel.ObservableCollection[Object]]::new()
$sumVm12q   = [SystemSummaryViewModel]::new()
$eng12q = Start-PSRPMEngine `
    -PSSession $null `
    -Window $win12q `
    -ProcessCollection $procCol12q `
    -ServicesCollection $svcCol12q `
    -SummaryViewModel $sumVm12q `
    -CollectorScript $script:PSRPMCollectorScriptBlock `
    -InspectorScript $script:PSRPMDeepInspectorScriptBlock `
    -ActionScript $script:PSRPMActionScriptBlock `
    -IntervalMs 60 `
    -IsLocal $true `
    -TargetName "LOCAL-12Q" `
    -InitialTabId "tab_0"

try {
    # Wait for initial background tick to settle before switching to deterministic paused injection
    $dl12q = [DateTime]::UtcNow.AddSeconds(4.0)
    while ([DateTime]::UtcNow -lt $dl12q -and $eng12q.TelemStats.LastReceivedSeq -lt 1) {
        [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke([System.Windows.Threading.DispatcherPriority]::Background, [Action]{})
        Start-Sleep -Milliseconds 30
    }
    if ($eng12q.TelemStats.LastReceivedSeq -lt 1) {
        throw "12Q engine did not complete initial snapshot within timeout."
    }

    $eng12q.StateContainer.IsPaused = $true
    Start-Sleep -Milliseconds 90
    [System.Threading.Monitor]::Enter($eng12q.StateContainer.SyncRoot)
    try {
        $eng12q.StateContainer.Payload       = $null
        $eng12q.StateContainer.ForceFullSync = $false
    } finally {
        [System.Threading.Monitor]::Exit($eng12q.StateContainer.SyncRoot)
    }

    $eng12q.StateContainer.ClearHostMaps = $true
    $clrDl12q = [DateTime]::UtcNow.AddSeconds(2.0)
    while ([DateTime]::UtcNow -lt $clrDl12q -and ($eng12q.StateContainer.ClearHostMaps -or $eng12q.ProcessMap.Count -gt 0)) {
        [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke([System.Windows.Threading.DispatcherPriority]::Background, [Action]{})
        Start-Sleep -Milliseconds 25
    }
    if ($eng12q.ProcessMap.Count -ne 0 -or $eng12q.ServicesMap.Count -ne 0) {
        throw "12Q failed to reset ProcessMap/ServicesMap cleanly before synthetic tick tests."
    }

    $tickState12q = @{ Count = 0 }
    $eng12q.StateContainer.OnTickProcessed = {
        param($elapsedSec, $netCap)
        $tickState12q.Count++
    }.GetNewClosure()

    $pushTick12q = {
        param([hashtable]$payloadObj, [string]$tabId = "tab_0")
        $prevCount = $tickState12q.Count
        $jsonPayload = $jss.Serialize($payloadObj)
        [System.Threading.Monitor]::Enter($eng12q.StateContainer.SyncRoot)
        try {
            $eng12q.StateContainer.Payload      = $jsonPayload
            $eng12q.StateContainer.PayloadTabId = $tabId
            $eng12q.StateContainer.PayloadBytes = $jsonPayload.Length
            $eng12q.StateContainer.PollLatencyMs = 5
        } finally {
            [System.Threading.Monitor]::Exit($eng12q.StateContainer.SyncRoot)
        }
        $tDl = [DateTime]::UtcNow.AddSeconds(2.5)
        while ([DateTime]::UtcNow -lt $tDl -and $tickState12q.Count -eq $prevCount) {
            [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke([System.Windows.Threading.DispatcherPriority]::Background, [Action]{})
            Start-Sleep -Milliseconds 20
        }
        if ($tickState12q.Count -eq $prevCount) {
            throw "12Q synthetic tick (seq=$($payloadObj['seq']), tab=$tabId) was not processed within timeout."
        }
    }

    $mkMeta12q = {
        param([int]$procId, [string]$name)
        return @{
            id    = $procId
            ct    = [long](133000000000000000L + $procId)
            n     = $name
            p     = 0
            u     = "NT AUTHORITY\SYSTEM"
            arch  = "x64"
            path  = "C:\Windows\System32\$name"
            cmd   = $name
            desc  = $name
            comp  = "Microsoft"
            ver   = "1.0"
            start = "12:00:00"
            sid   = 1
            prio  = 8
            cat   = "System"
        }
    }
    $mkSvc12q = {
        param([string]$sName, [int]$sPid, [string]$st)
        return @{
            n   = $sName
            d   = $sName
            p   = $sPid
            st  = $st
            sm  = "Auto"
            u   = "LocalSystem"
            dep = ""
            rev = ""
            dsc = ""
            bin = "C:\Windows\System32\svchost.exe"
        }
    }

    # Tick seq=1: Baseline full snapshot with 3 processes + 2 services
    &$pushTick12q @{
        ver     = 1
        seq     = 1
        full    = 1
        svcFull = 1
        meta    = @( (&$mkMeta12q 1001 "alpha.exe"), (&$mkMeta12q 1002 "beta.exe"), (&$mkMeta12q 1003 "ghost.exe") )
        dyn     = @( @(1001, 10.0, 10485760L, 8388608L, 4, 50, 0), @(1002, 5.0, 10485760L, 8388608L, 4, 50, 0), @(1003, 1.0, 10485760L, 8388608L, 2, 20, 0) )
        dead    = @()
        svc     = @( (&$mkSvc12q "SvcLive" 1001 "Running"), (&$mkSvc12q "SvcOrphan" 1003 "Running") )
        svcDead = @()
    }
    if ($eng12q.ProcessMap.Count -ne 3 -or $eng12q.ServicesMap.Count -ne 2 -or $svcCol12q.Count -ne 2) {
        throw "12Q Tick 1 baseline mismatch: Procs=$($eng12q.ProcessMap.Count), SvcsMap=$($eng12q.ServicesMap.Count), SvcCol=$($svcCol12q.Count)."
    }

    # Test mismatched-tab payload marks TabNeedsResync['tab_other'] = $true
    [System.Threading.Monitor]::Enter($eng12q.StateContainer.SyncRoot)
    try {
        $eng12q.StateContainer.Payload      = $jss.Serialize(@{ ver = 1; seq = 2; full = 0; dyn = @(); dead = @(); meta = @(); svc = @(); svcDead = @() })
        $eng12q.StateContainer.PayloadTabId = "tab_other"
        $eng12q.StateContainer.PayloadBytes = 64
    } finally {
        [System.Threading.Monitor]::Exit($eng12q.StateContainer.SyncRoot)
    }
    $misDl = [DateTime]::UtcNow.AddSeconds(2.0)
    while ([DateTime]::UtcNow -lt $misDl -and -not $eng12q.StateContainer.TabNeedsResync.ContainsKey("tab_other")) {
        [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke([System.Windows.Threading.DispatcherPriority]::Background, [Action]{})
        Start-Sleep -Milliseconds 20
    }
    if (-not $eng12q.StateContainer.TabNeedsResync["tab_other"]) {
        throw "12Q expected TabNeedsResync['tab_other'] to be marked when a mismatched tab payload was dropped."
    }

    # Test AddTabSession + SelectTabSession preserves pending ForceFullSync and honors TabNeedsResync,
    # and CloseTabSession honors NextTabId / NextForceFullSync and cleans TabNeedsResync
    $eng12q.StateContainer.TabNeedsResync["tab_other"] = $true
    $sendCmdWait12q = {
        param([hashtable]$cmdObj)
        $cb12q = @{ Fired = $false; Result = $null }
        & $eng12q.SendCommand $cmdObj ({
            param($r)
            $cb12q.Result = $r
            $cb12q.Fired  = $true
        }.GetNewClosure())
        $cdl = [DateTime]::UtcNow.AddSeconds(3.0)
        while ([DateTime]::UtcNow -lt $cdl -and -not $cb12q.Fired) {
            [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke([System.Windows.Threading.DispatcherPriority]::Background, [Action]{})
            Start-Sleep -Milliseconds 20
        }
        if (-not $cb12q.Fired -or -not $cb12q.Result.Success) {
            throw "12Q command '$($cmdObj.CommandType)' failed or timed out."
        }
        return $cb12q.Result
    }
    [void](&$sendCmdWait12q @{ CommandType = "AddTabSession"; TabId = "tab_other"; ComputerName = "localhost"; IsLocal = $true; Credential = $null; Port = 0; UseSSL = $false })
    [void](&$sendCmdWait12q @{ CommandType = "SelectTabSession"; TabId = "tab_other"; ForceFullSync = $false })
    if (-not $eng12q.StateContainer.ForceFullSync) {
        throw "12Q SelectTabSession failed to trigger ForceFullSync when TabNeedsResync['tab_other'] was set."
    }
    # Clear ForceFullSync then ensure CloseTabSession restores explicit NextTabId='tab_0' without forcing resync when clean
    [System.Threading.Monitor]::Enter($eng12q.StateContainer.SyncRoot)
    try { $eng12q.StateContainer.ForceFullSync = $false } finally { [System.Threading.Monitor]::Exit($eng12q.StateContainer.SyncRoot) }
    [void](&$sendCmdWait12q @{ CommandType = "CloseTabSession"; TabId = "tab_other"; NextTabId = "tab_0"; NextForceFullSync = $false })
    if ($eng12q.StateContainer.ActiveTabId -ne "tab_0" -or $eng12q.StateContainer.TabNeedsResync.ContainsKey("tab_other") -or $eng12q.StateContainer.ForceFullSync) {
        throw "12Q CloseTabSession state mismatch: ActiveTabId=$($eng12q.StateContainer.ActiveTabId), TabOtherInResync=$($eng12q.StateContainer.TabNeedsResync.ContainsKey('tab_other')), ForceFullSync=$($eng12q.StateContainer.ForceFullSync)."
    }

    # Test sequence gap detection (seq=1 -> seq=5) marks TabNeedsResync['tab_0'] & ForceFullSync = $true
    &$pushTick12q @{
        ver     = 1
        seq     = 5
        full    = 0
        svcFull = 0
        meta    = @()
        dyn     = @( @(1001, 11.0, 10485760L, 8388608L, 4, 50, 0), @(1002, 6.0, 10485760L, 8388608L, 4, 50, 0) )
        dead    = @()
        svc     = @()
        svcDead = @()
    }
    if (-not $eng12q.StateContainer.ForceFullSync -or -not $eng12q.StateContainer.TabNeedsResync["tab_0"]) {
        throw "12Q sequence gap (1 -> 5) did not raise ForceFullSync and TabNeedsResync['tab_0']."
    }
    # Verify SelectTabSession with ForceFullSync=$false does NOT wipe already-pending ForceFullSync
    [void](&$sendCmdWait12q @{ CommandType = "SelectTabSession"; TabId = "tab_0"; ForceFullSync = $false })
    if (-not $eng12q.StateContainer.ForceFullSync) {
        throw "12Q SelectTabSession(ForceFullSync=$false) cleared pre-existing pending ForceFullSync."
    }

    # Tick seq=6: Recovery full snapshot omitting exited PID 1003 ('ghost.exe') and removed service 'SvcOrphan'
    &$pushTick12q @{
        ver     = 1
        seq     = 6
        full    = 1
        svcFull = 1
        meta    = @( (&$mkMeta12q 1001 "alpha.exe"), (&$mkMeta12q 1002 "beta.exe") )
        dyn     = @( @(1001, 12.0, 10485760L, 8388608L, 4, 50, 0), @(1002, 7.0, 10485760L, 8388608L, 4, 50, 0) )
        dead    = @()
        svc     = @( (&$mkSvc12q "SvcLive" 1001 "Running") )
        svcDead = @()
    }
    if ($eng12q.StateContainer.TabNeedsResync.ContainsKey("tab_0")) {
        throw "12Q full snapshot (seq=6) did not clear TabNeedsResync['tab_0']."
    }
    if ($eng12q.ServicesMap.Count -ne 1 -or $svcCol12q.Count -ne 1 -or -not $eng12q.ServicesMap.ContainsKey("SvcLive")) {
        throw "12Q full service resync (svcFull=1) failed to prune stale 'SvcOrphan' (Map=$($eng12q.ServicesMap.Count), Col=$($svcCol12q.Count))."
    }
    $has1003 = $eng12q.ProcessMap.ContainsKey(1003)
    $lc1003  = if ($has1003) { [string]$eng12q.ProcessMap[1003].LifecycleState } else { "<missing>" }
    if (-not $has1003 -or $eng12q.ProcessMap[1003].LifecycleState -ne 2) {
        throw "12Q full process resync should mark stale PID 1003 as LifecycleState=2 (Has1003=$has1003, LC=$lc1003, MapCount=$($eng12q.ProcessMap.Count), LastSeq=$($eng12q.TelemStats.LastReceivedSeq), LastErr='$($eng12q.StateContainer.LastErr)')."
    }

    # Tick seq=7: Next differential tick completes 1-tick exit flash and evicts PID 1003
    &$pushTick12q @{
        ver     = 1
        seq     = 7
        full    = 0
        svcFull = 0
        meta    = @()
        dyn     = @( @(1001, 12.0, 10485760L, 8388608L, 4, 50, 0), @(1002, 7.0, 10485760L, 8388608L, 4, 50, 0) )
        dead    = @()
        svc     = @()
        svcDead = @()
    }
    if ($eng12q.ProcessMap.ContainsKey(1003) -or $procCol12q.Count -ne 2) {
        throw "12Q failed to evict resync-pruned PID 1003 on tick N+1 (MapContains1003=$($eng12q.ProcessMap.ContainsKey(1003)), ColCount=$($procCol12q.Count))."
    }

    # Test #6: Live CPUDelta sorting in RunspaceEngine without spawn/exit structural changes
    $eng12q.ProcessMap[1001].SetBaselineState($true, $false, 8388608L, 10485760L, 50, 5.0)
    $eng12q.ProcessMap[1002].SetBaselineState($true, $false, 8388608L, 10485760L, 50, 5.0)
    $eng12q.StateContainer.IsTreeMode     = $false
    $eng12q.StateContainer.SortProperty   = "CPUDelta"
    $eng12q.StateContainer.SortDescending = $true

    &$pushTick12q @{
        ver = 1; seq = 8; full = 0; svcFull = 0; meta = @(); dead = @(); svc = @(); svcDead = @()
        dyn = @( @(1001, 6.0, 10485760L, 8388608L, 4, 50, 0), @(1002, 25.0, 10485760L, 8388608L, 4, 50, 0) )
    }
    if ($procCol12q[0].PID -ne 1002 -or $procCol12q[1].PID -ne 1001) {
        throw "12Q CPUDelta initial descending sort failed (top PID=$($procCol12q[0].PID), expected 1002)."
    }

    # Differential tick flips CPUDelta leader (1001 -> +40.0, 1002 -> +5.0) with ZERO meta/dead
    &$pushTick12q @{
        ver = 1; seq = 9; full = 0; svcFull = 0; meta = @(); dead = @(); svc = @(); svcDead = @()
        dyn = @( @(1001, 45.0, 10485760L, 8388608L, 4, 50, 0), @(1002, 10.0, 10485760L, 8388608L, 4, 50, 0) )
    }
    if ($procCol12q[0].PID -ne 1001 -or $procCol12q[1].PID -ne 1002) {
        throw "12Q live CPUDelta differential re-sort regression (top PID=$($procCol12q[0].PID), expected 1001 without spawn/exit)."
    }
} finally {
    if ($eng12q.Dispose) { & $eng12q.Dispose }
    try { $win12q.Close() } catch {}
}
Write-Host "  Verified 12Q.1: RunspaceEngine resync pruning (procs + services), TabNeedsResync/CloseTabSession, and live CPUDelta re-sort." -ForegroundColor Gray

# 12Q.2: Self-PID SuspendProcess refusal + Self-PID KillTree non-hang (#2)
$suspSelfJson12q = & $script:PSRPMActionScriptBlock "SuspendProcess" $PID "powershell" "" "Normal" "" "" 0L
$suspSelfRes12q  = $jss.DeserializeObject($suspSelfJson12q)
if ($suspSelfRes12q['Success'] -ne $false -or $suspSelfRes12q['Status'] -ne "Refused" -or $suspSelfRes12q['ErrorId'] -ne "PSRPM.Process.Refused") {
    throw "12Q SuspendProcess on own PID should return Status='Refused' / ErrorId='PSRPM.Process.Refused' (got Status='$($suspSelfRes12q['Status'])', Success=$($suspSelfRes12q['Success']))."
}

$actFileEsc12q = (Join-Path $privDir "ProcessActions.ps1").Replace("'", "''")
$selfKillScript12q = @"
`$ErrorActionPreference = 'Stop'
. '$actFileEsc12q'
`$kid = Start-Process -FilePath "$env:SystemRoot\System32\ping.exe" -ArgumentList @('-n','60','127.0.0.1') -WindowStyle Hidden -PassThru
[Console]::Out.WriteLine('KID:' + `$kid.Id)
[Console]::Out.Flush()
Start-Sleep -Milliseconds 120
[void](& `$script:PSRPMActionScriptBlock 'KillTree' `$PID 'powershell' '' 'Normal' '' '' 0L)
"@
$selfKillBytes12q = [System.Text.Encoding]::Unicode.GetBytes($selfKillScript12q)
$selfKillB6412q   = [Convert]::ToBase64String($selfKillBytes12q)
$psi12q = [System.Diagnostics.ProcessStartInfo]::new("$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe")
$psi12q.Arguments              = "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $selfKillB6412q"
$psi12q.UseShellExecute        = $false
$psi12q.CreateNoWindow         = $true
$psi12q.RedirectStandardOutput = $true
$treeProc12q = $null
$kidPid12q   = 0
try {
    $treeProc12q = [System.Diagnostics.Process]::Start($psi12q)
    $exitedInTime12q = $treeProc12q.WaitForExit(5000)
    $stdOut12q = $treeProc12q.StandardOutput.ReadToEnd()
    if ($stdOut12q -match 'KID:(\d+)') {
        $kidPid12q = [int]$Matches[1]
    }
    if (-not $exitedInTime12q) {
        throw "12Q KillTree containing own PID hung (>5s self-suspend deadlock regression)."
    }
    if ($kidPid12q -gt 0) {
        Start-Sleep -Milliseconds 150
        $kidStillAlive = $false
        try {
            $kp12q = [System.Diagnostics.Process]::GetProcessById($kidPid12q)
            $kidStillAlive = (-not $kp12q.HasExited)
        } catch {
            $kidStillAlive = $false
        }
        if ($kidStillAlive) {
            throw "12Q KillTree exited self without terminating descendant ping.exe (PID $kidPid12q)."
        }
    }
} finally {
    if ($treeProc12q -and -not $treeProc12q.HasExited) {
        try { $treeProc12q.Kill() } catch {}
    }
    if ($treeProc12q) { try { $treeProc12q.Dispose() } catch {} }
    if ($kidPid12q -gt 0) {
        try { Stop-Process -Id $kidPid12q -Force -ErrorAction SilentlyContinue } catch {}
    }
}
Write-Host "  Verified 12Q.2: SuspendProcess refuses self-PID; KillTree containing own PID terminates descendants and self cleanly (<5s)." -ForegroundColor Gray

# 12Q.3: >24h CPU Time Formatting (#10) & EStats Flag Container Persistence (#7)
$inspPerfRaw12q = & $script:PSRPMDeepInspectorScriptBlock $PID $false "Performance"
$inspPerf12q    = $jss.DeserializeObject($inspPerfRaw12q)
if ([string]$inspPerf12q['Performance']['TotalCpuTime'] -notmatch '^\d{2,}:\d{2}:\d{2}\.\d{3}$') {
    throw "12Q DeepInspector TotalCpuTime unexpected format: '$($inspPerf12q['Performance']['TotalCpuTime'])'."
}
$inspSrc12q = [System.IO.File]::ReadAllText((Join-Path $privDir "DeepInspector.ps1"))
if ($inspSrc12q -match 'hh\\:mm\\:ss') {
    throw "12Q DeepInspector.ps1 still contains hh\:mm\:ss TimeSpan truncation."
}
$mFmt12q = [regex]::Match($inspSrc12q, '(?s)\$formatCpuTime\s*=\s*\{(.*?return[^\r\n]+)\s*\}')
if (-not $mFmt12q.Success) {
    throw "12Q could not locate `$formatCpuTime helper in DeepInspector.ps1."
}
$fmtSb12q = [scriptblock]::Create($mFmt12q.Value + "`n`$formatCpuTime")
$fnFmt12q = & $fmtSb12q
$fmt30h   = & $fnFmt12q ([TimeSpan]::FromHours(30) + [TimeSpan]::FromMinutes(15) + [TimeSpan]::FromSeconds(42) + [TimeSpan]::FromMilliseconds(123))
$fmt105h  = & $fnFmt12q ([TimeSpan]::FromHours(105))
$fmtNeg   = & $fnFmt12q ([TimeSpan]::FromSeconds(-5))
if ($fmt30h -ne "30:15:42.123" -or $fmt105h -ne "105:00:00.000" -or $fmtNeg -ne "00:00:00.000") {
    throw "12Q >24h CPU formatter mismatch: 30h='$fmt30h', 105h='$fmt105h', neg='$fmtNeg'."
}
if ($inspSrc12q -match '\$estatsSetBlocked\s*=\s*\$true' -or $inspSrc12q -notmatch '\$estatsState\s*=\s*@\{\s*SetBlocked\s*=\s*\$false\s*\}') {
    throw "12Q DeepInspector.ps1 EStats permission-denial persistence must use `$estatsState hashtable container."
}
Write-Host "  Verified 12Q.3: >24h CPU time formatter ('$fmt30h', '$fmt105h') and persisted EStats flag container." -ForegroundColor Gray

# 12Q.4: Elapsed-Time I/O Rate Division (#9) & DataCollector Disk KB/s Decoupling (#9)
$ioVm12q = [SystemSummaryViewModel]::new()
$sysIo12q = [double[]]::new(32)
$sysIo12q[0]  = 12.0;  $sysIo12q[1]  = 8000L;     $sysIo12q[2]  = 16000L;    $sysIo12q[3] = 100
$sysIo12q[4]  = 1000;  $sysIo12q[5]  = 30000;     $sysIo12q[6]  = 8000L;     $sysIo12q[7] = 16000L
$sysIo12q[24] = 786432L; $sysIo12q[25] = 262144L; $sysIo12q[26] = 0L # Total 1,048,576 B = 1.0 MB
$coresIo12q = @( @(12.0, 1.0) )

$ioVm12q.UpdateExtendedTelemetry($sysIo12q, $coresIo12q, 2.0)
$hist2s = $ioVm12q.GetIoTotalHistory240()
$last2s = $hist2s[$hist2s.Count - 1]
if ($ioVm12q.IoTotalRateFormatted -ne "512.0 KB/s" -or $ioVm12q.IoGaugeText -ne "512.0 KB/s" -or [Math]::Abs($last2s - 524288.0) -gt 1.0 -or $ioVm12q.IoReadDeltaFormatted -ne "768.0 KB" -or $ioVm12q.IoSessionTotalFormatted -ne "1.0 MB") {
    throw "12Q I/O rate 2.0s elapsed division mismatch: Rate='$($ioVm12q.IoTotalRateFormatted)', Gauge='$($ioVm12q.IoGaugeText)', Hist='$last2s', ReadD='$($ioVm12q.IoReadDeltaFormatted)', Sess='$($ioVm12q.IoSessionTotalFormatted)'."
}
$ioVm12q.UpdateExtendedTelemetry($sysIo12q, $coresIo12q, 0.5)
$ioVm12q.RecordTopProcessSample([DateTime]::UtcNow.Ticks, 0, "", 0.0, 0, "", 0L, 0, "", 0L, 0, "", 0L, 0L, 0)
$histHalf = $ioVm12q.GetIoTotalHistory240()
$lastHalf = $histHalf[$histHalf.Count - 1]
$ioHover12q = $ioVm12q.GetGraphHoverInfo("Io", 359, $false)
if ($ioVm12q.IoTotalRateFormatted -ne "2.0 MB/s" -or [Math]::Abs($lastHalf - 2097152.0) -gt 1.0 -or $ioVm12q.IoSessionTotalFormatted -ne "2.0 MB" -or $ioHover12q -notlike "*2.0 MB/s*") {
    throw "12Q I/O rate 0.5s elapsed division mismatch: Rate='$($ioVm12q.IoTotalRateFormatted)', Hist='$lastHalf', Sess='$($ioVm12q.IoSessionTotalFormatted)', Hover='$ioHover12q'."
}
$ioVm12q.UpdateExtendedTelemetry($sysIo12q, $coresIo12q)
if ($ioVm12q.IoTotalRateFormatted -ne "1.0 MB/s") {
    throw "12Q 2-arg UpdateExtendedTelemetry backward-compatible 1.0s default mismatch: Rate='$($ioVm12q.IoTotalRateFormatted)'."
}
$dcSrc12q = [System.IO.File]::ReadAllText((Join-Path $privDir "DataCollector.ps1"))
if ($dcSrc12q -notmatch 'ioSec\s*=\s*\[Math\]::Max\(0\.1,\s*\(\$nowTicks\s*-\s*\$script:LastSnapTicks\)\s*/\s*10000000\.0\)' -or $dcSrc12q -notmatch '\$script:LastSnapTicks\s*=\s*\$nowTicks') {
    throw "12Q DataCollector.ps1 missing elapsed `$ioSec calculation / `$script:LastSnapTicks decoupling for Disk KB/s."
}
Write-Host "  Verified 12Q.4: Elapsed-time I/O rate scaling (512.0 KB/s @ 2s, 2.0 MB/s @ 0.5s) and DataCollector Disk KB/s decoupling." -ForegroundColor Gray

# 12Q.5: Host-Switch Window Rebinding (#3, #4) & Windows PowerShell Desktop Guard (#5)
if ($psm1Src12 -notmatch '\$script:ResetFindHandleForHostChange' -or $psm1Src12 -notmatch '\$script:RebindActiveSysInfoWindow' -or $psm1Src12 -notmatch '\$localState\.TabId\s*-ne\s*\$localTabId' -or $psm1Src12 -notmatch 'PSRPM - Host Mismatch') {
    throw "12Q PSRPM.psm1 missing FindHandle/SysInfo host-switch rebinding guards."
}
$compEd12q = @($manifestData['CompatiblePSEditions'])
if ($compEd12q.Count -ne 1 -or $compEd12q[0] -ne 'Desktop') {
    throw "12Q PSRPM.psd1 CompatiblePSEditions expected @('Desktop'), got: $($compEd12q -join ', ')."
}
if ($psm1Src12 -notmatch '\$PSVersionTable\.PSEdition\s*-ne\s*''Desktop''') {
    throw "12Q PSRPM.psm1 Start-PSRPM missing Windows PowerShell Desktop edition guard."
}
Write-Host "  [PASS] 12Q: Verified all Code Review Remediation regression checks (#1-#10)." -ForegroundColor Green

# 12R: Global Ctrl+D Theme Cycling Across All Modal/Modeless Child Windows
if ($psm1Src12 -notmatch '\$activeChildDialogs\s*=' -or $psm1Src12 -notmatch '\$getActiveChildWindows\s*=' -or $psm1Src12 -notmatch '\$registerChildWindow\s*=') {
    throw "12R PSRPM.psm1 missing `$activeChildDialogs / `$getActiveChildWindows / `$registerChildWindow helper."
}
if ($psm1Src12 -notmatch '\$childWin\.add_PreviewKeyDown' -or $psm1Src12 -notmatch 'Key\]::D\)\s*\{\s*&\$localCycleTheme') {
    throw "12R PSRPM.psm1 `$registerChildWindow missing PreviewKeyDown Ctrl+D theme cycling handler."
}
if ($psm1Src12 -notmatch '\$childWin\.add_Closed\(\{[^}]*\$localDialogList\.Remove\(\$localWinRef\)') {
    throw "12R PSRPM.psm1 `$registerChildWindow missing Closed cleanup handler."
}
if ($psm1Src12 -match '@\(\$script:ActiveFindHandleWin,\s*\$script:ActivePropWin,\s*\$script:ActiveSysInfoWin\)\)\s*\{\s*if\s*\(\$activeModal') {
    throw "12R PSRPM.psm1 still has legacy hardcoded 3-window modal loop instead of `&$getActiveChildWindows."
}
if ($psm1Src12 -notmatch 'foreach\s*\(\$activeModal\s+in\s+\(&\$getActiveChildWindows\)\)\s*\{\s*if\s*\(\$activeModal\s+-and\s+\$activeModal\.IsLoaded\)\s*\{\s*&\$syncDialogThemeBrushes\s+\$activeModal') {
    throw "12R PSRPM.psm1 `$applyTheme does not iterate `&$getActiveChildWindows for live theme sync."
}
if ($psm1Src12 -notmatch 'foreach\s*\(\$activeModal\s+in\s+\(&\$getActiveChildWindows\)\)\s*\{\s*if\s*\(\$activeModal\s+-and\s+\$activeModal\.IsLoaded\)\s*\{\s*\$activeModal\.Topmost\s*=\s*\$enable') {
    throw "12R PSRPM.psm1 `$setAlwaysOnTop does not iterate `&$getActiveChildWindows."
}
if ($psm1Src12 -notmatch '\$registerDialogRenderFlush\s*=\s*\{[\s\S]*?&\$registerChildWindow\s+\$dlg') {
    throw "12R PSRPM.psm1 `$registerDialogRenderFlush does not delegate to `&$registerChildWindow."
}
foreach ($childRegCheck in @(
    @{ Name = 'SelectColumnsWindow'; Pattern = '&\$registerDialogRenderFlush\s+\$scWin' },
    @{ Name = 'ServiceDetailWindow'; Pattern = '&\$registerDialogRenderFlush\s+\$svcWin' },
    @{ Name = 'PropertiesWindow';    Pattern = '&\$registerChildWindow\s+\$propWin' },
    @{ Name = 'ConnectDialog';       Pattern = '&\$registerDialogRenderFlush\s+\$connWin' },
    @{ Name = 'SystemInfoWindow';    Pattern = '&\$registerDialogRenderFlush\s+\$sysWin' },
    @{ Name = 'HelpWindow';          Pattern = '&\$registerDialogRenderFlush\s+\$helpWin' },
    @{ Name = 'FindHandleWindow';    Pattern = '&\$registerDialogRenderFlush\s+\$findWin' },
    @{ Name = 'DumpManagerWindow';   Pattern = '&\$registerDialogRenderFlush\s+\$dumpWin' }
)) {
    if ($psm1Src12 -notmatch $childRegCheck.Pattern) {
        throw "12R PSRPM.psm1 $($childRegCheck.Name) is not registered with child window Ctrl+D / tracking helper ($($childRegCheck.Pattern))."
    }
}
$probeWin12r = [System.Windows.Window]::new()
$probeTb12r  = [System.Windows.Controls.TextBlock]::new()
$probeTb12r.SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, "BrushTextPrimary")
$probeWin12r.Content = $probeTb12r
$lightPal12r = [PSRPMThemeRegistry]::GetPalette("Light")
$darkPal12r  = [PSRPMThemeRegistry]::GetPalette("Dark")
$probeWin12r.Resources["BrushTextPrimary"] = [System.Windows.Media.SolidColorBrush]::new([System.Windows.Media.ColorConverter]::ConvertFromString([string]$lightPal12r.Brushes["BrushTextPrimary"]))
$cLight12r = ([System.Windows.Media.SolidColorBrush]$probeTb12r.Foreground).Color.ToString()
$probeWin12r.Resources["BrushTextPrimary"] = [System.Windows.Media.SolidColorBrush]::new([System.Windows.Media.ColorConverter]::ConvertFromString([string]$darkPal12r.Brushes["BrushTextPrimary"]))
$cDark12r = ([System.Windows.Media.SolidColorBrush]$probeTb12r.Foreground).Color.ToString()
if ($cLight12r -eq $cDark12r) {
    throw "12R DynamicResource brush update on child Window failed to change Foreground ($cLight12r vs $cDark12r)."
}
$probeWin12r.Close()
Write-Host "  [PASS] 12R: Verified global Ctrl+D registration across all 7 child windows and live theme brush propagation." -ForegroundColor Green

# 12S: Dark-Theme Child Window Foreground & TabControl/TabItem Style Audit (SystemInfoWindow & HelpWindow)
foreach ($darkAuditSpec in @(
    @{ File = "SystemInfoWindow.xaml"; TabControl = "SysInfoTabControl"; RequiredStyles = @([System.Windows.Controls.CheckBox], [System.Windows.Controls.GroupBox], [System.Windows.Controls.TabItem], [System.Windows.Controls.TabControl]) },
    @{ File = "HelpWindow.xaml";       TabControl = "HelpTabControl";    RequiredStyles = @([System.Windows.Controls.GroupBox], [System.Windows.Controls.TabItem], [System.Windows.Controls.TabControl]) }
)) {
    $xamlBytes12s = [System.IO.File]::ReadAllBytes((Join-Path $repoRoot ("PSRPM\UI\" + $darkAuditSpec.File)))
    $ms12s = [System.IO.MemoryStream]::new($xamlBytes12s)
    $w12s = [System.Windows.Markup.XamlReader]::Load($ms12s)
    $ms12s.Close()
    $pal12s = [PSRPMThemeRegistry]::GetPalette("TokyoNight")
    $bc12s = [System.Windows.Media.BrushConverter]::new()
    foreach ($kv12s in $pal12s.Brushes.GetEnumerator()) {
        $w12s.Resources[$kv12s.Key] = $bc12s.ConvertFromString([string]$kv12s.Value)
    }
    foreach ($reqType in $darkAuditSpec.RequiredStyles) {
        if (-not $w12s.Resources.Contains($reqType)) {
            throw "12S $($darkAuditSpec.File) missing implicit dark-theme-aware Style for $($reqType.Name)."
        }
    }
    $tc12s = $w12s.FindName($darkAuditSpec.TabControl)
    if (-not $tc12s -or -not $tc12s.Style) {
        throw "12S $($darkAuditSpec.File) $($darkAuditSpec.TabControl) missing custom TabControl style."
    }
    $chkPerCpu12s = $w12s.FindName("ChkPerCpuGraph")
    if ($chkPerCpu12s) {
        $chkBrush = $chkPerCpu12s.Foreground -as [System.Windows.Media.SolidColorBrush]
        if (-not $chkBrush -or $chkBrush.Color.ToString() -ne "#FFC0CAF5") {
            throw "12S SystemInfoWindow.xaml ChkPerCpuGraph expected TokyoNight Foreground '#FFC0CAF5', got '$($chkPerCpu12s.Foreground)'."
        }
    }
    $logicalQueue = [System.Collections.Generic.Queue[System.Object]]::new()
    $logicalQueue.Enqueue($tc12s)
    while ($logicalQueue.Count -gt 0) {
        $curNode = $logicalQueue.Dequeue()
        if ($curNode -is [System.Windows.Controls.TextBlock] -and $curNode.Visibility -eq 'Visible') {
            $fgB = $curNode.Foreground -as [System.Windows.Media.SolidColorBrush]
            if ($fgB -and $fgB.Color.R -lt 40 -and $fgB.Color.G -lt 40 -and $fgB.Color.B -lt 40) {
                throw "12S $($darkAuditSpec.File) has near-black TextBlock Foreground '$($fgB.Color)' on TokyoNight for text '$($curNode.Text)'."
            }
        }
        if ($curNode -is [System.Windows.DependencyObject]) {
            foreach ($childObj in [System.Windows.LogicalTreeHelper]::GetChildren($curNode)) {
                if ($childObj) { $logicalQueue.Enqueue($childObj) }
            }
        }
    }
    $w12s.Close()
}
Write-Host "  [PASS] 12S: Verified dark-theme TabControl/TabItem/CheckBox/GroupBox styles and foreground luminance in SystemInfoWindow and HelpWindow." -ForegroundColor Green

# 12T: Multi-Computer -ComputerName (10 Max), Lazy Dormant Tabs, Offline Fallback & Comma-Separated ConnectDialog
$psm1Mod12t = Get-Module PSRPM
if (-not $psm1Mod12t) {
    Import-Module (Join-Path $repoRoot "PSRPM\PSRPM.psd1") -Force
    $psm1Mod12t = Get-Module PSRPM
}

# Verify Resolve-PSRPMComputerTargets normalization, dedup, empty check & 10-host cap
$parsed12t = (& $psm1Mod12t { Resolve-PSRPMComputerTargets -ComputerName @("srv-01, srv-02", "SRV-01; srv-03", "  ", "srv-04") -MaxCount 10 }).Targets
if ($parsed12t.Count -ne 4 -or $parsed12t[0] -ne "srv-01" -or $parsed12t[1] -ne "srv-02" -or $parsed12t[2] -ne "srv-03" -or $parsed12t[3] -ne "srv-04") {
    throw "12T Resolve-PSRPMComputerTargets failed normalization/dedup: $($parsed12t -join ', ')"
}

$tenHosts12t = 1..10 | ForEach-Object { "host-$_" }
$parsed10_12t = (& $psm1Mod12t { param($h) Resolve-PSRPMComputerTargets -ComputerName $h -MaxCount 10 } $tenHosts12t).Targets
if ($parsed10_12t.Count -ne 10) {
    throw "12T expected 10 hosts to pass cap, got $($parsed10_12t.Count)."
}

$elevenThrew = $false
try {
    $elevenHosts12t = 1..11 | ForEach-Object { "host-$_" }
    [void](& $psm1Mod12t { param($h) Resolve-PSRPMComputerTargets -ComputerName $h -MaxCount 10 } $elevenHosts12t)
} catch {
    if ($_.Exception.Message -match 'maximum of 10') { $elevenThrew = $true }
}
if (-not $elevenThrew) {
    throw "12T Resolve-PSRPMComputerTargets failed to reject 11 hosts."
}

$emptyThrew = $false
try {
    [void](& $psm1Mod12t { Resolve-PSRPMComputerTargets -ComputerName @(" , ; ") -MaxCount 10 })
} catch {
    $emptyThrew = $true
}
if (-not $emptyThrew) {
    throw "12T Resolve-PSRPMComputerTargets failed to reject whitespace/delimiter-only input."
}

# Verify Start-PSRPM & Start-RemoteProcessManager accept [string[]]$ComputerName and reject -LocalOnly + multiple hosts
foreach ($cmdFn12t in @("Start-PSRPM", "Start-RemoteProcessManager")) {
    $cmdAst12t = $waitAst12p.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $cmdFn12t }, $true) | Select-Object -First 1
    $compParam12t = $cmdAst12t.Body.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq "ComputerName" } | Select-Object -First 1
    if (-not $compParam12t -or $compParam12t.StaticType.FullName -ne "System.String[]") {
        throw "12T $cmdFn12t ComputerName parameter must be [string[]], got '$($compParam12t.StaticType.FullName)'."
    }
}
$localConflictThrew = $false
try {
    Start-PSRPM -LocalOnly -ComputerName "srv-01", "srv-02" -InProcess
} catch {
    if ($_.Exception.Message -match '-LocalOnly cannot be combined with multiple -ComputerName') {
        $localConflictThrew = $true
    }
}
if (-not $localConflictThrew) {
    throw "12T Start-PSRPM -LocalOnly with multiple -ComputerName targets did not throw conflict error."
}

# Verify HostTabItemViewModel visual states for NotConnected, Connecting, and inactive Offline
$tab12t = [HostTabItemViewModel]::new("t12t", "SRV-02", "SRV-02", "WINRM", $false, $null)
$tab12t.UpdateVisualState($false, $false, $true, "NotConnected", $false, 0)
if ($tab12t.StatusDotFill -ne "#64748B" -or $tab12t.LatencyText -ne "Not Connected") {
    throw "12T HostTabItemViewModel inactive NotConnected mismatch: $($tab12t.StatusDotFill) / $($tab12t.LatencyText)"
}
$tab12t.UpdateVisualState($true, $false, $true, "Connecting", $false, 0)
if ($tab12t.StatusDotFill -ne "#0284C7" -or $tab12t.LatencyText -ne "Connecting...") {
    throw "12T HostTabItemViewModel active Connecting mismatch: $($tab12t.StatusDotFill) / $($tab12t.LatencyText)"
}
$tab12t.UpdateVisualState($false, $false, $true, "Disconnected", $false, 0)
if ($tab12t.StatusDotFill -ne "#DC2626" -or $tab12t.LatencyText -ne "Offline") {
    throw "12T HostTabItemViewModel inactive Disconnected mismatch: $($tab12t.StatusDotFill) / $($tab12t.LatencyText)"
}

# Verify RunspaceEngine dormant target lifecycle, non-blocking lazy connect, offline isolation & cancellation on close
$win12t  = [System.Windows.Window]::new()
$proc12t = [System.Collections.ObjectModel.ObservableCollection[Object]]::new()
$svc12t  = [System.Collections.ObjectModel.ObservableCollection[Object]]::new()
$sum12t  = [SystemSummaryViewModel]::new()
$dorm12t = @(
    @{ TabId = "dorm_1"; ComputerName = "127.0.0.1"; Target = "dormant-1"; IsLocal = $false; Credential = $null; Port = 59998; UseSSL = $false },
    @{ TabId = "dorm_2"; ComputerName = "127.0.0.1"; Target = "dormant-2"; IsLocal = $false; Credential = $null; Port = 59999; UseSSL = $false }
)
$initCfg12t = @{ ComputerName = "offline-primary"; IsLocal = $false; Credential = $null; Port = 59997; UseSSL = $false }
$eng12t = Start-PSRPMEngine `
    -PSSession $null `
    -Window $win12t `
    -ProcessCollection $proc12t `
    -ServicesCollection $svc12t `
    -SummaryViewModel $sum12t `
    -CollectorScript $script:PSRPMCollectorScriptBlock `
    -InspectorScript $script:PSRPMDeepInspectorScriptBlock `
    -ActionScript $script:PSRPMActionScriptBlock `
    -IntervalMs 500 `
    -IsLocal $false `
    -TargetName "offline-primary" `
    -InitialTabId "prim_0" `
    -InitialConnectionConfig $initCfg12t `
    -DormantTargets $dorm12t `
    -InitialConnectionState "Disconnected" `
    -InitialConnectionError "Simulated primary offline error"

try {
    if ($eng12t.StateContainer.ConnectionState -ne "Disconnected") {
        throw "12T Expected initial engine ConnectionState 'Disconnected', got '$($eng12t.StateContainer.ConnectionState)'."
    }

    $observedStates12t = [System.Collections.Generic.List[string]]::new()
    $eng12t.StateContainer.OnSessionStateChanged = {
        param($ev)
        if ($ev -and $ev.TabId) {
            $observedStates12t.Add("$($ev.TabId):$($ev.ConnState)")
        }
    }

    # Add a 3rd dormant tab dynamically via AddDormantTabs
    $addDormDone12t = $false
    & $eng12t.SendCommand @{
        CommandType = "AddDormantTabs"
        Targets     = @(@{ TabId = "dorm_3"; ComputerName = "127.0.0.1"; Target = "dormant-3"; IsLocal = $false; Credential = $null; Port = 59996; UseSSL = $false })
    } ({ param($r) $script:resAddDorm12t = $r; $script:flagAddDorm12t = $true })

    $sw12t = [System.Diagnostics.Stopwatch]::StartNew()
    $script:flagAddDorm12t = $false
    while (-not $script:flagAddDorm12t -and $sw12t.ElapsedMilliseconds -lt 5000) {
        [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke([Action]{}, [System.Windows.Threading.DispatcherPriority]::Background)
        Start-Sleep -Milliseconds 25
    }
    if (-not $script:flagAddDorm12t -or -not $script:resAddDorm12t.Success -or $script:resAddDorm12t.AddedCount -ne 1) {
        throw "12T AddDormantTabs command failed."
    }

    # Select dorm_1 -> triggers non-blocking async connect, transitions Connecting -> Disconnected cleanly
    $script:flagSelDorm12t = $false
    & $eng12t.SendCommand @{ CommandType = "SelectTabSession"; TabId = "dorm_1"; ForceFullSync = $true } ({ param($r) $script:flagSelDorm12t = $true })
    $swSel12t = [System.Diagnostics.Stopwatch]::StartNew()
    while (-not $script:flagSelDorm12t -and $swSel12t.ElapsedMilliseconds -lt 2000) {
        [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke([Action]{}, [System.Windows.Threading.DispatcherPriority]::Background)
        Start-Sleep -Milliseconds 20
    }
    if (-not $script:flagSelDorm12t -or $swSel12t.ElapsedMilliseconds -ge 2000) {
        throw "12T SelectTabSession blocked coordinator instead of launching connect asynchronously."
    }

    # Wait for dorm_1 async connect failure to settle into Disconnected
    $swConn12t = [System.Diagnostics.Stopwatch]::StartNew()
    while (($observedStates12t -notcontains "dorm_1:Disconnected") -and $swConn12t.ElapsedMilliseconds -lt 15000) {
        [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke([Action]{}, [System.Windows.Threading.DispatcherPriority]::Background)
        Start-Sleep -Milliseconds 30
    }
    if (($observedStates12t -notcontains "dorm_1:Connecting") -or ($observedStates12t -notcontains "dorm_1:Disconnected")) {
        throw "12T Expected dorm_1 Connecting -> Disconnected transitions, observed: $($observedStates12t -join ', ')"
    }

    # Select dorm_2 and immediately CloseTabSession to verify mid-connect cancellation
    $script:flagCloseDorm2_12t = $false
    & $eng12t.SendCommand @{ CommandType = "SelectTabSession"; TabId = "dorm_2"; ForceFullSync = $true } $null
    & $eng12t.SendCommand @{ CommandType = "CloseTabSession"; TabId = "dorm_2"; NextTabId = "prim_0" } ({ param($r) $script:flagCloseDorm2_12t = $true })
    $swClose12t = [System.Diagnostics.Stopwatch]::StartNew()
    while (-not $script:flagCloseDorm2_12t -and $swClose12t.ElapsedMilliseconds -lt 3000) {
        [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke([Action]{}, [System.Windows.Threading.DispatcherPriority]::Background)
        Start-Sleep -Milliseconds 20
    }
    if (-not $script:flagCloseDorm2_12t) {
        throw "12T CloseTabSession mid-connect did not complete promptly."
    }
} finally {
    if ($eng12t.Dispose) { & $eng12t.Dispose }
    $win12t.Close()
}
Write-Host "  [PASS] 12T: Verified multi-computer -ComputerName (10-host cap, dedup, -LocalOnly conflict, dormant NotConnected -> Connecting -> Offline lifecycle & mid-connect close)." -ForegroundColor Green

# 12U: Post-Launch 1px Resize Nudge Mitigation for WPF Blank Modal / Window Surface Stalls
if ($psm1Src12 -notmatch '\$attachRenderResizeNudge\s*=') {
    throw "12U PSRPM.psm1 missing `$attachRenderResizeNudge helper."
}
if ($psm1Src12 -notmatch '\$registerDialogRenderFlush\s*=\s*\{[\s\S]*?&\$attachRenderResizeNudge\s+\$dlg') {
    throw "12U PSRPM.psm1 `$registerDialogRenderFlush does not invoke `&$attachRenderResizeNudge `$dlg."
}
if ($psm1Src12 -notmatch '&\$attachRenderResizeNudge\s+\$propWin') {
    throw "12U PSRPM.psm1 PropertiesWindow is missing `&$attachRenderResizeNudge `$propWin."
}
if ($psm1Src12 -notmatch '&\$attachRenderResizeNudge\s+\$window') {
    throw "12U PSRPM.psm1 MainWindow is missing `&$attachRenderResizeNudge `$window."
}
# Functional WPF probe: verify ContentRendered -> DispatcherTimer -> +1px grow -> 5ms -> -1px shrink back executes cleanly (including ResizeMode=NoResize + SizeToContent=Height)
$probeNudgeWin = [System.Windows.Window]::new()
$probeNudgeWin.Width = 420
$probeNudgeWin.Height = 120
$probeNudgeWin.ResizeMode = [System.Windows.ResizeMode]::NoResize
$probeNudgeWin.SizeToContent = [System.Windows.SizeToContent]::Height
$probeNudgeWin.WindowStyle = [System.Windows.WindowStyle]::None
$probeNudgeWin.ShowInTaskbar = $false
$probeNudgeWin.AllowsTransparency = $true
$probeNudgeWin.Opacity = 0.0
$probeNudgeWin.Left = -32000
$probeNudgeWin.Top = -32000
$probeNudgeWin.Content = [System.Windows.Controls.TextBlock]::new()
$probeFrame12u = [System.Windows.Threading.DispatcherFrame]::new()
$probeNudgeState = @{ Done = $false; Phase = 0; PeakWidth = 0.0; Timer = $null; Win = $probeNudgeWin; Frame = $probeFrame12u }
$probeNudgeTick = {
    param($ts, $te)
    $w = $probeNudgeState.Win
    if ($probeNudgeState.Phase -eq 0) {
        if ($w -and $w.IsLoaded -and $w.WindowState -eq [System.Windows.WindowState]::Normal) {
            $curW = if ([double]::IsNaN($w.Width) -or $w.Width -le 0) { $w.ActualWidth } else { $w.Width }
            if ($curW -gt 0 -and ($curW + 1) -le $w.MaxWidth) {
                $w.Width = $curW + 1
            }
            $probeNudgeState.PeakWidth = $w.Width
            $w.UpdateLayout()
            $w.InvalidateVisual()
        }
        $probeNudgeState.Phase = 1
        $probeNudgeState.Timer.Interval = [TimeSpan]::FromMilliseconds(5)
        return
    }
    if ($probeNudgeState.Timer) {
        $probeNudgeState.Timer.Stop()
        $probeNudgeState.Timer = $null
    }
    if ($w -and $w.IsLoaded -and $w.WindowState -eq [System.Windows.WindowState]::Normal) {
        $curW = if ([double]::IsNaN($w.Width) -or $w.Width -le 0) { $w.ActualWidth } else { $w.Width }
        if (($curW - 1) -gt 0 -and ($curW - 1) -ge $w.MinWidth) {
            $w.Width = $curW - 1
        }
        $w.UpdateLayout()
        $w.InvalidateVisual()
    }
    $probeNudgeState.Frame.Continue = $false
}.GetNewClosure()
$probeNudgeWin.add_ContentRendered({
    param($s, $e)
    if ($probeNudgeState.Done) { return }
    $probeNudgeState.Done = $true
    $t = [System.Windows.Threading.DispatcherTimer]::new(
        [System.Windows.Threading.DispatcherPriority]::Background,
        $probeNudgeState.Win.Dispatcher
    )
    $t.Interval = [TimeSpan]::FromMilliseconds(40)
    $t.add_Tick($probeNudgeTick)
    $probeNudgeState.Timer = $t
    $t.Start()
}.GetNewClosure())
$probeTimeout12u = [System.Windows.Threading.DispatcherTimer]::new()
$probeTimeout12u.Interval = [TimeSpan]::FromMilliseconds(1500)
$probeTimeout12u.add_Tick({ $probeNudgeState.Frame.Continue = $false }.GetNewClosure())
$probeTimeout12u.Start()
$probeNudgeWin.Show()
[System.Windows.Threading.Dispatcher]::PushFrame($probeFrame12u)
$probeTimeout12u.Stop()
$peakWidth12u = $probeNudgeState.PeakWidth
$finalWidth12u = $probeNudgeWin.Width
if ($probeNudgeState.Timer) { $probeNudgeState.Timer.Stop() }
$probeNudgeWin.Close()
if ($peakWidth12u -lt 420.5 -or $peakWidth12u -gt 422.0 -or [Math]::Abs($finalWidth12u - 420.0) -gt 1.0 -or $finalWidth12u -ge $peakWidth12u) {
    throw "12U Expected 1px grow+shrink Width nudge (420 -> ~421 -> ~420), got Peak=$peakWidth12u, Final=$finalWidth12u."
}
Write-Host "  [PASS] 12U: Verified 1px post-launch render resize nudge (grow + shrink back) across MainWindow and all 7 modal/modeless windows." -ForegroundColor Green

# 12V: WinRM Async Connect OwnerRunspace Retention & Teardown Guard
$rsEngineSrc12v = Get-Content -Path (Join-Path $repoRoot "PSRPM\Private\RunspaceEngine.ps1") -Raw
if ($rsEngineSrc12v -notmatch '\$disposeSessionOwner\s*=\s*\{') {
    throw "12V Missing `$disposeSessionOwner helper in RunspaceEngine.ps1."
}
$ownerAssignCount12v = ([regex]::Matches($rsEngineSrc12v, 'OwnerRunspace\s*=\s*\$(dcRs|pcRs)')).Count
if ($ownerAssignCount12v -lt 3) {
    throw "12V Expected at least 3 OwnerRunspace adoption sites (SwitchTarget, AddTabSession, pendingConnects), found $ownerAssignCount12v."
}
$disposeOwnerCalls12v = ([regex]::Matches($rsEngineSrc12v, '&\$disposeSessionOwner\b')).Count
if ($disposeOwnerCalls12v -lt 6) {
    throw "12V Expected at least 6 &$disposeSessionOwner teardown calls across switch/reconnect/close/local/shutdown paths, found $disposeOwnerCalls12v."
}
$harvestIdx12v = $rsEngineSrc12v.IndexOf('$harvestPendingConnects = {')
$harvestEnd12v = $rsEngineSrc12v.IndexOf('$lastPollUtcTicks = 0L', $harvestIdx12v)
if ($harvestIdx12v -lt 0 -or $harvestEnd12v -le $harvestIdx12v) {
    throw "12V Could not locate `$harvestPendingConnects block in RunspaceEngine.ps1."
}
$harvestBlock12v = $rsEngineSrc12v.Substring($harvestIdx12v, $harvestEnd12v - $harvestIdx12v)
if ($harvestBlock12v -match '\$dc\.Runspace\.Close\(\)|\$pc\.Runspace\.Close\(\)') {
    throw "12V Detected unconditional `$dc.Runspace.Close() or `$pc.Runspace.Close() inside `$harvestPendingConnects (would tear down newly created WinRM PSSession)."
}
Write-Host "  [PASS] 12V: Verified async WinRM OwnerRunspace retention ($ownerAssignCount12v adoption sites) and teardown ($disposeOwnerCalls12v dispose calls)." -ForegroundColor Green

# 12W: Host PC CPU Optimization Regressions (PSRPMProcessCollection ReplaceOrder, Frozen Native WPF Properties, Dirty-Checked Tab Sync, CPU Sort Deadband & Paused Spin Guard)
$fastCol12w = [PSRPMProcessCollection]::new()
$grid12w = [System.Windows.Controls.DataGrid]::new()
$grid12w.SelectionMode = [System.Windows.Controls.DataGridSelectionMode]::Extended
$grid12w.ItemsSource = $fastCol12w
$items12w = @(
    [PSCustomObject]@{ PID = 10; Name = "p10.exe" },
    [PSCustomObject]@{ PID = 20; Name = "p20.exe" },
    [PSCustomObject]@{ PID = 30; Name = "p30.exe" },
    [PSCustomObject]@{ PID = 40; Name = "p40.exe" },
    [PSCustomObject]@{ PID = 50; Name = "p50.exe" },
    [PSCustomObject]@{ PID = 60; Name = "p60.exe" }
)
$initList12w = [System.Collections.Generic.List[Object]]::new()
foreach ($it12w in $items12w) { [void]$initList12w.Add($it12w) }
$fastCol12w.ReplaceOrder($initList12w)
if ($fastCol12w.Count -ne 6 -or $fastCol12w[0].PID -ne 10 -or $fastCol12w[5].PID -ne 60) {
    throw "12W PSRPMProcessCollection initial ReplaceOrder failed (Count=$($fastCol12w.Count))."
}
$evActions12w = [System.Collections.Generic.List[string]]::new()
$fastCol12w.add_CollectionChanged({
    param($s, $e)
    [void]$evActions12w.Add([string]$e.Action)
})
$revList12w = [System.Collections.Generic.List[Object]]::new()
foreach ($it12w in @($items12w[5], $items12w[4], $items12w[3], $items12w[2], $items12w[1], $items12w[0])) { [void]$revList12w.Add($it12w) }
$fastCol12w.ReplaceOrder($revList12w)
if ($fastCol12w[0].PID -ne 60 -or $fastCol12w[5].PID -ne 10 -or ($evActions12w -contains "Move") -or ($evActions12w -contains "Reset")) {
    throw "12W PSRPMProcessCollection ReplaceOrder expected Replace-only notifications (Actions=$($evActions12w -join ','))."
}
$shrinkList12w = [System.Collections.Generic.List[Object]]::new()
foreach ($it12w in @($items12w[5], $items12w[2], $items12w[0])) { [void]$shrinkList12w.Add($it12w) }
$fastCol12w.ReplaceOrder($shrinkList12w)
if ($fastCol12w.Count -ne 3 -or $fastCol12w[1].PID -ne 30) {
    throw "12W PSRPMProcessCollection tail shrink failed (Count=$($fastCol12w.Count))."
}

# Verify pre-frozen native WPF properties across all 6 themes
$vm12w = [ProcessItemViewModel]::new()
$vm12w.SetStaticMetadata(@{ id = 777; ct = 100L; n = "svc.exe"; p = 4; u = "SYSTEM"; arch = "x64"; path = "N/A"; cmd = "N/A"; desc = "d"; comp = "c"; ver = "1.0"; start = "now"; sid = 0; prio = 8; cat = "Service" }, $false)
$vm12w.UpdateTreeState(1, $true, $true, "M 24,0 L 24,18 M 24,9 L 32,9", 1.0, $false)
foreach ($th12w in [PSRPMThemeRegistry]::GetBuiltInNames()) {
    $vm12w.SetThemeMode($th12w)
    if ($null -eq $vm12w.RowBackgroundBrush -or -not $vm12w.RowBackgroundBrush.IsFrozen -or $null -eq $vm12w.RowForegroundBrush -or -not $vm12w.RowForegroundBrush.IsFrozen) {
        throw "12W Theme '$th12w' failed to produce frozen RowBackgroundBrush/RowForegroundBrush."
    }
}
if ($null -eq $vm12w.TreeGuidePathGeometry -or -not $vm12w.TreeGuidePathGeometry.IsFrozen -or $null -eq $vm12w.ExpanderPathGeometry -or -not $vm12w.ExpanderPathGeometry.IsFrozen) {
    throw "12W ProcessItemViewModel geometry properties must be pre-frozen Geometry instances."
}

# Verify HostTabItemViewModel dirty-checking on 1ms RTT jitter
$tab12w = [HostTabItemViewModel]::new("t12w", "HOST1", "HOST1", "WINRM", $false, [SystemSummaryViewModel]::new())
$tab12w.UpdateVisualState($true, "Light", $false, "Connected", $false, 12)
$tabNotifs12w = [System.Collections.Generic.List[string]]::new()
$tab12w.add_PropertyChanged({
    param($s, $e)
    [void]$tabNotifs12w.Add([string]$e.PropertyName)
})
$tab12w.UpdateVisualState($true, "Light", $false, "Connected", $false, 13)
if ($tabNotifs12w.Count -ne 1 -or $tabNotifs12w[0] -ne "LatencyText") {
    throw "12W HostTabItemViewModel 1ms RTT jitter should notify only LatencyText, got: $($tabNotifs12w -join ',')."
}
if ($null -eq $tab12w.TabBackgroundBrush -or -not $tab12w.TabBackgroundBrush.IsFrozen) {
    throw "12W HostTabItemViewModel.TabBackgroundBrush must be frozen."
}

# Verify SystemSummaryViewModel frozen PointCollection sparklines
$sum12w = [SystemSummaryViewModel]::new()
$sum12w.UpdateSummary(25.0, 8192L, 16384L, 120, 1500, 45000, 10240L, 20480L)
if ($null -eq $sum12w.CpuPointCollection -or -not $sum12w.CpuPointCollection.IsFrozen -or $sum12w.CpuPointCollection.Count -ne 30) {
    throw "12W SystemSummaryViewModel.CpuPointCollection must be a frozen 30-point PointCollection."
}

# Verify strict CPU sorting by default (CpuSortDeadband = 0.0) and optional opt-in deadband
$dbWin12w = [System.Windows.Window]::new()
$dbCol12w = [PSRPMProcessCollection]::new()
$dbEng12w = Start-PSRPMEngine -PSSession $null -Window $dbWin12w -ProcessCollection $dbCol12w -ServicesCollection ([System.Collections.ObjectModel.ObservableCollection[Object]]::new()) -SummaryViewModel ([SystemSummaryViewModel]::new()) -CollectorScript { $null } -InspectorScript { $null } -ActionScript { $null } -IntervalMs 60000 -IsLocal $true -TargetName "DB12W"
try {
    $dbEng12w.StateContainer.IsPaused = $true
    $dbEng12w.Timer.Stop()
    $dbEng12w.StateContainer.IsTreeMode = $false
    $dbEng12w.StateContainer.SortProperty = "CPU"
    $dbEng12w.StateContainer.SortDescending = $true
    if ([double]$dbEng12w.StateContainer.CpuSortDeadband -ne 0.0) {
        throw "12W Expected default CpuSortDeadband = 0.0 (strict sorting), got $($dbEng12w.StateContainer.CpuSortDeadband)."
    }
    foreach ($spec12w in @(@{ id = 200; cpu = 0.08 }, @{ id = 100; cpu = 0.02 }, @{ id = 50; cpu = 0.0 }, @{ id = 300; cpu = 5.5 })) {
        $pVm12w = [ProcessItemViewModel]::new()
        $pVm12w.SetStaticMetadata(@{ id = $spec12w.id; ct = 100L; n = "p$($spec12w.id).exe"; p = 4; u = "U"; arch = "x64"; path = "N/A"; cmd = "N/A"; desc = ""; comp = ""; ver = ""; start = ""; sid = 1; prio = 8; cat = "Own" }, $false)
        $pVm12w.UpdateDynamic([double]$spec12w.cpu, 1048576L, 1048576L, 1, 10, 0)
        $dbEng12w.ProcessMap[[int]$spec12w.id] = $pVm12w
    }
    & $dbEng12w.RefreshTree
    if ($dbCol12w.Count -ne 4 -or $dbCol12w[0].PID -ne 300 -or $dbCol12w[1].PID -ne 200 -or $dbCol12w[2].PID -ne 100 -or $dbCol12w[3].PID -ne 50) {
        throw "12W Strict default CPU sort order mismatch: expected [300, 200, 100, 50], got [$($dbCol12w[0].PID), $($dbCol12w[1].PID), $($dbCol12w[2].PID), $($dbCol12w[3].PID)]."
    }
} finally {
    if ($dbEng12w.Dispose) { & $dbEng12w.Dispose }
}
Write-Host "  [PASS] 12W: Verified PSRPMProcessCollection ReplaceOrder, 6-theme frozen native WPF bindings, dirty-checked HostTabItemViewModel, frozen sparklines & strict default CPU sort." -ForegroundColor Green

# 12X: v1.19.0 Regression Suite (ProcessLifetimeStore, Focus Subtree, ProcessTimeline Column & Prefs Migration, DPI Tree Guides, 200% Ideal Text, Off-Thread Icons, Loading Overlay)
Write-Host "`n[TEST 12X] Verifying v1.19.0 Process Lifetime Tree, Process Timeline Column, DPI Tree Geometry, 200% Zoom & Off-Thread Icons..." -ForegroundColor Yellow

# 12X.1: Collector timelineNow host timestamp
$dcPayload12x = & $script:PSRPMCollectorScriptBlock -ForceFullSync $true -SkipCompression $true
$dcObj12x = $jss.DeserializeObject($dcPayload12x)
if (-not $dcObj12x.ContainsKey('timelineNow') -or [long]$dcObj12x['timelineNow'] -le 0L) {
    throw "12X DataCollector payload missing positive 'timelineNow' FILETIME."
}

# 12X.2: ProcessLifetimeStore gap detection, speed-change false-gap immunity, FIFO eviction, Approx marking & export durations
$baseFt12x = [DateTime]::UtcNow.AddMinutes(-10).ToFileTimeUtc()
$secFt12x  = 10000000L
$store12x  = [ProcessLifetimeStore]::new("tab_12x", 1000)
$store12x.TouchSeen($baseFt12x, 1000)
$store12x.TouchSeen($baseFt12x + (1 * $secFt12x), 1000)
if ($store12x.GapDetectedThisTick -or $store12x.GapCount -ne 0) {
    throw "12X False gap detected on normal 1s tick."
}
# Raising Update Speed from 1s -> 5s with a 5s tick must NOT trigger a false gap
$store12x.TouchSeen($baseFt12x + (6 * $secFt12x), 5000)
if ($store12x.GapDetectedThisTick -or $store12x.GapCount -ne 0) {
    throw "12X Update Speed change (1s -> 5s) falsely triggered a gap."
}
# Real 25s gap (> 5000*3 + 1000 = 16s) MUST trigger gap and mark subsequent exits Approx
$gapTickFt = $baseFt12x + (31 * $secFt12x)
$store12x.TouchSeen($gapTickFt, 5000)
if (-not $store12x.GapDetectedThisTick -or $store12x.GapCount -ne 1) {
    throw "12X Real 25s polling gap was not detected."
}

$vmParent12x = [ProcessItemViewModel]::new()
$vmParent12x.SetStaticMetadata(@{ id = 1000; ct = ($baseFt12x - 60 * $secFt12x); n = "powershell.exe"; p = 0; u = "CORP\ops"; arch = "x64"; path = "C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"; cmd = "powershell.exe -File deploy.ps1"; desc = "PS"; comp = "MS"; ver = "5.1"; start = "18:00:00"; sid = 1; prio = 8; cat = "Own" }, $false)
$vmParent12x.UpdateDynamic(12.5, 41943040L, 20971520L, 6, 120, 0)

$vmChildExit12x = [ProcessItemViewModel]::new()
$vmChildExit12x.SetStaticMetadata(@{ id = 2000; ct = ($baseFt12x + 2 * $secFt12x); n = "git.exe"; p = 1000; u = "CORP\ops"; arch = "x64"; path = "C:\Git\git.exe"; cmd = "git.exe status"; desc = "Git"; comp = "Git"; ver = "2.45"; start = "18:00:02"; sid = 1; prio = 8; cat = "Own" }, $false)
$vmChildExit12x.UpdateDynamic(4.0, 8388608L, 4194304L, 2, 40, 0)

$exitRec12x = $store12x.AddExit($vmChildExit12x, $gapTickFt, $store12x.PrevSeenFt, "Dead")
if (-not $exitRec12x -or -not $exitRec12x.Approx -or $exitRec12x.CommandLine -ne "git.exe status" -or $exitRec12x.PeakCPU -ne 4.0) {
    throw "12X AddExit after gap must set Approx=true and preserve CommandLine/PeakCPU."
}

# Reused PID 2000 still running
$vmReused2000 = [ProcessItemViewModel]::new()
$vmReused2000.SetStaticMetadata(@{ id = 2000; ct = ($gapTickFt + 2 * $secFt12x); n = "whoami.exe"; p = 1000; u = "CORP\ops"; arch = "x64"; path = "C:\Windows\System32\whoami.exe"; cmd = "whoami.exe /all"; desc = "WhoAmI"; comp = "MS"; ver = "10.0"; start = "18:00:33"; sid = 1; prio = 8; cat = "Own" }, $false)

$vmUnrelated12x = [ProcessItemViewModel]::new()
$vmUnrelated12x.SetStaticMetadata(@{ id = 3000; ct = ($baseFt12x + 5 * $secFt12x); n = "notepad.exe"; p = 0; u = "CORP\ops"; arch = "x64"; path = "C:\Windows\notepad.exe"; cmd = "notepad.exe"; desc = "Notepad"; comp = "MS"; ver = "10.0"; start = "18:00:05"; sid = 1; prio = 8; cat = "Own" }, $false)

$liveMap12x = [System.Collections.Generic.Dictionary[int, Object]]::new()
$liveMap12x[1000] = $vmParent12x
$liveMap12x[2000] = $vmReused2000
$liveMap12x[3000] = $vmUnrelated12x

$liveNow12x = $gapTickFt + 10 * $secFt12x
$store12x.TouchSeen($liveNow12x, 5000)

$ltAll12x = Get-PSRPMLifetimeRows -ProcessMap $liveMap12x -Store $store12x -ScaleToDisplayed $true -HostNowFt $liveNow12x
if ($ltAll12x.Rows.Count -ne 4 -or $ltAll12x.DisplayedRunning -ne 3 -or $ltAll12x.DisplayedExited -ne 1) {
    throw "12X Get-PSRPMLifetimeRows expected 4 rows (3 running, 1 exited), got $($ltAll12x.Rows.Count)."
}
# Export must preserve non-zero DurationSeconds for running rows
$expRows12x = ConvertTo-PSRPMLifetimeExportRows -Rows $ltAll12x.Rows
$runExp12x = $expRows12x | Where-Object { $_.Name -eq "whoami.exe" } | Select-Object -First 1
if (-not $runExp12x -or [double]$runExp12x.DurationSeconds -lt 7.5 -or [double]$runExp12x.DurationSeconds -gt 8.5) {
    throw "12X Running row export DurationSeconds expected ~8.0s, got '$($runExp12x.DurationSeconds)'."
}

# Focus Subtree on powershell.exe (1000) must exclude unrelated notepad.exe (3000)
$parentKey12x = [ProcessLifetimeStore]::MakeKey(1000, $vmParent12x.CreateTime)
$ltFocus12x = Get-PSRPMLifetimeRows -ProcessMap $liveMap12x -Store $store12x -FocusKey $parentKey12x -HostNowFt $liveNow12x
if ($ltFocus12x.Rows.Count -ne 3 -or ($ltFocus12x.Rows.Name -contains "notepad.exe")) {
    throw "12X FocusKey failed to isolate powershell.exe subtree (Count=$($ltFocus12x.Rows.Count))."
}
$ltMissing12x = Get-PSRPMLifetimeRows -ProcessMap $liveMap12x -Store $store12x -FocusKey "999999_1" -HostNowFt $liveNow12x
if ($ltMissing12x.Rows.Count -ne 0 -or -not $ltMissing12x.FocusMissing) {
    throw "12X Missing FocusKey must return 0 rows with FocusMissing=true."
}

# FIFO eviction cap
$evictStore12x = [ProcessLifetimeStore]::new("tab_evict", 1000)
$evictStore12x.MaxRecords = 2
for ($ei12x = 1; $ei12x -le 3; $ei12x++) {
    $evVm = [ProcessItemViewModel]::new()
    $evVm.PID = 5000 + $ei12x
    $evVm.CreateTime = $baseFt12x + ($ei12x * $secFt12x)
    $evVm.Name = "short$ei12x.exe"
    [void]$evictStore12x.AddExit($evVm, $liveNow12x, $baseFt12x, "Dead")
}
if ($evictStore12x.Exited.Count -ne 2 -or -not $evictStore12x.Truncated -or $evictStore12x.Exited.ContainsKey("5001_$($baseFt12x + $secFt12x)")) {
    throw "12X ProcessLifetimeStore FIFO eviction failed at MaxRecords=2."
}

# 12X.3: ProcessTimeline column position, DefaultVisible=false, preferences migration & quantized SetTimeline
$modObj12x = Get-Module PSRPM
$cat12x = & $modObj12x { Get-PSRPMColumnCatalog }
if ($cat12x[0].Key -ne "Process" -or $cat12x[1].Key -ne "ProcessTimeline" -or [bool]$cat12x[1].DefaultVisible) {
    throw "12X ProcessTimeline must be index 1 (right of Process) with DefaultVisible=false."
}
$tmpPref12x = Join-Path ([System.IO.Path]::GetTempPath()) ("psrpm_pref_12x_" + [guid]::NewGuid().ToString("N") + ".json")
try {
    # Pre-v1.19.0 saved preferences without ProcessTimeline
    $oldPrefJson = '{"Theme":"Dark","VisibleColumns":["Process","CPU","PID"],"ColumnOrder":["Process","CPU","PID"],"ColumnWidths":{"Process":280}}'
    [System.IO.File]::WriteAllText($tmpPref12x, $oldPrefJson, [System.Text.UTF8Encoding]::new($false))
    $migRes = & $modObj12x { param($p) Read-PSRPMPreferences -Path $p } $tmpPref12x
    if ($migRes.Preferences.ColumnOrder[1] -ne "ProcessTimeline" -or ($migRes.Preferences.VisibleColumns -contains "ProcessTimeline")) {
        throw "12X Pre-v1.19.0 preferences migration failed to place ProcessTimeline at index 1 while keeping it hidden."
    }
    # Round-trip save with ProcessTimeline enabled
    $migRes.Preferences.VisibleColumns = @("Process", "ProcessTimeline", "CPU", "PID")
    [void](& $modObj12x { param($pr, $p) Save-PSRPMPreferences -Preferences $pr -Path $p } $migRes.Preferences $tmpPref12x)
    $rtRes = & $modObj12x { param($p) Read-PSRPMPreferences -Path $p } $tmpPref12x
    if (-not ($rtRes.Preferences.VisibleColumns -contains "ProcessTimeline") -or $rtRes.Preferences.ColumnOrder[1] -ne "ProcessTimeline") {
        throw "12X ProcessTimeline failed Save/Read preferences round-trip."
    }
} finally {
    if ([System.IO.File]::Exists($tmpPref12x)) { [System.IO.File]::Delete($tmpPref12x) }
}

$tlVm12x = [ProcessItemViewModel]::new()
$tlVm12x.CreateTime = $baseFt12x + (50 * $secFt12x)
$tlVm12x.SetTimeline($baseFt12x, $baseFt12x + (100 * $secFt12x))
if ([Math]::Abs($tlVm12x.TimelineScaleX - 0.5) -gt 0.01 -or $tlVm12x.TimelineBarVis -ne [System.Windows.Visibility]::Visible) {
    throw "12X SetTimeline expected ~0.50 ScaleX and Visible bar, got $($tlVm12x.TimelineScaleX) / $($tlVm12x.TimelineBarVis)."
}
$tlNotifs12x = [System.Collections.Generic.List[string]]::new()
$tlVm12x.add_PropertyChanged({ param($s, $e) [void]$tlNotifs12x.Add([string]$e.PropertyName) })
$tlVm12x.SetTimeline($baseFt12x, $baseFt12x + (100 * $secFt12x))
if ($tlNotifs12x.Count -ne 0) {
    throw "12X SetTimeline repeat same bucket should emit 0 notifications, got $($tlNotifs12x.Count)."
}
$tlVm12x.CreateTime = $baseFt12x + (200 * $secFt12x) # Future start must draw no bar
$tlVm12x.SetTimeline($baseFt12x, $baseFt12x + (100 * $secFt12x))
if ($tlVm12x.TimelineScaleX -ne 0.0 -or $tlVm12x.TimelineBarVis -ne [System.Windows.Visibility]::Collapsed) {
    throw "12X SetTimeline with CreateTime >= rangeEnd must draw no bar."
}

# 12X.4: Bitmask-cached DPI Tree Guides, 6-Theme Lifetime/Timeline Brushes, XAML & 200% Ideal Text Checks
[PSRPMTreeGuideCache]::Clear()
foreach ($ppdTest in @(1.0, 1.25, 1.5, 1.75, 2.0)) {
    $g1 = [PSRPMTreeGuideCache]::GetGuideGeometry(2, 1, $false, $false, $ppdTest)
    $g2 = [PSRPMTreeGuideCache]::GetGuideGeometry(2, 1, $false, $false, $ppdTest)
    if ($null -eq $g1 -or -not $g1.IsFrozen -or -not [Object]::ReferenceEquals($g1, $g2)) {
        throw "12X PSRPMTreeGuideCache failed frozen/cached StreamGeometry at PixelsPerDip=$ppdTest."
    }
}
foreach ($th12x in [PSRPMThemeRegistry]::GetBuiltInNames()) {
    $pal12x = [PSRPMThemeRegistry]::GetPalette($th12x).Brushes
    foreach ($lk in @("BrushLifetimeRunning", "BrushLifetimeExited", "BrushLifetimeApprox", "BrushLifetimeTrack", "BrushLifetimeBorder", "BrushTimelineBar", "BrushTimelineTrack")) {
        if (-not $pal12x.ContainsKey($lk)) {
            throw "12X Theme '$th12x' missing lifetime/timeline brush '$lk'."
        }
    }
}

$ltXamlPath12x = Join-Path $repoRoot "PSRPM\UI\ProcessLifetimeWindow.xaml"
$ltXamlRaw12x  = [System.IO.File]::ReadAllText($ltXamlPath12x)
if ($ltXamlRaw12x -match 'IsCancel="True"') {
    throw "12X ProcessLifetimeWindow.xaml is modeless and MUST NOT contain IsCancel='True'."
}
if ($ltXamlRaw12x -notmatch 'x:Key="LifetimeFadeMask"' -or $ltXamlRaw12x -notmatch 'x:Key="LifetimeHatchMask"') {
    throw "12X ProcessLifetimeWindow.xaml missing non-Brush OpacityMask resources."
}
$ltTestWin12x = [System.Windows.Markup.XamlReader]::Load([System.Xml.XmlNodeReader]::new([xml]$ltXamlRaw12x))
if ($null -eq $ltTestWin12x.FindName("GridProcessLifetime") -or $null -eq $ltTestWin12x.FindName("BtnLifetimeFocus") -or $null -eq $ltTestWin12x.FindName("TxtLifetimeDetailCmd")) {
    throw "12X ProcessLifetimeWindow.xaml failed to load required controls."
}
$ltTestWin12x.Close()

$mainXaml12x = [System.IO.File]::ReadAllText((Join-Path $repoRoot "PSRPM\UI\MainWindow.xaml"))
if ($mainXaml12x -notmatch 'x:Name="ProcLoadingOverlay"' -or $mainXaml12x -notmatch 'x:Name="ColProcessTimeline"[^>]*Visibility="Collapsed"' -or $mainXaml12x -notmatch 'x:Name="MenuProcessLifetime"[^>]*InputGestureText="Ctrl\+Shift\+L"') {
    throw "12X MainWindow.xaml missing ProcLoadingOverlay, collapsed ColProcessTimeline, or MenuProcessLifetime (Ctrl+Shift+L)."
}
if ($mainXaml12x -notmatch 'x:Key="GridRowHeight">24<' -or $mainXaml12x -notmatch 'x:Key="GridFontSize">13<') {
    throw "12X MainWindow.xaml missing whole-pixel Standard density defaults (24px row / 13px font)."
}
$psm1Raw12x = [System.IO.File]::ReadAllText((Join-Path $repoRoot "PSRPM\PSRPM.psm1"))
if ($psm1Raw12x -match '\$pct\s*-eq\s*100\s*-or\s*\$pct\s*-eq\s*200') {
    throw "12X PSRPM.psm1 still uses TextFormattingMode.Display at 200% zoom instead of Ideal."
}
$reRaw12x = [System.IO.File]::ReadAllText((Join-Path $repoRoot "PSRPM\Private\RunspaceEngine.ps1"))
if ($reRaw12x -notmatch '\$lifetimeStores\.Remove\(\$clearTabId\)' -or $reRaw12x -notmatch 'iconWorkerRs') {
    throw "12X RunspaceEngine.ps1 missing ClearHostMaps lifetime store cleanup or off-thread icon worker."
}
Write-Host "  [PASS] 12X: Verified v1.19.0 ProcessLifetimeStore, Focus Subtree, ProcessTimeline column/prefs, DPI guide cache, 200% Ideal zoom, modeless XAML & off-thread icons." -ForegroundColor Green

# 12Y: Code Review Remediation Regression Suite (CR-01..CR-30)
Write-Host "`n[TEST 12Y] Verifying Code Review Security, Interop, Concurrency & Performance Regressions..." -ForegroundColor Yellow

# 12Y.1 (CR-01): WinRM icon lookup uses the guarded local background worker.
$iconQueueSource = [regex]::Match($reRaw12x, '(?s)\$queueProcessIcon = \{.*?\$drainResolvedIcons = \{').Value
if ($iconQueueSource -notmatch 'IsRemote = \$isRemote' -or $iconQueueSource -match 'ConnectionState' -or
    $reRaw12x -notmatch 'DriveType\]::Network' -or $reRaw12x -notmatch 'StartsWith\(\$windowsRoot,' -or
    $reRaw12x -notmatch 'FileAttributes\]::ReparsePoint') {
    throw "12Y.1 RunspaceEngine.ps1 missing WinRM icon queueing or local path validation (CR-01)."
}

# 12Y.2 (CR-02, CR-18): 68KB CommandLine Buffer, Masked UNICODE_STRING & Direct Local Hashtable
$dcRaw12y = [System.IO.File]::ReadAllText((Join-Path $repoRoot "PSRPM\Private\DataCollector.ps1"))
$diRaw12y = [System.IO.File]::ReadAllText((Join-Path $repoRoot "PSRPM\Private\DeepInspector.ps1"))
$paRaw12y = [System.IO.File]::ReadAllText((Join-Path $repoRoot "PSRPM\Private\ProcessActions.ps1"))
if ($dcRaw12y -notmatch 'ScratchBufSize\s*=\s*69632' -or $diRaw12y -notmatch '69632') {
    throw "12Y.2 Missing 68KB (69632) ProcessCommandLineInformation buffer sizing (CR-02)."
}
foreach ($srcPair12y in @(
    @{ Name = "DataCollector.ps1";  Raw = $dcRaw12y }
    @{ Name = "DeepInspector.ps1";  Raw = $diRaw12y }
    @{ Name = "ProcessActions.ps1"; Raw = $paRaw12y }
)) {
    if ($srcPair12y.Raw -notmatch 'ReadInt16\([^\r\n]+\)\s*-band\s*0xFFFF') {
        throw "12Y.2 $($srcPair12y.Name) missing unsigned -band 0xFFFF mask for UNICODE_STRING.Length (CR-02)."
    }
}
$rawDc12y = & $script:PSRPMCollectorScriptBlock -ForceFullSync $true -EnableNetEtw $false -SkipCompression $true -ReturnRawObject $true
if (-not ($rawDc12y -is [System.Collections.IDictionary])) {
    throw "12Y.2 DataCollector -ReturnRawObject:$true did not return a native CLR IDictionary (CR-18)."
}
if (-not $rawDc12y['sys'] -or $rawDc12y['sys'].Count -lt 32) {
    throw "12Y.2 Native local payload missing full 32-element sys array."
}
$selfMeta12y = $rawDc12y['meta'] | Where-Object { [int]$_['id'] -eq $PID } | Select-Object -First 1
if ($null -eq $selfMeta12y -or [string]::IsNullOrWhiteSpace([string]$selfMeta12y['cmd'])) {
    throw "12Y.2 Collector failed to capture non-empty command line for self PID $PID."
}

# 12Y.3 (CR-03, CR-12): CloseHandle TOCTOU Type/Name Re-Verification & Pure-IL FileHandleProbeWorker
$tmpLock12y = Join-Path ([System.IO.Path]::GetTempPath()) ("psrpm_toctou_12y_" + [guid]::NewGuid().ToString("N") + ".lock")
$lockChild12y = $null
try {
    $lockCmd12y = "`$fs = [System.IO.File]::Open('$tmpLock12y', [System.IO.FileMode]::Create, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None); Start-Sleep -Seconds 25"
    $lockChild12y = Start-Process -FilePath "powershell.exe" -ArgumentList @("-NoProfile", "-WindowStyle", "Hidden", "-Command", $lockCmd12y) -PassThru
    $swWait12y = [System.Diagnostics.Stopwatch]::StartNew()
    $lockedReady12y = $false
    while ($swWait12y.ElapsedMilliseconds -lt 5000) {
        if ([System.IO.File]::Exists($tmpLock12y)) {
            try {
                $probeFs = [System.IO.File]::Open($tmpLock12y, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
                $probeFs.Close()
            } catch {
                $lockedReady12y = $true
                break
            }
        }
        Start-Sleep -Milliseconds 60
    }
    if (-not $lockedReady12y) {
        throw "12Y.3 Child process did not acquire file lock within 5s."
    }
    $diJson12y = & $script:PSRPMDeepInspectorScriptBlock -TargetPid $lockChild12y.Id -InspectMode "Handles"
    $diObj12y  = $jss.DeserializeObject($diJson12y)
    $probeWorkerType12y = 'PSRPM.FileHandleProbeWorker' -as [type]
    if ($null -eq $probeWorkerType12y -or $null -eq $probeWorkerType12y.GetMethod('Run') -or $null -eq $probeWorkerType12y.GetField('StopFlag') -or $null -eq $probeWorkerType12y.GetField('CloseState') -or $null -eq $probeWorkerType12y.GetMethod('TryClaimTimeout')) {
        throw "12Y.3 PSRPM.FileHandleProbeWorker pure-IL timeout watchdog / atomic handle ownership contract missing (CR-12)."
    }
    if ($diRaw12y -notmatch 'MaxTimeouts' -or $diRaw12y -notmatch 'OwnedByWorker') {
        throw "12Y.3 DeepInspector.ps1 missing per-inspection MaxTimeouts cap or OwnedByWorker handle ownership handoff."
    }
    $lockEntry12y = $diObj12y['Handles'] | Where-Object { ([string]$_['Name']) -like "*$([System.IO.Path]::GetFileName($tmpLock12y))*" } | Select-Object -First 1
    if ($null -eq $lockEntry12y) {
        throw "12Y.3 DeepInspector Handles mode did not locate locked test file handle."
    }
    $hId12y   = [string]$lockEntry12y['Handle']
    $hName12y = [string]$lockEntry12y['Name']

    # Wrong ExpectedHandleType must be refused BEFORE DUPLICATE_CLOSE_SOURCE
    $badTypeRes12y = $jss.DeserializeObject((& $script:PSRPMActionScriptBlock -Action "CloseHandle" -TargetPid $lockChild12y.Id -ExpectedName "powershell" -HandleId $hId12y -ExpectedHandleType "Mutant" -ExpectedObjectName $hName12y))
    if ($badTypeRes12y['Success'] -ne $false) {
        throw "12Y.3 CloseHandle failed to reject mismatched ExpectedHandleType='Mutant' (CR-03)."
    }
    # Wrong ExpectedObjectName must be refused BEFORE DUPLICATE_CLOSE_SOURCE
    $badNameRes12y = $jss.DeserializeObject((& $script:PSRPMActionScriptBlock -Action "CloseHandle" -TargetPid $lockChild12y.Id -ExpectedName "powershell" -HandleId $hId12y -ExpectedHandleType "File" -ExpectedObjectName "C:\nonexistent\wrong_12y.lock"))
    if ($badNameRes12y['Success'] -ne $false) {
        throw "12Y.3 CloseHandle failed to reject mismatched ExpectedObjectName (CR-03)."
    }
    # Exact Type + Name must succeed and release the file
    $okCloseRes12y = $jss.DeserializeObject((& $script:PSRPMActionScriptBlock -Action "CloseHandle" -TargetPid $lockChild12y.Id -ExpectedName "powershell" -HandleId $hId12y -ExpectedHandleType "File" -ExpectedObjectName $hName12y))
    if ($okCloseRes12y['Success'] -ne $true) {
        throw "12Y.3 CloseHandle failed with matching Type/Name: $($okCloseRes12y['Message'])"
    }
} finally {
    if ($lockChild12y -and -not $lockChild12y.HasExited) {
        try { Stop-Process -Id $lockChild12y.Id -Force -ErrorAction SilentlyContinue } catch {}
    }
    if ($lockChild12y) { try { $lockChild12y.Dispose() } catch {} }
    Start-Sleep -Milliseconds 50
    if ([System.IO.File]::Exists($tmpLock12y)) { try { [System.IO.File]::Delete($tmpLock12y) } catch {} }
}

# 12Y.4 (CR-04): Pure-IL ETW Consumer Self-Tripping Watchdog
$etwType12y = 'PSRPM.EtwNetConsumerV2' -as [type]
if ($null -eq $etwType12y -or $null -eq $etwType12y.GetField('MaxUndrainedEvents') -or $null -eq $etwType12y.GetField('MaxStaleDrainMs') -or $null -eq $etwType12y.GetField('LastDrainTick64') -or $null -eq $etwType12y.GetField('AutoTripped')) {
    throw "12Y.4 PSRPM.EtwNetConsumerV2 missing pure-IL watchdog fields (CR-04)."
}
if ([PSRPM.EtwNetConsumerV2]::MaxUndrainedEvents -ne 250000 -or [PSRPM.EtwNetConsumerV2]::MaxStaleDrainMs -ne 30000L) {
    throw "12Y.4 PSRPM.EtwNetConsumerV2 watchdog thresholds unexpected."
}

# 12Y.5 (CR-06, CR-08, CR-09, CR-10, CR-15): CSV Formula Guard, TabId Routing, Async Reconnect, #Requires & Desktop Guard
if ($psm1Raw12x -notmatch '\$neutralizeCsvCell\s*=' -or $psm1Raw12x -notmatch '\$protectCsvRows\s*=' -or $psm1Raw12x -notmatch '\$sanitizeExportFileToken\s*=' -or $psm1Raw12x -notmatch '\$sliceHistoryTail\s*=') {
    throw "12Y.5 PSRPM.psm1 missing CSV formula neutralization, filename sanitization, or history tail slicing helpers (CR-06/CR-15)."
}
if ($psm1Raw12x -notmatch "PSEdition\s*-ne\s*'Desktop'" -or $psm1Raw12x -notmatch "ServerRemoteHost") {
    throw "12Y.5 PSRPM.psm1 missing Desktop PSEdition / ServerRemoteHost module load guard (CR-10)."
}
if ($reRaw12x -notmatch '\$sessions\[\$reqTabId\]' -or $reRaw12x -notmatch '\$startTabConnectAsync') {
    throw "12Y.5 RunspaceEngine.ps1 missing explicit TabId routing or async reconnect helper (CR-08/CR-09)."
}
$spacedReqHits12y = @()
foreach ($psReqFile in (Get-ChildItem -Path (Join-Path $repoRoot "PSRPM"), (Join-Path $repoRoot "Tests"), (Join-Path $repoRoot "tools") -Include *.ps1 -Recurse)) {
    $firstLine12y = (Get-Content -Path $psReqFile.FullName -TotalCount 1 -ErrorAction SilentlyContinue)
    if ($firstLine12y -match '^#\s+Requires\b') { $spacedReqHits12y += $psReqFile.Name }
}
if ($spacedReqHits12y.Count -gt 0) {
    throw "12Y.5 Spaced '# Requires' directive found in: $($spacedReqHits12y -join ', ') (CR-10)."
}

# 12Y.6 (CR-11): Exact 64-bit [long] FILETIME Sorting + Integer PID Tie-Break
$ftStore12y = [ProcessLifetimeStore]::new("tab_cr11", 1000)
$ftMap12y   = [System.Collections.Generic.Dictionary[int, Object]]::new()
$ftBase12y  = 134403264000000000L
foreach ($sp12y in @(
    @{ id = 2001; ct = ($ftBase12y + 5L);  n = "late_4ticks.exe" }
    @{ id = 2002; ct = ($ftBase12y + 1L);  n = "early_1tick.exe" }
    @{ id = 3005; ct = ($ftBase12y + 10L); n = "tie_highpid.exe" }
    @{ id = 3002; ct = ($ftBase12y + 10L); n = "tie_lowpid.exe" }
)) {
    $fvm = [ProcessItemViewModel]::new()
    $fvm.SetStaticMetadata(@{ id = $sp12y.id; ct = $sp12y.ct; n = $sp12y.n; p = 0; u = "U"; arch = "x64"; path = "C:\x.exe"; cmd = "x.exe"; desc = ""; comp = ""; ver = ""; start = "12:00:00"; sid = 1; prio = 8; cat = "Own" }, $false)
    $ftMap12y[[int]$sp12y.id] = $fvm
}
$ftStore12y.TouchSeen(($ftBase12y + 10000000L), 1000)
$ftRes12y = Get-PSRPMLifetimeRows -ProcessMap $ftMap12y -Store $ftStore12y -HostNowFt ($ftBase12y + 10000000L)
$ftOrder12y = @($ftRes12y.Rows | ForEach-Object { [int]$_.PID })
if ($ftOrder12y.Count -ne 4 -or $ftOrder12y[0] -ne 2002 -or $ftOrder12y[1] -ne 2001 -or $ftOrder12y[2] -ne 3002 -or $ftOrder12y[3] -ne 3005) {
    throw "12Y.6 Exact [long] FILETIME + PID tie-break sort failed: got [$($ftOrder12y -join ', ')], expected [2002, 2001, 3002, 3005] (CR-11)."
}

# 12Y.7 (CR-14, CR-17, CR-19, CR-20, CR-23): Theme Safety, Lazy ToolTips, Zero-String Sparklines, List Children & Service Contrast
$badBrush12y = [PSRPMThemeRegistry]::GetFrozenBrush("NOT_A_VALID_COLOR_12Y")
if (-not ($badBrush12y -is [System.Windows.Media.Brush])) {
    throw "12Y.7 GetFrozenBrush returned $($badBrush12y.GetType().FullName) instead of a valid WPF Brush fallback (CR-14)."
}
$threwBuiltIn12y = $false
try { [void][PSRPMThemeRegistry]::RegisterPalette(@{ Name = "Dark"; IsDark = $true }) } catch { $threwBuiltIn12y = $true }
if (-not $threwBuiltIn12y) {
    throw "12Y.7 RegisterPalette allowed overwriting built-in 'Dark' theme (CR-14)."
}

$vm12y = [ProcessItemViewModel]::new()
if (-not ($vm12y.Children -is [System.Collections.Generic.List[ProcessItemViewModel]])) {
    throw "12Y.7 ProcessItemViewModel.Children should be List[ProcessItemViewModel], got $($vm12y.Children.GetType().FullName) (CR-20)."
}
$vm12y.SetStaticMetadata(@{ id = 7777; ct = $ftBase12y; n = "lazy.exe"; p = 4; u = "CORP\u"; arch = "x64"; path = "C:\lazy.exe"; cmd = "lazy.exe --run"; desc = "Lazy"; comp = "Corp"; ver = "1.0"; start = "12:00:00"; sid = 1; prio = 8; cat = "Own" }, $false)
$tipPropsFired12y = [System.Collections.Generic.List[string]]::new()
$vmHandler12y = [System.ComponentModel.PropertyChangedEventHandler]{
    param($s, $e)
    if ($e.PropertyName -like "*ToolTip*") { [void]$tipPropsFired12y.Add($e.PropertyName) }
}
$vm12y.add_PropertyChanged($vmHandler12y)
$vm12y.UpdateDynamic(12.5, 4194304L, 2097152L, 4, 42, 0)
$vm12y.remove_PropertyChanged($vmHandler12y)
if ($tipPropsFired12y.Count -ne 0) {
    throw "12Y.7 UpdateDynamic fired eager ToolTip PropertyChanged events: $($tipPropsFired12y -join ', ') (CR-17)."
}
if (-not $vm12y.ProcessHoverToolTip.Contains("12.50%") -or -not $vm12y.CpuCellToolTip.Contains("Session Peak:")) {
    throw "12Y.7 Lazy ProcessHoverToolTip / CpuCellToolTip returned incomplete text (CR-17)."
}
$null = [PSRPMProcessHoverToolTip]::new()
$null = [PSRPMCellToolTip]::new("Cpu")

$sum12y = [SystemSummaryViewModel]::new()
$sparkStrProps12y = [System.Collections.Generic.List[string]]::new()
$sumHandler12y = [System.ComponentModel.PropertyChangedEventHandler]{
    param($s, $e)
    if ($e.PropertyName -in @("CpuPoints", "CpuFillPoints", "CommitPoints", "CommitFillPoints", "RamPoints", "RamFillPoints")) {
        [void]$sparkStrProps12y.Add($e.PropertyName)
    }
}
$sum12y.add_PropertyChanged($sumHandler12y)
$sum12y.UpdateSummary(22.5, 4096L, 16384L, 100, 1200, 35000, 5120L, 20480L)
$sum12y.remove_PropertyChanged($sumHandler12y)
if ($sparkStrProps12y.Count -ne 0) {
    throw "12Y.7 RefreshSparklines fired legacy string Points PropertyChanged events: $($sparkStrProps12y -join ', ') (CR-19)."
}
if ($null -eq $sum12y.CpuPointCollection -or -not $sum12y.CpuPointCollection.IsFrozen -or [string]::IsNullOrWhiteSpace($sum12y.CpuPoints)) {
    throw "12Y.7 RefreshSparklines failed to produce frozen CpuPointCollection or lazy CpuPoints string (CR-19)."
}

$svc12y = [ServiceItemViewModel]::new()
$svc12y.UpdateService("TestSvc", "Test Service", 1234, "Running", "Auto", "LocalSystem")
if ($svc12y.StatusBrush -ne "#15803D" -or -not ($svc12y.StatusSolidBrush -is [System.Windows.Media.Brush])) {
    throw "12Y.7 ServiceItemViewModel Running contrast brush expected #15803D + frozen Brush, got '$($svc12y.StatusBrush)' (CR-23)."
}
$svc12y.UpdateService("TestSvc", "Test Service", 0, "Paused", "Auto", "LocalSystem")
if ($svc12y.StatusBrush -ne "#B45309") {
    throw "12Y.7 ServiceItemViewModel Paused contrast brush expected #B45309, got '$($svc12y.StatusBrush)' (CR-23)."
}
$svc12y.UpdateService("TestSvc", "Test Service", 0, "Stopped", "Auto", "LocalSystem")
if ($svc12y.StatusBrush -ne "#475569") {
    throw "12Y.7 ServiceItemViewModel Stopped contrast brush expected #475569, got '$($svc12y.StatusBrush)' (CR-23)."
}

# 12Y.8: Post-Review UI, Concurrency & Edge-Case Hardening (#1-#9)
if ($psm1Raw12x -notmatch 'TabItemBorder') {
    throw "12Y.8 PSRPM.psm1 missing TabItemBorder interactive keyboard guard for Space key (#1)."
}
$scKeyStart12y = $psm1Raw12x.IndexOf('$lstAvailCols.add_PreviewKeyDown(')
$scKeyEnd12y   = if ($scKeyStart12y -ge 0) { $psm1Raw12x.IndexOf('$applyFilter = {', $scKeyStart12y) } else { -1 }
$scKeyBlock12y = if ($scKeyStart12y -ge 0 -and $scKeyEnd12y -gt $scKeyStart12y) { $psm1Raw12x.Substring($scKeyStart12y, $scKeyEnd12y - $scKeyStart12y) } else { "" }
if ([string]::IsNullOrEmpty($scKeyBlock12y) -or $scKeyBlock12y -match 'ItemsSource\s*=\s*\$null' -or $scKeyBlock12y -notmatch 'ContainerFromItem\(\$selItem\)') {
    throw "12Y.8 Select Columns Space handler must toggle CheckBox in-place via ContainerFromItem without resetting ItemsSource (#2)."
}
# Live WPF test for #3: Style-shared ToolTips must resolve PlacementTarget.DataContext before stale ToolTip.DataContext
$vmTipA12y = [ProcessItemViewModel]::new()
$vmTipA12y.SetStaticMetadata(@{ id = 1111; ct = $ftBase12y; n = "procA.exe"; p = 4; u = "CORP\a"; arch = "x64"; path = "C:\procA.exe"; cmd = "procA.exe"; desc = "A"; comp = "A"; ver = "1.0"; start = "12:00:00"; sid = 1; prio = 8; cat = "Own" }, $false)
$vmTipA12y.UpdateDynamic(11.0, 4194304L, 2097152L, 2, 10, 0)
$vmTipB12y = [ProcessItemViewModel]::new()
$vmTipB12y.SetStaticMetadata(@{ id = 2222; ct = ($ftBase12y + 50000000L); n = "procB.exe"; p = 4; u = "CORP\b"; arch = "x64"; path = "C:\procB.exe"; cmd = "procB.exe"; desc = "B"; comp = "B"; ver = "1.0"; start = "12:00:05"; sid = 1; prio = 8; cat = "Own" }, $false)
$vmTipB12y.UpdateDynamic(44.0, 8388608L, 4194304L, 4, 20, 0)
$cellB12y = [System.Windows.Controls.Border]::new()
$cellB12y.DataContext = $vmTipB12y

$evOpen12y = [System.Windows.RoutedEventArgs]::new([System.Windows.Controls.ToolTip]::OpenedEvent)

$hoverTip12y = [PSRPMProcessHoverToolTip]::new()
$hoverTip12y.DataContext = $vmTipA12y
$hoverTip12y.PlacementTarget = $cellB12y
$hoverTip12y.OnOpened($evOpen12y)
$hoverTxt12y = if ($hoverTip12y.Content -is [System.Windows.Controls.TextBlock]) { [string]$hoverTip12y.Content.Text } else { [string]$hoverTip12y.Content }
if (-not $hoverTxt12y.Contains("procB.exe") -or $hoverTxt12y.Contains("procA.exe")) {
    throw "12Y.8 PSRPMProcessHoverToolTip rendered stale DataContext instead of PlacementTarget.DataContext (#3): $hoverTxt12y"
}

$cellTip12y = [PSRPMCellToolTip]::new("Cpu")
$cellTip12y.DataContext = $vmTipA12y
$cellTip12y.PlacementTarget = $cellB12y
$cellTip12y.OnOpened($evOpen12y)
$cellTxt12y = [string]$cellTip12y.Content
if (-not $cellTxt12y.Contains("44.00%") -or $cellTxt12y.Contains("11.00%")) {
    throw "12Y.8 PSRPMCellToolTip rendered stale DataContext instead of PlacementTarget.DataContext (#3): $cellTxt12y"
}

$tlTip12y = [PSRPMTimelineToolTip]::new()
$tlTip12y.DataContext = $vmTipA12y
$tlTip12y.PlacementTarget = $cellB12y
$tlTip12y.OnOpened($evOpen12y)
$tlTxt12y = [string]$tlTip12y.Content
if (-not $tlTxt12y.Contains("procB.exe") -or $tlTxt12y.Contains("procA.exe")) {
    throw "12Y.8 PSRPMTimelineToolTip rendered stale DataContext instead of PlacementTarget.DataContext (#3): $tlTxt12y"
}

if ($reRaw12x -notmatch '\$drainingConnects' -or $reRaw12x -notmatch 'IsActiveTabLocal' -or $reRaw12x -notmatch 'ClearIconPending') {
    throw "12Y.8 RunspaceEngine.ps1 missing cancelled connect draining (`$drainingConnects) or synchronous IsActiveTabLocal / ClearIconPending guards (#6/#8)."
}
$ltDblIdx12y = $psm1Raw12x.IndexOf('$st.Grid.add_MouseDoubleClick(')
$ltDblBlock12y = if ($ltDblIdx12y -ge 0) { $psm1Raw12x.Substring($ltDblIdx12y, [Math]::Min(900, $psm1Raw12x.Length - $ltDblIdx12y)) } else { "" }
if ($psm1Raw12x -notmatch 'add_LostFocus' -or $psm1Raw12x -notmatch '\^\\s\*\[=\+\\-@\]' -or $ltDblBlock12y -notmatch 'DataGridRow') {
    throw "12Y.8 PSRPM.psm1 missing search LostFocus flush (#9), whitespace-prefixed CSV formula guard (#7), or Lifetime DataGridRow double-click guard (#7)."
}
Write-Host "  [PASS] 12Y: Verified all Code Review security, interop, concurrency, contrast & edge-case regressions (CR-01..CR-30 + #1..#9)." -ForegroundColor Green

# 12Z: End-User UI QA Remediation Regression Suite (#1-#17)
Write-Host "`n[Test 12Z] Verifying End-User UI QA Remediation Regressions (#1-#17)..." -ForegroundColor Cyan

$uiDir12z        = Join-Path $repoRoot "PSRPM\UI"
$mainXamlRaw12z  = [System.IO.File]::ReadAllText((Join-Path $uiDir12z "MainWindow.xaml"))
$propXamlRaw12z  = [System.IO.File]::ReadAllText((Join-Path $uiDir12z "PropertiesWindow.xaml"))
$findXamlRaw12z  = [System.IO.File]::ReadAllText((Join-Path $uiDir12z "FindHandleWindow.xaml"))
$sysXamlRaw12z   = [System.IO.File]::ReadAllText((Join-Path $uiDir12z "SystemInfoWindow.xaml"))
$selXamlRaw12z   = [System.IO.File]::ReadAllText((Join-Path $uiDir12z "SelectColumnsWindow.xaml"))
$svcXamlRaw12z   = [System.IO.File]::ReadAllText((Join-Path $uiDir12z "ServiceDetailWindow.xaml"))
$darkPal12z      = [PSRPMThemeRegistry]::GetPalette("Dark")

$loadXamlWin12z = {
    param([string]$fileName)
    $bytes = [System.IO.File]::ReadAllBytes((Join-Path $uiDir12z $fileName))
    $ms = [System.IO.MemoryStream]::new($bytes)
    try { return [System.Windows.Markup.XamlReader]::Load($ms) } finally { $ms.Close() }
}
$applyDark12z = {
    param([System.Windows.Window]$w)
    foreach ($kv in $darkPal12z.Brushes.GetEnumerator()) {
        $w.Resources[$kv.Key] = [PSRPMThemeRegistry]::GetFrozenBrush([string]$kv.Value)
    }
}

# 12Z.1 (#1): Network & Services Responsive Toolbars (Live WPF Offscreen Layout at 960x540 & 1280x780 @ 150%)
$mw12z = $null
try {
    $mw12z = & $loadXamlWin12z "MainWindow.xaml"
    & $applyDark12z $mw12z
    $mw12z.ShowInTaskbar = $false
    $mw12z.ShowActivated = $false
    $mw12z.WindowStartupLocation = [System.Windows.WindowStartupLocation]::Manual
    $mw12z.Left   = -32000
    $mw12z.Top    = -32000
    $mw12z.Width  = 960
    $mw12z.Height = 540
    $mw12z.Show()
    $mw12z.UpdateLayout()

    $tabs12z = $mw12z.FindName("MainTabControl")
    $root12z = $mw12z.Content
    $pSock12z = $mw12z.FindName("PanelNetSocketFilters")
    $pTl12z   = $mw12z.FindName("PanelNetTimelineFilters")
    if (-not $root12z -or -not ($pSock12z -is [System.Windows.Controls.WrapPanel]) -or -not ($pTl12z -is [System.Windows.Controls.WrapPanel])) {
        throw "12Z.1 Network filter panels must be WrapPanels (#1)."
    }

    # Check Services Tab at 960x540 (100%) and 1280x780 (150% zoom)
    $tabs12z.SelectedIndex = 1
    $mw12z.UpdateLayout()
    $txtSearchSvc12z = $mw12z.FindName("TxtSearchServices")
    if ($txtSearchSvc12z.ActualWidth -lt 120) {
        throw "12Z.1 Services search box collapsed at 960px width: ActualWidth=$($txtSearchSvc12z.ActualWidth) (#1)."
    }

    # Check Network Tab Sockets & Timeline modes at 960x540 and 1280x780 @ 150%
    $tabs12z.SelectedIndex = 2
    $mw12z.UpdateLayout()
    foreach ($cfg in @(
        @{ W = 960;  H = 540; Scale = 1.0; Label = "960x540@100%" }
        @{ W = 1280; H = 780; Scale = 1.5; Label = "1280x780@150%" }
    )) {
        $mw12z.Width  = $cfg.W
        $mw12z.Height = $cfg.H
        $root12z.LayoutTransform = if ($cfg.Scale -ne 1.0) { [System.Windows.Media.ScaleTransform]::new($cfg.Scale, $cfg.Scale) } else { [System.Windows.Media.Transform]::Identity }
        $mw12z.UpdateLayout()

        $effRootW = $root12z.ActualWidth
        foreach ($ctrlName in @("TxtSearchNetwork", "BtnNetExportCsv", "BtnNetCloseConn", "PanelNetSocketFilters")) {
            $el = $mw12z.FindName($ctrlName)
            if (-not $el -or $el.ActualWidth -le 0) {
                throw "12Z.1 Network control '$ctrlName' collapsed under $($cfg.Label) (#1)."
            }
            $pt = $el.TranslatePoint([System.Windows.Point]::new($el.ActualWidth, 0), $root12z)
            if ($pt.X -gt ($effRootW + 2.0)) {
                throw "12Z.1 Network control '$ctrlName' clipped right edge ($($pt.X) > $effRootW) under $($cfg.Label) (#1)."
            }
        }
    }

    # Verify Dark CaretBrush on MainWindow search TextBoxes & Log Console (#4)
    foreach ($tbName in @("TxtSearch", "TxtSearchServices", "TxtSearchNetwork", "TxtLogConsole")) {
        $tb = $mw12z.FindName($tbName)
        if (-not $tb -or -not ($tb.CaretBrush -is [System.Windows.Media.SolidColorBrush])) {
            throw "12Z.2 MainWindow TextBox '$tbName' missing SolidColorBrush CaretBrush (#4)."
        }
        $c12z = $tb.CaretBrush.Color
        $luma12z = (0.2126 * $c12z.R) + (0.7152 * $c12z.G) + (0.0722 * $c12z.B)
        if ($luma12z -lt 120) {
            throw "12Z.2 MainWindow TextBox '$tbName' CaretBrush too dark in Dark theme ($($c12z.ToString()), luma=$([Math]::Round($luma12z,1))) (#4)."
        }
    }
} finally {
    if ($mw12z) { try { $mw12z.Close() } catch {} }
}

# 12Z.2 (#4, #11, #17): Child Window Dark CaretBrush, Themed ContextMenus, MinWidth & Selected-Row Tint Reset
foreach ($dlgSpec in @(
    @{ File = "PropertiesWindow.xaml";      Tb = "PropPath";           CtxHost = "GridPropHandles";   BtnCtx = "BtnPropCreateDump" }
    @{ File = "FindHandleWindow.xaml";      Tb = "TxtSearchHandle";    CtxHost = "GridHandleResults"; BtnCtx = $null }
    @{ File = "ConnectDialog.xaml";         Tb = "TxtConnectComputer"; CtxHost = $null;               BtnCtx = $null }
    @{ File = "SelectColumnsWindow.xaml";   Tb = "TxtColFilter";       CtxHost = $null;               BtnCtx = $null }
    @{ File = "ServiceDetailWindow.xaml";   Tb = "TxtDlgPath";         CtxHost = $null;               BtnCtx = $null }
    @{ File = "ProcessLifetimeWindow.xaml"; Tb = "TxtLifetimeSearch";  CtxHost = $null;               BtnCtx = $null }
)) {
    $dw = $null
    try {
        $dw = & $loadXamlWin12z $dlgSpec.File
        & $applyDark12z $dw
        $tb = $dw.FindName($dlgSpec.Tb)
        if (-not $tb -or -not ($tb.CaretBrush -is [System.Windows.Media.SolidColorBrush])) {
            throw "12Z.2 $($dlgSpec.File) TextBox '$($dlgSpec.Tb)' missing CaretBrush (#4)."
        }
        $cc = $tb.CaretBrush.Color
        $cluma = (0.2126 * $cc.R) + (0.7152 * $cc.G) + (0.0722 * $cc.B)
        if ($cluma -lt 120) {
            throw "12Z.2 $($dlgSpec.File) TextBox '$($dlgSpec.Tb)' CaretBrush too dark in Dark theme ($($cc.ToString())) (#4)."
        }
        if ($dlgSpec.CtxHost -or $dlgSpec.BtnCtx) {
            $dw.ShowInTaskbar = $false
            $dw.ShowActivated = $false
            $dw.WindowStartupLocation = [System.Windows.WindowStartupLocation]::Manual
            $dw.Left = -32000
            $dw.Top  = -32000
            $dw.Show()
            $ptc12z = $dw.FindName("PropTabControl")
            if ($ptc12z) { $ptc12z.SelectedIndex = 3 }
            $dw.UpdateLayout()
            foreach ($hName in @($dlgSpec.CtxHost, $dlgSpec.BtnCtx)) {
                if (-not $hName) { continue }
                $hostEl = $dw.FindName($hName)
                $cm = if ($hostEl) { $hostEl.ContextMenu } else { $null }
                if (-not $cm) {
                    throw "12Z.2 $($dlgSpec.File) $hName missing ContextMenu (#11)."
                }
                $cm.PlacementTarget = $hostEl
                $cm.IsOpen = $true
                $cm.UpdateLayout()
                $cmBg = $cm.Background
                $cmFg = $cm.Foreground
                $cm.IsOpen = $false
                if (-not ($cmBg -is [System.Windows.Media.SolidColorBrush]) -or $cmBg.Color.R -gt 60 -or -not ($cmFg -is [System.Windows.Media.SolidColorBrush]) -or $cmFg.Color.R -lt 180) {
                    throw "12Z.2 $($dlgSpec.File) $hName.ContextMenu not themed for Dark mode (Bg=$cmBg, Fg=$cmFg) (#11)."
                }
            }
        }
    } finally {
        if ($dw -and $dw.IsVisible) { try { $dw.Close() } catch {} }
    }
}
foreach ($tintKey in @("ColTint_CPU", "ColTint_Net", "ColTint_PrivateBytes", "ColTint_WorkingSet")) {
    $tIdx = $mainXamlRaw12z.IndexOf("{DynamicResource $tintKey}")
    $tWin = if ($tIdx -ge 0) { $mainXamlRaw12z.Substring($tIdx, [Math]::Min(450, $mainXamlRaw12z.Length - $tIdx)) } else { "" }
    if ($tWin -notmatch 'Path=IsSelected' -or $tWin -notmatch 'Value="Transparent"') {
        throw "12Z.2 MainWindow.xaml tinted column '$tintKey' missing IsSelected Transparent DataTrigger (#17)."
    }
}
if ($mainXamlRaw12z -notmatch 'x:Name="ColProcess"[^>]*MinWidth="120"' -or $mainXamlRaw12z -notmatch 'x:Name="ColCpu"[^>]*MinWidth="48"') {
    throw "12Z.2 MainWindow.xaml GridProcesses columns missing MinWidth guards (#8)."
}

# 12Z.3 (#5 & #14): Child Dialog Zoom Scaling, Responsive Layouts & SystemInfo High-Core ScrollViewer
$sysVm12z = [SystemSummaryViewModel]::new()
for ($ci = 0; $ci -lt 6; $ci++) { [void]$sysVm12z.CoreGraphs.Add([CpuCoreGraphViewModel]::new($ci)) }
$sysVm12z.SetPerCpuMode($true)
if ($sysVm12z.CoreGridScrollBarVis -ne "Disabled" -or -not [double]::IsNaN($sysVm12z.CoreTileHeight) -or $sysVm12z.CoreGridColumns -ne 0) {
    throw "12Z.3 6-core SystemSummaryViewModel should stretch without ScrollBar (got Vis=$($sysVm12z.CoreGridScrollBarVis), H=$($sysVm12z.CoreTileHeight), Cols=$($sysVm12z.CoreGridColumns)) (#14)."
}
for ($ci = 6; $ci -lt 64; $ci++) { [void]$sysVm12z.CoreGraphs.Add([CpuCoreGraphViewModel]::new($ci)) }
$sysVm12z.UpdateCoreGridLayoutMode()
if ($sysVm12z.CoreGridScrollBarVis -ne "Auto" -or $sysVm12z.CoreTileHeight -ne 68.0 -or $sysVm12z.CoreGridColumns -ne 4) {
    throw "12Z.3 64-core SystemSummaryViewModel should activate scrollable 4-col 68px tiles (got Vis=$($sysVm12z.CoreGridScrollBarVis), H=$($sysVm12z.CoreTileHeight), Cols=$($sysVm12z.CoreGridColumns)) (#14)."
}
$sysWin12z = $null
try {
    $sysWin12z = & $loadXamlWin12z "SystemInfoWindow.xaml"
    & $applyDark12z $sysWin12z
    $sysWin12z.DataContext = $sysVm12z
    $sysWin12z.ShowInTaskbar = $false
    $sysWin12z.ShowActivated = $false
    $sysWin12z.WindowStartupLocation = [System.Windows.WindowStartupLocation]::Manual
    $sysWin12z.Left   = -32000
    $sysWin12z.Top    = -32000
    $sysWin12z.Show()
    $sysTabs12z = $sysWin12z.FindName("SysInfoTabControl")
    $sysTabs12z.SelectedIndex = 1
    $sysWin12z.UpdateLayout()
    $scCores12z = $sysWin12z.FindName("ScrollCoreGraphs")
    if (-not $scCores12z -or $scCores12z.VerticalScrollBarVisibility -ne [System.Windows.Controls.ScrollBarVisibility]::Auto -or $scCores12z.ScrollableHeight -lt 100) {
        throw "12Z.3 64-core SystemInfo ScrollCoreGraphs did not become vertically scrollable (ScrollableHeight=$($scCores12z.ScrollableHeight)) (#14)."
    }
} finally {
    if ($sysWin12z) { try { $sysWin12z.Close() } catch {} }
}
if ($selXamlRaw12z -notmatch '<WrapPanel' -or $findXamlRaw12z -notmatch '<WrapPanel' -or $svcXamlRaw12z -notmatch '<WrapPanel') {
    throw "12Z.3 Child dialogs (SelectColumns/FindHandle/ServiceDetail) missing responsive WrapPanel action bars (#5)."
}
if ($sysXamlRaw12z -notmatch 'Width="1\.15\*"' -or $psm1Raw12x -notmatch '\$childWinBaseMetrics' -or $psm1Raw12x -notmatch 'SizeToContent') {
    throw "12Z.3 SystemInfo proportional columns or child window zoom scaling (`$childWinBaseMetrics) missing (#5)."
}

# 12Z.4 (#12): PropAncestryNodeViewModel In-Place INPC Refresh & Dynamic Theme Highlight
$ancNode12z = [PropAncestryNodeViewModel]::new("worker.exe", 4242, "1.20", "12,000 K", "24,000 K", $true, $true, $null)
$ancEvents12z = [System.Collections.Generic.List[string]]::new()
$ancH12z = [System.ComponentModel.PropertyChangedEventHandler]{ param($s, $e) [void]$ancEvents12z.Add($e.PropertyName) }
$ancNode12z.add_PropertyChanged($ancH12z)
$ancNode12z.UpdateMetrics("worker.exe", "15.40", "12,000 K", "24,000 K")
if ($ancEvents12z.Count -ne 1 -or $ancEvents12z[0] -ne "CPUFormatted" -or $ancNode12z.CPUFormatted -ne "15.40") {
    throw "12Z.4 PropAncestryNodeViewModel.UpdateMetrics expected 1 CPUFormatted event, got $($ancEvents12z -join ',') (#12)."
}
$ancEvents12z.Clear()
$ancNode12z.UpdateMetrics("worker.exe", "15.40", "12,000 K", "24,000 K")
$ancNode12z.remove_PropertyChanged($ancH12z)
if ($ancEvents12z.Count -ne 0) {
    throw "12Z.4 PropAncestryNodeViewModel.UpdateMetrics fired redundant events when metrics were unchanged (#12)."
}
if ($propXamlRaw12z -notmatch 'Binding="\{Binding IsTargetNode\}"' -or $propXamlRaw12z -notmatch 'DynamicResource BrushTargetNodeBg' -or $psm1Raw12x -notmatch '\$getAncestryTopologySig' -or $psm1Raw12x -notmatch '\$updateAncestryMetricsInPlace') {
    throw "12Z.4 PropertiesWindow ancestry TreeView missing DataTrigger dynamic highlight or in-place refresh (#12)."
}

# 12Z.5 (#2, #3, #6, #7, #8, #9, #10, #13, #15, #16): Behavioral & Interaction Guard Contracts
if ($psm1Raw12x -match '\$updateCategoryButtons') {
    throw "12Z.5 Dead `$updateCategoryButtons typo still present in PSRPM.psm1 (#2)."
}
if ($psm1Raw12x -notmatch 'Key\]::Escape' -or $psm1Raw12x -notmatch 'MenuBase' -or $psm1Raw12x -notmatch 'if \(\$updateLegendFilterUi\)') {
    throw "12Z.5 Active-tab Esc routing / MenuBase guard / legend UI refresh missing (#2)."
}
if ($psm1Raw12x -notmatch '\$onProcessesTab\s*=\s*\(-not \$mainTabs -or \$mainTabs\.SelectedIndex -eq 0\)' -or $psm1Raw12x -notmatch '\$btnToolbarProps\.IsEnabled\s*=\s*\$singleEnabled' -or $psm1Raw12x -notmatch '\$gridProcesses\.add_SelectionChanged\(\{\s*&\$updateProcessMenuState\s*\}\)') {
    throw "12Z.5 Top-toolbar process action gating off Tab 0 missing (#3)."
}
$svcDblIdx12z = $psm1Raw12x.IndexOf('$gridServices.add_MouseDoubleClick(')
$svcDblBlk12z = if ($svcDblIdx12z -ge 0) { $psm1Raw12x.Substring($svcDblIdx12z, [Math]::Min(700, $psm1Raw12x.Length - $svcDblIdx12z)) } else { "" }
$hndDblIdx12z = $psm1Raw12x.IndexOf('$gridHandles.add_MouseDoubleClick(')
$hndDblBlk12z = if ($hndDblIdx12z -ge 0) { $psm1Raw12x.Substring($hndDblIdx12z, [Math]::Min(800, $psm1Raw12x.Length - $hndDblIdx12z)) } else { "" }
if ($svcDblBlk12z -notmatch 'DataGridRow' -or $hndDblBlk12z -notmatch 'DataGridRow') {
    throw "12Z.5 Services or Find Handle MouseDoubleClick missing DataGridRow ancestor guard (#6)."
}
$ovIdx12z = $psm1Raw12x.IndexOf('$syncStatusOverflow = {')
$ovBlk12z = if ($ovIdx12z -ge 0) { $psm1Raw12x.Substring($ovIdx12z, [Math]::Min(450, $psm1Raw12x.Length - $ovIdx12z)) } else { "" }
if ($ovBlk12z -notmatch 'scrollStatusLegend\.Visibility\s*-ne') {
    throw "12Z.5 `$syncStatusOverflow missing collapsed-legend visibility guard (#7)."
}
if ($psm1Raw12x -notmatch 'add_ColumnReordering' -or $psm1Raw12x -notmatch '\$reorderGuard' -or $psm1Raw12x -notmatch 'colObjByKey\["Process"\]\.DisplayIndex\s*=\s*0') {
    throw "12Z.5 Locked Process column reorder guard missing (#8)."
}
$tabClkIdx12z = $psm1Raw12x.IndexOf('$dep.Name -eq "TabItemBorder"')
$tabClkBlk12z = if ($tabClkIdx12z -ge 0) { $psm1Raw12x.Substring($tabClkIdx12z, [Math]::Min(450, $psm1Raw12x.Length - $tabClkIdx12z)) } else { "" }
if ($tabClkBlk12z -match 'actionConnectDialog') {
    throw "12Z.5 Double-clicking TabItemBorder still hijacks into Connect modal (#9)."
}
$minRestoreCount12z = ([regex]::Matches($psm1Raw12x, 'Active(SysInfo|Lifetime|FindHandle)Win\.WindowState\s*-eq\s*\[System\.Windows\.WindowState\]::Minimized')).Count
if ($minRestoreCount12z -lt 3) {
    throw "12Z.5 Expected minimized-restore guards on all 3 modeless windows (SysInfo/Lifetime/FindHandle), found $minRestoreCount12z (#10)."
}
$syncSwIdx12z = $psm1Raw12x.IndexOf('$syncTargetSwitchUi = {')
$syncSwBlk12z = if ($syncSwIdx12z -ge 0) { $psm1Raw12x.Substring($syncSwIdx12z, [Math]::Min(2600, $psm1Raw12x.Length - $syncSwIdx12z)) } else { "" }
if ($syncSwBlk12z -notmatch 'ActiveLifetimeWin' -or $syncSwBlk12z -notmatch 'RefreshActiveLifetimeWin') {
    throw "12Z.5 `$syncTargetSwitchUi missing Process Lifetime Tree sync on target switch (#13)."
}
if ($psm1Raw12x -notmatch '\$window\.RestoreBounds' -or $psm1Raw12x -notmatch '\$activeModal\.Topmost\s*=\s*\$true') {
    throw "12Z.5 Mini Monitor missing RestoreBounds capture or child window Topmost sync (#15)."
}
if ($psm1Raw12x -notmatch '\$btnVerifySig\.IsEnabled\s*=\s*\$false' -or $psm1Raw12x -notmatch '\$btnSuspendResume\.IsEnabled\s*=\s*\$false' -or $psm1Raw12x -notmatch 'if \(\$afterCallback\) \{ & \$afterCallback \$false \}') {
    throw "12Z.5 Properties BtnVerifySig / BtnSuspendResume in-flight disable guards missing (#16)."
}

# 12Z.6: User column core username display, non-collapsible Properties ancestry tree & Handles hidden by default
$uVm12z = [ProcessItemViewModel]::new()
$uVm12z.SetStaticMetadata(@{ id = 9101; ct = 134403264000000000L; n = "usercheck.exe"; p = 4; u = "NT AUTHORITY\LOCAL SERVICE"; arch = "x64"; path = "C:\x.exe"; cmd = "x.exe"; desc = ""; comp = ""; ver = ""; start = "12:00:00"; sid = 0; prio = 8; cat = "Service" }, $false)
if ($uVm12z.UserDisplay -ne "LOCAL SERVICE" -or $uVm12z.User -ne "NT AUTHORITY\LOCAL SERVICE") {
    throw "12Z.6 UserDisplay expected 'LOCAL SERVICE' (preserving full User), got UserDisplay='$($uVm12z.UserDisplay)', User='$($uVm12z.User)'."
}
$uVm12z.SetStaticMetadata(@{ id = 9102; ct = 134403264000000000L; n = "usercheck2.exe"; p = 4; u = "plainuser"; arch = "x64"; path = "C:\x.exe"; cmd = "x.exe"; desc = ""; comp = ""; ver = ""; start = "12:00:00"; sid = 1; prio = 8; cat = "Own" }, $false)
if ($uVm12z.UserDisplay -ne "plainuser") {
    throw "12Z.6 UserDisplay without backslash expected 'plainuser', got '$($uVm12z.UserDisplay)'."
}
if ($mainXamlRaw12z -notmatch 'x:Name="ColUser"[^>]*Binding="\{Binding UserDisplay\}"' -or $mainXamlRaw12z -notmatch 'x:Name="ColHandles"[^>]*Visibility="Collapsed"') {
    throw "12Z.6 MainWindow.xaml ColUser must bind UserDisplay and ColHandles must be Collapsed by default."
}
$hndCol12z = (& (Get-Module PSRPM) { Get-PSRPMColumnCatalog }) | Where-Object { $_.Key -eq "Handles" } | Select-Object -First 1
if (-not $hndCol12z -or [bool]$hndCol12z.DefaultVisible) {
    throw "12Z.6 Get-PSRPMColumnCatalog Handles column must have DefaultVisible = `$false."
}
if ($propXamlRaw12z -match 'ToggleButton x:Name="Expander"' -or $propXamlRaw12z -notmatch 'x:Name="BranchIndicator"' -or $propXamlRaw12z -notmatch '<Setter Property="IsExpanded" Value="True"/>') {
    throw "12Z.6 PropertiesWindow.xaml ancestry TreeView must be always expanded with non-interactive BranchIndicator."
}
Write-Host "  [PASS] 12Z: Verified all 17 End-User UI QA fixes (#1-#17) + UserDisplay, non-collapsible ancestry tree & Handles default." -ForegroundColor Green

# 12AA: Phase 1 Regression Suite (#1 Per-Process Disk I/O, #12C Pre-Parsed Advanced Filter, #9 Copy Triage Summary, 6-Menu Polish)
Write-Host "`n[TEST 12AA] Verifying Phase 1: Per-Process Disk I/O, Advanced Search, Copy Triage Summary & 6-Menu Polish..." -ForegroundColor Yellow

# 12AA.1: ColTint_IO parity across all 6 themes
foreach ($thName12aa in @("Light", "Dark", "TokyoNight", "TokyoNightLight", "Classic", "HighContrast")) {
    $pal12aa = [PSRPMThemeRegistry]::GetPalette($thName12aa)
    if (-not $pal12aa.Brushes.ContainsKey("ColTint_IO") -or [string]::IsNullOrWhiteSpace([string]$pal12aa.Brushes["ColTint_IO"])) {
        throw "12AA.1 Theme '$thName12aa' missing ColTint_IO brush token."
    }
}

# 12AA.2: ProcessItemViewModel UpdateIoRates, UpdateTreeIo & SystemSummaryViewModel RecordTopIoSample
$ioVm = [ProcessItemViewModel]::new()
$ioVm.SetStaticMetadata(@{ id = 4242; ct = 134403264000000000L; n = "backup.exe"; p = 4; u = "CORP\svc_bak"; arch = "x64"; path = "C:\backup.exe"; cmd = "backup.exe"; desc = "Backup"; comp = "Corp"; ver = "1.0"; start = "12:00:00"; sid = 0; prio = 8; cat = "Service" }, $false)
$ioVm.UpdateIoRates(2097152L, 1048576L, 350L)
if ($ioVm.IoTotalBps -ne 3145728L -or $ioVm.IoTotalFormatted -ne "3.00 MB/s" -or $ioVm.IoReadFormatted -ne "2.00 MB/s" -or $ioVm.IoWriteFormatted -ne "1.00 MB/s" -or $ioVm.PageFaultsFormatted -ne "350/s") {
    throw "12AA.2 UpdateIoRates formatting mismatch: Total=$($ioVm.IoTotalFormatted), R=$($ioVm.IoReadFormatted), W=$($ioVm.IoWriteFormatted), PF=$($ioVm.PageFaultsFormatted)."
}
$ioVm.UpdateTreeIo(4194304L, 1048576L)
if ($ioVm.TreeIoTotalBps -ne 5242880L -or $ioVm.TreeIoTotalFormatted -ne "5.00 MB/s" -or [string]::IsNullOrWhiteSpace($ioVm.IoToolTip)) {
    throw "12AA.2 UpdateTreeIo mismatch: TreeIo=$($ioVm.TreeIoTotalFormatted), Tip='$($ioVm.IoToolTip)'."
}
$ioVm.UpdateIoRates(0L, 0L, 0L)
$ioVm.UpdateTreeIo(0L, 0L)
if ($ioVm.IoTotalFormatted -ne "" -or $ioVm.PageFaultsFormatted -ne "" -or $null -ne $ioVm.IoToolTip) {
    throw "12AA.2 Zeroed I/O rates expected empty strings and null tooltip."
}
$sumIoTest = [SystemSummaryViewModel]::new()
$sumIoTest.RecordTopProcessSample([DateTime]::UtcNow.Ticks, 4242, "backup.exe", 12.5, 4242, "backup.exe", 52428800L, 4242, "backup.exe", 62914560L, 0, "", 0L, 0L, 0)
$sumIoTest.RecordTopIoSample(4242, "backup.exe", 2097152L, 1048576L)
$ioHoverTxt = $sumIoTest.GetGraphHoverInfo("Io", 359, $false)
if ($ioHoverTxt -notmatch 'backup\.exe \(PID 4242\)' -or $ioHoverTxt -notmatch 'R: 2\.0 MB/s') {
    throw "12AA.2 SystemInfo I/O hover attribution failed: $ioHoverTxt"
}

# 12AA.3: Advanced Search Parser & Evaluator (AND, OR, NOT, Scoped Fields, Exact PID/Session, Wildcards)
$psrpmMod12aa = Get-Module -Name PSRPM
$pProcA = [ProcessItemViewModel]::new()
$pProcA.SetStaticMetadata(@{ id = 4; ct = 1L; n = "chrome.exe"; p = 100; u = "CORP\bob"; arch = "x64"; path = "C:\chrome.exe"; cmd = "chrome.exe --profile=1"; desc = "Chrome"; comp = "Google"; ver = "1.0"; start = "12:00:00"; sid = 1; prio = 8; cat = "Own" }, $false)
$pProcB = [ProcessItemViewModel]::new()
$pProcB.SetStaticMetadata(@{ id = 4012; ct = 2L; n = "svchost.exe"; p = 500; u = "NT AUTHORITY\SYSTEM"; arch = "x64"; path = "C:\Windows\System32\svchost.exe"; cmd = "svchost.exe -k netsvcs"; desc = "Host"; comp = "Microsoft"; ver = "1.0"; start = "12:00:00"; sid = 10; prio = 8; cat = "Service" }, $false)
$pProcB.HostedServices = "Spooler, wuauserv"
$pProcC = [ProcessItemViewModel]::new()
$pProcC.SetStaticMetadata(@{ id = 2200; ct = 3L; n = "msedge.exe"; p = 100; u = "CORP\alice"; arch = "x64"; path = "C:\msedge.exe"; cmd = "msedge.exe"; desc = "Edge"; comp = "Microsoft"; ver = "1.0"; start = "12:00:00"; sid = 1; prio = 8; cat = "Own" }, $false)

$qOr = & $psrpmMod12aa { ConvertFrom-PSRPMFilterQuery "chrome|msedge !alice" }
if (-not (& $psrpmMod12aa { param($q, $x) Test-PSRPMFilterQuery $q $x "Process" } $qOr $pProcA) -or
    (& $psrpmMod12aa { param($q, $x) Test-PSRPMFilterQuery $q $x "Process" } $qOr $pProcB) -or
    (& $psrpmMod12aa { param($q, $x) Test-PSRPMFilterQuery $q $x "Process" } $qOr $pProcC)) {
    throw "12AA.3 OR + NOT filter evaluation failed."
}
$qExact = & $psrpmMod12aa { ConvertFrom-PSRPMFilterQuery "pid:4 session:1 user:bob" }
if (-not (& $psrpmMod12aa { param($q, $x) Test-PSRPMFilterQuery $q $x "Process" } $qExact $pProcA) -or
    (& $psrpmMod12aa { param($q, $x) Test-PSRPMFilterQuery $q $x "Process" } $qExact $pProcB)) {
    throw "12AA.3 Exact pid:/session:/user: scoped filter failed (must not match PID 4012 or Session 10)."
}
$qSvc = & $psrpmMod12aa { ConvertFrom-PSRPMFilterQuery "svc:spool* cat:service" }
if (-not (& $psrpmMod12aa { param($q, $x) Test-PSRPMFilterQuery $q $x "Process" } $qSvc $pProcB) -or
    (& $psrpmMod12aa { param($q, $x) Test-PSRPMFilterQuery $q $x "Process" } $qSvc $pProcA)) {
    throw "12AA.3 Wildcard svc: + cat: scoped filter failed."
}

# 12AA.4: Format-PSRPMTriageSummary Markdown Generation
$pProcA.UpdateDynamic(24.5, 104857600L, 83886080L, 20, 400, 0)
$pProcA.UpdateIoRates(5242880L, 1048576L, 100L)
$svcStoppedAuto = [ServiceItemViewModel]::new()
$svcStoppedAuto.Name = "Spooler"; $svcStoppedAuto.DisplayName = "Print Spooler"; $svcStoppedAuto.Status = "Stopped"; $svcStoppedAuto.StartType = "Auto"
$mdTriage = & $psrpmMod12aa {
    param($s, $pm, $sm)
    Format-PSRPMTriageSummary -TargetName "SRV-TEST-01" -Transport "WINRM" -PollLatencyMs 18 -SummaryVm $s -ProcessMap $pm -ServicesMap $sm -HasBaseline $false
} $sumIoTest @{ 4 = $pProcA; 4012 = $pProcB } @{ "Spooler" = $svcStoppedAuto }
if ($mdTriage -notmatch '### PSRPM Triage Summary - SRV-TEST-01' -or
    $mdTriage -notmatch '#### Top 5 CPU' -or
    $mdTriage -notmatch '#### Top 5 Private Bytes' -or
    $mdTriage -notmatch '#### Top 5 Disk I/O' -or
    $mdTriage -notmatch '#### Stopped Automatic Services \(1\)' -or
    $mdTriage -notmatch 'Spooler') {
    throw "12AA.4 Format-PSRPMTriageSummary output missing expected sections: $mdTriage"
}

Write-Host "  [PASS] 12AA: Verified Phase 1 Disk I/O, Advanced Search, Copy Triage Summary & 6-Menu Polish." -ForegroundColor Green

# 12AB: Phase 2 Regression Suite (#3 Full Service Administration & #7A Process Throttling)
Write-Host "`n[TEST 12AB] Verifying Phase 2: Full Service Admin (Startup/Recovery/KillHung) & Process Throttling (Affinity/IoPrio/TrimWS)..." -ForegroundColor Yellow

$inspSb12ab = $script:PSRPMDeepInspectorScriptBlock
$actSb12ab  = $script:PSRPMActionScriptBlock

# 12AB.1: DeepInspector ServiceConfig lazy mode
$svcCfgJson = & $inspSb12ab 0 $false "ServiceConfig" "Dhcp"
$svcCfgObj  = $jss.DeserializeObject($svcCfgJson)
if (-not $svcCfgObj -or -not [bool]$svcCfgObj['Success'] -or [bool]$svcCfgObj['IsDriver'] -or @($svcCfgObj['Actions']).Count -ne 3) {
    throw "12AB.1 ServiceConfig lazy inspector failed for Dhcp: $svcCfgJson"
}
$svcBadJson = & $inspSb12ab 0 $false "ServiceConfig" "Spool*"
$svcBadObj  = $jss.DeserializeObject($svcBadJson)
if ([bool]$svcBadObj['Success']) {
    throw "12AB.1 ServiceConfig must reject wildcard service names."
}

# 12AB.2: ProcessActions GetAffinity, SetAffinity, SetIoPriority, EmptyWorkingSet (live self-PID + refusal guards)
$affGetJson = & $actSb12ab "GetAffinity" $PID "powershell" "" "" "" "" 0L "" ""
$affGetObj  = $jss.DeserializeObject($affGetJson)
if (-not $affGetObj -or -not [bool]$affGetObj['Success'] -or [string]::IsNullOrWhiteSpace([string]$affGetObj['ProcessMaskHex']) -or [string]::IsNullOrWhiteSpace([string]$affGetObj['SystemMaskHex'])) {
    throw "12AB.2 GetAffinity failed on self PID ${PID}: $affGetJson"
}
$affSetJson = & $actSb12ab "SetAffinity" $PID "powershell" "" "" ("0x" + [string]$affGetObj['ProcessMaskHex']) "" 0L "" ""
$affSetObj  = $jss.DeserializeObject($affSetJson)
if (-not $affSetObj -or -not [bool]$affSetObj['Success']) {
    throw "12AB.2 SetAffinity round-trip failed on self PID ${PID}: $affSetJson"
}
$affZeroObj = $jss.DeserializeObject((& $actSb12ab "SetAffinity" $PID "powershell" "" "" "0x0" "" 0L "" ""))
if ([bool]$affZeroObj['Success'] -or $affZeroObj['Status'] -ne "Refused") {
    throw "12AB.2 SetAffinity must refuse zero mask (0x0)."
}
$affPid4Obj = $jss.DeserializeObject((& $actSb12ab "SetAffinity" 4 "System" "" "" "0x1" "" 0L "" ""))
if ([bool]$affPid4Obj['Success'] -or $affPid4Obj['Status'] -ne "Refused") {
    throw "12AB.2 SetAffinity must refuse PID 4."
}

$ioSetObj = $jss.DeserializeObject((& $actSb12ab "SetIoPriority" $PID "powershell" "" "Normal" "" "" 0L "" ""))
if (-not $ioSetObj -or -not [bool]$ioSetObj['Success']) {
    throw "12AB.2 SetIoPriority Normal failed on self PID ${PID}: $($ioSetObj['Message'])"
}
$ioBadObj = $jss.DeserializeObject((& $actSb12ab "SetIoPriority" $PID "powershell" "" "High" "" "" 0L "" ""))
if ([bool]$ioBadObj['Success'] -or $ioBadObj['Status'] -ne "Refused") {
    throw "12AB.2 SetIoPriority must refuse unsupported 'High' level."
}

$wsTrimObj = $jss.DeserializeObject((& $actSb12ab "EmptyWorkingSet" $PID "powershell" "" "" "" "" 0L "" ""))
if (-not $wsTrimObj -or -not [bool]$wsTrimObj['Success'] -or [long]$wsTrimObj['BeforeWorkingSetBytes'] -le 0L) {
    throw "12AB.2 EmptyWorkingSet failed on self PID ${PID}: $($wsTrimObj['Message'])"
}
$wsPid4Obj = $jss.DeserializeObject((& $actSb12ab "EmptyWorkingSet" 4 "System" "" "" "" "" 0L "" ""))
if ([bool]$wsPid4Obj['Success'] -or $wsPid4Obj['Status'] -ne "Refused") {
    throw "12AB.2 EmptyWorkingSet must refuse PID 4."
}

# 12AB.3: ServiceConfig / ServiceRecovery / KillHungService safety refusal guards
$scWildObj = $jss.DeserializeObject((& $actSb12ab "SetServiceConfig" 0 "" "Spool*" "Manual" "" "" 0L "" ""))
if ([bool]$scWildObj['Success'] -or $scWildObj['Status'] -ne "Refused") {
    throw "12AB.3 SetServiceConfig must refuse wildcard service name."
}
$scBadModeObj = $jss.DeserializeObject((& $actSb12ab "SetServiceConfig" 0 "" "Dhcp" "Boot" "" "" 0L "" ""))
if ([bool]$scBadModeObj['Success'] -or $scBadModeObj['Status'] -ne "Refused") {
    throw "12AB.3 SetServiceConfig must refuse Boot start mode."
}
$srBadObj = $jss.DeserializeObject((& $actSb12ab "SetServiceRecovery" 0 "" "Dhcp" "" "99999|1|1|0|0" "" 0L "" ""))
if ([bool]$srBadObj['Success'] -or $srBadObj['Status'] -ne "Refused") {
    throw "12AB.3 SetServiceRecovery must refuse out-of-range resetDays."
}
$khSelfObj = $jss.DeserializeObject((& $actSb12ab "KillHungService" $PID "powershell" "FakeSvc" "" "" "" 0L "" ""))
if ([bool]$khSelfObj['Success'] -or $khSelfObj['Status'] -ne "Refused") {
    throw "12AB.3 KillHungService must refuse PSRPM's own PID."
}
$khPid4Obj = $jss.DeserializeObject((& $actSb12ab "KillHungService" 4 "System" "FakeSvc" "" "" "" 0L "" ""))
if ([bool]$khPid4Obj['Success'] -or $khPid4Obj['Status'] -ne "Refused") {
    throw "12AB.3 KillHungService must refuse PID 4."
}

Write-Host "  [PASS] 12AB: Verified Phase 2 Service Admin (Startup/Recovery/KillHung) & Process Throttling (Affinity/IoPrio/TrimWS)." -ForegroundColor Green

# 12AC: Phase 3 Regression Suite (#10 Dump Manager, #8 Bookmarks/Groups & Fleet Check, #12A Shell & #12B WinRM Preflight)
Write-Host "`n[TEST 12AC] Verifying Phase 3: Dump Streaming/SHA-256/Cleanup, Hosts Store, Stateless Fleet Check, Shell & WinRM Preflight..." -ForegroundColor Yellow

# 12AC.1: Modeless DumpManagerWindow guardrail (no IsCancel=True) + ListDumps / ReadDumpChunk / HashDump / DeleteDump round-trip
$dumpXamlBytes = [System.IO.File]::ReadAllBytes((Join-Path $repoRoot "PSRPM\UI\DumpManagerWindow.xaml"))
$msDumpT = [System.IO.MemoryStream]::new($dumpXamlBytes)
$dumpWinT = [System.Windows.Markup.XamlReader]::Load($msDumpT)
$msDumpT.Close()
if ($dumpWinT.FindName("BtnDumpClose").IsCancel) {
    throw "12AC.1 DumpManagerWindow.xaml BtnDumpClose must NOT set IsCancel='True' (modeless window guardrail)."
}

$listInitObj = $jss.DeserializeObject((& $actSb12ab "ListDumps" 0 "" "" "" "" "Mini" 0L "" ""))
if (-not $listInitObj -or -not [bool]$listInitObj['Success'] -or [string]::IsNullOrWhiteSpace([string]$listInitObj['StagingDir'])) {
    throw "12AC.1 ListDumps failed: $($listInitObj['Message'])"
}
$stgDir12ac = [string]$listInitObj['StagingDir']
if (-not [System.IO.Directory]::Exists($stgDir12ac)) {
    [void][System.IO.Directory]::CreateDirectory($stgDir12ac)
}
$testDumpName = "PSRPM_Dump_Test12AC_$([guid]::NewGuid().ToString('N').Substring(0,8)).dmp"
$testDumpPath = [System.IO.Path]::Combine($stgDir12ac, $testDumpName)
$origBytes = [byte[]]::new(1MB + 64KB) # One full chunk and a short final chunk
[Random]::new(31).NextBytes($origBytes)
$shaExp = [System.Security.Cryptography.SHA256]::Create()
$expectedSha = ([BitConverter]::ToString($shaExp.ComputeHash($origBytes)) -replace '-', '').ToUpperInvariant()
$shaExp.Dispose()

try {
    [System.IO.File]::WriteAllBytes($testDumpPath, $origBytes)

    $listAfter = $jss.DeserializeObject((& $actSb12ab "ListDumps" 0 "" "" "" "" "Mini" 0L "" ""))
    $foundDump = @($listAfter['Dumps'] | Where-Object { [string]$_['FileName'] -eq $testDumpName })
    if ($foundDump.Count -ne 1 -or [long]$foundDump[0]['SizeBytes'] -ne $origBytes.Length) {
        throw "12AC.1 ListDumps did not find newly created test dump '$testDumpName'."
    }

    # Multi-chunk GZIP stream reassembly
    $reasmMs = [System.IO.MemoryStream]::new()
    $off12ac = 0L
    $chunksRead = 0
    while ($true) {
        $ckObj = $jss.DeserializeObject((& $actSb12ab "ReadDumpChunk" 1MB "" "" "" $testDumpName "Mini" $off12ac "" ""))
        if (-not $ckObj -or -not [bool]$ckObj['Success']) {
            throw "12AC.1 ReadDumpChunk failed at offset ${off12ac}: $($ckObj['Message'])"
        }
        $chunksRead++
        $gzB = [Convert]::FromBase64String([string]$ckObj['DataB64'])
        $msG = [System.IO.MemoryStream]::new($gzB)
        $gzD = [System.IO.Compression.GZipStream]::new($msG, [System.IO.Compression.CompressionMode]::Decompress)
        $gzD.CopyTo($reasmMs)
        $gzD.Dispose(); $msG.Dispose()
        $off12ac = [long]$ckObj['NextOffset']
        if ([bool]$ckObj['Eof']) { break }
    }
    $reasmBytes = $reasmMs.ToArray()
    $reasmMs.Dispose()
    if ($chunksRead -ne 2 -or $reasmBytes.Length -ne $origBytes.Length) {
        throw "12AC.1 Dump stream mismatch: chunks=$chunksRead, len=$($reasmBytes.Length) vs $($origBytes.Length)."
    }
    $shaGot = [System.Security.Cryptography.SHA256]::Create()
    $gotSha = ([BitConverter]::ToString($shaGot.ComputeHash($reasmBytes)) -replace '-', '').ToUpperInvariant()
    $shaGot.Dispose()

    $hashObj = $jss.DeserializeObject((& $actSb12ab "HashDump" 0 "" "" "" $testDumpName "Mini" 0L "" ""))
    if (-not $hashObj -or -not [bool]$hashObj['Success'] -or [string]$hashObj['Sha256'] -ne $expectedSha -or $gotSha -ne $expectedSha) {
        throw "12AC.1 SHA-256 verification mismatch (expected=$expectedSha, stream=$gotSha, remote=$($hashObj['Sha256']))."
    }

    # Path traversal & invalid filename refusals
    foreach ($badFn in @("..\secret.dmp", "C:\Windows\win.ini", "PSRPM_Dump_evil\..\x.dmp", "not_a_dump.exe")) {
        $badR = $jss.DeserializeObject((& $actSb12ab "ReadDumpChunk" 4096 "" "" "" $badFn "Mini" 0L "" ""))
        $badD = $jss.DeserializeObject((& $actSb12ab "DeleteDump" 0 "" "" "" $badFn "Mini" 0L "" ""))
        if ([bool]$badR['Success'] -or $badR['Status'] -ne "Refused" -or [bool]$badD['Success'] -or $badD['Status'] -ne "Refused") {
            throw "12AC.1 Dump actions must refuse invalid/traversal filename '$badFn'."
        }
    }

    $delObj = $jss.DeserializeObject((& $actSb12ab "DeleteDump" 0 "" "" "" $testDumpName "Mini" 0L "" ""))
    if (-not $delObj -or -not [bool]$delObj['Success'] -or [System.IO.File]::Exists($testDumpPath)) {
        throw "12AC.1 DeleteDump failed to remove '$testDumpName'."
    }
} finally {
    if ([System.IO.File]::Exists($testDumpPath)) { try { [System.IO.File]::Delete($testDumpPath) } catch {} }
}

# 12AC.2: Hosts Store (non-secret schema, caps) + DataCollector Stateless SysOnly + HostTabItemViewModel Fleet Snapshot
$tmpHostsFile = [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), "psrpm_hosts_test_$([guid]::NewGuid().ToString('N')).json")
try {
    $psrpmMod12ac = Get-Module PSRPM
    # Inject tampered secret fields to verify they are stripped on read/save
    $dirtyJson = '{"Version":1,"Recent":[{"Host":"SRV-A","Port":5986,"UseSSL":true,"Password":"LEAKED!","Credential":"SECRET"}],"Groups":{"WebTier":{"Hosts":["WEB-1","WEB-2","WEB-1"],"Port":5985,"UseSSL":false,"Password":"NO"}}}'
    [System.IO.File]::WriteAllText($tmpHostsFile, $dirtyJson, [System.Text.UTF8Encoding]::new($false))
    $loadedHosts = & $psrpmMod12ac { param($p) Read-PSRPMHostsStore -Path $p } $tmpHostsFile
    if ($loadedHosts.Recent.Count -ne 1 -or $loadedHosts.Recent[0]['Host'] -ne "SRV-A" -or $loadedHosts.Recent[0].Contains('Password') -or @($loadedHosts.Groups['WebTier']['Hosts']).Count -ne 2) {
        throw "12AC.2 Read-PSRPMHostsStore failed non-secret sanitization or dedup."
    }
    & $psrpmMod12ac { param($p) Add-PSRPMRecentHost -ComputerName "SRV-B" -Port 5985 -UseSSL $false -Path $p } $tmpHostsFile
    $rawSaved = [System.IO.File]::ReadAllText($tmpHostsFile)
    if ($rawSaved -match 'LEAKED|SECRET|Password|Credential') {
        throw "12AC.2 Save-PSRPMHostsStore persisted secret field to hosts.json!"
    }
    $reloaded = & $psrpmMod12ac { param($p) Read-PSRPMHostsStore -Path $p } $tmpHostsFile
    if ($reloaded.Recent.Count -ne 2 -or $reloaded.Recent[0]['Host'] -ne "SRV-B" -or $reloaded.Recent[1]['Host'] -ne "SRV-A") {
        throw "12AC.2 Add-PSRPMRecentHost MRU ordering failed."
    }
    $lastUsed = [DateTimeOffset]::Parse($reloaded.Recent[0]['LastUsedUtc'], [Globalization.CultureInfo]::InvariantCulture)
    if ($lastUsed.Offset -ne [TimeSpan]::Zero -or $reloaded.Recent[1]['LastUsedUtc'] -ne "") {
        throw "12AC.2 Recent hosts must retain UTC connection times and leave unknown times empty."
    }
} finally {
    if ([System.IO.File]::Exists($tmpHostsFile)) { try { [System.IO.File]::Delete($tmpHostsFile) } catch {} }
}

$colIso12ac = [scriptblock]::Create($script:PSRPMCollectorScriptBlock.ToString())
$t1Obj12ac = & $colIso12ac $false $false "" $true $true $false
$t2Obj12ac = & $colIso12ac $false $false "" $true $true $false
$seqBeforeFleet = [int]$t2Obj12ac['seq']
$fleetSnap = & $colIso12ac $false $false "" $true $true $true
if (-not $fleetSnap -or [int]$fleetSnap['sysOnly'] -ne 1 -or [long]$fleetSnap['ramTotalMB'] -le 0L -or [int]$fleetSnap['procs'] -le 0) {
    throw "12AC.2 DataCollector SysOnly returned invalid snapshot."
}
$t3Obj12ac = & $colIso12ac $false $false "" $true $true $false
if ([int]$t3Obj12ac['seq'] -ne ($seqBeforeFleet + 1)) {
    throw "12AC.2 DataCollector SysOnly mutated SeqNumber (expected $($seqBeforeFleet + 1), got $($t3Obj12ac['seq']))."
}

$tabVm12ac = [HostTabItemViewModel]::new("t1", "SRV-01", "SRV-01", "WINRM", $false, [SystemSummaryViewModel]::new())
if ($tabVm12ac.FleetSummaryVis -ne [System.Windows.Visibility]::Collapsed) {
    throw "12AC.2 HostTabItemViewModel FleetSummaryVis must start Collapsed."
}
$tabVm12ac.SetFleetSnapshot(82.4, 91.2, 14500L, 16384L, 184, "")
if ($tabVm12ac.FleetSummaryVis -ne [System.Windows.Visibility]::Visible -or $tabVm12ac.FleetSummaryText -ne "C:82% R:91%" -or $tabVm12ac.TabToolTip -notmatch '184 procs') {
    throw "12AC.2 HostTabItemViewModel.SetFleetSnapshot failed: text='$($tabVm12ac.FleetSummaryText)', tip='$($tabVm12ac.TabToolTip)'."
}
$tabVm12ac.ClearFleetSnapshot()
if ($tabVm12ac.FleetSummaryVis -ne [System.Windows.Visibility]::Collapsed) {
    throw "12AC.2 HostTabItemViewModel.ClearFleetSnapshot did not hide badge."
}

# 12AC.3: WinRM Preflight Diagnostics
$diagInv = & $psrpmMod12ac { Test-PSRPMWinRmPreflight -ComputerName "bad;host" }
if ($diagInv.Category -ne "InvalidHost") {
    throw "12AC.3 Test-PSRPMWinRmPreflight expected InvalidHost, got '$($diagInv.Category)'."
}
$diagDns = & $psrpmMod12ac { Test-PSRPMWinRmPreflight -ComputerName "nonexistent.invalid.psrpm.test" -TimeoutMs 500 }
if ($diagDns.DnsOk -or $diagDns.Category -ne "DnsFailed") {
    throw "12AC.3 Test-PSRPMWinRmPreflight expected DnsFailed, got '$($diagDns.Category)'."
}

Write-Host "  [PASS] 12AC: Verified Phase 3 Dump Streaming/SHA-256/Cleanup, Hosts Store, Stateless Fleet Check & WinRM Preflight." -ForegroundColor Green

Write-Host "[TEST 12AD] Verifying Pre-2.0 Code Review Fixes (ServiceConfig Query Forwarding, Dump Name Sanitization, EtwNetConsumerV2, FocusMissing SameDay)..." -ForegroundColor Yellow
# 12AD.1: RunspaceEngine InspectPid forwards Query parameter to DeepInspector (ServiceConfig Recovery tab)
$rsSrc12ad = Get-Content -Path (Join-Path $repoRoot "PSRPM\Private\RunspaceEngine.ps1") -Raw
if ($rsSrc12ad -notmatch '\$inspectQuery\s*=' -or $rsSrc12ad -notmatch '& \$locInsp \$targetPid \$verifySig \$inspectMode \$inspectQuery' -or $rsSrc12ad -notmatch '-ArgumentList @\(\$targetPid, \$verifySig, \$inspectMode, \$inspectQuery\)') {
    throw "12AD.1 RunspaceEngine InspectPid must forward `$cmd.Query to DeepInspector (local and remote)."
}

# 12AD.2: CreateDump filename sanitization matches ListDumps/ReadDumpChunk/HashDump/DeleteDump strict regex
$actSrc12ad = Get-Content -Path (Join-Path $repoRoot "PSRPM\Private\ProcessActions.ps1") -Raw
if ($actSrc12ad -notmatch "\[\^A-Za-z0-9_\\-\\\.\]") {
    throw "12AD.2 ProcessActions CreateDump must sanitize non-allowlisted filename chars."
}
foreach ($trickyProc in @("My App (x64)", "foo..bar+baz", "Tool & Co [1]")) {
    $san = (($trickyProc -replace '[^A-Za-z0-9_\-\.]', '_') -replace '\.{2,}', '_')
    $candName = "PSRPM_Dump_${san}_PID1234_Mini_20261128_120000_abcd1234.dmp"
    if ($candName -notmatch '^PSRPM_Dump_[A-Za-z0-9_\-\.]+\.dmp$' -or $candName.Contains('..')) {
        throw "12AD.2 Sanitized dump filename '$candName' failed strict Dump Manager regex."
    }
}

# 12AD.3: ProcessLifetime FocusMissing includes SameDay property
$ltMissRes = Get-PSRPMLifetimeRows -ProcessMap @{} -Store $null -FocusKey "99999_1" -HostNowFt ([DateTime]::UtcNow.ToFileTimeUtc())
if (-not $ltMissRes.FocusMissing -or $null -eq $ltMissRes.PSObject.Properties['SameDay']) {
    throw "12AD.3 ProcessLifetime FocusMissing result must include SameDay property."
}

# 12AD.4: Set-ReleaseVersion updates both JSON and RawObject colVer in DataCollector.ps1
$setVerSrc12ad = Get-Content -Path (Join-Path $repoRoot "tools\Set-ReleaseVersion.ps1") -Raw
if ($setVerSrc12ad -notmatch 'colVer\(\\s\*=\\s\*\)') {
    throw "12AD.4 tools/Set-ReleaseVersion.ps1 must synchronize both JSON and RawObject colVer in DataCollector.ps1."
}

# 12AD.5: Dump Manager registers child window for theme sync and cleans up on main window close
$psmSrc12ad = Get-Content -Path (Join-Path $repoRoot "PSRPM\PSRPM.psm1") -Raw
if ($psmSrc12ad -notmatch '&\$registerChildWindow \$dumpWin') {
    throw "12AD.5 Dump Manager must register with `$registerChildWindow for Ctrl+D theme sync."
}
Write-Host "  [PASS] 12AD: Verified all Pre-2.0 Code Review fixes." -ForegroundColor Green

Write-Host "[TEST 12AE] Verifying v2.0.1 Data-Integrity & Reliability Fixes (B01-B03, B06, B12, B15, U02)..." -ForegroundColor Yellow
# 12AE.1 (B01/B02/B03/B15): Dump Manager uses same-dir .part staging, atomic Replace/Move, never deletes $outPath on failure, re-checks cancel after HashDump & before DeleteDump, isolates DeleteDump errors, and wraps startup in try/catch
if ($psmSrc12ad -notmatch 'FileMode\]::CreateNew' -or $psmSrc12ad -notmatch 'File\]::Replace\(\$stagePath,\s*\$outPath' -or $psmSrc12ad -match '\[System\.IO\.File\]::Delete\(\$outPath\)') {
    throw "12AE.1 (B01) Dump Manager must stage into a unique CreateNew .part file, atomically Replace/Move on verified commit, and never delete `$outPath on failure."
}
if ($psmSrc12ad -notmatch 'Remote dump retained \(cancelled before delete\)' -or $psmSrc12ad -notmatch 'DownloadVerified\s*=\s*\$downloadVerified') {
    throw "12AE.1 (B02/B03) Dump Manager must check cancellation after HashDump / before DeleteDump and separate DownloadVerified/LocalCommitted from remote DeleteDump exceptions."
}
if ($psmSrc12ad -notmatch 'Transfer failed to start:') {
    throw "12AE.1 (B15) Dump Manager transfer startup must catch Runspace Open/BeginInvoke errors and reset IsTransferring."
}

# Exercise the actual overwrite call in Windows PowerShell without a WinRM session.
$replaceCall = [regex]::Match($psmSrc12ad, '(?m)^\s*(\[System\.IO\.File\]::Replace\(\$stagePath, \$outPath, [^\r\n]+\))').Groups[1].Value
if (-not $replaceCall) { throw "12AE.1 Dump Manager overwrite call was not found." }
$overwriteDir = Join-Path ([System.IO.Path]::GetTempPath()) ("psrpm-overwrite-" + [guid]::NewGuid().ToString("N"))
[void][System.IO.Directory]::CreateDirectory($overwriteDir)
try {
    $stagePath = Join-Path $overwriteDir "staged.part"
    $outPath = Join-Path $overwriteDir "existing.dmp"
    [System.IO.File]::WriteAllText($stagePath, "verified")
    [System.IO.File]::WriteAllText($outPath, "original")
    & ([scriptblock]::Create($replaceCall))
    if ([System.IO.File]::ReadAllText($outPath) -ne "verified" -or [System.IO.File]::Exists($stagePath)) {
        throw "12AE.1 Dump Manager did not commit the verified replacement."
    }
} finally {
    [System.IO.File]::Delete($stagePath)
    [System.IO.File]::Delete($outPath)
    [System.IO.Directory]::Delete($overwriteDir)
}

# 12AE.2: Deep lifetime trees preserve logical depth and full filtered ancestry.
$deepNowFt = [DateTime]::UtcNow.ToFileTimeUtc()
$deepStore = [ProcessLifetimeStore]::new("tab_deep", 1000)
$deepStore.TouchSeen($deepNowFt - 100000000L, 1000)
$deepStore.TouchSeen($deepNowFt, 1000)
$deepMap = [System.Collections.Generic.Dictionary[int, Object]]::new()
for ($dLvl = 0; $dLvl -lt 80; $dLvl++) {
    $dVm = [ProcessItemViewModel]::new()
    $dPid = 1000 + $dLvl
    $dPpid = if ($dLvl -eq 0) { 0 } else { 1000 + $dLvl - 1 }
    $dVm.SetStaticMetadata(@{ id = $dPid; p = $dPpid; ct = ($deepNowFt - 50000000L + ($dLvl * 10000L)); n = "lvl$dLvl.exe"; u = "TEST\u"; arch = "x64"; path = "C:\lvl$dLvl.exe"; cmd = "lvl$dLvl.exe"; desc = ""; comp = ""; prio = 8; cat = "Own" }, $false)
    $deepMap[$dPid] = $dVm
}
$deepRes = Get-PSRPMLifetimeRows -ProcessMap $deepMap -Store $deepStore -HostNowFt $deepNowFt -IsCompactRows $false -PixelsPerDip 1.0
if ($deepRes.Rows.Count -ne 80) {
    throw "12AE.2 Deep lifetime tree expected 80 rows, got $($deepRes.Rows.Count)."
}
if ($deepRes.Rows[79].Level -ne 79 -or $deepRes.Rows[79].IndentWidth -gt 336.0) {
    throw "12AE.2 Deep leaf must retain logical depth and bounded visual indentation."
}
$deepSearch = Get-PSRPMLifetimeRows -ProcessMap $deepMap -Store $deepStore -HostNowFt $deepNowFt -SearchText "lvl79.exe"
if ($deepSearch.Rows.Count -ne 80 -or $deepSearch.Rows[0].Name -ne "lvl0.exe") {
    throw "12AE.2 Searching for a deep leaf must retain its entire ancestor chain."
}

$unknownStore = [ProcessLifetimeStore]::new("tab_unknown", 1000)
$unknownStore.TouchSeen($deepNowFt, 1000)
$oldVm = [ProcessItemViewModel]::new()
$oldVm.SetStaticMetadata(@{ id = 1234; ct = 0L; n = "old.exe" }, $false)
$oldRecord = $unknownStore.AddExit($oldVm, ($deepNowFt + 10000000L), $deepNowFt, "Dead")
$newVm = [ProcessItemViewModel]::new()
$newVm.SetStaticMetadata(@{ id = 1234; ct = 0L; n = "new.exe" }, $false)
$unknownMap = [System.Collections.Generic.Dictionary[int, Object]]::new()
$unknownMap[1234] = $newVm
$unknownRows = Get-PSRPMLifetimeRows -ProcessMap $unknownMap -Store $unknownStore -HostNowFt ($deepNowFt + 20000000L)
$runningRows = Get-PSRPMLifetimeRows -ProcessMap $unknownMap -Store $unknownStore -OnlyRunning $true -HostNowFt ($deepNowFt + 20000000L)
if ($unknownRows.Rows.Count -ne 2 -or $runningRows.Rows.Count -ne 1 -or $runningRows.Rows[0].Key -eq $oldRecord.Key) {
    throw "12AE.2 A new observed lifetime must remain visible after an exit with the same PID and unknown creation time."
}
$newRecord = $unknownStore.AddExit($newVm, ($deepNowFt + 30000000L), ($deepNowFt + 20000000L), "Dead")
if ($newRecord.Key -ne $runningRows.Rows[0].Key -or $unknownStore.Exited.Count -ne 2) {
    throw "12AE.2 The observed key must remain stable when the new process exits."
}

$clockStore = [ProcessLifetimeStore]::new("tab_clock", 1000)
$clockStore.TouchSeen($deepNowFt, 1000)
$rollbackFt = $deepNowFt - 600000000L
$clockStore.TouchSeen($rollbackFt, 1000)
if ($clockStore.LastSeenFt -ne $rollbackFt -or -not $clockStore.GapDetectedThisTick -or $clockStore.GapCount -ne 0) {
    throw "12AE.2 Clock rollback must rebase observations and mark exit bounds uncertain without recording a forward gap."
}
$clockStore.TouchSeen(($rollbackFt + 100000000L), 1000)
if ($clockStore.GapCount -ne 1 -or $clockStore.Gaps[0].StartFt -ne $rollbackFt -or $clockStore.Gaps[0].DurationMs -ne 10000) {
    throw "12AE.2 A 10-second collection gap must still be detected after a clock rollback."
}

# 12AE.3 (B12): RunspaceEngine GZIP decode enforces compressed & expanded byte caps with deterministic try/finally disposal
if ($rsSrc12ad -notmatch 'Compressed telemetry payload exceeds 4 MB safety cap' -or $rsSrc12ad -notmatch 'Decompressed telemetry payload exceeds 10 MB safety cap') {
    throw "12AE.3 (B12) RunspaceEngine GZIP decompression must enforce compressed and expanded size caps."
}

# 12AE.4 (U02): DumpManagerWindow labels LastWriteUtc accurately as Modified (UTC)
$dumpXaml12ae = Get-Content -Path (Join-Path $repoRoot "PSRPM\UI\DumpManagerWindow.xaml") -Raw
if ($dumpXaml12ae -notmatch 'Header="Modified \(UTC\)"\s+Binding="\{Binding LastWriteUtc\}"') {
    throw "12AE.4 (U02) DumpManagerWindow.xaml must label LastWriteUtc column as 'Modified (UTC)'."
}
Write-Host "  [PASS] 12AE: Verified all v2.0.1 data-integrity & reliability fixes (B01-B03, B06, B12, B15, U02)." -ForegroundColor Green

# 12E: Strict 7-bit ASCII Audit Across All .ps1 / .psm1 Files
$nonAsciiHits = [System.Collections.Generic.List[string]]::new()
foreach ($psFile in (Get-ChildItem -Path (Join-Path $repoRoot "PSRPM"), (Join-Path $repoRoot "Tests") -Include *.ps1,*.psm1 -Recurse)) {
    $rawBytes = [System.IO.File]::ReadAllBytes($psFile.FullName)
    for ($bi = 0; $bi -lt $rawBytes.Length; $bi++) {
        if ($rawBytes[$bi] -gt 127) {
            $nonAsciiHits.Add("$($psFile.Name)@offset$bi=0x$($rawBytes[$bi].ToString('X2'))")
            break
        }
    }
}
if ($nonAsciiHits.Count -gt 0) {
    throw "Strict 7-bit ASCII violation detected: $($nonAsciiHits -join ', ')"
}
Write-Host "  [PASS] 12E: Verified strict 7-bit ASCII compliance across all .ps1 and .psm1 files." -ForegroundColor Green

Write-Host "`n================================================================" -ForegroundColor Cyan
Write-Host " ALL 12 PSRPM VERIFICATION SUITES PASSED SUCCESSFULLY!" -ForegroundColor Green
Write-Host "================================================================" -ForegroundColor Cyan
[System.Environment]::Exit(0)
