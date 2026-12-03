# PRODUCT.md -- PSRPM (PowerShell Remote Process Manager)

## 1. Executive Summary & Vision
**PSRPM (PowerShell Remote Process Manager)** is an enterprise-grade, **100% fileless**, agentless Windows process monitoring, forensics, and administration application. Built natively for **Windows PowerShell 5.1** (`Desktop` edition) using pure WPF and in-memory `.NET Reflection.Emit`, PSRPM bridges the gap between raw remote command-line tools and native desktop inspection utilities.

Inspired by **Sysinternals Process Explorer** and **TCPView**, PSRPM provides a unified hierarchical **Tree-Grid** with DPI-snapped 1px connectors, semantic row coloring across **6 built-in + custom JSON themes**, a modeless **Process Lifetime Tree (`Ctrl+Shift+L`)** and opt-in **Process Timeline** column, real-time telemetry sparklines, an interactive **Multi-Host Tabbed Session Bar** (with Saved Host Groups and one-shot **Fleet Check `Ctrl+F5`**), a live **5-tab System Information** modal, a **7-tab Deep Process Properties Inspector**, full **Windows Services Administration**, a modeless **Memory Dump Manager**, and a live **Audit & Network Telemetry Console**--delivered entirely over persistent WinRM `PSSession`s (`-ComputerName`) or zero-privilege local execution (`-LocalOnly`).

---

## 2. Core Problem Statement

Traditional remote administration on Windows forced operators into severe trade-offs:
1. **WMI & CIM RPC Storms**: Calling `Get-CimInstance Win32_Process` or `Invoke-CimMethod -MethodName GetOwner` triggers `WmiPrvSE.exe` spikes of 12%-25% remote CPU, N+1 DCOM RPC round-trips, and massive network wire bloat (~280-450 KB/s).
2. **UI Freezes on Hung Apps**: `.NET`'s `System.Diagnostics.Process` invokes `user32!SendMessageTimeout` with a 5,000 ms timeout per window whenever `$p.Responding` is queried, freezing the UI whenever any remote window is unresponsive.
3. **EDR Trigger Risks**: Dropping temporary binaries or compiling C# on-the-fly (`Add-Type -TypeDefinition`) invokes `csc.exe` on disk, creating temporary `.cs`/`.dll` artifacts in `%TEMP%` that trip enterprise EDR/SIEM behavioral heuristics.
4. **Lack of Visual Diagnostics over Remoting**: System administrators troubleshooting remote endpoints had to reconstruct parent-child relationships, CPU utilization trends, and handle locks by piecing together multiple CLI cmdlets.

**PSRPM solves all four problems simultaneously** with single-call kernel collection (`NtQuerySystemInformation`), a differential GZIP wire protocol, 100% in-memory reflection, and an ergonomic Process Explorer-style interface.

---

## 3. Target Operator Personas

| Persona | Primary Workflow | Key PSRPM Capabilities Leveraged |
| :--- | :--- | :--- |
| **Windows Systems & Domain Admins** | Multi-server triage, hung service diagnostics, runaway resource troubleshooting. | Multi-Host Tabbed Session Bar, Service Process mapping, Windows Service control (Start/Stop/Restart), CPU Priority adjustment. |
| **Incident Responders & Threat Hunters** | Live incident response, anomalous process tree detection, unauthorized persistence verification. | Parent-child Tree-Grid, Authenticode signature verification, PEB CurrentDirectory/Environment inspection, TCP/IP socket tables, Two-Phase Atomic `KillTree`. |
| **Desktop Support & Fleet Engineers** | End-user workstation troubleshooting without interrupting user sessions or screen sharing. | WinRM remoting (`-ComputerName`), `-LocalOnly` zero-privilege mode, default non-blocking background terminal execution (`-InProcess` to block), Packaged/WebView2 semantic grouping. |
| **DevOps & Windows SREs** | Diagnosing production microservices, CI/CD runner bottlenecks, memory leakage verification. | 5-Tab System Information graphs, 360-sample (6-minute) circular ring buffers, GZIP wire telemetry monitoring, CSV/JSON forensic snapshots. |

---

## 4. Architectural Pillars & Performance Budgets

Every capability in PSRPM is governed by four strict architectural non-negotiables:

```mermaid
flowchart TD
    P1["1. Seamless Connectivity<br/>* Persistent WinRM PSSession (-ComputerName)<br/>* Zero-privilege local mode (-LocalOnly)<br/>* Separate PowerShell process (default; -InProcess to run in the current process)"]
    P2["2. Ultra-Low Overhead<br/>* < 0.25% Remote CPU (2-8ms NtQuerySystemInformation)<br/>* ~1.1-1.8 KB/s Steady-State GZIP Wire<br/>* < 20 KB Ring Buffer RAM per Host"]
    P3["3. Process Explorer UX<br/>* Single-surface Hierarchical Tree-Grid<br/>* Semantic Row Colors & Column Tints<br/>* 7-Tab Inspector & 5-Tab System Graphs<br/>* Multi-Host Warm Standby Tabs"]
    P4["4. 100% Fileless Architecture<br/>* Zero Add-Type -TypeDefinition / csc.exe<br/>* Zero disk writes to %TEMP%<br/>* Pure In-Memory Reflection.Emit & PS 5.1 Classes"]

    P1 --- P2 --- P3 --- P4
```

1. **Near-Zero Remote Impact (`< 0.25%` CPU)**:
   - Collection runs in **2-8 ms** using a single native kernel transition (`ntdll!NtQuerySystemInformation(5)`).
   - Reusable unmanaged heap buffers (`512 KB` initial Class 5 buffer, `256 KB` service buffer, and an `8 KB` scratch buffer scaling dynamically up to `CoreCount * 48` / `128 KB` max for Class 8) prevent Large Object Heap (LOH) allocation churn.
2. **Differential Wire Compression (`~1.1 - 1.8 KB/s`)**:
   - Static metadata (`Path`, `CommandLine`, `User`, `Description`, `Company`, `Architecture`) is sent **only once** upon process spawn.
   - Subsequent ticks transmit only changed numeric delta tuples for processes whose metrics changed, compressed in-memory with GZIP (passing `< 256`-byte payloads through as raw UTF-8 JSON to avoid GZIP framing inflation).
3. **Zero-Leak Memory Architecture (`< 20 KB` RAM per Session)**:
   - Historical metrics use fixed-capacity circular `Queue[double]` ring buffers (30 samples for sparklines, 360 samples for System Information), plus a `2,000`-event `PendingNetTimeline` ring queue for off-tab ETW bursts.
   - Dead processes are evicted synchronously from tracking hashtables on every tick.
   - Closed modals generate zero background string or geometry allocations.
4. **100% Fileless In-Memory Architecture**:
   - Zero temporary `.cs` or `.dll` files on disk; zero `csc.exe` invocations.
   - All P/Invoke bindings are created via `.NET Reflection.Emit` (`AssemblyBuilderAccess.Run`).
   - *EDR Transparency Notice*: In-memory Win32 and NTAPI operations remain fully visible and observable to endpoint sensors (ETW, Sysmon, EDR).

### 4.1 Security & Least Privilege Access Model (RBAC)

| Tier | Required Permissions | Supported Capabilities | Access Control Behavior |
| :--- | :--- | :--- | :--- |
| **Tier 1: Read-Only Monitoring** | Standard User member of `Remote Management Users` (No Local Administrator required) | Real-time CPU, RAM, Disk I/O & IOPS, network telemetry, hierarchical process tree, running services, loaded DLLs for owned processes | Non-owned processes report sanitized `[Access Denied / Protected]` command lines, environment blocks, and handles without throwing exceptions or hanging. |
| **Tier 2: Administrative Operations** | Local Administrator or `SeDebugPrivilege` enabled | Process termination (`KillProcess`, `KillTree`), process suspension/resumption, priority adjustment, kernel handle closure (`CloseHandle`), and secure memory dump generation (`CreateDump`) | Mutating actions validate live target identity (`PID`, `CreationTime`, and `ImageName`) before executing to prevent PID-reuse collateral damage. Memory dumps are written with non-inherited ACLs (`SYSTEM`, `Administrators`, and invoking user only). |

---

## 5. Core Capabilities & Feature Breakdown

### A. Sysinternals Process Explorer Unified Tree-Grid
- **Vector Parent-Child Hierarchy**: Pixel-snapped vector guide lines (`|`, `+-`, `\-`) and interactive expanders.
- **Smart Auto-Flat Sorting**: Clicking any column header (`CPU`, `Private Bytes`, `Working Set`, `PID`, `Handles`) automatically switches to **Flat View** for global system ranking; clicking **Tree** (`Ctrl+T`) restores the hierarchical tree.
- **Ancestor-Preserving Search Filter**: Typing in the search box (`Ctrl+F`) preserves full parent ancestry chains so matched processes retain operational context.
- **Semantic Category Highlighting**:
  - **Services** (`#FFE4E6` / `#3B1824`)
  - **Own / User Sessions** (`#E0E7FF` / `#1E2646`)
  - **Packaged / WebView2** (`#A5F3FC` / `#0E3A47`)
  - **Suspended** (`#CBD5E1` / `#334155`)
  - **New Process** (1-tick Lime Green flash)
  - **Exiting Process** (1-tick Crimson Red flash)

### B. Multi-Host Tabbed Session Bar
- **Concurrent Host Management**: Switch seamlessly between remote WinRM connections and local diagnostic sessions via header tabs (`+ Add Host` / `Ctrl+Shift+K`).
- **Warm Standby Pooling (0 KB/s Bandwidth, 0% CPU)**: Standby host sessions maintain open TCP sockets without executing collector code or polling.
- **Sub-5ms In-Place Tab Switching**: Preserves per-tab isolated caches (`ProcessMap`, `ServicesMap`, `SummaryVm`), delivering instant tab swaps with zero UI flicker.

### C. 7-Tab Deep Process Properties Inspector
- **Instant Core Mode (`< 20 ms`)**: Double-clicking any process immediately opens **Image** (Version, Linker Build Time, Path, Command Line, PEB WorkDir, Autostart, Authenticode signature validation), **Performance** counters, **TCP/IP** connections, hosted **Services**, and remote PEB **Environment** variables.
- **Lazy Tab-Activated `DLLs` & `Handles`**: Loaded modules (`EnumProcessModulesEx`) and open kernel handles (`NtQueryInformationProcess(51)`) load on-demand only when their specific tabs are selected.
- **Deadlock-Free Bulk Handle Scanning**: Gates `"File"` objects via `GetFileType -eq 1` (`FILE_TYPE_DISK`) -> `GetFinalPathNameByHandleW`, resolving disk file and folder locks while skipping synchronous named-pipe IRPs that hang Chromium Mojo pipes (`msedgewebview2.exe`).

### D. Live 5-Tab System Information Graphs (`Ctrl+I`)
- **Sysinternals System Information Replica**: Double-clicking toolbar mini-graphs or telemetry cards opens a live 5-tab window:
  - **Summary**: Quad-card dashboard (CPU, System Commit, Physical Memory, I/O rates) with double-click tab jumping.
  - **CPU**: Total vs. Kernel CPU curves, context switch / interrupt / DPC deltas, and optional **Per-Core CPU Grid** (`Show one graph per CPU`).
  - **Memory**: Paging counters, Kernel Paged/Nonpaged pools, and exact Commit Charge limits.
  - **I/O**: Read vs. Write bandwidth and session I/O totals.
  - **Network**: Receive/Transmit rate graphs, live process & host-wide socket inspection (`AllSockets`), and opt-in ETW network timeline (with off-tab burst ring buffering).
- **Zero Closed-Modal Overhead**: Vector geometry is evaluated only when the modal is open.

### E. Live Audit Trail & Network Telemetry Console (`Ctrl+L`)
- Real-time docked console displaying transport RTT, wire compression ratio, live bandwidth (`KB/s`), cumulative bytes received (`RX`), and differential delta counts.
- Streams live lifecycle events: `[SYNC]`, `[TELEM]`, `[PROC+]`, `[PROC-]`, `[INSPECT]`, and `[ACTION]`.
- Auto-capped rolling text buffer (max 72,000 characters, trimming back to 48,000 characters) prevents terminal memory growth.

### F. Atomic Operations, Resource Throttling, Dump Manager & Process Lifetime
- **Process Lifetime Tree (`Ctrl+Shift+L`) & Inline `Process Timeline`**: Poll-derived per-host `ProcessLifetimeStore` (`10,000`-record FIFO cap, `Dead`/`PidReuse`/`ResyncPruned` tracking, gap detection) with proportional Gantt bars, **Focus Subtree** / **Show All (`Esc`)**, bottom ProcMon-style forensic detail strip, and CSV/JSON export.
- **Two-Phase Atomic `KillTree`**: Suspends the entire tree top-down via `ntdll!NtSuspendProcess`, validates `CreationTime` against PID reuse, and terminates bottom-up.
- **Process Operations & Throttling**: Suspend/Resume, Kill Process, Priority Class adjustments, interactive **CPU Affinity**, **I/O Priority** (`Normal`/`Low`/`Very Low`), and **Trim Working Set**.
- **Full Service Administration**: Start, Stop, Restart, Change Startup Type (including `Auto (Delayed)`), lazy-loaded **Failure Recovery** rules, `Stopped Auto (N)` / `Pending` quick chips, and **Kill Hung Service Process...** with co-hosted `svchost.exe` blast-radius warning.
- **Modeless Memory Dump Manager**: Generate restricted-ACL Minidumps or Full Dumps, copy Admin UNC paths, or stream-download over an isolated WinRM `PSSession` (`1 MiB` GZIP chunks) with SHA-256 verification and optional delete-after-verify.
- **Forensic Snapshots & Triage Summary**: Copy a ticket-ready Markdown Triage Summary (`Ctrl+Alt+C`, `0` WinRM roundtrips) or export structured CSV / Forensic JSON (including `CaptureStartUtc` and `ExitedProcesses`).

---

## 6. Execution Modes & Command Reference

### Standard Commands
```powershell
# 1. Primary WinRM Remote Connection
psrpm -ComputerName "SRV-PROD-01.corp.local"

# 2. Remote Connection with Explicit Credentials & Custom Port
$cred = Get-Credential
psrpm -ComputerName "10.20.30.40" -Credential $cred -Port 5986 -UseSSL

# 3. Zero-Privilege Local Execution (No WinRM or Admin required)
psrpm -LocalOnly

# 4. Synchronous Blocking Execution (default launches asynchronously in a separate STA PowerShell process)
psrpm -LocalOnly -InProcess
psrpm -ComputerName "SRV-PROD-01" -InProcess
```

### Parameter Matrix
| Parameter | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `-ComputerName` | `String[]` | Local Mode | One or more target hostnames or IPs for WinRM remoting (up to 10 targets; additional tabs connect lazily). |
| `-Credential` | `PSCredential` | Current User | Credentials for authenticating remote WinRM session. |
| `-Port` | `Int32` | `5985` / `5986` | Custom WinRM port. |
| `-UseSSL` | `Switch` | `$false` | Enforce HTTPS encryption for WinRM remoting. |
| `-RefreshIntervalMs` | `Int32` | `1000` | Polling rate in milliseconds (`250` to `60000`). |
| `-LocalOnly` (`-Local`) | `Switch` | Auto when zero-arg | Monitor this computer without WinRM. |
| `-InProcess` (`-Wait`) | `Switch` | `$false` | Run in the calling PowerShell process until the window closes. The default opens a separate STA PowerShell process. |
| `-NoWait` (`-Background`) | `Switch` | Legacy alias | Retained for backwards compatibility (background non-blocking launch is now active by default). |
| `-Theme` | `String` | `"Light"` | Initial theme: `Light`, `Dark`, `TokyoNight`, `TokyoNightLight`, `Classic`, or `HighContrast`. |
| `-Dark` | `Switch` | `$false` | Shortcut switch to launch with the dark theme. |
| `-AlwaysOnTop` (`-Topmost`) | `Switch` | `$false` | Pin PSRPM above standard desktop windows. |
| `-IconPath` | `String` | Bundled Icon | Optional custom `.ico`/image path for window branding. |
| `-Defaults` (`-Default`, `-NoConfig`, `-NoPreferences`) | `Switch` | `$false` | Skip loading saved `%LOCALAPPDATA%\PSRPM\preferences.json` for the session and start with factory defaults (leaves saved config untouched on disk). |

---

## 7. Compliance & Enterprise Security Model

- **Zero-Footprint Policy**: Leaves no temporary files, DLLs, scheduled tasks, registry modifications, or services on the target.
- **Standard Enterprise Ports**: Communicates exclusively over standard WinRM ports (`5985` HTTP / `5986` HTTPS). No high-risk RPC/DCOM (135), SMB (445), or dynamic RPC ports required.
- **Credential Protection**: Credentials passed to `-Credential` or captured in modal dialogs remain strictly in-memory within the local PowerShell runspace and are never written to disk, event logs, or process argument lines.
- **Open Source Licensing**: Distributed under the permissive **MIT License**.
