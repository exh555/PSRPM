# PSRPM Operator User Guide

This guide is the complete operator reference for **PSRPM (PowerShell Remote Process Manager)** — covering local and multi-host WinRM operation, process tree navigation, historical Process Lifetime Tree forensics, services administration, TCPView-style socket & ETW telemetry, memory dump streaming, customization, and WinRM troubleshooting.

---

## Table of Contents

1. [Prerequisites & Installation](#1-prerequisites--installation)
2. [Launching PSRPM & CLI Parameters](#2-launching-psrpm--cli-parameters)
3. [Navigating the Process Tree-Grid & Display Density](#3-navigating-the-process-tree-grid--display-density)
4. [Advanced Search & Filtering (`Ctrl+F`)](#4-advanced-search--filtering-ctrlf)
5. [Process Lifetime Tree (`Ctrl+Shift+L`) & Inline Timeline](#5-process-lifetime-tree-ctrlshiftl--inline-timeline)
6. [Process Control, Batch Actions & Resource Throttling](#6-process-control-batch-actions--resource-throttling)
7. [Process Baselines (`Ctrl+B`), Triage Summary (`Ctrl+Alt+C`) & Exports](#7-process-baselines-ctrlb-triage-summary-ctrlaltc--exports)
8. [7-Tab Process Properties Inspector (`Enter`)](#8-7-tab-process-properties-inspector-enter)
9. [Global Handle & DLL Search (`Ctrl+Shift+F`)](#9-global-handle--dll-search-ctrlshiftf)
10. [Memory Dumps & Modeless Dump Manager](#10-memory-dumps--modeless-dump-manager)
11. [Windows Services Manager (`Services` Tab)](#11-windows-services-manager-services-tab)
12. [Network Activity (TCPView) & Opt-In Kernel ETW (`Ctrl+Shift+N`)](#12-network-activity-tcpview--opt-in-kernel-etw-ctrlshiftn)
13. [5-Tab System Information Dashboard (`Ctrl+I`)](#13-5-tab-system-information-dashboard-ctrli)
14. [Multi-Host Tabs, Host Groups & Fleet Check (`Ctrl+F5`)](#14-multi-host-tabs-host-groups--fleet-check-ctrlf5)
15. [Themes, Preferences & Custom Palettes](#15-themes-preferences--custom-palettes)
16. [Live Audit Trail & Network Telemetry Console (`Ctrl+L`)](#16-live-audit-trail--network-telemetry-console-ctrll)
17. [WinRM Setup, Workgroup `TrustedHosts` & Preflight Diagnostics](#17-winrm-setup-workgroup-trustedhosts--preflight-diagnostics)
18. [Help, Keyboard Shortcuts & Diagnostics Modal (`F1`)](#18-help-keyboard-shortcuts--diagnostics-modal-f1)

---

## 1. Prerequisites & Installation

- **Operator Workstation**: Windows 10/11 or Windows Server with an interactive desktop session (WPF) running **Windows PowerShell 5.1 (`Desktop` edition, `powershell.exe`)**.
  - *Why PowerShell 5.1?* It is preinstalled on every modern Windows endpoint with zero extra runtime deployment. Launching from PowerShell 7 (`pwsh.exe`) or a headless remoting host (`ServerRemoteHost`) is guarded with a clear diagnostic message.
- **Remote Targets (Optional)**: Windows with PowerShell Remoting (`WinRM`) enabled over TCP `5985` (HTTP) or `5986` (HTTPS). No agent, binary, or module installation is required on target machines.
- **Permissions (2-Tier RBAC)**:
  - **Tier 1 (Read-Only Monitoring)**: Standard user in `Remote Management Users` (or any local user in `-LocalOnly` mode). Full process tree, graphs, sockets, services list, and owned-process inspection.
  - **Tier 2 (Administrative Control)**: Local Administrator / `SeDebugPrivilege`. Required for `KillProcess`, `KillTree`, `Suspend`/`Resume`, `SetPriority`, `SetAffinity`, `SetIoPriority`, `TrimWorkingSet`, `CloseHandle`, `CloseTcpConnection`, Net ETW, Service control/recovery, and `CreateDump`.

### Installing from Git
```powershell
git clone https://github.com/exh555/psrpm.git
cd psrpm
Import-Module .\PSRPM\PSRPM.psd1 -Force
```

---

## 2. Launching PSRPM & CLI Parameters

PSRPM exports `Start-PSRPM` (alias `psrpm`, and backward-compatible `Start-RemoteProcessManager`).

### Common Launch Patterns
```powershell
# 1. Zero-argument default: Local-Only Mode in a non-blocking background STA window (no WinRM/admin required)
Start-PSRPM

# 2. Remote server with current credentials
psrpm -ComputerName "SRV-PROD-01"

# 3. Remote server over HTTPS (5986) with alternate credentials
psrpm -ComputerName "10.10.50.12" -Credential (Get-Credential) -Port 5986 -UseSSL

# 4. Multi-host launch (up to 10 targets; first connects immediately, others open as lazy dormant tabs)
psrpm -ComputerName "SRV-WEB-01", "SRV-API-02", "SRV-DB-03" -UseSSL

# 5. High-frequency local monitoring, pinned Always On Top, blocking the calling terminal
Start-PSRPM -LocalOnly -RefreshIntervalMs 500 -AlwaysOnTop -Theme Dark -InProcess

# 6. Ignore saved preferences.json for this session (factory defaults without overwriting disk config)
Start-PSRPM -Defaults
```

### Parameter Reference
| Parameter | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `-ComputerName` | `String[]` | Local Mode | One or more remote hostnames/IPs (positional `0`, up to 10). Omitting `-ComputerName`, `-Credential`, `-Port`, and `-UseSSL` starts in Local-Only Mode automatically. |
| `-Credential` | `PSCredential` | Current User | Alternate credentials for WinRM authentication (kept strictly in memory). |
| `-Port` | `Int32` | `5985` / `5986` | Custom WinRM port (`0` selects default HTTP/HTTPS port). |
| `-UseSSL` | `Switch` | `$false` | Connect over HTTPS WinRM (`5986`). |
| `-RefreshIntervalMs` | `Int32` | `1000` | Telemetry polling interval (`250` to `60000` ms). |
| `-LocalOnly` (`-Local`) | `Switch` | Auto when zero-arg | Monitor this computer without WinRM or elevation. |
| `-InProcess` (`-Wait`) | `Switch` | `$false` | Run in the calling PowerShell session until the window closes. By default, PSRPM opens in a separate STA PowerShell process. |
| `-NoWait` (`-Background`) | `Switch` | Legacy alias | Retained for backwards compatibility (non-blocking is default). |
| `-Theme` | `String` | `"Light"` | Initial theme: `Light`, `Dark`, `TokyoNight`, `TokyoNightLight`, `Classic`, `HighContrast`. |
| `-Dark` | `Switch` | `$false` | Shortcut switch for `-Theme Dark`. |
| `-AlwaysOnTop` (`-Topmost`) | `Switch` | `$false` | Pin PSRPM above other desktop windows. |
| `-IconPath` | `String` | Bundled Icon | Optional custom `.ico`/image path for window branding. |
| `-Defaults` (`-Default`, `-NoConfig`, `-NoPreferences`) | `Switch` | `$false` | Start with factory defaults without loading or overwriting `%LOCALAPPDATA%\PSRPM\preferences.json`. |

---

## 3. Navigating the Process Tree-Grid & Display Density

### Tree View vs. Flat View & 4-Way Sort Cycle
- **Tree View (Default)**: Displays parent-child process lineage with 1-physical-pixel DPI-snapped vector connectors (`|`, `+-`, `\-`) and `[+]`/`[-]` expanders.
  - Toggle tree lines anytime via **View -> Show Tree Lines**.
  - **Keyboard (`Left` / `Right` Arrows)**:
    - `Left Arrow` on an expanded parent collapses its branch; on a collapsed or leaf node, jumps directly to its parent process.
    - `Right Arrow` on a collapsed parent expands its branch; on an expanded parent, moves selection to its first child.
  - Right-click any row for **Go to Parent Process**, **Expand Subtree**, or **Collapse Subtree**.
- **4-Way `Process` Column Sort Cycle**: Clicking the **`Process`** column header cycles through:
  1. **Tree View (Newest First)**
  2. **Tree View (Classic Oldest First)**
  3. **Flat View (Name Ascending)**
  4. **Flat View (Name Descending)**
- **Auto-Flat Metric Sorting**: Clicking any metric column (`CPU`, `Tree CPU Usage`, `Private Bytes`, `Working Set`, `I/O Total`, `PID`, `Handles`, etc.) switches automatically to **Flat View** for global ranking. Press **`Ctrl+T`** (or click **Tree** on the toolbar) to return to Tree View.

### Semantic Process Color Legend
The bottom status bar provides interactive filter pills and lifecycle swatches:
- **Services**: Processes hosting Windows Services (`svchost.exe`, `services.exe`, `spoolsv.exe`, `sqlservr.exe`). Click the **Services** pill to filter exclusively to service hosts.
- **Own / User**: Interactive processes in the operator's session. Click **Own / User** to isolate user processes.
- **Packaged / WebView**: UWP, AppContainer, and Chromium `msedgewebview2.exe` processes. Click **Packaged** to filter.
- **Suspended**: Processes whose threads are suspended (`WaitReason == Suspended`).
- **New (1 Tick)**: Lime-green flash when a process spawns.
- **Exiting (1 Tick)**: Crimson flash for one tick before a terminated process is removed.
- Toggle category tints via **Options -> Highlighting** (`Standard` vs. `Minimal`) — live spawn/exit flashes remain active in both modes.

### Display Density & In-App UI Zoom (`View -> Display & Scale`)
- **Standard** (`24 px` rows, `13 px` text, `16 px` icons): Default high-clarity desktop layout.
- **Compact Density (`Ctrl+Shift+C`)**: `16 px` rows, `11 px` text, `12 px` icons, slim toolbar and column headers, and auto-hidden single-host tab strip across Processes, Services, and Network Activity.
- **Mini Monitor (`Ctrl+Shift+M`)**: Chromeless, pinned always-on-top compact side HUD (`Process`, `CPU`, `Private Bytes`, `PID`) with live CPU/RAM meters and instant mini search. Preserves your full-window column layout when exiting Mini Monitor.
- **UI Zoom (`Ctrl++` / `Ctrl+-` / `Ctrl+0`)**: Scales the entire interface across `75%`, `100%`, `125%`, `150%`, `175%`, and `200%` (propagated to all child windows and persisted as `UiScalePct`), automatically using `TextFormattingMode.Display` at `100%` and `TextFormattingMode.Ideal` at scaled zooms for crisp rendering.

### 38-Column Catalog, Disk I/O & Presets
Open **View -> Select Columns...** (or right-click any column header) to search, toggle, and reorder all 38 columns across `Identity`, `Performance`, `Image`, and `Network ETW` groups:
- **One-Click Presets**: `Default (10)`, `Process Explorer`, `Disk I/O` (adds `I/O Total`, `Tree I/O`, `I/O Read`, `I/O Write`, `Page Faults/s`), and `Forensic / Security`.
- **Opt-In `Process Timeline` Column**: Hidden by default; enabling it places an inline proportional lifetime bar directly to the right of `Process` with lazy hover tooltips and `0 ms` cost when hidden.

---

## 4. Advanced Search & Filtering (`Ctrl+F`)

Press **`Ctrl+F`** to focus the search bar on whichever main tab is active (`Processes`, `Services`, or `Network Activity`). Press **`Esc`** (or click **`X`**) for an instant `0 ms` clear and return focus to the grid. Typing in the Processes search box uses a `120 ms` debounce for smooth responsiveness on large trees.

### Search Grammar
- **Space-separated `AND`**: `svchost netsvcs` matches rows containing both terms.
- **Pipe `OR` alternation**: `powershell|pwsh|cmd` matches any of the listed terms.
- **Bang `!` exclusion**: `chrome !gpu` matches `chrome` while excluding `gpu`.
- **Scoped Field Prefixes**:
  - **Processes**: `name:`, `pid:`, `user:`, `session:`, `svc:`, `cat:`, `path:`, `cmd:` (e.g., `user:SYSTEM !svchost`, `session:1 cat:own`, `svc:wuauserv`).
  - **Services**: `status:` (`running`, `stopped`), `start:` (`auto`, `manual`, `disabled`), `user:`, `name:`, `pid:`.
  - **Network Activity**: `proto:` (`tcp`, `udp`, `v4`, `v6`), `state:` (`established`, `listen`, `time`), `pid:`, `name:`.
- **Ancestor Preservation**: In Process Tree View, matching rows render at full opacity while parent ancestor chains remain visible at `62%` opacity so you never lose spawn lineage.
- **Right-Click Quick Filters**: Right-click any process row -> **Filter to User**, **Filter to Session**, or **Exclude Process**.

---

## 5. Process Lifetime Tree (`Ctrl+Shift+L`) & Inline Timeline

Open **View -> Process Lifetime Tree...** or press **`Ctrl+Shift+L`** to launch the non-blocking modeless **Process Lifetime Tree** window for the active host tab.

### What It Captures
- **Per-Host `ProcessLifetimeStore`**: Automatically records every process observed since the tab connected, preserving exited processes (up to `10,000` records FIFO) with their exact `PID`, `ParentPID`, `CreateTime`, `ExitTime`, `ExitReason` (`Dead`, `PidReuse`, or `ResyncPruned`), `CommandLine`, `Path`, `User`, `HostedServices`, `Peak CPU`, and `Peak Private Bytes`.
- **Poll-Based Coverage Notice**: Because history is derived from your polling ticks (`0%` extra remote overhead), processes that both start and exit *between* two polling intervals are not observed. Switch **View -> Update Speed -> High (500 ms)** for finer capture granularity; any polling gaps (e.g., pause or transient disconnect) are detected and surfaced in the summary bar.

### Interactive Controls
- **Gantt Bar Legend**:
  - **Green**: Running process.
  - **Slate**: Exited process (also badged `Exited`).
  - **Amber (Hatched)**: Short-lived (`< 5 s`, badged `<5s`) or approximate exit window (e.g., exited across a gap).
  - **Left-Edge Fade**: Process was already running before PSRPM began capturing this host.
- **Focus Subtree & Show All (`Esc`)**: Double-click any process row (or click **Focus Subtree**) to isolate that process and all of its descendants, rescaling the timeline axis to that subtree's lifespan. Click **Show All (`Esc`)** or press **`Esc`** to restore the full tree.
- **Filters & Toggles**: Instant ancestor-preserving search box, **Only running**, **Scale to displayed**, and dirty-checked **Auto-refresh**.
- **Bottom Forensic Detail Strip**: Displays selectable read-only `Cmd:` (full preserved command line), `Path`, `Status`, `Duration`, `Peak CPU`, and `Peak Private Bytes` even after the process has exited.
- **Cross-Window Jump & Exports**: Click **Select in Main Grid** or **Properties...** on any running process to jump directly to it, or click **Export CSV...** / **Export JSON...** to save the captured lifetime dataset.

---

## 6. Process Control, Batch Actions & Resource Throttling

Right-click one or more processes (hold **`Ctrl+Click`** for multi-select or **`Shift+Click`** / **`Shift+Arrows`** for range select) or use the **`Process`** menu:

- **Kill Process (`Del`)**: Terminates selected process(es) after confirming target identity (`PID` + `CreationTime` + `ImageName`) to prevent PID-reuse collateral damage.
- **Kill Process Tree (`Shift+Del`)**: Executes a **Two-Phase Atomic `KillTree`** — suspends the entire subtree top-down via `ntdll!NtSuspendProcess` (stopping fork-bombs/respawners), re-validates `CreationTime` + `ImageName`, and terminates bottom-up.
- **Suspend / Resume Process**: Freezes or resumes all threads of the target process (`ntdll!NtSuspendProcess` / `NtResumeProcess`). Self-PID suspension is refused for safety.
- **Set Priority**: Adjusts base priority class (`Idle`, `Below Normal`, `Normal`, `Above Normal`, `High`).
- **Resources & Affinity (`Process -> Resources & Affinity`)**:
  - **Set CPU Affinity...**: Opens the interactive Processor Affinity dialog showing logical processor checkboxes, live hex bitmask, and one-click presets (**All CPUs**, **First Half**, **Second Half**, **Even**, **Odd**).
  - **Set I/O Priority**: Throttle runaway backup/indexing jobs to **`Low`** or **`Very Low`** (or restore **`Normal`**) via native `NtSetInformationProcess`.
  - **Trim Working Set**: Flushes excess physical pages via `SetProcessWorkingSetSizeEx`.
- **Kernel Protection**: `PID <= 4` (`System Idle Process` and `System`) are strictly guarded against mutation.

---

## 7. Process Baselines (`Ctrl+B`), Triage Summary (`Ctrl+Alt+C`) & Exports

- **Process Baseline Snapshots (`Ctrl+B`)**: Captures a point-in-time snapshot of `CPU`, `Private Bytes`, `Working Set`, and `Handles` keyed by `PID + CreateTime`. Subsequent ticks mark newly spawned processes with `[NEW]` and populate signed delta columns (`CPU Delta`, `Private Delta`, `WS Delta`, `Handles Delta`) plus peak values so memory leaks and CPU regressions stand out immediately.
- **Copy Triage Summary (`Ctrl+Alt+C` / `File -> Copy Triage Summary (Markdown)`)**: Builds a ticket-ready Markdown incident report directly from local memory (`0` WinRM roundtrips) containing host metadata, CPU/RAM/Commit/Disk/Net summary, Top 5 CPU processes, Top 5 Private Bytes processes, Top 5 Disk I/O processes, and any Stopped Automatic Services.
- **CSV & Forensic JSON Exports**:
  - **`Ctrl+S` (`File -> Export Process Snapshot (CSV)...`)**: Saves the live process table to CSV.
  - **`File -> Export Forensic Snapshot (JSON)...`**: Exports structured host metadata, live processes, `CaptureStartUtc`, and `ExitedProcesses` from the active tab's `ProcessLifetimeStore`.

---

## 8. 7-Tab Process Properties Inspector (`Enter`)

Double-click any process row (or press **`Enter`**) to open the **Process Properties** dialog. It opens immediately in **Core Mode** (`~12 - 25 ms`, `~1.5 - 2.5 KB`) and lazy-loads heavy tabs only when selected:

1. **Image**: Icon, File Description, Company Name, File Version, PE Linker Build Timestamp, Executable Path (**Copy Path**), Command Line (**Copy Cmd**), remote PEB `CurrentDirectory`, Autostart registry/service entry, Parent PID, User & SID, Start Time/Uptime, Architecture (`x64`/`x86`/`Arm64`), on-demand Authenticode **Verify**, and quick **Suspend/Resume**, **Kill**, and **Kill Tree** buttons.
2. **Performance**: Live 1-second refreshed CPU usage, Total/Kernel/User Processor Time (`> 24h` safe formatting), CPU Cycles, Handle breakdown (`Total`, `GDI`, `USER`), Private Bytes & Peak, Working Set & Peak, Virtual Size, Page Faults, Paged/Non-Paged Pool, I/O Read/Write/Other counters, and a focused **Process Ancestry & Descendant Tree**.
3. **DLLs *(Lazy Loaded On-Demand)***: Loaded modules (`Name`, `Description`, `Company Name`, `Version`, `Size`, `Base Address`, `Path`) via `psapi!EnumProcessModulesEx` with path-level metadata caching.
4. **Handles *(Lazy Loaded On-Demand)***: Open kernel handles (`Type`, `Name`, `Handle`, `Access`) with safe disk-file resolution and right-click **Close Handle** / **Copy Path (`Ctrl+C`)**.
5. **TCP/IP**: Active TCP connections and listening UDP endpoints owned by the process.
6. **Services**: All Windows Services hosted inside the selected process (especially useful for multi-service `svchost.exe` instances).
7. **Environment**: Live process environment variables read directly from the remote PEB (`RTL_USER_PROCESS_PARAMETERS`).

---

## 9. Global Handle & DLL Search (`Ctrl+Shift+F`)

Press **`Ctrl+Shift+F`** (or **Find -> Find Handle or DLL...**) to locate which process on the target machine holds a locked file, folder, registry key, mutant, or loaded DLL:

- Enter any substring (e.g., `app.log`, `C:\Data\Report.xlsx`, `clr.dll`) and click **Search**.
- **Deadlock-Free Architecture**: `"File"` handles are gated on non-`SYNCHRONIZE`-only access masks, checked via `GetFileType` inside a `50 ms` watchdog (`PSRPM.FileHandleProbeWorker`), and resolved with `GetFinalPathNameByHandleW` only for disk files (`FILE_TYPE_DISK = 1`). Synchronous named pipes (such as Chromium / `msedgewebview2.exe` Mojo IPC) are never queried with `NtQueryObject(ObjectNameInformation)`, preventing kernel hangs.
- Double-click any result to highlight the owning process in the main tree, press **`Ctrl+C`** to copy the object path, or click **Close Handle** (Administrator required) to atomically release a locked handle via `DuplicateHandle(..., DUPLICATE_CLOSE_SOURCE)`.

---

## 10. Memory Dumps & Modeless Dump Manager

Generate and retrieve crash/hang memory dumps without dropping third-party tools onto remote servers:

- **Create Dump (`Process -> Memory Dump -> Create Minidump` / `Create Full Dump`)**: Uses `dbghelp!MiniDumpWriteDump` in-memory to write a timestamped `.dmp` file into `%SystemRoot%\Temp\PSRPM_Dumps` (or `%LOCALAPPDATA%\PSRPM\Dumps` for non-admin sessions) with restricted non-inherited DACLs (`SYSTEM`, `Administrators`, and invoking operator only).
- **Modeless Dump Manager (`Process -> Memory Dump -> Manage / Download Dumps...`)**:
  - Lists all PSRPM dumps on the active host with file size and UTC timestamp (warning when a dump exceeds `100 MB`).
  - **Download to Local...**: Streams the dump over an isolated background WinRM `PSSession` in `1 MiB` in-memory GZIP slices with a live progress bar, **Cancel** button, and end-to-end **SHA-256 hash verification** — without interrupting live process telemetry.
  - **Delete remote dump after verified local SHA-256 download**: Automatically cleans up the remote staging file once local integrity is verified.
  - **Copy Path / Copy Admin UNC**: Copies the remote local path or `\\Host\C$\...` UNC path for high-speed LAN copies on very large full dumps.
  - **Delete Dump**: Removes selected remote dumps cleanly.

---

## 11. Windows Services Manager (`Services` Tab)

Switch to the **Services** workspace tab for zero-WMI native Service Control Manager (`EnumServicesStatusExW` + MUI indirect description resolution) administration:

- **Quick Filter Chips**: Filter instantaneously by **All**, **Running**, **Stopped**, **Stopped Auto (N)** (post-patch health check highlighting Automatic services that failed to start), or **Pending** (`StartPending` / `StopPending`).
- **Service Control**: **Start**, **Stop**, **Restart**, **Change Startup Type** (`Automatic`, `Automatic (Delayed Start)`, `Manual`, `Disabled`), and **Select Process in Tree**.
- **Kill Hung Service Process...**: Force-terminates the host PID of a wedged `StopPending` / `StartPending` service. If the PID is a shared `svchost.exe`, PSRPM displays an explicit **co-hosted services blast-radius warning** listing every other service running in that PID before confirmation.
- **Service Details, Two-Way Dependencies & Failure Recovery (`Enter` / Double-Click)**:
  - **General**: Display Name, Service Name, PID, Description, Binary Path, Startup Type editor, Log On Account.
  - **Dependencies**: Interactive two-way view of **Prerequisites** (services this service depends on) and **Dependents** (services that depend on this service).
  - **Recovery *(Lazy Loaded)***: Configure First, Second, and Subsequent failure actions (`Take No Action`, `Restart the Service`, `Run a Program`, `Restart the Computer`), reset fail-count period, restart delay, and recovery command.

---

## 12. Network Activity (TCPView) & Opt-In Kernel ETW (`Ctrl+Shift+N`)

Switch to the **Network Activity** tab for host-wide socket inspection and optional real-time per-process network throughput:

- **Active Sockets (`AllSockets`)**:
  - Enumerates all IPv4 and IPv6 TCP/UDP endpoints via `iphlpapi!GetExtendedTcpTable` / `GetExtendedUdpTable` with `OWNER_MODULE` attribution and per-connection EStats (`Sent/Recv Packets`, `Sent/Recv Bytes`).
  - Live TCPView-style green (`New`) and amber (`Modified`) delta row highlights, quick filter chips (`TCP v4`, `TCP v6`, `UDP v4`, `UDP v6`, `Established`, `Listening`, `Syn Sent`, `Time/Close Wait`), bottom endpoint summary bar, `Auto (2s)` toggle, CSV export, jump-to-tree, and **Close Conn** (`iphlpapi!SetTcpEntry` for IPv4 TCP, Administrator required).
- **Opt-In Per-Process Kernel Network ETW (`Ctrl+Shift+N` or toolbar `Net ETW` toggle)**:
  - **Off by default (`0%` overhead)**. When enabled (Administrator required on target), a pure-IL `Reflection.Emit` ETW consumer attaches to `TcpIpGuid`/`UdpIpGuid` or `Microsoft-Windows-Kernel-Network`, with most ETW CPU cost occurring on the monitored host.
  - Protected by a lock-free double-buffered accumulator and a `25k/50k` events/sec circuit breaker.
  - Populates 4 process-grid columns (`Network`, `Tree Net`, `Net Recv`, `Net Send`) with 3-tier subtree rollup and streams live `Recv`/`Send` bursts into the **ETW Activity Stream** (buffering up to `2,000` off-tab events in `PendingNetTimeline`).
  - Non-admin Tier-1 sessions remain fully functional and display a dismissible informational banner.

---

## 13. 5-Tab System Information Dashboard (`Ctrl+I`)

Press **`Ctrl+I`**, choose **View -> System Information...**, or double-click any toolbar mini-graph (`CPU`, `Commit`, `RAM`) or telemetry card (`Disk`, `Net`) to open the live 5-tab **System Information** window:

- **Summary Tab**: Hardware & storage inventory (`Machine`, `Host`, `OS`, `CPU`, `Cores`, `Memory`, `Commit Limit`, `Boot Drive`, `Capacity`, `Available`, `File System`, `Type`) plus a 2x2 grid of live **360-sample (6-minute)** stepped history graphs (`60s -> 120s -> 180s -> 360s`). Double-click any quadrant to jump directly to its dedicated tab.
- **CPU Tab**: Full-size Total vs. Kernel CPU curve, vertical gauge, live `Handles`/`Threads`/`Processes` totals, `Context Switch`/`Interrupt`/`System Call` deltas, topology, and **`Show one graph per CPU`** per-core grid (`60`-sample circular buffers per core).
- **Memory Tab**: System Commit and Physical Memory curves plus exact kilobyte (`K`) tables for Commit Charge, Physical Memory, Kernel Pools (`Paged` / `Nonpaged`), and Paging deltas.
- **I/O Tab**: Live I/O Bytes History (Read+Write+Other vs. Write+Other) with per-tick rates and session cumulative totals.
- **Network Tab**: Live Rx/Tx throughput curves, active sockets, and ETW activity timeline.
- **Interactive Crosshair Hover Tooltips**: Move your mouse across any graph to inspect the exact timestamp, metric value, and **top-process attribution** recorded at that point in the 6-minute window.
- **Zero Closed-Modal Overhead**: Chart geometry strings are computed only while the System Information window is open.

---

## 14. Multi-Host Tabs, Host Groups & Fleet Check (`Ctrl+F5`)

Manage up to 10 simultaneous local and remote endpoints inside a single PSRPM window:

- **Add / Switch Targets (`Ctrl+K` / `Ctrl+Shift+K` / `[+] Add Host`)**:
  - `Ctrl+K` switches the active tab (make-before-break async WinRM probe: the current session stays alive until the new target connects, and mid-flight connects can be cancelled).
  - `Ctrl+Shift+K`, clicking **`+ Add Host`**, or double-clicking empty space on the Host Tab Bar opens a new tab while keeping the previous host warm in standby.
- **Zero-Bandwidth Standby (`0 KB/s` & `0%` Remote CPU)**: Inactive tabs keep their authenticated `PSSession` open without executing collector ticks. Switching tabs swaps isolated in-memory state (`ProcessMap`, `ServicesMap`, `SummaryVm`, `ProcessLifetimeStore`) in `< 5 ms`.
- **Recent Hosts & Saved Host Groups (`%LOCALAPPDATA%\PSRPM\hosts.json`)**:
  - Select **Remember successful connections** before connecting to save the first successfully connected remote host. PSRPM saves the checkbox choice as soon as you change it, including when you turn it off. With `-Defaults`, the choice applies only to the current session.
  - Pick a host from **Recent hosts** to restore its computer name, port, and HTTPS setting. The list holds up to 20 hosts and shows each saved connection time in local time. The picker tooltip shows the full path to `hosts.json`.
  - **Save group...** saves either **Open tabs** or **Computer names from the dialog**, with up to 10 entries per group. An open-tab group preserves duplicate tabs, local mode, and each tab's port and HTTPS setting. **Open tabs** adds missing tabs up to the window's 10-tab limit. Remote tabs connect when selected. **Use names** fills in the connection form for a group saved from computer names. Credentials are never recorded in the file.
- **One-Shot Fleet Check (`Ctrl+F5`)**: When 2 or more host tabs are open, press **`Ctrl+F5`** (or click **Fleet Check**) to run a single lightweight CPU%, RAM%, and process-count snapshot across all warm tabs while preserving `0 KB/s` standby polling afterward.
- **Tab Navigation**: **`Ctrl+Tab`** / **`Ctrl+Shift+Tab`** to cycle tabs, **`Ctrl+W`** (or `x`) to close the active tab and cleanly dispose its `PSSession` and owner runspace.

---

## 15. Themes, Preferences & Custom Palettes

- **6 Built-In Synchronized Themes (`Ctrl+D` / `Options -> Theme`)**:
  - **Clean Light**, **Precision Dark**, **Tokyo Night**, **Tokyo Night Light**, **Sysinternals Classic**, and **High-Contrast** (all WCAG 2.1 AA validated `>= 4.5:1`).
  - Theme changes propagate immediately via cached `DynamicResource` dictionaries to `MainWindow` and all 10 child windows.
- **Persisted Preferences (`%LOCALAPPDATA%\PSRPM\preferences.json`)**:
  - Explicitly save your theme, density mode, UI zoom (`UiScalePct`), update speed, highlighting mode, and column visibility/widths/order via **Options -> Save Preferences**, or reset anytime with **Options -> Reset to Defaults**.
  - Launch with `-Defaults` to temporarily test factory settings without modifying your saved file.
- **Custom JSON Themes**: Use `tools/Theme-Sandbox.ps1` with `tools/sample-theme.json` or `tools/sample-vscode-theme.json` to preview, import, and WCAG-audit custom theme palettes.

---

## 16. Live Audit Trail & Network Telemetry Console (`Ctrl+L`)

Press **`Ctrl+L`** (or click **Audit Console (`Ctrl+L`)** in the status bar) to toggle the resizable bottom telemetry console:

- Displays live transport mode (`LOCAL` / `WINRM` / `WINRM-SSL`), RTT (`ms`), payload size & GZIP savings (`%`), steady-state bandwidth (`KB/s`), cumulative RX bytes, and sequence delta counts (`Dyn`, `+Meta`, `-Exit`).
- Streams structured operational events: `[INIT]`, `[SYNC]`, `[TELEM]`, `[PROC+]`, `[PROC-]`, `[INSPECT]`, `[ACTION]`, `[SERVICE]`, and `[DUMP]`.
- Automatically caps its rolling buffer at `72,000` characters (trimming back to the latest `48,000`) to prevent unbounded memory growth during multi-day sessions.

---

## 17. WinRM Setup, Workgroup `TrustedHosts` & Preflight Diagnostics

### Enabling WinRM on a Target Host
Run once in an elevated PowerShell console on the target computer:
```powershell
Enable-PSRemoting -Force
```

### Connecting to Workgroup / Non-Domain Hosts (`TrustedHosts`)
When connecting by IP address or to a machine outside an Active Directory domain over HTTP WinRM:
```powershell
# Run once in an elevated PowerShell console on your local workstation:
Set-Item WSMan:\localhost\Client\TrustedHosts -Value "10.20.30.45" -Concatenate -Force

# Connect with explicit credentials:
Start-PSRPM -ComputerName "10.20.30.45" -Credential (Get-Credential)
```

### Built-In Async WinRM Preflight Diagnostics
If a remote connection fails in the **Connect to Target System** dialog (`Ctrl+K`), click **Run WinRM Diagnostics** in the inline error banner. PSRPM asynchronously checks:
1. DNS name resolution
2. TCP `5985` / `5986` port reachability
3. Local `WSMan:\localhost\Client\TrustedHosts` configuration

and provides a one-click **Copy Fix Command** button tailored to the detected failure.

---

## 18. Help, Keyboard Shortcuts & Diagnostics Modal (`F1`)

Press **`F1`**, select **Help -> Keyboard Shortcuts & Reference...**, or click the **`?`** button on the toolbar to open the **Help & Information Reference** modal:

- **Shortcuts Tab**: Complete categorized matrix of keyboard accelerators (`Navigation & View Controls`, `Process Operations & Inspection`, `Multi-Host Session Management`, and `File, Triage & Search Syntax`).
- **Architecture & Safety Tab**: Reference summary of 100% fileless `Reflection.Emit` execution, `< 0.25%` remote CPU budget, differential GZIP wire streaming, zero-leak bounded ring buffers (`360`-sample System Info, `10,000`-record Lifetime FIFO, `2,000`-event ETW queue), and `GetFileType` + `50 ms` watchdog named-pipe deadlock prevention.
- **Connectivity Tab**: In-app WinRM setup guide, multi-host launch examples, workgroup `TrustedHosts` syntax, zero-privilege Local Mode instructions, and the semantic process row color legend.
- **About Tab**: Version details (v2.1.0), licensing, and live runtime environment diagnostics (local workstation, operator identity, current target endpoint, transport protocol, PowerShell version, CLR/.NET runtime, and process architecture).
