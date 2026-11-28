<p align="center">
  <img src="PSRPM/Assets/psrpm_256.png" alt="PSRPM Logo" width="112" height="112" />
</p>

<h1 align="center">PSRPM — PowerShell Remote Process Manager</h1>

<p align="center">
  <strong>Process Explorer, TCPView, Services &amp; Process Lifetime Forensics over a single WinRM <code>PSSession</code> — zero remote agents, zero files on disk, and <code>&lt; 0.25%</code> remote CPU.</strong>
</p>

<p align="center">
  <a href="CHANGELOG.md"><img src="https://img.shields.io/badge/version-2.0.0-0284c7.svg" alt="Version: 2.0.0" /></a>
  <a href="PSRPM/PSRPM.psd1"><img src="https://img.shields.io/badge/PowerShell-5.1%20Desktop-5391FE.svg" alt="Windows PowerShell 5.1" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-green.svg" alt="License: MIT" /></a>
</p>

---

Built natively for **Windows PowerShell 5.1 (`Desktop` edition)** with WPF and pure in-memory `.NET Reflection.Emit`, PSRPM gives Windows administrators, SREs, and incident responders a fast, high-density process and service diagnostics console—both **locally** (zero-argument default, no WinRM or admin required) and across **remote Windows servers** (`-ComputerName`, up to 10 hosts in one window).

![PSRPM Main Window — Hierarchical Process Tree, Semantic Highlighting, and Live Telemetry Sparklines](docs/screenshots/01_process_tree_light.png)
*Clean Light theme showing the DPI-snapped Process Tree-Grid, Multi-Host Tabbed Session Bar, toolbar CPU/Commit/RAM/Disk/Net sparklines, and live semantic filters. Browse all 13 captures in the **[Screenshot Tour](docs/screenshots/README.md)**.*

---

## 10-Second Quickstart

```powershell
git clone https://github.com/exh555/psrpm.git
cd psrpm
Import-Module .\PSRPM\PSRPM.psd1 -Force

# 1. Local execution (zero-argument default — non-blocking background STA launch, no WinRM/admin required)
Start-PSRPM

# 2. Remote monitoring over a persistent WinRM PSSession (alias: psrpm)
psrpm -ComputerName "SRV-PROD-01" -Credential (Get-Credential)

# 3. Open multiple servers in one window (first connects immediately; additional tabs connect lazily on click)
psrpm -ComputerName "SRV-PROD-01", "SRV-DB-02", "SRV-APP-03" -UseSSL

# 4. Launch in Tokyo Night theme and block the calling terminal until the window closes
psrpm -ComputerName "SRV-PROD-01" -Theme TokyoNight -Wait
```

> **Prerequisites**: Windows desktop session (WPF) running Windows PowerShell 5.1 (`Desktop` edition) — targeted because PowerShell 5.1 is preinstalled on every Windows 10/11 and Windows Server endpoint with zero extra runtime deployment. Remote monitoring uses standard WinRM ports `5985` (HTTP) or `5986` (HTTPS).

---

## Why PSRPM?

Remote Windows triage usually forces an awkward compromise between heavy monitoring agents, slow WMI polling, and fragmented CLI one-liners:

- **Firewall & Change-Control Friction**: Pushing Sysinternals binaries over SMB (`C$`) or opening legacy RPC/DCOM ports (`135` / `445`) violates network segmentation, and installing agents isn't viable during live incidents. WinRM (`5985` / `5986`) is already open and audited in most Windows environments.
- **WMI Observer Effect & Hung-Window Stalls**: Polling `Get-CimInstance Win32_Process` and `GetOwner()` drives `WmiPrvSE.exe` to `12% - 25%` CPU and `~280 - 450 KB/s` of wire traffic, while `.NET`'s `$proc.Responding` calls synchronous `user32!SendMessageTimeout` (`5,000 ms` per hung window).
- **Inline C# Compiler Noise**: Scripts using `Add-Type -TypeDefinition` spawn `csc.exe` inside remote `wsmprovhost.exe` hosts, write temporary `.cs`/`.dll` files to `%TEMP%`, add cold-start lag, and trip compiler-from-WinRM EDR alerts.
- **Lost Ephemeral Context**: Short-lived child spawns (`cmd.exe`, `powershell.exe`, `msbuild.exe`, `whoami.exe`) vanish between manual snapshots, leaving responders guessing which parent launched them and with what arguments.

**PSRPM solves all four at once** by running `ntdll!NtQuerySystemInformation`, native Service/IP Helper APIs, and opt-in Kernel ETW entirely in memory via `.NET Reflection.Emit` over your existing WinRM session—at **`< 0.25%` remote CPU** and **`~1.1 - 1.8 KB/s`** steady-state wire traffic.

| Metric / Capability | Standard Task Manager | PowerShell (`Get-CimInstance` / `.NET Process`) | Sysinternals over SMB / RPC | **PSRPM (`v2.0.0`)** |
| :--- | :--- | :--- | :--- | :--- |
| **Remote Collector Engine** | N/A (Local UI) | WMI / DCOM RPC (`WmiPrvSE.exe`) | Remote binary + service / RPC | **Single `ntdll!NtQuerySystemInformation(5)` syscall** |
| **Remote CPU Overhead** | N/A | `12% - 25%` RPC spikes | Low once running | **`< 0.25%` CPU (`2 - 10 ms` per tick)** |
| **Steady-State Wire Traffic** | N/A | `~280 - 450 KB/s` | Heavy RPC payloads | **`~1.1 - 1.8 KB/s` differential GZIP JSON** |
| **Remote Disk Footprint** | None | None | Drops service / agent binaries | **Zero remote install; `0 csc.exe`, `0` temp `.dll`/`.cs`** |
| **Hung-Window UI Freeze Risk** | Occasional UI stall | `$p.Responding` blocks `5,000 ms` per window | Local | **Immune** (reads kernel `WaitReason` directly) |
| **Historical Process Lineage** | None | Manual event-log correlation | ProcMon boot/live trace | **Built-in Process Lifetime Tree (`Ctrl+Shift+L`)** |
| **Multi-Host Operations** | 1 machine per window | Scripted loops | Separate windows | **Single-window Host Tabs (`0 KB/s` idle standby)** |

---

## What's New in v2.0

PSRPM `v2.0.0` is a major milestone turning PSRPM from a fast remote process viewer into a complete single-window Windows triage, forensics, and administration console:

- **Process Lifetime Tree (`Ctrl+Shift+L`) & Opt-In Process Timeline Column**: Reconstruct historical parent-child lineage across both running and exited processes (up to `10,000` records per host tab) with proportional Gantt lifetime bars, **Focus Subtree** rescaling, a ProcMon-style forensic detail strip, and CSV/JSON export—plus an opt-in inline `Process Timeline` column in the main grid.
- **Full Service Administration**: Quick filter chips (`Stopped Auto (N)`, `Pending`), **Change Startup Type** (`Automatic`, `Automatic (Delayed)`, `Manual`, `Disabled`), lazy-loaded **Failure Recovery** configuration, and **Kill Hung Service Process...** with co-hosted `svchost.exe` blast-radius warnings.
- **Process Throttling & Resource Control**: Interactive **CPU Affinity** picker (`All`, `First Half`, `Second Half`, `Even`, `Odd`, live hex mask), **I/O Priority** (`Normal`, `Low`, `Very Low`), and **Trim Working Set**—all supporting multi-select batch dispatch.
- **Modeless Memory Dump Manager**: Create restricted-ACL Minidumps or Full Memory Dumps on remote hosts, copy Admin UNC paths, or stream-download directly over an isolated background WinRM `PSSession` (`192 KB` GZIP chunks) with end-to-end **SHA-256 verification** and optional delete-after-verify.
- **Multi-Host Fleet Productivity**: Non-secret **Recent Hosts** & **Saved Host Groups** (`hosts.json`, zero credentials on disk), async **WinRM Preflight Diagnostics** with one-click fix commands, **One-Shot Fleet Check (`Ctrl+F5`)** across warm tabs without breaking `0 KB/s` standby, and **Open PowerShell Console (`Ctrl+Shift+P`)** (`Enter-PSSession`).
- **One-Click Triage Summary (`Ctrl+Alt+C`), Advanced Search & Per-Process Disk I/O**: Copy a ticket-ready Markdown host report from local memory (`0` WinRM calls); filter with `AND`, `a|b` `OR`, `!term` exclusions, and scoped prefixes (`user:`, `pid:`, `svc:`, `cmd:`, `path:`, etc.); and track zero-WMI per-process `I/O Total`, `Tree I/O`, `I/O Read`, `I/O Write`, and `Page Faults/s`.
- **DPI-Snapped Filled Tree Geometry, Off-Thread Icons & New Brand Identity**: 1-physical-pixel bitmask-cached `StreamGeometry` tree lines, whole-pixel typography (`24 px` Standard / `16 px` Compact & Mini), `200%` zoom `Ideal` text clarity, background icon extraction (`0 ms` UI-thread stalls), and the new PSRPM hierarchy logo.

---

## Core Capabilities

### 1. Process Lifetime Tree (`Ctrl+Shift+L`) & Inline Process Timeline
Track ephemeral child processes and build/deployment chains without leaving your WinRM session:
- **Live + Exited Parent-Child Lineage**: Each host tab maintains a poll-derived `ProcessLifetimeStore` (`10,000`-record FIFO cap with `Dead`, `PidReuse`, and `ResyncPruned` exit tracking plus gap detection synced to your polling interval).
- **Proportional Gantt Bars & Subtree Focus**: Visually distinguishes **Running** (green), **Exited** (slate), **Short `<5s` / Approx** (amber hatched), and **Pre-capture** (left-edge fade). Double-click any process (or click **Focus Subtree**) to isolate its entire branch and rescale the timeline window; press **`Esc`** to restore **Show All**.
- **ProcMon-Style Forensic Strip & Exports**: Selecting any live or exited row preserves its full `CommandLine`, `Image Path`, `HostedServices`, `Peak CPU`, and `Peak Private Bytes`. Jump straight to live rows with **Select in Main Grid** or **Properties...**, or export the full timeline to **CSV** or **JSON**.
- **Opt-In `Process Timeline` Column**: Enable `Process Timeline` in **Select Process Columns** to render zero-layout, Render-only `ScaleTransform` lifetime bars directly next to `Process` in the main grid (host-clock `"timelineNow"` synchronized, `0 ms` overhead when hidden).

![Process Lifetime Tree and Forensic Timeline](docs/screenshots/13_process_lifetime_tree_light.png)

---

### 2. Process Explorer Tree-Grid, 38-Column Catalog & Baseline Diffs (`Ctrl+B`)
- **Pixel-Snapped Vector Hierarchy**: 1-physical-pixel filled tree connectors (`|`, `+-`, `\-`) synced to monitor DPI and in-app UI zoom (`75%`–`200%`). Clicking the `Process` column cycles 4 ways (`Tree Newest First` -> `Tree Classic Oldest First` -> `Flat Asc` -> `Flat Desc`); clicking metric headers switches to **Flat View** for global ranking (`Ctrl+T` returns to Tree View).
- **Advanced Ancestor-Preserving Live Filter (`Ctrl+F` / `Esc`)**: Supports space-separated `AND`, `a|b` `OR`, `!term` exclusion, and scoped fields (`user:`, `pid:`, `session:`, `svc:`, `cat:`, `name:`, `path:`, `cmd:`, `status:`, `start:`, `state:`, `proto:`) with `120 ms` debouncing (`0 ms` clear) while keeping parent ancestry chains visible, plus right-click quick filters (`Filter to User`, `Filter to Session`, `Exclude Process`).
- **Per-Process Disk I/O & Page Faults/s**: Continuously collects zero-WMI `I/O Total`, `Tree I/O`, `I/O Read`, `I/O Write`, and `Page Faults/s` deltas from `NtQuerySystemInformation(5)` (one-click `Disk I/O` preset in **Select Columns**, plus System Information I/O graph top-process hover attribution).
- **Semantic Row Coloring & Display Density**: Color-codes **New** (1-tick green flash), **Exiting** (1-tick crimson flash), **Suspended**, **High CPU (`> 50%`)**, **Packaged / WebView2**, **Service Process**, **Own / User**, and **System**. Switch live between **Standard** (`24 px` rows), **Compact Density** (`Ctrl+Shift+C`, `16 px` rows), and **Mini Monitor** (`Ctrl+Shift+M`, chromeless always-on-top HUD widget).
- **38-Column Catalog & Persisted Preferences**: Search, toggle, and reorder 38 columns across `Identity`, `Performance`, `Image`, and `Network ETW` groups, or apply one-click presets (`Default (10)`, `Process Explorer`, `Disk I/O`, `Forensic / Security`). Preferences persist cleanly to `%LOCALAPPDATA%\PSRPM\preferences.json`.
- **Baseline Snapshots (`Ctrl+B`), Triage Summary (`Ctrl+Alt+C`) & Batch Resource Control**: Capture `CPU`, `Private Bytes`, `Working Set`, and `Handles` with `PID` + `CreateTime` PID-reuse protection for delta/peak columns; press **`Ctrl+Alt+C`** for a ticket-ready Markdown report; or multi-select rows for **Suspend/Resume**, **Priority**, **CPU Affinity**, **I/O Priority**, **Trim Working Set**, **Kill Process**, and **Two-Phase Atomic `KillTree`** (suspends parent-to-child via `ntdll!NtSuspendProcess`, re-validates `CreationTime` + `ImageName`, then terminates bottom-up).

![Ancestor-Preserving Search Filter](docs/screenshots/02_ancestor_search_filter.png)

---

### 3. TCPView-Style Network Activity & Opt-In Kernel ETW (`Ctrl+Shift+N`)
PSRPM pairs an on-demand TCPView-style socket viewer with an optional zero-cost-when-off kernel network ETW stream inside the **Network Activity** tab:
- **Active Sockets (`AllSockets`)**: Queries host-wide IPv4 and IPv6 TCP/UDP endpoints via `iphlpapi!GetExtendedTcpTable` / `GetExtendedUdpTable` with `OWNER_MODULE` attribution and per-connection EStats (`Sent/Recv Packets` and `Sent/Recv Bytes`). Includes quick filter chips (`TCP v4/v6`, `UDP v4/v6`, `Established`, `Listening`, `Syn Sent`, `Time/Close Wait`), bottom summary counts, `Auto (2s)` refresh, CSV export, jump-to-tree, and **Close Conn** (`iphlpapi!SetTcpEntry`, Administrator required).
- **Opt-In Per-Process Kernel Network ETW (`Ctrl+Shift+N`)**: Disabled by default (`0%` overhead when off). When enabled, a pure-IL (`Reflection.Emit`) ETW consumer attaches to classic `TcpIpGuid`/`UdpIpGuid` or `Microsoft-Windows-Kernel-Network`, maintains lock-free double-buffered slot recycling (`DrainAndReset`), enforces a `25k/50k` events/sec circuit breaker, populates 4 process-grid columns (`Network`, `Tree Net`, `Net Recv`, `Net Send`) with 3-tier subtree rollup, and streams `Recv`/`Send` bursts into **ETW Activity Stream** (buffering up to `2,000` off-tab events). Non-admin Tier-1 sessions degrade gracefully with a non-blocking banner.

![TCPView-Style Network Activity and Opt-In Kernel ETW](docs/screenshots/12_network_activity_sockets_etw_light.png)

---

### 4. Deep Process, Handle, Memory Dump & Windows Service Forensics
- **7-Tab Process Properties Inspector (`Enter` / Double-Click)**:
  - **Instant Core Mode (`~12 - 25 ms`, `~1.5 - 2.5 KB`)**: Opens immediately with **Image** (PE Linker Build Timestamp, File Version, Path, Command Line, remote PEB `CurrentDirectory`, Autostart location, on-demand Authenticode **Verify**), **Performance** (CPU times, Cycles, Total/GDI/USER handles, Kernel pools, I/O counters, Process Ancestry Tree), **TCP/IP**, **Services**, and remote PEB **Environment** variables.
  - **Lazy Tab-Activated `DLLs` & `Handles`**: Enumerates loaded modules (`psapi!EnumProcessModulesEx`, path-cached) and kernel handles (`ntdll!NtQueryInformationProcess(51)`) only when you click their tabs.

| Image & Security Metadata | Performance & Ancestry Tree | Lazy-Loaded DLL Modules |
| :---: | :---: | :---: |
| ![Process Properties — Image](docs/screenshots/05_process_properties_image.png) | ![Process Properties — Performance](docs/screenshots/06_process_properties_performance.png) | ![Process Properties — DLLs](docs/screenshots/07_process_properties_modules.png) |

- **Deadlock-Free Global Handle / DLL Search (`Ctrl+Shift+F`)**: Searches loaded DLL paths and open kernel handles across processes. `"File"` handles are gated on non-`SYNCHRONIZE`-only masks, checked with `GetFileType -eq 1` (`FILE_TYPE_DISK`) inside a `50 ms` watchdog, and resolved via `GetFinalPathNameByHandleW`—finding locked disk files/folders without ever touching synchronous named pipes (`msedgewebview2.exe` Mojo IPC). Supports individual `CloseHandle` via `DuplicateHandle`.
- **Full Windows Services Manager (`Services` Tab)**: Manage services (`Start`, `Stop`, `Restart`, **Change Startup Type** including `Auto (Delayed)`, **Kill Hung Service Process...** with co-hosted `svchost.exe` blast-radius warning, `Select Process in Tree`, and quick filter chips including **`Stopped Auto (N)`** and **`Pending`**). Open **Properties & Dependencies** to trace two-way dependencies and configure lazy-loaded **Failure Recovery** rules.

| Services Manager | Service Details & Two-Way Dependencies |
| :---: | :---: |
| ![Services Manager Tab](docs/screenshots/10_services_manager_light.png) | ![Service Details & Dependencies Inspector](docs/screenshots/11_service_dependencies_inspector.png) |

- **Restricted-ACL Memory Dumps & Modeless Dump Manager (`Process -> Memory Dump -> Manage / Download Dumps...`)**: Creates on-demand Minidumps and Full Memory Dumps in `%SystemRoot%\Temp\PSRPM_Dumps` (or `%LOCALAPPDATA%\PSRPM\Dumps`) with restricted DACLs (`SYSTEM`, `Administrators`, operator). Browse dumps, copy Admin UNC paths, stream-download over an isolated background WinRM `PSSession` (`192 KB` GZIP chunks + end-to-end SHA-256 verification + optional delete-after-verify), or clean up remote dumps without stalling live telemetry.

---

### 5. 5-Tab System Information (`Ctrl+I`), 6 Themes (`Ctrl+D`) & Multi-Host Tabs
- **Live 5-Tab System Information (`Ctrl+I` or Double-Click Mini-Graphs)**: Replicates Process Explorer's **Summary** (hardware/storage inventory + 2x2 graphs with double-click tab jump), **CPU** (Total vs. Kernel curves, Context Switch / Interrupt / System Call deltas, optional **Show one graph per CPU** per-core grid), **Memory** (Commit Charge, Physical RAM, Paged/Nonpaged Kernel Pools, Paging deltas), **I/O**, and **Network** — with interactive crosshair hover tooltips showing timestamped top-process attribution across the **360-sample (6-minute)** stepped ring buffer.

| System Information Summary | System Information CPU & Kernel Telemetry |
| :---: | :---: |
| ![System Information Dashboard](docs/screenshots/03_system_information_dashboard.png) | ![System Information CPU Tab](docs/screenshots/04_system_information_cpu.png) |

- **6 Synchronized Themes + Custom JSON Palettes (`Ctrl+D` / `-Theme` / `Options -> Theme`)**: Switch live across **Clean Light**, **Precision Dark**, **Tokyo Night**, **Tokyo Night Light**, **Classic**, and **High-Contrast** powered by a cached `PSRPMThemeRegistry` (`DynamicResource` swapping across MainWindow and all 10 child windows), plus `tools/Theme-Sandbox.ps1` for authoring and WCAG-auditing custom JSON themes.
- **Multi-Host Tabs, Saved Host Groups, Fleet Check (`Ctrl+F5`) & PowerShell Console (`Ctrl+Shift+P`)**: Connect to multiple remote hosts and `-LocalOnly` in parallel tabs with non-secret Recent Host history and Saved Host Groups (`%LOCALAPPDATA%\PSRPM\hosts.json`, zero credentials saved) plus on-demand async **WinRM Preflight Diagnostics** on connection failures. Active tab switches swap isolated state caches in `< 5 ms`; standby host tabs pause polling to consume **`0 KB/s` network bandwidth and `0%` remote CPU**. Press **`Ctrl+F5`** for a one-shot lightweight CPU/RAM/Process snapshot across all warm tabs without breaking `0 KB/s` standby, or **`Ctrl+Shift+P`** to launch an external interactive `Enter-PSSession` console.

![Connect to Target System Dialog](docs/screenshots/09_connect_remote_winrm.png)

---

### 6. Audit & Network Telemetry Console (`Ctrl+L`) & Automated Verification
- **Live Audit & Telemetry Console (`Ctrl+L`)**: Docked, resizable monospace console streaming real-time transport RTT, payload GZIP compression ratio, wire throughput (`KB/s`), cumulative RX bytes, sequence delta counts, and structured lifecycle events (`[INIT]`, `[SYNC]`, `[TELEM]`, `[PROC+]`, `[PROC-]`, `[INSPECT]`, `[ACTION]`, `[SERVICE]`), backed by a rolling text buffer capped at `72,000` characters (trimming back to `48,000`).
- **Automated Quality & Regression Harness**: Continuously validated via [`Tests/Test-PSRPMEngine.ps1`](Tests/Test-PSRPMEngine.ps1) (12 core engine, fileless audit, delta benchmark, ETW, lifetime tree, service/process control, dump streaming, PID-reuse, fault-injection, and 6-theme parity suites), [`Tests/Test-PSRPMExtendedQA.ps1`](Tests/Test-PSRPMExtendedQA.ps1) (44/44 checks in [`Tests/QA_Report.md`](Tests/QA_Report.md)), and [`Tests/Test-ReleaseReadiness.ps1`](Tests/Test-ReleaseReadiness.ps1).

![Audit Trail & Network Telemetry Console](docs/screenshots/08_live_telemetry_audit_console.png)

---

## Architecture & Engineering Invariants

```mermaid
flowchart LR
    subgraph Local["Local Workstation (STA Runspace)"]
        UI["WPF MainWindow & 10 Child Windows<br/>6-Theme Cached DynamicResource Registry"]
        RE["RunspaceEngine.ps1<br/>Async Poll + Atomic ReplaceOrder Reconciler"]
        RB["Bounded Memory (&lt; 25 KB Metrics/Host)<br/>360 SysInfo | 30 Sparkline | 10k Lifetime FIFO | 2k ETW"]
        UI <-->|"Dirty-Checked INotifyPropertyChanged"| RE
        RE --> RB
    end

    RE <-->|"Single WinRM PSSession (5985 / 5986)<br/>Differential UTF-8 JSON (GZIP >= 256 B)"| DC

    subgraph Remote["Remote Target (wsmprovhost.exe, 100% Fileless Reflection.Emit)"]
        DC["DataCollector.ps1<br/>NtQuerySystemInformation(5/2/8) + Native SCM<br/>One-Time Meta + Changed Deltas"]
        ETW["Opt-In Pure-IL ETW Consumer<br/>TcpIp / UdpIp / Kernel-Network"]
        DI["DeepInspector.ps1<br/>Lazy Core / Modules / Handles / AllSockets"]
        PA["ProcessActions.ps1<br/>PID+CreateTime Guarded Actions / Dumps / Service Recovery"]
    end
```

1. **Zero Per-Tick Unmanaged Heap Churn**: Pre-allocates reusable unmanaged buffers at session initialization (`512 KB` for Class 5 process enumeration, `256 KB` for service enumeration, and an `8 KB` scratch buffer scaling dynamically up to `CoreCount * 48` / `128 KB` max for Class 8) and resets pointers cleanly via `try/finally`.
2. **Synchronous Dead-Process Eviction & Smart Compression**: Terminated processes are pruned from remote collector caches every tick (`"dead":[...]`), static strings (`Path`, `CommandLine`, `Description`, `CompanyName`, `User`, `Architecture`) transmit once per spawn, and small deltas `< 256` bytes bypass GZIP while larger payloads use in-memory `GZIP:` streaming (local mode bypasses GZIP entirely).
3. **In-Place UI Reconciliation & Closed-Modal Silence**: Live `ObservableCollection` grids never call `.Clear()` (using `PSRPMProcessCollection.ReplaceOrder` + minimum-move LIS reconciliation); scroll offsets, multi-selection, and tree expansion states persist cleanly across ticks, and System Information `<Path>` geometry is only generated while the modal is open.
4. **Hardened Against Real-World Windows Pitfalls**: Unsigned 32-bit kernel counters use `([long]ReadInt32 -band 0xFFFFFFFFL)` instead of `[uint32]` casts; `x86`/`x64` P/Invoke structures parameterize `[IntPtr]::Size`; all `.ps1`/`.psm1` files are strictly 7-bit ASCII for Windows PowerShell 5.1 Windows-1252 parser safety.

Deep technical specifications live in **[`docs/TELEMETRY_AND_PROTOCOL.md`](docs/TELEMETRY_AND_PROTOCOL.md)**, **[`DESIGN.md`](DESIGN.md)**, and **[`docs/ENGINEERING_PLAYBOOK.md`](docs/ENGINEERING_PLAYBOOK.md)**.

---

## Command Reference (`Start-PSRPM` / `Start-RemoteProcessManager` / `psrpm`)

```powershell
# Launch locally by default (zero WinRM or Admin prerequisites)
Start-PSRPM

# Monitor a remote server over HTTPS on port 5986 with alternate credentials
psrpm -ComputerName "10.20.30.40" -Credential (Get-Credential) -Port 5986 -UseSSL

# Open a fleet of servers in one tabbed window (first connects; others connect lazily on click)
psrpm -ComputerName "SRV-WEB-01", "SRV-API-02", "SRV-DB-03" -UseSSL

# High-frequency local troubleshooting pinned on top of other windows
Start-PSRPM -LocalOnly -RefreshIntervalMs 500 -AlwaysOnTop -Theme Dark
```

| Parameter | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `-ComputerName` | `String[]` | Local Mode | One or more target hostnames or IPs for WinRM remoting (positional `0`, up to 10 targets). Omitting `-ComputerName`/`-Credential`/`-Port`/`-UseSSL` runs in Local-Only Mode automatically. |
| `-Credential` | `PSCredential` | Current User | Alternate domain/local credentials for authenticating the `PSSession`. |
| `-Port` | `Int32` | `5985` / `5986` | Custom WinRM TCP port (`0` resolves default HTTP/HTTPS port). |
| `-UseSSL` | `Switch` | `$false` | Connect using HTTPS WinRM transport. |
| `-RefreshIntervalMs` | `Int32` | `1000` | Polling interval in milliseconds (`250` to `60000`). |
| `-LocalOnly` (`-Local`) | `Switch` | Auto when zero-arg | Force execution directly in the local PowerShell process without WinRM or admin rights. |
| `-Wait` | `Switch` | `$false` | Block the calling PowerShell terminal synchronously until the PSRPM window closes (default launches asynchronously in a background STA runspace). |
| `-NoWait` (`-Background`) | `Switch` | Legacy alias | Retained for backwards compatibility (background non-blocking launch is now active by default whenever `-Wait` is omitted). |
| `-Theme` | `String` | `"Light"` | Initial theme: `Light`, `Dark`, `TokyoNight`, `TokyoNightLight`, `Classic`, or `HighContrast`. |
| `-Dark` | `Switch` | `$false` | Shortcut switch to launch with the dark theme. |
| `-AlwaysOnTop` (`-Topmost`) | `Switch` | `$false` | Pin PSRPM above standard desktop windows. |
| `-IconPath` | `String` | Bundled Icon | Optional custom `.ico`/image path for window branding. |
| `-Defaults` (`-Default`, `-NoConfig`, `-NoPreferences`) | `Switch` | `$false` | Temporarily skip loading saved preferences from `%LOCALAPPDATA%\PSRPM\preferences.json` and start with built-in factory defaults (saved config on disk is left untouched). |

### Connecting to Workgroup / Non-Domain Hosts (`TrustedHosts`)
When targeting a non-domain machine or IP address over HTTP WinRM:
```powershell
# Run once in an elevated PowerShell console on your local workstation:
Set-Item WSMan:\localhost\Client\TrustedHosts -Value "10.20.30.45" -Concatenate -Force

# Connect with explicit credentials:
psrpm -ComputerName "10.20.30.45" -Credential (Get-Credential)
```

---

## Keyboard Shortcuts

| Category | Shortcut | Action |
| :--- | :--- | :--- |
| **View & Navigation** | `Ctrl+T` | Toggle hierarchical **Tree View** / **Flat View** |
| | `Ctrl+F` / `Esc` | Focus search filter (`Processes`, `Services`, or `Network Activity` tab) / clear and return focus |
| | `Left` / `Right Arrow` | Collapse/jump to parent or expand/jump to first child in Tree View |
| | `Ctrl+I` | Open 5-Tab **System Information** window (`Summary`, `CPU`, `Memory`, `I/O`, `Network`) |
| | `Ctrl+Shift+L` | Open modeless **Process Lifetime Tree** window (live & exited history, Focus Subtree, exports) |
| | `Ctrl+L` | Toggle bottom **Audit Trail & Network Telemetry Console** |
| | `Ctrl+Shift+N` | Toggle opt-in **Per-Process Kernel Network Monitoring (ETW)** |
| | `Ctrl+D` | Cycle themes (`Clean Light`, `Dark Mode`, `Tokyo Night`, `Tokyo Night Light`, `Classic`, `High-Contrast`) |
| | `Ctrl+Shift+C` / `Ctrl+Shift+M` | Toggle **Compact Density** (`16 px` rows) / **Mini Monitor** (chromeless always-on-top widget) |
| | `Ctrl++` / `Ctrl+-` / `Ctrl+0` | Scale UI zoom (`75%`–`200%`) or reset to `100%` |
| | `Ctrl+Shift+T` | Toggle **Always On Top** window pinning |
| **Process Operations** | `Enter` / `Double-Click` | Open 7-Tab **Process Properties Inspector** (or Service Inspector / Network Process Properties) |
| | `Ctrl / Shift+Click` | Multi-select or range-select processes for batch operations |
| | `Del` / `Shift+Del` | **Kill Process** / two-phase atomic **Kill Process Tree** (`CreationTime` guarded) |
| | `Ctrl+C` | Copy selected row details (or Handle/Object Path in `Handles` / `Find Handle` views) |
| | `Ctrl+Shift+F` | Open global **Find Handle or DLL Substring** window |
| | `Ctrl+B` | Capture / update **Process Baseline Snapshot** for delta comparisons |
| | `Ctrl+Alt+C` | Copy ticket-ready **Markdown Triage Summary** to clipboard (`0` WinRM roundtrips) |
| | `Space` / `F5` | Pause/resume telemetry polling (when grid/toolbar has focus) / trigger immediate refresh |
| **Multi-Host & App** | `Ctrl+K` / `Ctrl+Shift+K` | Connect/Switch active host target (Recent/Saved Groups/Diagnostics) / open new Host Tab |
| | `Ctrl+F5` | One-shot **Fleet Check** across all warm host tabs (preserves `0 KB/s` standby) |
| | `Ctrl+Shift+P` | Open external interactive **PowerShell Console** (`Enter-PSSession`) for the active host |
| | `Ctrl+Tab` / `Ctrl+Shift+Tab` | Cycle forward / backward across open Host Tabs (`< 5 ms` swap) |
| | `Ctrl+W` | Close current Host Tab |
| | `Ctrl+S` / `F1` / `Alt+F4` | Export process snapshot CSV / open Help & Diagnostics / clean exit |

---

## Security, RBAC & Fileless Transparency

PSRPM adheres to standard Windows WinRM security boundaries and a strict **2-Tier Least-Privilege Model**:

| Access Tier | Required Privileges | Capabilities & Access Control Behavior |
| :--- | :--- | :--- |
| **Tier 1: Read-Only Monitoring** | Standard User in `Remote Management Users` (no Local Admin required) | Real-time CPU, RAM, Disk I/O, Network graphs, Active Sockets, process tree, Process Lifetime Tree, Windows Services list, and DLL/PEB details for owned processes. Protected/non-owned processes report `[Access Denied / Protected]` cleanly without stalling. |
| **Tier 2: Administrative Control** | Local Administrator / `SeDebugPrivilege` | `KillProcess`, `KillTree`, `Suspend`/`Resume`, `SetPriority`, `SetAffinity`, `SetIoPriority`, `TrimWorkingSet`, `CloseHandle`, `CloseTcpConnection` (`SetTcpEntry`), Net ETW kernel session, Service Startup/Recovery/Control, and `CreateDump` / Dump Manager. Mutating actions validate `PID` + `CreationTime` + `ImageName` before execution; memory dumps enforce non-inherited owner/admin ACLs. |

- **100% Fileless Architecture**: PSRPM contains **zero** `Add-Type -TypeDefinition` / `MemberDefinition` calls, never invokes `csc.exe`, and drops zero `.cs` or `.dll` artifacts to `%TEMP%` on either workstation or target.
- **EDR & Endpoint Transparency**: Executing filelessly avoids temporary compiler disk churn and `csc.exe` heuristics, while **all Win32 and NTAPI calls remain natively observable** to Windows Event Tracing (ETW), Sysmon, and enterprise EDR telemetry. Credentials passed via `-Credential` stay in memory inside the local PowerShell runspace and are never written to disk.

### Verification Suite
Run the full automated verification harness before committing or deploying:
```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Tests\Test-PSRPMEngine.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .\Tests\Test-PSRPMExtendedQA.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .\Tests\Test-ReleaseReadiness.ps1
```

---

## Repository Layout & Documentation

- **[`PSRPM/`](PSRPM/)** — PowerShell module (`PSRPM.psd1`, `PSRPM.psm1`), private engines (`DataCollector.ps1`, `DeepInspector.ps1`, `ProcessActions.ps1`, `ProcessLifetime.ps1`, `RunspaceEngine.ps1`, `ViewModelClasses.ps1`), 11 WPF XAML windows (`UI/*.xaml`), and `Assets/`.
- **[`Tests/`](Tests/)** — 12-suite engine verification (`Test-PSRPMEngine.ps1`), 44-check extended QA (`Test-PSRPMExtendedQA.ps1`, `QA_Report.md`), GZIP benchmark (`Test-GzipPerformance.ps1`), and release readiness checker (`Test-ReleaseReadiness.ps1`).
- **[`docs/`](docs/)** — **[Comprehensive Operator User Guide](docs/USER_GUIDE.md)**, **[Telemetry & Wire Protocol](docs/TELEMETRY_AND_PROTOCOL.md)**, **[Engineering Playbook](docs/ENGINEERING_PLAYBOOK.md)**, **[Visual Design System](DESIGN.md)**, **[Product Spec](PRODUCT.md)**, and **[Screenshot Tour](docs/screenshots/README.md)**.
- **[`tools/`](tools/)** — Screenshot automation (`Capture-Screenshots.ps1`), theme sandbox (`Theme-Sandbox.ps1`, sample JSON palettes), workload simulator (`Simulate-Workload.ps1`), and release helper (`Set-ReleaseVersion.ps1`).
- **[`CHANGELOG.md`](CHANGELOG.md)** — Full version history following Keep a Changelog & SemVer (`2.0.0`).
- **[`LICENSE`](LICENSE)** — MIT License.

---

*Built with PowerShell 5.1, WPF, `Reflection.Emit`, and a strict zero-temp-file policy. Notice: Windows endpoints remain subject to native OS privileges, WinRM firewall policies, and enterprise EDR auditing.*
