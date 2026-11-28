# DESIGN.md -- PSRPM Visual System & Operate Mode Specification

## 1. Visual Authority & Design Philosophy

- **Surface Mode**: `Operate`
- **Visual Anchor**: Sysinternals Process Explorer (`procexp64.exe`), elevated with high-DPI WPF vector geometry, modern typographic hierarchy, and WCAG AA (`>= 4.5:1`) contrast across **6 themes** (**Clean Light**, **Precision Dark**, **Tokyo Night**, **Tokyo Night Light**, **Classic**, and **High-Contrast**).
- **Operate Mode Principles**:
  - **Density & Scanability**: High information density without visual noise. Tabular numeric columns, right alignment, and immediate visual hierarchy outrank decorative expression.
  - **Vector Geometry Over Text Glyphs**: Tree hierarchy lines, expander arrows, status indicators, and chart curves are rendered with crisp, pixel-snapped WPF `<Path>` and `<Polygon>` vectors--never Unicode text characters (`+`, `-`, `|`, `\`) that misalign across fonts and DPI scaling.
  - **Zero Visual Gimmicks**: No decorative drop shadows, glass/blur effects, rainbow gradients, or floating card containers. Every pixel serves diagnostic utility.
  - **In-Place UI Reconciliation**: Live collections update properties in-place via dirty-checked `INotifyPropertyChanged`. The UI never calls `.Clear()` on live grids, ensuring scroll position, selected rows, and expander states remain rock-solid.

---

## 2. Typography & Numerical Formatting

| Hierarchy Role | Font Family | Size | Weight | Alignment | Context / Usage |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Grid Data (Text)** | `Segoe UI` | `13px` (`11px` Compact/Mini) | Normal | Left | Process Names, Descriptions, Companies, Users (`24px` / `16px` whole-pixel rows) |
| **Grid Data (Numeric)** | `Segoe UI` | `13px` (`11px` Compact/Mini) | Normal | **Right** | CPU, Private Bytes, Working Set, Disk I/O, PID, Handles, Threads |
| **Grid Headers** | `Segoe UI` | `11px` | SemiBold | Match Column | DataGrid column header titles |
| **Tab Titles (Active)** | `Segoe UI` | `11px` | Bold | Left | Selected Host Session Tab |
| **Tab Titles (Standby)**| `Segoe UI` | `11px` | Normal | Left | Inactive Host Session Tabs |
| **Metric Badges / Pills**| `Segoe UI` | `8.5-9px` | Bold | Center | Transport Badges (`LOCAL`, `WINRM`), Filter Pills |
| **Modal Titles** | `Segoe UI` | `14px` | Bold | Left | Window headers, Section titles |
| **Status Bar Telemetry**| `Segoe UI` | `11px` | Normal | Left | Global summary metrics, wire transfer statistics |
| **Audit Console / Logs**| `Consolas` | `11px` | Normal | Left | Activity console, hex addresses, SIDs, CLI commands |

> **Tabular Numeric Standard**: Every numeric column enforces `TextAlignment="Right"` and `Typography.NumeralAlignment="Tabular"`. Figures never wobble horizontally as numbers tick.

---

## 3. Complete Color Token Palette

### A. Surface & Structural Chrome
| Token Name | Clean Light | Precision Dark | Tokyo Night | Tokyo Night Light | Visual Role |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `BrushWindowBg` | `#F8FAFC` | `#0B0F17` | `#16161E` | `#D6D8DF` | Window background and outer frame |
| `BrushToolbarBg` | `#F1F5F9` | `#111827` | `#16161E` | `#DADCE3` | Toolbar, command bar, and summary strip |
| `BrushSurfaceBg` | `#FFFFFF` | `#0F172A` | `#1A1B26` | `#E6E7ED` | DataGrid background and dialog surfaces |
| `BrushHeaderBg` | `#E2E8F0` | `#1E293B` | `#1F2335` | `#D0D2DA` | Menu bar, column headers, and status bar |
| `BrushBorderSubtle` | `#CBD5E1` | `#26334D` | `#292E42` | `#C1C2C7` | 1px dividers, grid lines, and panel borders |
| `BrushTreeLine` | `#64748B` | `#64748B` | `#565F89` | `#707280` | Pixel-snapped parent-child tree vectors |
| `BrushTextPrimary` | `#0F172A` | `#F8FAFC` | `#C0CAF5` | `#343B59` | Primary data, process names, headings |
| `BrushTextSecondary` | `#334155` | `#CBD5E1` | `#A9B1D6` | `#40434F` | Descriptions, company names, secondary values |
| `BrushTextMuted` | `#64748B` | `#94A3B8` | `#7E85A8` | `#5A607D` | Watermarks, zero values, dimmed filter ancestors |
| `BrushAccent` | `#0284C7` | `#38BDF8` | `#7AA2F7` | `#2959AA` | Selected tab indicator, toolbar icons, dialog highlights |
| `BrushBadgeBg` | `#0284C7` | `#0284C7` | `#3D59A1` | `#2959AA` | Transport and target badge fill backgrounds |
| `BrushSparkGrid` | `#CBD5E1` | `#334155` | `#292E42` | `#C1C2C7` | System Information chart gridline stroke |
| `BrushMenuBg` | `#FFFFFF` | `#161F30` | `#16161E` | `#D6D8DF` | Dropdown menu and context menu popup background |
| `BrushMenuBorder` | `#CBD5E1` | `#334155` | `#292E42` | `#C1C2C7` | Menu popup 1px perimeter border |
| `BrushMenuHover` | `#F1F5F9` | `#26354D` | `#202330` | `#E1E2E8` | Menu and context item interactive hover background |
| `BrushLogBg` | `#0F172A` | `#090D16` | `#16161E` | `#E6E7ED` | Audit & Network Telemetry console background |

> **Full 6-Theme Registry & Display Scaling**: In addition to the four palettes tabulated above, `[PSRPMThemeRegistry]` provides **Classic** (`#ECE9D8` chrome / `#FFFFFF` grid) and **High-Contrast** (`#000000` black canvas), supports custom JSON palettes (`tools/Theme-Sandbox.ps1`), and propagates semantic `BrushGauge*`, `BrushMini*`, `BrushSig*`, `BrushStatus*`, `BrushSvc*`, `BrushLifetime*` (`Running`, `Exited`, `Approx`, `Track`, `Border`), and `BrushTimeline*` (`Bar`, `Track`) tokens to MainWindow and all 10 child windows via cached `DynamicResource` dictionaries. Display Density supports **Standard** (`24px` rows / `13px` text), **Compact** (`Ctrl+Shift+C`, `16px` rows / `11px` text), and **Mini Monitor** (`Ctrl+Shift+M`), paired with `75%`–`200%` in-app UI Zoom (`TextFormattingMode.Display` at `100%`, `TextFormattingMode.Ideal` at scaled zooms) and 1-physical-pixel DPI-snapped filled `[PSRPMTreeGuideCache]` tree connectors.

### B. Process Explorer Semantic Row Categories
Semantic row coloring matches Sysinternals Process Explorer conventions, ordered by strict precedence:

| Category | Precedence | Clean Light | Precision Dark | Tokyo Night | Tokyo Night Light | Operational Meaning |
| :--- | :---: | :--- | :--- | :--- | :--- | :--- |
| **New Process** | 1 (Highest) | `#86EFAC` | `#14532D` | `#1C382E` | `#CFE3CC` | Process spawned in the current tick (1-tick flash) |
| **Exiting Process** | 2 | `#FCA5A5` | `#7F1D1D` | `#3D1F2B` | `#EDD0D5` | Process exited in the current tick (1-tick flash) |
| **Suspended** | 3 | `#94A3B8` | `#334155` | `#292E42` | `#CFD2DC` | All threads suspended (`WaitReason == Suspended`) |
| **High CPU (>50%)** | 4 | `#FDE68A` | `#451A03` | `#362A1C` | `#EBE0C5` | Process consuming > 50% CPU |
| **Packaged / WebView2**| 5 | `#67E8F9` | `#0E3A47` | `#172D3A` | `#CDE3EA` | AppContainer / UWP / `msedgewebview2` / `RuntimeBroker` |
| **Service Process** | 6 | `#FFE4E6` | `#3B1824` | `#2C1F35` | `#EBD8E4` | Hosts Windows Services (`svchost.exe`, `services.exe`) |
| **Own / User Process** | 7 | `#E0E7FF` | `#1E2646` | `#202A46` | `#D6DDF0` | Process running in operator's interactive user session |
| **System / Kernel** | 8 (Default) | `#FFFFFF` | `#0F172A` | `#1A1B26` | `#E6E7ED` | System / Kernel Session 0 background process |

### C. Vertical Column Metric Tints
Vertical column highlights provide immediate peripheral vision for resource utilization:
- **`ColTint_CPU`**: `#2222C55E` (Light) / `#1422C55E` (Dark) / `#149ECE6A` (Tokyo Night) / `#1F385F0D` (Tokyo Night Light) -- Soft Emerald Green
- **`ColTint_Net`**: `#1A0284C7` (Light) / `#120284C7` (Dark) / `#147AA2F7` (Tokyo Night) / `#1A2959AA` (Tokyo Night Light) -- Soft Sky / Tokyo Blue
- **`ColTint_PrivateBytes`**: `#28EAB308` (Light) / `#14EAB308` (Dark) / `#14E0AF68` (Tokyo Night) / `#228F5E15` (Tokyo Night Light) -- Soft Amber Yellow
- **`ColTint_WorkingSet`**: `#22F97316` (Light) / `#14F97316` (Dark) / `#14FF9E64` (Tokyo Night) / `#1F965027` (Tokyo Night Light) -- Soft Tangerine Orange

### D. Interactive States
- **Row Selected**: `BrushRowSelectedBg` (`#006CBE` Light / `#0369A1` Dark / `#3D59A1` Tokyo Night / `#2959AA` Tokyo Night Light) with `BrushRowSelectedFg = #FFFFFF` across all cells.
- **Row Hover**: `BrushRowHover` (`#220284C7` Light / `#330284C7` Dark / `#202330` Tokyo Night / `#DCDEE3` Tokyo Night Light).
- **Sparkline Canvas**: `BrushSparkBg` (`#FFFFFF` Light / `#090D16` Dark / `#16161E` Tokyo Night / `#E6E7ED` Tokyo Night Light) with `BrushSparkBorder` (`#94A3B8` Light / `#334155` Dark / `#292E42` Tokyo Night / `#C1C2C7` Tokyo Night Light).

---

## 4. Multi-Host Tabbed Session Bar UX

Located at the top of the main window directly below the menu bar, the **Host Tab Bar** orchestrates multi-endpoint monitoring:

```text
+-----------------------------------------------------------------------------------------+
| [* SRV-PROD-01 WINRM 42ms]  [* WKSTN-LOCAL-01 LOCAL 18ms  x]                 [+ Add Host] |
+-----------------------------------------------------------------------------------------+
```

### Visual Specifications
- **Active Tab**:
  - Background: `BrushSurfaceBg` (`#FFFFFF` Light / `#0F172A` Dark).
  - Top Accent Border: `2px` solid `#0284C7` (Sky Blue).
  - Title Font: `11px`, **Bold**, `BrushTextPrimary`.
  - Status Dot: `#16A34A` (Green: Connected) / `#DC2626` (Red: Disconnected) / `#EAB308` (Yellow: Paused).
  - Close Button (`x`): Visible only when multiple tabs are open (`hostTabsCollection.Count > 1`).
- **Standby Tab**:
  - Background: `BrushToolbarBg` (`#F1F5F9` Light / `#111827` Dark).
  - Border: `1px` subtle border, no top accent line.
  - Title Font: `11px`, Normal weight, `BrushTextSecondary`.
- **Transport Badge Pills**:
  - `LOCAL`: Background `#0D9488` (Teal), Foreground `#FFFFFF`, Font `8.5px Bold`.
  - `WINRM`: Background `#0284C7` (Sky Blue), Foreground `#FFFFFF`, Font `8.5px Bold`.
  - `WINRM-SSL`: Background `#7C3AED` (Purple), Foreground `#FFFFFF`, Font `8.5px Bold`.

---

## 5. Tree-Grid Vector Geometry Specifications

PSPRM rejects Unicode box-drawing characters in favor of resolution-independent WPF vector paths:

### Parent-Child Connector Geometry
- **Vertical Pass-Through Line** (`|`):
  ```xaml
  <Path Data="M 7.5,0 L 7.5,18" Stroke="{DynamicResource BrushTreeLine}" StrokeThickness="1" SnapsToDevicePixels="True"/>
  ```
- **Branch Connector** (`+-`):
  ```xaml
  <Path Data="M 7.5,0 L 7.5,18 M 7.5,9 L 16,9" Stroke="{DynamicResource BrushTreeLine}" StrokeThickness="1" SnapsToDevicePixels="True"/>
  ```
- **Terminal Child Connector** (`\-`):
  ```xaml
  <Path Data="M 7.5,0 L 7.5,9 L 16,9" Stroke="{DynamicResource BrushTreeLine}" StrokeThickness="1" SnapsToDevicePixels="True"/>
  ```

### Vector Node Expanders
- **Collapsed Node** (`+`): `9x9` vector box with centered plus cross `M 1,3.5 L 6,3.5 M 3.5,1 L 3.5,6`.
- **Expanded Node** (`-`): `9x9` vector box with centered minus bar `M 1,3.5 L 6,3.5`.
- **Indentation Depth**: Process Explorer-aligned uniform icon-width slot grid `(Level + 1) * 16px` for both parent and leaf nodes (with optional `View -> Show Tree Lines` toggle).

---

## 6. Live 5-Tab System Information Modal Specifications (`Ctrl+I`)

The System Information window faithfully reproduces Sysinternals Process Explorer's visual monitoring suite (plus remote Network telemetry & ETW timeline):

```text
+-----------------------------------------------------------------------------------------+
| System Information [SRV-PROD-01]                                              -  [ ]  X   |
+-----------------------------------------------------------------------------------------+
| [Summary]  [CPU]  [Memory]  [I/O]  [Network]                                            |
|                                                                                         |
| +--- CPU Usage -------------------------+  +--- System Commit ------------------------+ |
| | [Bar] | [360x120 Area Chart: Total+K] |  | [Bar] | [360x120 Area Chart: Commit]     | |
| +---------------------------------------+  +------------------------------------------+ |
| +--- Physical Memory -------------------+  +--- I/O Rate -----------------------------+ |
| | [Bar] | [360x120 Area Chart: RAM]     |  | [Bar] | [360x120 Area Chart: Read+Write] | |
| +---------------------------------------+  +------------------------------------------+ |
+-----------------------------------------------------------------------------------------+
```

### Chart Coordinate System & Curves
- **Canvas Size**: Standardized `360 x 120` coordinate space (`Viewbox`) with subtle 1-minute vertical gridlines (`x = 60, 120, 180, 240, 300`) matching exact 1:1 sample spacing.
- **History Depth**: Exactly `360` points (6 minutes of 1-second telemetry ticks).
- **Theme-Bound Area Curves (`{DynamicResource BrushGauge*}`)**:
  - **CPU Graph**: Total stroke/fill (`BrushGaugeCpuStroke` / `BrushGaugeCpuFill`, Light `#16A34A` / `#3316A34A`) overlaying Kernel stroke/fill (`BrushGaugeKernelStroke` / `BrushGaugeKernelFill`, Light `#DC2626` / `#44DC2626`).
  - **Commit Graph**: Olive/gold commit stroke/fill (`BrushGaugeCommitStroke` / `BrushGaugeCommitFill`).
  - **Physical Memory Graph**: Amber/orange RAM stroke/fill (`BrushGaugeRamStroke` / `BrushGaugeRamFill`).
  - **I/O Graph**: Read/Total rate (`BrushGaugeIoReadStroke` / `BrushGaugeIoReadFill`) overlaying Write rate (`BrushGaugeIoWriteStroke` / `BrushGaugeIoWriteFill`).
  - **Network Tab**: Receive/Transmit rate series (`BrushGaugeNetRx*` / `BrushGaugeNetTx*`), active/all TCP & UDP socket view, and off-tab ETW burst timeline (`PendingNetTimeline`, cap `2,000`).
- **Vertical Gauges**: Dynamic bar heights mapped from `0` to `120px` with formatted readouts underneath (`12.4%`, `4.8 GB`, `2.1 MB/s`).
- **Per-Core CPU Grid**: When `Show one graph per CPU` is toggled, switches to a dynamic `UniformGrid` displaying individual core curves (`CPU 0`, `CPU 1`, etc.).

---

## 7. Deep Process Properties Inspector (7-Tab Layout)

- **Header Band**: 32x32 process icon, bold process name, PID, path, and action buttons (`Suspend`/`Resume`, `Kill Process`, `Kill Tree`).
- **Tabs**:
  1. **Image**: File version, linker build timestamp, path, command line, PEB current directory, autostart location, and interactive **Verify** Authenticode signature button.
  2. **Performance**: Total/Kernel/User CPU time, cycles, working set, private bytes, virtual size, page faults, kernel pool counters, and I/O read/write deltas.
  3. **DLLs (Lazy)**: DataGrid displaying loaded modules, descriptions, versions, sizes, base addresses, and paths.
  4. **Handles (Lazy)**: DataGrid displaying open kernel handle types, names, handle values, and access masks.
  5. **TCP/IP**: Active IPv4/IPv6 TCP endpoints (`LocalEndpoint`, `RemoteEndpoint`, `State`) and UDP listening sockets.
  6. **Services**: Windows Services hosted inside the process (Name, DisplayName, Status, StartType, Account).
  7. **Environment**: Remote process PEB environment variables (Key/Value pairs) with search and clipboard copy.

---

## 8. Live Audit & Telemetry Console (`Ctrl+L`)

- **Placement**: Collapsible bottom dock panel (split grid with drag splitter).
- **Header Badges**:
  - `Transport`: RTT latency (`ms`) and rolling session average.
  - `Payload`: Wire size vs. Raw size with GZIP compression percentage (`80% GZIP`).
  - `Network`: Throughput (`KB/s`) and cumulative data received (`RX`).
  - `Delta`: Sequence number, dynamic change count (`Dyn`), spawned (`+Meta`), and exited (`-Exit`).
- **Console Stream**: Monospace `Consolas 11px` log with event category tags: `[INIT]`, `[SYNC]`, `[TELEM]`, `[PROC+]`, `[PROC-]`, `[INSPECT]`, `[ACTION]`, `[SERVICE]`, and `[CLIPBOARD]`.
- **Memory Cap**: Rolling text buffer capped at 72,000 characters, automatically trimming back to the latest 48,000 characters when full.
