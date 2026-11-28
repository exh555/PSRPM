# PSRPM Comprehensive Code Review (`v1.19.0` Working Tree)

**Review Date:** 2026-11-27  
**Target Version:** `1.19.0` (includes committed baseline + in-progress `ProcessLifetime` working tree changes)  
**Scope:** End-to-end audit of remote/local native telemetry collection, P/Invoke & `Reflection.Emit` IL generation, multi-runspace concurrency, security & DFIR forensics, local vs. remote performance, WPF UI/UX & accessibility, packaging/PS7 compatibility, CI/CD, test suites, and documentation hygiene.  
**Automated Baseline Verification:** `Tests/Test-ReleaseReadiness.ps1` passed (`exit 0`; 30-tick steady-state collector mean `4.3 ms`, P95 `5 ms`, average compressed wire payload `0.61 KB/tick`; `0` non-ASCII bytes across all `.ps1`/`.psm1`/`.psd1` files).

---

## Executive Summary & Architecture Scorecard

PSRPM is an unusually ambitious, thoughtfully engineered Windows systems tool. Several architectural subsystems stand out as exemplary:

- **100% Fileless Native Interop:** Dynamic `Reflection.Emit` P/Invoke generation in [DataCollector.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/DataCollector.ps1#L22-L607), [DeepInspector.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/DeepInspector.ps1#L15-L75), and [ProcessActions.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/ProcessActions.ps1#L15-L95) achieves zero `csc.exe` invocations and zero temporary `.cs`/`.dll` artifacts on disk.
- **Sub-5 ms Differential Telemetry Engine:** Single-call `NtQuerySystemInformation(SystemProcessInformation)` with integer-keyed delta diffing and GZIP framing consistently hits `< 5 ms` per tick and `~0.6 KB/s` steady-state bandwidth.
- **Lock-Free Pure-IL ETW Consumer:** `PSRPM.EtwNetConsumerV1` ([DataCollector.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/DataCollector.ps1#L298-L606)) aggregates kernel TCP/UDP packet events in native callback context using `Interlocked` double-banked 4,096-slot hash tables without managed per-packet allocations.
- **Zero-Flicker WPF Tree-Grid Reconciliation:** Longest-Increasing-Subsequence (`LIS`) minimal `.Move()` diffing in [RunspaceEngine.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/RunspaceEngine.ps1#L2901-L3002) and `PSRPMProcessCollection.ReplaceOrder` ([ViewModelClasses.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/ViewModelClasses.ps1#L1401-L1486)) preserve scroll position, keyboard focus, and row virtualization without `.Clear()`.
- **Defensive Process Identity Verification:** Process termination, suspension, priority changes, and memory dumps validate `PID` + `CreationTime` + `ImageName` before acting ([ProcessActions.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/ProcessActions.ps1#L197-L246)), and temporary dump directories enforce `SY`/`BA`-only SDDL ACLs ([ProcessActions.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/ProcessActions.ps1#L649-L660)).

At the same time, our full-codebase audit uncovered **30 actionable findings** (`4 Critical`, `8 High`, `13 Medium`, `5 Low`) across security, multi-tab concurrency, remote reconnection, PowerShell 7 compatibility, local/remote performance, and UI/UX accessibility.

| Category | Score | Key Strengths | Primary Risks Identified |
| :--- | :---: | :--- | :--- |
| **Security & Forensics** | **7.5 / 10** | Zero-disk `Reflection.Emit`, SDDL dump ACLs, PID+CreateTime verification | Remote UNC icon extraction leaks NTLMv2 over SMB (`CR-01`); `>4 KB` command-line blindspot (`CR-02`); `CloseHandle` slot-reuse TOCTOU (`CR-03`); orphaned ETW storm risk (`CR-04`) |
| **Concurrency & Reliability** | **7.0 / 10** | Responsive `WakeEvent` bus, off-thread icon worker, atomic UI batching | Multi-tab FIFO socket contamination (`CR-08`); 8-11s synchronous reconnect freeze (`CR-09`); `[double]` `FILETIME` precision loss (`CR-11`) |
| **Remote Performance (`-ComputerName`)** | **9.0 / 10** | `4.3 ms` collector mean, `0.61 KB` GZIP delta payloads, Tier 1 graceful fallback | Synchronous `InspectPid` (`Core`/`AllSockets`) blocks poll loop (`CR-21`); uncached 15s MUI `SHLoadIndirectString` (`CR-22`) |
| **Local Performance (`-LocalOnly` & UI)** | **7.8 / 10** | Frozen brushes/geometries, `StreamGeometry` charts, lazy `PSRPMTimelineToolTip` | Eager per-tick `StringBuilder` tooltips on unhovered rows (`CR-17`); unnecessary local JSON round-trips (`CR-18`); dead `$pVm.Children` sync (`CR-20`) |
| **UI/UX & Accessibility** | **8.0 / 10** | 6 themes incl. High-Contrast, DPI-snapped tree lines, teachable empty states | Services status contrast fails WCAG AA (`2.15:1`) & clashes on selection (`CR-23`); arrow-key hijacking (`CR-24`); keyboard-inaccessible host tabs (`CR-25`) |
| **Packaging, CI/CD & QA** | **7.2 / 10** | 12-suite offline engine harness + extended QA + ASCII gate | PS7 `WinPSCompatSession` headless-IPC trap (`CR-10`); unguarded branch publish in `publish.yml` (`CR-05`); tautological test assertions & leaked `IconRunspace` (`CR-28`, `CR-29`) |

---

## Master Findings Matrix

| ID | Severity | Domain | Scope | Summary | Primary Location |
| :--- | :---: | :---: | :---: | :--- | :--- |
| **CR-01** | **Critical** | Security / Bug | Remote + Local | Local `IconWorker` extracts icons from remote process paths, leaking NTLMv2 hashes over SMB (`TCP 445`) on UNC paths and showing wrong local icons | [RunspaceEngine.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/RunspaceEngine.ps1#L1989-L1991), [L3609](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/RunspaceEngine.ps1#L3609) |
| **CR-08** | **Critical** | Concurrency Bug | Multi-Tab UI | Switching host tabs while on Network Sockets enqueues `AllSockets` *before* `SelectTabSession`, contaminating Tab B with Tab A's sockets | [PSRPM.psm1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/PSRPM.psm1#L5608-L5645), [L8633](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/PSRPM.psm1#L8633) |
| **CR-09** | **Critical** | Reliability Bug | Remote WinRM | Auto-reconnect loop runs `Connect-PSSession` / `New-PSSession` (`8-11s`) synchronously on coordinator thread *before* waiting backoff interval | [RunspaceEngine.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/RunspaceEngine.ps1#L1776-L1830) |
| **CR-10** | **Critical** | Packaging / Interop | Local + Remote | PS7 `Import-Module` triggers `WinPSCompatSession` headless IPC hang; `.NET Core` lacks `JavaScriptSerializer`; `# Requires` has invalid space | [PSRPM.psd1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/PSRPM.psd1#L9), [PSRPM.psm1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/PSRPM.psm1#L10), [L606](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/PSRPM.psm1#L606) |
| **CR-02** | **High** | Security / Forensics | Both | `NtQueryInformationProcess(60)` hardcoded `8192`-byte buffer drops `>4,088`-char command lines to `"N/A"`; signed `ReadInt16` overflows `>=32 KB` strings | [DataCollector.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/DataCollector.ps1#L1846-L1851), [DeepInspector.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/DeepInspector.ps1#L767-L772) |
| **CR-03** | **High** | Security / Safety | Both | `CloseHandle` (`DUPLICATE_CLOSE_SOURCE`) does not verify target handle's kernel object type/name, risking closing a reused critical handle slot | [ProcessActions.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/ProcessActions.ps1#L448-L470) |
| **CR-04** | **High** | Availability / Sec | Remote + Local | ETW circuit breaker only runs during `DrainAndReset`; dropped WinRM sessions leave kernel logger running unthrottled up to WSMan `IdleTimeout` | [DataCollector.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/DataCollector.ps1#L353-L368), [L1638-L1653](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/DataCollector.ps1#L1638-L1653) |
| **CR-05** | **High** | CI/CD Security | Repo / Release | `publish.yml` allows `workflow_dispatch` publish from any branch, exposes `PSGALLERY_API_KEY` to tests, and treats PSGallery outage as v`.0` release | [publish.yml](file:///c:/Users/exh/Desktop/PSRPM/.github/workflows/publish.yml#L25-L77) |
| **CR-11** | **High** | Bug / Determinism | Local UI | Casting `FILETIME` (`~1.34e17`) to `[double]` loses 4 bits of precision (`ULP = 16`), completely erasing `PID * 1e-4` sort tie-breakers | [ProcessLifetime.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/ProcessLifetime.ps1#L746-L752), [RunspaceEngine.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/RunspaceEngine.ps1#L2554) |
| **CR-12** | **High** | Reliability / Hang | Both | `GetFileType($dup)` can still block in kernel on synchronous named pipes under active `ReadFile`, and `GetFinalPathNameByHandleW` can stall on dead SMB | [DeepInspector.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/DeepInspector.ps1#L216-L225), [L1273-L1282](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/DeepInspector.ps1#L1273-L1282) |
| **CR-17** | **High** | Performance | Local WPF UI | Every dynamic tick rebuilds multi-line `StringBuilder` tooltips and fires up to 5 `*ToolTip` `PropertyChanged` events per active row even when unhovered | [ViewModelClasses.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/ViewModelClasses.ps1#L1822-L1888), [L2101-L2112](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/ViewModelClasses.ps1#L2101-L2112) |
| **CR-23** | **High** | UI/UX / A11y | Local WPF UI | Services `Status` column uses hardcoded `#22C55E`/`#F59E0B` (`2.15:1` contrast on Light — fails WCAG AA), unfrozen brushes, and clashes on row selection | [MainWindow.xaml](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/UI/MainWindow.xaml#L1708), [ViewModelClasses.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/ViewModelClasses.ps1#L2505-L2515) |
| **CR-06** | **Medium** | DFIR Security | Local Export | CSV exports (`MenuExportCsv`, `Lifetime`, `Network`) write untrusted `CommandLine`/`Name`/`Path` fields without formula neutralization (CWE-1236) | [PSRPM.psm1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/PSRPM.psm1#L6355), [L7088](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/PSRPM.psm1#L7088), [L9069](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/PSRPM.psm1#L9069) |
| **CR-07** | **Medium** | Tooling Security | Dev Tooling | `Theme-Sandbox.ps1` follows arbitrary UNC/traversal `"include"` paths; `Set-ReleaseVersion.ps1` `Regex::Replace` expands `$_` in release notes | [Theme-Sandbox.ps1](file:///c:/Users/exh/Desktop/PSRPM/tools/Theme-Sandbox.ps1#L417-L421), [Set-ReleaseVersion.ps1](file:///c:/Users/exh/Desktop/PSRPM/tools/Set-ReleaseVersion.ps1#L40-L41) |
| **CR-13** | **Medium** | Architecture Bug | Both | `DataCollector`, `DeepInspector`, and `ProcessActions` run in isolated scopes/runspaces, making shared `$script:ProcMetaCache`/`$script:LastDynState` dead code | [RunspaceEngine.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/RunspaceEngine.ps1#L172-L177), [DeepInspector.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/DeepInspector.ps1#L753), [ProcessActions.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/ProcessActions.ps1#L388) |
| **CR-14** | **Medium** | Theme Bug | Local WPF UI | `GetFrozenBrush` returns raw `[string]` on invalid hex (crashing WPF `Brush` assignment); `RegisterPalette` can overwrite built-in `"Dark"`/`"Light"` | [ViewModelClasses.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/ViewModelClasses.ps1#L98-L107), [L235-L268](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/ViewModelClasses.ps1#L235-L268) |
| **CR-15** | **Medium** | Export Bug | Local UI | Unsanitized `TargetDisplayName` in `SaveFileDialog.FileName` throws on IPv6 (`fe80::1`) targets; JSON snapshot duplicates 360-sample history 3x | [PSRPM.psm1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/PSRPM.psm1#L6227-L6231), [L6346-L6348](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/PSRPM.psm1#L6346-L6348) |
| **CR-18** | **Medium** | Performance | `-LocalOnly` | `-LocalOnly` mode serializes telemetry to JSON string, counts UTF-8 bytes twice, and deserializes back on the UI thread every tick | [DataCollector.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/DataCollector.ps1#L2387-L2414), [RunspaceEngine.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/RunspaceEngine.ps1#L1714), [L3261](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/RunspaceEngine.ps1#L3261) |
| **CR-19** | **Medium** | Performance | Local WPF UI | `BuildSparklineNative` formats 180 unused coordinate strings + calls `[Type]::GetType` 3x every tick when `MainWindow` only binds `PointCollection` | [ViewModelClasses.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/ViewModelClasses.ps1#L3173-L3216), [L3410-L3441](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/ViewModelClasses.ps1#L3410-L3441) |
| **CR-20** | **Medium** | Performance | Local WPF UI | Tree refresh mutates `$pVm.Children` (`ObservableCollection`) across all processes every sort/tick even though XAML never binds `.Children` | [RunspaceEngine.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/RunspaceEngine.ps1#L2683-L2709) |
| **CR-21** | **Medium** | Performance | Remote + Local | `InspectPid` `"Core"` & `"AllSockets"` run synchronously on the poll session/coordinator, stalling live telemetry ticks on busy socket tables | [RunspaceEngine.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/RunspaceEngine.ps1#L1024-L1059) |
| **CR-24** | **Medium** | UI/UX Bug | Local WPF UI | `PreviewKeyDown` `Left`/`Right` arrow handlers lack `$gridProcesses.IsKeyboardFocusWithin` check, hijacking keys in Services, Network, Tabs & Log Console | [PSRPM.psm1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/PSRPM.psm1#L9568-L9597) |
| **CR-25** | **Medium** | Accessibility | Local WPF UI | Host session tab strip uses non-focusable `ItemsControl` + `Border` with no keyboard navigation, ARIA/Automation role, or screen-reader state | [MainWindow.xaml](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/UI/MainWindow.xaml#L821-L849), [PSRPM.psm1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/PSRPM.psm1#L5712-L5742) |
| **CR-26** | **Medium** | UI/UX Ergonomics | Local WPF UI | `SelectColumnsWindow` sets `Focusable="False"` on `ListBoxItem` and binds click only to `13x13px` `CheckBox`, breaking row-click and keyboard toggle | [SelectColumnsWindow.xaml](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/UI/SelectColumnsWindow.xaml#L141), [L152-L156](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/UI/SelectColumnsWindow.xaml#L152-L156) |
| **CR-28** | **Medium** | QA / Testing | Test Suites | Tautological `CoreGraphs[0].History.Count` assertion (`$null -le 240` passes!), 6 test-local reimplementations, 0% remote reconnect test coverage | [Test-PSRPMExtendedQA.ps1](file:///c:/Users/exh/Desktop/PSRPM/Tests/Test-PSRPMExtendedQA.ps1#L673), [Test-PSRPMEngine.ps1](file:///c:/Users/exh/Desktop/PSRPM/Tests/Test-PSRPMEngine.ps1#L2941-L2943) |
| **CR-16** | **Low** | Teardown | Remote WinRM | `window.add_Closed` disposes coordinator runspace after `2500 ms` wait, potentially cutting short remote `PSSession` and ETW teardown | [PSRPM.psm1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/PSRPM.psm1#L9636-L9690), [RunspaceEngine.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/RunspaceEngine.ps1#L1930-L1939) |
| **CR-22** | **Low** | Performance | Remote + Local | Service `DisplayName` MUI `SHLoadIndirectString` is uncached every 15s; `FindHandles`/`ProcessActions` call managed `Process.GetProcesses()` | [DataCollector.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/DataCollector.ps1#L1531-L1536), [DeepInspector.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/DeepInspector.ps1#L99), [ProcessActions.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/ProcessActions.ps1#L497) |
| **CR-27** | **Low** | UI/UX Polish | Local WPF UI | `ConnectDialog` exposes CLI flags `(-ComputerName)`/`(-LocalOnly)`; `-ComputerName` >10 hosts truncates with `Write-Warning` hidden under `-NoWait`; modal `PropertiesWindow` | [ConnectDialog.xaml](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/UI/ConnectDialog.xaml#L58), [L88](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/UI/ConnectDialog.xaml#L88), [PSRPM.psm1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/PSRPM.psm1#L530-L531) |
| **CR-29** | **Low** | QA Resource Leak | Test Suites | 8 integration test blocks in `Test-PSRPMEngine.ps1` leak `IconRunspace`, `IconPowerShell`, `IconDrainTimer`, and `IconWakeEvent` | [Test-PSRPMEngine.ps1](file:///c:/Users/exh/Desktop/PSRPM/Tests/Test-PSRPMEngine.ps1#L1200-L1203) |
| **CR-30** | **Low** | Repo / Docs | Repository | `1.30 MB` byte-identical duplicate `screenshots/` folder; doc drift across `240` vs `360` samples, `4` vs `5` SysInfo tabs, `31` vs `32` columns, `sys[8]` vs `sys[32]` | [screenshots/](file:///c:/Users/exh/Desktop/PSRPM/screenshots), [ENGINEERING_PLAYBOOK.md](file:///c:/Users/exh/Desktop/PSRPM/docs/ENGINEERING_PLAYBOOK.md), [TELEMETRY_AND_PROTOCOL.md](file:///c:/Users/exh/Desktop/PSRPM/docs/TELEMETRY_AND_PROTOCOL.md) |

---

## 1. Security & Forensics Review (`SEC`)

### CR-01 [Critical] Outbound SMB (`TCP 445`) NTLMv2 Credential Coercion & Wrong-Host Icon Extraction on Remote Sessions
- **Locations:** [RunspaceEngine.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/RunspaceEngine.ps1#L1989-L1991), [RunspaceEngine.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/RunspaceEngine.ps1#L2063-L2086), [RunspaceEngine.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/RunspaceEngine.ps1#L3609)
- **Root Cause:** During UI metadata hydration (`line 3609`), `& $queueProcessIcon $vm` is called unconditionally regardless of whether the active session is `-LocalOnly` or a remote `-ComputerName` WinRM session. `$iconWorkerPs` executes on the **operator's local workstation** and calls `[System.IO.File]::Exists($p)` and `[System.Drawing.Icon]::ExtractAssociatedIcon($p)` (`lines 1989-1990`) directly on the remote process's `Path` string.
- **Security & Operational Impact:**
  1. **NTLMv2 Credential Coercion / Relay:** If an unprivileged user or adversary on a monitored remote server executes a binary from a UNC share (e.g., `\\attacker-controlled-ip\share\app.exe` or WebDAV `\\attacker@80\DavWWWRoot\app.exe`), the Incident Responder's / Domain Admin's **local workstation** automatically initiates an outbound SMB (`TCP 445`) or WebDAV authentication handshake to `\\attacker-controlled-ip`, exposing the operator's NTLMv2 hash for cracking or relay. This directly breaks PSRPM's documented security guarantee that all operations occur exclusively over WinRM (`TCP 5985/5986`) with zero SMB `445` traffic ([PRODUCT.md](file:///c:/Users/exh/Desktop/PSRPM/PRODUCT.md#L154), [HelpWindow.xaml](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/UI/HelpWindow.xaml#L444)).
  2. **Icon Worker DoS:** Unreachable or tarpitted UNC paths block `[System.IO.File]::Exists($p)` on the single `$iconWorkerRs` thread for `20-60 seconds` per path, stalling all icon rendering.
  3. **Incorrect Icons on Remote Hosts:** Drive-letter paths like `C:\App\service.exe` on a remote server are looked up on the operator's **local** `C:` drive, either failing or displaying an unrelated local executable's icon.
- **Recommended Fix:**
  1. Gate `$queueProcessIcon` strictly to local sessions (`$stateContainer.ConnectionState -eq "LocalMode"`).
  2. Reject UNC and device paths (`$p.StartsWith("\\")` or `([System.Uri]$u = $null; [System.Uri]::TryCreate($p, [System.UriKind]::Absolute, [ref]$u) -and $u.IsUnc)`) in both `$queueProcessIcon` and `$iconWorkerPs` even in `-LocalOnly` mode so a local process launched from a remote share cannot hang `IconWorker` or trigger unexpected outbound SMB traffic.

---

### CR-02 [High] Command-Line Truncation Blindspot (`> 4,088` Chars) & Signed `Int16` `UNICODE_STRING` Overflow (`>= 32 KB`)
- **Locations:** [DataCollector.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/DataCollector.ps1#L1808), [DataCollector.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/DataCollector.ps1#L1846-L1851); [DeepInspector.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/DeepInspector.ps1#L201), [L229](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/DeepInspector.ps1#L229), [L767-L772](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/DeepInspector.ps1#L767-L772), [L934](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/DeepInspector.ps1#L934), [L1259](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/DeepInspector.ps1#L1259), [L1285](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/DeepInspector.ps1#L1285); [ProcessActions.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/ProcessActions.ps1#L183)
- **Root Cause:**
  1. Both `DataCollector.ps1:1846` and `DeepInspector.ps1:767` query `NtQueryInformationProcess($hProc, 60, ..., 8192, [ref]$cmdRet)` (`ProcessCommandLineInformation`) with a fixed `8192`-byte limit (`~4,088` UTF-16 characters) and **no dynamic resize retry** when NTSTATUS returns `STATUS_INFO_LENGTH_MISMATCH` (`0xC0000004`) or `STATUS_BUFFER_OVERFLOW` (`0x80000005`). Ironically, `$buf` in `DeepInspector.ps1:747` is already allocated at `262,144` bytes (`256 KB`), yet `8192` is hardcoded as the buffer length argument.
  2. Across all three native files, `UNICODE_STRING.Length` (defined in WinNT as an unsigned `USHORT` / `uint16`, valid up to `65,534` bytes) is read via `[Marshal]::ReadInt16($ptr, 0)` without bitmasking. For any `UNICODE_STRING` of `32,768..65,534` bytes (`16,384..32,767` UTF-16 chars — common on Windows `CreateProcessW`'s `32,767`-char command-line limit), `ReadInt16` returns a **negative** `[int16]` (`-32768..-2`), failing `if ($cLen -gt 0)` and silently returning `"N/A"`.
- **Security & Operational Impact:** Padding `powershell.exe` or `cmd.exe` command lines with `> 4,100` spaces before malicious flags (e.g., `-EncodedCommand ...`) is a widely used red-team/malware technique specifically designed to blind 4 KB / 8 KB buffer tools. Legitimate enterprise Java, Node.js, `.NET`, and `clang`/`msbuild` processes also routinely exceed 4,088-character command lines and currently appear as `"N/A"` in both the main grid and Process Properties.
- **Recommended Fix:**
  1. Mask every `UNICODE_STRING.Length` read across the codebase using `([int][Marshal]::ReadInt16($ptr, 0) -band 0xFFFF)` (consistent with PSRPM's existing `ReadInt32 -band 0xFFFFFFFFL` rule).
  2. Allocate/reuse a `68 KB` scratch buffer (covering the maximum `65,534`-byte `UNICODE_STRING` + header) or retry `NtQueryInformationProcess(60)` with `$cmdRet` when NTSTATUS is `0xC0000004` / `0x80000005`.

---

### CR-03 [High] `CloseHandle` Handle-Slot Reuse TOCTOU Race
- **Locations:** [ProcessActions.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/ProcessActions.ps1#L448-L470)
- **Root Cause:** Windows kernel handle tables reuse handle indices immediately upon close. `ProcessActions.ps1` carefully verifies the *process* (`PID` + `CreationTime` + `ImageName`), then probes `DuplicateHandle($hProc, $hSource, ..., DUPLICATE_SAME_ACCESS)` (`line 452`), closes the probe (`line 454`), and calls `DuplicateHandle($hProc, $hSource, [IntPtr]::Zero, [ref]$hClosed, 0, $false, 1)` (`DUPLICATE_CLOSE_SOURCE`, `line 466`). However, it **never verifies what kernel object `$hProbe` actually points to** before destroying `$hSource` in the remote process.
- **Security & Operational Impact:** Between the moment the user enumerated handles (which may be seconds or minutes earlier in `FindHandleWindow` or `PropertiesWindow`) and clicking `Close Handle`, the target process may have closed handle `0x1C4` (e.g., a temporary log file) and opened a critical handle (e.g., an active SQLite/ESE database transaction log, registry hive, or ALPC port) at the exact same handle value `0x1C4`. Forcibly closing the reused handle corrupts state or crashes critical services.
- **Recommended Fix:** Pass `ExpectedHandleType` and `ExpectedObjectName` from [PSRPM.psm1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/PSRPM.psm1#L5399) and [L7697](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/PSRPM.psm1#L7697) into `ProcessActions`. On `$hProbe`, verify `NtQueryObject(ObjectTypeInformation)` matches `ExpectedHandleType` (and for `File`/`Key`/`Mutant`/`Event`/`Section`, verify the resolved path/name still matches `ExpectedObjectName`) before invoking `DUPLICATE_CLOSE_SOURCE` (note: a tiny sub-microsecond window between `$hProbe` inspection and `DUPLICATE_CLOSE_SOURCE` is inherent to user-mode Win32 without a kernel driver, so keep the explicit stability warning dialog, while eliminating the multi-second/minute stale-UI race).

---

### CR-04 [High] Orphaned Remote Kernel ETW Session Runs Unthrottled During WinRM Drop or Client Crash
- **Locations:** [DataCollector.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/DataCollector.ps1#L353-L368), [L585-L589](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/DataCollector.ps1#L585-L589), [L1156-L1215](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/DataCollector.ps1#L1156-L1215), [L1638-L1653](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/DataCollector.ps1#L1638-L1653)
- **Root Cause:**
  1. The `25,000` / `50,000` events/sec ETW safety circuit breaker (`lines 1638-1653`) is evaluated **only** when a PowerShell poll tick executes `DrainAndReset`. If the WinRM connection drops during a high-packet-rate storm (or the operator's workstation loses VPN / crashes), `wsmprovhost.exe` remains alive on the remote server until WSMan `IdleTimeout` (default **2 hours**). During that entire window, the kernel logger `PSRPM_NetMon_$PID` stays active and `OnEventRecord` executes on every single TCP/UDP packet with **zero circuit-breaker protection**.
  2. All fields on `[PSRPM.EtwNetConsumerV1]` (`Active`, `ActiveTraceHandle`, `SessionName`, `SlotPids`, `TotalEvents`) are `AppDomain`-static. Opening two `-LocalOnly` host tabs in the same PSRPM window causes both tabs' collectors to contend on and drain the same static `EtwNetConsumerV1` hash banks, halving/corrupting per-tab local ETW byte rates.
- **Recommended Fix:**
  1. Inside the pure-IL `OnEventRecord` callback (`lines 353-368`), check if the atomic `TotalEvents` counter since the last `DrainAndReset` exceeds a hard safety ceiling (e.g., `250,000` undrained events). When exceeded, atomically `Interlocked.Exchange(ref Active, 0)` and invoke `CloseTrace(ActiveTraceHandle)` so an unpolled trace self-terminates within seconds even if PowerShell never polls again.
  2. Set `EVENT_TRACE_REAL_TIME_MODE` stop-on-disconnect watchdogs (e.g., record `LastDrainTickCount64` in a static `long` and auto-close in `OnEventRecord` if `GetTickCount64() - LastDrainTickCount64 > 15000`).

---

### CR-05 [High] CI/CD Publish Workflow Supply-Chain & Arbitrary-Branch Release Risks
- **Locations:** [publish.yml](file:///c:/Users/exh/Desktop/PSRPM/.github/workflows/publish.yml#L25-L77)
- **Root Cause & Risks:**
  1. **Unrestricted `workflow_dispatch` Branch Publishing:** The `if:` condition at `line 55` allows `workflow_dispatch` runs from **any branch** (not restricted to `refs/heads/main`) to publish directly to PowerShell Gallery using `PSGALLERY_API_KEY`.
  2. **Secret Exposure During Test Execution:** Single-job layout exposes `PSGALLERY_API_KEY` inside the same runner environment that executes module tests without GitHub Environment protection rules or a `concurrency:` group.
  3. **PSGallery Outage Misclassified as Initial Release:** `try { Find-Module -Name PSRPM ... } catch {}` (`lines 62-66`) swallows transient DNS/HTTP 503 errors from PSGallery, leaving `$galleryMod = $null` and falling into the `"initial release"` branch (`lines 75-77`), which attempts to re-publish an existing `.0` version and fails CI.
  4. **Incomplete CI Gate & Unpinned Action:** `publish.yml` runs `Test-PSRPMEngine.ps1` directly instead of `Test-ReleaseReadiness.ps1` (skipping the `12E` 7-bit ASCII encoding gate and `Test-ModuleManifest`), skips `Test-PSRPMExtendedQA.ps1`, and uses mutable tag `actions/checkout@v4` instead of a full 40-char commit SHA.
- **Recommended Fix:** Split `publish.yml` into `verify` (no secrets; runs `Test-ReleaseReadiness.ps1` + `Test-PSRPMExtendedQA.ps1`) and `publish` (`needs: verify`, `environment: psgallery`, `if: github.ref == 'refs/heads/main'`, `concurrency: publish-psgallery`), pin `actions/checkout` to a commit SHA, and distinguish `"module not found"` from network failures when querying `Find-Module`.

---

### CR-06 [Medium] CSV Formula Injection (`CWE-1236`) in Snapshot, Lifetime & Network Exports
- **Locations:** [PSRPM.psm1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/PSRPM.psm1#L6355), [PSRPM.psm1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/PSRPM.psm1#L7088), [PSRPM.psm1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/PSRPM.psm1#L9069)
- **Root Cause:** `Export-Csv` writes attacker-influenceable process strings (`CommandLine`, `Name`, `Path`, `Description`, `CompanyName`, `ModuleName`, `User`) verbatim. If an adversary on a monitored server spawns a process whose command line or binary name starts with `=`, `+`, `-`, `@`, `\t`, or `\r` (e.g., `=cmd|'/C ...'!A0`), opening the exported `.csv` in Excel on the analyst's workstation can trigger DDE/formula evaluation.
- **Recommended Fix:** Add a lightweight CSV sanitizer helper before `Export-Csv` that prefixes string fields starting with `^[=+\-@\t\r]` with a leading single quote (`'`) (while keeping JSON forensic exports completely unmodified for bit-exact forensic fidelity).

---

### CR-07 [Medium] `Theme-Sandbox.ps1` Recursive `"include"` UNC/Traversal Risk & `Set-ReleaseVersion.ps1` Regex Substitution Bug
- **Locations:** [Theme-Sandbox.ps1](file:///c:/Users/exh/Desktop/PSRPM/tools/Theme-Sandbox.ps1#L417-L421), [Set-ReleaseVersion.ps1](file:///c:/Users/exh/Desktop/PSRPM/tools/Set-ReleaseVersion.ps1#L40-L41)
- **Root Cause:**
  1. In `Read-VsCodeThemeRecursive`, `Join-Path -Path $baseDir -ChildPath ([string]$obj['include'])` resolves relative traversal (`..\..\..\...`) and absolute/UNC paths (`\\attacker\share\theme.json` — note that in PowerShell 5.1, `Join-Path "C:\themes" "\\evil\share\x.json"` resolves to a UNC path if rooted or drive-qualified), enabling arbitrary JSON reads or SMB coercion when previewing third-party VS Code themes.
  2. In `Set-ReleaseVersion.ps1:40-41`, `[System.Text.RegularExpressions.Regex]::Replace($psd1Raw, ..., $notesBlock)` passes `$notesBlock` as a .NET regex replacement pattern without escaping `$` (`$notesBlock.Replace('$', '$$')`). Any release note mentioning `$_`, `$&`, or `$1` (very common in PowerShell changelogs!) silently splices the entire `.psd1` file or capture groups into `ReleaseNotes`.
- **Recommended Fix:** Confine `include` resolution in `Theme-Sandbox.ps1` to `[IO.Path]::GetFullPath(...)` under `$baseDir` (blocking UNC paths), and escape `$notesBlock.Replace('$', '$$')` in `Set-ReleaseVersion.ps1`.

---

## 2. Functional, Concurrency & Interop Bugs (`BUG`)

### CR-08 [Critical] Multi-Tab FIFO Command Queue Race Contaminates Host Tab B with Host Tab A's Active Sockets
- **Locations:** [PSRPM.psm1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/PSRPM.psm1#L5608), [PSRPM.psm1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/PSRPM.psm1#L5630-L5645), [PSRPM.psm1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/PSRPM.psm1#L8613-L8661), [PSRPM.psm1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/PSRPM.psm1#L8957-L8959), [PSRPM.psm1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/PSRPM.psm1#L9376); [RunspaceEngine.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/RunspaceEngine.ps1#L1005-L1210)
- **Root Cause:**
  1. Commands in `CommandQueue` (`InspectPid`, `ProcessAction`, `BatchProcessAction`, `FindHandles`, `SetNetEtw`) do **not** include a target `TabId` field; the coordinator in `RunspaceEngine.ps1:1005-1210` always executes them against whatever `$activeTabId` is currently active when dequeued.
  2. Worse, inside `$actionSelectHostTab` ([PSRPM.psm1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/PSRPM.psm1#L5520-L5645)), Step 5 (`line 5608`) invokes `&$script:RestoreActiveTabFeatureState $targetTabVm` **before** Step 8 (`line 5644`) enqueues `SelectTabSession`!
  3. If the user is viewing **Network Activity -> Active Sockets** (`$mainTabs.SelectedIndex -eq 2`) and clicks Host Tab B (`HasLoadedSockets == $false`), `RestoreActiveTabFeatureState` -> `setNetworkSubMode` (`line 8957`) -> `refreshSocketsNow` (`line 8633`) enqueues `InspectPid (AllSockets)` into the FIFO `CommandQueue` **first**, and Step 8 enqueues `SelectTabSession (TabId = B)` **second**.
- **Reproduction & Impact:**
  1. Open PSRPM with two host tabs (`HostA` and `HostB`), switch to the **Network Activity** tab on `HostA`, then click `HostB` in the Host Tab bar.
  2. Coordinator dequeues `InspectPid (AllSockets)` **while `$activeTabId` is still `HostA`**, enumerates `HostA`'s TCP/UDP sockets, and posts the result back to `refreshSocketsNow`'s callback (`line 8654`), where `$curActiveTab.TabId -eq $reqTabId` (`HostB`!).
  3. `HostA`'s network sockets are saved into `HostB.NetworkSockets`, `HostB.HasLoadedSockets` is marked `$true`, and **`HostA`'s live TCP connections are displayed under `HostB`'s tab**! Similarly, any `ControlService`, `SetNetEtw`, or `ProcessAction` queued right before a rapid `Ctrl+Tab` switch lacks `TabId` affinity.
- **Recommended Fix:**
  1. Stamp `TabId = [string]$stateContainer.ActiveTabId` on **every** command in `SendCommand` (or explicitly in each caller) and look up `$targetEntry = $sessions[$cmd.TabId]` in [RunspaceEngine.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/RunspaceEngine.ps1#L1005) instead of implicitly using `$activeEntry`.
  2. In `$actionSelectHostTab`, enqueue `SelectTabSession` **before** calling `$script:RestoreActiveTabFeatureState` (and skip firing `AllSockets` if the target tab is still in `Connecting`/`NotConnected` state until `OnSessionStateChanged` transitions to `Connected`/`LocalMode`).

---

### CR-09 [Critical] Remote WinRM Auto-Reconnect Loop Blocks Coordinator Synchronously for 8-11s & Inverts Backoff
- **Locations:** [RunspaceEngine.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/RunspaceEngine.ps1#L1776-L1830)
- **Root Cause:** When a remote WinRM poll throws a transport exception (`line 1756`), the `catch` block computes exponential backoff `$bSec` (`2, 4, 8, 15, 30s`), sets `$activeEntry.NextReconnectTicks = [DateTime]::UtcNow.AddSeconds($bSec).Ticks` and updates UI status to `"Reconnecting in ${bSec}s..."` (`lines 1779-1782`) — and then **immediately** executes `Connect-PSSession` (`line 1791`) followed by `New-PSSession -OpenTimeout 8000` (`line 1798`) **synchronously on the coordinator runspace thread** before ever waiting `$bSec`!
- **Impact:**
  1. Every failed reconnect attempt freezes the coordinator loop for `8-11 seconds`. During that block, `CommandQueue` is completely unresponsive: clicking another healthy Host Tab (`SelectTabSession`), closing the dead tab (`CloseTabSession`), or switching to `-LocalOnly` (`SwitchTarget`) hangs with no response until `New-PSSession` times out.
  2. The status bar misleadingly claims `"Reconnecting in 4s (Attempt 2)..."` while the connection attempt is already blocking in the background.
  3. Suite 8 in `Test-PSRPMEngine.ps1` only exercises `-IsLocal $true`, leaving lines `1785-1830` with `0%` automated test coverage.
- **Recommended Fix:** Do **not** call `Connect-PSSession` / `New-PSSession` inside the poll `catch` block. Record `NextReconnectTicks`, return to the main `WaitOne` loop immediately so `CommandQueue` stays `0 ms` responsive, and when `UtcNow.Ticks -ge NextReconnectTicks`, dispatch reconnection via the existing asynchronous `$pendingConnects` runspace mechanism (`lines 757-885`) already built for `AddTabSession` / `ConnectTabSession`!

---

### CR-10 [Critical] PowerShell 7 `WinPSCompatSession` Headless-IPC Trap, Missing `JavaScriptSerializer`, & Inert `# Requires`
- **Locations:** [PSRPM.psd1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/PSRPM.psd1#L9), [PSRPM.psm1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/PSRPM.psm1#L10), [PSRPM.psm1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/PSRPM.psm1#L606-L618), [ViewModelClasses.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/ViewModelClasses.ps1#L92-L152)
- **Root Cause:**
  1. **Headless `WinPSCompatSession` Trap:** `PSRPM.psd1` omits `CompatiblePSEditions = @('Desktop')`. When a user runs `Import-Module PSRPM; Start-PSRPM` inside `pwsh.exe` (PowerShell 7, which is now ubiquitous on admin workstations), PS7's module compatibility layer can import the module inside a hidden background `powershell.exe` `ServerRemoteHost` IPC process (`WinPSCompatSession`). Inside that hidden process, `$PSVersionTable.PSEdition` **is** `'Desktop'`, so `PSRPM.psm1:606` passes, and `Start-PSRPM` tries to open WPF/MessageBox UI in a headless/background IPC pipe host or serializes proxy objects unexpectedly. Conversely, if imported directly in `pwsh.exe`, `ViewModelClasses.ps1` dot-sources at `Import-Module` time (`PSRPM.psm1:17`) **before** `Start-PSRPM`'s edition check at `line 606` ever runs!
  2. **Missing `System.Web.Extensions` in .NET Core:** Both `-SkipEditionCheck` (`PSRPM.psm1:606`) and remoting to a `PowerShell.7` WinRM endpoint (`-ConfigurationName PowerShell.7`) fail immediately because `[System.Web.Script.Serialization.JavaScriptSerializer]` (`System.Web.Extensions`) does not exist in .NET 6/8+.
  3. **Inert `# Requires` Directives:** All 15 `.ps1`/`.psm1` files begin with `# Requires -Version 5.1` (with a space after `#`). PowerShell's AST parser only recognizes `#Requires` (no space); `[Parser]::ParseFile(...).ScriptRequirements` currently evaluates to `$null` on every file in the repository.
- **Recommended Fix:**
  1. Check `$PSVersionTable.PSEdition -ne 'Desktop'` **at the top of `PSRPM.psm1` before dot-sourcing `ViewModelClasses.ps1`** (raising a clear, friendly error instructing the user to run `powershell.exe -NoProfile -Command "Import-Module PSRPM; Start-PSRPM"` — or offer an automatic `powershell.exe` relaunch shim when invoked from `pwsh.exe`!). Also guard against `$Host.Name -eq 'ServerRemoteHost'` so `Import-Module PSRPM -UseWindowsPowerShell` fails fast with guidance instead of hanging a background compat session.
  2. Fix `# Requires -Version 5.1` -> `#Requires -Version 5.1` across all script files.

---

### CR-11 [High] IEEE-754 `double` Precision Loss Breaks `CreateTime` Sorting & Zeroes Out PID Tie-Breakers
- **Locations:** [ProcessLifetime.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/ProcessLifetime.ps1#L746-L752), [ProcessLifetime.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/ProcessLifetime.ps1#L937-L942); [RunspaceEngine.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/RunspaceEngine.ps1#L2554)
- **Root Cause:** A Windows UTC `FILETIME` in 2026 is `~1.344 * 10^17` (`> 2^56`, requiring 57 integer bits). An IEEE-754 `[double]` has only a **53-bit** significand; at `2^56..2^57`, the unit in the last place (`ULP`) is **`16.0`** (`1.6 microseconds`).
  - In `ProcessLifetime.ps1:750` and `940`:
    ```powershell
    $rootKeys[$ri] = $ct + ([double]$rn.PID * 0.0001)
    ```
    For any normal Windows PID (`4..262,144`), `PID * 0.0001` is `0.0004..26.2`. Adding `<= 8.0` to `1.344e17` rounds to **zero change** (`(134403264000000000.0 + 4.5) -eq 134403264000000000.0` is **`True`**!). Even distinct `CreateTime` ticks within `16` (`1.6 us`) collapse to the exact same `[double]`.
  - Because `[Array]::Sort(keys, items)` uses an **unstable** introsort (`QuickSort`/`HeapSort`), sibling processes spawned in the same burst (such as `conhost.exe` + `powershell.exe`, or parallel compiler workers) have identical `[double]` sort keys and **randomly swap vertical row order** across auto-refreshes!
  - `RunspaceEngine.ps1:2554` (`"CreateTime" { [double]$item.CreateTime }`) suffers the exact same 53-bit truncation when sorting the main grid by `Process Timeline` / `Start Time`.
- **Recommended Fix:** Replace `[double[]]` sort keys in `ProcessLifetime.ps1:746, 937` and `RunspaceEngine.ps1:2554` with `[long[]]` keys (`[Array]::Sort($longKeys, $arr)`), followed by an in-place tie-break pass on equal `[long]` `CreateTime` values by `[int]$PID` (the exact pattern already proven in [RunspaceEngine.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/RunspaceEngine.ps1#L2720-L2743)).

---

### CR-12 [High] Residual Kernel Named-Pipe & Network Redirector Hang Risk in Handle Enumeration
- **Locations:** [DeepInspector.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/DeepInspector.ps1#L216-L225), [DeepInspector.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/DeepInspector.ps1#L1273-L1282)
- **Root Cause:** PSRPM wisely avoids calling `NtQueryObject(ObjectNameInformation)` directly on non-disk handles, gating `File` handles with `if (($acc -band 0x0001FFFFL) -ne 0L)` -> `GetFileType($dup) -eq 1` -> `GetFinalPathNameByHandleW($dup, ...)` (`lines 217-225` and `1274-1282`). However, in Windows NT:
  1. `kernel32!GetFileType` internally invokes `NtQueryVolumeInformationFile(..., FileFsDeviceInformation)`, which acquires `FileObject->Lock` on handles opened with `FILE_SYNCHRONOUS_IO_NONALERT` / `FILE_SYNCHRONOUS_IO_ALERT`. Because `DuplicateHandle` duplicates a reference to the **same** kernel `FILE_OBJECT`, if a thread in the target process is currently blocked in a synchronous `ReadFile` on a named pipe opened with `GENERIC_READ | GENERIC_WRITE` (`0x0012019F`, where `($acc -band 0x0001FFFFL)` is non-zero!), `GetFileType($dup)` itself blocks in kernel mode until the pipe receives data!
  2. Even when `GetFileType($dup) -eq 1` (`FILE_TYPE_DISK`), `GetFinalPathNameByHandleW` sends an IRP to the filesystem/network redirector (`mup.sys` / `mrxdav.sys`), which can block for `30-60s` if a process holds an open file handle on a disconnected VPN/SMB drive.
- **Recommended Fix:** Follow the battle-tested Sysinternals Process Explorer / SystemInformer pattern: execute `GetFileType` + `GetFinalPathNameByHandleW` on a reusable pure-IL background helper `System.Threading.Thread` inside `PSRPM.InspectorNative` with a `50 ms` `AutoResetEvent` timeout per handle; if the worker thread blocks on a wedged pipe or dead SMB mount, abandon that worker thread (`IsBackground = true`), skip the wedged handle, and spawn a fresh helper thread only when needed.

---

### CR-13 [Medium] Cross-Runspace `$script:` Cache Isolation Defeats `ProcMetaCache` Reuse & Instant Suspend/Resume Sync
- **Locations:** [RunspaceEngine.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/RunspaceEngine.ps1#L172-L177), [L309-L335](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/RunspaceEngine.ps1#L309-L335); [DeepInspector.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/DeepInspector.ps1#L753-L756); [ProcessActions.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/ProcessActions.ps1#L388-L395), [L415-L422](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/ProcessActions.ps1#L415-L422)
- **Root Cause:**
  - `DeepInspector.ps1:753` checks `if ($script:ProcMetaCache -and $script:ActivePidToKey ...)` expecting to share `DataCollector`'s metadata cache.
  - `ProcessActions.ps1:388, 415` checks `if ($script:ActivePidToKey -and $script:LastDynState ...)` after `NtSuspendProcess`/`NtResumeProcess` expecting to invalidate `DataCollector`'s delta cache so the next tick immediately transmits the updated `Status`.
  - In reality:
    - In **Local mode** (`RunspaceEngine.ps1:172-177`), `DataCollector` runs inside an isolated `New-Module` dynamic module (`$localEntry.Module`), whereas `DeepInspector` and `ProcessActions` run directly in the coordinator runspace (`& $localInspSb`, `& $localActSb`), where `$script:ProcMetaCache` and `$script:LastDynState` are always `$null`!
    - In **Remote mode**, `Modules`/`Handles`/`FindHandles` run in a second `PSSession` (`$asyncInspectSessions`, `RunspaceEngine.ps1:309`), which is a completely separate `wsmprovhost.exe` process from the polling `PSSession`.
- **Recommended Fix:** In `-LocalOnly` mode, invoke `$localInspSb` and `$localActSb` inside `$localEntry.Module` (`& $localEntry.Module $localActSb ...`) or pass `ForceFullSync = $true` after `SuspendProcess`/`ResumeProcess` so suspended state always updates on the very next tick.

---

### CR-14 [Medium] Custom Theme Registry Crashes on Malformed Hex Strings & Allows Overwriting `"Dark"`/`"Light"`
- **Locations:** [ViewModelClasses.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/ViewModelClasses.ps1#L98-L107), [ViewModelClasses.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/ViewModelClasses.ps1#L174), [ViewModelClasses.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/ViewModelClasses.ps1#L235-L268)
- **Root Cause:**
  1. `[PSRPMThemeRegistry]::GetFrozenBrush([string]$hex)` (`line 107`) has `catch { return $hex }`. When a user-supplied custom theme JSON contains a typo (e.g., `"#GGGGGG"` or `"rgb(0,0,0)"`), `ConvertFromString` throws, `GetFrozenBrush` returns a `[string]` instead of a `[System.Windows.Media.Brush]`, and assigning that `[string]` to a strongly-typed `Brush` property (`RowBackgroundBrush`, `Window.Resources[...]`, `Ellipse.Fill`) throws a runtime type-conversion exception on the UI thread!
  2. `GetPalette([string]$themeName)` checks `_CustomPalettes.ContainsKey($key)` (`line 239`) **before** the built-in `switch ($key)` (`line 243`). A custom theme file in `%APPDATA%\PSRPM\themes\` with `"Name": "Light"` or `"Name": "Dark"` hijacks the built-in fallback palettes.
- **Recommended Fix:** Return `[System.Windows.Media.Brushes]::Transparent` (or a fallback `[SolidColorBrush]`) in `GetFrozenBrush`'s `catch` block—never a `[string]`—and block reserved built-in names (`Light`, `Dark`, `TokyoNight`, `TokyoNightLight`, `Classic`, `HighContrast`) in `RegisterPalette`.

---

### CR-15 [Medium] Unsanitized `TargetDisplayName` Breaks `SaveFileDialog` on IPv6 Targets & JSON Export Duplicates History 3x
- **Locations:** [PSRPM.psm1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/PSRPM.psm1#L6227-L6231), [PSRPM.psm1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/PSRPM.psm1#L6346-L6348), [PSRPM.psm1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/PSRPM.psm1#L7071-L7075), [PSRPM.psm1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/PSRPM.psm1#L9030)
- **Root Cause:**
  1. All three export dialogs construct `$dlg.FileName = "PSRPM_*_$($stateContainer.TargetDisplayName)_$tsFile.csv"` without stripping `[System.IO.Path]::GetInvalidFileNameChars()` (unlike `ProcessActions.ps1:645`, which properly sanitizes filenames). Connecting to an IPv6 literal (`fe80::1` or `2001:db8::10`) puts colons (`:`) into `TargetDisplayName`, causing `SaveFileDialog.ShowDialog()` to throw a Win32 invalid-filename error.
  2. In `exportSnapshot` (`lines 6346-6348`), `History360`, `History240`, and `History120` are all assigned the exact same `$histObj` reference (`GetCpuHistory240()` actually returns up to `360` samples!), tripling the JSON history payload size with redundant copies.
- **Recommended Fix:** Sanitize `$safeTarget = ($stateContainer.TargetDisplayName -replace '[^a-zA-Z0-9._\-]', '_')` before populating `SaveFileDialog.FileName`, and emit a single canonical `History` object (or slice `240`/`120` tails if backward-compatible keys are required).

---

### CR-16 [Low] `window.add_Closed` 2.5s Coordinator Timeout Can Cut Short Remote `PSSession` & ETW Teardown
- **Locations:** [PSRPM.psm1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/PSRPM.psm1#L9636-L9690), [RunspaceEngine.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/RunspaceEngine.ps1#L1930-L1939)
- **Root Cause:** When closing the main window, `PSRPM.psm1:9637` waits `2500 ms` for the coordinator to finish, then immediately calls `$engineHandle.PowerShell.Dispose()` and `$engineHandle.Runspace.Close()`. If the coordinator was mid-poll or mid-reconnect over a high-latency WAN link, `2500 ms` expires before `RunspaceEngine.ps1:1930-1939` can run `&$stopSessionNetEtw` and `Remove-PSSession` across all multi-host `$sessions.Values`, and `PSRPM.psm1:9697` only removes the initial `$session` variable from Tab 1.
- **Recommended Fix:** Trigger `$engineHandle.PowerShell.BeginStop($null, $null)` only after signaling `$stateContainer.IsStopping = $true`, or expose `$sessions` references on `$engineHandle` so `window.add_Closed` can clean up any surviving `PSSession` instances asynchronously if the 2.5s wait times out.

---

## 3. Performance Review: Local Workstation vs. Remote Target (`PERF`)

### Architectural Cost Profile (Measured & Modeled)

| Execution Stage | Remote Mode (`-ComputerName` over WinRM) | Local Mode (`-LocalOnly`) | Current Bottleneck / Improvement Opportunity |
| :--- | :--- | :--- | :--- |
| **Target Collector (`DataCollector.ps1`)** | `4.3 ms` mean (`< 0.25%` CPU on remote `wsmprovhost.exe`) | `4.3 ms` mean on local coordinator runspace | Uncached service `DisplayName` MUI `SHLoadIndirectString` every 15s (`CR-22`); unnecessary JSON string build in `-LocalOnly` (`CR-18`) |
| **Serialization & Transport** | `~0.61 KB/tick` GZIP Base64 over persistent WSMan HTTP/HTTPS | Skips GZIP, **still builds full JSON string + double UTF-8 count + `JavaScriptSerializer` parse** | Pass native CLR hashtable/objects directly across `ConcurrentQueue` in `-LocalOnly` (`CR-18`) |
| **Coordinator Runspace (`RunspaceEngine.ps1`)** | Polls active tab; **blocks on sync `Core`/`AllSockets` inspect & `8s` reconnect** | Same single coordinator thread | Offload `Core`/`AllSockets` (`CR-21`) & async reconnect (`CR-09`) |
| **WPF UI Dispatcher (`60 ms` drain)** | Identical UI cost per active tab | Identical UI cost per active tab | Per-tick `StringBuilder` tooltips (`CR-17`), unused sparkline strings + `Type::GetType` (`CR-19`), dead `$pVm.Children` sync (`CR-20`) |

---

### CR-17 [High — Local WPF UI] Eager Per-Tick Multi-Line `StringBuilder` Tooltip Rebuilds on Unhovered Rows
- **Locations:** [ViewModelClasses.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/ViewModelClasses.ps1#L1822-L1888), [ViewModelClasses.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/ViewModelClasses.ps1#L2101-L2112); [MainWindow.xaml](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/UI/MainWindow.xaml#L1332-L1338), [L1394](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/UI/MainWindow.xaml#L1394)
- **Quantified Cost:** On every dynamic tick (`UpdateDynamic`), `RefreshProcessHoverToolTipOnly()` allocates `[StringBuilder]::new(384)`, appends 8-12 formatted lines (Name, PID, CPU, Private, Working Set, Services, Path, CommandLine, Baseline deltas), converts `.ToString()`, and fires `OnPropertyChanged('ProcessHoverToolTip')` — plus up to 4 additional cell tooltip rebuilds (`CpuCellToolTip`, `PrivateBytesCellToolTip`, `WorkingSetCellToolTip`, `HandlesCellToolTip`) when baseline mode is active. On a busy developer/server host with `60-150` active processes changing CPU/memory each second (especially at `High (500 ms)` speed), this generates **`120-750` multi-line string allocations + WPF `PropertyChanged` notifications per second** when the user isn't hovering over any row at all!
- **Recommended Fix:** Apply the exact lazy-tooltip pattern already introduced in `v1.19.0` for `PSRPMTimelineToolTip` ([ViewModelClasses.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/ViewModelClasses.ps1#L1375-L1398)): subclass `[System.Windows.Controls.ToolTip]` (e.g., `PSRPMProcessHoverToolTip`) to build the tooltip text inside `OnOpened()` (and refresh once per tick **only** while `IsOpen -eq $true`). Steady-state tooltip allocation drops to **zero**.

---

### CR-18 [Medium — Local Mode] Unnecessary Full JSON Round-Trip & Double UTF-8 Encoding Count in `-LocalOnly` Mode
- **Locations:** [DataCollector.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/DataCollector.ps1#L2387-L2414); [RunspaceEngine.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/RunspaceEngine.ps1#L1665), [L1714](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/RunspaceEngine.ps1#L1714), [L3261-L3263](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/RunspaceEngine.ps1#L3261-L3263)
- **Quantified Cost:** In `-LocalOnly` mode (`$SkipCompression = $true`), `DataCollector.ps1` still serializes every `meta`, `dyn`, `sys`, `svcMeta`, and `svcDyn` structure into a JSON string (`50-220 KB` on full sync, `3-15 KB` per delta tick), `RunspaceEngine.ps1:1714` runs `[Encoding]::UTF8.GetByteCount($rawRes)` on the coordinator thread, `line 3261` runs `[Encoding]::UTF8.GetByteCount($rawJson)` a **second time** on the UI thread, and `line 3263` runs `$jss.DeserializeObject($rawJson)` on the UI Dispatcher thread!
- **Recommended Fix:** Add a `-ReturnRawHashtable` switch to `DataCollector.ps1` for `-LocalOnly` mode so the coordinator passes the live CLR dictionary/arrays directly through `$ResultQueue` with **zero** JSON serialization, **zero** UTF-8 byte counting, and **zero** UI-thread `JavaScriptSerializer` parsing (saving `1.5-6 ms` on the UI Dispatcher thread during full syncs and fast 500 ms polls).

---

### CR-19 [Medium — Local WPF UI] Redundant Sparkline Coordinate String Formatting & Uncached `[Type]::GetType` Every Second
- **Locations:** [ViewModelClasses.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/ViewModelClasses.ps1#L3173-L3216), [ViewModelClasses.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/ViewModelClasses.ps1#L3410-L3441)
- **Quantified Cost:**
  1. [MainWindow.xaml](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/UI/MainWindow.xaml#L992-L1015) binds mini-sparklines exclusively to `CpuPointCollection`, `CommitPointCollection`, and `RamPointCollection`. Yet `BuildSparklineNative` (`lines 3173-3216`) still formats `60 * 3 = 180` floating-point coordinates via `.ToString("F1", InvariantCulture)` into 6 `StringBuilder`s (`CpuPoints`, `CpuFillPoints`, `CommitPoints`, `CommitFillPoints`, `RamPoints`, `RamFillPoints`) and fires 6 unused `PropertyChanged` notifications every tick!
  2. `UpdateSummary` (`line 3411`) calls `[Type]::GetType("System.Windows.Media.PointCollection, PresentationCore, ...")` 3 times per tick via assembly-qualified reflection instead of caching `[System.Windows.Media.PointCollection]` once in a static field.
- **Recommended Fix:** Build `PointCollection` directly using `[System.Windows.Point]::new($x, $y)` without string formatting (keeping string properties lazy or test-only if a test inspects them), and cache `[PointCollection]` type/constructors statically.

---

### CR-20 [Medium — Local WPF UI] Unnecessary `$pVm.Children` `ObservableCollection` Rebuilds on Every Tree Refresh
- **Locations:** [RunspaceEngine.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/RunspaceEngine.ps1#L2683-L2709)
- **Quantified Cost:** Every tree sort/refresh iterates over **every** process in `$processMap` (`200-500` processes) comparing and mutating `$pVm.Children` (`ObservableCollection[ProcessItemViewModel]`, firing collection-change events on each `.Clear()`/`.Add()`). `MainWindow.xaml` binds `GridProcesses` to the flat-projected `$processCollection` and **never** binds `ProcessItemViewModel.Children`; only `PropertiesWindow` ancestry tree (`PSRPM.psm1:4877`, when open) and `Right`-arrow first-child jump (`PSRPM.psm1:9590`) read `.Children`.
- **Recommended Fix:** Change `ProcessItemViewModel.Children` from `ObservableCollection[ProcessItemViewModel]` to a lightweight `List[ProcessItemViewModel]` (eliminating `NotifyCollectionChanged` overhead) or populate children on demand.

---

### CR-21 [Medium — Remote & Local] Synchronous `InspectPid ("Core" / "AllSockets")` Blocks Poll Coordinator
- **Locations:** [RunspaceEngine.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/RunspaceEngine.ps1#L1024-L1059)
- **Quantified Cost:** While `"Modules"` and `"Handles"` are offloaded to `$asyncInspectSessions` (`line 1018`), `"Core"` (which includes Authenticode `Get-AuthenticodeSignature` when `VerifySignature = $true`, potentially taking `500-3,000 ms` if Windows CryptoAPI checks CRLs or reads large binaries!) and `"AllSockets"` (which runs every `2s` when the Network Activity tab has `Auto (2s)` checked!) execute **synchronously** on the primary poll coordinator thread and primary `PSSession`. On busy web/database servers with `5,000-20,000` `TIME_WAIT`/`ESTABLISHED` TCP sockets and per-socket EStats queries, `"AllSockets"` can take `300-1,200 ms`, stalling main CPU/process telemetry ticks and command responsiveness.
- **Recommended Fix:** Route `"AllSockets"` and `VerifySignature = $true` `"Core"` inspections through `$dispatchAsyncRemoteJob` (and a background local runspace in `-LocalOnly` mode) so the main telemetry loop never drops frames.

---

### CR-22 [Low — Remote & Local] Uncached Service `DisplayName` MUI Lookups & Managed `Process.GetProcesses()` Allocations
- **Locations:** [DataCollector.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/DataCollector.ps1#L1531-L1536); [DeepInspector.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/DeepInspector.ps1#L99); [ProcessActions.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/ProcessActions.ps1#L497), [L629](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/ProcessActions.ps1#L629)
- **Details:**
  1. `DataCollector.ps1` caches `Description` and `BinaryPath` in `$script:SvcStaticCache`, but `EnumServicesStatusExW` returns raw `@%SystemRoot%\system32\...,-101` indirect strings for `lpDisplayName` on localized/modern Windows services every `15s` (`lines 1531-1536`), invoking `SHLoadIndirectString` (which maps PE resource DLLs) repeatedly on every 15-second service sync instead of memoizing `$rawDisp -> $resolvedDisp` in `$script:SvcStaticCache`.
  2. `DeepInspector.ps1:99` (`FindHandles`) calls `[System.Diagnostics.Process]::GetProcesses()` (allocating `200-400` disposable `Process` wrappers that are never `.Dispose()`d) purely to build a `PID -> Name` map, and `ProcessActions.ps1:497, 629` call `[Diagnostics.Process]::GetProcessById($TargetPid).WorkingSet64` (which internally triggers a full system-wide `NtQuerySystemInformation(5)` buffer allocation inside `.NET`!). Both can use existing `NtQuerySystemInformation` / `GetProcessMemoryInfo` P/Invokes at `< 5%` of the cost.

---

## 4. UI/UX, End-User Ergonomics & Accessibility Review (`UX`)

> **Positive UX Note:** Recent UI refinements have noticeably elevated PSRPM's polish—including clean menu bar hierarchy (`File`, `Options`, `View`, `Process`, `Find`, `Help`), DPI-snapped 1-physical-pixel tree connectors, responsive `Standard` / `Compact` / `Mini` density modes, UI Zoom (`85%-150%`), dormant multi-host tabs, and contextual empty states. The findings below focus on the remaining friction points for keyboard, low-vision, and incident-response workflows.

### CR-23 [High — Accessibility & Visuals] Services `Status` Column Contrast Failure (`2.15:1`), Selection Clash & Unfrozen Brushes
- **Locations:** [MainWindow.xaml](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/UI/MainWindow.xaml#L1708); [ViewModelClasses.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/ViewModelClasses.ps1#L2439), [ViewModelClasses.ps1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/Private/ViewModelClasses.ps1#L2505-L2515)
- **Root Cause & UX Impact:**
  1. **WCAG AA Contrast Failure:** `ServiceItemViewModel` (`lines 2505-2515`) hardcodes `StatusBrush = "#22C55E"` (`Running`) and `"#F59E0B"` (`Paused`/`Pending`) regardless of the active theme! On `Clean Light` (`#FFFFFF`) and `Tokyo Night Light` (`#D5D6DB`), `#22C55E` yields **`2.28:1`** contrast and `#F59E0B` yields **`2.15:1`** contrast — well below the WCAG AA `4.5:1` minimum for `11.5-12px` body text, making service state difficult to read on bright monitors. It also ignores the `High-Contrast Monochrome` theme.
  2. **Selected Row Color Clash:** In [MainWindow.xaml](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/UI/MainWindow.xaml#L1708), `DataGridTextColumn` sets `Foreground="{Binding StatusBrush}"` inline on the `TextBlock` element style, overriding `DataGridCell.IsSelected` (`BrushRowSelectedFg = #FFFFFF`). Selecting a `Running` row renders bright `#22C55E` neon green text directly atop `#006CBE` blue selection fill (`2.4:1` contrast).
  3. **Unfrozen Brush Allocations:** Because `StatusBrush` is a `[string]`, WPF's default `BrushConverter` instantiates a new **unfrozen** `SolidColorBrush` per visible cell on virtualization recycle.
- **Recommended Fix:** Replace `StatusBrush` `[string]` with theme-aware frozen `SolidColorBrush` palette tokens from `[PSRPMThemeRegistry]` (e.g., `#15803D` dark green / `#B45309` dark amber on light themes, `#4ADE80` / `#FBBF24` on dark themes, high-contrast tokens on `HighContrast`), or render `Status` as a themed pill badge matching `GridNetworkSockets`'s `State` column ([MainWindow.xaml](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/UI/MainWindow.xaml#L1935-L1943)) with a `DataGridRow.IsSelected` foreground trigger.

---

### CR-24 [Medium — Input UX] `Left` / `Right` Arrow Tree Shortcuts Hijack Keyboard Input Outside `GridProcesses`
- **Locations:** [PSRPM.psm1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/PSRPM.psm1#L9568-L9597)
- **Root Cause:** `window.add_PreviewKeyDown` intercepts `Key::Left` (`line 9568`) and `Key::Right` (`line 9583`) whenever `-not $searchHasFocus -and $stateContainer.IsTreeMode` and `$gridProcesses.SelectedItem` is non-null. Unlike `Delete` (`line 9598`) and `Return` (`line 9605`), it **never checks `$gridProcesses.IsKeyboardFocusWithin`**.
- **End-User Impact:**
  - When an analyst opens the **Audit Trail & Network Telemetry Console** (`Ctrl+L`), clicks inside `TxtLogConsole` (a read-only `TextBox`), and presses `Left`/`Right` arrow to position the cursor to copy a PID, IP, or error message, the cursor refuses to move — instead, `GridProcesses` silently collapses/expands process nodes in the background!
  - When focus is on the **Services** or **Network Activity** `DataGrid`s (scrolling horizontally or moving between cells), or on `MainTabControl`'s tab headers (`Processes` / `Services` / `Network Activity`), `Left`/`Right` arrows are swallowed whenever any row was previously selected in `GridProcesses`.
- **Recommended Fix:** Change both conditions at `lines 9568` and `9583` to require `-and $gridProcesses.IsKeyboardFocusWithin` (matching `Delete` and `Return` right below them).

---

### CR-25 [Medium — Accessibility] Host Session Tab Strip Is Inaccessible to Keyboard & Screen-Reader Users
- **Locations:** [MainWindow.xaml](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/UI/MainWindow.xaml#L821-L849); [PSRPM.psm1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/PSRPM.psm1#L5712-L5742)
- **Root Cause:** `HostTabsList` is an `ItemsControl` whose `DataTemplate` renders a non-focusable `Border` (`x:Name="TabItemBorder"`), wired solely to `PreviewMouseLeftButtonDown`. Individual host tabs cannot receive `Tab` focus, cannot be activated with `Enter`/`Space`, and expose no `AutomationProperties.Name` or `TabItem` selection semantics to Windows Narrator / NVDA (only `BtnAddHostTab` and `BtnCloseHostTab` are real `Button`s).
- **Recommended Fix:** Set `Focusable="True"`, `FocusVisualStyle`, `AutomationProperties.Name="{Binding ToolTipText}"`, and `KeyDown` (`Enter`/`Space` to select, `Delete`/`MiddleClick` to close) on `TabItemBorder`, or migrate `HostTabsList` to a styled `ListBox` / `TabControl` so arrow keys and UI Automation work natively.

---

### CR-26 [Medium — Ergonomics] `SelectColumnsWindow` Restricts Clicks to `13x13px` Checkbox & Disables Keyboard Navigation
- **Locations:** [SelectColumnsWindow.xaml](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/UI/SelectColumnsWindow.xaml#L141), [SelectColumnsWindow.xaml](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/UI/SelectColumnsWindow.xaml#L152-L156)
- **Root Cause:** `ListBox.ItemContainerStyle` sets `Focusable="False"` (`line 141`), and inside the `DataTemplate`, the `CheckBox` sits alone in `Grid.Column="0"` (`Width="24"`), while the column title and description `StackPanel` sit in `Grid.Column="1"` as plain `TextBlock`s.
- **End-User Impact:** Users naturally click a column's **name** (e.g., `"Command Line"` or `"Process Timeline"`) expecting to toggle it, and nothing happens unless they hit the tiny `13x13px` checkbox square; keyboard users also cannot arrow up/down the list and press `Space` to toggle columns.
- **Recommended Fix:** Remove `Focusable="False"` from `ListBoxItem` (handling `Space` key toggle on `LstAvailableColumns`), and either wrap the `StackPanel` inside `CheckBox.Content` (`HorizontalContentAlignment="Stretch"`) or toggle `$item.IsChecked` on row click.

---

### CR-27 [Low — UX Polish] `ConnectDialog` CLI Jargon, Silent Multi-Host Truncation Under `-NoWait`, & Modal `PropertiesWindow`
- **Locations:** [ConnectDialog.xaml](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/UI/ConnectDialog.xaml#L58), [L88](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/UI/ConnectDialog.xaml#L88); [PSRPM.psm1](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/PSRPM.psm1#L530-L531), [L5468](file:///c:/Users/exh/Desktop/PSRPM/PSRPM/PSRPM.psm1#L5468)
- **Details:**
  1. `ConnectDialog.xaml` labels its radio buttons `"Remote Host via WinRM (-ComputerName)"` and `"Local Host Only (-LocalOnly - Zero WinRM Dependency)"`. Moving CLI parameter names into tooltips keeps the dialog approachable for GUI-first sysadmins.
  2. `Resolve-PSRPMComputerTargets` (`PSRPM.psm1:530-531`) emits `Write-Warning` when `> 10` hosts are passed on the CLI; because `Start-PSRPM` defaults to launching on a background STA runspace (`-NoWait`), `Write-Warning` inside the background runspace is invisible on the user's console unless forwarded to `$writeAuditLog` on startup!
  3. `PropertiesWindow` opens via `.ShowDialog()` (`PSRPM.psm1:5468`), preventing side-by-side comparison of two processes' `Environment`, `DLLs`, or `TCP/IP` tabs (unlike Sysinternals Process Explorer, where multiple modeless Properties windows can stay open simultaneously). Converting `PropertiesWindow` to modeless `.Show()` (keyed by `(TabId, PID)` in a window dictionary once `CR-08` adds `TabId` to `InspectPid`) is a high-value future UX upgrade.

---

## 5. Test Suite Quality, Packaging & Documentation Hygiene (`QA` / `DOC`)

### CR-28 [Medium — QA] Tautological Assertions, Test-Local Reimplementations, & Missing Coverage Gaps
- **Locations:** [Test-PSRPMExtendedQA.ps1](file:///c:/Users/exh/Desktop/PSRPM/Tests/Test-PSRPMExtendedQA.ps1#L673), [L598-L607](file:///c:/Users/exh/Desktop/PSRPM/Tests/Test-PSRPMExtendedQA.ps1#L598-L607), [L1028-L1060](file:///c:/Users/exh/Desktop/PSRPM/Tests/Test-PSRPMExtendedQA.ps1#L1028-L1060); [Test-PSRPMEngine.ps1](file:///c:/Users/exh/Desktop/PSRPM/Tests/Test-PSRPMEngine.ps1#L2941-L2943), [L3257-L3272](file:///c:/Users/exh/Desktop/PSRPM/Tests/Test-PSRPMEngine.ps1#L3257-L3272)
- **Findings:**
  1. **Vacuous Always-True Assertion (`Test-PSRPMExtendedQA.ps1:673`):** Asserts `$sumVm.CoreGraphs[0].History.Count -le 240`. `CpuCoreGraphViewModel` has **no `.History` property** (its ring buffers are `_TotalHistory` and `_KernelHistory` capped at `60`!). Under non-strict mode, `$sumVm.CoreGraphs[0].History.Count` evaluates to `$null`, and `($null -le 240)` evaluates to **`$true`** in PowerShell!
  2. **Test-Local Reimplementations Instead of Production Calls:** `Test-PSRPMExtendedQA.ps1` (`lines 598-607`, `642-653`, `1028-1060`) and `Test-PSRPMEngine.ps1` (`lines 3257-3272`) re-implement tree cycle breaking, filter predicates, and column layout logic inside the test file rather than calling production functions, allowing production regressions without test failures.
  3. **9th XAML (`ProcessLifetimeWindow.xaml`) Omitted from Global XAML Audits:** `Test-PSRPMEngine.ps1:2941-2943` and `Test-PSRPMExtendedQA.ps1:207-216` hardcode an 8-file XAML list (`MainWindow`, `PropertiesWindow`, `ConnectDialog`, `FindHandleWindow`, `HelpWindow`, `SystemInfoWindow`, `SelectColumnsWindow`, `ServiceDetailWindow`), omitting `ProcessLifetimeWindow.xaml` from global `XamlReader::Load` and `IsCancel` safety scans.
  4. **Zero Remote WinRM Mock/Loopback Coverage:** Neither test suite tests the remote `PSSession` poll/reconnect path (`RunspaceEngine.ps1:1776-1830`), which allowed `CR-01` and `CR-09` to ship undetected.

---

### CR-29 [Low — QA Resource Leak] Unclosed `IconRunspace` / `IconPowerShell` Across 8 Engine Test Suites
- **Locations:** [Test-PSRPMEngine.ps1](file:///c:/Users/exh/Desktop/PSRPM/Tests/Test-PSRPMEngine.ps1#L1200-L1203) (and 7 other `Start-PSRPMRunspaceEngine` teardown blocks in Suites `4`, `8`, `9`, `10`, `11`, `12`, `12H`, `12X`)
- **Details:** Only Suite `12O` (`lines 3297-3300`) disposes `IconDrainTimer`, `IconWakeEvent`, `IconPowerShell`, and `IconRunspace`; the other 8 engine test blocks only dispose `$engine.PowerShell` and `$engine.Runspace`, leaking 8 background icon runspaces and wait handles during every `Test-PSRPMEngine.ps1` run. Expose a single `$engine.Dispose` scriptblock on `$engineHandle` in `RunspaceEngine.ps1` so `PSRPM.psm1` and all test suites share identical, leak-free teardown.

---

### CR-30 [Low — Repo & Documentation Hygiene] `1.30 MB` Duplicate Screenshots & Documentation Drift
- **Locations:** [screenshots/](file:///c:/Users/exh/Desktop/PSRPM/screenshots) vs. [docs/screenshots/](file:///c:/Users/exh/Desktop/PSRPM/docs/screenshots); [AGENTS.md](file:///c:/Users/exh/Desktop/PSRPM/AGENTS.md), [ENGINEERING_PLAYBOOK.md](file:///c:/Users/exh/Desktop/PSRPM/docs/ENGINEERING_PLAYBOOK.md), [TELEMETRY_AND_PROTOCOL.md](file:///c:/Users/exh/Desktop/PSRPM/docs/TELEMETRY_AND_PROTOCOL.md), [PRODUCT.md](file:///c:/Users/exh/Desktop/PSRPM/PRODUCT.md), [DESIGN.md](file:///c:/Users/exh/Desktop/PSRPM/DESIGN.md), [README.md](file:///c:/Users/exh/Desktop/PSRPM/README.md)
- **Details:**
  1. **Duplicate Binary Assets (`1,299,839` bytes):** All 13 PNG/GIF files in `screenshots/` have identical SHA-256 hashes to `docs/screenshots/`. `README.md` exclusively references `docs/screenshots/...`; only `tools/Capture-Screenshots.ps1:28-29` still writes to both directories, bloating repository clone and PSGallery package source size (`.gitignore` does not exclude `PSRPM/UI` only—note `Publish-Module -Path ./PSRPM` only ships `./PSRPM`, which is good, while git clones pull `1.3 MB` extra).
  2. **Duplicate Root Script:** Root [Simulate-Workload.ps1](file:///c:/Users/exh/Desktop/PSRPM/Simulate-Workload.ps1) is an older unparameterized copy of [tools/Simulate-Workload.ps1](file:///c:/Users/exh/Desktop/PSRPM/tools/Simulate-Workload.ps1).
  3. **Documentation Drift Checklist:**
     - **History Ring Buffer Capacity:** `AGENTS.md:10, 25`, `ENGINEERING_PLAYBOOK.md:45`, `TELEMETRY_AND_PROTOCOL.md:201` state `240-sample` (`4-min`) ring buffers; `ViewModelClasses.ps1:3108` actually retains `360` samples (`6-min`, selectable `1m / 4m / 6m`).
     - **`sys` Telemetry Array Schema:** `ENGINEERING_PLAYBOOK.md:107` and `TELEMETRY_AND_PROTOCOL.md:40-52` document an `8`-element `sys` array (`sys[0..7]`); `DataCollector.ps1:2356-2377` actually emits a **`33`-element** array (`sys[0..32]`, adding Kernel CPU, per-core arrays, memory breakdown, Disk I/O, Network rates, and ETW status).
     - **System Information Tab Count:** `AGENTS.md:11`, `README.md:50`, `PRODUCT.md:58` say `"4-tab System Information"`; `SystemInfoWindow.xaml` has **5 tabs** (`Summary`, `CPU`, `Memory`, `I/O`, `Network`).
     - **Column Count & Themes:** `DESIGN.md` says `2 themes` (`Light` and `Dark`) and `PRODUCT.md`/`README.md` say `31 selectable columns`; `v1.19.0` ships **6 built-in themes + custom JSON themes** and **32 columns** (including `Process Timeline`), plus the new **Process Lifetime Tree (`Ctrl+Shift+L`)** window.
     - **Stale Artifacts:** `Tests/QA_Report.md` reflects an early `v1.0` run (`2` suites vs. `12+`), and `tools/Test-WinRMInvokerPoC.ps1` uses `Add-Type -TypeDefinition` (violating repo fileless conventions if copied).

---

## 6. Prioritized Remediation Roadmap

### Phase 0 — Immediate Pre-Release Fixes (Before Tagging `v1.19.0`)
1. **Fix `CR-01` (Remote Icon SMB/NTLM Leak):** Gate `$queueProcessIcon` to `$stateContainer.ConnectionState -eq "LocalMode"` and block UNC paths (`\\*`) in `RunspaceEngine.ps1`.
2. **Fix `CR-08` (Multi-Tab Socket Contamination):** Attach `TabId` to all `CommandQueue` commands in `PSRPM.psm1` / `RunspaceEngine.ps1`, and send `SelectTabSession` *before* `RestoreActiveTabFeatureState`.
3. **Fix `CR-11` (`[double]` `FILETIME` Sort Jitter):** Switch `ProcessLifetime.ps1` (`lines 746, 937`) and `RunspaceEngine.ps1:2554` from `[double]` to `[long]` `CreateTime` sort keys with integer PID tie-breaking.
4. **Fix `CR-24` (Arrow-Key Focus Hijack):** Add `-and $gridProcesses.IsKeyboardFocusWithin` to `Key::Left` and `Key::Right` handlers in `PSRPM.psm1:9568, 9583`.
5. **Fix `CR-05` & `CR-07` (Release Tooling Safety):** Guard `publish.yml` branch/outage handling and escape `$` in `tools/Set-ReleaseVersion.ps1` before cutting `v1.19.0`.

### Phase 1 — High-Impact Security, Reliability & Performance
6. **Fix `CR-09` (Async WinRM Reconnect):** Move remote auto-reconnect onto `$pendingConnects` *after* `NextReconnectTicks` elapses so coordinator commands never freeze for `8-11s`.
7. **Fix `CR-02` (`>4 KB` / `>=32 KB` Command Lines):** Mask `UNICODE_STRING.Length` with `-band 0xFFFF` everywhere and support up to `64 KB` `ProcessCommandLineInformation` buffers.
8. **Fix `CR-03` & `CR-04` (`CloseHandle` Object Check & Self-Stopping ETW Ceiling):** Validate object type/name on `$hProbe` before `DUPLICATE_CLOSE_SOURCE`, and add a self-tripping event ceiling inside `EtwNetConsumerV1.OnEventRecord`.
9. **Fix `CR-10` (PS7 Guardrail):** Move the `PSEdition -ne 'Desktop'` + `ServerRemoteHost` check above dot-sourcing in `PSRPM.psm1` and fix `#Requires -Version 5.1`.
10. **Fix `CR-17`, `CR-18`, `CR-19`, `CR-20`, `CR-21` (Local & Remote Performance):** Convert `ProcessHoverToolTip` to a lazy `OnOpened` `ToolTip` subclass, skip JSON round-trips in `-LocalOnly` mode, drop unused sparkline string formatting, and move `AllSockets` off the poll thread.

### Phase 2 — UX Accessibility, QA Hardening & Repo Hygiene
11. **Fix `CR-23`, `CR-25`, `CR-26`, `CR-27` (UX & Accessibility):** Theme Services `Status` badges with WCAG AA contrast + selection triggers, make Host Tabs keyboard-focusable, make full rows clickable/focusable in `SelectColumnsWindow`, and sanitize `SaveFileDialog` filenames (`CR-15`) + CSV formulas (`CR-06`).
12. **Fix `CR-12`, `CR-13`, `CR-14`, `CR-28`, `CR-29`, `CR-30` (Hardening & Hygiene):** Add watchdog timeout thread for `File` handle queries, fix `GetFrozenBrush` fallback type, add `ProcessLifetimeWindow.xaml` and remote-mock reconnect tests to QA suites, centralize `$engineHandle.Dispose`, remove duplicate `screenshots/`, and synchronize architecture docs with `v1.19.0`.
