#Requires -Version 5.1
# PSRPM - PowerShell Remote Process Manager
# Main Module Entry Point & WPF UI Controller

if ($PSVersionTable.PSEdition -ne 'Desktop') {
    throw "PSRPM requires Windows PowerShell 5.1 ('Desktop' edition). Current PowerShell edition is '$($PSVersionTable.PSEdition)' ($($PSVersionTable.PSVersion)). Launch from powershell.exe: powershell.exe -NoProfile -Command 'Import-Module PSRPM; Start-PSRPM'"
}
if ($Host -and $Host.Name -eq 'ServerRemoteHost') {
    throw "PSRPM cannot render a WPF GUI inside a headless PowerShell remoting/WinPSCompatSession host ('$($Host.Name)'). Launch directly from Windows PowerShell 5.1 (powershell.exe) instead of pwsh.exe."
}

Add-Type -AssemblyName PresentationFramework -ErrorAction Stop
Add-Type -AssemblyName PresentationCore -ErrorAction Stop
Add-Type -AssemblyName WindowsBase -ErrorAction Stop
Add-Type -AssemblyName System.Xaml -ErrorAction Stop
Add-Type -AssemblyName System.Drawing -ErrorAction SilentlyContinue
Add-Type -AssemblyName System.Web.Extensions -ErrorAction SilentlyContinue

# Load Private Engine & ViewModel Components
$privateDir = Join-Path $PSScriptRoot "Private"
. (Join-Path $privateDir "ViewModelClasses.ps1")
. (Join-Path $privateDir "ProcessLifetime.ps1")
. (Join-Path $privateDir "DataCollector.ps1")
. (Join-Path $privateDir "DeepInspector.ps1")
. (Join-Path $privateDir "ProcessActions.ps1")
. (Join-Path $privateDir "RunspaceEngine.ps1")

if (-not ([System.Management.Automation.PSTypeName]'PSRPM.ClipboardNativeV2').Type) {
    $clipboardAssembly = [AppDomain]::CurrentDomain.DefineDynamicAssembly(
        [System.Reflection.AssemblyName]::new("PSRPM_ClipboardAssemblyV2"),
        [System.Reflection.Emit.AssemblyBuilderAccess]::Run)
    $clipboardType = $clipboardAssembly.DefineDynamicModule("PSRPM_ClipboardModuleV2").DefineType(
        "PSRPM.ClipboardNativeV2", [System.Reflection.TypeAttributes]::Public)
    $methodAttributes = [System.Reflection.MethodAttributes]"Public,Static,PinvokeImpl"
    $callingConvention = [System.Reflection.CallingConventions]::Standard
    $nativeConvention = [System.Runtime.InteropServices.CallingConvention]::Winapi
    $charSet = [System.Runtime.InteropServices.CharSet]::Unicode
    $addClipboardPInvoke = {
        param([string]$Name, [string]$Library, [type]$ReturnType, [type[]]$ParameterTypes)
        $method = $clipboardType.DefinePInvokeMethod(
            $Name, $Library, $methodAttributes, $callingConvention,
            $ReturnType, $ParameterTypes, $nativeConvention, $charSet)
        $method.SetImplementationFlags([System.Reflection.MethodImplAttributes]::PreserveSig)
    }
    & $addClipboardPInvoke "OpenClipboard"    "user32.dll"   ([bool])   @([IntPtr])
    & $addClipboardPInvoke "EmptyClipboard"   "user32.dll"   ([bool])   ([Type]::EmptyTypes)
    & $addClipboardPInvoke "SetClipboardData" "user32.dll"   ([IntPtr]) @([uint32], [IntPtr])
    & $addClipboardPInvoke "CloseClipboard"   "user32.dll"   ([bool])   ([Type]::EmptyTypes)
    & $addClipboardPInvoke "GlobalAlloc"      "kernel32.dll" ([IntPtr]) @([uint32], [UIntPtr])
    & $addClipboardPInvoke "GlobalLock"       "kernel32.dll" ([IntPtr]) @([IntPtr])
    & $addClipboardPInvoke "GlobalUnlock"     "kernel32.dll" ([bool])   @([IntPtr])
    & $addClipboardPInvoke "GlobalFree"       "kernel32.dll" ([IntPtr]) @([IntPtr])
    [void]$clipboardType.CreateType()
}

function Set-PSRPMClipboardText {
    param([string]$Text, [IntPtr]$OwnerHandle)
    if ([string]::IsNullOrEmpty($Text)) { return $false }
    if ($OwnerHandle -eq [IntPtr]::Zero) { throw "Clipboard owner window is unavailable." }

    $chars = $Text.ToCharArray()
    # Allocate movable, zero-initialized memory for CF_UNICODETEXT and its terminator.
    $buffer = [PSRPM.ClipboardNativeV2]::GlobalAlloc(0x0042, [UIntPtr]::new(([uint64]$chars.Length + 1) * 2))
    if ($buffer -eq [IntPtr]::Zero) { throw "Could not allocate clipboard memory." }
    try {
        $address = [PSRPM.ClipboardNativeV2]::GlobalLock($buffer)
        if ($address -eq [IntPtr]::Zero) { throw "Could not lock clipboard memory." }
        try {
            [System.Runtime.InteropServices.Marshal]::Copy($chars, 0, $address, $chars.Length)
        } finally {
            [void][PSRPM.ClipboardNativeV2]::GlobalUnlock($buffer)
        }

        for ($attempt = 1; -not [PSRPM.ClipboardNativeV2]::OpenClipboard($OwnerHandle); $attempt++) {
            if ($attempt -eq 5) { throw "Could not open the Windows clipboard after five attempts." }
            [System.Threading.Thread]::Sleep(10)
        }
        try {
            if (-not [PSRPM.ClipboardNativeV2]::EmptyClipboard()) { throw "Could not empty the Windows clipboard." }
            if ([PSRPM.ClipboardNativeV2]::SetClipboardData(13, $buffer) -eq [IntPtr]::Zero) {
                throw "Could not write Unicode text to the Windows clipboard."
            }
            # Windows owns the memory after SetClipboardData succeeds.
            $buffer = [IntPtr]::Zero
            return $true
        } finally {
            [void][PSRPM.ClipboardNativeV2]::CloseClipboard()
        }
    } finally {
        if ($buffer -ne [IntPtr]::Zero) { [void][PSRPM.ClipboardNativeV2]::GlobalFree($buffer) }
    }
}

# Define Shell32 P/Invoke for Application User Model ID via Reflection.Emit (100% Fileless & EDR-Safe)
if (-not ([System.Management.Automation.PSTypeName]'PSRPM.Shell32Native').Type) {
    try {
        $domain = [AppDomain]::CurrentDomain
        $an = [System.Reflection.AssemblyName]::new("PSRPM_Shell32Assembly")
        $ab = $domain.DefineDynamicAssembly($an, [System.Reflection.Emit.AssemblyBuilderAccess]::Run)
        $mb = $ab.DefineDynamicModule("PSRPM_Shell32Module")
        $tb = $mb.DefineType("PSRPM.Shell32Native", [System.Reflection.TypeAttributes]::Public)
        
        [void]$tb.DefinePInvokeMethod(
            "SetCurrentProcessExplicitAppUserModelID",
            "shell32.dll",
            "SetCurrentProcessExplicitAppUserModelID",
            [System.Reflection.MethodAttributes]"Public,Static,PinvokeImpl",
            [System.Reflection.CallingConventions]::Standard,
            [int],
            @([string]),
            [System.Runtime.InteropServices.CallingConvention]::Winapi,
            [System.Runtime.InteropServices.CharSet]::Unicode
        )
        [void]$tb.CreateType()
    } catch {}
}

# Resolve dynamic module version from single source of truth (PSRPM.psd1)
$script:AppVersion = "2.1.0"
try {
    $manifestPath = Join-Path $PSScriptRoot "PSRPM.psd1"
    if (Test-Path $manifestPath) {
        $m = Import-PowerShellDataFile -Path $manifestPath -ErrorAction SilentlyContinue
        if ($m -and $m['ModuleVersion']) {
            $script:AppVersion = [string]$m['ModuleVersion']
        }
    }
} catch {}

function Get-PSRPMNextColumnSortState {
    <#
    .SYNOPSIS
        Computes the next Process Grid view mode and sort state when a column header is clicked.
    .DESCRIPTION
        - Clicking the 'Process' column (SortMemberPath 'Name') cycles through 4 views:
          Tree View (Newest First) -> Tree View (Classic Oldest First) -> Flat Ascending -> Flat Descending -> Tree View (Newest First).
        - Clicking any other column auto-switches from Tree View to Flat View and toggles Asc/Desc.
    #>
    param(
        [bool]$IsTreeMode,
        [bool]$CurrentTreeNewestFirst = $false,
        [string]$CurrentSortProperty,
        [bool]$CurrentSortDescending,
        [string]$ClickedSortProperty
    )

    if ([string]::IsNullOrWhiteSpace($ClickedSortProperty)) {
        $ClickedSortProperty = "PID"
    }

    if ($ClickedSortProperty -eq "Name") {
        if ($IsTreeMode) {
            if ($CurrentTreeNewestFirst) {
                return @{
                    IsTreeMode          = $true
                    TreeSortNewestFirst = $false
                    SortProperty        = "PID"
                    SortDescending      = $false
                }
            }
            return @{
                IsTreeMode          = $false
                TreeSortNewestFirst = $false
                SortProperty        = "Name"
                SortDescending      = $false
            }
        }
        if ($CurrentSortProperty -ne "Name") {
            return @{
                IsTreeMode          = $false
                TreeSortNewestFirst = $CurrentTreeNewestFirst
                SortProperty        = "Name"
                SortDescending      = $false
            }
        }
        if (-not $CurrentSortDescending) {
            return @{
                IsTreeMode          = $false
                TreeSortNewestFirst = $CurrentTreeNewestFirst
                SortProperty        = "Name"
                SortDescending      = $true
            }
        }
        return @{
            IsTreeMode          = $true
            TreeSortNewestFirst = $true
            SortProperty        = "PID"
            SortDescending      = $false
        }
    }

    $defaultDescending = $ClickedSortProperty -in @("CPU", "TreeCPU", "NetTotalBps", "TreeNetTotalBps", "NetRxBps", "NetTxBps", "PrivateBytes", "MemoryBytes", "Handles", "Threads", "CreateTime")
    if ($IsTreeMode -or $CurrentSortProperty -ne $ClickedSortProperty) {
        return @{
            IsTreeMode          = $false
            TreeSortNewestFirst = $CurrentTreeNewestFirst
            SortProperty        = $ClickedSortProperty
            SortDescending      = $defaultDescending
        }
    }

    return @{
        IsTreeMode          = $false
        TreeSortNewestFirst = $CurrentTreeNewestFirst
        SortProperty        = $ClickedSortProperty
        SortDescending      = (-not $CurrentSortDescending)
    }
}

$script:PSRPMPreferencesPathOverride = $null

function Get-PSRPMPreferencesPath {
    param([string]$CustomPath)
    if (-not [string]::IsNullOrWhiteSpace($CustomPath)) {
        return $CustomPath
    }
    if (-not [string]::IsNullOrWhiteSpace($script:PSRPMPreferencesPathOverride)) {
        return $script:PSRPMPreferencesPathOverride
    }
    $localAppData = [System.Environment]::GetFolderPath([System.Environment+SpecialFolder]::LocalApplicationData)
    if ([string]::IsNullOrWhiteSpace($localAppData)) {
        $localAppData = $env:LOCALAPPDATA
    }
    if ([string]::IsNullOrWhiteSpace($localAppData) -and -not [string]::IsNullOrWhiteSpace($env:USERPROFILE)) {
        $localAppData = Join-Path $env:USERPROFILE "AppData\Local"
    }
    if ([string]::IsNullOrWhiteSpace($localAppData)) {
        return $null
    }
    return (Join-Path (Join-Path $localAppData "PSRPM") "preferences.json")
}

function Get-PSRPMColumnCatalog {
    return @(
        @{ Key = "Process";         ControlName = "ColProcess";         Header = "Process";          Group = "Identity";    Hint = "Process tree hierarchy, icon, and image name";          SortProp = "Name";            DefaultVisible = $true;  DefaultWidth = 270.0; IsLocked = $true;  IsNetEtw = $false }
        @{ Key = "ProcessTimeline"; ControlName = "ColProcessTimeline"; Header = "Process Timeline"; Group = "Identity";    Hint = "Process Explorer-style live process lifetime span bar"; SortProp = "CreateTime";      DefaultVisible = $false; DefaultWidth = 200.0; IsLocked = $false; IsNetEtw = $false }
        @{ Key = "CPU";             ControlName = "ColCpu";             Header = "CPU";              Group = "Performance"; Hint = "Own process CPU utilization percentage";               SortProp = "CPU";             DefaultVisible = $true;  DefaultWidth = 70.0;  IsLocked = $false; IsNetEtw = $false }
        @{ Key = "TreeCPU";        ControlName = "ColTreeCpu";      Header = "Tree CPU Usage"; Group = "Performance"; Hint = "Aggregate CPU usage across process and descendants";    SortProp = "TreeCPU";         DefaultVisible = $true;  DefaultWidth = 104.0; IsLocked = $false; IsNetEtw = $false }
        @{ Key = "NetTotal";       ControlName = "ColNetTotal";     Header = "Network";        Group = "Network ETW"; Hint = "Combined live network throughput (requires Net ETW)";    SortProp = "NetTotalBps";     DefaultVisible = $false; DefaultWidth = 94.0;  IsLocked = $false; IsNetEtw = $true }
        @{ Key = "TreeNet";        ControlName = "ColTreeNet";      Header = "Tree Net";       Group = "Network ETW"; Hint = "Aggregate network rate across subtree (requires ETW)";   SortProp = "TreeNetTotalBps"; DefaultVisible = $false; DefaultWidth = 94.0;  IsLocked = $false; IsNetEtw = $true }
        @{ Key = "NetRx";          ControlName = "ColNetRx";        Header = "Net Recv";       Group = "Network ETW"; Hint = "Inbound network receive rate (requires Net ETW)";        SortProp = "NetRxBps";        DefaultVisible = $false; DefaultWidth = 94.0;  IsLocked = $false; IsNetEtw = $true }
        @{ Key = "NetTx";          ControlName = "ColNetTx";        Header = "Net Send";       Group = "Network ETW"; Hint = "Outbound network send rate (requires Net ETW)";          SortProp = "NetTxBps";        DefaultVisible = $false; DefaultWidth = 94.0;  IsLocked = $false; IsNetEtw = $true }
        @{ Key = "IoTotal";        ControlName = "ColIoTotal";      Header = "I/O Total";      Group = "Performance"; Hint = "Live process disk/file read + write throughput";         SortProp = "IoTotalBps";      DefaultVisible = $false; DefaultWidth = 94.0;  IsLocked = $false; IsNetEtw = $false }
        @{ Key = "TreeIo";         ControlName = "ColTreeIo";       Header = "Tree I/O";       Group = "Performance"; Hint = "Aggregate disk/file I/O throughput across subtree";      SortProp = "TreeIoTotalBps";  DefaultVisible = $false; DefaultWidth = 94.0;  IsLocked = $false; IsNetEtw = $false }
        @{ Key = "IoRead";         ControlName = "ColIoRead";       Header = "I/O Read";       Group = "Performance"; Hint = "Live process disk/file read throughput";                 SortProp = "IoReadBps";       DefaultVisible = $false; DefaultWidth = 92.0;  IsLocked = $false; IsNetEtw = $false }
        @{ Key = "IoWrite";        ControlName = "ColIoWrite";      Header = "I/O Write";      Group = "Performance"; Hint = "Live process disk/file write throughput";                SortProp = "IoWriteBps";      DefaultVisible = $false; DefaultWidth = 92.0;  IsLocked = $false; IsNetEtw = $false }
        @{ Key = "PageFaults";     ControlName = "ColPageFaults";   Header = "Page Faults/s";  Group = "Performance"; Hint = "Live process page fault rate per second";                SortProp = "PageFaultsPerSec";DefaultVisible = $false; DefaultWidth = 92.0;  IsLocked = $false; IsNetEtw = $false }
        @{ Key = "PrivateBytes";   ControlName = "ColPrivateBytes";    Header = "Private Bytes";  Group = "Performance"; Hint = "Committed private virtual memory bytes";                SortProp = "PrivateBytes";      DefaultVisible = $true;  DefaultWidth = 98.0;  IsLocked = $false; IsNetEtw = $false }
        @{ Key = "WorkingSet";     ControlName = "ColWorkingSet";      Header = "Working Set";    Group = "Performance"; Hint = "Physical RAM currently resident in process";             SortProp = "MemoryBytes";       DefaultVisible = $true;  DefaultWidth = 98.0;  IsLocked = $false; IsNetEtw = $false }
        @{ Key = "PeakCPU";        ControlName = "ColPeakCpu";         Header = "Peak CPU";       Group = "Performance"; Hint = "Highest own CPU percentage observed during session";       SortProp = "PeakCPU";           DefaultVisible = $false; DefaultWidth = 76.0;  IsLocked = $false; IsNetEtw = $false }
        @{ Key = "PeakPrivate";    ControlName = "ColPeakPrivate";     Header = "Peak Private";   Group = "Performance"; Hint = "Highest Private Bytes observed during session";          SortProp = "PeakPrivateBytes";  DefaultVisible = $false; DefaultWidth = 102.0; IsLocked = $false; IsNetEtw = $false }
        @{ Key = "CPUDelta";       ControlName = "ColCpuDelta";        Header = "CPU Delta";      Group = "Performance"; Hint = "Signed own CPU percentage change since baseline (Ctrl+B)"; SortProp = "CPUDelta";        DefaultVisible = $false; DefaultWidth = 78.0;  IsLocked = $false; IsNetEtw = $false }
        @{ Key = "PrivateDelta";   ControlName = "ColPrivateDelta";    Header = "Private Delta";  Group = "Performance"; Hint = "Signed Private Bytes change since baseline (Ctrl+B)";    SortProp = "PrivateBytesDelta"; DefaultVisible = $false; DefaultWidth = 102.0; IsLocked = $false; IsNetEtw = $false }
        @{ Key = "WSDelta";        ControlName = "ColWorkingSetDelta"; Header = "WS Delta";       Group = "Performance"; Hint = "Signed Working Set change since baseline (Ctrl+B)";      SortProp = "MemoryDelta";       DefaultVisible = $false; DefaultWidth = 98.0;  IsLocked = $false; IsNetEtw = $false }
        @{ Key = "PID";            ControlName = "ColPid";          Header = "PID";            Group = "Identity";    Hint = "Windows numeric process identifier";                     SortProp = "PID";             DefaultVisible = $true;  DefaultWidth = 62.0;  IsLocked = $false; IsNetEtw = $false }
        @{ Key = "ParentPID";      ControlName = "ColParentPid";    Header = "Parent PID";     Group = "Identity";    Hint = "Creator parent process identifier";                      SortProp = "ParentPID";       DefaultVisible = $false; DefaultWidth = 78.0;  IsLocked = $false; IsNetEtw = $false }
        @{ Key = "Description";    ControlName = "ColDescription";  Header = "Description";    Group = "Image";       Hint = "PE FileDescription or hosted Windows services";          SortProp = "Description";     DefaultVisible = $true;  DefaultWidth = 240.0; IsLocked = $false; IsNetEtw = $false }
        @{ Key = "CompanyName";    ControlName = "ColCompanyName";  Header = "Company Name";   Group = "Image";       Hint = "Executable publisher / vendor from version resource";    SortProp = "CompanyName";     DefaultVisible = $true;  DefaultWidth = 165.0; IsLocked = $false; IsNetEtw = $false }
        @{ Key = "Version";        ControlName = "ColVersion";      Header = "Version";        Group = "Image";       Hint = "Executable FileVersion string";                          SortProp = "FileVersion";     DefaultVisible = $false; DefaultWidth = 105.0; IsLocked = $false; IsNetEtw = $false }
        @{ Key = "CommandLine";    ControlName = "ColCommandLine";  Header = "Command Line";   Group = "Image";       Hint = "Full process launch command line arguments";             SortProp = "CommandLine";     DefaultVisible = $false; DefaultWidth = 280.0; IsLocked = $false; IsNetEtw = $false }
        @{ Key = "Path";           ControlName = "ColPath";         Header = "Image Path";     Group = "Image";       Hint = "Full on-disk executable image path";                     SortProp = "Path";            DefaultVisible = $false; DefaultWidth = 240.0; IsLocked = $false; IsNetEtw = $false }
        @{ Key = "User";           ControlName = "ColUser";         Header = "User";           Group = "Identity";    Hint = "Security token owner account name (full DOMAIN\Account on hover)"; SortProp = "User";            DefaultVisible = $true;  DefaultWidth = 125.0; IsLocked = $false; IsNetEtw = $false }
        @{ Key = "Handles";        ControlName = "ColHandles";      Header = "Handles";        Group = "Performance"; Hint = "Open kernel object handle count";                        SortProp = "Handles";         DefaultVisible = $false; DefaultWidth = 72.0;  IsLocked = $false; IsNetEtw = $false }
        @{ Key = "Threads";        ControlName = "ColThreads";      Header = "Threads";        Group = "Performance"; Hint = "Active OS thread count";                                 SortProp = "Threads";         DefaultVisible = $false; DefaultWidth = 68.0;  IsLocked = $false; IsNetEtw = $false }
        @{ Key = "SessionId";      ControlName = "ColSessionId";    Header = "Session";        Group = "Identity";    Hint = "Terminal Services / Windows logon session ID";           SortProp = "SessionId";       DefaultVisible = $false; DefaultWidth = 64.0;  IsLocked = $false; IsNetEtw = $false }
        @{ Key = "BasePriority";   ControlName = "ColBasePriority"; Header = "Base Priority";  Group = "Performance"; Hint = "Kernel base scheduling priority class";                  SortProp = "BasePriority";    DefaultVisible = $false; DefaultWidth = 88.0;  IsLocked = $false; IsNetEtw = $false }
        @{ Key = "Architecture";   ControlName = "ColArchitecture"; Header = "Architecture";   Group = "Identity";    Hint = "Process binary bitness (x64 or x86)";                    SortProp = "Architecture";    DefaultVisible = $false; DefaultWidth = 78.0;  IsLocked = $false; IsNetEtw = $false }
        @{ Key = "StartTime";      ControlName = "ColStartTime";    Header = "Start Time";     Group = "Identity";    Hint = "Local timestamp when process started (sorts by age)";     SortProp = "CreateTime";      DefaultVisible = $false; DefaultWidth = 135.0; IsLocked = $false; IsNetEtw = $false }
        @{ Key = "Status";         ControlName = "ColStatus";       Header = "Status";         Group = "Identity";    Hint = "Execution state (Running or Suspended)";                 SortProp = "Status";          DefaultVisible = $false; DefaultWidth = 82.0;  IsLocked = $false; IsNetEtw = $false }
        @{ Key = "HostedServices"; ControlName = "ColServices";     Header = "Services";       Group = "Image";       Hint = "Windows services hosted inside this process";            SortProp = "HostedServices";  DefaultVisible = $false; DefaultWidth = 180.0; IsLocked = $false; IsNetEtw = $false }
        @{ Key = "Category";       ControlName = "ColCategory";     Header = "Category";       Group = "Identity";    Hint = "Semantic group (Own, Service, Packaged, System)";        SortProp = "Category";        DefaultVisible = $false; DefaultWidth = 82.0;  IsLocked = $false; IsNetEtw = $false }
    )
}

function Get-PSRPMDefaultPreferences {
    $catalog = Get-PSRPMColumnCatalog
    $defVis  = @($catalog | Where-Object { $_.DefaultVisible } | ForEach-Object { $_.Key })
    $defOrd  = @($catalog | ForEach-Object { $_.Key })
    return @{
        Theme                    = "Light"
        AlwaysOnTop              = $false
        EnableCategoryHighlights = $true
        ConfirmKill              = $true
        VerboseTelemetryLog      = $true
        IsTreeMode               = $true
        ShowTreeLines            = $true
        CompactMode              = $false
        UiScalePct               = 100
        TreeSortNewestFirst      = $true
        SortProperty             = "PID"
        SortDescending           = $false
        RefreshIntervalMs        = 1000
        LogPaneVisible           = $false
        LogPaneHeight            = 175.0
        LogAutoScroll            = $true
        RememberRecentHosts      = $false
        VisibleColumns               = $defVis
        ColumnOrder                  = $defOrd
        ColumnWidths                 = @{}
        ProcessTimelineColumnVersion = 1
    }
}

function Format-PSRPMTriageSummary {
    param(
        [string]$TargetName = "localhost",
        [string]$Transport = "LOCAL",
        [int]$PollLatencyMs = 0,
        [Object]$SummaryVm = $null,
        [Object]$ProcessMap = $null,
        [Object]$ServicesMap = $null,
        [bool]$HasBaseline = $false,
        [string]$BaselineLabel = ""
    )
    $sb = [System.Text.StringBuilder]::new(2048)
    $tsLocal = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    $tsUtc   = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
    [void]$sb.AppendLine("### PSRPM Triage Summary - $TargetName")
    [void]$sb.AppendLine("- **Captured:** $tsLocal ($tsUtc) | **Transport:** $Transport (${PollLatencyMs} ms RTT)")
    if ($SummaryVm) {
        $osStr   = if (-not [string]::IsNullOrWhiteSpace([string]$SummaryVm.HwOS)) { [string]$SummaryVm.HwOS } else { "Windows" }
        $archStr = if (-not [string]::IsNullOrWhiteSpace([string]$SummaryVm.HwArch)) { [string]$SummaryVm.HwArch } else { "x64" }
        $coreStr = if (-not [string]::IsNullOrWhiteSpace([string]$SummaryVm.HwCoresText)) { [string]$SummaryVm.HwCoresText } else { "" }
        [void]$sb.AppendLine("- **System:** $osStr ($archStr, $coreStr)")
        $cpuTxt  = "$([Math]::Round([double]$SummaryVm.CpuUsage, 1))% (Kernel $([Math]::Round([double]$SummaryVm.KernelCpuUsage, 1))%)"
        $ramTxt  = "$($SummaryVm.RamSummaryFormatted) ($($SummaryVm.RamPctFormatted))"
        $comTxt  = "$($SummaryVm.CommitUsedMB) / $($SummaryVm.CommitLimitMB) MB ($($SummaryVm.CommitSummaryFormatted))"
        [void]$sb.AppendLine("- **Utilization:** CPU $cpuTxt | RAM $ramTxt | Commit $comTxt")
        [void]$sb.AppendLine("- **Activity:** $($SummaryVm.DiskActivityFormatted) | $($SummaryVm.NetThroughputFormatted) | Procs: $($SummaryVm.ProcessCount), Threads: $($SummaryVm.ThreadCount), Handles: $($SummaryVm.HandleCount)")
    }
    if ($HasBaseline -and -not [string]::IsNullOrWhiteSpace($BaselineLabel)) {
        [void]$sb.AppendLine("- **Active Baseline:** $BaselineLabel")
    }

    $topCpu = [System.Collections.Generic.List[Object]]::new(6)
    $topMem = [System.Collections.Generic.List[Object]]::new(6)
    $topIo  = [System.Collections.Generic.List[Object]]::new(6)
    $liveCount = 0

    if ($ProcessMap) {
        $vals = if ($ProcessMap -is [System.Collections.IDictionary]) { $ProcessMap.Values } else { $ProcessMap }
        foreach ($p in $vals) {
            if ($null -eq $p) { continue }
            $pPid = [int]$p.PID
            if ($pPid -le 0 -or [int]$p.LifecycleState -eq 2) { continue }
            $liveCount++

            # Top 5 CPU (CPU desc, PID asc)
            $pCpu = [double]$p.CPU
            $cnt = $topCpu.Count
            if ($cnt -lt 5 -or $pCpu -gt [double]$topCpu[$cnt - 1].CPU -or ($pCpu -eq [double]$topCpu[$cnt - 1].CPU -and $pPid -lt [int]$topCpu[$cnt - 1].PID)) {
                $ins = $cnt
                for ($k = 0; $k -lt $cnt; $k++) {
                    $cCpu = [double]$topCpu[$k].CPU
                    if ($pCpu -gt $cCpu -or ($pCpu -eq $cCpu -and $pPid -lt [int]$topCpu[$k].PID)) { $ins = $k; break }
                }
                $topCpu.Insert($ins, $p)
                if ($topCpu.Count -gt 5) { $topCpu.RemoveAt(5) }
            }

            # Top 5 Private Bytes (PrivateBytes desc, PID asc)
            $pMem = [long]$p.PrivateBytes
            $cnt = $topMem.Count
            if ($cnt -lt 5 -or $pMem -gt [long]$topMem[$cnt - 1].PrivateBytes -or ($pMem -eq [long]$topMem[$cnt - 1].PrivateBytes -and $pPid -lt [int]$topMem[$cnt - 1].PID)) {
                $ins = $cnt
                for ($k = 0; $k -lt $cnt; $k++) {
                    $cMem = [long]$topMem[$k].PrivateBytes
                    if ($pMem -gt $cMem -or ($pMem -eq $cMem -and $pPid -lt [int]$topMem[$k].PID)) { $ins = $k; break }
                }
                $topMem.Insert($ins, $p)
                if ($topMem.Count -gt 5) { $topMem.RemoveAt(5) }
            }

            # Top 5 Active Disk I/O (IoTotalBps > 0, desc, PID asc)
            $pIo = [long]$p.IoTotalBps
            if ($pIo -gt 0L) {
                $cnt = $topIo.Count
                if ($cnt -lt 5 -or $pIo -gt [long]$topIo[$cnt - 1].IoTotalBps -or ($pIo -eq [long]$topIo[$cnt - 1].IoTotalBps -and $pPid -lt [int]$topIo[$cnt - 1].PID)) {
                    $ins = $cnt
                    for ($k = 0; $k -lt $cnt; $k++) {
                        $cIo = [long]$topIo[$k].IoTotalBps
                        if ($pIo -gt $cIo -or ($pIo -eq $cIo -and $pPid -lt [int]$topIo[$k].PID)) { $ins = $k; break }
                    }
                    $topIo.Insert($ins, $p)
                    if ($topIo.Count -gt 5) { $topIo.RemoveAt(5) }
                }
            }
        }
    }

    if ($liveCount -gt 0) {
        [void]$sb.AppendLine("")
        [void]$sb.AppendLine("#### Top 5 CPU")
        foreach ($p in $topCpu) {
            $cpuV = ([double]$p.CPU).ToString("F2")
            $trV  = if ([double]$p.TreeCPU -gt [double]$p.CPU) { " (Tree: $(([double]$p.TreeCPU).ToString('F2'))%)" } else { "" }
            [void]$sb.AppendLine("- ``$($p.Name)`` (PID $($p.PID)) - **${cpuV}%**$trV | Priv: $($p.PrivateBytesFormatted) | User: $($p.User)")
        }

        [void]$sb.AppendLine("")
        [void]$sb.AppendLine("#### Top 5 Private Bytes")
        foreach ($p in $topMem) {
            $deltaTag = if ($HasBaseline -and -not [string]::IsNullOrWhiteSpace([string]$p.PrivateDeltaFormatted)) { " [Delta: $($p.PrivateDeltaFormatted)]" } else { "" }
            [void]$sb.AppendLine("- ``$($p.Name)`` (PID $($p.PID)) - **$($p.PrivateBytesFormatted)**$deltaTag | WS: $($p.MemoryFormatted) | Handles: $($p.HandlesFormatted)")
        }

        if ($topIo.Count -gt 0) {
            [void]$sb.AppendLine("")
            [void]$sb.AppendLine("#### Top 5 Disk I/O")
            foreach ($p in $topIo) {
                $rStr = if ([string]::IsNullOrWhiteSpace([string]$p.IoReadFormatted))  { "0 B/s" } else { $p.IoReadFormatted }
                $wStr = if ([string]::IsNullOrWhiteSpace([string]$p.IoWriteFormatted)) { "0 B/s" } else { $p.IoWriteFormatted }
                [void]$sb.AppendLine("- ``$($p.Name)`` (PID $($p.PID)) - **$($p.IoTotalFormatted)** (R: $rStr, W: $wStr) | User: $($p.User)")
            }
        }
    }

    if ($ServicesMap) {
        $svcVals = if ($ServicesMap -is [System.Collections.IDictionary]) { $ServicesMap.Values } else { $ServicesMap }
        $stoppedAuto = [System.Collections.Generic.List[Object]]::new()
        foreach ($sv in $svcVals) {
            if ($null -eq $sv) { continue }
            if ([string]$sv.Status -ne "Running" -and ([string]$sv.StartType).StartsWith("Auto", [System.StringComparison]::OrdinalIgnoreCase)) {
                $svName = [string]$sv.Name
                $ins = $stoppedAuto.Count
                for ($k = 0; $k -lt $stoppedAuto.Count; $k++) {
                    if ([string]::Compare($svName, [string]$stoppedAuto[$k].Name, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) {
                        $ins = $k; break
                    }
                }
                $stoppedAuto.Insert($ins, $sv)
            }
        }
        if ($stoppedAuto.Count -gt 0) {
            [void]$sb.AppendLine("")
            [void]$sb.AppendLine("#### Stopped Automatic Services ($($stoppedAuto.Count))")
            $showLim = [Math]::Min($stoppedAuto.Count, 10)
            for ($si = 0; $si -lt $showLim; $si++) {
                $sv = $stoppedAuto[$si]
                [void]$sb.AppendLine("- ``$($sv.Name)`` ($($sv.DisplayName)) - $($sv.Status) [$($sv.StartType)]")
            }
            if ($stoppedAuto.Count -gt $showLim) {
                [void]$sb.AppendLine("- ... and $($stoppedAuto.Count - $showLim) more")
            }
        }
    }

    return $sb.ToString().TrimEnd()
}

function Read-PSRPMPreferences {
    param(
        [string]$Path,
        [switch]$UseDefaults
    )
    $defaults   = Get-PSRPMDefaultPreferences
    $targetPath = Get-PSRPMPreferencesPath -CustomPath $Path
    $result     = @{
        Preferences    = $defaults
        LoadedFromDisk = $false
        HadParseError  = $false
        SkippedDisk    = [bool]$UseDefaults
        Path           = $targetPath
    }
    if ([bool]$UseDefaults -or [string]::IsNullOrWhiteSpace($targetPath) -or -not [System.IO.File]::Exists($targetPath)) {
        return $result
    }

    try {
        $rawJson = [System.IO.File]::ReadAllText($targetPath, [System.Text.Encoding]::UTF8)
        if ([string]::IsNullOrWhiteSpace($rawJson)) {
            $result.HadParseError = $true
            return $result
        }
        $parsed = ConvertFrom-Json -InputObject $rawJson -ErrorAction Stop
        if ($null -eq $parsed) {
            $result.HadParseError = $true
            return $result
        }

        $allowedThemes = @("Light", "Dark", "TokyoNight", "TokyoNightLight", "Classic", "HighContrast")
        if ($null -ne $parsed.PSObject.Properties['Theme']) {
            $tVal = [string]$parsed.Theme
            if ($tVal -in $allowedThemes) {
                $defaults.Theme = $tVal
            }
        }

        foreach ($boolKey in @("AlwaysOnTop", "EnableCategoryHighlights", "ConfirmKill", "VerboseTelemetryLog", "IsTreeMode", "ShowTreeLines", "CompactMode", "TreeSortNewestFirst", "SortDescending", "LogPaneVisible", "LogAutoScroll", "RememberRecentHosts")) {
            if ($null -ne $parsed.PSObject.Properties[$boolKey] -and $null -ne $parsed.$boolKey) {
                if ($parsed.$boolKey -is [bool]) {
                    $defaults[$boolKey] = [bool]$parsed.$boolKey
                } elseif ([string]$parsed.$boolKey -match '^(true|1)$') {
                    $defaults[$boolKey] = $true
                } elseif ([string]$parsed.$boolKey -match '^(false|0)$') {
                    $defaults[$boolKey] = $false
                }
            }
        }

        $allowedSortProps = @("Name", "PID", "ParentPID", "CPU", "TreeCPU", "CPUDelta", "NetTotalBps", "TreeNetTotalBps", "NetRxBps", "NetTxBps", "PrivateBytes", "MemoryBytes", "PeakCPU", "PeakPrivateBytes", "PrivateBytesDelta", "MemoryDelta", "Status", "Handles", "Threads", "SessionId", "BasePriority", "Architecture", "CreateTime", "Category", "User", "HostedServices", "CompanyName", "Description", "FileVersion", "CommandLine", "Path")
        if ($null -ne $parsed.PSObject.Properties['SortProperty']) {
            $sProp = [string]$parsed.SortProperty
            if ($sProp -in $allowedSortProps) {
                $defaults.SortProperty = $sProp
            }
        }

        $catalog = Get-PSRPMColumnCatalog
        $validColKeys = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        foreach ($cDef in $catalog) { [void]$validColKeys.Add([string]$cDef.Key) }

        if ($null -ne $parsed.PSObject.Properties['VisibleColumns'] -and $null -ne $parsed.VisibleColumns) {
            $visSeen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
            $visList = [System.Collections.Generic.List[string]]::new()
            [void]$visSeen.Add("Process")
            $visList.Add("Process")
            foreach ($vc in @($parsed.VisibleColumns)) {
                $vcKey = [string]$vc
                if ($validColKeys.Contains($vcKey) -and $visSeen.Add($vcKey)) {
                    $visList.Add($vcKey)
                }
            }
            $defaults.VisibleColumns = @($visList)
        }

        $savedTimelineColVer = 0
        if ($null -ne $parsed.PSObject.Properties['ProcessTimelineColumnVersion'] -and $null -ne $parsed.ProcessTimelineColumnVersion) {
            [void][int]::TryParse([string]$parsed.ProcessTimelineColumnVersion, [ref]$savedTimelineColVer)
        }
        $defaults.ProcessTimelineColumnVersion = 1

        if ($null -ne $parsed.PSObject.Properties['ColumnOrder'] -and $null -ne $parsed.ColumnOrder) {
            $ordSeen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
            $ordList = [System.Collections.Generic.List[string]]::new()
            [void]$ordSeen.Add("Process")
            $ordList.Add("Process")
            $hadTimelineInSaved = $false
            foreach ($oc in @($parsed.ColumnOrder)) {
                $ocKey = [string]$oc
                if ($ocKey -eq "ProcessTimeline") { $hadTimelineInSaved = $true }
                if ($validColKeys.Contains($ocKey) -and $ordSeen.Add($ocKey)) {
                    $ordList.Add($ocKey)
                }
            }
            # One-time migration: place ProcessTimeline directly right of Process for pre-v1.19.0 preferences
            if ($savedTimelineColVer -lt 1 -and -not $hadTimelineInSaved -and $validColKeys.Contains("ProcessTimeline") -and $ordSeen.Add("ProcessTimeline")) {
                $ordList.Insert(1, "ProcessTimeline")
            }
            foreach ($cDef in $catalog) {
                if ($ordSeen.Add([string]$cDef.Key)) {
                    $ordList.Add([string]$cDef.Key)
                }
            }
            $defaults.ColumnOrder = @($ordList)
        }

        if ($null -ne $parsed.PSObject.Properties['ColumnWidths'] -and $null -ne $parsed.ColumnWidths) {
            $cleanWidths = @{}
            if ($parsed.ColumnWidths -is [System.Collections.IDictionary]) {
                foreach ($wk in $parsed.ColumnWidths.Keys) {
                    $wKey = [string]$wk
                    if ($validColKeys.Contains($wKey)) {
                        $wNum = 0.0
                        if ([double]::TryParse([string]$parsed.ColumnWidths[$wk], [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$wNum)) {
                            if ($wNum -ge 40.0 -and $wNum -le 1200.0) {
                                $cleanWidths[$wKey] = [Math]::Round($wNum, 1)
                            }
                        }
                    }
                }
            } else {
                foreach ($wp in $parsed.ColumnWidths.PSObject.Properties) {
                    $wKey = [string]$wp.Name
                    if ($validColKeys.Contains($wKey)) {
                        $wNum = 0.0
                        if ([double]::TryParse([string]$wp.Value, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$wNum)) {
                            if ($wNum -ge 40.0 -and $wNum -le 1200.0) {
                                $cleanWidths[$wKey] = [Math]::Round($wNum, 1)
                            }
                        }
                    }
                }
            }
            $defaults.ColumnWidths = $cleanWidths
        }

        if ($null -ne $parsed.PSObject.Properties['RefreshIntervalMs'] -and $null -ne $parsed.RefreshIntervalMs) {
            $rMs = 0
            if ([int]::TryParse([string]$parsed.RefreshIntervalMs, [ref]$rMs)) {
                if ($rMs -ge 250 -and $rMs -le 60000) {
                    $defaults.RefreshIntervalMs = $rMs
                }
            }
        }

        if ($null -ne $parsed.PSObject.Properties['UiScalePct'] -and $null -ne $parsed.UiScalePct) {
            $sPct = 0
            if ([int]::TryParse([string]$parsed.UiScalePct, [ref]$sPct)) {
                if ($sPct -in @(75, 100, 125, 150, 175, 200)) {
                    $defaults.UiScalePct = $sPct
                }
            }
        }

        if ($null -ne $parsed.PSObject.Properties['LogPaneHeight'] -and $null -ne $parsed.LogPaneHeight) {
            $lHeight = 0.0
            if ([double]::TryParse([string]$parsed.LogPaneHeight, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$lHeight)) {
                if ($lHeight -ge 85.0 -and $lHeight -le 1200.0) {
                    $defaults.LogPaneHeight = [Math]::Round($lHeight, 1)
                }
            }
        }

        $result.LoadedFromDisk = $true
        return $result
    } catch {
        $result.Preferences   = Get-PSRPMDefaultPreferences
        $result.HadParseError = $true
        return $result
    }
}

function Save-PSRPMPreferences {
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$Preferences,
        [string]$Path
    )
    $targetPath = Get-PSRPMPreferencesPath -CustomPath $Path
    if ([string]::IsNullOrWhiteSpace($targetPath)) {
        throw "Unable to resolve local application data path for PSRPM preferences."
    }
    $parentDir = [System.IO.Path]::GetDirectoryName($targetPath)
    if (-not [string]::IsNullOrWhiteSpace($parentDir) -and -not [System.IO.Directory]::Exists($parentDir)) {
        [void][System.IO.Directory]::CreateDirectory($parentDir)
    }

    $visColsSave = if ($Preferences.ContainsKey('VisibleColumns') -and $Preferences.VisibleColumns) { @($Preferences.VisibleColumns) } else { @((Get-PSRPMDefaultPreferences).VisibleColumns) }
    $colOrdSave  = if ($Preferences.ContainsKey('ColumnOrder') -and $Preferences.ColumnOrder) { @($Preferences.ColumnOrder) } else { @((Get-PSRPMDefaultPreferences).ColumnOrder) }
    $colWidSave  = if ($Preferences.ContainsKey('ColumnWidths') -and $Preferences.ColumnWidths -is [System.Collections.IDictionary]) { $Preferences.ColumnWidths } else { @{} }

    $ordered = [ordered]@{
        Theme                    = [string]$Preferences.Theme
        AlwaysOnTop              = [bool]$Preferences.AlwaysOnTop
        EnableCategoryHighlights = [bool]$Preferences.EnableCategoryHighlights
        ConfirmKill              = [bool]$Preferences.ConfirmKill
        VerboseTelemetryLog      = [bool]$Preferences.VerboseTelemetryLog
        IsTreeMode               = [bool]$Preferences.IsTreeMode
        ShowTreeLines            = if ($Preferences.ContainsKey('ShowTreeLines')) { [bool]$Preferences.ShowTreeLines } else { $true }
        CompactMode              = if ($Preferences.ContainsKey('CompactMode')) { [bool]$Preferences.CompactMode } else { $false }
        UiScalePct               = if ($Preferences.ContainsKey('UiScalePct') -and [int]$Preferences.UiScalePct -in @(75, 100, 125, 150, 175, 200)) { [int]$Preferences.UiScalePct } else { 100 }
        TreeSortNewestFirst      = [bool]$Preferences.TreeSortNewestFirst
        SortProperty             = [string]$Preferences.SortProperty
        SortDescending           = [bool]$Preferences.SortDescending
        RefreshIntervalMs        = [int]$Preferences.RefreshIntervalMs
        LogPaneVisible           = [bool]$Preferences.LogPaneVisible
        LogPaneHeight            = [Math]::Round([double]$Preferences.LogPaneHeight, 1)
        LogAutoScroll            = [bool]$Preferences.LogAutoScroll
        RememberRecentHosts      = [bool]$Preferences.RememberRecentHosts
        VisibleColumns               = $visColsSave
        ColumnOrder                  = $colOrdSave
        ColumnWidths                 = $colWidSave
        ProcessTimelineColumnVersion = 1
    }

    $jsonText  = ConvertTo-Json -InputObject $ordered -Depth 4
    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
    $tmpPath   = "$targetPath.tmp"
    [System.IO.File]::WriteAllText($tmpPath, $jsonText, $utf8NoBom)
    [System.IO.File]::Copy($tmpPath, $targetPath, $true)
    try { [System.IO.File]::Delete($tmpPath) } catch {}
    return $targetPath
}

function Reset-PSRPMPreferences {
    param([string]$Path)
    $targetPath = Get-PSRPMPreferencesPath -CustomPath $Path
    if (-not [string]::IsNullOrWhiteSpace($targetPath)) {
        $tmpPath = "$targetPath.tmp"
        if ([System.IO.File]::Exists($tmpPath)) {
            try { [System.IO.File]::Delete($tmpPath) } catch {}
        }
        if ([System.IO.File]::Exists($targetPath)) {
            [System.IO.File]::Delete($targetPath)
            return $true
        }
    }
    return $false
}

function Get-PSRPMHostsPath {
    param([string]$CustomPath = "")
    if (-not [string]::IsNullOrWhiteSpace($CustomPath)) { return $CustomPath }
    if (-not [string]::IsNullOrWhiteSpace($script:PSRPMHostsPathOverride)) { return $script:PSRPMHostsPathOverride }
    $baseDir = if (-not [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
        $env:LOCALAPPDATA
    } else {
        [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
    }
    if ([string]::IsNullOrWhiteSpace($baseDir)) { return "" }
    return (Join-Path (Join-Path $baseDir "PSRPM") "hosts.json")
}

function Get-PSRPMStoredGroupTabs {
    param([object[]]$Tabs)

    $count = 0
    foreach ($tab in $Tabs) {
        if ($count -ge 10) { break }
        if ($null -eq $tab) { continue }
        $computer = ([string]$tab.ComputerName).Trim()
        $local = $tab.IsLocal -is [bool] -and $tab.IsLocal
        if (-not $local -and $computer -notmatch '^[A-Za-z0-9.\-_]+$') { continue }
        $port = 0
        if (-not $local -and [int]::TryParse([string]$tab.Port, [ref]$port) -and ($port -lt 0 -or $port -gt 65535)) { $port = 0 }
        [ordered]@{
            ComputerName = if ($local) { "" } else { $computer }
            IsLocal      = $local
            Port         = $port
            UseSSL       = (-not $local -and $tab.UseSSL -is [bool] -and $tab.UseSSL)
        }
        $count++
    }
}

function Read-PSRPMHostsStore {
    param([string]$Path = "")
    $targetPath = Get-PSRPMHostsPath -CustomPath $Path
    $store = @{
        Recent = [System.Collections.Generic.List[Object]]::new()
        Groups = [ordered]@{}
    }
    if ([string]::IsNullOrWhiteSpace($targetPath) -or -not [System.IO.File]::Exists($targetPath)) {
        return $store
    }
    try {
        $raw = [System.IO.File]::ReadAllText($targetPath, [System.Text.Encoding]::UTF8)
        if ([string]::IsNullOrWhiteSpace($raw)) { return $store }
        $parsed = ConvertFrom-Json -InputObject $raw -ErrorAction Stop
        if ($null -eq $parsed) { return $store }

        if ($null -ne $parsed.PSObject.Properties['Recent'] -and $null -ne $parsed.Recent) {
            $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($r in @($parsed.Recent)) {
                if ($store.Recent.Count -ge 20) { break }
                $h = if ($r -is [string]) { $r.Trim() } elseif ($r -and $r.PSObject.Properties['Host']) { ([string]$r.Host).Trim() } else { "" }
                if ([string]::IsNullOrWhiteSpace($h) -or $h -notmatch '^[A-Za-z0-9\.\-_]+$') { continue }
                if (-not $seen.Add($h)) { continue }
                $pNum = 0
                if ($r -and -not ($r -is [string]) -and $r.PSObject.Properties['Port'] -and $null -ne $r.Port) {
                    [void][int]::TryParse([string]$r.Port, [ref]$pNum)
                    if ($pNum -lt 0 -or $pNum -gt 65535) { $pNum = 0 }
                }
                $sslB = $false
                if ($r -and -not ($r -is [string]) -and $r.PSObject.Properties['UseSSL'] -and $null -ne $r.UseSSL) {
                    $sslB = [bool]$r.UseSSL
                }
                $lu = if ($r -and -not ($r -is [string]) -and $r.PSObject.Properties['LastUsedUtc'] -and $r.LastUsedUtc) { [string]$r.LastUsedUtc } else { "" }
                # Strict non-secret schema: only Host, Port, UseSSL, LastUsedUtc
                $store.Recent.Add([ordered]@{
                    Host        = $h
                    Port        = $pNum
                    UseSSL      = $sslB
                    LastUsedUtc = $lu
                })
            }
        }

        if ($null -ne $parsed.PSObject.Properties['Groups'] -and $null -ne $parsed.Groups) {
            $gProps = if ($parsed.Groups -is [System.Collections.IDictionary]) {
                @($parsed.Groups.Keys | ForEach-Object { [PSCustomObject]@{ Name = $_; Value = $parsed.Groups[$_] } })
            } else {
                @($parsed.Groups.PSObject.Properties)
            }
            foreach ($gp in $gProps) {
                $gName = ([string]$gp.Name).Trim()
                if ([string]::IsNullOrWhiteSpace($gName) -or $gName.Length -gt 64) { continue }
                $gVal = $gp.Value
                $groupTabs = @(Get-PSRPMStoredGroupTabs -Tabs $gVal.Tabs)
                if ($groupTabs.Count -gt 0) {
                    $store.Groups[$gName] = [ordered]@{ Tabs = $groupTabs }
                    continue
                }
                $rawHosts = if ($gVal -is [System.Collections.IEnumerable] -and -not ($gVal -is [string]) -and -not ($gVal -is [System.Collections.IDictionary]) -and -not $gVal.PSObject.Properties['Hosts']) {
                    @($gVal)
                } elseif ($gVal -and $gVal.PSObject.Properties['Hosts']) {
                    @($gVal.Hosts)
                } elseif ($gVal -is [System.Collections.IDictionary] -and $gVal.Contains('Hosts')) {
                    @($gVal['Hosts'])
                } else { @() }
                $cleanHosts = [System.Collections.Generic.List[string]]::new()
                $hSeen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
                foreach ($gh in $rawHosts) {
                    if ($cleanHosts.Count -ge 10) { break }
                    $hs = ([string]$gh).Trim()
                    if (-not [string]::IsNullOrWhiteSpace($hs) -and $hs -match '^[A-Za-z0-9\.\-_]+$' -and $hSeen.Add($hs)) {
                        $cleanHosts.Add($hs)
                    }
                }
                if ($cleanHosts.Count -eq 0) { continue }
                $gPort = 0
                if ($gVal -and $gVal.PSObject.Properties['Port'] -and $null -ne $gVal.Port) {
                    [void][int]::TryParse([string]$gVal.Port, [ref]$gPort)
                    if ($gPort -lt 0 -or $gPort -gt 65535) { $gPort = 0 }
                }
                $gSsl = $false
                if ($gVal -and $gVal.PSObject.Properties['UseSSL'] -and $null -ne $gVal.UseSSL) {
                    $gSsl = [bool]$gVal.UseSSL
                }
                $store.Groups[$gName] = [ordered]@{
                    Hosts  = @($cleanHosts)
                    Port   = $gPort
                    UseSSL = $gSsl
                }
            }
        }
    } catch {}
    return $store
}

function Save-PSRPMHostsStore {
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$Store,
        [string]$Path = ""
    )
    $targetPath = Get-PSRPMHostsPath -CustomPath $Path
    if ([string]::IsNullOrWhiteSpace($targetPath)) { return "" }
    $parentDir = [System.IO.Path]::GetDirectoryName($targetPath)
    if (-not [string]::IsNullOrWhiteSpace($parentDir) -and -not [System.IO.Directory]::Exists($parentDir)) {
        [void][System.IO.Directory]::CreateDirectory($parentDir)
    }

    $cleanRecent = [System.Collections.Generic.List[Object]]::new()
    $seenR = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    if ($Store.ContainsKey('Recent') -and $null -ne $Store.Recent) {
        foreach ($r in @($Store.Recent)) {
            if ($cleanRecent.Count -ge 20) { break }
            $h = if ($r -is [System.Collections.IDictionary]) { ([string]$r['Host']).Trim() } elseif ($r -and $r.PSObject.Properties['Host']) { ([string]$r.Host).Trim() } else { "" }
            if ([string]::IsNullOrWhiteSpace($h) -or $h -notmatch '^[A-Za-z0-9\.\-_]+$' -or -not $seenR.Add($h)) { continue }
            $p = if ($r -is [System.Collections.IDictionary] -and $null -ne $r['Port']) { [int]$r['Port'] } elseif ($r -and $r.PSObject.Properties['Port']) { [int]$r.Port } else { 0 }
            if ($p -lt 0 -or $p -gt 65535) { $p = 0 }
            $s = if ($r -is [System.Collections.IDictionary] -and $null -ne $r['UseSSL']) { [bool]$r['UseSSL'] } elseif ($r -and $r.PSObject.Properties['UseSSL']) { [bool]$r.UseSSL } else { $false }
            $u = if ($r -is [System.Collections.IDictionary]) { [string]$r['LastUsedUtc'] } elseif ($r -and $r.PSObject.Properties['LastUsedUtc']) { [string]$r.LastUsedUtc } else { "" }
            $cleanRecent.Add([ordered]@{
                Host        = $h
                Port        = $p
                UseSSL      = $s
                LastUsedUtc = $u
            })
        }
    }

    $cleanGroups = [ordered]@{}
    if ($Store.ContainsKey('Groups') -and $Store.Groups -is [System.Collections.IDictionary]) {
        foreach ($gk in $Store.Groups.Keys) {
            $gName = ([string]$gk).Trim()
            if ([string]::IsNullOrWhiteSpace($gName) -or $gName.Length -gt 64) { continue }
            $gv = $Store.Groups[$gk]
            $groupTabs = @(Get-PSRPMStoredGroupTabs -Tabs $gv.Tabs)
            if ($groupTabs.Count -gt 0) {
                $cleanGroups[$gName] = [ordered]@{ Tabs = $groupTabs }
                continue
            }
            $hArr = [System.Collections.Generic.List[string]]::new()
            $seenG = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            $srcH = if ($gv -is [System.Collections.IDictionary] -and $gv.Contains('Hosts')) { @($gv['Hosts']) } elseif ($gv -and $gv.PSObject.Properties['Hosts']) { @($gv.Hosts) } else { @() }
            foreach ($sh in $srcH) {
                if ($hArr.Count -ge 10) { break }
                $ss = ([string]$sh).Trim()
                if (-not [string]::IsNullOrWhiteSpace($ss) -and $ss -match '^[A-Za-z0-9\.\-_]+$' -and $seenG.Add($ss)) {
                    $hArr.Add($ss)
                }
            }
            if ($hArr.Count -eq 0) { continue }
            $gp = if ($gv -is [System.Collections.IDictionary] -and $null -ne $gv['Port']) { [int]$gv['Port'] } elseif ($gv -and $gv.PSObject.Properties['Port']) { [int]$gv.Port } else { 0 }
            if ($gp -lt 0 -or $gp -gt 65535) { $gp = 0 }
            $gs = if ($gv -is [System.Collections.IDictionary] -and $null -ne $gv['UseSSL']) { [bool]$gv['UseSSL'] } elseif ($gv -and $gv.PSObject.Properties['UseSSL']) { [bool]$gv.UseSSL } else { $false }
            $cleanGroups[$gName] = [ordered]@{
                Hosts  = @($hArr)
                Port   = $gp
                UseSSL = $gs
            }
        }
    }

    $outObj = [ordered]@{
        Version = 1
        Recent  = @($cleanRecent)
        Groups  = $cleanGroups
    }
    $jsonText  = ConvertTo-Json -InputObject $outObj -Depth 5
    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
    $tmpPath   = "$targetPath.tmp"
    [System.IO.File]::WriteAllText($tmpPath, $jsonText, $utf8NoBom)
    [System.IO.File]::Copy($tmpPath, $targetPath, $true)
    try { [System.IO.File]::Delete($tmpPath) } catch {}
    return $targetPath
}

function Add-PSRPMRecentHost {
    param(
        [string]$ComputerName,
        [int]$Port = 0,
        [bool]$UseSSL = $false,
        [string]$Path = ""
    )
    $hClean = ([string]$ComputerName).Trim()
    if ([string]::IsNullOrWhiteSpace($hClean) -or $hClean -notmatch '^[A-Za-z0-9\.\-_]+$') { return }
    $st = Read-PSRPMHostsStore -Path $Path
    $newList = [System.Collections.Generic.List[Object]]::new()
    $newList.Add([ordered]@{
        Host        = $hClean
        Port        = $Port
        UseSSL      = $UseSSL
        LastUsedUtc = [DateTime]::UtcNow.ToString("o", [Globalization.CultureInfo]::InvariantCulture)
    })
    foreach ($ex in $st.Recent) {
        if ($newList.Count -ge 20) { break }
        if ([string]$ex['Host'] -ne $hClean) {
            $newList.Add($ex)
        }
    }
    $st.Recent = $newList
    [void](Save-PSRPMHostsStore -Store $st -Path $Path)
}

function Test-PSRPMWinRmPreflight {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ComputerName,
        [int]$Port = 0,
        [bool]$UseSSL = $false,
        [int]$TimeoutMs = 1500
    )
    $target = ([string]$ComputerName).Trim()
    $effPort = if ($Port -gt 0 -and $Port -le 65535) { $Port } elseif ($UseSSL) { 5986 } else { 5985 }
    $lines = [System.Collections.Generic.List[string]]::new()
    $dnsOk = $false
    $tcpOk = $false
    $resolvedIps = @()

    if ([string]::IsNullOrWhiteSpace($target) -or $target -notmatch '^[A-Za-z0-9\.\-_]+$') {
        return @{
            Success     = $false
            Category    = "InvalidHost"
            DnsOk       = $false
            TcpOk       = $false
            Port        = $effPort
            FixCommand  = ""
            Summary     = "Invalid computer name '$ComputerName'."
        }
    }

    # 1. DNS Resolution
    try {
        $addrs = [System.Net.Dns]::GetHostAddresses($target)
        if ($addrs -and $addrs.Count -gt 0) {
            $dnsOk = $true
            $resolvedIps = @($addrs | ForEach-Object { $_.IPAddressToString } | Select-Object -First 3)
            $lines.Add("[OK]   DNS: Resolved '$target' -> $($resolvedIps -join ', ')")
        } else {
            $lines.Add("[FAIL] DNS: No IP addresses returned for '$target'.")
        }
    } catch {
        $lines.Add("[FAIL] DNS: Could not resolve '$target' ($($_.Exception.Message)).")
    }

    # 2. TCP WinRM Port Probe (non-blocking with strict TimeoutMs)
    if ($dnsOk) {
        $tcp = [System.Net.Sockets.TcpClient]::new()
        $ar  = $null
        try {
            $ar = $tcp.BeginConnect($target, $effPort, $null, $null)
            if ($ar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) {
                try {
                    $tcp.EndConnect($ar)
                    $tcpOk = [bool]$tcp.Connected
                } catch {}
            }
        } catch {}
        finally {
            if ($ar -and $ar.AsyncWaitHandle) { try { $ar.AsyncWaitHandle.Close() } catch {} }
            try { $tcp.Close() } catch {}
        }
        if ($tcpOk) {
            $lines.Add("[OK]   TCP: Port $effPort ($(if ($UseSSL) { 'HTTPS/SSL' } else { 'HTTP' })) is reachable on '$target'.")
        } else {
            $lines.Add("[FAIL] TCP: Port $effPort ($(if ($UseSSL) { 'HTTPS/SSL' } else { 'HTTP' })) unreachable on '$target' (${TimeoutMs}ms timeout).")
        }
    }

    # 3. Local TrustedHosts inspection (caught cleanly if non-elevated)
    $thNote = ""
    $thMissingForIp = $false
    $isIpTarget = ($target -match '^\d{1,3}(\.\d{1,3}){3}$')
    try {
        $thItem = Get-Item -Path 'WSMan:\localhost\Client\TrustedHosts' -ErrorAction Stop
        $thVal = ([string]$thItem.Value).Trim()
        if ([string]::IsNullOrWhiteSpace($thVal)) {
            $thNote = "TrustedHosts: (empty)"
            if ($isIpTarget) { $thMissingForIp = $true }
        } else {
            $thNote = "TrustedHosts: $thVal"
            if ($isIpTarget -and $thVal -ne '*') {
                $parts = @($thVal.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_.Length -gt 0 })
                $matchedTh = $false
                foreach ($tp in $parts) {
                    if ($target -like $tp) { $matchedTh = $true; break }
                }
                if (-not $matchedTh) { $thMissingForIp = $true }
            }
        }
        $lines.Add("[INFO] $thNote")
    } catch {
        $thNote = "TrustedHosts: Unable to read locally (requires elevated PowerShell)."
        $lines.Add("[INFO] $thNote")
    }

    $category = "AuthOrWinRmConfig"
    $fixCmd   = "Enable-PSRemoting -Force"
    if (-not $dnsOk) {
        $category = "DnsFailed"
        $fixCmd   = "Resolve-DnsName '$target'"
        $lines.Add("Root Cause: Hostname did not resolve via DNS. Check spelling, DNS suffix, or try IP address.")
    } elseif (-not $tcpOk) {
        $category = "PortUnreachable"
        $fixCmd   = "Enable-PSRemoting -Force; Enable-NetFirewallRule -DisplayGroup 'Windows Remote Management'"
        $lines.Add("Root Cause: WinRM service is not listening or TCP $effPort is blocked by firewall on '$target'.")
    } elseif ($thMissingForIp) {
        $category = "TrustedHostsMissing"
        $fixCmd   = "Set-Item WSMan:\localhost\Client\TrustedHosts -Value '$target' -Concatenate -Force"
        $lines.Add("Root Cause: Connecting by IP address requires '$target' in local TrustedHosts (or HTTPS/Kerberos hostname).")
    } else {
        $category = "AuthOrWinRmConfig"
        $fixCmd   = "Test-WSMan -ComputerName '$target'"
        $lines.Add("Root Cause: Network & TCP $effPort are reachable; failure is likely credentials, Kerberos/SPN, or WinRM permissions.")
    }

    return @{
        Success          = ($dnsOk -and $tcpOk)
        Category         = $category
        DnsOk            = $dnsOk
        TcpOk            = $tcpOk
        Port             = $effPort
        TrustedHostsNote = $thNote
        FixCommand       = $fixCmd
        Summary          = ($lines -join "`r`n")
    }
}

function Resolve-PSRPMComputerTargets {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [string[]]$ComputerName,

        [Parameter(Mandatory = $false)]
        [int]$MaxCount = 10
    )

    $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $resolved = [System.Collections.Generic.List[string]]::new()
    if ($null -ne $ComputerName) {
        foreach ($rawItem in $ComputerName) {
            if ($null -eq $rawItem) { continue }
            $parts = $rawItem -split '[,;]'
            foreach ($p in $parts) {
                $trimmed = if ($null -ne $p) { $p.Trim() } else { "" }
                if (-not [string]::IsNullOrWhiteSpace($trimmed)) {
                    if ($seen.Add($trimmed)) {
                        [void]$resolved.Add($trimmed)
                    }
                }
            }
        }
    }

    if ($resolved.Count -eq 0) {
        throw "Target computer name cannot be empty."
    }
    if ($MaxCount -gt 0 -and $resolved.Count -gt $MaxCount) {
        throw "PSRPM supports a maximum of $MaxCount target computers per window (received $($resolved.Count))."
    }

    return @{
        Targets = [string[]]$resolved.ToArray()
    }
}

function Set-PSRPMProcessHoverStyle {
    param(
        [System.Windows.Window]$Window,
        [System.Windows.Controls.DataGrid]$Grid,
        [System.Windows.Controls.DataGridColumn]$Column
    )

    $tip = [PSRPMProcessHoverToolTip]::new()
    $timer = [System.Windows.Threading.DispatcherTimer]::new(
        [System.Windows.Threading.DispatcherPriority]::Normal, $Grid.Dispatcher)
    $hover = @{ Cell = $null }
    $showDelay = [TimeSpan]::FromMilliseconds(150)
    $showDuration = [TimeSpan]::FromSeconds(60)

    $restartHover = {
        # A recycled cell may stay under the pointer while its process changes.
        $tip.IsOpen = $false
        $timer.Stop()
        $timer.Interval = $showDelay
        $timer.Start()
    }.GetNewClosure()
    $onContextChanged = [System.Windows.DependencyPropertyChangedEventHandler]({
        & $restartHover
    }.GetNewClosure())

    $clearHover = {
        $timer.Stop()
        $tip.IsOpen = $false
        $tip.PlacementTarget = $null
        if ($null -ne $hover.Cell) {
            $hover.Cell.remove_DataContextChanged($onContextChanged)
            $hover.Cell = $null
        }
    }.GetNewClosure()

    $timer.add_Tick({
        $timer.Stop()
        $cell = $hover.Cell
        if ($tip.IsOpen -or $null -eq $cell -or -not $cell.IsMouseOver -or
            -not $Window.IsActive -or $null -eq $cell.DataContext) {
            & $clearHover
            return
        }
        $tip.PlacementTarget = $cell
        $tip.IsOpen = $true
        $timer.Interval = $showDuration
        $timer.Start()
    }.GetNewClosure())

    # Track actual cell boundaries instead of the tooltip service's popup safe area.
    $onEnter = [System.Windows.Input.MouseEventHandler]({
        param($sender, $eventArgs)
        & $clearHover
        $hover.Cell = $sender
        $sender.add_DataContextChanged($onContextChanged)
        & $restartHover
    }.GetNewClosure())
    $onLeave = [System.Windows.Input.MouseEventHandler]({
        param($sender, $eventArgs)
        if ([Object]::ReferenceEquals($sender, $hover.Cell)) { & $clearHover }
    }.GetNewClosure())

    $style = [System.Windows.Style]::new([System.Windows.Controls.DataGridCell], $Grid.CellStyle)
    $style.Setters.Add([System.Windows.EventSetter]::new([System.Windows.UIElement]::MouseEnterEvent, $onEnter))
    $style.Setters.Add([System.Windows.EventSetter]::new([System.Windows.UIElement]::MouseLeaveEvent, $onLeave))
    $Column.CellStyle = $style
    $Grid.add_PreviewMouseDown({ & $clearHover }.GetNewClosure())
    $Grid.add_PreviewMouseWheel({ & $clearHover }.GetNewClosure())
    $Window.add_Deactivated({ & $clearHover }.GetNewClosure())
    $Window.add_Closed({ & $clearHover }.GetNewClosure())
}

function Start-PSRPM {
    <#
    .SYNOPSIS
        Launches PowerShell Remote Process Manager (PSRPM) with a real-time hierarchical Tree-Grid UI.
    .DESCRIPTION
        Launches PSRPM locally by default (zero WinRM or Administrator prerequisites when invoked
        without -ComputerName), or connects to one or more remote Windows computers via WinRM (-ComputerName,
        up to 10 targets) with near-zero remote CPU/memory footprint (<2-5ms per tick via native
        NtQuerySystemInformation and differential GZIP JSON telemetry). When multiple targets are passed,
        only the first host connects on launch while additional hosts open as Not Connected dormant tabs
        that connect lazily when selected.
        By default, PSRPM launches in a separate STA PowerShell process so your terminal prompt
        remains unlocked; pass -InProcess to host the window in the calling PowerShell process.
    .PARAMETER ComputerName
        One or more target remote hostnames or IP addresses for WinRM mode (up to 10; comma-separated
        strings or string arrays are supported). When omitted (along with -Credential, -Port, and -UseSSL),
        PSRPM starts in Local-Only Mode automatically. Passing '-ComputerName localhost' explicitly
        tests/connects over WinRM loopback unless -LocalOnly is also specified.
    .PARAMETER Credential
        Optional PSCredential for authenticating the WinRM PSSession.
    .PARAMETER Port
        Optional custom WinRM port (defaults to 5985 for HTTP or 5986 for SSL).
    .PARAMETER UseSSL
        Use HTTPS transport for the WinRM PSSession.
    .PARAMETER RefreshIntervalMs
        Telemetry polling interval in milliseconds (250 to 60000). Defaults to 1000ms.
    .PARAMETER LocalOnly
        Monitor this computer without creating a WinRM PSSession.
        Also active automatically when Start-PSRPM is called with no remote connection parameters.
    .PARAMETER InProcess
        Host PSRPM in the calling PowerShell process until the window closes. Alias: -Wait.
        By default, PSRPM launches in a separate STA PowerShell process and returns the prompt immediately.
    .PARAMETER NoWait
        Legacy switch retained for backwards compatibility (non-blocking background launch is now
        the default whenever -InProcess is omitted). Alias: -Background.
    .PARAMETER Defaults
        Skip loading saved preferences from %LOCALAPPDATA%\PSRPM\preferences.json for this session
        and start with built-in factory defaults (saved config on disk is left untouched).
        Aliases: -Default, -NoConfig, -NoPreferences.
    .EXAMPLE
        Start-PSRPM
    .EXAMPLE
        Start-PSRPM -ComputerName "SRV-PROD-01" -Credential (Get-Credential)
    .EXAMPLE
        Start-PSRPM -ComputerName "SRV-01", "SRV-02", "SRV-03"
    .EXAMPLE
        Start-PSRPM -LocalOnly
    .EXAMPLE
        Start-PSRPM -LocalOnly -InProcess
    .EXAMPLE
        Start-PSRPM -Defaults
    #>
    [CmdletBinding()]
    param(
        [Parameter(Position = 0, Mandatory = $false)]
        [ValidateNotNullOrEmpty()]
        [string[]]$ComputerName = @("localhost"),

        [Parameter(Mandatory = $false)]
        [System.Management.Automation.PSCredential]$Credential,

        [Parameter(Mandatory = $false)]
        [int]$Port = 0,

        [Parameter(Mandatory = $false)]
        [switch]$UseSSL,

        [Parameter(Mandatory = $false)]
        [ValidateRange(250, 60000)]
        [int]$RefreshIntervalMs = 1000,

        [Parameter(Mandatory = $false)]
        [Alias("Local")]
        [switch]$LocalOnly,

        [Parameter(Mandatory = $false)]
        [Alias("Wait")]
        [switch]$InProcess,

        [Parameter(Mandatory = $false)]
        [Alias("Background")]
        [switch]$NoWait,

        [Parameter(Mandatory = $false)]
        [ValidateSet("Light", "Dark", "TokyoNight", "TokyoNightLight", "Classic", "HighContrast")]
        [string]$Theme = "Light",

        [Parameter(Mandatory = $false)]
        [switch]$Dark,

        [Parameter(Mandatory = $false)]
        [Alias("Topmost")]
        [switch]$AlwaysOnTop,

        [Parameter(Mandatory = $false)]
        [string]$IconPath,

        [Parameter(Mandatory = $false)]
        [Alias("Default", "NoConfig", "NoPreferences")]
        [switch]$Defaults
    )

    if ($PSVersionTable.PSEdition -ne 'Desktop') {
        throw "PSRPM requires Windows PowerShell 5.1 ('Desktop' edition). Current PowerShell edition is '$($PSVersionTable.PSEdition)' ($($PSVersionTable.PSVersion)). Please launch PSRPM from powershell.exe."
    }

    $hasExplicitWinRmTarget = $PSBoundParameters.ContainsKey("ComputerName") -or
        $PSBoundParameters.ContainsKey("Credential") -or
        ($Port -gt 0) -or
        [bool]$UseSSL
    $isLocalMode = [bool]$LocalOnly -or (-not $hasExplicitWinRmTarget)
    $session = $null

    if ([bool]$LocalOnly -and $PSBoundParameters.ContainsKey("ComputerName")) {
        $localCheckRes = Resolve-PSRPMComputerTargets -ComputerName $ComputerName -MaxCount 10
        if ($localCheckRes.Targets.Count -gt 1) {
            throw "-LocalOnly cannot be combined with multiple -ComputerName targets."
        }
    }

    $resolvedTargets = @(if ($isLocalMode) {
        [string]$env:COMPUTERNAME
    } else {
        (Resolve-PSRPMComputerTargets -ComputerName $ComputerName -MaxCount 10).Targets
    })
    $primaryTarget = [string]$resolvedTargets[0]
    $dormantHosts  = if ($resolvedTargets.Count -gt 1) { @($resolvedTargets[1..($resolvedTargets.Count - 1)]) } else { @() }
    $targetLabel   = $primaryTarget
    $launchSummary = if ($dormantHosts.Count -gt 0) { "$primaryTarget (+$($dormantHosts.Count) dormant)" } else { $primaryTarget }

    # 0. Set Explicit AppUserModelID to prevent Windows Taskbar from grouping under powershell.exe
    try {
        if (([System.Management.Automation.PSTypeName]'PSRPM.Shell32Native').Type) {
            [void][PSRPM.Shell32Native]::SetCurrentProcessExplicitAppUserModelID("PSRPM.RemoteProcessManager.1.0")
        }
    } catch {}

    # Use the child process's main STA runspace for WPF and its PowerShell view models.
    if (-not [bool]$InProcess) {
        $bound = @{}
        foreach ($k in $PSBoundParameters.Keys) {
            if ($k -notin @("InProcess", "NoWait", "Background")) {
                $value = $PSBoundParameters[$k]
                if ($value -is [System.Management.Automation.SwitchParameter]) {
                    $value = [bool]$value
                }
                $bound[$k] = $value
            }
        }
        $bound["InProcess"] = $true

        $bootstrap = {
            try {
                $reader = [IO.StreamReader]::new([Console]::OpenStandardInput(), [Text.Encoding]::UTF8)
                try { $launchXml = $reader.ReadToEnd() } finally { $reader.Dispose() }
                $launch = [System.Management.Automation.PSSerializer]::Deserialize($launchXml)
                Import-Module -Name $launch.ModulePath -ErrorAction Stop
                $launchParams = $launch.Parameters
                Start-PSRPM @launchParams
            } catch {
                Add-Type -AssemblyName PresentationFramework -ErrorAction Stop
                [void][System.Windows.MessageBox]::Show(
                    $_.Exception.Message, 'PSRPM - Startup Error',
                    [System.Windows.MessageBoxButton]::OK, [System.Windows.MessageBoxImage]::Error)
                exit 1
            }
        }
        # Standard input keeps arguments off the command line. CLIXML protects credentials with DPAPI.
        $launchXml = [System.Management.Automation.PSSerializer]::Serialize(@{
            ModulePath = Join-Path $PSScriptRoot "PSRPM.psd1"
            Parameters = $bound
        })
        $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
        $startInfo.FileName = Join-Path $PSHOME "powershell.exe"
        $startInfo.Arguments = '-NoProfile -STA -Command "' + $bootstrap.ToString().Trim() + '"'
        $startInfo.UseShellExecute = $false
        $startInfo.CreateNoWindow = $true
        $startInfo.RedirectStandardInput = $true
        $child = [System.Diagnostics.Process]::Start($startInfo)
        try {
            $launchBytes = [Text.Encoding]::UTF8.GetBytes($launchXml)
            $child.StandardInput.BaseStream.Write($launchBytes, 0, $launchBytes.Length)
        } finally {
            try { $child.StandardInput.Close() } finally { $child.Dispose() }
        }

        Write-Host "[PSRPM] Starting in background (Target: $launchSummary). Terminal remains unlocked (use -InProcess to run in this PowerShell process)." -ForegroundColor Green
        return
    }

    # 1. Establish Persistent Remote PSSession for Primary Host Only (dormant hosts connect lazily on tab click)
    $initConnState = if ($isLocalMode) { "LocalMode" } else { "Connected" }
    $initConnError = ""
    if (-not $isLocalMode) {
        try {
            Write-Host "[PSRPM] Connecting to '$primaryTarget' via WinRM..." -ForegroundColor Cyan
            $so = New-PSSessionOption -OpenTimeout 10000 -OperationTimeout 30000 -CancelTimeout 5000 -NoMachineProfile
            $sessParams = @{
                ComputerName  = $primaryTarget
                SessionOption = $so
                ErrorAction   = 'Stop'
            }
            if ($Credential) { $sessParams['Credential'] = $Credential }
            if ($Port -gt 0) { $sessParams['Port'] = $Port }
            if ($UseSSL)     { $sessParams['UseSSL'] = $true }

            $session = New-PSSession @sessParams
        } catch {
            $errMsg = $_.Exception.Message
            if ($resolvedTargets.Count -gt 1) {
                $session = $null
                $initConnState = "Disconnected"
                $initConnError = $errMsg
                Write-Warning "[PSRPM] Initial connection to '$primaryTarget' failed ($errMsg). Opening window with '$primaryTarget' marked Offline."
            } elseif ($primaryTarget -in @("localhost", "127.0.0.1", ".", $env:COMPUTERNAME)) {
                $ans = [System.Windows.MessageBox]::Show(
                    "Could not establish a WinRM loopback session to '$primaryTarget':`n`n$errMsg`n`nWould you like to continue in Local-Only Mode (zero WinRM/Admin required)?`nTip: Running 'Start-PSRPM' without -ComputerName starts in Local-Only Mode automatically.",
                    "PSRPM - WinRM Connection Fallback",
                    [System.Windows.MessageBoxButton]::YesNo,
                    [System.Windows.MessageBoxImage]::Question
                )
                if ($ans -eq [System.Windows.MessageBoxResult]::Yes) {
                    $isLocalMode   = $true
                    $initConnState = "LocalMode"
                    $targetLabel   = $env:COMPUTERNAME
                } else {
                    return
                }
            } else {
                [System.Windows.MessageBox]::Show(
                    "Failed to connect to remote computer '$primaryTarget' via WinRM:`n`n$errMsg`n`nTip: Launch without -ComputerName (or pass -LocalOnly) for Local-Only Mode, then use File -> Connect to Remote Computer.",
                    "PSRPM - WinRM Connection Error",
                    [System.Windows.MessageBoxButton]::OK,
                    [System.Windows.MessageBoxImage]::Error
                ) | Out-Null
                return
            }
        }
    }

    # 2. Load MainWindow.xaml
    $uiDir = Join-Path $PSScriptRoot "UI"
    $mainXamlPath       = Join-Path $uiDir "MainWindow.xaml"
    $propXamlPath       = Join-Path $uiDir "PropertiesWindow.xaml"
    $connXamlPath       = Join-Path $uiDir "ConnectDialog.xaml"
    $sysInfoXamlPath    = Join-Path $uiDir "SystemInfoWindow.xaml"
    $helpXamlPath       = Join-Path $uiDir "HelpWindow.xaml"
    $svcDetailXamlPath  = Join-Path $uiDir "ServiceDetailWindow.xaml"
    $findHandleXamlPath = Join-Path $uiDir "FindHandleWindow.xaml"
    $selectColsXamlPath = Join-Path $uiDir "SelectColumnsWindow.xaml"
    $lifetimeXamlPath   = Join-Path $uiDir "ProcessLifetimeWindow.xaml"
    $affinityXamlPath   = Join-Path $uiDir "AffinityDialog.xaml"
    $dumpMgrXamlPath    = Join-Path $uiDir "DumpManagerWindow.xaml"

    $xamlBytes = [System.IO.File]::ReadAllBytes($mainXamlPath)
    $msXaml = [System.IO.MemoryStream]::new($xamlBytes)
    $window = [System.Windows.Markup.XamlReader]::Load($msXaml)
    $msXaml.Close()

    $window.Title = "PSRPM - PowerShell Remote Process Manager [$targetLabel]"

    # Resolve and Attach Application Window & Taskbar Icon (Custom via -IconPath or Default Assets/psrpm.ico)
    $appIconFrame = $null
    $resolvedIconPath = $null
    if ($IconPath -and [System.IO.File]::Exists($IconPath)) {
        $resolvedIconPath = (Resolve-Path -LiteralPath $IconPath).Path
    } else {
        $defaultIco = Join-Path $PSScriptRoot "Assets\psrpm.ico"
        if ([System.IO.File]::Exists($defaultIco)) {
            $resolvedIconPath = $defaultIco
        }
    }
    if ($resolvedIconPath) {
        try {
            $icoBytes = [System.IO.File]::ReadAllBytes($resolvedIconPath)
            $msIco = [System.IO.MemoryStream]::new($icoBytes)
            $appIconFrame = [System.Windows.Media.Imaging.BitmapFrame]::Create(
                $msIco,
                [System.Windows.Media.Imaging.BitmapCreateOptions]::None,
                [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
            )
            $appIconFrame.Freeze()
            $msIco.Close()
            $window.Icon = $appIconFrame
        } catch {}
    }

    # Pre-load high-resolution frozen 256px logo for the loading overlay and Help/About dialog
    $appLogo256 = $appIconFrame
    $logo256Path = Join-Path (Join-Path $PSScriptRoot "Assets") "psrpm_256.png"
    if ([System.IO.File]::Exists($logo256Path)) {
        try {
            $lBytes = [System.IO.File]::ReadAllBytes($logo256Path)
            $lMs = [System.IO.MemoryStream]::new($lBytes)
            $lBmp = [System.Windows.Media.Imaging.BitmapImage]::new()
            $lBmp.BeginInit()
            $lBmp.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
            $lBmp.StreamSource = $lMs
            $lBmp.EndInit()
            $lBmp.Freeze()
            $lMs.Dispose()
            $appLogo256 = $lBmp
        } catch {}
    }
    if ($appLogo256) {
        $imgProcLoad = $window.FindName("ImgProcLoadingIcon")
        if ($imgProcLoad) { $imgProcLoad.Source = $appLogo256 }
    }

    # 3. Initialize ObservableCollections & Summary ViewModel
    $processCollection  = [PSRPMProcessCollection]::new()
    $servicesCollection = [System.Collections.ObjectModel.ObservableCollection[Object]]::new()
    $hostTabsCollection = [System.Collections.ObjectModel.ObservableCollection[Object]]::new()
    $summaryVm          = [SystemSummaryViewModel]::new()
    $summaryVm.SetPollingIntervalMs([int]$RefreshIntervalMs)

    $gridProcesses       = $window.FindName("GridProcesses")
    $gridServices        = $window.FindName("GridServices")
    $summaryBar          = $window.FindName("SummaryBar")
    $mainMenuBar         = $window.FindName("MainMenuBar")
    $mainStatusBar       = $window.FindName("MainStatusBar")
    $miniMonitorBar      = $window.FindName("MiniMonitorBar")
    $miniStatusDot       = $window.FindName("MiniStatusDot")
    $txtMiniHostName     = $window.FindName("TxtMiniHostName")
    $txtMiniSearch       = $window.FindName("TxtMiniSearch")
    $btnClearMiniSearch  = $window.FindName("BtnClearMiniSearch")
    $btnMiniPause        = $window.FindName("BtnMiniPause")
    $btnExitMiniMonitor  = $window.FindName("BtnExitMiniMonitor")
    $menuLayoutStandard  = $window.FindName("MenuLayoutStandard")
    $menuLayoutCompact   = $window.FindName("MenuLayoutCompact")
    $menuLayoutMini      = $window.FindName("MenuLayoutMini")
    $rootScaleTransform  = $window.FindName("RootScaleTransform")
    $menuScaleZoomIn     = $window.FindName("MenuScaleZoomIn")
    $menuScaleZoomOut    = $window.FindName("MenuScaleZoomOut")
    $menuScaleReset      = $window.FindName("MenuScaleReset")
    $menuScale75         = $window.FindName("MenuScale75")
    $menuScale100        = $window.FindName("MenuScale100")
    $menuScale125        = $window.FindName("MenuScale125")
    $menuScale150        = $window.FindName("MenuScale150")
    $menuScale175        = $window.FindName("MenuScale175")
    $menuScale200        = $window.FindName("MenuScale200")
    $txtLogConsole       = $window.FindName("TxtLogConsole")
    $logPane             = $window.FindName("LogPane")
    $hostTabsList        = $window.FindName("HostTabsList")

    $gridProcesses.ItemsSource = $processCollection
    $gridServices.ItemsSource  = $servicesCollection
    $summaryBar.DataContext    = $summaryVm
    if ($miniMonitorBar) { $miniMonitorBar.DataContext = $summaryVm }
    if ($txtMiniHostName) {
        $txtMiniHostName.Text    = $targetLabel
        $txtMiniHostName.ToolTip = $targetLabel
    }
    if ($hostTabsList) { $hostTabsList.ItemsSource = $hostTabsCollection }

    $initialTabId = [guid]::NewGuid().ToString("N")
    $initialTransport = if ($isLocalMode) { "LOCAL" } elseif ([bool]$UseSSL) { "WINRM-SSL" } else { "WINRM" }
    $initialTabVm = [HostTabItemViewModel]::new($initialTabId, $targetLabel, $targetLabel, $initialTransport, $isLocalMode, $summaryVm)
    $initialTabVm.Port      = if ($isLocalMode) { 0 } else { [int]$Port }
    $initialTabVm.UseSSL    = if ($isLocalMode) { $false } else { [bool]$UseSSL }
    $initialTabVm.ConnState = $initConnState
    $hasMultipleInitTabs = ($dormantHosts.Count -gt 0)
    $initialTabVm.UpdateVisualState($true, $false, $hasMultipleInitTabs, $initConnState, $false, 0)
    $hostTabsCollection.Add($initialTabVm)
    $script:ActiveHostTab = $initialTabVm

    $dormantEngineTargets = [System.Collections.Generic.List[Object]]::new()
    if (-not $isLocalMode -and $dormantHosts.Count -gt 0) {
        foreach ($dh in $dormantHosts) {
            $dhTabId = [guid]::NewGuid().ToString("N")
            $dhSumVm = [SystemSummaryViewModel]::new()
            $dhSumVm.SetPollingIntervalMs([int]$RefreshIntervalMs)
            $dhTabVm = [HostTabItemViewModel]::new($dhTabId, $dh, $dh, $initialTransport, $false, $dhSumVm)
            $dhTabVm.Port      = [int]$Port
            $dhTabVm.UseSSL    = [bool]$UseSSL
            $dhTabVm.ConnState = "NotConnected"
            $dhTabVm.UpdateVisualState($false, $false, $true, "NotConnected", $false, 0)
            $hostTabsCollection.Add($dhTabVm)
            $dormantEngineTargets.Add(@{
                TabId        = $dhTabId
                ComputerName = $dh
                Target       = $dh
                IsLocal      = $false
                Credential   = $Credential
                Port         = [int]$Port
                UseSSL       = [bool]$UseSSL
            })
        }
    }

    # Helper: Append Audit Entry to Activity Log Console
    $writeAuditLog = {
        param([string]$category, [string]$message)
        if ($txtLogConsole) {
            $ts = (Get-Date).ToString("HH:mm:ss.fff")
            $lineStr = "[$ts] [$category] $message`r`n"
            $autoScrollOn = if ($null -ne $stateContainer -and $stateContainer.ContainsKey('LogAutoScroll')) {
                [bool]$stateContainer.LogAutoScroll -and (($txtLogConsole.ViewportHeight -le 0) -or ($txtLogConsole.ExtentHeight -le $txtLogConsole.ViewportHeight) -or (($txtLogConsole.VerticalOffset + $txtLogConsole.ViewportHeight) -ge ($txtLogConsole.ExtentHeight - 24.0)))
            } else {
                ($txtLogConsole.ViewportHeight -le 0) -or ($txtLogConsole.ExtentHeight -le $txtLogConsole.ViewportHeight) -or (($txtLogConsole.VerticalOffset + $txtLogConsole.ViewportHeight) -ge ($txtLogConsole.ExtentHeight - 24.0))
            }
            try {
                if ($null -ne $stateContainer) { $stateContainer.IsAppendingLog = $true }
                if ($autoScrollOn) {
                    if ($txtLogConsole.Text.Length -gt 72000) {
                        $txtLogConsole.Text = $txtLogConsole.Text.Substring($txtLogConsole.Text.Length - 48000)
                    }
                    $txtLogConsole.AppendText($lineStr)
                    $txtLogConsole.ScrollToEnd()
                } else {
                    if ($txtLogConsole.Text.Length -gt 192000) {
                        $savedOffset = $txtLogConsole.VerticalOffset
                        $txtLogConsole.Text = $txtLogConsole.Text.Substring($txtLogConsole.Text.Length - 144000)
                        $txtLogConsole.ScrollToVerticalOffset([Math]::Max(0.0, $savedOffset - 1200.0))
                    }
                    $txtLogConsole.AppendText($lineStr)
                }
            } finally {
                if ($null -ne $stateContainer) { $stateContainer.IsAppendingLog = $false }
            }
        }
    }

    $prefLoadResult = Read-PSRPMPreferences -UseDefaults:$Defaults
    $savedPrefs     = $prefLoadResult.Preferences
    if (-not $PSBoundParameters.ContainsKey('RefreshIntervalMs') -and $savedPrefs -and $savedPrefs.RefreshIntervalMs -ge 250) {
        $RefreshIntervalMs = [int]$savedPrefs.RefreshIntervalMs
    }

    &$writeAuditLog "INIT" "PSRPM initialized for target '$targetLabel' (Mode: $(if ($isLocalMode) { 'LocalOnly' } else { 'WinRM PSSession' }), Interval: ${RefreshIntervalMs}ms)."
    if ($initConnError) {
        &$writeAuditLog "ERROR" "Initial connection to '$targetLabel' failed: $initConnError (Press F5 to retry or double-click the tab to edit connection settings)."
    }
    if ($dormantEngineTargets.Count -gt 0) {
        &$writeAuditLog "INIT" "Added $($dormantEngineTargets.Count) dormant host tab(s) as Not Connected (connects lazily when clicked)."
    }
    if ($prefLoadResult.SkippedDisk) {
        &$writeAuditLog "PREFS" "Skipped saved preferences (-Defaults specified); using factory defaults (saved config on disk left untouched)."
    } elseif ($prefLoadResult.HadParseError) {
        &$writeAuditLog "WARN" "Ignoring malformed preferences file '$($prefLoadResult.Path)'; using factory defaults."
    } elseif ($prefLoadResult.LoadedFromDisk) {
        &$writeAuditLog "PREFS" "Loaded saved user preferences from '$($prefLoadResult.Path)'."
    }

    $initConnConfig = @{
        ComputerName = $targetLabel
        IsLocal      = $isLocalMode
        Credential   = $Credential
        Port         = if ($isLocalMode) { 0 } else { [int]$Port }
        UseSSL       = if ($isLocalMode) { $false } else { [bool]$UseSSL }
    }

    # 4. Start Background Runspace Engine
    $engineHandle = Start-PSRPMEngine `
        -PSSession $session `
        -Window $window `
        -ProcessCollection $processCollection `
        -ServicesCollection $servicesCollection `
        -SummaryViewModel $summaryVm `
        -CollectorScript $script:PSRPMCollectorScriptBlock `
        -InspectorScript $script:PSRPMDeepInspectorScriptBlock `
        -ActionScript $script:PSRPMActionScriptBlock `
        -IntervalMs $RefreshIntervalMs `
        -IsLocal $isLocalMode `
        -TargetName $targetLabel `
        -InitialTabId $initialTabId `
        -LogConsole $txtLogConsole `
        -InitialConnectionConfig $initConnConfig `
        -DormantTargets $dormantEngineTargets.ToArray() `
        -InitialConnectionState $initConnState `
        -InitialConnectionError $initConnError

    $stateContainer = $engineHandle.StateContainer
    $initialTabVm.ProcessMap     = $engineHandle.ProcessMap
    $initialTabVm.ServicesMap    = $engineHandle.ServicesMap
    $initialTabVm.PidServicesMap = $engineHandle.PidServicesMap

    $refreshAllHostTabVisuals = {
        $canClose = ($hostTabsCollection.Count -gt 1)
        $curThemeMode = if ($stateContainer.CurrentTheme) { [string]$stateContainer.CurrentTheme } elseif ([bool]$stateContainer.IsDarkTheme) { "Dark" } else { "Light" }
        $isPausedNow = [bool]$stateContainer.IsPaused
        $rttNow = [int]$stateContainer.PollLatencyMs
        foreach ($tVm in $hostTabsCollection) {
            $isAct = ($tVm -eq $script:ActiveHostTab)
            $tState = if ($isAct) {
                [string]$stateContainer.ConnectionState
            } elseif ($tVm.ConnState) {
                [string]$tVm.ConnState
            } elseif ($tVm.IsLocal) {
                "LocalMode"
            } else {
                "Connected"
            }
            if ($isAct) { $tVm.ConnState = $tState }
            $tVm.UpdateVisualState($isAct, $curThemeMode, $canClose, $tState, $isPausedNow, $rttNow)
        }
    }

    $stateContainer.OnActiveTabStatusSync = {
        if (-not $script:ActiveHostTab) { return }
        $canClose = ($hostTabsCollection.Count -gt 1)
        $curThemeMode = if ($stateContainer.CurrentTheme) { [string]$stateContainer.CurrentTheme } elseif ([bool]$stateContainer.IsDarkTheme) { "Dark" } else { "Light" }
        $curState = [string]$stateContainer.ConnectionState
        $script:ActiveHostTab.ConnState = $curState
        $script:ActiveHostTab.UpdateVisualState($true, $curThemeMode, $canClose, $curState, [bool]$stateContainer.IsPaused, [int]$stateContainer.PollLatencyMs)
    }

    $stateContainer.OnSessionStateChanged = {
        param([hashtable]$ev)
        if (-not $ev -or -not $ev.TabId) { return }
        $evTabId = [string]$ev.TabId
        $targetTab = $null
        foreach ($tVm in $hostTabsCollection) {
            if ($tVm.TabId -eq $evTabId) {
                $targetTab = $tVm
                break
            }
        }
        if ($targetTab) {
            $newState = [string]$ev.ConnState
            $targetTab.ConnState = $newState
            $isAct = ($targetTab -eq $script:ActiveHostTab)
            if ($isAct) {
                $stateContainer.ConnectionState = $newState
                if ($window) {
                    $window.Title = "PSRPM - PowerShell Remote Process Manager [$($targetTab.Title)]"
                }
            }
            $canClose = ($hostTabsCollection.Count -gt 1)
            $curThemeMode = if ($stateContainer.CurrentTheme) { [string]$stateContainer.CurrentTheme } elseif ([bool]$stateContainer.IsDarkTheme) { "Dark" } else { "Light" }
            $rttVal = if ($isAct) { [int]$stateContainer.PollLatencyMs } else { 0 }
            $pausedVal = ($isAct -and [bool]$stateContainer.IsPaused)
            $targetTab.UpdateVisualState($isAct, $curThemeMode, $canClose, $newState, $pausedVal, $rttVal)
        }
        if ($ev.Message) {
            &$writeAuditLog "CONNECT" ([string]$ev.Message)
        }
        if ($ev.Error) {
            &$writeAuditLog "ERROR" ("Connection to '{0}' failed: {1} (Press F5 to retry or double-click the tab to edit connection settings)" -f [string]$ev.Target, [string]$ev.Error)
        }
    }

    # 5. Theme Engine (Clean Light, Precision Dark, Tokyo Night, Tokyo Night Light, Sysinternals Classic & High-Contrast WCAG AAA)
    $menuThemeCycle           = $window.FindName("MenuThemeCycle")
    $menuThemeLight           = $window.FindName("MenuThemeLight")
    $menuThemeDark            = $window.FindName("MenuThemeDark")
    $menuThemeTokyoNight      = $window.FindName("MenuThemeTokyoNight")
    $menuThemeTokyoNightLight = $window.FindName("MenuThemeTokyoNightLight")
    $menuThemeClassic         = $window.FindName("MenuThemeClassic")
    $menuThemeHighContrast    = $window.FindName("MenuThemeHighContrast")
    $txtThemeToggle           = $window.FindName("TxtThemeToggle")
    $brushConv                = [System.Windows.Media.BrushConverter]::new()

    $frozenBrushCache = @{}
    $getFrozenBrush = {
        param([string]$hex)
        if ($frozenBrushCache.ContainsKey($hex)) { return $frozenBrushCache[$hex] }
        $b = $brushConv.ConvertFromString($hex)
        if ($b.CanFreeze) { $b.Freeze() }
        $frozenBrushCache[$hex] = $b
        return $b
    }

    $themeDictCache = @{}
    $getThemeResourceDict = {
        param([string]$resolvedMode, [hashtable]$palette)
        if ($themeDictCache.ContainsKey($resolvedMode)) {
            return $themeDictCache[$resolvedMode]
        }
        $rd = [System.Windows.ResourceDictionary]::new()
        foreach ($kv in $palette.Brushes.GetEnumerator()) {
            $rd[[string]$kv.Key] = (&$getFrozenBrush ([string]$kv.Value))
        }
        $themeDictCache[$resolvedMode] = $rd
        return $rd
    }

    $stripDirectThemeBrushes = {
        param([System.Windows.ResourceDictionary]$resDict)
        if (-not $resDict) { return }
        $toRemove = [System.Collections.Generic.List[string]]::new()
        foreach ($k in $resDict.Keys) {
            if ($k -is [string] -and ($k.StartsWith("Brush") -or $k.StartsWith("ColTint_"))) {
                [void]$toRemove.Add($k)
            }
        }
        foreach ($rk in $toRemove) {
            $resDict.Remove($rk)
        }
    }

    &$stripDirectThemeBrushes $window.Resources

    $syncDialogThemeBrushes = {
        param($targetWin)
        if (-not $targetWin -or -not $targetWin.Resources) { return }
        $activeRd = $stateContainer.ThemeResourceDict
        if ($activeRd) {
            if ($targetWin.Resources.MergedDictionaries.Count -eq 0) {
                &$stripDirectThemeBrushes $targetWin.Resources
                [void]$targetWin.Resources.MergedDictionaries.Add($activeRd)
            } elseif (-not [Object]::ReferenceEquals($targetWin.Resources.MergedDictionaries[0], $activeRd)) {
                $targetWin.Resources.MergedDictionaries[0] = $activeRd
            }
            return
        }
        foreach ($key in @($window.Resources.Keys)) {
            if ($key -is [string] -and ($key.StartsWith("Brush") -or $key.StartsWith("ColTint_"))) {
                $targetWin.Resources[$key] = $window.Resources[$key]
            }
        }
    }

    $menuSavePreferences  = $window.FindName("MenuSavePreferences")
    $menuResetPreferences = $window.FindName("MenuResetPreferences")
    $prefsDirtyState      = @{
        IsDirty   = $false
        Announced = $false
        Suppress  = $false
        Reasons   = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    }
    $updateSavePrefsCue = {
        if (-not $menuSavePreferences) { return }
        if ([bool]$prefsDirtyState.IsDirty) {
            $reasonList = if ($prefsDirtyState.Reasons.Count -gt 0) {
                (@($prefsDirtyState.Reasons) | Sort-Object) -join ", "
            } else {
                "Session settings"
            }
            $menuSavePreferences.Header = "_Save Current Preferences as Default *"
            $menuSavePreferences.ToolTip = ("Unsaved session changes ({0}). Preferences are opt-in and never auto-saved on exit; click to save to %LOCALAPPDATA%\PSRPM\preferences.json." -f $reasonList)
        } else {
            $menuSavePreferences.Header = "_Save Current Preferences as Default"
            $menuSavePreferences.ToolTip = "Opt-in: Save current theme, columns, sort/view mode, log console state, and options to %LOCALAPPDATA%\PSRPM\preferences.json (never auto-saved on exit)"
        }
    }
    $markUnsavedPrefs = {
        param([string]$reason = "Settings")
        if ([bool]$prefsDirtyState.Suppress -or (-not $window.IsLoaded)) { return }
        if ($reason) { [void]$prefsDirtyState.Reasons.Add($reason) }
        $prefsDirtyState.IsDirty = $true
        &$updateSavePrefsCue
        if (-not [bool]$prefsDirtyState.Announced) {
            $prefsDirtyState.Announced = $true
            &$writeAuditLog "PREFS" ("Session preference changed ({0}). Preferences are opt-in only and never auto-saved on exit; use Options -> Save Current Preferences as Default to persist." -f $reason)
        }
    }
    $clearUnsavedPrefs = {
        $prefsDirtyState.IsDirty = $false
        $prefsDirtyState.Announced = $false
        $prefsDirtyState.Reasons.Clear()
        &$updateSavePrefsCue
    }
    &$updateSavePrefsCue

    $stateContainer.CurrentTheme = "Light"
    $stateContainer.ThemePalette = [PSRPMThemeRegistry]::GetPalette("Light")

    $activeChildDialogs = [System.Collections.Generic.List[System.Windows.Window]]::new()
    $getActiveChildWindows = {
        $seen = [System.Collections.Generic.List[System.Windows.Window]]::new()
        foreach ($w in @($script:ActiveFindHandleWin, $script:ActivePropWin, $script:ActiveSysInfoWin, $script:ActiveLifetimeWin)) {
            if ($w -and -not $seen.Contains($w)) { [void]$seen.Add($w) }
        }
        foreach ($w in @($activeChildDialogs)) {
            if ($w -and -not $seen.Contains($w)) { [void]$seen.Add($w) }
        }
        $seen.ToArray()
    }

    $applyTheme = {
        param($themeArg)
        $themeMode = if ($themeArg -is [bool]) { if ($themeArg) { "Dark" } else { "Light" } } else { [string]$themeArg }
        if (-not $themeMode) { $themeMode = "Light" }

        $prevTheme = [string]$stateContainer.CurrentTheme
        $palette = [PSRPMThemeRegistry]::GetPalette($themeMode)
        $resolvedMode = [string]$palette.Name
        $isDark = [bool]$palette.IsDark

        $stateContainer.CurrentTheme      = $resolvedMode
        $stateContainer.IsDarkTheme       = $isDark
        $stateContainer.ThemePalette      = $palette
        [PSRPMTimelineToolTip]::ActiveTheme = $resolvedMode
        $themeRd = &$getThemeResourceDict $resolvedMode $palette
        $stateContainer.ThemeResourceDict = $themeRd

        if ($window.Resources.MergedDictionaries.Count -eq 0) {
            [void]$window.Resources.MergedDictionaries.Add($themeRd)
        } elseif (-not [Object]::ReferenceEquals($window.Resources.MergedDictionaries[0], $themeRd)) {
            $window.Resources.MergedDictionaries[0] = $themeRd
        }

        if ($menuThemeLight)           { $menuThemeLight.IsChecked           = ($resolvedMode -eq "Light") }
        if ($menuThemeDark)            { $menuThemeDark.IsChecked            = ($resolvedMode -eq "Dark") }
        if ($menuThemeTokyoNight)      { $menuThemeTokyoNight.IsChecked      = ($resolvedMode -eq "TokyoNight") }
        if ($menuThemeTokyoNightLight) { $menuThemeTokyoNightLight.IsChecked = ($resolvedMode -eq "TokyoNightLight") }
        if ($menuThemeClassic)         { $menuThemeClassic.IsChecked         = ($resolvedMode -eq "Classic") }
        if ($menuThemeHighContrast)    { $menuThemeHighContrast.IsChecked    = ($resolvedMode -eq "HighContrast") }
        if ($txtThemeToggle)           { $txtThemeToggle.Text                = [string]$palette.DisplayName }

        $activeProcMap = $engineHandle.ProcessMap
        foreach ($vm in $activeProcMap.Values) {
            $vm.SetThemeMode($resolvedMode)
        }
        foreach ($tVm in $hostTabsCollection) {
            if ($tVm -and $tVm.ProcessMap -and -not [Object]::ReferenceEquals($tVm.ProcessMap, $activeProcMap)) {
                foreach ($cachedVm in $tVm.ProcessMap.Values) {
                    $cachedVm.SetThemeMode($resolvedMode)
                }
            }
        }

        $canClose = ($hostTabsCollection.Count -gt 1)
        foreach ($tVm in $hostTabsCollection) {
            $isAct = ($tVm -eq $script:ActiveHostTab)
            $tState = if ($isAct) { [string]$stateContainer.ConnectionState } elseif ($tVm.ConnState) { [string]$tVm.ConnState } elseif ($tVm.IsLocal) { "LocalMode" } else { "Connected" }
            $tVm.UpdateVisualState($isAct, $resolvedMode, $canClose, $tState, [bool]$stateContainer.IsPaused, $stateContainer.PollLatencyMs)
        }
        if ($script:UpdateLegendFilterUi) { &$script:UpdateLegendFilterUi }
        if ($updatePauseUi) { &$updatePauseUi ([bool]$stateContainer.IsPaused) }
        if ($script:UpdateNetEtwUi) {
            &$script:UpdateNetEtwUi ([int]$stateContainer.NetEtwCap) ([int]$stateContainer.NetEtwEventsPerSec)
        }
        if ($script:RefreshNetworkThemeBrushes) {
            &$script:RefreshNetworkThemeBrushes
        }

        foreach ($activeModal in (&$getActiveChildWindows)) {
            if ($activeModal -and $activeModal.IsLoaded) {
                &$syncDialogThemeBrushes $activeModal
            }
        }
        if ($syncHoverTipBrushes) {
            foreach ($hoverSt in @($mainHoverState, $script:ActiveSysHoverState)) {
                if ($hoverSt -and $hoverSt.ToolTip -and $hoverSt.ResourceWindow -and $hoverSt.ResourceWindow.IsLoaded) {
                    &$syncHoverTipBrushes $hoverSt.ToolTip $hoverSt.ResourceWindow.Resources
                }
            }
        }
        if ($prevTheme -ne $resolvedMode) {
            &$markUnsavedPrefs "Theme"
        }
    }

    if ($menuThemeLight)           { $menuThemeLight.add_Click({ &$applyTheme "Light" }) }
    if ($menuThemeDark)            { $menuThemeDark.add_Click({ &$applyTheme "Dark" }) }
    if ($menuThemeTokyoNight)      { $menuThemeTokyoNight.add_Click({ &$applyTheme "TokyoNight" }) }
    if ($menuThemeTokyoNightLight) { $menuThemeTokyoNightLight.add_Click({ &$applyTheme "TokyoNightLight" }) }
    if ($menuThemeClassic)         { $menuThemeClassic.add_Click({ &$applyTheme "Classic" }) }
    if ($menuThemeHighContrast)    { $menuThemeHighContrast.add_Click({ &$applyTheme "HighContrast" }) }

    $cycleTheme = {
        $cur = if ($stateContainer.CurrentTheme) { $stateContainer.CurrentTheme } else { if ($stateContainer.IsDarkTheme) { "Dark" } else { "Light" } }
        $next = switch ($cur) {
            "Light"           { "Dark" }
            "Dark"            { "TokyoNight" }
            "TokyoNight"      { "TokyoNightLight" }
            "TokyoNightLight" { "Classic" }
            "Classic"         { "HighContrast" }
            "HighContrast"    { "Light" }
            default           { "Dark" }
        }
        &$applyTheme $next
    }

    if ($menuThemeCycle) {
        $menuThemeCycle.add_Click({ &$cycleTheme })
    }

    $btnToolbarTheme = $window.FindName("BtnToolbarTheme")
    if ($btnToolbarTheme) {
        $btnToolbarTheme.add_Click({ &$cycleTheme })
    }

    $childWinBaseMetrics = [System.Collections.Generic.Dictionary[Object, hashtable]]::new()
    $applyScaleToWindow = {
        param([System.Windows.Window]$targetWin, [int]$pct)
        if (-not $targetWin) { return }
        $factor = [double]$pct / 100.0
        $fmtMode = if ($pct -eq 100) {
            [System.Windows.Media.TextFormattingMode]::Display
        } else {
            [System.Windows.Media.TextFormattingMode]::Ideal
        }
        [System.Windows.Media.TextOptions]::SetTextFormattingMode($targetWin, $fmtMode)
        if ($targetWin -eq $window -and $rootScaleTransform) {
            $rootScaleTransform.ScaleX = $factor
            $rootScaleTransform.ScaleY = $factor
        } elseif ($targetWin.Content -is [System.Windows.FrameworkElement]) {
            if ($pct -eq 100) {
                $targetWin.Content.LayoutTransform = [System.Windows.Media.Transform]::Identity
            } else {
                $targetWin.Content.LayoutTransform = [System.Windows.Media.ScaleTransform]::new($factor, $factor)
            }
            if (-not $childWinBaseMetrics.ContainsKey($targetWin)) {
                $childWinBaseMetrics[$targetWin] = @{
                    W    = [double]$targetWin.Width
                    H    = [double]$targetWin.Height
                    MinW = [double]$targetWin.MinWidth
                    MinH = [double]$targetWin.MinHeight
                    MaxH = [double]$targetWin.MaxHeight
                    Stc  = $targetWin.SizeToContent
                }
            }
            $bm = $childWinBaseMetrics[$targetWin]
            $wa = [System.Windows.SystemParameters]::WorkArea
            $maxAvailW = if ($wa.Width -gt 400.0)  { [double]$wa.Width - 24.0 }  else { 1280.0 }
            $maxAvailH = if ($wa.Height -gt 320.0) { [double]$wa.Height - 24.0 } else { 800.0 }
            if ($bm.MinW -gt 0.0) {
                $targetWin.MinWidth = [Math]::Min($maxAvailW, [Math]::Round($bm.MinW * $factor))
            }
            if ($bm.MinH -gt 0.0) {
                $targetWin.MinHeight = [Math]::Min($maxAvailH, [Math]::Round($bm.MinH * $factor))
            }
            if (-not [double]::IsNaN($bm.W) -and $bm.W -gt 0.0) {
                $targetWin.Width = [Math]::Min($maxAvailW, [Math]::Round($bm.W * $factor))
            }
            $usesHeightStc = ($bm.Stc -eq [System.Windows.SizeToContent]::Height -or $bm.Stc -eq [System.Windows.SizeToContent]::WidthAndHeight)
            if ($usesHeightStc) {
                if (-not [double]::IsInfinity($bm.MaxH) -and $bm.MaxH -gt 0.0) {
                    $targetWin.MaxHeight = [Math]::Min($maxAvailH, [Math]::Round($bm.MaxH * $factor))
                }
            } elseif (-not [double]::IsNaN($bm.H) -and $bm.H -gt 0.0) {
                $targetWin.Height = [Math]::Min($maxAvailH, [Math]::Round($bm.H * $factor))
            }
        }
    }

    $syncTreeGuideDpi = {
        param([bool]$refreshNow = $true)
        $monPpd = 1.0
        try {
            $src = [System.Windows.PresentationSource]::FromVisual($window)
            if ($src -and $src.CompositionTarget) {
                $m11 = [double]$src.CompositionTarget.TransformToDevice.M11
                if ($m11 -ge 0.5 -and $m11 -le 8.0) { $monPpd = $m11 }
            }
        } catch {}
        $scalePct = if ($stateContainer.ContainsKey('UiScalePct') -and [int]$stateContainer.UiScalePct -gt 0) { [int]$stateContainer.UiScalePct } else { 100 }
        $effPpd = [Math]::Max(0.5, [Math]::Min(8.0, $monPpd * ([double]$scalePct / 100.0)))
        $prevPpd = if ($stateContainer.ContainsKey('TreeGuidePixelsPerDip')) { [double]$stateContainer.TreeGuidePixelsPerDip } else { 1.0 }
        $stateContainer.TreeGuidePixelsPerDip = $effPpd
        if ($refreshNow -and [Math]::Abs($prevPpd - $effPpd) -ge 0.005) {
            if ($engineHandle -and $engineHandle.RefreshTree) {
                & $engineHandle.RefreshTree
            }
            if ($script:RefreshActiveLifetimeWin) {
                & $script:RefreshActiveLifetimeWin $true
            }
        }
    }
    $window.add_Loaded({ &$syncTreeGuideDpi $true })
    try {
        if ($null -ne $window.GetType().GetEvent("DpiChanged")) {
            $window.add_DpiChanged({ &$syncTreeGuideDpi $true })
        }
    } catch {}

    $scaleActionRefs = @{ SetScale = $null; StepScale = $null }

    $registerChildWindow = {
        param([System.Windows.Window]$childWin)
        if (-not $childWin) { return }
        $childWin.Topmost = [bool]$window.Topmost
        $curPct = if ($stateContainer.ContainsKey('UiScalePct') -and [int]$stateContainer.UiScalePct -gt 0) { [int]$stateContainer.UiScalePct } else { 100 }
        &$applyScaleToWindow $childWin $curPct
        if ($activeChildDialogs.Contains($childWin)) { return }
        [void]$activeChildDialogs.Add($childWin)

        $localDialogList = $activeChildDialogs
        $localBaseMetrics = $childWinBaseMetrics
        $localWinRef = $childWin
        $childWin.add_Closed({
            param($s, $e)
            [void]$localDialogList.Remove($localWinRef)
            if ($localBaseMetrics) { [void]$localBaseMetrics.Remove($localWinRef) }
        }.GetNewClosure())

        $localCycleTheme = $cycleTheme
        $localScaleRefs  = $scaleActionRefs
        $childWin.add_PreviewKeyDown({
            param($s, $e)
            $mods = [System.Windows.Input.Keyboard]::Modifiers
            $isCtrl = ($mods -band [System.Windows.Input.ModifierKeys]::Control) -ne 0
            $isAlt = ($mods -band [System.Windows.Input.ModifierKeys]::Alt) -ne 0
            $isShift = ($mods -band [System.Windows.Input.ModifierKeys]::Shift) -ne 0
            if ($isCtrl -and -not $isAlt -and -not $isShift -and $e.Key -eq [System.Windows.Input.Key]::D) {
                &$localCycleTheme
                $e.Handled = $true
            } elseif ($isCtrl -and -not $isAlt -and ($e.Key -eq [System.Windows.Input.Key]::OemPlus -or $e.Key -eq [System.Windows.Input.Key]::Add)) {
                if ($localScaleRefs.StepScale) { & $localScaleRefs.StepScale 1 }
                $e.Handled = $true
            } elseif ($isCtrl -and -not $isAlt -and ($e.Key -eq [System.Windows.Input.Key]::OemMinus -or $e.Key -eq [System.Windows.Input.Key]::Subtract)) {
                if ($localScaleRefs.StepScale) { & $localScaleRefs.StepScale -1 }
                $e.Handled = $true
            } elseif ($isCtrl -and -not $isAlt -and -not $isShift -and ($e.Key -eq [System.Windows.Input.Key]::D0 -or $e.Key -eq [System.Windows.Input.Key]::NumPad0)) {
                if ($localScaleRefs.SetScale) { & $localScaleRefs.SetScale 100 $false }
                $e.Handled = $true
            }
        }.GetNewClosure())
    }

    # Mitigate WPF D3D9 / GPU-driver blank-surface presentation stalls on window open
    # by scheduling a post-ContentRendered +1px width resize (after 1000ms) followed
    # 5ms later by a -1px shrink back to restore original dimensions cleanly.
    $attachRenderResizeNudge = {
        param([System.Windows.Window]$targetWin)
        if (-not $targetWin) { return }

        $nudgeState = @{
            Done        = $false
            Phase       = 0
            AppliedGrow = $false
            Timer       = $null
            Win         = $targetWin
        }

        $onNudgeTick = {
            param($ts, $te)
            $w = $nudgeState.Win
            if (-not $w -or -not $w.IsLoaded) {
                if ($nudgeState.Timer) {
                    try { $nudgeState.Timer.Stop() } catch {}
                    $nudgeState.Timer = $null
                }
                return
            }

            if ($nudgeState.Phase -eq 0) {
                try {
                    if ($w.WindowState -eq [System.Windows.WindowState]::Normal) {
                        $curW = if ([double]::IsNaN($w.Width) -or $w.Width -le 0) { $w.ActualWidth } else { $w.Width }
                        if ($curW -gt 0 -and ($curW + 1) -le $w.MaxWidth) {
                            $w.Width = $curW + 1
                            $nudgeState.AppliedGrow = $true
                        }
                    }
                    $w.UpdateLayout()
                    $w.InvalidateVisual()
                } catch {}

                if ($nudgeState.AppliedGrow -and $nudgeState.Timer) {
                    $nudgeState.Phase = 1
                    $nudgeState.Timer.Interval = [TimeSpan]::FromMilliseconds(5)
                } elseif ($nudgeState.Timer) {
                    try { $nudgeState.Timer.Stop() } catch {}
                    $nudgeState.Timer = $null
                }
                return
            }

            if ($nudgeState.Timer) {
                try { $nudgeState.Timer.Stop() } catch {}
                $nudgeState.Timer = $null
            }
            try {
                if ($nudgeState.AppliedGrow -and $w.WindowState -eq [System.Windows.WindowState]::Normal) {
                    $curW = if ([double]::IsNaN($w.Width) -or $w.Width -le 0) { $w.ActualWidth } else { $w.Width }
                    if (($curW - 1) -gt 0 -and ($curW - 1) -ge $w.MinWidth) {
                        $w.Width = $curW - 1
                    }
                }
                $w.UpdateLayout()
                $w.InvalidateVisual()
            } catch {}
        }.GetNewClosure()

        $onContentRendered = {
            param($s, $e)
            if ($s -is [System.Windows.UIElement]) {
                $s.InvalidateVisual()
            }
            if ($nudgeState.Done) { return }
            $nudgeState.Done = $true
            try {
                $t = [System.Windows.Threading.DispatcherTimer]::new(
                    [System.Windows.Threading.DispatcherPriority]::Background,
                    $nudgeState.Win.Dispatcher
                )
                $t.Interval = [TimeSpan]::FromMilliseconds(600)
                $t.add_Tick($onNudgeTick)
                $nudgeState.Timer = $t
                $t.Start()
            } catch {}
        }.GetNewClosure()

        $onClosedCleanup = {
            param($cs, $ce)
            if ($nudgeState.Timer) {
                try { $nudgeState.Timer.Stop() } catch {}
                $nudgeState.Timer = $null
            }
            $nudgeState.Win = $null
        }.GetNewClosure()

        $targetWin.add_ContentRendered($onContentRendered)
        $targetWin.add_Closed($onClosedCleanup)
    }

    $initialTheme = if ($Dark.IsPresent) {
        "Dark"
    } elseif ($PSBoundParameters.ContainsKey('Theme') -and $Theme) {
        $Theme
    } elseif ($savedPrefs -and $savedPrefs.Theme) {
        [string]$savedPrefs.Theme
    } else {
        "Light"
    }
    &$applyTheme $initialTheme

    # 5B. Row Highlighting Engine (Standard Sysinternals Semantic Categories vs Minimal Flashes-Only)
    $menuHighlightCategories = $window.FindName("MenuHighlightCategories")
    $btnToggleHighlights     = $window.FindName("BtnToggleHighlights")

    $setCategoryHighlighting = {
        param([bool]$enable)
        $prevHighlight = [bool]$stateContainer.EnableCategoryHighlights
        $stateContainer.EnableCategoryHighlights = $enable
        if ($menuHighlightCategories) { $menuHighlightCategories.IsChecked = $enable }
        if ($btnToggleHighlights) {
            $btnToggleHighlights.Content = if ($enable) { "Colors: Standard" } else { "Colors: Minimal" }
            $btnToggleHighlights.ToolTip = if ($enable) {
                "Static category colors enabled (Click to switch to Minimal mode: New/Exiting flashes only)"
            } else {
                "Minimal mode active (New/Exiting flashes only. Click to restore category colors)"
            }
        }
        foreach ($vm in $engineHandle.ProcessMap.Values) {
            $vm.SetCategoryHighlights($enable)
        }
        foreach ($tVm in $hostTabsCollection) {
            if ($tVm -and $tVm.ProcessMap) {
                foreach ($cachedVm in $tVm.ProcessMap.Values) {
                    $cachedVm.SetCategoryHighlights($enable)
                }
            }
        }
        if ($prevHighlight -ne $enable) {
            &$markUnsavedPrefs "Highlighting"
        }
        &$writeAuditLog "OPTIONS" ("Row category highlighting set to {0} (New/Exiting lifecycle flashes remain active)." -f $(if ($enable) { "Standard" } else { "Minimal" }))
    }

    if ($menuHighlightCategories) {
        $menuHighlightCategories.add_Click({
            &$setCategoryHighlighting ([bool]$menuHighlightCategories.IsChecked)
        })
    }
    if ($btnToggleHighlights) {
        $btnToggleHighlights.add_Click({
            $cur = [bool]$stateContainer.EnableCategoryHighlights
            &$setCategoryHighlighting (-not $cur)
        })
    }
    if ($savedPrefs -and (-not [bool]$savedPrefs.EnableCategoryHighlights)) {
        &$setCategoryHighlighting $false
    }

    # 5C. Always On Top (Topmost) Window Controller
    $menuAlwaysOnTop = $window.FindName("MenuAlwaysOnTop")
    $setAlwaysOnTop = {
        param([bool]$enable)
        $prevTopmost = [bool]$stateContainer.AlwaysOnTop
        $stateContainer.AlwaysOnTop = $enable
        $window.Topmost = $enable
        if ($layoutState -is [hashtable] -and $stateContainer.LayoutMode -eq "Mini") {
            $layoutState.SavedTopmost = $enable
        }
        if ($menuAlwaysOnTop) { $menuAlwaysOnTop.IsChecked = $enable }
        foreach ($activeModal in (&$getActiveChildWindows)) {
            if ($activeModal -and $activeModal.IsLoaded) {
                $activeModal.Topmost = $enable
            }
        }
        if ($prevTopmost -ne $enable) {
            &$markUnsavedPrefs "Always On Top"
        }
        &$writeAuditLog "OPTIONS" ("Always On Top window pinning {0}." -f $(if ($enable) { "enabled" } else { "disabled" }))
    }
    if ($menuAlwaysOnTop) {
        $menuAlwaysOnTop.add_Click({
            &$setAlwaysOnTop ([bool]$menuAlwaysOnTop.IsChecked)
        })
    }
    if ($AlwaysOnTop.IsPresent -or ($savedPrefs -and [bool]$savedPrefs.AlwaysOnTop)) {
        &$setAlwaysOnTop $true
    }

    # 6. Tree Node Expander Click Handler (PreviewMouseLeftButtonDown on GridProcesses)
    $gridProcesses.add_PreviewMouseLeftButtonDown({
        param($sender, $e)
        $dep = [System.Windows.DependencyObject]$e.OriginalSource
        while ($dep -ne $null -and $dep -ne $gridProcesses) {
            if ($dep -is [System.Windows.FrameworkElement] -and $dep.Name -eq "BtnToggleExpander") {
                $vm = $dep.DataContext
                if ($vm -and ($vm.HasChildren -or $vm.Children.Count -gt 0)) {
                    $vm.IsExpanded = -not $vm.IsExpanded
                    $vm.UpdateExpanderGeometry()
                    & $engineHandle.RefreshTree
                    $e.Handled = $true
                }
                break
            }
            if ($dep -is [System.Windows.Media.Visual] -or $dep -is [System.Windows.Media.Media3D.Visual3D]) {
                $dep = [System.Windows.Media.VisualTreeHelper]::GetParent($dep)
            } else {
                $dep = [System.Windows.LogicalTreeHelper]::GetParent($dep)
            }
        }
    })

    # Preserve multi-selection when right-clicking an already-selected row; select target row otherwise
    $gridProcesses.add_PreviewMouseRightButtonDown({
        param($sender, $e)
        $dep = [System.Windows.DependencyObject]$e.OriginalSource
        while ($null -ne $dep -and $dep -ne $gridProcesses) {
            if ($dep -is [System.Windows.Controls.DataGridRow]) {
                if (-not $dep.IsSelected -and $null -ne $dep.Item) {
                    $gridProcesses.SelectedItems.Clear()
                    $dep.IsSelected = $true
                    $gridProcesses.SelectedItem = $dep.Item
                }
                break
            }
            if ($dep -is [System.Windows.Media.Visual] -or $dep -is [System.Windows.Media.Media3D.Visual3D]) {
                $dep = [System.Windows.Media.VisualTreeHelper]::GetParent($dep)
            } else {
                $dep = [System.Windows.LogicalTreeHelper]::GetParent($dep)
            }
        }
    })

    # 7. View Mode Switching (Tree vs Flat) & Column Header Sorting (Process Explorer 3-Way Cycle on Process Column)
    $menuViewTree         = $window.FindName("MenuViewTree")
    $menuViewTreeLines    = $window.FindName("MenuViewTreeLines")
    $menuTreeOptions      = $window.FindName("MenuTreeOptions")
    $menuTreeOrderNewest  = $window.FindName("MenuTreeOrderNewest")
    $menuTreeOrderClassic = $window.FindName("MenuTreeOrderClassic")
    $btnToolbarTree       = $window.FindName("BtnToolbarTree")
    $txtModeIndicator     = $window.FindName("TxtModeIndicator")
    $menuExpandAll        = $window.FindName("MenuExpandAll")
    $menuCollapseAll      = $window.FindName("MenuCollapseAll")

    $stateContainer.ShowTreeLines = $true
    $stateContainer.TreeSortNewestFirst = $true

    $setViewMode = {
        param([bool]$treeMode)
        $prevTreeMode = [bool]$stateContainer.IsTreeMode
        $stateContainer.IsTreeMode = $treeMode
        if ($treeMode) {
            $stateContainer.SortProperty   = "PID"
            $stateContainer.SortDescending = $false
            foreach ($c in $gridProcesses.Columns) { $c.SortDirection = $null }
        } else {
            $hasActiveGlyph = $false
            foreach ($c in $gridProcesses.Columns) {
                if ($null -ne $c.SortDirection) { $hasActiveGlyph = $true; break }
            }
            if (-not $hasActiveGlyph) {
                $targetSortProp = if ($stateContainer.SortProperty) { [string]$stateContainer.SortProperty } else { "PID" }
                $dir = if ($stateContainer.SortDescending) { [System.ComponentModel.ListSortDirection]::Descending } else { [System.ComponentModel.ListSortDirection]::Ascending }
                foreach ($c in $gridProcesses.Columns) {
                    if ($c.SortMemberPath -eq $targetSortProp) {
                        $c.SortDirection = $dir
                        break
                    }
                }
            }
        }
        if ($menuViewTree)      { $menuViewTree.IsChecked      = $treeMode }
        if ($menuViewTreeLines) { $menuViewTreeLines.IsEnabled = $treeMode }
        if ($menuTreeOptions)   { $menuTreeOptions.IsEnabled   = $treeMode }
        if ($txtModeIndicator) {
            $txtModeIndicator.Text = if ($treeMode) {
                if ([bool]$stateContainer.TreeSortNewestFirst) { "Tree (New)" } else { "Tree" }
            } else {
                "Flat"
            }
        }
        & $engineHandle.RefreshTree
        if ($prevTreeMode -ne $treeMode) {
            &$markUnsavedPrefs "View Mode"
        }
    }

    $setShowTreeLines = {
        param([bool]$showLines)
        $prevShowLines = if ($stateContainer.ContainsKey('ShowTreeLines')) { [bool]$stateContainer.ShowTreeLines } else { $true }
        $stateContainer.ShowTreeLines = $showLines
        if ($menuViewTreeLines) { $menuViewTreeLines.IsChecked = $showLines }
        & $engineHandle.RefreshTree
        if ($prevShowLines -ne $showLines) {
            &$markUnsavedPrefs "Tree Lines"
        }
        &$writeAuditLog "VIEW" ("Tree view lines {0}." -f $(if ($showLines) { "shown" } else { "hidden" }))
    }

    $setTreeSortOrder = {
        param([bool]$newestFirst)
        $prevNewestFirst = [bool]$stateContainer.TreeSortNewestFirst
        $stateContainer.TreeSortNewestFirst = $newestFirst
        if ($menuTreeOrderNewest)  { $menuTreeOrderNewest.IsChecked  = $newestFirst }
        if ($menuTreeOrderClassic) { $menuTreeOrderClassic.IsChecked = (-not $newestFirst) }
        if (-not [bool]$stateContainer.IsTreeMode) {
            &$setViewMode $true
        } else {
            if ($txtModeIndicator) {
                $txtModeIndicator.Text = if ($newestFirst) { "Tree (New)" } else { "Tree" }
            }
            & $engineHandle.RefreshTree
        }
        if ($prevNewestFirst -ne $newestFirst) {
            &$markUnsavedPrefs "Tree Order"
        }
        &$writeAuditLog "VIEW" ("Tree View ordering set to {0}." -f $(if ($newestFirst) { "Newest First (Creation Time Descending)" } else { "Classic Process Explorer (Oldest First)" }))
    }

    $gridProcesses.add_Sorting({
        param($sender, $e)
        $e.Handled = $true
        $col = $e.Column
        $sortProp = $col.SortMemberPath
        if (-not $sortProp) { $sortProp = "PID" }

        $prevSortProp = [string]$stateContainer.SortProperty
        $prevSortDesc = [bool]$stateContainer.SortDescending

        $next = Get-PSRPMNextColumnSortState `
            -IsTreeMode ([bool]$stateContainer.IsTreeMode) `
            -CurrentTreeNewestFirst ([bool]$stateContainer.TreeSortNewestFirst) `
            -CurrentSortProperty $prevSortProp `
            -CurrentSortDescending $prevSortDesc `
            -ClickedSortProperty $sortProp

        if ($next.IsTreeMode) {
            $newest = [bool]$next.TreeSortNewestFirst
            $prevNewestSort = [bool]$stateContainer.TreeSortNewestFirst
            $stateContainer.TreeSortNewestFirst = $newest
            if ($menuTreeOrderNewest)  { $menuTreeOrderNewest.IsChecked  = $newest }
            if ($menuTreeOrderClassic) { $menuTreeOrderClassic.IsChecked = (-not $newest) }
            if ($prevNewestSort -ne $newest) {
                &$markUnsavedPrefs "Tree Order"
            }
            &$setViewMode $true
            return
        }

        $stateContainer.SortProperty   = $next.SortProperty
        $stateContainer.SortDescending = $next.SortDescending

        foreach ($c in $gridProcesses.Columns) { $c.SortDirection = $null }
        $col.SortDirection = if ($next.SortDescending) {
            [System.ComponentModel.ListSortDirection]::Descending
        } else {
            [System.ComponentModel.ListSortDirection]::Ascending
        }

        if (($prevSortProp -ne [string]$next.SortProperty) -or ($prevSortDesc -ne [bool]$next.SortDescending)) {
            &$markUnsavedPrefs "Sort Order"
        }
        &$setViewMode $false
    })

    if ($menuViewTree)         { $menuViewTree.add_Click({ &$setViewMode ([bool]$menuViewTree.IsChecked) }) }
    if ($menuViewTreeLines)    { $menuViewTreeLines.add_Click({ &$setShowTreeLines ([bool]$menuViewTreeLines.IsChecked) }) }
    if ($menuTreeOrderNewest)  { $menuTreeOrderNewest.add_Click({ &$setTreeSortOrder $true }) }
    if ($menuTreeOrderClassic) { $menuTreeOrderClassic.add_Click({ &$setTreeSortOrder $false }) }
    if ($btnToolbarTree)       { $btnToolbarTree.add_Click({ &$setViewMode (-not [bool]$stateContainer.IsTreeMode) }) }

    if ($menuExpandAll) {
        $menuExpandAll.add_Click({
            foreach ($vm in $engineHandle.ProcessMap.Values) {
                $vm.IsExpanded = $true
                $vm.UpdateExpanderGeometry()
            }
            & $engineHandle.RefreshTree
        })
    }
    if ($menuCollapseAll) {
        $menuCollapseAll.add_Click({
            foreach ($vm in $engineHandle.ProcessMap.Values) {
                $vm.IsExpanded = $false
                $vm.UpdateExpanderGeometry()
            }
            & $engineHandle.RefreshTree
        })
    }

    # 9. Search Filter & Interactive Semantic Legend Category Filter
    $txtSearch            = $window.FindName("TxtSearch")
    $btnClearSearch       = $window.FindName("BtnClearSearch")
    $txtFilterLegendLabel = $window.FindName("TxtFilterLegendLabel")
    $btnLegendAll         = $window.FindName("BtnLegendAll")
    $btnLegendService     = $window.FindName("BtnLegendService")
    $btnLegendOwn         = $window.FindName("BtnLegendOwn")
    $btnLegendPackaged    = $window.FindName("BtnLegendPackaged")
    $btnLegendClear       = $window.FindName("BtnLegendClear")

    $searchDebounceTimer = [System.Windows.Threading.DispatcherTimer]::new([System.Windows.Threading.DispatcherPriority]::Background, $window.Dispatcher)
    $searchDebounceTimer.Interval = [TimeSpan]::FromMilliseconds(120)
    $searchDebounceTimer.add_Tick({
        $searchDebounceTimer.Stop()
        $curText = if ($txtSearch) { $txtSearch.Text } else { "" }
        if ($stateContainer.FilterText -ne $curText) {
            $stateContainer.FilterText = $curText
            & $engineHandle.RefreshTree
        }
    })
    $applyProcessSearchNow = {
        param([string]$textVal)
        $searchDebounceTimer.Stop()
        $stateContainer.FilterText = $textVal
        & $engineHandle.RefreshTree
    }
    $scheduleProcessSearch = {
        param([string]$textVal)
        if ([string]::IsNullOrEmpty($textVal)) {
            &$applyProcessSearchNow ""
        } else {
            $searchDebounceTimer.Stop()
            $searchDebounceTimer.Start()
        }
    }

    if ($txtSearch) {
        $txtSearch.add_TextChanged({
            &$scheduleProcessSearch $txtSearch.Text
        })
        $txtSearch.add_KeyDown({
            param($s, $e)
            if ($e.Key -eq [System.Windows.Input.Key]::Return) {
                &$applyProcessSearchNow $txtSearch.Text
                $e.Handled = $true
            }
        })
        $txtSearch.add_LostFocus({
            if ($searchDebounceTimer.IsEnabled) {
                &$applyProcessSearchNow $txtSearch.Text
            }
        })
    }
    if ($btnClearSearch) {
        $btnClearSearch.add_Click({
            if ($txtSearch) { $txtSearch.Text = "" }
            &$applyProcessSearchNow ""
        })
    }

    $updateLegendFilterUi = {
        $cur = $stateContainer.CategoryFilter
        $pal = if ($stateContainer.ThemePalette) { $stateContainer.ThemePalette } else { [PSRPMThemeRegistry]::GetPalette($(if ($stateContainer.CurrentTheme) { $stateContainer.CurrentTheme } else { "Light" })) }
        $leg = $pal.Legend
        $svc = $leg.Service
        $own = $leg.Own
        $pkg = $leg.Packaged
        $hdrBg = $pal.Brushes.BrushHeaderBg
        $txtPri = $pal.Brushes.BrushTextPrimary

        if ($btnLegendAll) {
            $btnLegendAll.Background = &$getFrozenBrush $hdrBg
            $btnLegendAll.Foreground = &$getFrozenBrush $txtPri
        }

        if (-not $cur) {
            # ALL active
            if ($txtFilterLegendLabel) {
                $txtFilterLegendLabel.Text = "Filter:"
                $txtFilterLegendLabel.FontWeight = [System.Windows.FontWeights]::SemiBold
                $txtFilterLegendLabel.Foreground = $window.FindResource("BrushTextMuted")
            }
            if ($btnLegendClear) { $btnLegendClear.Visibility = [System.Windows.Visibility]::Collapsed }

            if ($btnLegendAll) {
                $btnLegendAll.Content = "All"
                $btnLegendAll.FontWeight = [System.Windows.FontWeights]::Bold
                $btnLegendAll.BorderThickness = [System.Windows.Thickness]::new(2)
                $btnLegendAll.BorderBrush = &$getFrozenBrush $leg.AllActiveBorder
                $btnLegendAll.Opacity = 1.0
            }
            if ($btnLegendService) {
                $btnLegendService.Content = "Services"
                $btnLegendService.FontWeight = [System.Windows.FontWeights]::Normal
                $btnLegendService.BorderThickness = [System.Windows.Thickness]::new(1)
                $btnLegendService.BorderBrush = &$getFrozenBrush $svc.Border
                $btnLegendService.Background = &$getFrozenBrush $svc.Bg
                $btnLegendService.Foreground = &$getFrozenBrush $svc.Fg
                $btnLegendService.Opacity = 0.85
            }
            if ($btnLegendOwn) {
                $btnLegendOwn.Content = "Own / User"
                $btnLegendOwn.FontWeight = [System.Windows.FontWeights]::Normal
                $btnLegendOwn.BorderThickness = [System.Windows.Thickness]::new(1)
                $btnLegendOwn.BorderBrush = &$getFrozenBrush $own.Border
                $btnLegendOwn.Background = &$getFrozenBrush $own.Bg
                $btnLegendOwn.Foreground = &$getFrozenBrush $own.Fg
                $btnLegendOwn.Opacity = 0.85
            }
            if ($btnLegendPackaged) {
                $btnLegendPackaged.Content = "Packaged"
                $btnLegendPackaged.FontWeight = [System.Windows.FontWeights]::Normal
                $btnLegendPackaged.BorderThickness = [System.Windows.Thickness]::new(1)
                $btnLegendPackaged.BorderBrush = &$getFrozenBrush $pkg.Border
                $btnLegendPackaged.Background = &$getFrozenBrush $pkg.Bg
                $btnLegendPackaged.Foreground = &$getFrozenBrush $pkg.Fg
                $btnLegendPackaged.Opacity = 0.85
            }
        } else {
            # SPECIFIC category active
            if ($btnLegendClear) { $btnLegendClear.Visibility = [System.Windows.Visibility]::Visible }
            if ($btnLegendAll) {
                $btnLegendAll.Content = "All"
                $btnLegendAll.FontWeight = [System.Windows.FontWeights]::Normal
                $btnLegendAll.BorderThickness = [System.Windows.Thickness]::new(1)
                $btnLegendAll.BorderBrush = &$getFrozenBrush $leg.AllIdleBorder
                $btnLegendAll.Opacity = 0.45
            }

            if ($cur -eq "Service") {
                if ($txtFilterLegendLabel) {
                    $txtFilterLegendLabel.Text = "ACTIVE FILTER:"
                    $txtFilterLegendLabel.FontWeight = [System.Windows.FontWeights]::Bold
                    $txtFilterLegendLabel.Foreground = &$getFrozenBrush $svc.ActiveText
                }
                if ($btnLegendService) {
                    $btnLegendService.Content = "[ Services ]"
                    $btnLegendService.FontWeight = [System.Windows.FontWeights]::Bold
                    $btnLegendService.BorderThickness = [System.Windows.Thickness]::new(2)
                    $btnLegendService.BorderBrush = &$getFrozenBrush $svc.ActiveBorder
                    $btnLegendService.Background = &$getFrozenBrush $svc.ActiveBg
                    $btnLegendService.Foreground = &$getFrozenBrush $svc.Fg
                    $btnLegendService.Opacity = 1.0
                }
                if ($btnLegendOwn) {
                    $btnLegendOwn.Content = "Own / User"
                    $btnLegendOwn.FontWeight = [System.Windows.FontWeights]::Normal
                    $btnLegendOwn.BorderThickness = [System.Windows.Thickness]::new(1)
                    $btnLegendOwn.BorderBrush = &$getFrozenBrush $own.Border
                    $btnLegendOwn.Background = &$getFrozenBrush $own.Bg
                    $btnLegendOwn.Foreground = &$getFrozenBrush $own.Fg
                    $btnLegendOwn.Opacity = 0.45
                }
                if ($btnLegendPackaged) {
                    $btnLegendPackaged.Content = "Packaged"
                    $btnLegendPackaged.FontWeight = [System.Windows.FontWeights]::Normal
                    $btnLegendPackaged.BorderThickness = [System.Windows.Thickness]::new(1)
                    $btnLegendPackaged.BorderBrush = &$getFrozenBrush $pkg.Border
                    $btnLegendPackaged.Background = &$getFrozenBrush $pkg.Bg
                    $btnLegendPackaged.Foreground = &$getFrozenBrush $pkg.Fg
                    $btnLegendPackaged.Opacity = 0.45
                }
            } elseif ($cur -eq "Own") {
                if ($txtFilterLegendLabel) {
                    $txtFilterLegendLabel.Text = "ACTIVE FILTER:"
                    $txtFilterLegendLabel.FontWeight = [System.Windows.FontWeights]::Bold
                    $txtFilterLegendLabel.Foreground = &$getFrozenBrush $own.ActiveText
                }
                if ($btnLegendService) {
                    $btnLegendService.Content = "Services"
                    $btnLegendService.FontWeight = [System.Windows.FontWeights]::Normal
                    $btnLegendService.BorderThickness = [System.Windows.Thickness]::new(1)
                    $btnLegendService.BorderBrush = &$getFrozenBrush $svc.Border
                    $btnLegendService.Background = &$getFrozenBrush $svc.Bg
                    $btnLegendService.Foreground = &$getFrozenBrush $svc.Fg
                    $btnLegendService.Opacity = 0.45
                }
                if ($btnLegendOwn) {
                    $btnLegendOwn.Content = "[ Own / User ]"
                    $btnLegendOwn.FontWeight = [System.Windows.FontWeights]::Bold
                    $btnLegendOwn.BorderThickness = [System.Windows.Thickness]::new(2)
                    $btnLegendOwn.BorderBrush = &$getFrozenBrush $own.ActiveBorder
                    $btnLegendOwn.Background = &$getFrozenBrush $own.ActiveBg
                    $btnLegendOwn.Foreground = &$getFrozenBrush $own.Fg
                    $btnLegendOwn.Opacity = 1.0
                }
                if ($btnLegendPackaged) {
                    $btnLegendPackaged.Content = "Packaged"
                    $btnLegendPackaged.FontWeight = [System.Windows.FontWeights]::Normal
                    $btnLegendPackaged.BorderThickness = [System.Windows.Thickness]::new(1)
                    $btnLegendPackaged.BorderBrush = &$getFrozenBrush $pkg.Border
                    $btnLegendPackaged.Background = &$getFrozenBrush $pkg.Bg
                    $btnLegendPackaged.Foreground = &$getFrozenBrush $pkg.Fg
                    $btnLegendPackaged.Opacity = 0.45
                }
            } elseif ($cur -eq "Packaged") {
                if ($txtFilterLegendLabel) {
                    $txtFilterLegendLabel.Text = "ACTIVE FILTER:"
                    $txtFilterLegendLabel.FontWeight = [System.Windows.FontWeights]::Bold
                    $txtFilterLegendLabel.Foreground = &$getFrozenBrush $pkg.ActiveText
                }
                if ($btnLegendService) {
                    $btnLegendService.Content = "Services"
                    $btnLegendService.FontWeight = [System.Windows.FontWeights]::Normal
                    $btnLegendService.BorderThickness = [System.Windows.Thickness]::new(1)
                    $btnLegendService.BorderBrush = &$getFrozenBrush $svc.Border
                    $btnLegendService.Background = &$getFrozenBrush $svc.Bg
                    $btnLegendService.Foreground = &$getFrozenBrush $svc.Fg
                    $btnLegendService.Opacity = 0.45
                }
                if ($btnLegendOwn) {
                    $btnLegendOwn.Content = "Own / User"
                    $btnLegendOwn.FontWeight = [System.Windows.FontWeights]::Normal
                    $btnLegendOwn.BorderThickness = [System.Windows.Thickness]::new(1)
                    $btnLegendOwn.BorderBrush = &$getFrozenBrush $own.Border
                    $btnLegendOwn.Background = &$getFrozenBrush $own.Bg
                    $btnLegendOwn.Foreground = &$getFrozenBrush $own.Fg
                    $btnLegendOwn.Opacity = 0.45
                }
                if ($btnLegendPackaged) {
                    $btnLegendPackaged.Content = "[ Packaged ]"
                    $btnLegendPackaged.FontWeight = [System.Windows.FontWeights]::Bold
                    $btnLegendPackaged.BorderThickness = [System.Windows.Thickness]::new(2)
                    $btnLegendPackaged.BorderBrush = &$getFrozenBrush $pkg.ActiveBorder
                    $btnLegendPackaged.Background = &$getFrozenBrush $pkg.ActiveBg
                    $btnLegendPackaged.Foreground = &$getFrozenBrush $pkg.Fg
                    $btnLegendPackaged.Opacity = 1.0
                }
            }
        }
    }
    $script:UpdateLegendFilterUi = $updateLegendFilterUi
    &$updateLegendFilterUi

    $setCategoryFilter = {
        param([string]$cat)
        if ($stateContainer.CategoryFilter -eq $cat) {
            $stateContainer.CategoryFilter = ""
        } else {
            $stateContainer.CategoryFilter = $cat
        }
        &$updateLegendFilterUi
        & $engineHandle.RefreshTree
    }
    if ($btnLegendAll) {
        $btnLegendAll.add_Click({
            $stateContainer.CategoryFilter = ""
            &$updateLegendFilterUi
            & $engineHandle.RefreshTree
        })
    }
    if ($btnLegendClear) {
        $btnLegendClear.add_Click({
            $stateContainer.CategoryFilter = ""
            &$updateLegendFilterUi
            & $engineHandle.RefreshTree
        })
    }
    if ($btnLegendService)  { $btnLegendService.add_Click({ &$setCategoryFilter "Service" }) }
    if ($btnLegendOwn)      { $btnLegendOwn.add_Click({ &$setCategoryFilter "Own" }) }
    if ($btnLegendPackaged) { $btnLegendPackaged.add_Click({ &$setCategoryFilter "Packaged" }) }
    $btnProcEmptyClear = $window.FindName("BtnProcEmptyClear")
    if ($btnProcEmptyClear) {
        $btnProcEmptyClear.add_Click({
            if ($txtSearch) { $txtSearch.Text = "" }
            $stateContainer.FilterText     = ""
            $stateContainer.CategoryFilter = ""
            &$updateLegendFilterUi
            & $engineHandle.RefreshTree
            if ($gridProcesses) { $gridProcesses.Focus() }
        })
    }
    &$updateLegendFilterUi

    # 9B. Status Bar Responsive Overflow Sync
    $scrollStatusLegend = $window.FindName("ScrollStatusLegend")
    $btnStatusOverflow  = $window.FindName("BtnStatusOverflow")

    $syncStatusOverflow = {
        if ($scrollStatusLegend -and $btnStatusOverflow) {
            if ($scrollStatusLegend.Visibility -ne [System.Windows.Visibility]::Visible) {
                $btnStatusOverflow.Visibility = [System.Windows.Visibility]::Collapsed
                return
            }
            $scrollable = $scrollStatusLegend.ScrollableWidth
            if ($scrollable -gt 2) {
                $btnStatusOverflow.Visibility = [System.Windows.Visibility]::Visible
                $atEnd = ($scrollStatusLegend.HorizontalOffset -ge ($scrollable - 8))
                $btnStatusOverflow.Content = if ($atEnd) { "<< Start" } else { ">> More" }
                $btnStatusOverflow.ToolTip = if ($atEnd) {
                    "Showing scrolled status items. Click to return to beginning of legend."
                } else {
                    "More status items hidden (window is narrow). Click to scroll right, or use mouse wheel."
                }
            } else {
                $btnStatusOverflow.Visibility = [System.Windows.Visibility]::Collapsed
            }
        }
    }

    if ($scrollStatusLegend) {
        $scrollStatusLegend.add_ScrollChanged({ &$syncStatusOverflow })
        $scrollStatusLegend.add_PreviewMouseWheel({
            param($sender, $e)
            if ($scrollStatusLegend.ScrollableWidth -gt 0) {
                $newOff = $scrollStatusLegend.HorizontalOffset - ($e.Delta / 3)
                $scrollStatusLegend.ScrollToHorizontalOffset($newOff)
                $e.Handled = $true
            }
        })
    }
    if ($btnStatusOverflow) {
        $btnStatusOverflow.add_Click({
            if ($scrollStatusLegend) {
                if ($scrollStatusLegend.HorizontalOffset -ge ($scrollStatusLegend.ScrollableWidth - 8)) {
                    $scrollStatusLegend.ScrollToHorizontalOffset(0)
                } else {
                    $scrollStatusLegend.ScrollToHorizontalOffset($scrollStatusLegend.HorizontalOffset + 140)
                }
            }
        })
    }
    $window.add_SizeChanged({ &$syncStatusOverflow })

    # 10. Polling Rate & Pause/Resume Controls
    $btnToolbarPause  = $window.FindName("BtnToolbarPause")
    $iconToolbarPause = $window.FindName("IconToolbarPause")
    $txtToolbarPause  = $window.FindName("TxtToolbarPause")
    $btnToolbarSpeed  = $window.FindName("BtnToolbarSpeed")
    $txtToolbarSpeed  = $window.FindName("TxtToolbarSpeed")
    $ctxToolbarSpeed  = if ($btnToolbarSpeed -and $btnToolbarSpeed.ContextMenu) { $btnToolbarSpeed.ContextMenu } else { $window.FindName("CtxToolbarSpeed") }
    $ctxSpeed500ms    = $window.FindName("CtxSpeed500ms")
    $ctxSpeed1s       = $window.FindName("CtxSpeed1s")
    $ctxSpeed2s       = $window.FindName("CtxSpeed2s")
    $ctxSpeed5s       = $window.FindName("CtxSpeed5s")
    $ctxSpeed10s      = $window.FindName("CtxSpeed10s")
    $ctxSpeedPaused   = $window.FindName("CtxSpeedPaused")
    $badgePaused      = $window.FindName("BadgePaused")
    $statusText       = $window.FindName("StatusText")
    $menuRate500ms    = $window.FindName("MenuRate500ms")
    $menuRate1s       = $window.FindName("MenuRate1s")
    $menuRate2s       = $window.FindName("MenuRate2s")
    $menuRate5s       = $window.FindName("MenuRate5s")
    $menuRate10s      = $window.FindName("MenuRate10s")
    $menuRatePaused   = $window.FindName("MenuRatePaused")
    $menuVerbose      = $window.FindName("MenuVerboseTelemetry")

    $geomPause      = [System.Windows.Media.Geometry]::Parse("M6,19h4V5H6V19z M14,5v14h4V5H14z")
    $geomResume     = [System.Windows.Media.Geometry]::Parse("M8,5.14v14l11-7-11-7z")
    $brushAmber     = $brushConv.ConvertFromString("#F59E0B")
    $brushAmberDark = $brushConv.ConvertFromString("#D97706")
    $brushAmberBg   = $brushConv.ConvertFromString("#26F59E0B")

    $updatePauseUi = {
        param([bool]$pauseState)
        $useDark = [bool]$stateContainer.IsDarkTheme
        if ($pauseState) {
            if ($iconToolbarPause) {
                $iconToolbarPause.Data = $geomResume
                $iconToolbarPause.Fill = if ($useDark) { $brushAmber } else { $brushAmberDark }
            }
            if ($txtToolbarPause) {
                $txtToolbarPause.Text = "PAUSED"
                $txtToolbarPause.Foreground = if ($useDark) { $brushAmber } else { $brushAmberDark }
                $txtToolbarPause.FontWeight = [System.Windows.FontWeights]::Bold
                $txtToolbarPause.Visibility = [System.Windows.Visibility]::Visible
            }
            if ($btnToolbarPause) {
                $btnToolbarPause.ToolTip = "Resume Polling (Space)"
                $btnToolbarPause.Background = $brushAmberBg
                $btnToolbarPause.BorderBrush = if ($useDark) { $brushAmber } else { $brushAmberDark }
            }
            if ($btnMiniPause) {
                $btnMiniPause.Content = "Resume"
                $btnMiniPause.ToolTip = "Resume Polling (Space)"
                $btnMiniPause.Background = $brushAmberBg
                $btnMiniPause.BorderBrush = if ($useDark) { $brushAmber } else { $brushAmberDark }
            }
            if ($badgePaused) {
                $badgePaused.Visibility = [System.Windows.Visibility]::Visible
            }
            if ($statusText) {
                $lastTelem = [string]$stateContainer.LastStatusText
                if ($lastTelem) {
                    $statusText.Text = "[PAUSED] $lastTelem"
                } else {
                    $statusText.Text = "PAUSED - Telemetry collection suspended. Press Space or click Resume to continue."
                }
            }
        } else {
            if ($iconToolbarPause) {
                $iconToolbarPause.Data = $geomPause
                $secBrush = $window.TryFindResource("BrushTextSecondary")
                if ($null -eq $secBrush) {
                    $secBrush = if ($useDark) { $brushConv.ConvertFromString("#CBD5E1") } else { $brushConv.ConvertFromString("#334155") }
                }
                $iconToolbarPause.Fill = $secBrush
            }
            if ($txtToolbarPause) {
                $txtToolbarPause.Text = ""
                $txtToolbarPause.Visibility = [System.Windows.Visibility]::Collapsed
            }
            if ($btnToolbarPause) {
                $btnToolbarPause.ToolTip = "Pause Polling (Space)"
                $btnToolbarPause.Background = [System.Windows.Media.Brushes]::Transparent
                $btnToolbarPause.BorderBrush = [System.Windows.Media.Brushes]::Transparent
            }
            if ($btnMiniPause) {
                $btnMiniPause.Content = "Pause"
                $btnMiniPause.ToolTip = "Pause or Resume Polling (Space)"
                $btnMiniPause.Background = [System.Windows.Media.Brushes]::Transparent
                $btnMiniPause.BorderBrush = [System.Windows.Media.Brushes]::Transparent
            }
            if ($badgePaused) {
                $badgePaused.Visibility = [System.Windows.Visibility]::Collapsed
            }
            if ($statusText) {
                $lastTelem = [string]$stateContainer.LastStatusText
                if ($lastTelem) {
                    $statusText.Text = $lastTelem
                }
            }
        }

        if ($script:ActiveHostTab) {
            $canClose = ($hostTabsCollection.Count -gt 1)
            $pauseThemeMode = if ($stateContainer.CurrentTheme) { [string]$stateContainer.CurrentTheme } elseif ($useDark) { "Dark" } else { "Light" }
            $script:ActiveHostTab.UpdateVisualState($true, $pauseThemeMode, $canClose, $stateContainer.ConnectionState, $pauseState, $stateContainer.PollLatencyMs)
        }
        if ($script:SyncNetworkAutoTimer) {
            &$script:SyncNetworkAutoTimer
        }
    }

    $setPollingRate = {
        param([int]$ms, [bool]$pause)
        $prevPaused = [bool]$stateContainer.IsPaused
        $prevInterval = [int]$stateContainer.IntervalMs
        $stateContainer.IsPaused = $pause
        if (-not $pause -and $ms -ge 250) {
            $stateContainer.IntervalMs = $ms
            if ($summaryVm) { $summaryVm.SetPollingIntervalMs($ms) }
            if ($hostTabsCollection) {
                foreach ($ht in $hostTabsCollection) {
                    if ($ht -and $ht.SummaryVm) { $ht.SummaryVm.SetPollingIntervalMs($ms) }
                }
            }
        }
        $effIntervalMs = [int]$stateContainer.IntervalMs
        if ($effIntervalMs -lt 250) { $effIntervalMs = 1000 }
        $speedLabel = if ($effIntervalMs -eq 500) {
            "0.5s"
        } elseif (($effIntervalMs % 1000) -eq 0) {
            "$([int]($effIntervalMs / 1000))s"
        } elseif ($effIntervalMs -ge 1000) {
            "$([Math]::Round($effIntervalMs / 1000.0, 2).ToString('0.##', [System.Globalization.CultureInfo]::InvariantCulture))s"
        } else {
            "${effIntervalMs}ms"
        }

        if ($menuRate500ms)  { $menuRate500ms.IsChecked  = (-not $pause -and $effIntervalMs -eq 500) }
        if ($menuRate1s)     { $menuRate1s.IsChecked     = (-not $pause -and $effIntervalMs -eq 1000) }
        if ($menuRate2s)     { $menuRate2s.IsChecked     = (-not $pause -and $effIntervalMs -eq 2000) }
        if ($menuRate5s)     { $menuRate5s.IsChecked     = (-not $pause -and $effIntervalMs -eq 5000) }
        if ($menuRate10s)    { $menuRate10s.IsChecked    = (-not $pause -and $effIntervalMs -eq 10000) }
        if ($menuRatePaused) { $menuRatePaused.IsChecked = $pause }

        if ($ctxSpeed500ms)  { $ctxSpeed500ms.IsChecked  = (-not $pause -and $effIntervalMs -eq 500) }
        if ($ctxSpeed1s)     { $ctxSpeed1s.IsChecked     = (-not $pause -and $effIntervalMs -eq 1000) }
        if ($ctxSpeed2s)     { $ctxSpeed2s.IsChecked     = (-not $pause -and $effIntervalMs -eq 2000) }
        if ($ctxSpeed5s)     { $ctxSpeed5s.IsChecked     = (-not $pause -and $effIntervalMs -eq 5000) }
        if ($ctxSpeed10s)    { $ctxSpeed10s.IsChecked    = (-not $pause -and $effIntervalMs -eq 10000) }
        if ($ctxSpeedPaused) { $ctxSpeedPaused.IsChecked = $pause }

        if ($txtToolbarSpeed) {
            $txtToolbarSpeed.Text = $speedLabel
        }
        if ($btnToolbarSpeed) {
            $btnToolbarSpeed.ToolTip = if ($pause) {
                "Update Speed: Paused ($speedLabel when resumed) - Click to change refresh interval"
            } else {
                "Update Speed: $speedLabel (Click to change refresh interval)"
            }
        }

        &$updatePauseUi $pause

        if ($prevPaused -ne $pause) {
            if ($pause) {
                &$writeAuditLog "RATE" "Telemetry collection paused. Press Space or click Resume to continue."
            } else {
                &$writeAuditLog "RATE" "Telemetry collection resumed (Interval: $($stateContainer.IntervalMs) ms)."
            }
        }
        if (-not $pause -and $ms -ge 250 -and $prevInterval -ne $ms) {
            &$markUnsavedPrefs "Refresh Interval"
        }
        [void]$stateContainer.WakeEvent.Set()
    }

    $triggerImmediateRefresh = {
        if ($script:ActiveHostTab -and $engineHandle -and -not $script:ActiveHostTab.IsLocal) {
            $curTabState = [string]$stateContainer.ConnectionState
            if ($curTabState -in @("Disconnected", "NotConnected")) {
                &$writeAuditLog "CONNECT" "Retrying WinRM connection to '$($script:ActiveHostTab.Title)'..."
                & $engineHandle.SendCommand @{
                    CommandType = "ConnectTabSession"
                    TabId       = $script:ActiveHostTab.TabId
                } $null
                return
            }
        }
        &$setPollingRate $stateContainer.IntervalMs $false
    }

    if ($menuRate500ms)   { $menuRate500ms.add_Click({ &$setPollingRate 500 $false }) }
    if ($menuRate1s)      { $menuRate1s.add_Click({ &$setPollingRate 1000 $false }) }
    if ($menuRate2s)      { $menuRate2s.add_Click({ &$setPollingRate 2000 $false }) }
    if ($menuRate5s)      { $menuRate5s.add_Click({ &$setPollingRate 5000 $false }) }
    if ($menuRate10s)     { $menuRate10s.add_Click({ &$setPollingRate 10000 $false }) }
    if ($menuRatePaused)  { $menuRatePaused.add_Click({ &$setPollingRate $stateContainer.IntervalMs (-not [bool]$stateContainer.IsPaused) }) }
    if ($btnToolbarPause) { $btnToolbarPause.add_Click({ &$setPollingRate $stateContainer.IntervalMs (-not [bool]$stateContainer.IsPaused) }) }

    if ($ctxSpeed500ms)   { $ctxSpeed500ms.add_Click({ &$setPollingRate 500 $false }) }
    if ($ctxSpeed1s)      { $ctxSpeed1s.add_Click({ &$setPollingRate 1000 $false }) }
    if ($ctxSpeed2s)      { $ctxSpeed2s.add_Click({ &$setPollingRate 2000 $false }) }
    if ($ctxSpeed5s)      { $ctxSpeed5s.add_Click({ &$setPollingRate 5000 $false }) }
    if ($ctxSpeed10s)     { $ctxSpeed10s.add_Click({ &$setPollingRate 10000 $false }) }
    if ($ctxSpeedPaused)  { $ctxSpeedPaused.add_Click({ &$setPollingRate $stateContainer.IntervalMs (-not [bool]$stateContainer.IsPaused) }) }
    if ($btnToolbarSpeed -and $ctxToolbarSpeed) {
        $btnToolbarSpeed.add_Click({
            $ctxToolbarSpeed.PlacementTarget = $btnToolbarSpeed
            $ctxToolbarSpeed.Placement = [System.Windows.Controls.Primitives.PlacementMode]::Bottom
            $ctxToolbarSpeed.IsOpen = $true
        })
    }
    # 11. Audit Log Pane & Telemetry Stream Controls
    $menuViewLog       = $window.FindName("MenuViewLog")
    $btnShowLog        = $window.FindName("BtnShowLog")
    $btnToggleLogPane  = $window.FindName("BtnToggleLogPane")
    $btnClearLog       = $window.FindName("BtnClearLog")
    $btnCopyLog        = $window.FindName("BtnCopyLog")
    $chkStreamTicks    = $window.FindName("ChkStreamTicks")
    $chkLogAutoScroll  = $window.FindName("ChkLogAutoScroll")
    $logPaneResizer    = $window.FindName("LogPaneResizer")
    $hostTabBar        = $window.FindName("HostTabBar")
    $netEtwAlertBanner = $window.FindName("NetEtwAlertBanner")
    $minLogPaneHeight     = 85.0
    $defaultLogPaneHeight = 175.0
    $logResizeState       = @{
        StartMouseY = 0.0
        StartHeight = 175.0
    }

    $getMaxLogPaneHeight = {
        $uiScale = if ($stateContainer.ContainsKey('UiScalePct') -and [int]$stateContainer.UiScalePct -gt 0) { [double]$stateContainer.UiScalePct / 100.0 } else { 1.0 }
        $rawWinH = if ($window.ActualHeight -gt 0) { [double]$window.ActualHeight } elseif (-not [double]::IsNaN($window.Height) -and $window.Height -gt 0) { [double]$window.Height } else { 780.0 }
        $winH = $rawWinH / $uiScale
        $twoThirdsCap = [Math]::Floor($winH * (2.0 / 3.0))
        $chromeH = 54.0
        if ($hostTabBar -and $hostTabBar.ActualHeight -gt 0) { $chromeH += $hostTabBar.ActualHeight } else { $chromeH += 32.0 }
        if ($summaryBar -and $summaryBar.ActualHeight -gt 0) { $chromeH += $summaryBar.ActualHeight } else { $chromeH += 38.0 }
        if ($netEtwAlertBanner -and $netEtwAlertBanner.Visibility -eq [System.Windows.Visibility]::Visible) {
            $chromeH += $(if ($netEtwAlertBanner.ActualHeight -gt 0) { $netEtwAlertBanner.ActualHeight } else { 32.0 })
        }
        $headroomCap = [Math]::Floor($winH - $chromeH - 120.0)
        $effectiveMax = [Math]::Min($twoThirdsCap, $headroomCap)
        return [double][Math]::Max($minLogPaneHeight, $effectiveMax)
    }

    $clampLogPaneHeight = {
        param([double]$requestedHeight = -1.0)
        if (-not $logPane) { return }
        if ($window.WindowState -eq [System.Windows.WindowState]::Minimized) { return }
        $winH = if ($window.ActualHeight -gt 0) { [double]$window.ActualHeight } elseif (-not [double]::IsNaN($window.Height) -and $window.Height -gt 0) { [double]$window.Height } else { 780.0 }
        if ($winH -lt 200.0) { return }

        $curH = if ($requestedHeight -gt 0) {
            $requestedHeight
        } elseif (-not [double]::IsNaN($logPane.Height) -and $logPane.Height -gt 0) {
            [double]$logPane.Height
        } elseif ($logPane.ActualHeight -gt 0) {
            [double]$logPane.ActualHeight
        } else {
            $defaultLogPaneHeight
        }

        $maxH = [double](& $getMaxLogPaneHeight)
        $clampedH = [Math]::Max($minLogPaneHeight, [Math]::Min($maxH, $curH))
        if ([double]::IsNaN($logPane.Height) -or [Math]::Abs($logPane.Height - $clampedH) -ge 0.5) {
            $logPane.Height = $clampedH
        }
    }

    if ($logPaneResizer) {
        $logPaneResizer.add_DragStarted({
            param($sender, $e)
            if (-not $logPane) { return }
            $logResizeState.StartMouseY = [System.Windows.Input.Mouse]::GetPosition($window).Y
            $curH = if ($logPane.ActualHeight -gt 0) {
                [double]$logPane.ActualHeight
            } elseif (-not [double]::IsNaN($logPane.Height) -and $logPane.Height -gt 0) {
                [double]$logPane.Height
            } else {
                $defaultLogPaneHeight
            }
            $logResizeState.StartHeight = $curH
        })
        $logPaneResizer.add_DragDelta({
            param($sender, $e)
            if (-not $logPane) { return }
            $uiScale = if ($stateContainer.ContainsKey('UiScalePct') -and [int]$stateContainer.UiScalePct -gt 0) { [double]$stateContainer.UiScalePct / 100.0 } else { 1.0 }
            $curMouseY = [System.Windows.Input.Mouse]::GetPosition($window).Y
            $deltaY = ($logResizeState.StartMouseY - $curMouseY) / $uiScale
            $targetH = $logResizeState.StartHeight + $deltaY
            & $clampLogPaneHeight $targetH
        })
        $logPaneResizer.add_MouseDoubleClick({
            param($sender, $e)
            & $clampLogPaneHeight $defaultLogPaneHeight
            $e.Handled = $true
        })
    }
    $window.add_SizeChanged({ & $clampLogPaneHeight })
    $window.add_StateChanged({
        if ($window.WindowState -ne [System.Windows.WindowState]::Minimized) {
            & $clampLogPaneHeight
        }
    })

    if ($menuVerbose) {
        $menuVerbose.add_Click({
            $val = [bool]$menuVerbose.IsChecked
            $stateContainer.VerboseTelemetryLog = $val
            if ($chkStreamTicks) { $chkStreamTicks.IsChecked = $val }
            if ($val -and $logPane) {
                $logPane.Visibility = "Visible"
                & $clampLogPaneHeight
                if ($menuViewLog) { $menuViewLog.IsChecked = $true }
                if ($txtLogConsole -and [bool]$stateContainer.LogAutoScroll) {
                    try {
                        $stateContainer.IsAppendingLog = $true
                        $txtLogConsole.ScrollToEnd()
                    } finally {
                        $stateContainer.IsAppendingLog = $false
                    }
                }
            }
            &$markUnsavedPrefs "Verbose Log"
        })
    }
    if ($chkStreamTicks) {
        $chkStreamTicks.add_Click({
            $val = [bool]$chkStreamTicks.IsChecked
            $stateContainer.VerboseTelemetryLog = $val
            if ($menuVerbose) { $menuVerbose.IsChecked = $val }
            &$markUnsavedPrefs "Verbose Log"
        })
    }
    if ($chkLogAutoScroll) {
        $chkLogAutoScroll.add_Click({
            $val = [bool]$chkLogAutoScroll.IsChecked
            $stateContainer.LogAutoScroll = $val
            if ($val -and $txtLogConsole) {
                try {
                    $stateContainer.IsAppendingLog = $true
                    $txtLogConsole.ScrollToEnd()
                } finally {
                    $stateContainer.IsAppendingLog = $false
                }
            }
            &$markUnsavedPrefs "Log Console"
        })
    }
    if ($txtLogConsole) {
        $txtLogConsole.AddHandler(
            [System.Windows.Controls.ScrollViewer]::ScrollChangedEvent,
            [System.Windows.Controls.ScrollChangedEventHandler]{
                param($sender, $e)
                if ($stateContainer.IsAppendingLog) { return }
                if ($e.ViewportHeight -le 0) { return }
                if ($e.ViewportHeightChange -ne 0) {
                    if ([bool]$stateContainer.LogAutoScroll) {
                        try {
                            $stateContainer.IsAppendingLog = $true
                            $txtLogConsole.ScrollToEnd()
                        } finally {
                            $stateContainer.IsAppendingLog = $false
                        }
                    }
                    return
                }
                if ($e.VerticalChange -eq 0 -and $e.ExtentHeightChange -ne 0) { return }

                $atBottom = ($e.VerticalOffset + $e.ViewportHeight) -ge ($e.ExtentHeight - 4.0)
                if ($e.VerticalChange -lt 0 -and -not $atBottom) {
                    if ($stateContainer.LogAutoScroll) {
                        $stateContainer.LogAutoScroll = $false
                        if ($chkLogAutoScroll -and $chkLogAutoScroll.IsChecked -ne $false) {
                            $chkLogAutoScroll.IsChecked = $false
                        }
                    }
                } elseif ($e.VerticalChange -gt 0 -and $atBottom) {
                    if (-not $stateContainer.LogAutoScroll) {
                        $stateContainer.LogAutoScroll = $true
                        if ($chkLogAutoScroll -and $chkLogAutoScroll.IsChecked -ne $true) {
                            $chkLogAutoScroll.IsChecked = $true
                        }
                    }
                }
            }
        )
    }

    $toggleLogPane = {
        if ($logPane.Visibility -eq "Visible") {
            $logPane.Visibility = "Collapsed"
            if ($menuViewLog) { $menuViewLog.IsChecked = $false }
        } else {
            $logPane.Visibility = "Visible"
            & $clampLogPaneHeight
            if ($menuViewLog) { $menuViewLog.IsChecked = $true }
            if ($txtLogConsole -and [bool]$stateContainer.LogAutoScroll) {
                try {
                    $stateContainer.IsAppendingLog = $true
                    $txtLogConsole.ScrollToEnd()
                } finally {
                    $stateContainer.IsAppendingLog = $false
                }
            }
        }
        &$markUnsavedPrefs "Log Console"
    }
    if ($menuViewLog)      { $menuViewLog.add_Click($toggleLogPane) }
    if ($btnShowLog)       { $btnShowLog.add_Click($toggleLogPane) }
    if ($btnToggleLogPane) { $btnToggleLogPane.add_Click($toggleLogPane) }
    if ($btnClearLog)      {
        $btnClearLog.add_Click({
            if ($txtLogConsole) {
                try {
                    $stateContainer.IsAppendingLog = $true
                    $txtLogConsole.Clear()
                } finally {
                    $stateContainer.IsAppendingLog = $false
                }
            }
            $stateContainer.LogAutoScroll = $true
            if ($chkLogAutoScroll) { $chkLogAutoScroll.IsChecked = $true }
        })
    }
    $copyToClipboardSafe = {
        param([string]$text, [string]$auditCategory = "", [string]$auditMessage = "")
        if ([string]::IsNullOrEmpty($text)) { return $false }
        $copied = $false
        $lastErr = $null
        try {
            $ownerHandle = [System.Windows.Interop.WindowInteropHelper]::new($window).Handle
            $copied = Set-PSRPMClipboardText -Text $text -OwnerHandle $ownerHandle
        } catch {
            $lastErr = $_
        }
        if ($copied) {
            if ($auditCategory -and $auditMessage) {
                &$writeAuditLog $auditCategory $auditMessage
            }
            return $true
        }
        $errDetail = if ($lastErr -and $lastErr.Exception) { $lastErr.Exception.Message } else { "Clipboard busy" }
        &$writeAuditLog "WARN" "Clipboard copy failed: $errDetail"
        return $false
    }
    if ($btnCopyLog)       { $btnCopyLog.add_Click({ if ($txtLogConsole -and $txtLogConsole.Text) { [void](&$copyToClipboardSafe $txtLogConsole.Text "" "") } }) }

    # 12. Process & Service Operations Dispatcher
    $menuConfirmKill = $window.FindName("MenuConfirmKill")
    if ($menuConfirmKill) {
        $menuConfirmKill.add_Click({
            &$markUnsavedPrefs "Confirm Kill"
        })
    }
    $jssAction = [System.Web.Script.Serialization.JavaScriptSerializer]::new()
    $jssAction.MaxJsonLength = 10485760

    # 12A. Customizable Process Columns Engine (Visibility, Ordering, Widths, Header Menu & Picker Dialog)
    $colCatalog = Get-PSRPMColumnCatalog
    $colDefByKey = [ordered]@{}
    $colObjByKey = [ordered]@{}
    $colKeyByObj = [System.Collections.Generic.Dictionary[Object, string]]::new()
    foreach ($cDef in $colCatalog) {
        $k = [string]$cDef.Key
        $colDefByKey[$k] = $cDef
        $cObj = $window.FindName([string]$cDef.ControlName)
        if ($cObj) {
            $colObjByKey[$k] = $cObj
            $colKeyByObj[$cObj] = $k
        }
    }
    if ($gridProcesses) {
        $reorderGuard = @{ Busy = $false }
        $gridProcesses.add_ColumnReordering({
            param($s, $e)
            if ($stateContainer.LayoutMode -eq "Mini" -or ($colObjByKey.Contains("Process") -and $e.Column -eq $colObjByKey["Process"])) {
                $e.Cancel = $true
            }
        })
        $gridProcesses.add_ColumnReordered({
            param($s, $e)
            if ($reorderGuard.Busy) { return }
            if ($colObjByKey.Contains("Process") -and $colObjByKey["Process"].DisplayIndex -ne 0) {
                $reorderGuard.Busy = $true
                $window.Dispatcher.BeginInvoke([System.Windows.Threading.DispatcherPriority]::Input, [Action]({
                    try {
                        if ($colObjByKey.Contains("Process") -and $colObjByKey["Process"].DisplayIndex -ne 0) {
                            $colObjByKey["Process"].DisplayIndex = 0
                        }
                    } finally {
                        $reorderGuard.Busy = $false
                    }
                })) | Out-Null
            }
            if ($stateContainer.LayoutMode -ne "Mini") {
                &$markUnsavedPrefs "Column Order"
            }
        })
    }

    if ($colObjByKey.Contains("ProcessTimeline")) {
        $colTl = $colObjByKey["ProcessTimeline"]
        try {
            $tlTip = [PSRPMTimelineToolTip]::new()
            $tlCellStyle = [System.Windows.Style]::new([System.Windows.Controls.DataGridCell], $gridProcesses.CellStyle)
            $tlCellStyle.Setters.Add([System.Windows.Setter]::new([System.Windows.FrameworkElement]::ToolTipProperty, $tlTip))
            $colTl.CellStyle = $tlCellStyle
        } catch {}
    }

    # Lazy OnOpened ToolTips for Process & Metric Cells (0 StringBuilder / PropertyChanged overhead on unhovered rows)
    if ($colObjByKey.Contains("Process")) {
        Set-PSRPMProcessHoverStyle -Window $window -Grid $gridProcesses -Column $colObjByKey["Process"]
    }
    foreach ($metricTipSpec in @(
        @{ Key = "CPU";             Kind = "Cpu" }
        @{ Key = "CpuDelta";        Kind = "Cpu" }
        @{ Key = "PrivateBytes";    Kind = "Private" }
        @{ Key = "PrivateDelta";    Kind = "Private" }
        @{ Key = "WorkingSet";      Kind = "Ws" }
        @{ Key = "WorkingSetDelta"; Kind = "Ws" }
        @{ Key = "Handles";         Kind = "Handles" }
    )) {
        if ($colObjByKey.Contains($metricTipSpec.Key)) {
            try {
                $cellTip = [PSRPMCellToolTip]::new([string]$metricTipSpec.Kind)
                $mCellStyle = [System.Windows.Style]::new([System.Windows.Controls.DataGridCell], $gridProcesses.CellStyle)
                $mCellStyle.Setters.Add([System.Windows.Setter]::new([System.Windows.FrameworkElement]::ToolTipProperty, $cellTip))
                $colObjByKey[$metricTipSpec.Key].CellStyle = $mCellStyle
            } catch {}
        }
    }

    $script:ShowNetTotalCol = $true
    $script:ShowTreeNetCol  = $true
    $script:ShowRxTxCols    = $false
    $script:NetBannerDismissedCap = 0

    $script:UserVisibleCols = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $script:ColumnOrderList = [System.Collections.Generic.List[string]]::new()
    $script:ColumnWidthsMap = @{}
    foreach ($cDef in $colCatalog) {
        $ck = [string]$cDef.Key
        if ([bool]$cDef.DefaultVisible) { [void]$script:UserVisibleCols.Add($ck) }
        $script:ColumnOrderList.Add($ck)
    }

    $applyColumnLayout = {
        param([bool]$applyWidths = $false)
        if (-not $gridProcesses) { return }

        $isNetActive = ([int]$stateContainer.NetEtwCap -eq 1)

        if ($stateContainer.LayoutMode -eq "Mini") {
            $miniCols = [System.Collections.Generic.List[string]]::new()
            $miniCols.Add("Process")
            $miniCols.Add("CPU")
            if ($isNetActive) { $miniCols.Add("NetTotal") }
            $miniCols.Add("PrivateBytes")
            $miniCols.Add("PID")

            $miniColSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
            foreach ($mk in $miniCols) { [void]$miniColSet.Add($mk) }

            foreach ($cDef in $colCatalog) {
                $ck = [string]$cDef.Key
                $cObj = $colObjByKey[$ck]
                if (-not $cObj) { continue }
                $wantVis = $miniColSet.Contains($ck)
                $targetVis = if ($wantVis) { [System.Windows.Visibility]::Visible } else { [System.Windows.Visibility]::Collapsed }
                if ($cObj.Visibility -ne $targetVis) {
                    $cObj.Visibility = $targetVis
                }
                if ($wantVis -and $applyWidths) {
                    $procMiniW = if ($isNetActive) { 210.0 } else { 274.0 }
                    switch ($ck) {
                        "Process"      { $cObj.Width = [System.Windows.Controls.DataGridLength]::new($procMiniW) }
                        "CPU"          { $cObj.Width = [System.Windows.Controls.DataGridLength]::new(60.0) }
                        "NetTotal"     { $cObj.Width = [System.Windows.Controls.DataGridLength]::new(74.0) }
                        "PrivateBytes" { $cObj.Width = [System.Windows.Controls.DataGridLength]::new(86.0) }
                        "PID"          { $cObj.Width = [System.Windows.Controls.DataGridLength]::new(56.0) }
                    }
                }
            }

            $maxMiniIdx = $gridProcesses.Columns.Count - 1
            for ($mi = 0; $mi -lt $miniCols.Count; $mi++) {
                if ($mi -gt $maxMiniIdx) { break }
                $mObj = $colObjByKey[$miniCols[$mi]]
                if ($mObj -and $mObj.DisplayIndex -ne $mi) {
                    try { $mObj.DisplayIndex = $mi } catch {}
                }
            }

            if (-not [bool]$stateContainer.IsTreeMode) {
                $curSort = [string]$stateContainer.SortProperty
                $sortStillVisible = $false
                foreach ($c in $gridProcesses.Columns) {
                    if ($c.SortMemberPath -eq $curSort -and $c.Visibility -eq [System.Windows.Visibility]::Visible) {
                        $sortStillVisible = $true
                        break
                    }
                }
                if (-not $sortStillVisible) {
                    &$setViewMode $true
                }
            }
            $stateContainer.IsTimelineColVisible = $false
            return
        }

        # 1. Apply Visibility (respecting Net ETW active state + locked Process column)
        [void]$script:UserVisibleCols.Add("Process")
        foreach ($cDef in $colCatalog) {
            $ck = [string]$cDef.Key
            $cObj = $colObjByKey[$ck]
            if (-not $cObj) { continue }

            $wantVis = $false
            if ([bool]$cDef.IsLocked) {
                $wantVis = $true
            } elseif ([bool]$cDef.IsNetEtw) {
                if ($isNetActive) {
                    switch ($ck) {
                        "NetTotal" { $wantVis = [bool]$script:ShowNetTotalCol }
                        "TreeNet"  { $wantVis = [bool]$script:ShowTreeNetCol }
                        "NetRx"    { $wantVis = [bool]$script:ShowRxTxCols }
                        "NetTx"    { $wantVis = [bool]$script:ShowRxTxCols }
                    }
                }
            } else {
                $wantVis = $script:UserVisibleCols.Contains($ck)
            }

            $targetVis = if ($wantVis) { [System.Windows.Visibility]::Visible } else { [System.Windows.Visibility]::Collapsed }
            if ($cObj.Visibility -ne $targetVis) {
                $cObj.Visibility = $targetVis
            }

            if ($applyWidths) {
                $wVal = [double]$cDef.DefaultWidth
                if ($script:ColumnWidthsMap.ContainsKey($ck)) {
                    $customW = [double]$script:ColumnWidthsMap[$ck]
                    if ($customW -ge 40.0 -and $customW -le 1200.0) {
                        $wVal = $customW
                    }
                }
                $cObj.Width = [System.Windows.Controls.DataGridLength]::new($wVal)
            }
        }

        # 2. Apply DisplayIndex Ordering (Process pinned at 0)
        $orderedKeys = [System.Collections.Generic.List[string]]::new()
        $seenOrder = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        [void]$seenOrder.Add("Process")
        $orderedKeys.Add("Process")
        foreach ($ok in $script:ColumnOrderList) {
            if ($colObjByKey.Contains($ok) -and $seenOrder.Add($ok)) {
                $orderedKeys.Add($ok)
            }
        }
        foreach ($cDef in $colCatalog) {
            $dk = [string]$cDef.Key
            if ($colObjByKey.Contains($dk) -and $seenOrder.Add($dk)) {
                $orderedKeys.Add($dk)
            }
        }
        $script:ColumnOrderList.Clear()
        foreach ($ok in $orderedKeys) { $script:ColumnOrderList.Add($ok) }

        $maxIdx = $gridProcesses.Columns.Count - 1
        for ($di = 0; $di -lt $orderedKeys.Count; $di++) {
            if ($di -gt $maxIdx) { break }
            $cObj = $colObjByKey[$orderedKeys[$di]]
            if ($cObj -and $cObj.DisplayIndex -ne $di) {
                try { $cObj.DisplayIndex = $di } catch {}
            }
        }

        $tlNowVis = ($colObjByKey.Contains("ProcessTimeline") -and $colObjByKey["ProcessTimeline"].Visibility -eq [System.Windows.Visibility]::Visible)
        $tlWasVis = [bool]$stateContainer.IsTimelineColVisible
        $stateContainer.IsTimelineColVisible = $tlNowVis
        if ($tlNowVis -and -not $tlWasVis -and $engineHandle -and $engineHandle.RefreshTimeline) {
            & $engineHandle.RefreshTimeline 0L $true
        }

        # 3. Sort Guard: if current flat-sort column is now hidden, return cleanly to Tree Mode
        if (-not [bool]$stateContainer.IsTreeMode) {
            $curSort = [string]$stateContainer.SortProperty
            $sortStillVisible = $false
            foreach ($c in $gridProcesses.Columns) {
                if ($c.SortMemberPath -eq $curSort -and $c.Visibility -eq [System.Windows.Visibility]::Visible) {
                    $sortStillVisible = $true
                    break
                }
            }
            if (-not $sortStillVisible) {
                &$setViewMode $true
            }
        }
    }

    $syncLiveOrderAndWidths = {
        if (-not $gridProcesses) { return }
        if ($stateContainer.LayoutMode -eq "Mini") { return }
        $pairs = [System.Collections.Generic.List[Object]]::new()
        foreach ($cDef in $colCatalog) {
            $ck = [string]$cDef.Key
            $cObj = $colObjByKey[$ck]
            if ($cObj) {
                $pairs.Add([PSCustomObject]@{ Key = $ck; DisplayIndex = [int]$cObj.DisplayIndex })
                if ($cObj.Visibility -eq [System.Windows.Visibility]::Visible) {
                    $wPx = if ($cObj.ActualWidth -ge 40.0) { [double]$cObj.ActualWidth } elseif ($cObj.Width.DisplayValue -ge 40.0) { [double]$cObj.Width.DisplayValue } else { [double]$cDef.DefaultWidth }
                    $script:ColumnWidthsMap[$ck] = [Math]::Round([Math]::Max(40.0, [Math]::Min(1200.0, $wPx)), 1)
                }
            }
        }
        $sortedPairs = $pairs | Sort-Object -Property DisplayIndex
        $script:ColumnOrderList.Clear()
        [void]$script:ColumnOrderList.Add("Process")
        foreach ($sp in $sortedPairs) {
            if ($sp.Key -ne "Process") { $script:ColumnOrderList.Add($sp.Key) }
        }
    }

    $autoFitVisibleColumns = {
        if (-not $gridProcesses) { return }
        foreach ($cDef in $colCatalog) {
            $cObj = $colObjByKey[[string]$cDef.Key]
            if ($cObj -and $cObj.Visibility -eq [System.Windows.Visibility]::Visible) {
                $cObj.Width = [System.Windows.Controls.DataGridLength]::Auto
            }
        }
        $gridProcesses.UpdateLayout()
        foreach ($cDef in $colCatalog) {
            $ck = [string]$cDef.Key
            $cObj = $colObjByKey[$ck]
            if ($cObj -and $cObj.Visibility -eq [System.Windows.Visibility]::Visible) {
                $fitW = [Math]::Max(52.0, [Math]::Min(480.0, [Math]::Ceiling($cObj.ActualWidth + 6.0)))
                $cObj.Width = [System.Windows.Controls.DataGridLength]::new($fitW)
                $script:ColumnWidthsMap[$ck] = $fitW
            }
        }
        &$markUnsavedPrefs "Columns"
    }

    $resetColumnsToDefault = {
        $script:UserVisibleCols.Clear()
        $script:ColumnOrderList.Clear()
        $script:ColumnWidthsMap = @{}
        foreach ($cDef in $colCatalog) {
            $ck = [string]$cDef.Key
            if ([bool]$cDef.DefaultVisible) { [void]$script:UserVisibleCols.Add($ck) }
            $script:ColumnOrderList.Add($ck)
        }
        $script:ShowNetTotalCol = $true
        $script:ShowTreeNetCol  = $true
        $script:ShowRxTxCols    = $false
        if ($menuColTreeNet) { $menuColTreeNet.IsChecked = $true }
        if ($menuColNetRxTx) { $menuColNetRxTx.IsChecked = $false }
        &$applyColumnLayout $true
        &$markUnsavedPrefs "Columns"
        &$writeAuditLog "VIEW" "Reset Process columns to default layout."
    }

    $openSelectColumnsDialog = {
        if (-not [System.IO.File]::Exists($selectColsXamlPath)) { return }
        &$syncLiveOrderAndWidths

        $scBytes = [System.IO.File]::ReadAllBytes($selectColsXamlPath)
        $msSc = [System.IO.MemoryStream]::new($scBytes)
        $scWin = [System.Windows.Markup.XamlReader]::Load($msSc)
        $msSc.Close()

        $scWin.Owner = $window
        if ($appIconFrame) { $scWin.Icon = $appIconFrame }
        &$syncDialogThemeBrushes $scWin

        $txtColFilter        = $scWin.FindName("TxtColFilter")
        $btnColFilterClear   = $scWin.FindName("BtnColFilterClear")
        $lstAvailCols        = $scWin.FindName("LstAvailableColumns")
        $lstColOrder         = $scWin.FindName("LstColumnOrder")
        $txtSelCount         = $scWin.FindName("TxtSelectedCount")
        $btnMoveUp           = $scWin.FindName("BtnColMoveUp")
        $btnMoveDown         = $scWin.FindName("BtnColMoveDown")
        $btnPresetDefault    = $scWin.FindName("BtnPresetDefault")
        $btnPresetProcExp    = $scWin.FindName("BtnPresetProcExp")
        $btnPresetForensic   = $scWin.FindName("BtnPresetForensic")
        $btnPresetDiskIo     = $scWin.FindName("BtnPresetDiskIo")
        $btnResetCols        = $scWin.FindName("BtnColResetDefaults")
        $btnColOk            = $scWin.FindName("BtnColOk")

        $availItems = [System.Collections.ObjectModel.ObservableCollection[Object]]::new()
        $orderItems = [System.Collections.ObjectModel.ObservableCollection[Object]]::new()
        $dlgState   = @{
            SuppressRebuild = $false
            OrderKeys       = [System.Collections.Generic.List[string]]::new()
        }
        foreach ($ok in $script:ColumnOrderList) { $dlgState.OrderKeys.Add($ok) }

        $itemByKey = @{}
        $isNetActiveNow = ([int]$stateContainer.NetEtwCap -eq 1)

        $rebuildOrderList = {
            param([string]$selectKey)
            $orderItems.Clear()
            $visNum = 1
            $activeVisCount = 0
            $etwGatedCount  = 0
            foreach ($ok in $dlgState.OrderKeys) {
                $it = $itemByKey[$ok]
                if ($it -and [bool]$it.IsChecked) {
                    $isGated = ([bool]$it.IsNetEtw -and -not $isNetActiveNow)
                    $suffix = if ($it.IsLocked) { " (Locked)" } elseif ($isGated) { " (ETW off)" } else { "" }
                    if ($isGated) { $etwGatedCount++ } else { $activeVisCount++ }
                    $oObj = [PSCustomObject]@{
                        Key        = $ok
                        IsLocked   = [bool]$it.IsLocked
                        OrderLabel = ("{0}. {1}{2}" -f $visNum, $it.Header, $suffix)
                    }
                    $orderItems.Add($oObj)
                    $visNum++
                }
            }
            if ($txtSelCount) {
                if ($etwGatedCount -gt 0) {
                    $txtSelCount.Text = ("{0} of {1} visible (+{2} ETW off)" -f $activeVisCount, $availItems.Count, $etwGatedCount)
                } else {
                    $txtSelCount.Text = ("{0} of {1} visible" -f $activeVisCount, $availItems.Count)
                }
            }
            if ($selectKey) {
                for ($oi = 0; $oi -lt $orderItems.Count; $oi++) {
                    if ($orderItems[$oi].Key -eq $selectKey) {
                        $lstColOrder.SelectedIndex = $oi
                        break
                    }
                }
            }
        }

        foreach ($cDef in $colCatalog) {
            $ck = [string]$cDef.Key
            $initChecked = if ([bool]$cDef.IsLocked) {
                $true
            } elseif ([bool]$cDef.IsNetEtw) {
                switch ($ck) {
                    "NetTotal" { [bool]$script:ShowNetTotalCol }
                    "TreeNet"  { [bool]$script:ShowTreeNetCol }
                    "NetRx"    { [bool]$script:ShowRxTxCols }
                    "NetTx"    { [bool]$script:ShowRxTxCols }
                    default    { $false }
                }
            } else {
                $script:UserVisibleCols.Contains($ck)
            }

            $rowObj = [PSCustomObject]@{
                Key            = $ck
                Header         = [string]$cDef.Header
                Group          = [string]$cDef.Group
                Hint           = [string]$cDef.Hint
                IsLocked       = [bool]$cDef.IsLocked
                IsNetEtw       = [bool]$cDef.IsNetEtw
                IsCheckEnabled = (-not [bool]$cDef.IsLocked)
                IsChecked      = $initChecked
                RowVisibility  = "Visible"
            }
            $itemByKey[$ck] = $rowObj
            $availItems.Add($rowObj)
        }

        $lstAvailCols.ItemsSource = $availItems
        $lstColOrder.ItemsSource  = $orderItems
        &$rebuildOrderList ""

        # Sync Display Order when any checkbox in LstAvailableColumns toggles
        $lstAvailCols.AddHandler(
            [System.Windows.Controls.Primitives.ToggleButton]::CheckedEvent,
            [System.Windows.RoutedEventHandler]({
                param($s, $ev)
                if ($ev.OriginalSource -is [System.Windows.Controls.CheckBox] -and $ev.OriginalSource.DataContext) {
                    $ev.OriginalSource.DataContext.IsChecked = [bool]$ev.OriginalSource.IsChecked
                }
                if (-not $dlgState.SuppressRebuild) { &$rebuildOrderList "" }
            })
        )
        $lstAvailCols.AddHandler(
            [System.Windows.Controls.Primitives.ToggleButton]::UncheckedEvent,
            [System.Windows.RoutedEventHandler]({
                param($s, $ev)
                if ($ev.OriginalSource -is [System.Windows.Controls.CheckBox] -and $ev.OriginalSource.DataContext) {
                    $ev.OriginalSource.DataContext.IsChecked = [bool]$ev.OriginalSource.IsChecked
                }
                if (-not $dlgState.SuppressRebuild) { &$rebuildOrderList "" }
            })
        )
        $lstAvailCols.add_PreviewKeyDown({
            param($s, $ev)
            if ($ev.Key -eq [System.Windows.Input.Key]::Space -and $lstAvailCols.SelectedItem) {
                $selItem = $lstAvailCols.SelectedItem
                if ([bool]$selItem.IsCheckEnabled) {
                    $lbi = $lstAvailCols.ItemContainerGenerator.ContainerFromItem($selItem)
                    $foundCb = $null
                    if ($lbi) {
                        $qVis = [System.Collections.Generic.Queue[System.Windows.DependencyObject]]::new()
                        $qVis.Enqueue($lbi)
                        while ($qVis.Count -gt 0) {
                            $curVis = $qVis.Dequeue()
                            if ($curVis -is [System.Windows.Controls.CheckBox]) {
                                $foundCb = $curVis
                                break
                            }
                            $cc = [System.Windows.Media.VisualTreeHelper]::GetChildrenCount($curVis)
                            for ($ci = 0; $ci -lt $cc; $ci++) {
                                $qVis.Enqueue([System.Windows.Media.VisualTreeHelper]::GetChild($curVis, $ci))
                            }
                        }
                    }
                    if ($foundCb -and $foundCb.IsEnabled) {
                        $foundCb.IsChecked = (-not [bool]$foundCb.IsChecked)
                    } else {
                        $selItem.IsChecked = (-not [bool]$selItem.IsChecked)
                        if (-not $dlgState.SuppressRebuild) { &$rebuildOrderList "" }
                    }
                }
                $ev.Handled = $true
            }
        })

        $applyFilter = {
            $q = if ($txtColFilter) { $txtColFilter.Text.Trim() } else { "" }
            foreach ($it in $availItems) {
                $vis = if ([string]::IsNullOrWhiteSpace($q)) {
                    "Visible"
                } elseif (
                    $it.Header.IndexOf($q, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 -or
                    $it.Group.IndexOf($q, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 -or
                    $it.Hint.IndexOf($q, [System.StringComparison]::OrdinalIgnoreCase) -ge 0
                ) {
                    "Visible"
                } else {
                    "Collapsed"
                }
                $it.RowVisibility = $vis
            }
            $lstAvailCols.ItemsSource = $null
            $lstAvailCols.ItemsSource = $availItems
        }

        if ($txtColFilter)      { $txtColFilter.add_TextChanged({ &$applyFilter }) }
        if ($btnColFilterClear) { $btnColFilterClear.add_Click({ $txtColFilter.Text = ""; $txtColFilter.Focus() }) }

        $applyPreset = {
            param([string[]]$visibleOrder)
            $dlgState.SuppressRebuild = $true
            try {
                $visSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
                [void]$visSet.Add("Process")
                foreach ($vk in $visibleOrder) { [void]$visSet.Add($vk) }

                $newOrder = [System.Collections.Generic.List[string]]::new()
                $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
                [void]$seen.Add("Process")
                $newOrder.Add("Process")
                foreach ($vk in $visibleOrder) {
                    if ($itemByKey.ContainsKey($vk) -and $seen.Add($vk)) { $newOrder.Add($vk) }
                }
                foreach ($cDef in $colCatalog) {
                    $ck = [string]$cDef.Key
                    if ($seen.Add($ck)) { $newOrder.Add($ck) }
                }
                $dlgState.OrderKeys = $newOrder

                foreach ($it in $availItems) {
                    $it.IsChecked = $visSet.Contains($it.Key)
                }
                $lstAvailCols.Items.Refresh()
            } finally {
                $dlgState.SuppressRebuild = $false
            }
            &$rebuildOrderList ""
        }

        if ($btnPresetDefault) {
            $btnPresetDefault.add_Click({
                $defKeys = @($colCatalog | Where-Object { $_.DefaultVisible } | ForEach-Object { [string]$_.Key })
                &$applyPreset $defKeys
            })
        }
        if ($btnPresetProcExp) {
            $btnPresetProcExp.add_Click({
                &$applyPreset @("Process", "CPU", "TreeCPU", "PrivateBytes", "WorkingSet", "PID", "Description", "CompanyName", "Version", "CommandLine", "User", "Handles")
            })
        }
        if ($btnPresetForensic) {
            $btnPresetForensic.add_Click({
                &$applyPreset @("Process", "PID", "ParentPID", "User", "SessionId", "Architecture", "StartTime", "Version", "CompanyName", "Path", "CommandLine")
            })
        }
        if ($btnPresetDiskIo) {
            $btnPresetDiskIo.add_Click({
                &$applyPreset @("Process", "CPU", "TreeCPU", "IoTotal", "TreeIo", "IoRead", "IoWrite", "PageFaults", "PrivateBytes", "PID", "Description", "User")
            })
        }
        if ($btnResetCols) {
            $btnResetCols.add_Click({
                $defKeys = @($colCatalog | Where-Object { $_.DefaultVisible } | ForEach-Object { [string]$_.Key })
                &$applyPreset $defKeys
            })
        }

        $moveSelectedOrder = {
            param([int]$delta)
            $sel = $lstColOrder.SelectedItem
            if (-not $sel -or $sel.IsLocked) { return }
            $curVisIdx = $lstColOrder.SelectedIndex
            $nxtVisIdx = $curVisIdx + $delta
            if ($nxtVisIdx -lt 1 -or $nxtVisIdx -ge $orderItems.Count) { return }

            $targetKey = $orderItems[$nxtVisIdx].Key
            $idxA = $dlgState.OrderKeys.IndexOf($sel.Key)
            $idxB = $dlgState.OrderKeys.IndexOf($targetKey)
            if ($idxA -le 0 -or $idxB -le 0) { return }

            $dlgState.OrderKeys.RemoveAt($idxA)
            $insertAt = $dlgState.OrderKeys.IndexOf($targetKey)
            if ($delta -gt 0) { $insertAt++ }
            $dlgState.OrderKeys.Insert($insertAt, $sel.Key)
            &$rebuildOrderList $sel.Key
        }
        if ($btnMoveUp)   { $btnMoveUp.add_Click({ &$moveSelectedOrder -1 }) }
        if ($btnMoveDown) { $btnMoveDown.add_Click({ &$moveSelectedOrder 1 }) }

        if ($btnColOk) {
            $btnColOk.add_Click({ $scWin.DialogResult = $true })
        }

        &$registerDialogRenderFlush $scWin
        if ($scWin.ShowDialog() -eq $true) {
            $script:UserVisibleCols.Clear()
            [void]$script:UserVisibleCols.Add("Process")
            $etwPickCount = 0
            foreach ($it in $availItems) {
                if ([bool]$it.IsChecked) {
                    if ([bool]$it.IsNetEtw) {
                        $etwPickCount++
                        switch ($it.Key) {
                            "NetTotal" { $script:ShowNetTotalCol = $true }
                            "TreeNet"  { $script:ShowTreeNetCol  = $true }
                            "NetRx"    { $script:ShowRxTxCols    = $true }
                            "NetTx"    { $script:ShowRxTxCols    = $true }
                        }
                    } else {
                        [void]$script:UserVisibleCols.Add([string]$it.Key)
                    }
                } else {
                    if ([bool]$it.IsNetEtw) {
                        switch ($it.Key) {
                            "NetTotal" { $script:ShowNetTotalCol = $false }
                            "TreeNet"  { $script:ShowTreeNetCol  = $false }
                            "NetRx"    { $script:ShowRxTxCols    = $false }
                            "NetTx"    { $script:ShowRxTxCols    = $false }
                        }
                    }
                }
            }
            if ($menuColTreeNet) { $menuColTreeNet.IsChecked = $script:ShowTreeNetCol }
            if ($menuColNetRxTx) { $menuColNetRxTx.IsChecked = $script:ShowRxTxCols }

            $script:ColumnOrderList.Clear()
            foreach ($ok in $dlgState.OrderKeys) { $script:ColumnOrderList.Add($ok) }
            &$applyColumnLayout $false
            &$markUnsavedPrefs "Columns"

            if ($etwPickCount -gt 0 -and -not $isNetActiveNow -and $statusText) {
                $statusText.Text = "Column layout updated. Enable Per-Process Network Monitoring (Ctrl+Shift+N) to show live Net ETW columns."
            }
            &$writeAuditLog "VIEW" ("Updated Process column layout ({0} active columns)." -f $script:UserVisibleCols.Count)
        }
    }

    $menuViewSelectColumns = $window.FindName("MenuViewSelectColumns")
    if ($menuViewSelectColumns) {
        $menuViewSelectColumns.add_Click({ &$openSelectColumnsDialog })
    }

    $procHeaderCtxMenu = $gridProcesses.TryFindResource("ProcessHeaderContextMenu")
    if ($procHeaderCtxMenu) {
        $procHeaderCtxMenu.add_Opened({
            param($sender, $e)
            $sender.Items.Clear()

            if ($stateContainer.LayoutMode -eq "Mini") {
                $miExitMini = [System.Windows.Controls.MenuItem]::new()
                $miExitMini.Header = "Exit Mini Monitor Mode (Ctrl+Shift+M) to Customize Columns"
                $miExitMini.add_Click({ &$setLayoutMode $layoutState.PrevNonMiniMode })
                [void]$sender.Items.Add($miExitMini)
                return
            }

            $clickedHeader = $sender.PlacementTarget
            $clickedColKey = ""
            if ($clickedHeader -is [System.Windows.Controls.Primitives.DataGridColumnHeader] -and $clickedHeader.Column) {
                if ($colKeyByObj.ContainsKey($clickedHeader.Column)) {
                    $clickedColKey = $colKeyByObj[$clickedHeader.Column]
                }
            }

            if ($clickedColKey -and $colDefByKey.Contains($clickedColKey)) {
                $cDefClicked = $colDefByKey[$clickedColKey]
                if (-not [bool]$cDefClicked.IsLocked) {
                    $miHide = [System.Windows.Controls.MenuItem]::new()
                    $miHide.Header = ("Hide '{0}'" -f $cDefClicked.Header)
                    $miHide.Tag = $clickedColKey
                    $miHide.add_Click({
                        param($s, $ev)
                        $tk = [string]$s.Tag
                        if ($colDefByKey[$tk].IsNetEtw) {
                            switch ($tk) {
                                "NetTotal" { $script:ShowNetTotalCol = $false }
                                "TreeNet"  { $script:ShowTreeNetCol  = $false }
                                "NetRx"    { $script:ShowRxTxCols    = $false }
                                "NetTx"    { $script:ShowRxTxCols    = $false }
                            }
                            if ($menuColTreeNet) { $menuColTreeNet.IsChecked = $script:ShowTreeNetCol }
                            if ($menuColNetRxTx) { $menuColNetRxTx.IsChecked = $script:ShowRxTxCols }
                        } else {
                            [void]$script:UserVisibleCols.Remove($tk)
                        }
                        &$applyColumnLayout $false
                        &$markUnsavedPrefs "Columns"
                    })
                    [void]$sender.Items.Add($miHide)
                    [void]$sender.Items.Add([System.Windows.Controls.Separator]::new())
                }
            }

            $quickKeys = @("ProcessTimeline", "CPU", "TreeCPU", "PrivateBytes", "WorkingSet", "PID", "ParentPID", "Description", "CompanyName", "Version", "CommandLine", "Path", "User", "Handles", "Threads", "SessionId", "Architecture", "StartTime", "Status")
            foreach ($qk in $quickKeys) {
                $qDef = $colDefByKey[$qk]
                if (-not $qDef) { continue }
                $mi = [System.Windows.Controls.MenuItem]::new()
                $mi.Header = [string]$qDef.Header
                $mi.IsCheckable = $true
                $mi.IsChecked = $script:UserVisibleCols.Contains($qk)
                $mi.Tag = $qk
                $mi.add_Click({
                    param($s, $ev)
                    $tk = [string]$s.Tag
                    if ([bool]$s.IsChecked) {
                        [void]$script:UserVisibleCols.Add($tk)
                    } else {
                        [void]$script:UserVisibleCols.Remove($tk)
                    }
                    &$applyColumnLayout $false
                    &$markUnsavedPrefs "Columns"
                })
                [void]$sender.Items.Add($mi)
            }

            [void]$sender.Items.Add([System.Windows.Controls.Separator]::new())

            $miSelect = [System.Windows.Controls.MenuItem]::new()
            $miSelect.Header = "Select Columns..."
            $miSelect.FontWeight = [System.Windows.FontWeights]::SemiBold
            $miSelect.add_Click({ &$openSelectColumnsDialog })
            [void]$sender.Items.Add($miSelect)

            $miFit = [System.Windows.Controls.MenuItem]::new()
            $miFit.Header = "Auto-Fit Visible Columns"
            $miFit.add_Click({ &$autoFitVisibleColumns })
            [void]$sender.Items.Add($miFit)

            $miReset = [System.Windows.Controls.MenuItem]::new()
            $miReset.Header = "Reset Columns to Default"
            $miReset.add_Click({ &$resetColumnsToDefault })
            [void]$sender.Items.Add($miReset)
        })
    }

    # 11B. Display Density & Mini Monitor Controller (Standard / Compact Density / Mini Monitor)
    $stateContainer.LayoutMode = "Standard"
    $layoutState = @{
        Mode            = "Standard"
        PrevNonMiniMode = "Standard"
        SavedBounds     = $null
        SavedTopmost    = $false
        SavedMinW       = 960.0
        SavedMinH       = 540.0
        SavedLogVisible = $false
    }
    $miniSearchSync = @{ Busy = $false }

    $btnFleetCheck = $window.FindName("BtnFleetCheck")
    $syncHostTabBarVisibility = {
        if ($btnFleetCheck) {
            $btnFleetCheck.Visibility = if ($hostTabsCollection.Count -gt 1) {
                [System.Windows.Visibility]::Visible
            } else {
                [System.Windows.Visibility]::Collapsed
            }
        }
        if (-not $hostTabBar) { return }
        $curLayout = [string]$layoutState.Mode
        if ($curLayout -eq "Mini") {
            $hostTabBar.Visibility = [System.Windows.Visibility]::Collapsed
        } elseif ($curLayout -eq "Compact") {
            $hostTabBar.Visibility = if ($hostTabsCollection.Count -gt 1) {
                [System.Windows.Visibility]::Visible
            } else {
                [System.Windows.Visibility]::Collapsed
            }
        } else {
            $hostTabBar.Visibility = [System.Windows.Visibility]::Visible
        }
    }
    $hostTabsCollection.add_CollectionChanged({ &$syncHostTabBarVisibility })

    $applyMiniWindowDimensions = {
        $curScalePct = if ($stateContainer.ContainsKey('UiScalePct') -and [int]$stateContainer.UiScalePct -gt 0) { [int]$stateContainer.UiScalePct } else { 100 }
        $scaleMult   = [double]$curScalePct / 100.0
        $workArea    = [System.Windows.SystemParameters]::WorkArea
        $maxW        = if ($workArea.Width -gt 400.0)  { [double]$workArea.Width - 20.0 }  else { 1600.0 }
        $maxH        = if ($workArea.Height -gt 300.0) { [double]$workArea.Height - 20.0 } else { 1000.0 }
        $window.MinWidth  = [Math]::Min($maxW, [Math]::Round(380.0 * $scaleMult))
        $window.MinHeight = [Math]::Min($maxH, [Math]::Round(260.0 * $scaleMult))
        $window.Width     = [Math]::Min($maxW, [Math]::Round(510.0 * $scaleMult))
        $window.Height    = [Math]::Min($maxH, [Math]::Round(460.0 * $scaleMult))
    }

    $setLayoutMode = {
        param([string]$targetMode, [bool]$suppressAudit = $false)
        $normMode = switch ($targetMode) {
            "Compact" { "Compact" }
            "Mini"    { "Mini" }
            default   { "Standard" }
        }
        $prevMode = [string]$layoutState.Mode
        $wasMini  = ($prevMode -eq "Mini")
        $wantMini = ($normMode -eq "Mini")

        # 1. Window Bounds & Chrome Transition Into / Out Of Mini Monitor
        if ($wantMini -and -not $wasMini) {
            &$syncLiveOrderAndWidths
            $layoutState.PrevNonMiniMode = $prevMode
            $layoutState.SavedTopmost    = [bool]$window.Topmost
            $layoutState.SavedMinW       = [double]$window.MinWidth
            $layoutState.SavedMinH       = [double]$window.MinHeight
            $layoutState.SavedLogVisible = ($logPane -and $logPane.Visibility -eq [System.Windows.Visibility]::Visible)
            $isMaxEnter = ($window.WindowState -eq [System.Windows.WindowState]::Maximized)
            $rb = $window.RestoreBounds
            if ($isMaxEnter -and -not $rb.IsEmpty -and $rb.Width -ge 200.0 -and $rb.Height -ge 200.0) {
                $savedL = [double]$rb.Left
                $savedT = [double]$rb.Top
                $savedW = [double]$rb.Width
                $savedH = [double]$rb.Height
            } else {
                $savedL = [double]$window.Left
                $savedT = [double]$window.Top
                $savedW = if ($window.ActualWidth -ge 200.0 -and -not $isMaxEnter) { [double]$window.ActualWidth } elseif (-not [double]::IsNaN($window.Width) -and $window.Width -ge 200.0) { [double]$window.Width } else { 1340.0 }
                $savedH = if ($window.ActualHeight -ge 200.0 -and -not $isMaxEnter) { [double]$window.ActualHeight } elseif (-not [double]::IsNaN($window.Height) -and $window.Height -ge 200.0) { [double]$window.Height } else { 780.0 }
            }
            $layoutState.SavedBounds = @{
                WindowState = $window.WindowState
                Left        = $savedL
                Top         = $savedT
                Width       = $savedW
                Height      = $savedH
            }

            if ($isMaxEnter) {
                $window.WindowState = [System.Windows.WindowState]::Normal
            }
            &$applyMiniWindowDimensions
            $window.Topmost   = $true
            $stateContainer.AlwaysOnTop = $true
            if ($menuAlwaysOnTop) { $menuAlwaysOnTop.IsChecked = $true }
            foreach ($activeModal in (&$getActiveChildWindows)) {
                if ($activeModal -and $activeModal.IsLoaded) {
                    $activeModal.Topmost = $true
                }
            }

            $mainTabCtrl = $window.FindName("MainTabControl")
            if ($mainTabCtrl -and $mainTabCtrl.SelectedIndex -ne 0) {
                $mainTabCtrl.SelectedIndex = 0
            }
            $window.Resources["MainTabHeaderVisibility"] = [System.Windows.Visibility]::Collapsed
            if ($mainMenuBar)    { $mainMenuBar.Visibility    = [System.Windows.Visibility]::Collapsed }
            if ($summaryBar)     { $summaryBar.Visibility     = [System.Windows.Visibility]::Collapsed }
            if ($mainStatusBar)  { $mainStatusBar.Visibility  = [System.Windows.Visibility]::Collapsed }
            if ($logPane)        { $logPane.Visibility        = [System.Windows.Visibility]::Collapsed }
            if ($miniMonitorBar) { $miniMonitorBar.Visibility = [System.Windows.Visibility]::Visible }

            if ($txtMiniSearch -and $txtSearch) {
                $miniSearchSync.Busy = $true
                try {
                    $txtMiniSearch.Text = $txtSearch.Text
                    if ($btnClearMiniSearch) {
                        $btnClearMiniSearch.Visibility = if ($txtSearch.Text.Length -gt 0) { [System.Windows.Visibility]::Visible } else { [System.Windows.Visibility]::Collapsed }
                    }
                } finally {
                    $miniSearchSync.Busy = $false
                }
            }
        } elseif (-not $wantMini -and $wasMini) {
            if ($miniMonitorBar) { $miniMonitorBar.Visibility = [System.Windows.Visibility]::Collapsed }
            if ($mainMenuBar)    { $mainMenuBar.Visibility    = [System.Windows.Visibility]::Visible }
            if ($summaryBar)     { $summaryBar.Visibility     = [System.Windows.Visibility]::Visible }
            if ($mainStatusBar)  { $mainStatusBar.Visibility  = [System.Windows.Visibility]::Visible }
            $window.Resources["MainTabHeaderVisibility"] = [System.Windows.Visibility]::Visible
            if ($logPane -and [bool]$layoutState.SavedLogVisible) {
                $logPane.Visibility = [System.Windows.Visibility]::Visible
                if ($menuViewLog) { $menuViewLog.IsChecked = $true }
            }

            $window.MinWidth  = if ($layoutState.SavedMinW -gt 0) { [double]$layoutState.SavedMinW } else { 960.0 }
            $window.MinHeight = if ($layoutState.SavedMinH -gt 0) { [double]$layoutState.SavedMinH } else { 540.0 }
            if ($layoutState.SavedBounds) {
                $sb = $layoutState.SavedBounds
                $window.Width  = [double]$sb.Width
                $window.Height = [double]$sb.Height
                if (-not [double]::IsNaN($sb.Left)) { $window.Left = [double]$sb.Left }
                if (-not [double]::IsNaN($sb.Top))  { $window.Top  = [double]$sb.Top }
                if ($sb.WindowState -eq [System.Windows.WindowState]::Maximized) {
                    $window.WindowState = [System.Windows.WindowState]::Maximized
                }
            }
            $restoreTop = [bool]$layoutState.SavedTopmost
            $window.Topmost = $restoreTop
            $stateContainer.AlwaysOnTop = $restoreTop
            if ($menuAlwaysOnTop) { $menuAlwaysOnTop.IsChecked = $restoreTop }
            foreach ($activeModal in (&$getActiveChildWindows)) {
                if ($activeModal -and $activeModal.IsLoaded) {
                    $activeModal.Topmost = $restoreTop
                }
            }
        }

        # 2. Apply Dynamic Density Metrics (16px Compact/Mini + Slim Chrome vs 24px Standard; exact whole-pixel scaling at all DPI/Zoom steps)
        $isDense = ($normMode -ne "Standard")
        $window.Resources["GridRowHeight"]        = if ($isDense) { [double]16.0 } else { [double]24.0 }
        $window.Resources["GridFontSize"]         = if ($isDense) { [double]11.0 } else { [double]13.0 }
        $window.Resources["GridIconSize"]         = if ($isDense) { [double]12.0 } else { [double]16.0 }
        $window.Resources["GridFallbackIconSize"] = if ($isDense) { [double]10.0 } else { [double]13.0 }
        $window.Resources["GridIconMargin"]       = if ($isDense) {
            [System.Windows.Thickness]::new(0, 0, 3, 0)
        } else {
            [System.Windows.Thickness]::new(0, 0, 5, 0)
        }
        $window.Resources["ExpanderSlotWidth"]    = if ($isDense) { [double]12.0 } else { [double]16.0 }
        $window.Resources["ExpanderBoxSize"]      = if ($isDense) { [double]8.0 }  else { [double]10.0 }
        $window.Resources["GridHeaderFontSize"]   = if ($isDense) { [double]11.0 } else { [double]12.0 }
        $window.Resources["GridHeaderPadding"]    = if ($isDense) {
            [System.Windows.Thickness]::new(4, 1, 4, 1)
        } else {
            [System.Windows.Thickness]::new(6, 3, 6, 3)
        }
        $window.Resources["GridBadgeFontSize"]    = if ($isDense) { [double]9.5 } else { [double]10.5 }
        $window.Resources["GridBadgePadding"]     = if ($isDense) {
            [System.Windows.Thickness]::new(4, 0, 4, 0)
        } else {
            [System.Windows.Thickness]::new(5, 1, 5, 1)
        }
        $window.Resources["SubToolbarPadding"]    = if ($normMode -eq "Compact") {
            [System.Windows.Thickness]::new(4, 1, 4, 1)
        } else {
            [System.Windows.Thickness]::new(6, 3, 6, 3)
        }
        $window.Resources["ChipTogglePadding"]    = if ($normMode -eq "Compact") {
            [System.Windows.Thickness]::new(5, 1, 5, 1)
        } else {
            [System.Windows.Thickness]::new(8, 2, 8, 2)
        }
        $window.Resources["MainTabStripPadding"]  = if ($isDense) {
            [System.Windows.Thickness]::new(4, 1, 4, 0)
        } else {
            [System.Windows.Thickness]::new(4, 2, 4, 0)
        }
        $window.Resources["MainTabItemPadding"]   = if ($isDense) {
            [System.Windows.Thickness]::new(8, 1, 8, 1)
        } else {
            [System.Windows.Thickness]::new(12, 4, 12, 4)
        }
        $window.Resources["MainTabFontSize"]      = if ($isDense) { [double]10.5 } else { [double]11.5 }
        $window.Resources["ToolbarBtnPadding"]    = if ($normMode -eq "Compact") {
            [System.Windows.Thickness]::new(4, 1, 4, 1)
        } else {
            [System.Windows.Thickness]::new(6, 4, 6, 4)
        }
        $window.Resources["SearchBoxHeight"]      = if ($normMode -eq "Compact") { [double]20.0 } else { [double]26.0 }
        $window.Resources["FullToolbarSparklinesVisibility"] = if ($normMode -eq "Compact") {
            [System.Windows.Visibility]::Collapsed
        } else {
            [System.Windows.Visibility]::Visible
        }
        $window.Resources["CompactToolbarStatsVisibility"] = if ($normMode -eq "Compact") {
            [System.Windows.Visibility]::Visible
        } else {
            [System.Windows.Visibility]::Collapsed
        }

        if ($mainMenuBar) {
            $mainMenuBar.Padding = if ($normMode -eq "Compact") {
                [System.Windows.Thickness]::new(2, 0, 2, 0)
            } else {
                [System.Windows.Thickness]::new(4, 2, 4, 2)
            }
        }
        if ($summaryBar) {
            $summaryBar.Padding = if ($normMode -eq "Compact") {
                [System.Windows.Thickness]::new(5, 1, 5, 1)
            } else {
                [System.Windows.Thickness]::new(8, 4, 8, 4)
            }
        }
        if ($mainStatusBar) {
            $mainStatusBar.Padding = if ($normMode -eq "Compact") {
                [System.Windows.Thickness]::new(4, 0, 4, 0)
            } else {
                [System.Windows.Thickness]::new(4, 2, 4, 2)
            }
        }
        if ($scrollStatusLegend) {
            $scrollStatusLegend.Visibility = if ($normMode -eq "Compact") {
                [System.Windows.Visibility]::Collapsed
            } else {
                [System.Windows.Visibility]::Visible
            }
        }
        $window.Resources["StatusCol0MaxWidth"] = if ($normMode -eq "Compact") { [double]1400.0 } else { [double]380.0 }

        $layoutState.Mode             = $normMode
        $stateContainer.LayoutMode    = $normMode
        $stateContainer.IsCompactRows = $isDense

        if ($normMode -ne "Mini") {
            $layoutState.PrevNonMiniMode = $normMode
        }

        &$syncHostTabBarVisibility

        if ($menuLayoutStandard) { $menuLayoutStandard.IsChecked = ($normMode -eq "Standard") }
        if ($menuLayoutCompact)  { $menuLayoutCompact.IsChecked  = ($normMode -eq "Compact") }
        if ($menuLayoutMini)     { $menuLayoutMini.IsChecked     = ($normMode -eq "Mini") }

        # 3. Apply Column Layout (Focused Mini Monitor columns vs Full User Columns)
        if ($wantMini -or $wasMini) {
            &$applyColumnLayout $true
        }

        # 4. Rebuild DPI-Snapped Tree Connector Geometry for 16px Compact vs 24px Standard Row Height
        if ($engineHandle -and $engineHandle.RefreshTree) {
            & $engineHandle.RefreshTree
        }
        if ($script:RefreshActiveLifetimeWin) {
            & $script:RefreshActiveLifetimeWin $true
        }
        if ($syncStatusOverflow) { &$syncStatusOverflow }

        if ($prevMode -ne $normMode) {
            if ($prevMode -in @("Standard", "Compact") -and $normMode -in @("Standard", "Compact")) {
                &$markUnsavedPrefs "Display Density"
            }
            if (-not $suppressAudit) {
                $modeLabel = switch ($normMode) {
                    "Compact" { "Compact Density (16px rows, slim toolbar & headers)" }
                    "Mini"    { "Mini Monitor (chromeless pinned widget, 16px rows)" }
                    default   { "Standard (24px rows)" }
                }
                &$writeAuditLog "VIEW" "Display density switched to $modeLabel."
            }
        }
    }

    if ($menuLayoutStandard) { $menuLayoutStandard.add_Click({ &$setLayoutMode "Standard" }) }
    if ($menuLayoutCompact)  { $menuLayoutCompact.add_Click({ &$setLayoutMode "Compact" }) }
    if ($menuLayoutMini)     { $menuLayoutMini.add_Click({ &$setLayoutMode "Mini" }) }
    if ($btnExitMiniMonitor) { $btnExitMiniMonitor.add_Click({ &$setLayoutMode $layoutState.PrevNonMiniMode }) }
    if ($btnMiniPause)       { $btnMiniPause.add_Click({ &$setPollingRate $stateContainer.IntervalMs (-not [bool]$stateContainer.IsPaused) }) }

    # 11C. In-App UI Scale / Zoom Controller (75%, 100%, 125%, 150%, 175%, 200%)
    $allowedScaleSteps = @(75, 100, 125, 150, 175, 200)
    $stateContainer.UiScalePct = 100
    $scaleMenuMap = @{
        75  = $menuScale75
        100 = $menuScale100
        125 = $menuScale125
        150 = $menuScale150
        175 = $menuScale175
        200 = $menuScale200
    }

    $setUiScale = {
        param([int]$targetPct, [bool]$suppressAudit = $false)
        $normPct = if ($targetPct -in $allowedScaleSteps) { $targetPct } else { 100 }
        $prevPct = if ($stateContainer.ContainsKey('UiScalePct') -and [int]$stateContainer.UiScalePct -gt 0) { [int]$stateContainer.UiScalePct } else { 100 }
        $stateContainer.UiScalePct = $normPct

        &$applyScaleToWindow $window $normPct
        if ($stateContainer.LayoutMode -eq "Mini" -and $prevPct -ne $normPct) {
            &$applyMiniWindowDimensions
        }
        foreach ($activeModal in (&$getActiveChildWindows)) {
            if ($activeModal -and $activeModal.IsLoaded) {
                &$applyScaleToWindow $activeModal $normPct
            }
        }
        &$syncTreeGuideDpi $true
        foreach ($pctKey in $scaleMenuMap.Keys) {
            $mi = $scaleMenuMap[$pctKey]
            if ($mi) { $mi.IsChecked = ($pctKey -eq $normPct) }
        }
        if ($clampLogPaneHeight) { & $clampLogPaneHeight }
        if ($syncStatusOverflow) { &$syncStatusOverflow }

        if ($prevPct -ne $normPct) {
            &$markUnsavedPrefs "UI Zoom"
            if (-not $suppressAudit) {
                &$writeAuditLog "VIEW" "UI scale set to ${normPct}%."
            }
        }
    }

    $stepUiScale = {
        param([int]$delta)
        $curPct = if ($stateContainer.ContainsKey('UiScalePct') -and [int]$stateContainer.UiScalePct -gt 0) { [int]$stateContainer.UiScalePct } else { 100 }
        $idx = [Array]::IndexOf($allowedScaleSteps, $curPct)
        if ($idx -lt 0) { $idx = 1 }
        $nextIdx = [Math]::Max(0, [Math]::Min($allowedScaleSteps.Count - 1, $idx + $delta))
        &$setUiScale $allowedScaleSteps[$nextIdx] $false
    }
    $scaleActionRefs.SetScale  = $setUiScale
    $scaleActionRefs.StepScale = $stepUiScale

    if ($menuScaleZoomIn)  { $menuScaleZoomIn.add_Click({ &$stepUiScale 1 }) }
    if ($menuScaleZoomOut) { $menuScaleZoomOut.add_Click({ &$stepUiScale -1 }) }
    if ($menuScaleReset)   { $menuScaleReset.add_Click({ &$setUiScale 100 $false }) }
    if ($menuScale75)      { $menuScale75.add_Click({ &$setUiScale 75 $false }) }
    if ($menuScale100)     { $menuScale100.add_Click({ &$setUiScale 100 $false }) }
    if ($menuScale125)     { $menuScale125.add_Click({ &$setUiScale 125 $false }) }
    if ($menuScale150)     { $menuScale150.add_Click({ &$setUiScale 150 $false }) }
    if ($menuScale175)     { $menuScale175.add_Click({ &$setUiScale 175 $false }) }
    if ($menuScale200)     { $menuScale200.add_Click({ &$setUiScale 200 $false }) }

    if ($txtMiniSearch) {
        $txtMiniSearch.add_TextChanged({
            if ($miniSearchSync.Busy) { return }
            $miniSearchSync.Busy = $true
            try {
                $tVal = $txtMiniSearch.Text
                if ($btnClearMiniSearch) {
                    $btnClearMiniSearch.Visibility = if ($tVal.Length -gt 0) { [System.Windows.Visibility]::Visible } else { [System.Windows.Visibility]::Collapsed }
                }
                if ($txtSearch -and $txtSearch.Text -ne $tVal) {
                    $txtSearch.Text = $tVal
                } else {
                    &$scheduleProcessSearch $tVal
                }
            } finally {
                $miniSearchSync.Busy = $false
            }
        })
    }
    if ($btnClearMiniSearch) {
        $btnClearMiniSearch.add_Click({
            if ($txtMiniSearch) {
                $txtMiniSearch.Text = ""
            } elseif ($txtSearch) {
                $txtSearch.Text = ""
            }
        })
    }
    if ($txtSearch) {
        $txtSearch.add_TextChanged({
            if ($miniSearchSync.Busy) { return }
            $miniSearchSync.Busy = $true
            try {
                if ($txtMiniSearch -and $txtMiniSearch.Text -ne $txtSearch.Text) {
                    $txtMiniSearch.Text = $txtSearch.Text
                }
                if ($btnClearMiniSearch) {
                    $btnClearMiniSearch.Visibility = if ($txtSearch.Text.Length -gt 0) { [System.Windows.Visibility]::Visible } else { [System.Windows.Visibility]::Collapsed }
                }
            } finally {
                $miniSearchSync.Busy = $false
            }
        })
    }

    $applyPreferencesObject = {
        param([hashtable]$prefs, [bool]$overrideCli = $false)
        if (-not $prefs) { return }

        $prefsDirtyState.Suppress = $true
        try {
            $targetTheme = if (-not $overrideCli -and $Dark.IsPresent) {
                "Dark"
            } elseif (-not $overrideCli -and $PSBoundParameters.ContainsKey('Theme') -and $Theme) {
                $Theme
            } else {
                [string]$prefs.Theme
            }
            &$applyTheme $targetTheme
            &$setCategoryHighlighting ([bool]$prefs.EnableCategoryHighlights)

            $targetTopmost = if (-not $overrideCli -and $AlwaysOnTop.IsPresent) { $true } else { [bool]$prefs.AlwaysOnTop }
            &$setAlwaysOnTop $targetTopmost

            if ($menuConfirmKill) {
                $menuConfirmKill.IsChecked = [bool]$prefs.ConfirmKill
            }

            $verboseVal = [bool]$prefs.VerboseTelemetryLog
            $stateContainer.VerboseTelemetryLog = $verboseVal
            if ($menuVerbose)    { $menuVerbose.IsChecked    = $verboseVal }
            if ($chkStreamTicks) { $chkStreamTicks.IsChecked = $verboseVal }

            $autoScrollVal = [bool]$prefs.LogAutoScroll
            $stateContainer.LogAutoScroll = $autoScrollVal
            if ($chkLogAutoScroll) { $chkLogAutoScroll.IsChecked = $autoScrollVal }
            $stateContainer.RememberRecentHosts = [bool]$prefs.RememberRecentHosts

            $targetRate = if (-not $overrideCli -and $PSBoundParameters.ContainsKey('RefreshIntervalMs')) {
                [int]$RefreshIntervalMs
            } else {
                [int]$prefs.RefreshIntervalMs
            }
            &$setPollingRate $targetRate $false

            $showLinesVal = if ($prefs.ContainsKey('ShowTreeLines')) { [bool]$prefs.ShowTreeLines } else { $true }
            $stateContainer.ShowTreeLines = $showLinesVal
            if ($menuViewTreeLines) { $menuViewTreeLines.IsChecked = $showLinesVal }

            $compactModeVal = if ($prefs.ContainsKey('CompactMode')) { [bool]$prefs.CompactMode } else { $false }
            &$setLayoutMode $(if ($compactModeVal) { "Compact" } else { "Standard" }) $true

            $scalePctVal = if ($prefs.ContainsKey('UiScalePct')) { [int]$prefs.UiScalePct } else { 100 }
            &$setUiScale $scalePctVal $true

            $newestVal = [bool]$prefs.TreeSortNewestFirst
            $stateContainer.TreeSortNewestFirst = $newestVal
            if ($menuTreeOrderNewest)  { $menuTreeOrderNewest.IsChecked  = $newestVal }
            if ($menuTreeOrderClassic) { $menuTreeOrderClassic.IsChecked = (-not $newestVal) }

            if ($prefs.ContainsKey('VisibleColumns') -and $prefs.VisibleColumns) {
                $script:UserVisibleCols.Clear()
                [void]$script:UserVisibleCols.Add("Process")
                foreach ($vc in @($prefs.VisibleColumns)) {
                    $vcKey = [string]$vc
                    if ($colDefByKey.Contains($vcKey) -and -not [bool]$colDefByKey[$vcKey].IsNetEtw) {
                        [void]$script:UserVisibleCols.Add($vcKey)
                    }
                }
            }
            if ($prefs.ContainsKey('ColumnOrder') -and $prefs.ColumnOrder) {
                $script:ColumnOrderList.Clear()
                foreach ($oc in @($prefs.ColumnOrder)) {
                    $script:ColumnOrderList.Add([string]$oc)
                }
            }
            if ($prefs.ContainsKey('ColumnWidths') -and $prefs.ColumnWidths -is [System.Collections.IDictionary]) {
                $script:ColumnWidthsMap = @{}
                foreach ($wk in $prefs.ColumnWidths.Keys) {
                    $script:ColumnWidthsMap[[string]$wk] = [double]$prefs.ColumnWidths[$wk]
                }
            } else {
                $script:ColumnWidthsMap = @{}
            }
            &$applyColumnLayout $true

            if ([bool]$prefs.IsTreeMode) {
                &$setViewMode $true
            } else {
                $stateContainer.SortProperty   = [string]$prefs.SortProperty
                $stateContainer.SortDescending = [bool]$prefs.SortDescending
                foreach ($c in $gridProcesses.Columns) { $c.SortDirection = $null }
                $dir = if ($stateContainer.SortDescending) {
                    [System.ComponentModel.ListSortDirection]::Descending
                } else {
                    [System.ComponentModel.ListSortDirection]::Ascending
                }
                foreach ($c in $gridProcesses.Columns) {
                    if ($c.SortMemberPath -eq $stateContainer.SortProperty) {
                        $c.SortDirection = $dir
                        break
                    }
                }
                &$setViewMode $false
            }

            if ($logPane) {
                $reqLogH = if ($prefs.LogPaneHeight -ge $minLogPaneHeight) { [double]$prefs.LogPaneHeight } else { $defaultLogPaneHeight }
                $logPane.Height = $reqLogH
                if ([bool]$prefs.LogPaneVisible) {
                    $logPane.Visibility = "Visible"
                    & $clampLogPaneHeight $reqLogH
                    if ($menuViewLog) { $menuViewLog.IsChecked = $true }
                    if ($txtLogConsole -and $autoScrollVal) {
                        try {
                            $stateContainer.IsAppendingLog = $true
                            $txtLogConsole.ScrollToEnd()
                        } finally {
                            $stateContainer.IsAppendingLog = $false
                        }
                    }
                } else {
                    $logPane.Visibility = "Collapsed"
                    if ($menuViewLog) { $menuViewLog.IsChecked = $false }
                }
            }
        } finally {
            $prefsDirtyState.Suppress = $false
        }
    }

    if ($prefLoadResult.LoadedFromDisk) {
        &$applyPreferencesObject $savedPrefs $false
    }
    &$clearUnsavedPrefs

    if ($menuSavePreferences) {
        $menuSavePreferences.add_Click({
            try {
                $curLogH = if ($logPane -and -not [double]::IsNaN($logPane.Height) -and $logPane.Height -ge $minLogPaneHeight) {
                    [double]$logPane.Height
                } elseif ($logPane -and $logPane.ActualHeight -ge $minLogPaneHeight) {
                    [double]$logPane.ActualHeight
                } else {
                    $defaultLogPaneHeight
                }
                &$syncLiveOrderAndWidths
                $visColsSnap = [System.Collections.Generic.List[string]]::new()
                foreach ($ok in $script:ColumnOrderList) {
                    if ($script:UserVisibleCols.Contains($ok)) { $visColsSnap.Add($ok) }
                }
                $snapshot = @{
                    Theme                    = if ($stateContainer.CurrentTheme) { [string]$stateContainer.CurrentTheme } else { "Light" }
                    AlwaysOnTop              = if ($stateContainer.LayoutMode -eq "Mini") { [bool]$layoutState.SavedTopmost } else { [bool]$window.Topmost }
                    EnableCategoryHighlights = [bool]$stateContainer.EnableCategoryHighlights
                    ConfirmKill              = if ($menuConfirmKill) { [bool]$menuConfirmKill.IsChecked } else { $true }
                    VerboseTelemetryLog      = [bool]$stateContainer.VerboseTelemetryLog
                    IsTreeMode               = [bool]$stateContainer.IsTreeMode
                    ShowTreeLines            = if ($stateContainer.ContainsKey('ShowTreeLines')) { [bool]$stateContainer.ShowTreeLines } else { $true }
                    CompactMode              = ($stateContainer.LayoutMode -eq "Compact")
                    UiScalePct               = if ($stateContainer.ContainsKey('UiScalePct') -and [int]$stateContainer.UiScalePct -gt 0) { [int]$stateContainer.UiScalePct } else { 100 }
                    TreeSortNewestFirst      = [bool]$stateContainer.TreeSortNewestFirst
                    SortProperty             = if ($stateContainer.SortProperty) { [string]$stateContainer.SortProperty } else { "PID" }
                    SortDescending           = [bool]$stateContainer.SortDescending
                    RefreshIntervalMs        = [int]$stateContainer.IntervalMs
                    LogPaneVisible           = ($logPane -and $logPane.Visibility -eq "Visible")
                    LogPaneHeight            = $curLogH
                    LogAutoScroll            = [bool]$stateContainer.LogAutoScroll
                    RememberRecentHosts      = [bool]$stateContainer.RememberRecentHosts
                    VisibleColumns               = @($visColsSnap)
                    ColumnOrder                  = @($script:ColumnOrderList)
                    ColumnWidths                 = $script:ColumnWidthsMap
                    ProcessTimelineColumnVersion = 1
                }
                $savedPath = Save-PSRPMPreferences -Preferences $snapshot
                &$clearUnsavedPrefs
                &$writeAuditLog "PREFS" "Saved current preferences as default to '$savedPath' (opt-in persistence)."
                if ($statusText) {
                    $statusText.Text = "Saved current preferences as default ($savedPath)."
                }
            } catch {
                &$writeAuditLog "WARN" "Failed to save preferences: $($_.Exception.Message)"
            }
        })
    }

    if ($menuResetPreferences) {
        $menuResetPreferences.add_Click({
            try {
                $removed = Reset-PSRPMPreferences
                $factory = Get-PSRPMDefaultPreferences
                &$applyPreferencesObject $factory $true
                &$clearUnsavedPrefs
                $msg = if ($removed) {
                    "Deleted saved preferences file and restored factory defaults."
                } else {
                    "Restored factory default preferences."
                }
                &$writeAuditLog "PREFS" $msg
                if ($statusText) {
                    $statusText.Text = $msg
                }
            } catch {
                &$writeAuditLog "WARN" "Failed to reset preferences: $($_.Exception.Message)"
            }
        })
    }

    $getDialogOwnerWindow = {
        if ($script:ActivePropWin -and $script:ActivePropWin.IsLoaded -and $script:ActivePropWin.IsVisible) {
            return $script:ActivePropWin
        }
        if ($script:ActiveFindHandleWin -and $script:ActiveFindHandleWin.IsLoaded -and $script:ActiveFindHandleWin.IsActive) {
            return $script:ActiveFindHandleWin
        }
        return $window
    }

    $showMsgSafe = {
        param($primaryOwner, $fallbackOwner, [string]$msgText, [string]$msgTitle, $msgBtn, $msgImg)
        $resolvedOwner = if ($primaryOwner -and $primaryOwner.IsLoaded -and $primaryOwner.IsVisible) {
            $primaryOwner
        } elseif ($fallbackOwner -and $fallbackOwner.IsLoaded -and $fallbackOwner.IsVisible) {
            $fallbackOwner
        } else {
            $null
        }
        if ($resolvedOwner) {
            return [System.Windows.MessageBox]::Show($resolvedOwner, $msgText, $msgTitle, $msgBtn, $msgImg)
        }
        return [System.Windows.MessageBox]::Show($msgText, $msgTitle, $msgBtn, $msgImg)
    }

    $jumpToProcessInMainGrid = {
        param(
            [int]$pidVal,
            [bool]$openTcpProps = $false,
            [string]$procNameHint = "",
            $msgOwner = $null,
            [bool]$activateWindow = $false
        )
        $resolvedOwner = if ($msgOwner -and $msgOwner.IsLoaded -and $msgOwner.IsVisible) { $msgOwner } else { $window }
        if ($pidVal -le 0) {
            &$showMsgSafe $resolvedOwner $window "Kernel/TIME_WAIT endpoint (PID $pidVal) does not belong to an active process." "PSRPM - No Owning Process" ([System.Windows.MessageBoxButton]::OK) ([System.Windows.MessageBoxImage]::Information) | Out-Null
            return
        }
        if (-not $engineHandle.ProcessMap.ContainsKey($pidVal)) {
            $procDesc = if ($procNameHint) { "'$procNameHint' (PID $pidVal)" } else { "PID $pidVal" }
            &$showMsgSafe $resolvedOwner $window "Process $procDesc is no longer running in the process tree." "PSRPM - Process Not Found" ([System.Windows.MessageBoxButton]::OK) ([System.Windows.MessageBoxImage]::Information) | Out-Null
            return
        }
        $targetVm = $engineHandle.ProcessMap[$pidVal]
        if (-not $openTcpProps -and $mainTabs -and $mainTabs.SelectedIndex -ne 0) {
            $mainTabs.SelectedIndex = 0
        }
        $currPid = $targetVm.ParentPID
        $guard = 0
        while ($currPid -gt 0 -and $engineHandle.ProcessMap.ContainsKey($currPid) -and $guard -lt 30) {
            $parentVm = $engineHandle.ProcessMap[$currPid]
            $parentVm.IsExpanded = $true
            $parentVm.UpdateExpanderGeometry()
            $currPid = $parentVm.ParentPID
            $guard++
        }
        if ($engineHandle.RefreshTree) { & $engineHandle.RefreshTree }
        if ($gridProcesses.Items -and -not $gridProcesses.Items.Contains($targetVm)) {
            if ($txtSearch) { $txtSearch.Text = "" }
            $stateContainer.FilterText     = ""
            $stateContainer.CategoryFilter = ""
            if ($updateLegendFilterUi) { &$updateLegendFilterUi }
            if ($engineHandle.RefreshTree) { & $engineHandle.RefreshTree }
        }
        if ($gridProcesses.SelectedItems.Count -gt 1) { $gridProcesses.SelectedItems.Clear() }
        $gridProcesses.SelectedItem = $targetVm
        if (-not $openTcpProps) { $gridProcesses.ScrollIntoView($targetVm) }
        if ($activateWindow -and $window) { [void]$window.Activate() }
        if ($openTcpProps -and $gridProcesses.SelectedItem -eq $targetVm) {
            $script:PendingPropTabIndex = 4
            &$actionShowProperties
        }
    }

    $invokeProcessAction = {
        param(
            [string]$actionName,
            [Object]$procVm,
            [string]$priorityVal = "Normal",
            [scriptblock]$afterCallback = $null,
            [string]$handleId = "",
            [string]$dumpType = "Mini",
            [string]$expectedHandleType = "",
            [string]$expectedObjectName = ""
        )

        $selectedTargets = [System.Collections.Generic.List[Object]]::new()
        if ($null -ne $procVm) {
            [void]$selectedTargets.Add($procVm)
        } else {
            $seenPids = [System.Collections.Generic.HashSet[int]]::new()
            if ($gridProcesses.SelectedItems -and $gridProcesses.SelectedItems.Count -gt 0) {
                foreach ($item in @($gridProcesses.SelectedItems)) {
                    if ($null -ne $item -and $seenPids.Add([int]$item.PID)) {
                        [void]$selectedTargets.Add($item)
                    }
                }
            } elseif ($gridProcesses.SelectedItem) {
                [void]$selectedTargets.Add($gridProcesses.SelectedItem)
            }
        }
        if ($selectedTargets.Count -eq 0) {
            if ($afterCallback) { & $afterCallback $false }
            return
        }

        $ownerWin = & $getDialogOwnerWindow
        $batchCapable = $actionName -in @("KillProcess", "KillTree", "SuspendProcess", "ResumeProcess", "SetPriority")
        if ($selectedTargets.Count -eq 1 -or -not $batchCapable) {
            $singleVm = $selectedTargets[0]
            $tPid  = [int]$singleVm.PID
            $tName = [string]$singleVm.Name

            if ($tPid -le 4 -and $actionName -in @("KillProcess", "KillTree", "SuspendProcess", "CreateDump")) {
                &$showMsgSafe $ownerWin $window `
                    "Cannot perform '$actionName' on critical Windows kernel process '$tName' (PID $tPid)." `
                    "PSRPM - Protected Kernel Process" `
                    ([System.Windows.MessageBoxButton]::OK) `
                    ([System.Windows.MessageBoxImage]::Warning) | Out-Null
                if ($afterCallback) { & $afterCallback $false }
                return
            }

            $confirmRequired = if ($menuConfirmKill) { [bool]$menuConfirmKill.IsChecked } else { $true }
            if ($confirmRequired -and $actionName -in @("KillProcess", "KillTree")) {
                $promptMsg = if ($actionName -eq "KillTree") {
                    "Are you sure you want to terminate '$tName' (PID $tPid) and ALL of its descendant child processes on $($stateContainer.TargetDisplayName)?"
                } else {
                    "Are you sure you want to terminate '$tName' (PID $tPid) on $($stateContainer.TargetDisplayName)?"
                }
                $confirm = &$showMsgSafe $ownerWin $window `
                    $promptMsg `
                    "PSRPM - Confirm Process Termination" `
                    ([System.Windows.MessageBoxButton]::YesNo) `
                    ([System.Windows.MessageBoxImage]::Warning)
                if ($confirm -ne [System.Windows.MessageBoxResult]::Yes) {
                    if ($afterCallback) { & $afterCallback $false }
                    return
                }
            }

            &$writeAuditLog "ACTION" "Dispatching $actionName on '$tName' (PID $tPid)..."

            $cmdPayload = @{
                CommandType        = "ProcessAction"
                Action             = $actionName
                TargetPid          = $tPid
                ExpectedName       = $tName
                ExpectedCreateTime = if ($singleVm.CreateTime) { [long]$singleVm.CreateTime } else { 0L }
                ServiceName        = ""
                Priority           = $priorityVal
                HandleId           = $handleId
                DumpType           = $dumpType
                ExpectedHandleType = $expectedHandleType
                ExpectedObjectName = $expectedObjectName
            }

            $localJss      = $jssAction
            $localLog      = $writeAuditLog
            $localState    = $stateContainer
            $localAfter    = $afterCallback
            $localAct      = $actionName
            $localOwner    = $ownerWin
            $localWindow   = $window
            $localMsgSafe  = $showMsgSafe
            $localCopyClip = $copyToClipboardSafe
            $localShowDumpMgr = { param([string]$selFile) if ($script:ActionShowDumpManagerRef) { & $script:ActionShowDumpManagerRef $selFile } }

            & $engineHandle.SendCommand $cmdPayload ({
                param($res)
                $actSuccess = $false
                if ($res.Success -and $res.PayloadJson) {
                    $parsed = $localJss.DeserializeObject($res.PayloadJson)
                    if ($parsed['Success']) {
                        $actSuccess = $true
                        &$localLog "SUCCESS" "$($parsed['Message']) ($($res.ElapsedMs)ms)"
                        if ($localAct -eq "CreateDump" -and $parsed['DumpPath']) {
                            $dPath = [string]$parsed['DumpPath']
                            [void](&$localCopyClip $dPath "" "")
                            $openMgrAns = &$localMsgSafe $localOwner $localWindow `
                                "Process memory dump created successfully!`n`nPath:`n$dPath`n`n(The file path has been copied to your clipboard).`n`nOpen Memory Dump Manager to download, copy UNC path, or manage dumps?" `
                                "PSRPM - Memory Dump Created" `
                                ([System.Windows.MessageBoxButton]::YesNo) `
                                ([System.Windows.MessageBoxImage]::Information)
                            if ($openMgrAns -eq [System.Windows.MessageBoxResult]::Yes -and $localShowDumpMgr) {
                                & $localShowDumpMgr ([System.IO.Path]::GetFileName($dPath))
                            }
                        }
                    } else {
                        &$localLog "WARN" "$($parsed['Message']) ($($res.ElapsedMs)ms)"
                        &$localMsgSafe $localOwner $localWindow ([string]$parsed['Message']) "PSRPM - Operation Warning" ([System.Windows.MessageBoxButton]::OK) ([System.Windows.MessageBoxImage]::Warning) | Out-Null
                    }
                } else {
                    &$localLog "ERROR" "$localAct failed: $($res.Error)"
                    &$localMsgSafe $localOwner $localWindow "Action '$localAct' failed:`n$($res.Error)" "PSRPM - Error" ([System.Windows.MessageBoxButton]::OK) ([System.Windows.MessageBoxImage]::Error) | Out-Null
                }
                [void]$localState.WakeEvent.Set()
                if ($localAfter) { & $localAfter $actSuccess }
            }.GetNewClosure())
            return
        }

        # Multi-select batch path
        $validTargets  = [System.Collections.Generic.List[Object]]::new()
        $skippedKernel = [System.Collections.Generic.List[Object]]::new()
        $protectKernel = $actionName -in @("KillProcess", "KillTree", "SuspendProcess")

        foreach ($cand in $selectedTargets) {
            if ($protectKernel -and ([int]$cand.PID -le 4)) {
                [void]$skippedKernel.Add($cand)
            } else {
                [void]$validTargets.Add($cand)
            }
        }

        if ($validTargets.Count -eq 0) {
            $firstKern = $skippedKernel[0]
            [System.Windows.MessageBox]::Show(
                $ownerWin,
                "Cannot perform '$actionName' on critical Windows kernel process(es) such as '$($firstKern.Name)' (PID $($firstKern.PID)).",
                "PSRPM - Protected Kernel Process",
                [System.Windows.MessageBoxButton]::OK,
                [System.Windows.MessageBoxImage]::Warning
            ) | Out-Null
            return
        }

        if ($skippedKernel.Count -gt 0) {
            &$writeAuditLog "WARN" "Skipping $($skippedKernel.Count) protected kernel process(es) (PID <= 4) from batch $actionName."
        }

        # For KillTree, avoid dispatching redundant KillTree commands on descendants of an already-selected root
        $dispatchTargets = $validTargets
        if ($actionName -eq "KillTree" -and $engineHandle -and $engineHandle.ProcessMap) {
            $selectedPidSet = [System.Collections.Generic.HashSet[int]]::new()
            foreach ($vt in $validTargets) { [void]$selectedPidSet.Add([int]$vt.PID) }
            $deduped = [System.Collections.Generic.List[Object]]::new()
            $procMap = $engineHandle.ProcessMap
            foreach ($vt in $validTargets) {
                $hasSelectedAncestor = $false
                $curPid = [int]$vt.ParentPID
                $depth = 0
                $visitedAnc = [System.Collections.Generic.HashSet[int]]::new()
                [void]$visitedAnc.Add([int]$vt.PID)
                while ($curPid -gt 0 -and $depth -lt 128 -and $visitedAnc.Add($curPid)) {
                    if ($selectedPidSet.Contains($curPid)) {
                        $hasSelectedAncestor = $true
                        break
                    }
                    if ($procMap.ContainsKey($curPid)) {
                        $curPid = [int]$procMap[$curPid].ParentPID
                    } else {
                        break
                    }
                    $depth++
                }
                if (-not $hasSelectedAncestor) {
                    [void]$deduped.Add($vt)
                }
            }
            if ($deduped.Count -gt 0) {
                $dispatchTargets = $deduped
            }
        }

        $confirmRequired = if ($menuConfirmKill) { [bool]$menuConfirmKill.IsChecked } else { $true }
        if ($confirmRequired -and $actionName -in @("KillProcess", "KillTree")) {
            $previewLines = [System.Collections.Generic.List[string]]::new()
            $maxPreview = [Math]::Min(8, $validTargets.Count)
            for ($pi = 0; $pi -lt $maxPreview; $pi++) {
                $pv = $validTargets[$pi]
                [void]$previewLines.Add("  - $($pv.Name) (PID $($pv.PID))")
            }
            if ($validTargets.Count -gt 8) {
                [void]$previewLines.Add("  ...and $($validTargets.Count - 8) more.")
            }
            $actionVerb = if ($actionName -eq "KillTree") {
                "terminate $($validTargets.Count) selected processes and ALL of their descendant child processes"
            } else {
                "terminate $($validTargets.Count) selected processes"
            }
            $promptMsg = "Are you sure you want to $actionVerb on $($stateContainer.TargetDisplayName)?`n`n" + ($previewLines -join "`n")
            if ($skippedKernel.Count -gt 0) {
                $promptMsg += "`n`nNote: $($skippedKernel.Count) protected kernel process(es) (PID <= 4) will be skipped."
            }
            $confirm = [System.Windows.MessageBox]::Show(
                $ownerWin,
                $promptMsg,
                "PSRPM - Confirm Batch Process Termination",
                [System.Windows.MessageBoxButton]::YesNo,
                [System.Windows.MessageBoxImage]::Warning
            )
            if ($confirm -ne [System.Windows.MessageBoxResult]::Yes) { return }
        }

        $payloadTargets = [System.Collections.Generic.List[hashtable]]::new()
        foreach ($dt in $dispatchTargets) {
            [void]$payloadTargets.Add(@{
                TargetPid          = [int]$dt.PID
                ExpectedName       = [string]$dt.Name
                ExpectedCreateTime = if ($dt.CreateTime) { [long]$dt.CreateTime } else { 0L }
            })
        }

        &$writeAuditLog "ACTION" "Dispatching batch $actionName on $($dispatchTargets.Count) target(s)..."

        $cmdPayload = @{
            CommandType = "BatchProcessAction"
            Action      = $actionName
            Targets     = @($payloadTargets.ToArray())
            Priority    = $priorityVal
            DumpType    = $dumpType
        }

        $localJss     = $jssAction
        $localLog     = $writeAuditLog
        $localState   = $stateContainer
        $localAfter   = $afterCallback
        $localAct     = $actionName
        $localTotal   = $dispatchTargets.Count
        $localOwner   = $ownerWin
        $localWindow  = $window
        $localMsgSafe = $showMsgSafe

        & $engineHandle.SendCommand $cmdPayload ({
            param($res)
            $okCount = 0
            $failMsgs = [System.Collections.Generic.List[string]]::new()
            if ($res.Success -and $res.PayloadJson) {
                $parsedArr = $localJss.DeserializeObject($res.PayloadJson)
                foreach ($item in $parsedArr) {
                    if ($null -eq $item) { continue }
                    if ($item['Success']) {
                        $okCount++
                        &$localLog "SUCCESS" "$($item['Message'])"
                    } else {
                        $msgText = [string]$item['Message']
                        if ([string]::IsNullOrWhiteSpace($msgText)) { $msgText = "Unknown error on PID $($item['PID'])" }
                        [void]$failMsgs.Add("PID $($item['PID']): $msgText")
                        &$localLog "WARN" "$msgText"
                    }
                }
                if ($failMsgs.Count -eq 0) {
                    &$localLog "SUCCESS" "Batch $localAct completed ($okCount/$localTotal succeeded, $($res.ElapsedMs)ms)."
                } else {
                    &$localLog "WARN" "Batch $localAct finished: $okCount succeeded, $($failMsgs.Count) failed ($($res.ElapsedMs)ms)."
                    $showLimit = [Math]::Min(10, $failMsgs.Count)
                    $previewErr = [System.Collections.Generic.List[string]]::new()
                    for ($ei = 0; $ei -lt $showLimit; $ei++) {
                        [void]$previewErr.Add("  - $($failMsgs[$ei])")
                    }
                    if ($failMsgs.Count -gt 10) {
                        [void]$previewErr.Add("  ...and $($failMsgs.Count - 10) more (see Audit Log).")
                    }
                    $summaryErr = "Batch '$localAct': $okCount succeeded, $($failMsgs.Count) failed:`n`n" + ($previewErr -join "`n")
                    &$localMsgSafe $localOwner $localWindow $summaryErr "PSRPM - Batch Operation Warning" ([System.Windows.MessageBoxButton]::OK) ([System.Windows.MessageBoxImage]::Warning) | Out-Null
                }
            } else {
                &$localLog "ERROR" "Batch $localAct failed: $($res.Error)"
                &$localMsgSafe $localOwner $localWindow "Batch action '$localAct' failed:`n$($res.Error)" "PSRPM - Error" ([System.Windows.MessageBoxButton]::OK) ([System.Windows.MessageBoxImage]::Error) | Out-Null
            }
            [void]$localState.WakeEvent.Set()
            if ($localAfter) { & $localAfter ($okCount -gt 0) }
        }.GetNewClosure())
    }

    # Wire Process Menu, Toolbar & ContextMenu Actions
    $window.FindName("MenuEndProcess").add_Click({ &$invokeProcessAction "KillProcess" $null })
    $window.FindName("MenuEndProcessTree").add_Click({ &$invokeProcessAction "KillTree" $null })
    $window.FindName("MenuSuspend").add_Click({ &$invokeProcessAction "SuspendProcess" $null })
    $window.FindName("MenuResume").add_Click({ &$invokeProcessAction "ResumeProcess" $null })
    $btnKillProcess = $window.FindName("BtnToolbarKill")
    if ($btnKillProcess) {
        $btnKillProcess.add_Click({
            if (-not $mainTabs -or $mainTabs.SelectedIndex -eq 0) { &$invokeProcessAction "KillProcess" $null }
        })
    }
    $btnKillTree = $window.FindName("BtnToolbarKillTree")
    if ($btnKillTree) {
        $btnKillTree.add_Click({
            if (-not $mainTabs -or $mainTabs.SelectedIndex -eq 0) { &$invokeProcessAction "KillTree" $null }
        })
    }
    $btnToolbarProps = $window.FindName("BtnToolbarProps")

    $actionCreateDump = {
        param([string]$dumpType, [Object]$targetProc = $null)
        $procVm = if ($targetProc) { $targetProc } else { $gridProcesses.SelectedItem }
        if (-not $procVm) { return }
        $ownerWin = & $getDialogOwnerWindow
        $tPid  = [int]$procVm.PID
        $tName = [string]$procVm.Name
        if ($tPid -le 4) {
            [System.Windows.MessageBox]::Show(
                $ownerWin,
                "Cannot generate a memory dump for System process '$tName' (PID $tPid).",
                "PSRPM - Protected Kernel Process",
                [System.Windows.MessageBoxButton]::OK,
                [System.Windows.MessageBoxImage]::Warning
            ) | Out-Null
            return
        }
        $typeLabel = if ($dumpType -eq "Full") { "Full Memory Dump (~$([Math]::Round($procVm.MemoryBytes / 1MB, 1)) MB)" } else { "Minidump" }
        $msg = "Generate $typeLabel for '$tName' (PID $tPid) on $($stateContainer.TargetDisplayName)?`n`nThe dump will be saved directly to '%SystemRoot%\Temp\PSRPM_Dumps' (or '%LOCALAPPDATA%\PSRPM\Dumps') on the target host."
        $confirm = [System.Windows.MessageBox]::Show(
            $ownerWin,
            $msg,
            "PSRPM - Confirm Process Dump",
            [System.Windows.MessageBoxButton]::OKCancel,
            [System.Windows.MessageBoxImage]::Question
        )
        if ($confirm -eq [System.Windows.MessageBoxResult]::OK) {
            &$invokeProcessAction "CreateDump" $procVm "Normal" $null "" $dumpType
        }
    }

    $menuCreateMini = $window.FindName("MenuCreateMiniDump")
    if ($menuCreateMini) { $menuCreateMini.add_Click({ &$actionCreateDump "Mini" }) }
    $menuCreateFull = $window.FindName("MenuCreateFullDump")
    if ($menuCreateFull) { $menuCreateFull.add_Click({ &$actionCreateDump "Full" }) }
    $ctxCreateMini  = $window.FindName("CtxCreateMiniDump")
    if ($ctxCreateMini)  { $ctxCreateMini.add_Click({ &$actionCreateDump "Mini" }) }
    $ctxCreateFull  = $window.FindName("CtxCreateFullDump")
    if ($ctxCreateFull)  { $ctxCreateFull.add_Click({ &$actionCreateDump "Full" }) }

    # Modeless Memory Dump Manager (#10: List, Copy Path / Admin UNC, Isolated WinRM GZIP Stream + SHA-256, Cleanup)
    $script:ActiveDumpMgrWin   = $null
    $script:DumpMgrControls    = @{}
    $script:DumpMgrCollection  = [System.Collections.ObjectModel.ObservableCollection[Object]]::new()
    $script:DumpMgrState       = @{
        IsTransferring = $false
        CancelFlag     = $null
        TransferPs     = $null
        TransferRs     = $null
        TransferHandle = $null
        TransferTimer  = $null
        StagingDir     = ""
        TabId          = ""
        HostName       = ""
        IsLocal        = $false
        SelectFileName = ""
    }

    $formatDumpBytes = {
        param([long]$bytes)
        if ($bytes -ge 1073741824L) { return ("{0:N2} GB" -f ($bytes / 1GB)) }
        if ($bytes -ge 1048576L)    { return ("{0:N2} MB" -f ($bytes / 1MB)) }
        if ($bytes -ge 1024L)       { return ("{0:N1} KB" -f ($bytes / 1KB)) }
        return "$bytes B"
    }

    $syncDumpMgrButtons = {
        $gridD = $script:DumpMgrControls['GridDumps']
        $sel   = if ($gridD) { $gridD.SelectedItem } else { $null }
        $busy  = [bool]$script:DumpMgrState.IsTransferring
        $isLoc = [bool]$script:DumpMgrState.IsLocal
        $hasSel = ($null -ne $sel)

        $bRef  = $script:DumpMgrControls['BtnDumpRefresh']
        $bDl   = $script:DumpMgrControls['BtnDumpDownload']
        $bCp   = $script:DumpMgrControls['BtnDumpCopyPath']
        $bUnc  = $script:DumpMgrControls['BtnDumpCopyUnc']
        $bDel  = $script:DumpMgrControls['BtnDumpDelete']
        $chkD  = $script:DumpMgrControls['ChkDeleteAfterDownload']
        $bdW   = $script:DumpMgrControls['BdDumpLargeWarn']
        $gProg = $script:DumpMgrControls['GridDumpProgress']

        if ($bRef) { $bRef.IsEnabled = (-not $busy) }
        if ($bDl)  {
            $bDl.Content   = if ($isLoc) { "Open Folder" } else { "Download to Local..." }
            $bDl.IsEnabled = ((-not $busy) -and ($hasSel -or $isLoc))
        }
        if ($bCp)  { $bCp.IsEnabled  = ((-not $busy) -and $hasSel) }
        if ($bUnc) {
            $bUnc.Visibility = if ($isLoc) { [System.Windows.Visibility]::Collapsed } else { [System.Windows.Visibility]::Visible }
            $bUnc.IsEnabled  = ((-not $busy) -and $hasSel -and (-not $isLoc))
        }
        if ($bDel) { $bDel.IsEnabled = ((-not $busy) -and $hasSel) }
        if ($chkD) {
            $chkD.Visibility = if ($isLoc) { [System.Windows.Visibility]::Collapsed } else { [System.Windows.Visibility]::Visible }
            $chkD.IsEnabled  = (-not $busy)
        }
        if ($gProg) {
            $gProg.Visibility = if ($busy) { [System.Windows.Visibility]::Visible } else { [System.Windows.Visibility]::Collapsed }
        }
        if ($bdW) {
            $isLarge = ((-not $isLoc) -and $hasSel -and ([long]$sel.SizeBytes -gt 104857600L))
            $bdW.Visibility = if ($isLarge) { [System.Windows.Visibility]::Visible } else { [System.Windows.Visibility]::Collapsed }
        }
    }

    $refreshDumpList = {
        param([string]$selectAfter = "")
        if ($script:DumpMgrState.IsTransferring) { return }
        if ($selectAfter) { $script:DumpMgrState.SelectFileName = $selectAfter }
        $tTab = $script:ActiveHostTab
        $tTabId   = if ($tTab) { [string]$tTab.TabId } else { [string]$stateContainer.ActiveTabId }
        $tHost    = if ($tTab) { [string]$tTab.ComputerName } else { [string]$stateContainer.TargetDisplayName }
        $tIsLocal = if ($tTab) { [bool]$tTab.IsLocal } else { ($stateContainer.ConnectionState -eq "LocalMode") }
        $script:DumpMgrState.TabId    = $tTabId
        $script:DumpMgrState.HostName = $tHost
        $script:DumpMgrState.IsLocal  = $tIsLocal

        $hdrTxt = $script:DumpMgrControls['TxtDumpHostHeader']
        $stTxt  = $script:DumpMgrControls['TxtDumpStatus']
        if ($hdrTxt) { $hdrTxt.Text = "Memory Dumps on $tHost $(if ($tIsLocal) { '(Local)' } else { '(Remote WinRM)' })" }
        if ($stTxt)  { $stTxt.Text  = "Listing memory dumps on '$tHost'..." }
        if ($script:ActiveDumpMgrWin) { $script:ActiveDumpMgrWin.Title = "PSRPM - Memory Dump Manager [$tHost]" }
        &$syncDumpMgrButtons

        $localJss    = $jssAction
        $localCol    = $script:DumpMgrCollection
        $localCtrls  = $script:DumpMgrControls
        $localState  = $script:DumpMgrState
        $localFmt    = $formatDumpBytes
        $localSyncB  = $syncDumpMgrButtons
        $localLog    = $writeAuditLog

        & $engineHandle.SendCommand @{
            CommandType = "ProcessAction"
            Action      = "ListDumps"
            TargetPid   = 0
            ExpectedName = ""
            ServiceName = ""
            Priority    = ""
            HandleId    = ""
            DumpType    = "Mini"
            TabId       = $tTabId
        } ({
            param($res)
            try {
                if (-not $localCtrls.ContainsKey('GridDumps') -or -not $localCtrls['GridDumps']) { return }
                $stLbl  = $localCtrls['TxtDumpStatus']
                $dirLbl = $localCtrls['TxtDumpStagingDir']
                $dg     = $localCtrls['GridDumps']
                if ($res.Success -and $res.PayloadJson) {
                    $parsed = $localJss.DeserializeObject($res.PayloadJson)
                    if ($parsed['Success']) {
                        $stg = [string]$parsed['StagingDir']
                        $localState.StagingDir = $stg
                        if ($dirLbl) { $dirLbl.Text = "Staging Folder: $stg" }
                        for ($di = $localCol.Count - 1; $di -ge 0; $di--) { $localCol.RemoveAt($di) }
                        $selTarget = $null
                        foreach ($dItem in @($parsed['Dumps'])) {
                            $fName = [string]$dItem['FileName']
                            $szB   = [long]$dItem['SizeBytes']
                            $rowObj = [PSCustomObject]@{
                                FileName      = $fName
                                FullPath      = [string]$dItem['FullPath']
                                SizeBytes     = $szB
                                SizeFormatted = (& $localFmt $szB)
                                LastWriteUtc  = [string]$dItem['LastWriteUtc']
                            }
                            $localCol.Add($rowObj)
                            if (-not [string]::IsNullOrWhiteSpace($localState.SelectFileName) -and $fName -eq $localState.SelectFileName) {
                                $selTarget = $rowObj
                            }
                        }
                        $localState.SelectFileName = ""
                        if ($selTarget) {
                            $dg.SelectedItem = $selTarget
                            $dg.ScrollIntoView($selTarget)
                        } elseif ($localCol.Count -gt 0) {
                            $dg.SelectedIndex = 0
                        }
                        if ($stLbl) {
                            $stLbl.Text = if ($localCol.Count -eq 0) {
                                "No PSRPM memory dumps found in '$stg'."
                            } else {
                                "Found $($localCol.Count) memory dump(s) in '$stg' ($($res.ElapsedMs)ms)."
                            }
                        }
                    } else {
                        if ($stLbl) { $stLbl.Text = "Error: $($parsed['Message'])" }
                        & $localLog "WARN" "ListDumps failed: $($parsed['Message'])"
                    }
                } else {
                    if ($stLbl) { $stLbl.Text = "Failed to query dumps: $($res.Error)" }
                }
                & $localSyncB
            } catch {}
        }.GetNewClosure())
    }

    $cancelDumpTransfer = {
        param([string]$reason = "Transfer cancelled.")
        if ($script:DumpMgrState.CancelFlag) {
            $script:DumpMgrState.CancelFlag.Cancelled = $true
        }
        $stLbl = $script:DumpMgrControls['TxtDumpStatus']
        if ($stLbl -and $reason) { $stLbl.Text = $reason }
    }

    $dumpDownloadWorkerSb = {
        param($connCfg, $actCode, $fName, $outPath, $wantDelete, $cancelTok, $progState)
        $isoSess = $null
        $fsOut   = $null
        $shaLoc  = $null
        $okDone  = $false
        $downloadVerified = $false
        $localCommitted   = $false
        $stagePath        = ""
        $stageCreated     = $false
        $errMsg  = ""
        $delMsg  = ""
        $verifiedHash = ""
        $swDl = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            Add-Type -AssemblyName System.Web.Extensions -ErrorAction SilentlyContinue
            $jssL = [System.Web.Script.Serialization.JavaScriptSerializer]::new()
            $jssL.MaxJsonLength = 4194304

            $so = New-PSSessionOption -OpenTimeout 20000 -OperationTimeout 60000
            $sp = @{ ComputerName = [string]$connCfg.ComputerName; SessionOption = $so; ErrorAction = 'Stop' }
            if ($connCfg.Credential)   { $sp['Credential'] = $connCfg.Credential }
            if ([int]$connCfg.Port -gt 0) { $sp['Port'] = [int]$connCfg.Port }
            if ([bool]$connCfg.UseSSL) { $sp['UseSSL'] = $true }
            $isoSess = New-PSSession @sp

            Invoke-Command -Session $isoSess -ScriptBlock {
                param($code)
                $script:PSRPMDumpAct = [scriptblock]::Create($code)
            } -ArgumentList @($actCode) -ErrorAction Stop

            $destDir = [System.IO.Path]::GetDirectoryName($outPath)
            if ([string]::IsNullOrWhiteSpace($destDir)) { $destDir = [System.IO.Path]::GetTempPath() }
            $stagePath = Join-Path $destDir (".psrpm_dl_" + [guid]::NewGuid().ToString("N") + ".part")

            $shaLoc = [System.Security.Cryptography.SHA256]::Create()
            $fsOut  = [System.IO.FileStream]::new($stagePath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None, 65536)
            $stageCreated = $true

            $offset = 0L
            $fileTot = 0L
            $chunkSz = 1MB
            $lastUiTicks = 0L

            while ($true) {
                if ($cancelTok.Cancelled) { throw "Download cancelled by user." }
                $chunkJson = Invoke-Command -Session $isoSess -ScriptBlock {
                    param($fn, $off, $csz)
                    & $script:PSRPMDumpAct "ReadDumpChunk" $csz "" "" "" $fn "Mini" $off "" ""
                } -ArgumentList @($fName, $offset, $chunkSz) -ErrorAction Stop
                $cObj = $jssL.DeserializeObject([string]$chunkJson)
                if (-not $cObj -or -not $cObj['Success']) {
                    throw $(if ($cObj -and $cObj['Message']) { [string]$cObj['Message'] } else { "ReadDumpChunk failed." })
                }
                $fileTot = [long]$cObj['FileSizeBytes']
                $b64 = [string]$cObj['DataB64']
                if (-not [string]::IsNullOrEmpty($b64)) {
                    $gzBytes = [Convert]::FromBase64String($b64)
                    $msIn = [System.IO.MemoryStream]::new($gzBytes)
                    $msOut = [System.IO.MemoryStream]::new()
                    try {
                        $gzDec = [System.IO.Compression.GZipStream]::new($msIn, [System.IO.Compression.CompressionMode]::Decompress)
                        try { $gzDec.CopyTo($msOut) } finally { $gzDec.Dispose() }
                        $rawBuf = $msOut.ToArray()
                        if ($rawBuf.Length -gt 0) {
                            $fsOut.Write($rawBuf, 0, $rawBuf.Length)
                            [void]$shaLoc.TransformBlock($rawBuf, 0, $rawBuf.Length, $rawBuf, 0)
                        }
                    } finally {
                        $msOut.Dispose()
                        $msIn.Dispose()
                    }
                }
                $offset = [long]$cObj['NextOffset']
                $nowT = [DateTime]::UtcNow.Ticks
                if (($nowT - $lastUiTicks) -ge 1500000L -or [bool]$cObj['Eof']) {
                    $lastUiTicks = $nowT
                    $pctVal = if ($fileTot -gt 0L) { [Math]::Min(100.0, ($offset / [double]$fileTot) * 100.0) } else { 100.0 }
                    $elS = [Math]::Max(0.05, $swDl.Elapsed.TotalSeconds)
                    $mbps = ($offset / 1MB) / $elS
                    $progState.Pct    = $pctVal
                    $progState.Status = ("Downloading '{0}': {1:N2} / {2:N2} MB ({3:F0}%) at {4:F2} MB/s..." -f $fName, ($offset / 1MB), ($fileTot / 1MB), $pctVal, $mbps)
                }
                if ([bool]$cObj['Eof']) { break }
            }

            $fsOut.Flush()
            $fsOut.Dispose()
            $fsOut = $null
            [void]$shaLoc.TransformFinalBlock([byte[]]::new(0), 0, 0)
            $locHash = ([BitConverter]::ToString($shaLoc.Hash) -replace '-', '').ToUpperInvariant()

            if ($cancelTok.Cancelled) { throw "Download cancelled by user." }

            $progState.Status = "Verifying end-to-end SHA-256 checksum on remote host..."

            $hJson = Invoke-Command -Session $isoSess -ScriptBlock {
                param($fn)
                & $script:PSRPMDumpAct "HashDump" 0 "" "" "" $fn "Mini" 0 "" ""
            } -ArgumentList @($fName) -ErrorAction Stop
            $hObj = $jssL.DeserializeObject([string]$hJson)
            if (-not $hObj -or -not $hObj['Success']) {
                throw "Remote SHA-256 verification failed: $(if ($hObj) { $hObj['Message'] } else { 'empty response' })"
            }
            $remHash = ([string]$hObj['Sha256']).ToUpperInvariant()
            if ($remHash -ne $locHash) {
                throw "SHA-256 mismatch (Local=$locHash, Remote=$remHash). Discarded partial staging file."
            }
            if ($cancelTok.Cancelled) { throw "Download cancelled by user." }

            $verifiedHash     = $locHash
            $downloadVerified = $true

            # Atomically commit verified staging file to final destination (preserves pre-existing file on any prior failure)
            if ([System.IO.File]::Exists($outPath)) {
                [System.IO.File]::Replace($stagePath, $outPath, [NullString]::Value, $true)
            } else {
                [System.IO.File]::Move($stagePath, $outPath)
            }
            $localCommitted = $true
            $stageCreated   = $false
            $okDone         = $true

            if ($wantDelete) {
                if ($cancelTok.Cancelled) {
                    $delMsg = " Remote dump retained (cancelled before delete)."
                } else {
                    try {
                        $delJson = Invoke-Command -Session $isoSess -ScriptBlock {
                            param($fn)
                            & $script:PSRPMDumpAct "DeleteDump" 0 "" "" "" $fn "Mini" 0 "" ""
                        } -ArgumentList @($fName) -ErrorAction Stop
                        $delObj = $jssL.DeserializeObject([string]$delJson)
                        if ($delObj -and $delObj['Success']) {
                            $delMsg = " Remote dump deleted."
                        } else {
                            $delMsg = " Warning: remote delete failed ($(if ($delObj) { $delObj['Message'] } else { 'unknown' }))."
                        }
                    } catch {
                        $delMsg = " Warning: remote delete failed ($($_.Exception.Message))."
                    }
                }
            }
        } catch {
            $errMsg = $_.Exception.Message
        } finally {
            if ($fsOut)  { try { $fsOut.Dispose() } catch {} }
            if ($shaLoc) { try { $shaLoc.Dispose() } catch {} }
            if ($stageCreated -and -not $localCommitted -and $stagePath -and [System.IO.File]::Exists($stagePath)) {
                try { [System.IO.File]::Delete($stagePath) } catch {}
            }
            if ($isoSess) {
                try { Remove-PSSession -Session $isoSess -ErrorAction SilentlyContinue } catch {}
            }
            $swDl.Stop()
        }
        return @{
            Success          = $okDone
            DownloadVerified = $downloadVerified
            LocalCommitted   = $localCommitted
            Error            = $errMsg
            DeleteMsg        = $delMsg
            VerifiedHash     = $verifiedHash
            ElapsedSec       = [Math]::Round($swDl.Elapsed.TotalSeconds, 1)
        }
    }

    $startRemoteDumpDownload = {
        $dg = $script:DumpMgrControls['GridDumps']
        $sel = if ($dg) { $dg.SelectedItem } else { $null }
        if ($script:DumpMgrState.IsTransferring) { return }

        if ($script:DumpMgrState.IsLocal) {
            try {
                if ($sel -and $sel.FullPath -and [System.IO.File]::Exists([string]$sel.FullPath)) {
                    Start-Process -FilePath "explorer.exe" -ArgumentList @("/select,`"$($sel.FullPath)`"") | Out-Null
                } elseif ($script:DumpMgrState.StagingDir -and [System.IO.Directory]::Exists($script:DumpMgrState.StagingDir)) {
                    Start-Process -FilePath "explorer.exe" -ArgumentList @("`"$($script:DumpMgrState.StagingDir)`"") | Out-Null
                }
            } catch {}
            return
        }

        if (-not $sel) { return }
        $sfd = [Microsoft.Win32.SaveFileDialog]::new()
        $sfd.Title      = "Save Remote Memory Dump"
        $sfd.Filter     = "Memory Dump Files (*.dmp)|*.dmp|All Files (*.*)|*.*"
        $sfd.FileName   = [string]$sel.FileName
        $sfd.OverwritePrompt = $true
        $ownerW = if ($script:ActiveDumpMgrWin -and $script:ActiveDumpMgrWin.IsLoaded) { $script:ActiveDumpMgrWin } else { $window }
        if ($sfd.ShowDialog($ownerW) -ne $true) { return }
        $destPath = [string]$sfd.FileName

        $delAfter = ($script:DumpMgrControls['ChkDeleteAfterDownload'] -and [bool]$script:DumpMgrControls['ChkDeleteAfterDownload'].IsChecked)
        $tabIdNow = [string]$script:DumpMgrState.TabId
        $fileName = [string]$sel.FileName
        $totalSz  = [long]$sel.SizeBytes

        $script:DumpMgrState.IsTransferring = $true
        $cancelObj = @{ Cancelled = $false }
        $script:DumpMgrState.CancelFlag = $cancelObj
        if ($script:DumpMgrControls['PbDumpTransfer']) { $script:DumpMgrControls['PbDumpTransfer'].Value = 0 }
        if ($script:DumpMgrControls['TxtDumpStatus'])  { $script:DumpMgrControls['TxtDumpStatus'].Text = "Opening isolated WinRM stream to '$($script:DumpMgrState.HostName)'..." }
        &$syncDumpMgrButtons

        $attachDumpPoller = {
            param($psObj, $rsObj, $hndObj, $progSt, $dispObj, $ctrlsMap, $stateMap, $syncFn, $refFn, $logFn, $fNameVal, $destVal, $delAfterVal)
            $pollTimer = [System.Windows.Threading.DispatcherTimer]::new([System.Windows.Threading.DispatcherPriority]::Background, $dispObj)
            $pollTimer.Interval = [TimeSpan]::FromMilliseconds(100)
            $stateMap.TransferRs     = $rsObj
            $stateMap.TransferPs     = $psObj
            $stateMap.TransferHandle = $hndObj
            $stateMap.TransferTimer  = $pollTimer

            $pollTimer.add_Tick({
                if ($ctrlsMap['PbDumpTransfer'] -and $progSt.Pct -gt 0.0) {
                    $ctrlsMap['PbDumpTransfer'].Value = [double]$progSt.Pct
                }
                if ($ctrlsMap['TxtDumpStatus'] -and -not [string]::IsNullOrEmpty([string]$progSt.Status)) {
                    $ctrlsMap['TxtDumpStatus'].Text = [string]$progSt.Status
                }
                if (-not $hndObj.IsCompleted) { return }

                $pollTimer.Stop()
                $resObj = $null
                try {
                    $outColl = $psObj.EndInvoke($hndObj)
                    if ($outColl -and $outColl.Count -gt 0) { $resObj = $outColl[0] }
                } catch {
                    $resObj = @{ Success = $false; Error = $_.Exception.Message; DeleteMsg = ""; VerifiedHash = ""; ElapsedSec = 0.0 }
                }
                try { $psObj.Dispose() } catch {}
                try { $rsObj.Close(); $rsObj.Dispose() } catch {}
                $stateMap.TransferTimer  = $null
                $stateMap.TransferHandle = $null
                $stateMap.TransferPs     = $null
                $stateMap.TransferRs     = $null
                $stateMap.CancelFlag     = $null
                $stateMap.IsTransferring = $false

                if ($resObj -and [bool]$resObj['Success']) {
                    if ($ctrlsMap['PbDumpTransfer']) { $ctrlsMap['PbDumpTransfer'].Value = 100 }
                    $hStr = [string]$resObj['VerifiedHash']
                    $hShort = if ($hStr.Length -ge 16) { $hStr.Substring(0, 16) } else { $hStr }
                    $delM = [string]$resObj['DeleteMsg']
                    $doneMsg = "Downloaded & verified '$fNameVal' in $($resObj['ElapsedSec'])s (SHA-256: $hShort...).$delM"
                    if ($ctrlsMap['TxtDumpStatus']) { $ctrlsMap['TxtDumpStatus'].Text = $doneMsg }
                    & $logFn "SUCCESS" "Dump '$fNameVal' saved to '$destVal' (SHA-256 verified).$delM"
                    if ($delAfterVal -and $refFn -and $ctrlsMap.ContainsKey('GridDumps') -and $ctrlsMap['GridDumps']) { & $refFn }
                } else {
                    $errT = if ($resObj -and $resObj['Error']) { [string]$resObj['Error'] } else { "Unknown transfer error." }
                    if ($ctrlsMap['TxtDumpStatus']) { $ctrlsMap['TxtDumpStatus'].Text = "Transfer stopped: $errT" }
                    & $logFn "WARN" "Dump download '$fNameVal' stopped: $errT"
                }
                & $syncFn
            }.GetNewClosure())
            $pollTimer.Start()
        }

        $localWorkerSb    = $dumpDownloadWorkerSb
        $localAttachPoll  = $attachDumpPoller
        $localActCode     = $script:PSRPMActionScriptBlock.ToString()
        $localCtrls       = $script:DumpMgrControls
        $localState       = $script:DumpMgrState
        $localSyncB       = $syncDumpMgrButtons
        $localRefreshD    = $refreshDumpList
        $localLog         = $writeAuditLog
        $localDisp        = $window.Dispatcher
        $localFile        = $fileName
        $localDest        = $destPath
        $localDelAfter    = $delAfter
        $localCancel      = $cancelObj

        & $engineHandle.SendCommand @{ CommandType = "GetTabConnectionConfig"; TabId = $tabIdNow } ({
            param($cfgRes)
            if (-not $cfgRes.Success -or -not $cfgRes.Config -or $cfgRes.Config.IsLocal) {
                $localState.IsTransferring = $false
                if ($localCtrls['TxtDumpStatus']) { $localCtrls['TxtDumpStatus'].Text = "Could not resolve remote WinRM configuration for this tab." }
                & $localSyncB
                return
            }
            $cfg = $cfgRes.Config
            $progState = [hashtable]::Synchronized(@{ Pct = 0.0; Status = "" })
            $rs = $null
            $ps = $null
            try {
                $rs = [runspacefactory]::CreateRunspace()
                $rs.ApartmentState = "MTA"
                $rs.Open()
                $ps = [powershell]::Create()
                $ps.Runspace = $rs
                [void]$ps.AddScript($localWorkerSb).AddArgument($cfg).AddArgument($localActCode).AddArgument($localFile).AddArgument($localDest).AddArgument($localDelAfter).AddArgument($localCancel).AddArgument($progState)
                $hnd = $ps.BeginInvoke()

                & $localAttachPoll $ps $rs $hnd $progState $localDisp $localCtrls $localState $localSyncB $localRefreshD $localLog $localFile $localDest $localDelAfter
            } catch {
                if ($ps) { try { $ps.Dispose() } catch {} }
                if ($rs) { try { $rs.Close(); $rs.Dispose() } catch {} }
                $localState.IsTransferring = $false
                $localState.CancelFlag     = $null
                $startErr = $_.Exception.Message
                if ($localCtrls['TxtDumpStatus']) { $localCtrls['TxtDumpStatus'].Text = "Transfer failed to start: $startErr" }
                & $localLog "WARN" "Dump transfer '$localFile' failed to start: $startErr"
                & $localSyncB
            }
        }.GetNewClosure())
    }

    $actionShowDumpManager = {
        param([string]$selectFile = "")
        if ($script:ActiveDumpMgrWin -and $script:ActiveDumpMgrWin.IsLoaded) {
            if ($script:ActiveDumpMgrWin.WindowState -eq [System.Windows.WindowState]::Minimized) {
                $script:ActiveDumpMgrWin.WindowState = [System.Windows.WindowState]::Normal
            }
            $script:ActiveDumpMgrWin.Activate()
            if (-not $script:DumpMgrState.IsTransferring) {
                &$refreshDumpList $selectFile
            }
            return
        }

        $dBytes  = [System.IO.File]::ReadAllBytes($dumpMgrXamlPath)
        $msDump  = [System.IO.MemoryStream]::new($dBytes)
        $dumpWin = [System.Windows.Markup.XamlReader]::Load($msDump)
        $msDump.Close()

        $dumpWin.Owner = $window
        if ($appIconFrame) { $dumpWin.Icon = $appIconFrame }
        &$syncDialogThemeBrushes $dumpWin
        &$registerChildWindow $dumpWin

        $script:ActiveDumpMgrWin = $dumpWin
        $script:DumpMgrControls = @{
            TxtDumpHostHeader      = $dumpWin.FindName("TxtDumpHostHeader")
            TxtDumpStagingDir      = $dumpWin.FindName("TxtDumpStagingDir")
            BtnDumpRefresh         = $dumpWin.FindName("BtnDumpRefresh")
            BdDumpLargeWarn        = $dumpWin.FindName("BdDumpLargeWarn")
            GridDumps              = $dumpWin.FindName("GridDumps")
            ChkDeleteAfterDownload = $dumpWin.FindName("ChkDeleteAfterDownload")
            GridDumpProgress       = $dumpWin.FindName("GridDumpProgress")
            PbDumpTransfer         = $dumpWin.FindName("PbDumpTransfer")
            BtnDumpCancel          = $dumpWin.FindName("BtnDumpCancel")
            TxtDumpStatus          = $dumpWin.FindName("TxtDumpStatus")
            BtnDumpDownload        = $dumpWin.FindName("BtnDumpDownload")
            BtnDumpCopyPath        = $dumpWin.FindName("BtnDumpCopyPath")
            BtnDumpCopyUnc         = $dumpWin.FindName("BtnDumpCopyUnc")
            BtnDumpDelete          = $dumpWin.FindName("BtnDumpDelete")
            BtnDumpClose           = $dumpWin.FindName("BtnDumpClose")
        }

        $dgD = $script:DumpMgrControls['GridDumps']
        if ($dgD) {
            $dgD.ItemsSource = $script:DumpMgrCollection
            $dgD.add_SelectionChanged({ &$syncDumpMgrButtons })
        }
        if ($script:DumpMgrControls['BtnDumpRefresh'])  { $script:DumpMgrControls['BtnDumpRefresh'].add_Click({ &$refreshDumpList "" }) }
        if ($script:DumpMgrControls['BtnDumpDownload']) { $script:DumpMgrControls['BtnDumpDownload'].add_Click({ &$startRemoteDumpDownload }) }
        if ($script:DumpMgrControls['BtnDumpCancel'])   { $script:DumpMgrControls['BtnDumpCancel'].add_Click({ &$cancelDumpTransfer "Cancelling download..." }) }
        if ($script:DumpMgrControls['BtnDumpCopyPath']) {
            $script:DumpMgrControls['BtnDumpCopyPath'].add_Click({
                $dg = $script:DumpMgrControls['GridDumps']
                if ($dg -and $dg.SelectedItem -and $dg.SelectedItem.FullPath) {
                    $p = [string]$dg.SelectedItem.FullPath
                    [void](&$copyToClipboardSafe $p "CLIPBOARD" "Copied dump path '$p'.")
                    if ($script:DumpMgrControls['TxtDumpStatus']) { $script:DumpMgrControls['TxtDumpStatus'].Text = "Copied path to clipboard: $p" }
                }
            })
        }
        if ($script:DumpMgrControls['BtnDumpCopyUnc']) {
            $script:DumpMgrControls['BtnDumpCopyUnc'].add_Click({
                $dg = $script:DumpMgrControls['GridDumps']
                if ($dg -and $dg.SelectedItem -and $dg.SelectedItem.FullPath) {
                    $p = [string]$dg.SelectedItem.FullPath
                    $h = [string]$script:DumpMgrState.HostName
                    if ($p -match '^([A-Za-z]):\\(.*)$') {
                        $unc = "\\$h\$($Matches[1])`$\$($Matches[2])"
                        [void](&$copyToClipboardSafe $unc "CLIPBOARD" "Copied Admin UNC path '$unc'.")
                        if ($script:DumpMgrControls['TxtDumpStatus']) { $script:DumpMgrControls['TxtDumpStatus'].Text = "Copied Admin UNC path: $unc" }
                    } else {
                        if ($script:DumpMgrControls['TxtDumpStatus']) { $script:DumpMgrControls['TxtDumpStatus'].Text = "Could not build Admin UNC path for '$p'." }
                    }
                }
            })
        }
        if ($script:DumpMgrControls['BtnDumpDelete']) {
            $script:DumpMgrControls['BtnDumpDelete'].add_Click({
                $dg = $script:DumpMgrControls['GridDumps']
                $sel = if ($dg) { $dg.SelectedItem } else { $null }
                if (-not $sel -or $script:DumpMgrState.IsTransferring) { return }
                $fName = [string]$sel.FileName
                $ans = [System.Windows.MessageBox]::Show(
                    $script:ActiveDumpMgrWin,
                    "Permanently delete memory dump '$fName' ($($sel.SizeFormatted)) on '$($script:DumpMgrState.HostName)'?",
                    "PSRPM - Confirm Delete Dump",
                    [System.Windows.MessageBoxButton]::YesNo,
                    [System.Windows.MessageBoxImage]::Warning,
                    [System.Windows.MessageBoxResult]::No
                )
                if ($ans -ne [System.Windows.MessageBoxResult]::Yes) { return }
                $localJss   = $jssAction
                $localCol   = $script:DumpMgrCollection
                $localCtrls = $script:DumpMgrControls
                $localSyncB = $syncDumpMgrButtons
                $localLog   = $writeAuditLog
                $localFn    = $fName
                & $engineHandle.SendCommand @{
                    CommandType  = "ProcessAction"
                    Action       = "DeleteDump"
                    TargetPid    = 0
                    ExpectedName = ""
                    ServiceName  = ""
                    Priority     = ""
                    HandleId     = $fName
                    DumpType     = "Mini"
                    TabId        = [string]$script:DumpMgrState.TabId
                } ({
                    param($res)
                    if ($res.Success -and $res.PayloadJson) {
                        $p = $localJss.DeserializeObject($res.PayloadJson)
                        if ($p['Success']) {
                            for ($i = $localCol.Count - 1; $i -ge 0; $i--) {
                                if ([string]$localCol[$i].FileName -eq $localFn) { $localCol.RemoveAt($i) }
                            }
                            if ($localCtrls['TxtDumpStatus']) { $localCtrls['TxtDumpStatus'].Text = [string]$p['Message'] }
                            & $localLog "SUCCESS" ([string]$p['Message'])
                        } else {
                            if ($localCtrls['TxtDumpStatus']) { $localCtrls['TxtDumpStatus'].Text = "Delete failed: $($p['Message'])" }
                        }
                    } else {
                        if ($localCtrls['TxtDumpStatus']) { $localCtrls['TxtDumpStatus'].Text = "Delete failed: $($res.Error)" }
                    }
                    & $localSyncB
                }.GetNewClosure())
            })
        }
        if ($script:DumpMgrControls['BtnDumpClose']) {
            $script:DumpMgrControls['BtnDumpClose'].add_Click({
                if ($script:ActiveDumpMgrWin) { $script:ActiveDumpMgrWin.Close() }
            })
        }

        $dumpWin.add_KeyDown({
            param($s, $e)
            if ($e.Key -eq [System.Windows.Input.Key]::Escape) {
                if ($script:DumpMgrState.IsTransferring) {
                    &$cancelDumpTransfer "Cancelling download..."
                } elseif ($script:ActiveDumpMgrWin) {
                    $script:ActiveDumpMgrWin.Close()
                }
                $e.Handled = $true
            }
        })
        $dumpWin.add_Closed({
            if ($script:DumpMgrState.IsTransferring) {
                &$cancelDumpTransfer ""
            }
            for ($i = $script:DumpMgrCollection.Count - 1; $i -ge 0; $i--) { $script:DumpMgrCollection.RemoveAt($i) }
            $script:ActiveDumpMgrWin = $null
            $script:DumpMgrControls.Clear()
        })

        &$registerDialogRenderFlush $dumpWin
        $dumpWin.Show()
        &$refreshDumpList $selectFile
    }
    $script:ActionShowDumpManagerRef = $actionShowDumpManager

    $menuManageDumps = $window.FindName("MenuManageDumps")
    if ($menuManageDumps) { $menuManageDumps.add_Click({ &$actionShowDumpManager "" }) }
    $ctxManageDumps  = $window.FindName("CtxManageDumps")
    if ($ctxManageDumps)  { $ctxManageDumps.add_Click({ &$actionShowDumpManager "" }) }

    $prioControlMap = @{
        MenuPrioIdle   = "Idle"
        MenuPrioBelow  = "BelowNormal"
        MenuPrioNormal = "Normal"
        MenuPrioAbove  = "AboveNormal"
        MenuPrioHigh   = "High"
        CtxPrioIdle    = "Idle"
        CtxPrioBelow   = "BelowNormal"
        CtxPrioNormal  = "Normal"
        CtxPrioAbove   = "AboveNormal"
        CtxPrioHigh    = "High"
    }
    $onPrioClick = {
        param($sender, $e)
        if ($sender -and $sender.Tag) {
            &$invokeProcessAction "SetPriority" $null ([string]$sender.Tag)
        }
    }
    foreach ($entry in $prioControlMap.GetEnumerator()) {
        $prioCtrl = $window.FindName($entry.Key)
        if ($prioCtrl) {
            $prioCtrl.Tag = $entry.Value
            $prioCtrl.add_Click($onPrioClick)
        }
    }

    $actionCopyName = {
        $sel = $gridProcesses.SelectedItem
        if ($sel -and $sel.Name) {
            [void](&$copyToClipboardSafe $sel.Name "CLIPBOARD" "Copied process name '$($sel.Name)' (PID $($sel.PID)).")
        }
    }
    $actionCopyPid = {
        $sel = $gridProcesses.SelectedItem
        if ($sel -and $sel.PID -ge 0) {
            [void](&$copyToClipboardSafe ([string]$sel.PID) "CLIPBOARD" "Copied PID $($sel.PID) for $($sel.Name).")
        }
    }
    $actionCopyCmdLine = {
        $sel = $gridProcesses.SelectedItem
        if ($sel -and $sel.CommandLine) {
            [void](&$copyToClipboardSafe $sel.CommandLine "CLIPBOARD" "Copied command line for $($sel.Name) (PID $($sel.PID)).")
        }
    }
    $actionCopyPath = {
        $sel = $gridProcesses.SelectedItem
        if ($sel -and $sel.Path) {
            [void](&$copyToClipboardSafe $sel.Path "CLIPBOARD" "Copied executable path for $($sel.Name) (PID $($sel.PID)).")
        }
    }

    $actionGoToParent = {
        $sel = $gridProcesses.SelectedItem
        if ($sel -and $sel.ParentPID -gt 0 -and $engineHandle.ProcessMap.ContainsKey($sel.ParentPID)) {
            &$jumpToProcessInMainGrid $sel.ParentPID $false "" $window $false
        }
    }
    $setSubtreeExpanded = {
        param([bool]$expand)
        $rootVm = $gridProcesses.SelectedItem
        if (-not $rootVm -or -not [bool]$stateContainer.IsTreeMode) { return }
        $queue = [System.Collections.Generic.Queue[Object]]::new()
        $visited = [System.Collections.Generic.HashSet[int]]::new()
        $queue.Enqueue($rootVm)
        while ($queue.Count -gt 0) {
            $cur = $queue.Dequeue()
            if ($null -eq $cur -or -not $visited.Add([int]$cur.PID)) { continue }
            if ($cur.HasChildren -or ($cur.Children -and $cur.Children.Count -gt 0)) {
                $cur.IsExpanded = $expand
                $cur.UpdateExpanderGeometry()
                foreach ($ch in $cur.Children) {
                    if ($null -ne $ch) { $queue.Enqueue($ch) }
                }
            }
        }
        if ($engineHandle -and $engineHandle.ProcessMap) {
            $changed = $true
            $guard = 0
            while ($changed -and $guard -lt 20) {
                $changed = $false
                $guard++
                foreach ($vmItem in $engineHandle.ProcessMap.Values) {
                    if ($visited.Contains([int]$vmItem.ParentPID) -and $visited.Add([int]$vmItem.PID)) {
                        $vmItem.IsExpanded = $expand
                        $vmItem.UpdateExpanderGeometry()
                        $changed = $true
                    }
                }
            }
        }
        & $engineHandle.RefreshTree
    }

    $window.FindName("CtxEndProcess").add_Click({ &$invokeProcessAction "KillProcess" $null })
    $window.FindName("CtxEndTree").add_Click({ &$invokeProcessAction "KillTree" $null })
    $window.FindName("CtxSuspend").add_Click({ &$invokeProcessAction "SuspendProcess" $null })
    $window.FindName("CtxResume").add_Click({ &$invokeProcessAction "ResumeProcess" $null })

    # Phase 2 (#7A): CPU Affinity, I/O Priority & Working Set Trim
    $actionOpenAffinityDialog = {
        $selProc = $gridProcesses.SelectedItem
        if (-not $selProc) { return }
        $tPid = [int]$selProc.PID
        if ($tPid -le 4) {
            &$showMsgSafe $window $window "Cannot change CPU affinity for critical system process '$($selProc.Name)' (PID $tPid)." "PSRPM - Protected Process" ([System.Windows.MessageBoxButton]::OK) ([System.Windows.MessageBoxImage]::Warning) | Out-Null
            return
        }

        $cmdGetAff = @{
            CommandType        = "ProcessAction"
            Action             = "GetAffinity"
            TargetPid          = $tPid
            ExpectedName       = [string]$selProc.Name
            ExpectedCreateTime = [long]$selProc.CreateTime
            ServiceName        = ""
            Priority           = ""
        }
        $localJss      = $jssAction
        $localLog      = $writeAuditLog
        $localWin      = $window
        $localMsgSafe  = $showMsgSafe
        $localAffPath  = $affinityXamlPath
        $localIcon     = $appIconFrame
        $localSyncTh   = $syncDialogThemeBrushes
        $localRegDlg   = $registerDialogRenderFlush
        $localInvAct   = $invokeProcessAction
        $localProc     = $selProc

        & $engineHandle.SendCommand $cmdGetAff ({
            param($res)
            if (-not $res -or -not $res.Success -or -not $res.PayloadJson) {
                $eTxt = if ($res -and $res.Error) { [string]$res.Error } else { "Failed to query CPU affinity." }
                &$localLog "WARN" $eTxt
                &$localMsgSafe $localWin $localWin $eTxt "PSRPM - Processor Affinity" ([System.Windows.MessageBoxButton]::OK) ([System.Windows.MessageBoxImage]::Warning) | Out-Null
                return
            }
            $parsed = $localJss.DeserializeObject([string]$res.PayloadJson)
            if (-not $parsed -or -not [bool]$parsed['Success']) {
                $mTxt = if ($parsed -and $parsed['Message']) { [string]$parsed['Message'] } else { "Unable to query CPU affinity." }
                &$localLog "WARN" $mTxt
                &$localMsgSafe $localWin $localWin $mTxt "PSRPM - Processor Affinity" ([System.Windows.MessageBoxButton]::OK) ([System.Windows.MessageBoxImage]::Warning) | Out-Null
                return
            }

            $pMaskLong = [Convert]::ToInt64([string]$parsed['ProcessMaskHex'], 16)
            $sMaskLong = [Convert]::ToInt64([string]$parsed['SystemMaskHex'], 16)
            $isMultiGrp = [bool]$parsed['MultiGroup']
            $procCnt    = [int]$parsed['ProcessorCount']

            $aBytes = [System.IO.File]::ReadAllBytes($localAffPath)
            $msAff  = [System.IO.MemoryStream]::new($aBytes)
            $affWin = [System.Windows.Markup.XamlReader]::Load($msAff)
            $msAff.Close()
            $affWin.Owner = $localWin
            if ($localIcon) { $affWin.Icon = $localIcon }
            &$localSyncTh $affWin

            $affWin.FindName("TxtAffHeader").Text = "Processor Affinity - $($localProc.Name) (PID $($localProc.PID))"
            if ($isMultiGrp) {
                $bdMg = $affWin.FindName("BdAffMultiGroupNotice")
                $txMg = $affWin.FindName("TxtAffMultiGroup")
                if ($txMg) { $txMg.Text = "Host has $procCnt logical processors across multiple Processor Groups. Affinity applies within this process's assigned 64-CPU group." }
                if ($bdMg) { $bdMg.Visibility = [System.Windows.Visibility]::Visible }
            }

            $panelCores = $affWin.FindName("PanelAffCores")
            $txtMaskHex = $affWin.FindName("TxtAffMaskHex")
            $txtSelCnt  = $affWin.FindName("TxtAffSelectedCount")
            $bdErr      = $affWin.FindName("BdAffError")
            $btnOk      = $affWin.FindName("BtnAffOk")
            $btnCancel  = $affWin.FindName("BtnAffCancel")
            $coreBoxes  = [System.Collections.Generic.List[Object]]::new()
            $affState   = @{ Mask = $pMaskLong; Confirmed = $false; Total = 0 }

            $refreshAffState = {
                $m = 0L
                $cnt = 0
                foreach ($cb in $coreBoxes) {
                    if ($cb.IsChecked) {
                        $bitIdx = [int]$cb.Tag
                        $m = $m -bor (1L -shl $bitIdx)
                        $cnt++
                    }
                }
                $affState.Mask = $m
                if ($txtMaskHex) { $txtMaskHex.Text = "Mask: 0x$($m.ToString('X'))" }
                if ($txtSelCnt)  { $txtSelCnt.Text  = "$cnt of $($affState.Total) CPUs selected" }
                $valid = ($cnt -gt 0)
                if ($btnOk) { $btnOk.IsEnabled = $valid }
                if ($bdErr) { $bdErr.Visibility = if ($valid) { [System.Windows.Visibility]::Collapsed } else { [System.Windows.Visibility]::Visible } }
            }

            $maxBits = if ([IntPtr]::Size -eq 8) { 64 } else { 32 }
            for ($ci = 0; $ci -lt $maxBits; $ci++) {
                $bit = 1L -shl $ci
                if (($sMaskLong -band $bit) -eq 0L) { continue }
                $cb = [System.Windows.Controls.CheckBox]::new()
                $cb.Content   = "CPU $ci"
                $cb.Tag       = $ci
                $cb.Margin    = [System.Windows.Thickness]::new(4, 3, 4, 3)
                $cb.IsChecked = (($pMaskLong -band $bit) -ne 0L)
                [System.Windows.Automation.AutomationProperties]::SetName($cb, "CPU $ci")
                $cb.add_Checked($refreshAffState)
                $cb.add_Unchecked($refreshAffState)
                [void]$panelCores.Children.Add($cb)
                $coreBoxes.Add($cb)
            }
            $affState.Total = $coreBoxes.Count
            &$refreshAffState

            $btnAll = $affWin.FindName("BtnAffAll")
            if ($btnAll) { $btnAll.add_Click({ foreach ($cb in $coreBoxes) { $cb.IsChecked = $true }; &$refreshAffState }) }
            $btnH1 = $affWin.FindName("BtnAffFirstHalf")
            if ($btnH1) { $btnH1.add_Click({ $mid = [Math]::Max(1, [int][Math]::Floor($coreBoxes.Count / 2)); for ($i = 0; $i -lt $coreBoxes.Count; $i++) { $coreBoxes[$i].IsChecked = ($i -lt $mid) }; &$refreshAffState }) }
            $btnH2 = $affWin.FindName("BtnAffSecondHalf")
            if ($btnH2) { $btnH2.add_Click({ $mid = [Math]::Max(1, [int][Math]::Floor($coreBoxes.Count / 2)); for ($i = 0; $i -lt $coreBoxes.Count; $i++) { $coreBoxes[$i].IsChecked = ($i -ge $mid) }; &$refreshAffState }) }
            $btnEv = $affWin.FindName("BtnAffEven")
            if ($btnEv) { $btnEv.add_Click({ foreach ($cb in $coreBoxes) { $cb.IsChecked = (([int]$cb.Tag % 2) -eq 0) }; &$refreshAffState }) }
            $btnOd = $affWin.FindName("BtnAffOdd")
            if ($btnOd) { $btnOd.add_Click({ foreach ($cb in $coreBoxes) { $cb.IsChecked = (([int]$cb.Tag % 2) -ne 0) }; &$refreshAffState }) }

            if ($btnOk) {
                $btnOk.add_Click({
                    if ($affState.Mask -ne 0L) {
                        $affState.Confirmed = $true
                        $affWin.DialogResult = $true
                    }
                })
            }
            if ($btnCancel) { $btnCancel.add_Click({ $affWin.DialogResult = $false }) }

            if ($localRegDlg) { &$localRegDlg $affWin }
            [void]$affWin.ShowDialog()

            if ($affState.Confirmed -and $affState.Mask -ne 0L) {
                &$localInvAct "SetAffinity" $localProc "Normal" $null ("0x" + $affState.Mask.ToString("X"))
            }
        }.GetNewClosure())
    }

    $menuResourcesItem    = $window.FindName("MenuResources")
    $menuSetAffinityItem  = $window.FindName("MenuSetAffinity")
    $menuSetIoPrioItem    = $window.FindName("MenuSetIoPriority")
    $menuTrimWsItem       = $window.FindName("MenuTrimWorkingSet")
    $ctxResourcesItem     = $window.FindName("CtxResources")
    $ctxSetAffinityItem   = $window.FindName("CtxSetAffinity")
    $ctxSetIoPrioItem     = $window.FindName("CtxSetIoPriority")
    $ctxTrimWsItem        = $window.FindName("CtxTrimWorkingSet")

    if ($menuSetAffinityItem) { $menuSetAffinityItem.add_Click($actionOpenAffinityDialog) }
    if ($ctxSetAffinityItem)  { $ctxSetAffinityItem.add_Click($actionOpenAffinityDialog) }
    foreach ($ioPair in @(
        @{ Ctrl = "MenuIoPrioNormal";  Val = "Normal"  }
        @{ Ctrl = "MenuIoPrioLow";     Val = "Low"     }
        @{ Ctrl = "MenuIoPrioVeryLow"; Val = "VeryLow" }
        @{ Ctrl = "CtxIoPrioNormal";   Val = "Normal"  }
        @{ Ctrl = "CtxIoPrioLow";      Val = "Low"     }
        @{ Ctrl = "CtxIoPrioVeryLow";  Val = "VeryLow" }
    )) {
        $miIo = $window.FindName($ioPair.Ctrl)
        if ($miIo) {
            $localIoVal = $ioPair.Val
            $localInvIo = $invokeProcessAction
            $miIo.add_Click({ & $localInvIo "SetIoPriority" $null $localIoVal }.GetNewClosure())
        }
    }
    if ($menuTrimWsItem) { $menuTrimWsItem.add_Click({ &$invokeProcessAction "EmptyWorkingSet" $null }) }
    if ($ctxTrimWsItem)  { $ctxTrimWsItem.add_Click({ &$invokeProcessAction "EmptyWorkingSet" $null }) }
    $menuGoToParentItem = $window.FindName("MenuGoToParent")
    if ($menuGoToParentItem) { $menuGoToParentItem.add_Click($actionGoToParent) }
    $ctxGoToParentItem = $window.FindName("CtxGoToParent")
    if ($ctxGoToParentItem) { $ctxGoToParentItem.add_Click($actionGoToParent) }
    $ctxExpandSubtreeItem = $window.FindName("CtxExpandSubtree")
    if ($ctxExpandSubtreeItem) { $ctxExpandSubtreeItem.add_Click({ &$setSubtreeExpanded $true }) }
    $ctxCollapseSubtreeItem = $window.FindName("CtxCollapseSubtree")
    if ($ctxCollapseSubtreeItem) { $ctxCollapseSubtreeItem.add_Click({ &$setSubtreeExpanded $false }) }
    $ctxCopyNameItem = $window.FindName("CtxCopyName")
    if ($ctxCopyNameItem) { $ctxCopyNameItem.add_Click($actionCopyName) }
    $ctxCopyPidItem = $window.FindName("CtxCopyPid")
    if ($ctxCopyPidItem) { $ctxCopyPidItem.add_Click($actionCopyPid) }
    $window.FindName("CtxCopyCmdLine").add_Click($actionCopyCmdLine)
    $window.FindName("CtxCopyPath").add_Click($actionCopyPath)
    $menuCopyNameItem = $window.FindName("MenuCopyName")
    if ($menuCopyNameItem) { $menuCopyNameItem.add_Click($actionCopyName) }
    $menuCopyPidItem = $window.FindName("MenuCopyPid")
    if ($menuCopyPidItem) { $menuCopyPidItem.add_Click($actionCopyPid) }
    $menuCopyCmdItem = $window.FindName("MenuCopyCmdLine")
    if ($menuCopyCmdItem) { $menuCopyCmdItem.add_Click($actionCopyCmdLine) }
    $menuCopyPathItem = $window.FindName("MenuCopyPath")
    if ($menuCopyPathItem) { $menuCopyPathItem.add_Click($actionCopyPath) }

    $menuProcessItem     = $window.FindName("MenuProcess")
    $menuPropsItem       = $window.FindName("MenuProperties")
    $menuSuspendItem     = $window.FindName("MenuSuspend")
    $menuResumeItem      = $window.FindName("MenuResume")
    $menuSetPrioItem     = $window.FindName("MenuSetPriority")
    $menuKillItem        = $window.FindName("MenuEndProcess")
    $menuKillTreeItem    = $window.FindName("MenuEndProcessTree")
    $menuCreateDumpItem  = $window.FindName("MenuCreateDump")
    $menuCopySubItem     = $window.FindName("MenuCopySubmenu")
    $ctxPropsItem        = $window.FindName("CtxProperties")
    $ctxSuspendItem      = $window.FindName("CtxSuspend")
    $ctxResumeItem       = $window.FindName("CtxResume")
    $ctxSetPrioItem      = $window.FindName("CtxSetPriority")
    $ctxKillItem         = $window.FindName("CtxEndProcess")
    $ctxKillTreeItem     = $window.FindName("CtxEndTree")
    $ctxCreateDumpItem   = $window.FindName("CtxCreateDump")
    $ctxFilterSubItem    = $window.FindName("CtxFilterSubmenu")
    $ctxFilterUserItem   = $window.FindName("CtxFilterUser")
    $ctxFilterSessItem   = $window.FindName("CtxFilterSession")
    $ctxFilterExclItem   = $window.FindName("CtxFilterExclude")
    $applyQuickProcFilter = {
        param([string]$token, [bool]$appendMode = $false)
        if (-not $txtSearch -or [string]::IsNullOrWhiteSpace($token)) { return }
        $curTxt = ([string]$txtSearch.Text).Trim()
        $nextTxt = if ($appendMode -and $curTxt.Length -gt 0) {
            if ($curTxt.IndexOf($token, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { $curTxt } else { "$curTxt $token" }
        } else {
            $token
        }
        $txtSearch.Text = $nextTxt
        $stateContainer.FilterText = $nextTxt
        if ($engineHandle -and $engineHandle.RefreshTree) { & $engineHandle.RefreshTree }
    }
    if ($ctxFilterUserItem) {
        $ctxFilterUserItem.add_Click({
            $p = $gridProcesses.SelectedItem
            if (-not $p -or [string]::IsNullOrWhiteSpace([string]$p.User)) { return }
            $uRaw = [string]$p.User
            $uTok = if ($uRaw.Contains('\')) { $uRaw.Substring($uRaw.LastIndexOf('\') + 1) } else { $uRaw }
            $uTok = ($uTok -replace '\s+', '')
            if (-not [string]::IsNullOrWhiteSpace($uTok)) {
                &$applyQuickProcFilter "user:$uTok" $false
            }
        })
    }
    if ($ctxFilterSessItem) {
        $ctxFilterSessItem.add_Click({
            $p = $gridProcesses.SelectedItem
            if (-not $p) { return }
            &$applyQuickProcFilter "session:$($p.SessionId)" $false
        })
    }
    if ($ctxFilterExclItem) {
        $ctxFilterExclItem.add_Click({
            $p = $gridProcesses.SelectedItem
            if (-not $p -or [string]::IsNullOrWhiteSpace([string]$p.Name)) { return }
            $nTok = ([string]$p.Name -replace '\s+', '')
            if (-not [string]::IsNullOrWhiteSpace($nTok)) {
                &$applyQuickProcFilter "!$nTok" $true
            }
        })
    }

    $ctxCopySubItem      = $window.FindName("CtxCopySubmenu")
    $ctxCopyCmdItem      = $window.FindName("CtxCopyCmdLine")
    $ctxCopyPathItem     = $window.FindName("CtxCopyPath")

    $updateProcessMenuState = {
        $onProcessesTab = (-not $mainTabs -or $mainTabs.SelectedIndex -eq 0)
        $rawSelCount    = if ($gridProcesses.SelectedItems) { $gridProcesses.SelectedItems.Count } elseif ($gridProcesses.SelectedItem) { 1 } else { 0 }
        $selCount       = if ($onProcessesTab) { $rawSelCount } else { 0 }
        $hasSelection   = ($selCount -gt 0)
        $isMulti        = ($selCount -gt 1)
        $singleEnabled  = ($selCount -eq 1)
        $selProc        = if ($singleEnabled) { $gridProcesses.SelectedItem } else { $null }
        $hasLiveParent  = ($singleEnabled -and $null -ne $selProc -and $selProc.ParentPID -gt 0 -and $engineHandle.ProcessMap.ContainsKey($selProc.ParentPID))
        $hasCmdText     = ($singleEnabled -and $null -ne $selProc -and -not [string]::IsNullOrWhiteSpace([string]$selProc.CommandLine))
        $hasPathText    = ($singleEnabled -and $null -ne $selProc -and -not [string]::IsNullOrWhiteSpace([string]$selProc.Path))
        $canSubtree     = ($singleEnabled -and [bool]$stateContainer.IsTreeMode -and $null -ne $selProc -and ($selProc.HasChildren -or ($selProc.Children -and $selProc.Children.Count -gt 0)))

        if ($menuPropsItem)      { $menuPropsItem.IsEnabled      = $singleEnabled }
        if ($menuGoToParentItem) { $menuGoToParentItem.IsEnabled = $hasLiveParent }
        if ($menuSuspendItem)    { $menuSuspendItem.IsEnabled    = $hasSelection }
        if ($menuResumeItem)     { $menuResumeItem.IsEnabled     = $hasSelection }
        if ($menuSetPrioItem)    { $menuSetPrioItem.IsEnabled    = $hasSelection }
        if ($menuResourcesItem)  { $menuResourcesItem.IsEnabled  = $hasSelection }
        if ($menuSetAffinityItem){ $menuSetAffinityItem.IsEnabled= $singleEnabled }
        if ($menuSetIoPrioItem)  { $menuSetIoPrioItem.IsEnabled  = $hasSelection }
        if ($menuTrimWsItem)     { $menuTrimWsItem.IsEnabled     = $hasSelection }
        if ($menuKillItem)       { $menuKillItem.IsEnabled       = $hasSelection }
        if ($menuKillTreeItem)   { $menuKillTreeItem.IsEnabled   = $hasSelection }
        if ($menuCreateDumpItem) { $menuCreateDumpItem.IsEnabled = $true }
        if ($menuCreateMini)     { $menuCreateMini.IsEnabled     = $singleEnabled }
        if ($menuCreateFull)     { $menuCreateFull.IsEnabled     = $singleEnabled }
        if ($menuCopySubItem)    { $menuCopySubItem.IsEnabled    = $singleEnabled }
        if ($menuCopyNameItem)   { $menuCopyNameItem.IsEnabled   = $singleEnabled }
        if ($menuCopyPidItem)    { $menuCopyPidItem.IsEnabled    = $singleEnabled }
        if ($menuCopyCmdItem)    { $menuCopyCmdItem.IsEnabled    = $hasCmdText }
        if ($menuCopyPathItem)   { $menuCopyPathItem.IsEnabled   = $hasPathText }

        if ($ctxPropsItem)           { $ctxPropsItem.IsEnabled           = $singleEnabled }
        if ($ctxGoToParentItem)      { $ctxGoToParentItem.IsEnabled      = $hasLiveParent }
        if ($ctxExpandSubtreeItem)   { $ctxExpandSubtreeItem.IsEnabled   = $canSubtree }
        if ($ctxCollapseSubtreeItem) { $ctxCollapseSubtreeItem.IsEnabled = $canSubtree }
        if ($ctxSuspendItem)         { $ctxSuspendItem.IsEnabled         = $hasSelection }
        if ($ctxResumeItem)          { $ctxResumeItem.IsEnabled          = $hasSelection }
        if ($ctxSetPrioItem)         { $ctxSetPrioItem.IsEnabled         = $hasSelection }
        if ($ctxResourcesItem)       { $ctxResourcesItem.IsEnabled       = $hasSelection }
        if ($ctxSetAffinityItem)     { $ctxSetAffinityItem.IsEnabled     = $singleEnabled }
        if ($ctxSetIoPrioItem)       { $ctxSetIoPrioItem.IsEnabled       = $hasSelection }
        if ($ctxTrimWsItem)          { $ctxTrimWsItem.IsEnabled          = $hasSelection }
        if ($ctxKillItem)            { $ctxKillItem.IsEnabled            = $hasSelection }
        if ($ctxKillTreeItem)        { $ctxKillTreeItem.IsEnabled        = $hasSelection }
        if ($ctxCreateDumpItem)      { $ctxCreateDumpItem.IsEnabled      = $true }
        if ($ctxCreateMini)          { $ctxCreateMini.IsEnabled          = $singleEnabled }
        if ($ctxCreateFull)          { $ctxCreateFull.IsEnabled          = $singleEnabled }
        if ($ctxFilterSubItem)       { $ctxFilterSubItem.IsEnabled       = $singleEnabled }
        if ($singleEnabled -and $null -ne $selProc) {
            $hasUserTok = -not [string]::IsNullOrWhiteSpace([string]$selProc.User)
            $shortU = if ($hasUserTok) {
                $uTmp = [string]$selProc.User
                if ($uTmp.Contains('\')) { $uTmp.Substring($uTmp.LastIndexOf('\') + 1) } else { $uTmp }
            } else { "" }
            if ($ctxFilterUserItem) {
                $ctxFilterUserItem.IsEnabled = $hasUserTok
                $ctxFilterUserItem.Header    = if ($hasUserTok) { "Filter to _User '$shortU'" } else { "Filter to _User" }
            }
            if ($ctxFilterSessItem) {
                $ctxFilterSessItem.IsEnabled = $true
                $ctxFilterSessItem.Header    = "Filter to _Session $($selProc.SessionId)"
            }
            if ($ctxFilterExclItem) {
                $ctxFilterExclItem.IsEnabled = (-not [string]::IsNullOrWhiteSpace([string]$selProc.Name))
                $ctxFilterExclItem.Header    = "E_xclude '$($selProc.Name)'"
            }
        }
        if ($ctxCopySubItem)         { $ctxCopySubItem.IsEnabled         = $singleEnabled }
        if ($ctxCopyNameItem)        { $ctxCopyNameItem.IsEnabled        = $singleEnabled }
        if ($ctxCopyPidItem)         { $ctxCopyPidItem.IsEnabled         = $singleEnabled }
        if ($ctxCopyCmdItem)         { $ctxCopyCmdItem.IsEnabled         = $hasCmdText }
        if ($ctxCopyPathItem)        { $ctxCopyPathItem.IsEnabled        = $hasPathText }

        if ($btnToolbarProps -and $btnToolbarProps.IsEnabled -ne $singleEnabled) { $btnToolbarProps.IsEnabled = $singleEnabled }
        if ($btnKillProcess -and $btnKillProcess.IsEnabled -ne $hasSelection)   { $btnKillProcess.IsEnabled  = $hasSelection }
        if ($btnKillTree -and $btnKillTree.IsEnabled -ne $hasSelection)         { $btnKillTree.IsEnabled     = $hasSelection }

        if ($isMulti) {
            if ($menuKillItem)     { $menuKillItem.Header     = "_Kill $selCount Processes" }
            if ($menuKillTreeItem) { $menuKillTreeItem.Header = "Kill $selCount Process _Trees" }
            if ($menuSuspendItem)  { $menuSuspendItem.Header  = "_Suspend $selCount Processes" }
            if ($menuResumeItem)   { $menuResumeItem.Header   = "R_esume $selCount Processes" }
            if ($ctxKillItem)      { $ctxKillItem.Header      = "_Kill $selCount Processes" }
            if ($ctxKillTreeItem)  { $ctxKillTreeItem.Header  = "Kill $selCount Process _Trees" }
            if ($ctxSuspendItem)   { $ctxSuspendItem.Header   = "_Suspend $selCount Processes" }
            if ($ctxResumeItem)    { $ctxResumeItem.Header    = "R_esume $selCount Processes" }
        } else {
            if ($menuKillItem)     { $menuKillItem.Header     = "_Kill Process" }
            if ($menuKillTreeItem) { $menuKillTreeItem.Header = "Kill Process _Tree" }
            if ($menuSuspendItem)  { $menuSuspendItem.Header  = "_Suspend Process" }
            if ($menuResumeItem)   { $menuResumeItem.Header   = "R_esume Process" }
            if ($ctxKillItem)      { $ctxKillItem.Header      = "_Kill Process" }
            if ($ctxKillTreeItem)  { $ctxKillTreeItem.Header  = "Kill Process _Tree" }
            if ($ctxSuspendItem)   { $ctxSuspendItem.Header   = "_Suspend Process" }
            if ($ctxResumeItem)    { $ctxResumeItem.Header    = "R_esume Process" }
        }
    }

    if ($gridProcesses.ContextMenu) { $gridProcesses.ContextMenu.add_Opened($updateProcessMenuState) }
    if ($menuProcessItem)           { $menuProcessItem.add_SubmenuOpened($updateProcessMenuState) }
    if ($gridProcesses)             { $gridProcesses.add_SelectionChanged({ &$updateProcessMenuState }) }
    &$updateProcessMenuState

    # Wire Service Toolbar & ContextMenu Actions
    $invokeServiceAction = {
        param([string]$svcOp, [Object]$targetSvc = $null, [scriptblock]$onComplete = $null)
        $selSvc = if ($targetSvc) { $targetSvc } else { $gridServices.SelectedItem }
        if (-not $selSvc) { return }
        $sName = [string]$selSvc.Name
        &$writeAuditLog "SERVICE" "Requesting '$svcOp' on service '$sName'..."

        $cmdPayload = @{
            CommandType  = "ProcessAction"
            Action       = "ControlService"
            TargetPid    = 0
            ExpectedName = $svcOp
            ServiceName  = $sName
            Priority     = ""
        }
        $localJss    = $jssAction
        $localLog    = $writeAuditLog
        $localState  = $stateContainer
        $localEngine = $engineHandle
        $localSvcOp  = $svcOp
        $localSName  = $sName
        $localCb     = $onComplete

        & $engineHandle.SendCommand $cmdPayload ({
            param($res)
            if ($localEngine -and $localEngine.RequestFullSync) {
                & $localEngine.RequestFullSync
            } else {
                $localState.ForceFullSync = $true
                [void]$localState.WakeEvent.Set()
            }
            $svcSuccess = $false
            if ($res.Success -and $res.PayloadJson) {
                $parsed = $localJss.DeserializeObject($res.PayloadJson)
                if ($parsed -and $parsed['Success']) {
                    $svcSuccess = $true
                    &$localLog "SERVICE" "$($parsed['Message']) ($($res.ElapsedMs)ms)"
                } else {
                    $errMsg = if ($parsed -and $parsed['Message']) { [string]$parsed['Message'] } else { "Unknown service control failure." }
                    &$localLog "WARN" "$errMsg ($($res.ElapsedMs)ms)"
                }
            } else {
                &$localLog "ERROR" "Service action '$localSvcOp' on '$localSName' failed: $($res.Error)"
            }
            if ($localCb) {
                try {
                    &$localCb $res $svcSuccess
                } catch {
                    try { &$localLog "WARN" "Service UI callback failed: $($_.Exception.Message)" } catch {}
                }
            }
        }.GetNewClosure())
    }

    $invokeServiceConfig = {
        param([string]$startMode, [Object]$targetSvc = $null, [scriptblock]$onComplete = $null)
        $selSvc = if ($targetSvc) { $targetSvc } else { $gridServices.SelectedItem }
        if (-not $selSvc) { return }
        $sName = [string]$selSvc.Name
        &$writeAuditLog "SERVICE" "Setting startup type of '$sName' to '$startMode'..."

        $cmdPayload = @{
            CommandType  = "ProcessAction"
            Action       = "SetServiceConfig"
            TargetPid    = 0
            ExpectedName = ""
            ServiceName  = $sName
            Priority     = $startMode
        }
        $localJss    = $jssAction
        $localLog    = $writeAuditLog
        $localState  = $stateContainer
        $localEngine = $engineHandle
        $localCb     = $onComplete
        $localWin    = $window
        $localMsg    = $showMsgSafe

        & $engineHandle.SendCommand $cmdPayload ({
            param($res)
            if ($localEngine -and $localEngine.RequestFullSync) {
                & $localEngine.RequestFullSync
            } else {
                $localState.ForceFullSync = $true
                [void]$localState.WakeEvent.Set()
            }
            $ok = $false
            $msgOut = ""
            if ($res -and $res.Success -and $res.PayloadJson) {
                $parsed = $localJss.DeserializeObject([string]$res.PayloadJson)
                if ($parsed -and $parsed['Success']) {
                    $ok = $true
                    $msgOut = [string]$parsed['Message']
                    &$localLog "SERVICE" "$msgOut ($($res.ElapsedMs)ms)"
                } else {
                    $msgOut = if ($parsed -and $parsed['Message']) { [string]$parsed['Message'] } else { "Failed to update service startup type." }
                    &$localLog "WARN" "$msgOut ($($res.ElapsedMs)ms)"
                    if (-not $localCb) {
                        &$localMsg $localWin $localWin $msgOut "PSRPM - Service Configuration" ([System.Windows.MessageBoxButton]::OK) ([System.Windows.MessageBoxImage]::Warning) | Out-Null
                    }
                }
            } else {
                $msgOut = if ($res -and $res.Error) { [string]$res.Error } else { "Service configuration request failed." }
                &$localLog "ERROR" $msgOut
                if (-not $localCb) {
                    &$localMsg $localWin $localWin $msgOut "PSRPM - Service Configuration" ([System.Windows.MessageBoxButton]::OK) ([System.Windows.MessageBoxImage]::Error) | Out-Null
                }
            }
            if ($localCb) { try { &$localCb $ok $msgOut } catch {} }
        }.GetNewClosure())
    }

    $invokeServiceRecovery = {
        param([Object]$targetSvc, [int]$resetDays, [int]$delayMin, [int]$a1, [int]$a2, [int]$a3, [scriptblock]$onComplete = $null)
        if (-not $targetSvc) { return }
        $sName = [string]$targetSvc.Name
        $spec  = "$resetDays|$delayMin|$a1|$a2|$a3"
        &$writeAuditLog "SERVICE" "Updating failure recovery actions for '$sName' ($spec)..."

        $cmdPayload = @{
            CommandType  = "ProcessAction"
            Action       = "SetServiceRecovery"
            TargetPid    = 0
            ExpectedName = ""
            ServiceName  = $sName
            Priority     = ""
            HandleId     = $spec
        }
        $localJss = $jssAction
        $localLog = $writeAuditLog
        $localCb  = $onComplete

        & $engineHandle.SendCommand $cmdPayload ({
            param($res)
            $ok = $false
            $msgOut = ""
            if ($res -and $res.Success -and $res.PayloadJson) {
                $parsed = $localJss.DeserializeObject([string]$res.PayloadJson)
                if ($parsed -and $parsed['Success']) {
                    $ok = $true
                    $msgOut = [string]$parsed['Message']
                    &$localLog "SERVICE" "$msgOut ($($res.ElapsedMs)ms)"
                } else {
                    $msgOut = if ($parsed -and $parsed['Message']) { [string]$parsed['Message'] } else { "Failed to update service recovery actions." }
                    &$localLog "WARN" "$msgOut ($($res.ElapsedMs)ms)"
                }
            } else {
                $msgOut = if ($res -and $res.Error) { [string]$res.Error } else { "Service recovery request failed." }
                &$localLog "ERROR" $msgOut
            }
            if ($localCb) { try { &$localCb $ok $msgOut } catch {} }
        }.GetNewClosure())
    }

    $actionKillHungService = {
        $selSvc = $gridServices.SelectedItem
        if (-not $selSvc) { return }
        $svcPid = [int]$selSvc.PID
        if ($svcPid -le 4) {
            &$showMsgSafe $window $window "Service '$($selSvc.Name)' does not have a terminable host process (PID: $svcPid)." "PSRPM - Kill Hung Service" ([System.Windows.MessageBoxButton]::OK) ([System.Windows.MessageBoxImage]::Warning) | Out-Null
            return
        }
        $hostProc = if ($engineHandle -and $engineHandle.ProcessMap -and $engineHandle.ProcessMap.ContainsKey($svcPid)) { $engineHandle.ProcessMap[$svcPid] } else { $null }
        $hostName = if ($hostProc) { [string]$hostProc.Name } else { "PID $svcPid" }
        $hostCt   = if ($hostProc) { [long]$hostProc.CreateTime } else { 0L }

        # Blast-radius check: find all other non-stopped services sharing this PID
        $coHosted = [System.Collections.Generic.List[string]]::new()
        if ($engineHandle -and $engineHandle.ServicesMap) {
            foreach ($sObj in $engineHandle.ServicesMap.Values) {
                if ([int]$sObj.PID -eq $svcPid -and $sObj.Name -ne $selSvc.Name -and $sObj.Status -ne "Stopped") {
                    $coHosted.Add("$($sObj.Name) ($($sObj.DisplayName))")
                }
            }
        }
        $blastWarn = if ($coHosted.Count -gt 0) {
            "`n`nWARNING - SHARED HOST PROCESS ($hostName, PID $svcPid):`nTerminating this PID will ALSO kill $($coHosted.Count) co-hosted service(s):`n- " + (($coHosted | Select-Object -First 12) -join "`n- ") + $(if ($coHosted.Count -gt 12) { "`n- ... and $($coHosted.Count - 12) more" } else { "" })
        } else {
            "`n`nNo other active services share PID $svcPid."
        }
        $confirmRes = [System.Windows.MessageBox]::Show(
            $window,
            "Force-terminate host process '$hostName' (PID $svcPid) for service '$($selSvc.Name)' ($($selSvc.Status))?$blastWarn`n`nProceed with termination?",
            "PSRPM - Confirm Kill Hung Service Process",
            [System.Windows.MessageBoxButton]::YesNo,
            [System.Windows.MessageBoxImage]::Warning,
            [System.Windows.MessageBoxResult]::No
        )
        if ($confirmRes -ne [System.Windows.MessageBoxResult]::Yes) { return }

        &$writeAuditLog "SERVICE" "Requesting KillHungService on '$($selSvc.Name)' (Host: $hostName, PID: $svcPid)..."
        $cmdKillSvc = @{
            CommandType        = "ProcessAction"
            Action             = "KillHungService"
            TargetPid          = $svcPid
            ExpectedName       = if ($hostProc) { [string]$hostProc.Name } else { "" }
            ExpectedCreateTime = $hostCt
            ServiceName        = [string]$selSvc.Name
            Priority           = ""
        }
        $localJss    = $jssAction
        $localLog    = $writeAuditLog
        $localEngine = $engineHandle
        $localState  = $stateContainer
        $localWin    = $window
        $localMsg    = $showMsgSafe
        & $engineHandle.SendCommand $cmdKillSvc ({
            param($res)
            if ($localEngine -and $localEngine.RequestFullSync) { & $localEngine.RequestFullSync } else { $localState.ForceFullSync = $true; [void]$localState.WakeEvent.Set() }
            if ($res -and $res.Success -and $res.PayloadJson) {
                $parsed = $localJss.DeserializeObject([string]$res.PayloadJson)
                if ($parsed -and $parsed['Success']) {
                    &$localLog "SUCCESS" "$($parsed['Message']) ($($res.ElapsedMs)ms)"
                } else {
                    $m = if ($parsed -and $parsed['Message']) { [string]$parsed['Message'] } else { "Failed to terminate hung service host." }
                    &$localLog "WARN" "$m ($($res.ElapsedMs)ms)"
                    &$localMsg $localWin $localWin $m "PSRPM - Kill Hung Service" ([System.Windows.MessageBoxButton]::OK) ([System.Windows.MessageBoxImage]::Warning) | Out-Null
                }
            } else {
                $e = if ($res -and $res.Error) { [string]$res.Error } else { "KillHungService request failed." }
                &$localLog "ERROR" $e
                &$localMsg $localWin $localWin $e "PSRPM - Kill Hung Service" ([System.Windows.MessageBoxButton]::OK) ([System.Windows.MessageBoxImage]::Error) | Out-Null
            }
        }.GetNewClosure())
    }

    $btnSvcStart            = $window.FindName("BtnSvcStart")
    $btnSvcStop             = $window.FindName("BtnSvcStop")
    $btnSvcRestart          = $window.FindName("BtnSvcRestart")
    $btnSvcProperties       = $window.FindName("BtnSvcProperties")
    $btnSvcGoToProcess      = $window.FindName("BtnSvcGoToProcess")
    $txtSvcSummary          = $window.FindName("TxtSvcSummary")
    $txtSearchServices      = $window.FindName("TxtSearchServices")
    $btnClearSearchServices = $window.FindName("BtnClearSearchServices")

    $ctxStartService        = $window.FindName("CtxStartService")
    $ctxStopService         = $window.FindName("CtxStopService")
    $ctxRestartService      = $window.FindName("CtxRestartService")
    $ctxSvcStartupSubmenu   = $window.FindName("CtxSvcStartupSubmenu")
    $ctxSvcStartAuto        = $window.FindName("CtxSvcStartAuto")
    $ctxSvcStartDelayed     = $window.FindName("CtxSvcStartDelayed")
    $ctxSvcStartManual      = $window.FindName("CtxSvcStartManual")
    $ctxSvcStartDisabled    = $window.FindName("CtxSvcStartDisabled")
    $ctxSvcKillHung         = $window.FindName("CtxSvcKillHung")
    $ctxServiceProperties   = $window.FindName("CtxServiceProperties")
    $ctxGoToServiceProcess  = $window.FindName("CtxGoToServiceProcess")
    $ctxCopyServiceName    = $window.FindName("CtxCopyServiceName")

    $updateSvcToolbarButtons = {
        $sel = $gridServices.SelectedItem
        if ($sel) {
            $isRun = ($sel.Status -eq "Running")
            $isPaused = ($sel.Status -eq "Paused")
            $canStart = (-not $isRun)
            $canStop = ($isRun -or $isPaused)
            $canRestart = ($isRun -or $isPaused)
            $hasPid = ($sel.PID -gt 0)
            $canKillHung = ($sel.PID -gt 4)

            if ($btnSvcStart)       { $btnSvcStart.IsEnabled = $canStart }
            if ($btnSvcStop)        { $btnSvcStop.IsEnabled = $canStop }
            if ($btnSvcRestart)     { $btnSvcRestart.IsEnabled = $canRestart }
            if ($btnSvcProperties)  { $btnSvcProperties.IsEnabled = $true }
            if ($btnSvcGoToProcess) { $btnSvcGoToProcess.IsEnabled = $hasPid }

            if ($ctxStartService)       { $ctxStartService.IsEnabled = $canStart }
            if ($ctxStopService)        { $ctxStopService.IsEnabled = $canStop }
            if ($ctxRestartService)     { $ctxRestartService.IsEnabled = $canRestart }
            if ($ctxSvcStartupSubmenu)  { $ctxSvcStartupSubmenu.IsEnabled = ($sel.StartType -notin @("Boot", "System")) }
            if ($ctxSvcKillHung)        { $ctxSvcKillHung.IsEnabled = $canKillHung }
            if ($ctxServiceProperties)  { $ctxServiceProperties.IsEnabled = $true }
            if ($ctxGoToServiceProcess) { $ctxGoToServiceProcess.IsEnabled = $hasPid }
            if ($ctxCopyServiceName)    { $ctxCopyServiceName.IsEnabled = $true }
        } else {
            if ($btnSvcStart)       { $btnSvcStart.IsEnabled = $false }
            if ($btnSvcStop)        { $btnSvcStop.IsEnabled = $false }
            if ($btnSvcRestart)     { $btnSvcRestart.IsEnabled = $false }
            if ($btnSvcProperties)  { $btnSvcProperties.IsEnabled = $false }
            if ($btnSvcGoToProcess) { $btnSvcGoToProcess.IsEnabled = $false }

            if ($ctxStartService)       { $ctxStartService.IsEnabled = $false }
            if ($ctxStopService)        { $ctxStopService.IsEnabled = $false }
            if ($ctxRestartService)     { $ctxRestartService.IsEnabled = $false }
            if ($ctxSvcStartupSubmenu)  { $ctxSvcStartupSubmenu.IsEnabled = $false }
            if ($ctxSvcKillHung)        { $ctxSvcKillHung.IsEnabled = $false }
            if ($ctxServiceProperties)  { $ctxServiceProperties.IsEnabled = $false }
            if ($ctxGoToServiceProcess) { $ctxGoToServiceProcess.IsEnabled = $false }
            if ($ctxCopyServiceName)    { $ctxCopyServiceName.IsEnabled = $false }
        }
    }
    $gridServices.add_SelectionChanged({ &$updateSvcToolbarButtons })
    &$updateSvcToolbarButtons

    $actionGoToServiceProcess = {
        $selSvc = $gridServices.SelectedItem
        if ($selSvc -and $selSvc.PID -gt 0) {
            &$jumpToProcessInMainGrid ([int]$selSvc.PID) $false ([string]$selSvc.DisplayName) $window $false
        }
    }

    $registerDialogRenderFlush = {
        param([System.Windows.Window]$dlg)
        if (-not $dlg) { return }
        &$registerChildWindow $dlg
        &$attachRenderResizeNudge $dlg
    }

    $actionShowServiceProperties = {
        $selSvc = $gridServices.SelectedItem
        if (-not $selSvc) { return }

        $sBytes = [System.IO.File]::ReadAllBytes($svcDetailXamlPath)
        $msSvc = [System.IO.MemoryStream]::new($sBytes)
        $svcWin = [System.Windows.Markup.XamlReader]::Load($msSvc)
        $msSvc.Close()
        $svcWin.Owner = $window
        if ($appIconFrame) { $svcWin.Icon = $appIconFrame }
        &$syncDialogThemeBrushes $svcWin

        $svcWin.Title = "$($selSvc.DisplayName) ($($selSvc.Name)) Details & Dependencies [$($stateContainer.TargetDisplayName)]"

        $svcWin.FindName("TxtDlgDisplayName").Text = $selSvc.DisplayName
        $svcWin.FindName("TxtDlgServiceName").Text = $selSvc.Name
        $svcWin.FindName("TxtDlgPid").Text = if ($selSvc.PID -gt 0) { [string]$selSvc.PID } else { "None" }

        $getSvcBadgeKey = {
            param([string]$st)
            if ($st -eq "Running") { return "BrushSvcRunningBg" }
            if ($st -eq "Paused" -or ($st -and $st.EndsWith("..."))) { return "BrushSvcPausedBg" }
            return "BrushSvcStoppedBg"
        }

        $badgeStatus = $svcWin.FindName("BadgeDlgStatus")
        $txtStatus   = $svcWin.FindName("TxtDlgStatus")
        $txtStatus.Text = $selSvc.Status.ToUpper()
        if ($badgeStatus) {
            $badgeStatus.SetResourceReference([System.Windows.Controls.Border]::BackgroundProperty, (&$getSvcBadgeKey ([string]$selSvc.Status)))
        }

        $txtDesc = $svcWin.FindName("TxtDlgDescription")
        if ($txtDesc) {
            $txtDesc.Text = if ($selSvc.Description) { $selSvc.Description } else { "No description available for this service." }
        }
        $txtPath = $svcWin.FindName("TxtDlgPath")
        if ($txtPath) {
            $txtPath.Text = if ($selSvc.BinaryPath) { $selSvc.BinaryPath } else { "N/A" }
        }
        $txtStartup = $svcWin.FindName("TxtDlgStartup")
        if ($txtStartup) {
            $txtStartup.Text = $selSvc.StartType
        }
        $cmbStartup      = $svcWin.FindName("CmbDlgStartup")
        $btnApplyStartup = $svcWin.FindName("BtnDlgApplyStartup")
        $svcDlgCfgState  = @{ OrigStart = [string]$selSvc.StartType; RecLoaded = $false; RecLoading = $false }
        if ($cmbStartup) {
            $normStart = switch ([string]$selSvc.StartType) {
                "Auto"           { "Auto" }
                "Automatic"      { "Auto" }
                "Auto (Delayed)" { "Auto (Delayed)" }
                "Manual"         { "Manual" }
                "Disabled"       { "Disabled" }
                default          { "" }
            }
            if ($normStart) {
                for ($ci = 0; $ci -lt $cmbStartup.Items.Count; $ci++) {
                    if ([string]$cmbStartup.Items[$ci].Content -eq $normStart) {
                        $cmbStartup.SelectedIndex = $ci
                        break
                    }
                }
            } else {
                $cmbStartup.IsEnabled = $false
            }
            $cmbStartup.add_SelectionChanged({
                $selItem = $cmbStartup.SelectedItem
                $picked  = if ($selItem) { [string]$selItem.Content } else { "" }
                if ($btnApplyStartup) {
                    $btnApplyStartup.IsEnabled = (-not [string]::IsNullOrWhiteSpace($picked) -and $picked -ne $svcDlgCfgState.OrigStart)
                }
            })
        }
        if ($btnApplyStartup) {
            $btnApplyStartup.add_Click({
                $selItem = if ($cmbStartup) { $cmbStartup.SelectedItem } else { $null }
                $picked  = if ($selItem) { [string]$selItem.Content } else { "" }
                if ([string]::IsNullOrWhiteSpace($picked)) { return }
                $btnApplyStartup.IsEnabled = $false
                $btnApplyStartup.Content   = "Saving..."
                $localBtnSt = $btnApplyStartup
                $localTxtSt = $txtStartup
                $localStH   = $svcDlgCfgState
                $localPicked = $picked
                $localSvcW  = $svcWin
                $localMsgS  = $showMsgSafe
                &$invokeServiceConfig $picked $selSvc ({
                    param([bool]$ok, [string]$msg)
                    if ($localSvcW -and -not $localSvcW.IsLoaded) { return }
                    $localBtnSt.Content = "Apply"
                    if ($ok) {
                        $localStH.OrigStart = $localPicked
                        if ($localTxtSt) { $localTxtSt.Text = $localPicked }
                        $localBtnSt.IsEnabled = $false
                    } else {
                        $localBtnSt.IsEnabled = $true
                        &$localMsgS $localSvcW $localSvcW $msg "PSRPM - Startup Type" ([System.Windows.MessageBoxButton]::OK) ([System.Windows.MessageBoxImage]::Warning) | Out-Null
                    }
                }.GetNewClosure())
            })
        }

        # Lazy Recovery Tab (Loaded only when TabSvcRecovery is clicked)
        $svcTabCtrl     = $svcWin.FindName("SvcTabControl")
        $tabSvcRecovery = $svcWin.FindName("TabSvcRecovery")
        $txtRecStatus   = $svcWin.FindName("TxtRecStatus")
        $cmbRecFirst    = $svcWin.FindName("CmbRecFirst")
        $cmbRecSecond   = $svcWin.FindName("CmbRecSecond")
        $cmbRecSubseq   = $svcWin.FindName("CmbRecSubseq")
        $txtRecReset    = $svcWin.FindName("TxtRecResetDays")
        $txtRecDelay    = $svcWin.FindName("TxtRecDelayMin")
        $btnApplyRec    = $svcWin.FindName("BtnDlgApplyRecovery")

        $selectComboByTag = {
            param($cmb, [int]$tagVal)
            if (-not $cmb) { return }
            $tStr = [string]$tagVal
            for ($ci = 0; $ci -lt $cmb.Items.Count; $ci++) {
                if ([string]$cmb.Items[$ci].Tag -eq $tStr) {
                    $cmb.SelectedIndex = $ci
                    return
                }
            }
            if ($cmb.Items.Count -gt 0) { $cmb.SelectedIndex = 0 }
        }
        &$selectComboByTag $cmbRecFirst 0
        &$selectComboByTag $cmbRecSecond 0
        &$selectComboByTag $cmbRecSubseq 0

        if ($svcTabCtrl -and $tabSvcRecovery) {
            $svcTabCtrl.add_SelectionChanged({
                if ($svcTabCtrl.SelectedItem -ne $tabSvcRecovery) { return }
                if ($svcDlgCfgState.RecLoaded -or $svcDlgCfgState.RecLoading) { return }
                $svcDlgCfgState.RecLoading = $true
                if ($txtRecStatus) { $txtRecStatus.Text = "Querying service failure recovery configuration from target..." }
                $localStH    = $svcDlgCfgState
                $localTxtR   = $txtRecStatus
                $localC1     = $cmbRecFirst
                $localC2     = $cmbRecSecond
                $localC3     = $cmbRecSubseq
                $localReset  = $txtRecReset
                $localDelay  = $txtRecDelay
                $localBtnRec = $btnApplyRec
                $localSelTag = $selectComboByTag
                $localJssR   = $jssAction
                $localSvcW   = $svcWin
                & $engineHandle.SendCommand @{
                    CommandType     = "InspectPid"
                    TargetPid       = 0
                    VerifySignature = $false
                    InspectMode     = "ServiceConfig"
                    Query           = [string]$selSvc.Name
                } ({
                    param($res)
                    $localStH.RecLoading = $false
                    if ($localSvcW -and -not $localSvcW.IsLoaded) { return }
                    if ($res -and $res.Success -and $res.PayloadJson) {
                        $p = $localJssR.DeserializeObject([string]$res.PayloadJson)
                        if ($p -and [bool]$p['Success']) {
                            $localStH.RecLoaded = $true
                            $acts = @($p['Actions'])
                            $a0 = if ($acts.Count -ge 1) { [int]$acts[0] } else { 0 }
                            $a1 = if ($acts.Count -ge 2) { [int]$acts[1] } else { 0 }
                            $a2 = if ($acts.Count -ge 3) { [int]$acts[2] } else { 0 }
                            &$localSelTag $localC1 $a0
                            &$localSelTag $localC2 $a1
                            &$localSelTag $localC3 $a2
                            if ($localReset) { $localReset.Text = [string]$p['ResetPeriodDays'] }
                            if ($localDelay) { $localDelay.Text = [string]$p['RestartDelayMin'] }
                            if ($localBtnRec) { $localBtnRec.IsEnabled = (-not [bool]$p['IsDriver']) }
                            if ($localTxtR) {
                                $cmdNote = if (-not [string]::IsNullOrWhiteSpace([string]$p['Command'])) { " | Run command: $($p['Command'])" } else { "" }
                                $localTxtR.Text = "Loaded SCM recovery settings in $($res.ElapsedMs) ms.$cmdNote"
                            }
                            return
                        }
                        $errS = if ($p -and $p['Error']) { [string]$p['Error'] } else { "Unable to query recovery configuration." }
                        if ($localTxtR) { $localTxtR.Text = $errS }
                    } else {
                        if ($localTxtR) { $localTxtR.Text = "Failed to query recovery settings: $(if ($res) { $res.Error } else { 'No response' })" }
                    }
                }.GetNewClosure())
            })
        }
        if ($btnApplyRec) {
            $btnApplyRec.add_Click({
                $a1 = if ($cmbRecFirst -and $cmbRecFirst.SelectedItem)   { [int]$cmbRecFirst.SelectedItem.Tag }  else { 0 }
                $a2 = if ($cmbRecSecond -and $cmbRecSecond.SelectedItem) { [int]$cmbRecSecond.SelectedItem.Tag } else { 0 }
                $a3 = if ($cmbRecSubseq -and $cmbRecSubseq.SelectedItem) { [int]$cmbRecSubseq.SelectedItem.Tag } else { 0 }
                $rDays = 0; $dMin = 1
                if (-not [int]::TryParse(([string]$txtRecReset.Text).Trim(), [ref]$rDays) -or $rDays -lt 0 -or $rDays -gt 3650) {
                    &$showMsgSafe $svcWin $svcWin "Reset fail count must be an integer between 0 and 3650 days." "PSRPM - Invalid Input" ([System.Windows.MessageBoxButton]::OK) ([System.Windows.MessageBoxImage]::Warning) | Out-Null
                    return
                }
                if (-not [int]::TryParse(([string]$txtRecDelay.Text).Trim(), [ref]$dMin) -or $dMin -lt 0 -or $dMin -gt 1440) {
                    &$showMsgSafe $svcWin $svcWin "Restart delay must be an integer between 0 and 1440 minutes." "PSRPM - Invalid Input" ([System.Windows.MessageBoxButton]::OK) ([System.Windows.MessageBoxImage]::Warning) | Out-Null
                    return
                }
                if ($a1 -eq 2 -or $a2 -eq 2 -or $a3 -eq 2) {
                    $rbConfirm = [System.Windows.MessageBox]::Show($svcWin, "One or more failure actions are set to 'Restart the Computer'. Confirm saving this recovery configuration?", "PSRPM - Confirm Reboot Recovery Action", [System.Windows.MessageBoxButton]::YesNo, [System.Windows.MessageBoxImage]::Warning, [System.Windows.MessageBoxResult]::No)
                    if ($rbConfirm -ne [System.Windows.MessageBoxResult]::Yes) { return }
                }
                $btnApplyRec.IsEnabled = $false
                $btnApplyRec.Content   = "Saving..."
                $localBtnR = $btnApplyRec
                $localTxtR = $txtRecStatus
                $localSvcW = $svcWin
                &$invokeServiceRecovery $selSvc $rDays $dMin $a1 $a2 $a3 ({
                    param([bool]$ok, [string]$msg)
                    if ($localSvcW -and -not $localSvcW.IsLoaded) { return }
                    $localBtnR.Content   = "Apply Recovery Settings"
                    $localBtnR.IsEnabled = $true
                    if ($localTxtR) { $localTxtR.Text = $msg }
                }.GetNewClosure())
            })
        }
        $txtAccount = $svcWin.FindName("TxtDlgAccount")
        if ($txtAccount) {
            $txtAccount.Text = $selSvc.User
        }
        $txtDepSummary = $svcWin.FindName("TxtDlgDepSummary")
        if ($txtDepSummary) {
            $txtDepSummary.Text = if ($selSvc.DependenciesFormatted) { $selSvc.DependenciesFormatted } else { "None" }
        }

        # Prerequisites List
        $gridPrereqs = $svcWin.FindName("GridDlgPrereqs")
        $prereqList = [System.Collections.Generic.List[Object]]::new()
        if ($selSvc.Dependencies) {
            $rawDeps = $selSvc.Dependencies -split "[,;/]"
            foreach ($rawD in $rawDeps) {
                $dTrim = $rawD.Trim()
                if (-not $dTrim) { continue }
                $cleanD = $dTrim.TrimStart('+')
                $pDisp = $cleanD
                $pStat = "Unknown"
                if ($engineHandle.ServicesMap.ContainsKey($cleanD)) {
                    $matchVm = $engineHandle.ServicesMap[$cleanD]
                    $pDisp = $matchVm.DisplayName
                    $pStat = $matchVm.Status
                } elseif ($cleanD -match "^(Tcpip|RpcSs|HTTP|Afd|NetBT|DxgKrnl|MountMgr|AFD|BFE)$") {
                    $pStat = "Running (Kernel/Core)"
                }
                $prereqList.Add([PSCustomObject]@{
                    Name        = $cleanD
                    DisplayName = $pDisp
                    Status      = $pStat
                })
            }
        }
        if ($gridPrereqs) {
            $gridPrereqs.ItemsSource = $prereqList
        }

        # Dependents List
        $gridDependents = $svcWin.FindName("GridDlgDependents")
        $dependentList = [System.Collections.Generic.List[Object]]::new()
        if ($selSvc.DependentServices) {
            $rawRev = $selSvc.DependentServices -split "[,;/]"
            foreach ($rawR in $rawRev) {
                $rTrim = $rawR.Trim()
                if (-not $rTrim) { continue }
                $rDisp = $rTrim
                $rStat = "Unknown"
                if ($engineHandle.ServicesMap.ContainsKey($rTrim)) {
                    $matchVm = $engineHandle.ServicesMap[$rTrim]
                    $rDisp = $matchVm.DisplayName
                    $rStat = $matchVm.Status
                }
                $dependentList.Add([PSCustomObject]@{
                    Name        = $rTrim
                    DisplayName = $rDisp
                    Status      = $rStat
                })
            }
        }
        if ($gridDependents) {
            $gridDependents.ItemsSource = $dependentList
        }

        # Wire Dialog Action Buttons
        $btnDlgStart   = $svcWin.FindName("BtnDlgStart")
        $btnDlgStop    = $svcWin.FindName("BtnDlgStop")
        $btnDlgRestart = $svcWin.FindName("BtnDlgRestart")
        $btnDlgClose   = $svcWin.FindName("BtnDlgClose")
        $txtDlgPid     = $svcWin.FindName("TxtDlgPid")
        $localSvcWin   = $svcWin
        $localInvoke   = $invokeServiceAction
        $targetSvc     = $selSvc

        $updateSvcDialogUi = {
            param([string]$statusOverride = "", [int]$pidOverride = -1)
            $liveSvc = if ($engineHandle.ServicesMap.ContainsKey($targetSvc.Name)) {
                $engineHandle.ServicesMap[$targetSvc.Name]
            } else {
                $targetSvc
            }

            $curStatus = if ($statusOverride) { $statusOverride } else { [string]$liveSvc.Status }
            $curPid    = if ($pidOverride -ge 0) { $pidOverride } else { [int]$liveSvc.PID }

            if ($txtStatus) {
                $txtStatus.Text = $curStatus.ToUpper()
            }
            if ($badgeStatus) {
                $badgeStatus.SetResourceReference([System.Windows.Controls.Border]::BackgroundProperty, (&$getSvcBadgeKey $curStatus))
            }
            if ($txtDlgPid) {
                $txtDlgPid.Text = if ($curPid -gt 0) { [string]$curPid } else { "None" }
            }

            $isTransitioning = $curStatus.EndsWith("...")
            if ($btnDlgStart) {
                $btnDlgStart.IsEnabled = (-not $isTransitioning -and $curStatus -ne "Running")
            }
            if ($btnDlgStop) {
                $btnDlgStop.IsEnabled = (-not $isTransitioning -and ($curStatus -eq "Running" -or $curStatus -eq "Paused"))
            }
            if ($btnDlgRestart) {
                $btnDlgRestart.IsEnabled = (-not $isTransitioning -and ($curStatus -eq "Running" -or $curStatus -eq "Paused"))
            }
        }

        $executeDlgAction = {
            param([string]$op)
            $inFlightText = switch ($op) {
                "Start"   { "Starting..." }
                "Stop"    { "Stopping..." }
                "Restart" { "Restarting..." }
                default   { "$op..." }
            }
            &$updateSvcDialogUi $inFlightText

            $svcDlgCb = & {
                param($cEngine, $cSvcName, $cOp, $cUiFn, $cWin)
                return ({
                    param($res, [bool]$ok = $false)
                    if ($cWin -and -not $cWin.IsLoaded) { return }
                    if ($cEngine.ServicesMap.ContainsKey($cSvcName)) {
                        $live = $cEngine.ServicesMap[$cSvcName]
                        &$cUiFn $live.Status $live.PID
                    } elseif ($ok) {
                        $exp = if ($cOp -eq "Start") { "Running" } elseif ($cOp -eq "Stop") { "Stopped" } else { "Running" }
                        &$cUiFn $exp
                    } else {
                        &$cUiFn
                    }
                }.GetNewClosure())
            } $engineHandle ([string]$targetSvc.Name) $op $updateSvcDialogUi $localSvcWin

            &$localInvoke $op $targetSvc $svcDlgCb
        }

        if ($btnDlgStart) {
            $btnDlgStart.add_Click({
                &$executeDlgAction "Start"
            })
        }
        if ($btnDlgStop) {
            $btnDlgStop.add_Click({
                &$executeDlgAction "Stop"
            })
        }
        if ($btnDlgRestart) {
            $btnDlgRestart.add_Click({
                &$executeDlgAction "Restart"
            })
        }
        if ($btnDlgClose) {
            $btnDlgClose.add_Click({
                $localSvcWin.Close()
            })
        }

        # Initialize UI button states and status
        &$updateSvcDialogUi

        # Lightweight background poll so live telemetry updates status and PID automatically
        $svcTimer = [System.Windows.Threading.DispatcherTimer]::new(
            [System.Windows.Threading.DispatcherPriority]::Background,
            $svcWin.Dispatcher
        )
        $svcTimer.Interval = [TimeSpan]::FromMilliseconds(1000)
        $svcTimer.add_Tick({
            if ($engineHandle.ServicesMap.ContainsKey($targetSvc.Name)) {
                $live = $engineHandle.ServicesMap[$targetSvc.Name]
                if ($txtStatus -and -not $txtStatus.Text.EndsWith("...")) {
                    &$updateSvcDialogUi $live.Status $live.PID
                }
            }
        })
        $svcTimer.Start()

        $svcWin.add_Closed({
            if ($svcTimer) { $svcTimer.Stop() }
        })

        &$registerDialogRenderFlush $svcWin
        [void]$svcWin.ShowDialog()
    }

    if ($btnSvcStart)          { $btnSvcStart.add_Click({ &$invokeServiceAction "Start" }) }
    if ($btnSvcStop)           { $btnSvcStop.add_Click({ &$invokeServiceAction "Stop" }) }
    if ($btnSvcRestart)        { $btnSvcRestart.add_Click({ &$invokeServiceAction "Restart" }) }
    if ($btnSvcProperties)     { $btnSvcProperties.add_Click({ &$actionShowServiceProperties }) }
    if ($btnSvcGoToProcess)    { $btnSvcGoToProcess.add_Click($actionGoToServiceProcess) }

    if ($ctxStartService)      { $ctxStartService.add_Click({ &$invokeServiceAction "Start" }) }
    if ($ctxStopService)       { $ctxStopService.add_Click({ &$invokeServiceAction "Stop" }) }
    if ($ctxRestartService)    { $ctxRestartService.add_Click({ &$invokeServiceAction "Restart" }) }
    if ($ctxSvcStartAuto)      { $ctxSvcStartAuto.add_Click({ &$invokeServiceConfig "Auto" }) }
    if ($ctxSvcStartDelayed)   { $ctxSvcStartDelayed.add_Click({ &$invokeServiceConfig "Auto (Delayed)" }) }
    if ($ctxSvcStartManual)    { $ctxSvcStartManual.add_Click({ &$invokeServiceConfig "Manual" }) }
    if ($ctxSvcStartDisabled)  { $ctxSvcStartDisabled.add_Click({ &$invokeServiceConfig "Disabled" }) }
    if ($ctxSvcKillHung)       { $ctxSvcKillHung.add_Click($actionKillHungService) }
    if ($ctxServiceProperties) { $ctxServiceProperties.add_Click({ &$actionShowServiceProperties }) }
    if ($ctxGoToServiceProcess) { $ctxGoToServiceProcess.add_Click($actionGoToServiceProcess) }
    if ($ctxCopyServiceName) {
        $ctxCopyServiceName.add_Click({
            $sel = $gridServices.SelectedItem
            if ($sel -and $sel.Name) {
                [void](&$copyToClipboardSafe $sel.Name "CLIPBOARD" "Copied service name '$($sel.Name)'.")
            }
        })
    }

    $gridServices.add_MouseDoubleClick({
        param($sender, $e)
        $dep = [System.Windows.DependencyObject]$e.OriginalSource
        while ($dep -ne $null -and $dep -ne $gridServices) {
            if ($dep -is [System.Windows.Controls.DataGridRow]) {
                if ($gridServices.SelectedItem) {
                    &$actionShowServiceProperties
                }
                break
            }
            if ($dep -is [System.Windows.Media.Visual] -or $dep -is [System.Windows.Media.Media3D.Visual3D]) {
                $dep = [System.Windows.Media.VisualTreeHelper]::GetParent($dep)
            } else {
                $dep = [System.Windows.LogicalTreeHelper]::GetParent($dep)
            }
        }
    })
    $gridServices.add_KeyDown({
        param($sender, $e)
        if ($e.Key -eq [System.Windows.Input.Key]::Enter -and $gridServices.SelectedItem) {
            &$actionShowServiceProperties
            $e.Handled = $true
        }
    })

    $svcEmptyOverlay    = $window.FindName("SvcEmptyStateOverlay")
    $txtSvcEmptyTitle   = $window.FindName("TxtSvcEmptyTitle")
    $txtSvcEmptyHint    = $window.FindName("TxtSvcEmptyHint")
    $btnSvcEmptyClear   = $window.FindName("BtnSvcEmptyClear")
    $chipSvcAll         = $window.FindName("ChipSvcAll")
    $chipSvcRunning     = $window.FindName("ChipSvcRunning")
    $chipSvcStopped     = $window.FindName("ChipSvcStopped")
    $chipSvcStoppedAuto = $window.FindName("ChipSvcStoppedAuto")
    $chipSvcPending     = $window.FindName("ChipSvcPending")
    $svcChipState       = @{ Mode = "All" }

    $updateSvcSummaryText = {
        if ($null -eq $servicesCollection) { return }
        $totCount = $servicesCollection.Count
        $sTerm = if ($txtSearchServices) { $txtSearchServices.Text.Trim() } else { "" }
        $cMode = [string]$svcChipState.Mode
        $hasSvcFilter = (-not [string]::IsNullOrWhiteSpace($sTerm)) -or ($cMode -ne "All")
        if ($totCount -eq 0) {
            if ($txtSvcSummary) { $txtSvcSummary.Text = "0 Services" }
            if ($chipSvcStoppedAuto) { $chipSvcStoppedAuto.Content = "Stopped Auto (0)" }
            if ($svcEmptyOverlay) { $svcEmptyOverlay.Visibility = [System.Windows.Visibility]::Collapsed }
            return
        }
        $runCount = 0
        $stoppedAutoCount = 0
        foreach ($svm in $servicesCollection) {
            if ($svm.Status -eq "Running") {
                $runCount++
            } elseif ([string]$svm.StartType -like "Auto*") {
                $stoppedAutoCount++
            }
        }
        $stopCount = $totCount - $runCount
        if ($chipSvcStoppedAuto) {
            $chipSvcStoppedAuto.Content = "Stopped Auto ($stoppedAutoCount)"
            if ($stoppedAutoCount -gt 0 -and $cMode -ne "StoppedAuto") {
                $chipSvcStoppedAuto.SetResourceReference([System.Windows.Controls.Control]::BorderBrushProperty, "BrushKillBorder")
            } else {
                $chipSvcStoppedAuto.SetResourceReference([System.Windows.Controls.Control]::BorderBrushProperty, "BrushBorderSubtle")
            }
        }
        $visCount = $totCount
        if (-not $hasSvcFilter) {
            if ($txtSvcSummary) { $txtSvcSummary.Text = "$totCount Services ($runCount Running, $stopCount Stopped)" }
        } else {
            $cv = [System.Windows.Data.CollectionViewSource]::GetDefaultView($servicesCollection)
            $visCount = 0
            if ($cv) { foreach ($ci in $cv) { $visCount++ } }
            if ($txtSvcSummary) { $txtSvcSummary.Text = "$visCount of $totCount Services ($runCount Running, $stopCount Stopped)" }
        }
        if ($svcEmptyOverlay) {
            if ($hasSvcFilter -and $visCount -eq 0) {
                if ($txtSvcEmptyTitle) {
                    $txtSvcEmptyTitle.Text = if (-not [string]::IsNullOrWhiteSpace($sTerm)) { ("No services match '{0}'" -f $sTerm) } else { "No services match the selected chip filter" }
                }
                if ($txtSvcEmptyHint)  { $txtSvcEmptyHint.Text  = ("Showing 0 of {0} Windows services on target host." -f $totCount) }
                $svcEmptyOverlay.Visibility = [System.Windows.Visibility]::Visible
            } else {
                $svcEmptyOverlay.Visibility = [System.Windows.Visibility]::Collapsed
            }
        }
    }

    $fnParseFilterMod = (Get-Command ConvertFrom-PSRPMFilterQuery -ErrorAction SilentlyContinue).ScriptBlock
    $fnTestFilterMod  = (Get-Command Test-PSRPMFilterQuery -ErrorAction SilentlyContinue).ScriptBlock

    $updateServicesFilter = {
        if ($null -eq $servicesCollection) { return }
        $filterText = if ($txtSearchServices) { $txtSearchServices.Text.Trim() } else { "" }
        $chipMode   = [string]$svcChipState.Mode
        $svcView = [System.Windows.Data.CollectionViewSource]::GetDefaultView($servicesCollection)
        if (-not $svcView) { return }

        if ([string]::IsNullOrWhiteSpace($filterText) -and $chipMode -eq "All") {
            $svcView.Filter = $null
        } else {
            $parsedSvcQ = if ($fnParseFilterMod -and -not [string]::IsNullOrWhiteSpace($filterText)) { & $fnParseFilterMod $filterText } else { $null }
            $localTest  = $fnTestFilterMod
            $localChip  = $chipMode
            $fLower     = $filterText.ToLowerInvariant()
            $svcView.Filter = [Predicate[Object]]({
                param($item)
                if (-not $item) { return $false }
                $s = [string]$item.Status
                $t = [string]$item.StartType
                if ($localChip -eq "Running" -and $s -ne "Running") { return $false }
                if ($localChip -eq "Stopped" -and $s -ne "Stopped") { return $false }
                if ($localChip -eq "StoppedAuto" -and -not ($s -ne "Running" -and ($t -like "Auto*"))) { return $false }
                if ($localChip -eq "Pending" -and -not ($s -like "*Pending*" -or $s.EndsWith("..."))) { return $false }
                if ($fLower.Length -eq 0) { return $true }
                if ($null -ne $parsedSvcQ -and $null -ne $localTest) {
                    return (& $localTest $parsedSvcQ $item "Service")
                }
                $n = [string]$item.Name
                $d = [string]$item.DisplayName
                $p = [string]$item.PIDFormatted
                $u = [string]$item.User
                $dp = [string]$item.Dependencies
                return ($n.IndexOf($fLower, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 -or
                        $d.IndexOf($fLower, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 -or
                        $p.IndexOf($fLower, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 -or
                        $s.IndexOf($fLower, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 -or
                        $t.IndexOf($fLower, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 -or
                        $u.IndexOf($fLower, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 -or
                        $dp.IndexOf($fLower, [System.StringComparison]::OrdinalIgnoreCase) -ge 0)
            }.GetNewClosure())
        }
        &$updateSvcSummaryText
    }

    $setSvcChipMode = {
        param([string]$mode)
        $svcChipState.Mode = $mode
        if ($chipSvcAll)         { $chipSvcAll.IsChecked         = ($mode -eq "All") }
        if ($chipSvcRunning)     { $chipSvcRunning.IsChecked     = ($mode -eq "Running") }
        if ($chipSvcStopped)     { $chipSvcStopped.IsChecked     = ($mode -eq "Stopped") }
        if ($chipSvcStoppedAuto) { $chipSvcStoppedAuto.IsChecked = ($mode -eq "StoppedAuto") }
        if ($chipSvcPending)     { $chipSvcPending.IsChecked     = ($mode -eq "Pending") }
        &$updateServicesFilter
    }
    if ($chipSvcAll)         { $chipSvcAll.add_Click({ &$setSvcChipMode "All" }) }
    if ($chipSvcRunning)     { $chipSvcRunning.add_Click({ &$setSvcChipMode $(if ($svcChipState.Mode -eq "Running") { "All" } else { "Running" }) }) }
    if ($chipSvcStopped)     { $chipSvcStopped.add_Click({ &$setSvcChipMode $(if ($svcChipState.Mode -eq "Stopped") { "All" } else { "Stopped" }) }) }
    if ($chipSvcStoppedAuto) { $chipSvcStoppedAuto.add_Click({ &$setSvcChipMode $(if ($svcChipState.Mode -eq "StoppedAuto") { "All" } else { "StoppedAuto" }) }) }
    if ($chipSvcPending)     { $chipSvcPending.add_Click({ &$setSvcChipMode $(if ($svcChipState.Mode -eq "Pending") { "All" } else { "Pending" }) }) }

    if ($txtSearchServices) {
        $txtSearchServices.add_TextChanged({ &$updateServicesFilter })
    }
    if ($btnClearSearchServices) {
        $btnClearSearchServices.add_Click({
            if ($txtSearchServices) { $txtSearchServices.Text = "" }
            &$updateServicesFilter
        })
    }
    if ($btnSvcEmptyClear) {
        $btnSvcEmptyClear.add_Click({
            if ($txtSearchServices) { $txtSearchServices.Text = "" }
            &$setSvcChipMode "All"
            if ($gridServices) { $gridServices.Focus() }
        })
    }

    # 13. Deep Process Properties Inspector Modal (6-Tab Sysinternals Process Explorer Layout)
    $script:PendingPropTabIndex = 0
    $actionShowProperties = {
        if ($gridProcesses.SelectedItems -and $gridProcesses.SelectedItems.Count -gt 1) { return }
        $selectedVm = $gridProcesses.SelectedItem
        if (-not $selectedVm) { return }

        $pBytes = [System.IO.File]::ReadAllBytes($propXamlPath)
        $msProp = [System.IO.MemoryStream]::new($pBytes)
        $propWin = [System.Windows.Markup.XamlReader]::Load($msProp)
        $msProp.Close()
        $propWin.Owner = $window
        if ($appIconFrame) { $propWin.Icon = $appIconFrame }

        # Propagate active theme resources from main window
        &$syncDialogThemeBrushes $propWin
        $script:ActivePropWin = $propWin
        $propWin.add_Closed({ $script:ActivePropWin = $null })

        $targetPid = [int]$selectedVm.PID
        $propWin.Title = "$($selectedVm.Name):$targetPid Properties [$($stateContainer.TargetDisplayName)]"

        # Populate Immediate Static Metadata from Host ViewModel
        $propWin.FindName("PropHeaderName").Text  = $selectedVm.Name
        $propWin.FindName("PropHeaderPid").Text   = "PID: $($selectedVm.PIDDisplay)"
        $propWin.FindName("PropDescription").Text = if ($selectedVm.Description) { $selectedVm.Description } else { $selectedVm.Name }
        $propWin.FindName("PropCompany").Text     = if ($selectedVm.CompanyName) { $selectedVm.CompanyName } else { "N/A" }
        $propWin.FindName("PropPath").Text        = $selectedVm.Path
        $propWin.FindName("PropCmdLine").Text     = $selectedVm.CommandLine
        $propWin.FindName("PropUser").Text        = $selectedVm.User
        $propWin.FindName("PropStartTime").Text   = $selectedVm.StartTime
        $propWin.FindName("PropArch").Text        = $selectedVm.Architecture
        if ($selectedVm.IconSource) {
            $propWin.FindName("PropIcon").Source = $selectedVm.IconSource
        }

        if ($selectedVm.ParentPID -gt 0 -and $engineHandle.ProcessMap.ContainsKey($selectedVm.ParentPID)) {
            $parentVm = $engineHandle.ProcessMap[$selectedVm.ParentPID]
            $propWin.FindName("PropParentPid").Text = "$($parentVm.Name) ($($parentVm.PID))"
        } elseif ($selectedVm.ParentPID -gt 0) {
            $propWin.FindName("PropParentPid").Text = "Non-existent process ($($selectedVm.ParentPID))"
        } else {
            $propWin.FindName("PropParentPid").Text = "System Root"
        }

        $btnSuspendResume = $propWin.FindName("BtnSuspendResume")
        $btnSuspendResume.Content = if ($selectedVm.Status -eq "Suspended") { "Resume" } else { "Suspend" }
        $btnVerifySig     = $propWin.FindName("BtnVerifySig")

        # Build Expanded Ancestry & Descendant Tree Focused on Selected Process
        $expansionState = @{}
        $treeSyncState  = @{ LastTopology = ""; RootNode = $null }

        $getDescendantSig = {
            param([Object]$vmNode, [int]$depth)
            if (-not $vmNode) { return "" }
            if ($depth -lt 12 -and $vmNode.Children -and $vmNode.Children.Count -gt 0) {
                $parts = [System.Collections.Generic.List[string]]::new()
                foreach ($ch in $vmNode.Children) {
                    $parts.Add((&$getDescendantSig $ch ($depth + 1)))
                }
                return "$($vmNode.PID)($($parts -join ','))"
            }
            return "$($vmNode.PID)"
        }

        $getAncestryTopologySig = {
            if (-not $engineHandle.ProcessMap.ContainsKey($targetPid)) { return "" }
            $liveTarget = $engineHandle.ProcessMap[$targetPid]
            $ancList = [System.Collections.Generic.List[int]]::new()
            $visitedAnc = [System.Collections.Generic.HashSet[int]]::new()
            [void]$visitedAnc.Add($liveTarget.PID)
            $curVm = $liveTarget
            $gCnt  = 0
            while ($curVm.ParentPID -gt 0 -and $engineHandle.ProcessMap.ContainsKey($curVm.ParentPID) -and -not $visitedAnc.Contains($curVm.ParentPID) -and $gCnt -lt 15) {
                $pVm = $engineHandle.ProcessMap[$curVm.ParentPID]
                [void]$visitedAnc.Add($pVm.PID)
                $ancList.Add($pVm.PID)
                $curVm = $pVm
                $gCnt++
            }
            $descSig = &$getDescendantSig $liveTarget 0
            return "A:$($ancList -join '>')|D:$descSig"
        }

        $updateAncestryMetricsInPlace = {
            param($node)
            if (-not $node) { return }
            if ($engineHandle.ProcessMap.ContainsKey($node.PID)) {
                $vm = $engineHandle.ProcessMap[$node.PID]
                $cpuStr = if ($vm.CPUFormatted) { [string]$vm.CPUFormatted } else { "0.00" }
                $node.UpdateMetrics([string]$vm.Name, $cpuStr, [string]$vm.PrivateBytesFormatted, [string]$vm.MemoryFormatted)
            }
            if ($node.Children) {
                foreach ($ch in $node.Children) { &$updateAncestryMetricsInPlace $ch }
            }
        }

        $buildDescendantTree = {
            param([Object]$vmNode, [bool]$isTarget, [int]$depth)
            $childNodes = [System.Collections.Generic.List[Object]]::new()
            if ($depth -lt 12 -and $vmNode.Children) {
                foreach ($ch in $vmNode.Children) {
                    $childNodes.Add((&$buildDescendantTree $ch $false ($depth + 1)))
                }
            }
            $isExp = if ($expansionState.ContainsKey($vmNode.PID)) { $expansionState[$vmNode.PID] } else { $true }
            $cpuStr = if ($vmNode.CPUFormatted) { [string]$vmNode.CPUFormatted } else { "0.00" }
            return [PropAncestryNodeViewModel]::new(
                [string]$vmNode.Name,
                [int]$vmNode.PID,
                $cpuStr,
                [string]$vmNode.PrivateBytesFormatted,
                [string]$vmNode.MemoryFormatted,
                [bool]$isExp,
                [bool]$isTarget,
                $childNodes
            )
        }

        $buildFullAncestryTree = {
            if (-not $engineHandle.ProcessMap.ContainsKey($targetPid)) { return $null }
            $liveTarget = $engineHandle.ProcessMap[$targetPid]

            # Capture existing node expansion states before rebuild
            $captureExp = {
                param($node)
                if ($node -and $node.PID) { $expansionState[$node.PID] = [bool]$node.IsNodeExpanded }
                if ($node -and $node.Children) {
                    foreach ($c in $node.Children) { &$captureExp $c }
                }
            }
            if ($propTree -and $propTree.ItemsSource) {
                foreach ($root in $propTree.ItemsSource) { &$captureExp $root }
            }

            $currentTreeNode = &$buildDescendantTree $liveTarget $true 0
            $cursorVm = $liveTarget
            $guard = 0
            $visitedAncestors = [System.Collections.Generic.HashSet[int]]::new()
            [void]$visitedAncestors.Add($liveTarget.PID)

            while ($cursorVm.ParentPID -gt 0 -and $engineHandle.ProcessMap.ContainsKey($cursorVm.ParentPID) -and -not $visitedAncestors.Contains($cursorVm.ParentPID) -and $guard -lt 15) {
                $parentVm = $engineHandle.ProcessMap[$cursorVm.ParentPID]
                [void]$visitedAncestors.Add($parentVm.PID)
                $parentChildren = [System.Collections.Generic.List[Object]]::new()
                $parentChildren.Add($currentTreeNode)

                $isParentExp = if ($expansionState.ContainsKey($parentVm.PID)) { $expansionState[$parentVm.PID] } else { $true }
                $pCpuStr = if ($parentVm.CPUFormatted) { [string]$parentVm.CPUFormatted } else { "0.00" }
                $currentTreeNode = [PropAncestryNodeViewModel]::new(
                    [string]$parentVm.Name,
                    [int]$parentVm.PID,
                    $pCpuStr,
                    [string]$parentVm.PrivateBytesFormatted,
                    [string]$parentVm.MemoryFormatted,
                    [bool]$isParentExp,
                    $false,
                    $parentChildren
                )
                $cursorVm = $parentVm
                $guard++
            }
            return $currentTreeNode
        }

        $propTree = $propWin.FindName("PropProcessTree")
        $initialTreeNode = &$buildFullAncestryTree
        if ($initialTreeNode) {
            $treeSyncState.RootNode     = $initialTreeNode
            $treeSyncState.LastTopology = &$getAncestryTopologySig
            $propTree.ItemsSource       = @($initialTreeNode)
        }

        $treeHeaderSpacer = $propWin.FindName("TreeHeaderScrollSpacer")
        $syncTreeHeaderSpacer = {
            if (-not $treeHeaderSpacer -or -not $propTree) { return }
            $sv = $propTree.Template.FindName("_tv_scrollviewer_", $propTree)
            if ($sv -and $sv.ComputedVerticalScrollBarVisibility -eq [System.Windows.Visibility]::Visible) {
                $treeHeaderSpacer.Visibility = [System.Windows.Visibility]::Visible
                $treeHeaderSpacer.Width = [System.Windows.SystemParameters]::VerticalScrollBarWidth
            } else {
                $treeHeaderSpacer.Visibility = [System.Windows.Visibility]::Collapsed
            }
        }
        if ($propTree) {
            $propTree.add_SizeChanged({ &$syncTreeHeaderSpacer })
        }

        $propTabControl = $propWin.FindName("PropTabControl")
        if ($script:PendingPropTabIndex -gt 0 -and $propTabControl -and $script:PendingPropTabIndex -lt $propTabControl.Items.Count) {
            $propTabControl.SelectedIndex = [int]$script:PendingPropTabIndex
        }
        $script:PendingPropTabIndex = 0

        # Lazy Tab Load State (Zero overhead for DLLs/Handles unless tab is selected)
        $tabLoadState = @{
            ModulesLoaded = $false
            HandlesLoaded = $false
        }
        $perfQueryState = @{ InFlight = $false }

        # Async Deep Inspector Query Helper
        $runDeepInspect = {
            param([bool]$verifyAuthenticode, [string]$inspectMode = "Core")
            if ($verifyAuthenticode) {
                if ($btnVerifySig) {
                    if (-not $btnVerifySig.IsEnabled) { return }
                    $btnVerifySig.IsEnabled = $false
                }
                $propWin.FindName("PropSignature").Text = "Verifying Authenticode signature on target..."
            }
            if ($inspectMode -eq "Modules") {
                $loadingMod = [PSCustomObject]@{
                    Name        = "Loading DLLs..."
                    Description = "Enumerating loaded modules for PID $targetPid..."
                    CompanyName = ""
                    Version     = ""
                    Size        = ""
                    BaseAddress = ""
                    Path        = ""
                }
                $propWin.FindName("GridPropDlls").ItemsSource = @($loadingMod)
            } elseif ($inspectMode -eq "Handles") {
                $loadingHnd = [PSCustomObject]@{
                    Type   = "Loading..."
                    Name   = "Querying open kernel handles for PID $targetPid..."
                    Handle = ""
                    Access = ""
                }
                $propWin.FindName("GridPropHandles").ItemsSource = @($loadingHnd)
            }

            $cmd = @{
                CommandType     = "InspectPid"
                TargetPid       = $targetPid
                VerifySignature = $verifyAuthenticode
                InspectMode     = $inspectMode
            }
            $localPropWin        = $propWin
            $localSelectedVm     = $selectedVm
            $localJss            = $jssAction
            $localInspectMode    = $inspectMode
            $localLog            = $writeAuditLog
            $localTargetPid      = $targetPid
            $localProcessMap     = $engineHandle.ProcessMap
            $localPerfQueryState = $perfQueryState
            $localBtnVerify      = $btnVerifySig
            $localVerifyFlag     = [bool]$verifyAuthenticode

            & $engineHandle.SendCommand $cmd ({
                param($res)
                if (-not $localPropWin.IsVisible) {
                    if ($localPerfQueryState) { $localPerfQueryState.InFlight = $false }
                    if ($localVerifyFlag -and $localBtnVerify -and $localPropWin.IsLoaded) { $localBtnVerify.IsEnabled = $true }
                    return
                }
                if (-not $res.Success -or -not $res.PayloadJson) {
                    if ($localPerfQueryState) { $localPerfQueryState.InFlight = $false }
                    if ($localVerifyFlag -and $localBtnVerify -and $localPropWin.IsLoaded) { $localBtnVerify.IsEnabled = $true }
                    if ($localInspectMode -eq "Modules") {
                        $localPropWin.FindName("GridPropDlls").ItemsSource = @([PSCustomObject]@{
                            Name = "[Error]"; Description = "Error: $($res.Error)"; CompanyName = ""; Version = ""; Size = ""; BaseAddress = ""; Path = ""
                        })
                    } elseif ($localInspectMode -eq "Handles") {
                        $localPropWin.FindName("GridPropHandles").ItemsSource = @([PSCustomObject]@{
                            Type = "[Error]"; Name = "Error: $($res.Error)"; Handle = ""; Access = ""
                        })
                    } elseif ($localInspectMode -ne "Performance") {
                        $localPropWin.FindName("PropWorkDir").Text = "Error: $($res.Error)"
                        &$localLog "ERROR" "InspectPid ($localInspectMode) on PID $($localSelectedVm.PID) failed: $($res.Error)"
                    }
                    return
                }
                try {
                    $d = $localJss.DeserializeObject($res.PayloadJson)
                    $mode = if ($d['InspectMode']) { [string]$d['InspectMode'] } else { $localInspectMode }
                    $inspKB = [Math]::Round($res.PayloadJson.Length / 1024.0, 2)

                    if ($mode -eq "Core" -or $mode -eq "All") {
                        $imgDet = $d['ImageDetails']
                        if ($imgDet) {
                            $localPropWin.FindName("PropVersion").Text   = [string]$imgDet['FileVersion']
                            $localPropWin.FindName("PropBuildTime").Text = [string]$imgDet['BuildTime']
                        }
                        $localPropWin.FindName("PropWorkDir").Text   = [string]$d['CurrentDirectory']
                        $localPropWin.FindName("PropAutostart").Text = [string]$d['Autostart']

                        $sig = $d['Signature']
                        if ($sig -and $sig['Status'] -ne "NotVerified") {
                            $sigTxt = if ($sig['Signer'] -and $sig['Signer'] -ne "N/A") {
                                "$($sig['Status']) - $($sig['Signer'])"
                            } else {
                                "$($sig['Status'])"
                            }
                            $sigBlock = $localPropWin.FindName("PropSignature")
                            $sigBlock.Text = $sigTxt
                            $sigResKey = if ($sig['Status'] -eq "Valid") { "BrushSigSignedFg" } else { "BrushSigUnsignedFg" }
                            $sigBlock.SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, $sigResKey)
                        }

                        # Convert dictionary arrays to PSCustomObjects for closure-safe DataGrid binding & sorting
                        $connList = [System.Collections.Generic.List[Object]]::new()
                        if ($d['Connections']) {
                            foreach ($cItem in $d['Connections']) {
                                $connList.Add([PSCustomObject]@{
                                    Protocol       = [string]$cItem['Protocol']
                                    LocalEndpoint  = [string]$cItem['LocalEndpoint']
                                    RemoteEndpoint = [string]$cItem['RemoteEndpoint']
                                    State          = [string]$cItem['State']
                                })
                            }
                        }
                        $localPropWin.FindName("GridNetConnections").ItemsSource = $connList

                        $svcList = [System.Collections.Generic.List[Object]]::new()
                        if ($d['Services']) {
                            foreach ($sItem in $d['Services']) {
                                $svcList.Add([PSCustomObject]@{
                                    Name        = [string]$sItem['Name']
                                    DisplayName = [string]$sItem['DisplayName']
                                    Status      = [string]$sItem['Status']
                                    StartType   = [string]$sItem['StartType']
                                    User        = [string]$sItem['User']
                                })
                            }
                        }
                        $localPropWin.FindName("GridPropServices").ItemsSource = $svcList

                        $envList = [System.Collections.Generic.List[Object]]::new()
                        if ($d['Environment']) {
                            foreach ($eItem in $d['Environment']) {
                                $envList.Add([PSCustomObject]@{
                                    Key   = [string]$eItem['Key']
                                    Value = [string]$eItem['Value']
                                })
                            }
                        }
                        $localPropWin.FindName("GridPropEnv").ItemsSource = $envList
                        $localPropWin.InvalidateVisual()

                        &$localLog "INSPECT" "PID $($localSelectedVm.PID) ($($localSelectedVm.Name)) [Mode: Core] | RTT: $($res.ElapsedMs)ms | Payload: ${inspKB} KB (Sockets: $($connList.Count), Services: $($svcList.Count), Env: $($envList.Count))"
                    }

                    # Performance Counters (updated by Performance, Core, or All)
                    if ($mode -eq "Performance" -or $mode -eq "Core" -or $mode -eq "All") {
                        $perf = $d['Performance']
                        if ($perf) {
                            $curVm = if ($localProcessMap -and $localProcessMap.ContainsKey($localTargetPid)) { $localProcessMap[$localTargetPid] } else { $localSelectedVm }
                            $cpuTxt = if (-not $curVm.CPUFormatted) { "0.00%" } elseif ($curVm.CPUFormatted -eq "Suspended") { "Suspended" } else { "$($curVm.CPUFormatted)%" }
                            $localPropWin.FindName("PropCpu").Text                = "CPU Usage: $cpuTxt (Base Priority: $($curVm.BasePriority))"
                            $localPropWin.FindName("PropTotalCpuTime").Text       = "Total Processor Time: $($perf['TotalCpuTime'])"
                            $localPropWin.FindName("PropKernelUserTime").Text     = "Kernel: $($perf['KernelTime']) | User: $($perf['UserTime'])"
                            $localPropWin.FindName("PropCycles").Text             = "CPU Cycles: $($perf['Cycles'])"
                            $localPropWin.FindName("PropThreadsHandles").Text     = "Handles: $($curVm.HandlesFormatted) (GDI: $($perf['GdiHandles']), USER: $($perf['UserHandles']))"
                            $localPropWin.FindName("PropPrivateBytes").Text       = "Private Bytes: $($curVm.PrivateBytesFormatted)"
                            $localPropWin.FindName("PropRam").Text                = "Working Set: $($curVm.MemoryFormatted) (Peak: $($perf['PeakWorkingSet']))"
                            $localPropWin.FindName("PropVirtualPageFaults").Text  = "Virtual Size: $($perf['VirtualSize']) | Page Faults: $($perf['PageFaults'])"
                            $localPropWin.FindName("PropPools").Text              = "Paged Pool: $($perf['PagedPool']) | Non-Paged Pool: $($perf['NonPagedPool'])"
                            $localPropWin.FindName("PropIoCounters").Text         = "I/O Reads: $($perf['IoReadBytes']) ($($perf['IoReadOps']) ops) | Writes: $($perf['IoWriteBytes']) ($($perf['IoWriteOps']) ops)"
                        }
                    }

                    if ($mode -eq "Modules" -or $mode -eq "All") {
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
                        $localPropWin.FindName("GridPropDlls").ItemsSource = $modList
                        &$localLog "INSPECT" "PID $($localSelectedVm.PID) ($($localSelectedVm.Name)) [Mode: DLLs] | RTT: $($res.ElapsedMs)ms | Payload: ${inspKB} KB (Loaded Modules: $($modList.Count))"
                    }

                    if ($mode -eq "Handles" -or $mode -eq "All") {
                        $hndList = [System.Collections.ObjectModel.ObservableCollection[Object]]::new()
                        if ($d['Handles']) {
                            foreach ($hItem in $d['Handles']) {
                                $hndList.Add([PSCustomObject]@{
                                    Type   = [string]$hItem['Type']
                                    Name   = [string]$hItem['Name']
                                    Handle = [string]$hItem['Handle']
                                    Access = [string]$hItem['Access']
                                })
                            }
                        }
                        $localPropWin.FindName("GridPropHandles").ItemsSource = $hndList
                        &$localLog "INSPECT" "PID $($localSelectedVm.PID) ($($localSelectedVm.Name)) [Mode: Handles] | RTT: $($res.ElapsedMs)ms | Payload: ${inspKB} KB (Named Kernel Handles: $($hndList.Count))"
                    }
                } catch {
                    $errMsg = $_.Exception.Message
                    if ($localInspectMode -eq "Modules") {
                        $localPropWin.FindName("GridPropDlls").ItemsSource = @([PSCustomObject]@{
                            Name = "[UI Error]"; Description = $errMsg; CompanyName = ""; Version = ""; Size = ""; BaseAddress = ""; Path = ""
                        })
                    } elseif ($localInspectMode -eq "Handles") {
                        $localPropWin.FindName("GridPropHandles").ItemsSource = @([PSCustomObject]@{
                            Type = "[UI Error]"; Name = $errMsg; Handle = ""; Access = ""
                        })
                    } else {
                        &$localLog "ERROR" "InspectPid ($localInspectMode) UI error: $errMsg"
                    }
                } finally {
                    if ($localPerfQueryState) { $localPerfQueryState.InFlight = $false }
                    if ($localVerifyFlag -and $localBtnVerify -and $localPropWin -and $localPropWin.IsLoaded) {
                        $localBtnVerify.IsEnabled = $true
                    }
                }
            }.GetNewClosure())
        }

        # Lightweight Realtime Performance Refresher (Zero Extra Wire Overhead)
        $refreshLivePerformanceTab = {
            if (-not $propWin.IsVisible) { return }
            $selTab = $propTabControl.SelectedItem
            if (-not $selTab -or [string]$selTab.Header -ne "Performance") { return }

            if (-not $engineHandle.ProcessMap.ContainsKey($targetPid)) {
                $txtCpu = $propWin.FindName("PropCpu")
                if ($txtCpu) {
                    $txtCpu.Text = "CPU Usage: Process Exited (PID $targetPid)"
                    $txtCpu.SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, "BrushStatusExitedFg")
                }
                return
            }

            $liveTargetVm = $engineHandle.ProcessMap[$targetPid]

            # 1. Update CPU Counter (fix 0.00% idle and Suspended formatting)
            $txtCpu = $propWin.FindName("PropCpu")
            if ($txtCpu) {
                $cpuDisplay = if (-not $liveTargetVm.CPUFormatted) { "0.00%" } elseif ($liveTargetVm.CPUFormatted -eq "Suspended") { "Suspended" } else { "$($liveTargetVm.CPUFormatted)%" }
                $txtCpu.Text = "CPU Usage: $cpuDisplay (Base Priority: $($liveTargetVm.BasePriority))"
                $cpuFgKey = if ($liveTargetVm.CPU -gt 0) { "BrushStatusActiveFg" } else { "BrushStatusIdleFg" }
                $txtCpu.SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, $cpuFgKey)
            }

            # 2. Update Memory Counters (Working Set & Private Bytes)
            $txtPriv = $propWin.FindName("PropPrivateBytes")
            if ($txtPriv) { $txtPriv.Text = "Private Bytes: $($liveTargetVm.PrivateBytesFormatted)" }

            $txtRam = $propWin.FindName("PropRam")
            if ($txtRam) {
                $peakMatch = [regex]::Match($txtRam.Text, "\(Peak: [^)]+\)")
                $peakSuffix = if ($peakMatch.Success) { " " + $peakMatch.Value } else { "" }
                $txtRam.Text = "Working Set: $($liveTargetVm.MemoryFormatted)$peakSuffix"
            }

            # 3. Update Handles Counter
            $txtHnd = $propWin.FindName("PropThreadsHandles")
            if ($txtHnd) {
                $gdiMatch = [regex]::Match($txtHnd.Text, "\(GDI: [^)]+\)")
                $gdiSuffix = if ($gdiMatch.Success) { " " + $gdiMatch.Value } else { "" }
                $txtHnd.Text = "Handles: $($liveTargetVm.HandlesFormatted)$gdiSuffix"
            }

            # 4. Update Process Ancestry Tree (In-place INPC refresh when topology is unchanged; scroll-preserving rebuild otherwise)
            $curTopo = &$getAncestryTopologySig
            if ($treeSyncState.RootNode -and $curTopo -and $curTopo -eq $treeSyncState.LastTopology) {
                &$updateAncestryMetricsInPlace $treeSyncState.RootNode
            } else {
                $savedVOff = 0.0
                $svTree = if ($propTree -and $propTree.Template) { $propTree.Template.FindName("_tv_scrollviewer_", $propTree) } else { $null }
                if ($svTree) { $savedVOff = [double]$svTree.VerticalOffset }
                $newTree = &$buildFullAncestryTree
                if ($newTree) {
                    $treeSyncState.RootNode     = $newTree
                    $treeSyncState.LastTopology = $curTopo
                    $propTree.ItemsSource       = @($newTree)
                    if ($svTree -and $savedVOff -gt 0.0) {
                        $propTree.UpdateLayout()
                        $svTree.ScrollToVerticalOffset($savedVOff)
                    }
                    if ($syncTreeHeaderSpacer) { &$syncTreeHeaderSpacer }
                }
            }

            # 5. Live Query for CPU Cycles, Processor Times & I/O Counters
            if (-not $perfQueryState.InFlight) {
                $perfQueryState.InFlight = $true
                &$runDeepInspect $false "Performance"
            }
        }

        # 1-second UI DispatcherTimer for Lightweight Realtime Performance Updates
        $propTimer = [System.Windows.Threading.DispatcherTimer]::new(
            [System.Windows.Threading.DispatcherPriority]::Background,
            $propWin.Dispatcher
        )
        $propTimer.Interval = [TimeSpan]::FromMilliseconds(1000)
        $propTimer.add_Tick({ &$refreshLivePerformanceTab })
        $propTimer.Start()

        $propWin.add_Closed({
            if ($propTimer) { $propTimer.Stop() }
            $perfQueryState.InFlight = $false
        })

        # Wire Lazy Tab Activation for DLLs and Handles
        $propTabControl.add_SelectionChanged({
            param($sender, $e)
            if ($e.OriginalSource -ne $propTabControl) { return }
            $selTab = $propTabControl.SelectedItem
            if (-not $selTab) { return }
            $tabHeader = [string]$selTab.Header
            if ($tabHeader -eq "DLLs" -and -not $tabLoadState.ModulesLoaded) {
                $tabLoadState.ModulesLoaded = $true
                & $runDeepInspect $false "Modules"
            } elseif ($tabHeader -eq "Handles" -and -not $tabLoadState.HandlesLoaded) {
                $tabLoadState.HandlesLoaded = $true
                & $runDeepInspect $false "Handles"
            } elseif ($tabHeader -eq "Performance") {
                if ($syncTreeHeaderSpacer) { & $syncTreeHeaderSpacer }
                if ($refreshLivePerformanceTab) { & $refreshLivePerformanceTab }
            }
        })

        # Wire Modal Buttons
        $propWin.FindName("BtnCopyPath").add_Click({
            if ($selectedVm.Path) { [void](&$copyToClipboardSafe $selectedVm.Path "" "") }
        })
        $propWin.FindName("BtnCopyCmd").add_Click({
            if ($selectedVm.CommandLine) { [void](&$copyToClipboardSafe $selectedVm.CommandLine "" "") }
        })
        if ($btnVerifySig) {
            $btnVerifySig.add_Click({
                if ($btnVerifySig.IsEnabled) { & $runDeepInspect $true "Core" }
            })
        }
        $propWin.FindName("BtnRefreshInspector").add_Click({
            $selTab = $propTabControl.SelectedItem
            $tabHeader = if ($selTab) { [string]$selTab.Header } else { "Image" }
            if ($tabHeader -eq "DLLs") {
                $tabLoadState.ModulesLoaded = $true
                & $runDeepInspect $false "Modules"
            } elseif ($tabHeader -eq "Handles") {
                $tabLoadState.HandlesLoaded = $true
                & $runDeepInspect $false "Handles"
            } else {
                & $runDeepInspect $false "Core"
                if ($tabHeader -eq "Performance" -and $refreshLivePerformanceTab) { & $refreshLivePerformanceTab }
            }
        })
        $btnSuspendResume.add_Click({
            if (-not $btnSuspendResume.IsEnabled) { return }
            $btnSuspendResume.IsEnabled = $false
            $act = if ($selectedVm.Status -eq "Suspended") { "ResumeProcess" } else { "SuspendProcess" }
            $cb = & {
                param($cBtn, $cAct, $cRun, $cWin)
                return ({
                    param([bool]$ok = $false)
                    if ($cWin -and -not $cWin.IsLoaded) { return }
                    $cBtn.IsEnabled = $true
                    if (-not $ok) { return }
                    $cBtn.Content = if ($cAct -eq "SuspendProcess") { "Resume" } else { "Suspend" }
                    & $cRun $false "Core"
                }.GetNewClosure())
            } $btnSuspendResume $act $runDeepInspect $propWin
            &$invokeProcessAction $act $selectedVm "Normal" $cb
        })
        $btnPropCreateDump = $propWin.FindName("BtnPropCreateDump")
        if ($btnPropCreateDump) {
            $btnPropCreateDump.add_Click({
                if ($btnPropCreateDump.ContextMenu) {
                    $btnPropCreateDump.ContextMenu.PlacementTarget = $btnPropCreateDump
                    $btnPropCreateDump.ContextMenu.IsOpen = $true
                } else {
                    &$actionCreateDump "Mini" $selectedVm
                }
            })
        }
        $menuPropMini = $propWin.FindName("MenuPropMiniDump")
        if ($menuPropMini) {
            $menuPropMini.add_Click({ &$actionCreateDump "Mini" $selectedVm })
        }
        $menuPropFull = $propWin.FindName("MenuPropFullDump")
        if ($menuPropFull) {
            $menuPropFull.add_Click({ &$actionCreateDump "Full" $selectedVm })
        }

        $gridPropHandles = $propWin.FindName("GridPropHandles")
        $ctxPropClose = $propWin.FindName("CtxPropCloseHandle")
        $ctxPropCopyName = $propWin.FindName("CtxPropCopyHandleName")
        $ctxPropCopyVal = $propWin.FindName("CtxPropCopyHandleValue")

        $closePropSelectedHandle = {
            if (-not $gridPropHandles -or -not $gridPropHandles.SelectedItem) { return }
            $sel = $gridPropHandles.SelectedItem
            $hVal = [string]$sel.Handle
            $tVal = [string]$sel.Type
            $nVal = [string]$sel.Name
            $pName = [string]$selectedVm.Name
            $pidVal = [int]$selectedVm.PID

            if ($tVal -eq "DLL" -or [string]::IsNullOrWhiteSpace($hVal) -or $hVal -eq "N/A" -or ($tVal -and $tVal.StartsWith("["))) {
                [System.Windows.MessageBox]::Show(
                    $propWin,
                    "Cannot close this handle entry ($($tVal): $nVal).",
                    "PSRPM - Close Handle",
                    [System.Windows.MessageBoxButton]::OK,
                    [System.Windows.MessageBoxImage]::Information
                ) | Out-Null
                return
            }

            $warnMsg = "WARNING: Forcibly closing an active handle in '$pName' (PID $pidVal) can cause the target process to crash or become unstable.`n`nAre you sure you want to close handle $hVal ($nVal)?"
            $confirm = [System.Windows.MessageBox]::Show(
                $propWin,
                $warnMsg,
                "PSRPM - Confirm Close Handle",
                [System.Windows.MessageBoxButton]::YesNo,
                [System.Windows.MessageBoxImage]::Warning
            )
            if ($confirm -ne [System.Windows.MessageBoxResult]::Yes) { return }

            $localGrid = $gridPropHandles
            $localSel = $sel
            $localHVal = $hVal
            $localWin = $propWin
            $closeCallback = {
                param($actionSuccess)
                if ($actionSuccess -eq $false) { return }
                $win = $localWin
                if ($win -and $win.IsLoaded) {
                    $win.Dispatcher.Invoke([Action]({
                        if ($localGrid -and $localGrid.ItemsSource) {
                            $items = $localGrid.ItemsSource
                            $removeIdx = -1
                            for ($i = $items.Count - 1; $i -ge 0; $i--) {
                                if ($items[$i] -eq $localSel -or ($items[$i].Handle -eq $localHVal)) {
                                    $removeIdx = $i
                                    break
                                }
                            }
                            if ($removeIdx -ge 0) {
                                [void]$items.RemoveAt($removeIdx)
                            }
                        }
                    }))
                }
            }.GetNewClosure()

            &$invokeProcessAction "CloseHandle" $selectedVm "Normal" $closeCallback $hVal "Mini" $tVal $nVal
        }

        $copyPropHandleName = {
            if ($gridPropHandles.SelectedItem -and $gridPropHandles.SelectedItem.Name) {
                [void](&$copyToClipboardSafe ([string]$gridPropHandles.SelectedItem.Name) "" "")
            }
        }

        if ($ctxPropClose) {
            $ctxPropClose.add_Click({ & $closePropSelectedHandle })
        }
        if ($ctxPropCopyName) {
            $ctxPropCopyName.add_Click($copyPropHandleName)
        }
        if ($ctxPropCopyVal) {
            $ctxPropCopyVal.add_Click({
                if ($gridPropHandles.SelectedItem -and $gridPropHandles.SelectedItem.Handle) {
                    [void](&$copyToClipboardSafe ([string]$gridPropHandles.SelectedItem.Handle) "" "")
                }
            })
        }
        if ($gridPropHandles) {
            $gridPropHandles.add_KeyDown({
                param($s, $e)
                $mods = [System.Windows.Input.Keyboard]::Modifiers
                $isCtrl = ($mods -band [System.Windows.Input.ModifierKeys]::Control) -ne 0
                if ($e.Key -eq [System.Windows.Input.Key]::Delete) {
                    & $closePropSelectedHandle
                    $e.Handled = $true
                } elseif ($isCtrl -and $e.Key -eq [System.Windows.Input.Key]::C) {
                    & $copyPropHandleName
                    $e.Handled = $true
                }
            })
        }

        $mkCloseOnOkCb = {
            param($cWin)
            return ({
                param([bool]$ok = $false)
                if (-not $ok) { return }
                if ($cWin -and $cWin.IsLoaded) { $cWin.Close() }
            }.GetNewClosure())
        }
        $propWin.FindName("BtnPropEndProcess").add_Click({
            $cb = &$mkCloseOnOkCb $propWin
            &$invokeProcessAction "KillProcess" $selectedVm "Normal" $cb
        })
        $propWin.FindName("BtnPropEndTree").add_Click({
            $cb = &$mkCloseOnOkCb $propWin
            &$invokeProcessAction "KillTree" $selectedVm "Normal" $cb
        })
        $propWin.FindName("BtnCloseProp").add_Click({ $propWin.Close() })

        # Trigger Initial On-Demand Core Inspection on ContentRendered (prevents D3D9 partial dirty-rect race during ShowDialog)
        &$registerChildWindow $propWin
        &$attachRenderResizeNudge $propWin
        $coreInspectState = @{ InitialCoreFired = $false }
        $propWin.add_ContentRendered({
            param($s, $e)
            if ($s -is [System.Windows.UIElement]) {
                $s.InvalidateVisual()
            }
            if (-not $coreInspectState.InitialCoreFired) {
                $coreInspectState.InitialCoreFired = $true
                & $runDeepInspect $false "Core"
            }
        })
        [void]$propWin.ShowDialog()
    }

    $window.FindName("MenuProperties").add_Click($actionShowProperties)
    if ($btnToolbarProps) {
        $btnToolbarProps.add_Click({
            if (-not $mainTabs -or $mainTabs.SelectedIndex -eq 0) { &$actionShowProperties }
        })
    }
    $window.FindName("CtxProperties").add_Click($actionShowProperties)
    $gridProcesses.add_MouseDoubleClick({
        param($sender, $e)
        $dep = [System.Windows.DependencyObject]$e.OriginalSource
        while ($dep -ne $null -and $dep -ne $gridProcesses) {
            if ($dep -is [System.Windows.FrameworkElement] -and $dep.Name -eq "BtnToggleExpander") {
                return
            }
            if ($dep -is [System.Windows.Controls.DataGridRow]) {
                &$actionShowProperties
                break
            }
            if ($dep -is [System.Windows.Media.Visual] -or $dep -is [System.Windows.Media.Media3D.Visual3D]) {
                $dep = [System.Windows.Media.VisualTreeHelper]::GetParent($dep)
            } else {
                $dep = [System.Windows.LogicalTreeHelper]::GetParent($dep)
            }
        }
    })

    # 14. In-App Target Connection / Host Switcher Modal (Ctrl+K)
    # 14. Multi-Host Session Tab Orchestration & Target Connection Manager
    $actionSelectHostTab = {
        param([Object]$targetTabVm, [Object]$engine = $engineHandle)
        if (-not $targetTabVm -or $targetTabVm -eq $script:ActiveHostTab) { return }
        if (-not $engine) { $engine = $engineHandle }

        # 1. Snapshot current active tab state into its own viewmodel
        if ($script:ActiveHostTab -and $engine -and $engine.ProcessMap) {
            $script:ActiveHostTab.ConnState          = [string]$stateContainer.ConnectionState
            $script:ActiveHostTab.EnableNetEtw       = [bool]$stateContainer.EnableNetEtw
            $script:ActiveHostTab.NetEtwCap          = [int]$stateContainer.NetEtwCap
            $script:ActiveHostTab.NetEtwEventsPerSec = [int]$stateContainer.NetEtwEventsPerSec
            $script:ActiveHostTab.NetBannerDismissedCap = [int]$script:NetBannerDismissedCap
            $script:ActiveHostTab.ProcessMap         = [System.Collections.Generic.Dictionary[int, Object]]::new($engine.ProcessMap)
            $script:ActiveHostTab.ServicesMap    = [System.Collections.Generic.Dictionary[string, Object]]::new($engine.ServicesMap)
            $script:ActiveHostTab.PidServicesMap = [System.Collections.Generic.Dictionary[int, System.Collections.Generic.List[string]]]::new($engine.PidServicesMap)
            if ($script:SaveActiveTabFeatureState) { &$script:SaveActiveTabFeatureState $script:ActiveHostTab }
            if ($engine.TelemStats -and $script:ActiveHostTab.TelemStats) {
                $script:ActiveHostTab.TelemStats.TotalWireBytes  = [long]$engine.TelemStats.TotalWireBytes
                $script:ActiveHostTab.TelemStats.TotalRawBytes   = [long]$engine.TelemStats.TotalRawBytes
                $script:ActiveHostTab.TelemStats.TotalTicks      = [long]$engine.TelemStats.TotalTicks
                $script:ActiveHostTab.TelemStats.TotalRttMs      = [long]$engine.TelemStats.TotalRttMs
                $script:ActiveHostTab.TelemStats.LastReceivedSeq = [int]$engine.TelemStats.LastReceivedSeq
            }
        }

        # 2. Switch Active Tab reference
        $script:ActiveHostTab             = $targetTabVm
        $stateContainer.ActiveTabId       = $targetTabVm.TabId
        $stateContainer.IsActiveTabLocal  = [bool]$targetTabVm.IsLocal
        $stateContainer.TargetDisplayName = $targetTabVm.Title
        $stateContainer.TransportBadge    = $targetTabVm.Transport
        $stateContainer.ConnectionState   = if ($targetTabVm.ConnState) { $targetTabVm.ConnState } elseif ($targetTabVm.IsLocal) { "LocalMode" } else { "Connected" }
        if ($engine -and $engine.ClearIconPending) {
            & $engine.ClearIconPending
        }
        $stateContainer.EnableNetEtw       = [bool]$targetTabVm.EnableNetEtw
        $stateContainer.NetEtwCap          = [int]$targetTabVm.NetEtwCap
        $stateContainer.NetEtwEventsPerSec = [int]$targetTabVm.NetEtwEventsPerSec
        $script:NetBannerDismissedCap      = [int]$targetTabVm.NetBannerDismissedCap
        if ($updateNetEtwUi) { &$updateNetEtwUi $stateContainer.NetEtwCap $stateContainer.NetEtwEventsPerSec }

        # 3. Swap process maps and per-tab telemetry accumulators into engineHandle
        $curThemeMode = if ($stateContainer.CurrentTheme) { [string]$stateContainer.CurrentTheme } elseif ([bool]$stateContainer.IsDarkTheme) { "Dark" } else { "Light" }
        $curCatHighlights = [bool]$stateContainer.EnableCategoryHighlights
        if ($engine -and $engine.TelemStats -and $targetTabVm.TelemStats) {
            $engine.TelemStats.TotalWireBytes  = [long]$targetTabVm.TelemStats.TotalWireBytes
            $engine.TelemStats.TotalRawBytes   = [long]$targetTabVm.TelemStats.TotalRawBytes
            $engine.TelemStats.TotalTicks      = [long]$targetTabVm.TelemStats.TotalTicks
            $engine.TelemStats.TotalRttMs      = [long]$targetTabVm.TelemStats.TotalRttMs
            $engine.TelemStats.LastReceivedSeq = [int]$targetTabVm.TelemStats.LastReceivedSeq
        }
        if ($engine -and $engine.ProcessMap) {
            $engine.ProcessMap.Clear()
            if ($targetTabVm.ProcessMap) {
                foreach ($kvp in $targetTabVm.ProcessMap.GetEnumerator()) {
                    $kvp.Value.EnableCategoryHighlights = $curCatHighlights
                    $kvp.Value.SetThemeMode($curThemeMode)
                    $engine.ProcessMap[$kvp.Key] = $kvp.Value
                }
            }
            if ($engine.ServicesMap) {
                $engine.ServicesMap.Clear()
                if ($targetTabVm.ServicesMap) {
                    foreach ($kvp in $targetTabVm.ServicesMap.GetEnumerator()) {
                        $engine.ServicesMap[$kvp.Key] = $kvp.Value
                    }
                }
            }
            if ($engine.PidServicesMap) {
                $engine.PidServicesMap.Clear()
                if ($targetTabVm.PidServicesMap) {
                    foreach ($kvp in $targetTabVm.PidServicesMap.GetEnumerator()) {
                        $engine.PidServicesMap[$kvp.Key] = $kvp.Value
                    }
                }
            }
        }

        # 4. Swap SummaryBar, MiniMonitorBar, Engine SummaryVm Target, and Reconcile ServicesCollection In-Place (Zero .Clear())
        if ($summaryBar)     { $summaryBar.DataContext     = $targetTabVm.SummaryVm }
        if ($miniMonitorBar) { $miniMonitorBar.DataContext = $targetTabVm.SummaryVm }
        if ($txtMiniHostName) {
            $txtMiniHostName.Text    = $targetTabVm.Title
            $txtMiniHostName.ToolTip = $targetTabVm.Title
        }
        if ($engine -and $engine.SetSummaryViewModel) {
            & $engine.SetSummaryViewModel $targetTabVm.SummaryVm
        }
        if ($null -ne $servicesCollection) {
            $desiredServices = [System.Collections.Generic.List[Object]]::new()
            if ($null -ne $targetTabVm.ServicesMap) {
                foreach ($sItem in $targetTabVm.ServicesMap.Values) {
                    $desiredServices.Add($sItem)
                }
            }
            if ($engine -and $engine.ReconcileServices) {
                & $engine.ReconcileServices $desiredServices
            } else {
                for ($si = $servicesCollection.Count - 1; $si -ge 0; $si--) {
                    $servicesCollection.RemoveAt($si)
                }
                foreach ($sItem in $desiredServices) {
                    $servicesCollection.Add($sItem)
                }
            }
            if ($updateSvcSummaryText) { &$updateSvcSummaryText }
            if ($updateSvcToolbarButtons) { &$updateSvcToolbarButtons }
        }

        # 5. Notify Runspace to switch active poll target BEFORE restoring tab-level feature commands (prevents FIFO cross-host contamination)
        if ($engine -and $engine.SendCommand) {
            $needSelectSync = ($targetTabVm.ProcessMap.Count -eq 0) -or (
                $stateContainer.ContainsKey('TabNeedsResync') -and
                $null -ne $stateContainer.TabNeedsResync -and
                [bool]$stateContainer.TabNeedsResync[[string]$targetTabVm.TabId]
            )
            $cmdSelect = @{
                CommandType        = "SelectTabSession"
                TabId              = $targetTabVm.TabId
                ForceFullSync      = $needSelectSync
                EnableNetEtw       = [bool]$targetTabVm.EnableNetEtw
                NetEtwCap          = [int]$stateContainer.NetEtwCap
                NetEtwEventsPerSec = [int]$stateContainer.NetEtwEventsPerSec
            }
            & $engine.SendCommand $cmdSelect $null
        }

        # 6. Update Tab visual highlights & feature caches
        $curThemeMode = if ($stateContainer.CurrentTheme) { [string]$stateContainer.CurrentTheme } elseif ([bool]$stateContainer.IsDarkTheme) { "Dark" } else { "Light" }
        $canClose = ($hostTabsCollection.Count -gt 1)
        foreach ($tVm in $hostTabsCollection) {
            $isAct = ($tVm -eq $targetTabVm)
            $tState = if ($isAct) { [string]$stateContainer.ConnectionState } elseif ($tVm.ConnState) { [string]$tVm.ConnState } elseif ($tVm.IsLocal) { "LocalMode" } else { "Connected" }
            $tVm.UpdateVisualState($isAct, $curThemeMode, $canClose, $tState, [bool]$stateContainer.IsPaused, $stateContainer.PollLatencyMs)
        }
        if ($script:RestoreActiveTabFeatureState) { &$script:RestoreActiveTabFeatureState $targetTabVm }

        # 7. Update Window Title & Sync Open Modeless Tool Windows
        if ($window) {
            $window.Title = "PSRPM - PowerShell Remote Process Manager [$($targetTabVm.Title)]"
        }
        if ($script:ResetFindHandleForHostChange) { &$script:ResetFindHandleForHostChange }
        if ($script:RebindActiveSysInfoWindow)   { &$script:RebindActiveSysInfoWindow $targetTabVm }
        if ($script:RefreshActiveLifetimeWin)    { & $script:RefreshActiveLifetimeWin $true }

        # 8. Refresh Tree View, Timeline & Loading Overlay instantly (< 2ms)
        if ($engine -and $engine.RefreshTree) {
            & $engine.RefreshTree
        }
        if ($engine -and $engine.RefreshTimeline) {
            & $engine.RefreshTimeline 0L $true
        }
        if ($engine -and $engine.SyncLoadingOverlay) {
            & $engine.SyncLoadingOverlay
        }
        if ($writeAuditLog) {
            &$writeAuditLog "TAB" "Switched to session tab '$($targetTabVm.Title)' ($($targetTabVm.Transport))."
        }
    }

    $actionCloseHostTab = {
        param([Object]$tabToClose)
        if (-not $tabToClose -or $hostTabsCollection.Count -le 1) { return }

        $closeIdx = $hostTabsCollection.IndexOf($tabToClose)
        if ($closeIdx -lt 0) { return }

        $wasActive = ($tabToClose -eq $script:ActiveHostTab)
        $tabId = $tabToClose.TabId

        $newActive = $null
        if ($wasActive) {
            $nextCandidateIdx = if ($closeIdx -lt ($hostTabsCollection.Count - 1)) { $closeIdx + 1 } else { $closeIdx - 1 }
            if ($nextCandidateIdx -ge 0 -and $nextCandidateIdx -lt $hostTabsCollection.Count) {
                $newActive = $hostTabsCollection[$nextCandidateIdx]
            }
        }

        $cmdClose = @{
            CommandType = "CloseTabSession"
            TabId       = $tabId
        }
        if ($newActive) {
            $cmdClose.NextTabId = $newActive.TabId
            $cmdClose.NextForceFullSync = ($newActive.ProcessMap.Count -eq 0) -or (
                $stateContainer.ContainsKey('TabNeedsResync') -and
                $null -ne $stateContainer.TabNeedsResync -and
                [bool]$stateContainer.TabNeedsResync[[string]$newActive.TabId]
            )
        }
        & $engineHandle.SendCommand $cmdClose $null
        if ($engineHandle.RemoveLifetimeStore) {
            & $engineHandle.RemoveLifetimeStore $tabId
        }

        [void]$hostTabsCollection.Remove($tabToClose)

        if ($wasActive -and $newActive) {
            &$actionSelectHostTab $newActive $engineHandle
        } else {
            $canClose = ($hostTabsCollection.Count -gt 1)
            $curThemeMode = if ($stateContainer.CurrentTheme) { [string]$stateContainer.CurrentTheme } elseif ([bool]$stateContainer.IsDarkTheme) { "Dark" } else { "Light" }
            foreach ($tVm in $hostTabsCollection) {
                $isAct = ($tVm -eq $script:ActiveHostTab)
                $tState = if ($isAct) { [string]$stateContainer.ConnectionState } elseif ($tVm.ConnState) { [string]$tVm.ConnState } elseif ($tVm.IsLocal) { "LocalMode" } else { "Connected" }
                $tVm.UpdateVisualState($isAct, $curThemeMode, $canClose, $tState, [bool]$stateContainer.IsPaused, $stateContainer.PollLatencyMs)
            }
        }
        &$writeAuditLog "TAB" "Closed session tab '$($tabToClose.Title)'."
    }

    $cycleHostTab = {
        param([int]$direction)
        if ($hostTabsCollection.Count -le 1) { return }
        $curIdx = $hostTabsCollection.IndexOf($script:ActiveHostTab)
        if ($curIdx -lt 0) { $curIdx = 0 }
        $nextIdx = ($curIdx + $direction + $hostTabsCollection.Count) % $hostTabsCollection.Count
        &$actionSelectHostTab $hostTabsCollection[$nextIdx] $engineHandle
    }

    if ($hostTabsList) {
        $hostTabsList.add_PreviewMouseLeftButtonDown({
            param($sender, $e)
            $dep = [System.Windows.DependencyObject]$e.OriginalSource
            while ($dep -ne $null -and $dep -ne $hostTabsList) {
                if ($dep -is [System.Windows.FrameworkElement] -and $dep.Name -eq "BtnCloseHostTab") {
                    $tabVm = $dep.DataContext
                    if ($tabVm) {
                        &$actionCloseHostTab $tabVm
                        $e.Handled = $true
                    }
                    break
                }
                if ($dep -is [System.Windows.FrameworkElement] -and $dep.Name -eq "TabItemBorder") {
                    $tabVm = $dep.DataContext
                    if ($tabVm) {
                        &$actionSelectHostTab $tabVm $engineHandle
                        $e.Handled = $true
                    }
                    break
                }
                if ($dep -is [System.Windows.Media.Visual] -or $dep -is [System.Windows.Media.Media3D.Visual3D]) {
                    $dep = [System.Windows.Media.VisualTreeHelper]::GetParent($dep)
                } else {
                    $dep = [System.Windows.LogicalTreeHelper]::GetParent($dep)
                }
            }
        })
        $hostTabsList.add_PreviewMouseDown({
            param($sender, $e)
            if ($e.ChangedButton -ne [System.Windows.Input.MouseButton]::Middle) { return }
            $dep = [System.Windows.DependencyObject]$e.OriginalSource
            while ($dep -ne $null -and $dep -ne $hostTabsList) {
                if ($dep -is [System.Windows.FrameworkElement] -and $dep.Name -eq "TabItemBorder") {
                    $tabVm = $dep.DataContext
                    if ($tabVm -and $hostTabsCollection.Count -gt 1) {
                        &$actionCloseHostTab $tabVm
                        $e.Handled = $true
                    }
                    break
                }
                if ($dep -is [System.Windows.Media.Visual] -or $dep -is [System.Windows.Media.Media3D.Visual3D]) {
                    $dep = [System.Windows.Media.VisualTreeHelper]::GetParent($dep)
                } else {
                    $dep = [System.Windows.LogicalTreeHelper]::GetParent($dep)
                }
            }
        })
        $hostTabsList.add_PreviewMouseRightButtonUp({
            param($sender, $e)
            $dep = [System.Windows.DependencyObject]$e.OriginalSource
            $tabBorder = $null
            $tabVm = $null
            while ($dep -ne $null -and $dep -ne $hostTabsList) {
                if ($dep -is [System.Windows.FrameworkElement] -and $dep.Name -eq "TabItemBorder") {
                    $tabBorder = $dep
                    $tabVm = $dep.DataContext
                    break
                }
                if ($dep -is [System.Windows.Media.Visual] -or $dep -is [System.Windows.Media.Media3D.Visual3D]) {
                    $dep = [System.Windows.Media.VisualTreeHelper]::GetParent($dep)
                } else {
                    $dep = [System.Windows.LogicalTreeHelper]::GetParent($dep)
                }
            }
            if (-not $tabBorder -or -not $tabVm) { return }
            $cm = [System.Windows.Controls.ContextMenu]::new()
            $cmStyle = $window.TryFindResource("ContextMenuStyle")
            if ($cmStyle) { $cm.Style = $cmStyle }

            $isActTab  = ($script:ActiveHostTab -and $script:ActiveHostTab.TabId -eq $tabVm.TabId)
            $canReconn = (-not [bool]$tabVm.IsLocal)
            $canClose  = ($hostTabsCollection -and $hostTabsCollection.Count -gt 1)

            $miRecon = [System.Windows.Controls.MenuItem]::new()
            $miRecon.Header = "_Reconnect '$($tabVm.Title)'"
            $miRecon.IsEnabled = $canReconn
            $localTabId = [string]$tabVm.TabId
            $localTabTitle = [string]$tabVm.Title
            $localEng = $engineHandle
            $localLog = $writeAuditLog
            $miRecon.add_Click({
                if ($localEng) {
                    & $localLog "CONNECT" "Reconnecting WinRM session to '$localTabTitle'..."
                    & $localEng.SendCommand @{ CommandType = "ConnectTabSession"; TabId = $localTabId } $null
                }
            }.GetNewClosure())
            [void]$cm.Items.Add($miRecon)

            $miTriage = [System.Windows.Controls.MenuItem]::new()
            $miTriage.Header = "Copy _Triage Summary (Markdown)"
            $miTriage.InputGestureText = "Ctrl+Alt+C"
            $miTriage.IsEnabled = $isActTab
            $localCopyTr = $actionCopyTriageSummary
            $miTriage.add_Click({
                if ($localCopyTr) { & $localCopyTr }
            }.GetNewClosure())
            [void]$cm.Items.Add($miTriage)

            $miDumps = [System.Windows.Controls.MenuItem]::new()
            $miDumps.Header = "Manage _Memory Dumps..."
            $miDumps.IsEnabled = $isActTab
            $localDumpMgr = $actionShowDumpManager
            $miDumps.add_Click({
                if ($localDumpMgr) { & $localDumpMgr "" }
            }.GetNewClosure())
            [void]$cm.Items.Add($miDumps)

            if ($hostTabsCollection -and $hostTabsCollection.Count -gt 1) {
                $miFleet = [System.Windows.Controls.MenuItem]::new()
                $miFleet.Header = "_Fleet Check All Tabs"
                $miFleet.InputGestureText = "Ctrl+F5"
                $localFleetFn = $actionFleetCheckTabs
                $miFleet.add_Click({
                    if ($localFleetFn) { & $localFleetFn }
                }.GetNewClosure())
                [void]$cm.Items.Add($miFleet)
            }

            [void]$cm.Items.Add([System.Windows.Controls.Separator]::new())

            $miClose = [System.Windows.Controls.MenuItem]::new()
            $miClose.Header = "_Close Tab"
            $miClose.InputGestureText = "Ctrl+W"
            $miClose.IsEnabled = $canClose
            $localCloseFn = $actionCloseHostTab
            $localTabRef  = $tabVm
            $miClose.add_Click({
                if ($localCloseFn -and $localTabRef) { & $localCloseFn $localTabRef }
            }.GetNewClosure())
            [void]$cm.Items.Add($miClose)

            $cm.PlacementTarget = $tabBorder
            $cm.IsOpen = $true
            $e.Handled = $true
        })
        $hostTabsList.add_KeyDown({
            param($sender, $e)
            $fe = $e.OriginalSource -as [System.Windows.FrameworkElement]
            if (-not $fe -or $fe.Name -ne "TabItemBorder") { return }
            $tabVm = $fe.DataContext
            if (-not $tabVm) { return }
            if ($e.Key -eq [System.Windows.Input.Key]::Return -or $e.Key -eq [System.Windows.Input.Key]::Space) {
                &$actionSelectHostTab $tabVm $engineHandle
                $e.Handled = $true
            } elseif ($e.Key -eq [System.Windows.Input.Key]::Delete -and $hostTabsCollection.Count -gt 1) {
                &$actionCloseHostTab $tabVm
                $e.Handled = $true
            }
        })
    }

    $syncTargetSwitchUi = {
        param($tabObj)
        $stateContainer.EnableNetEtw = $false
        $stateContainer.NetEtwCap = 0
        $stateContainer.NetEtwEventsPerSec = 0
        if ($updateNetEtwUi) { & $updateNetEtwUi 0 0 }
        if ($tabObj) {
            $tabObj.ComputerName = $stateContainer.TargetDisplayName
            $tabObj.Title        = $stateContainer.TargetDisplayName
            $tabObj.Transport    = $stateContainer.TransportBadge
            $tabObj.IsLocal      = ($stateContainer.ConnectionState -eq "LocalMode")
            $tabObj.ConnState    = [string]$stateContainer.ConnectionState
            if ($tabObj.IsLocal) {
                $tabObj.Port   = 0
                $tabObj.UseSSL = $false
            }
            if ($tabObj.TelemStats) {
                $tabObj.TelemStats.TotalWireBytes  = 0L
                $tabObj.TelemStats.TotalRawBytes   = 0L
                $tabObj.TelemStats.TotalTicks      = 0L
                $tabObj.TelemStats.TotalRttMs      = 0L
                $tabObj.TelemStats.LastReceivedSeq = 0
            }
            if ($refreshAllHostTabVisuals) { &$refreshAllHostTabVisuals }
        }
        $window.Title = "PSRPM - PowerShell Remote Process Manager [$($stateContainer.TargetDisplayName)]"
        if ($script:ResetActiveTabFeatureState) { &$script:ResetActiveTabFeatureState $tabObj }
        if ($script:ResetFindHandleForHostChange) { &$script:ResetFindHandleForHostChange }
        if ($script:RebindActiveSysInfoWindow)   { &$script:RebindActiveSysInfoWindow $tabObj }
        if ($script:ActiveLifetimeWin -and $script:ActiveLifetimeWin.IsLoaded -and $script:LifetimeWinState) {
            $script:LifetimeWinState.FocusKey      = ""
            $script:LifetimeWinState.LastTabId     = ""
            $script:LifetimeWinState.LastStoreGen  = -1
            $script:LifetimeWinState.LastLiveCount = -1
            if ($script:LifetimeWinState.TxtSearch -and $script:LifetimeWinState.TxtSearch.Text) {
                $script:LifetimeWinState.TxtSearch.Text = ""
            }
            $script:ActiveLifetimeWin.Title = "Process Lifetime Tree [$($stateContainer.TargetDisplayName)]"
            if ($script:RefreshActiveLifetimeWin) {
                & $script:RefreshActiveLifetimeWin $true
            }
        }
    }

    # Helper: Instantiate HostTabItemViewModel in Module Scope (Prevents DynamicModule class resolution errors)
    $fnCreateHostTabVm = {
        param([string]$tabId, [string]$compName, [string]$title, [string]$transport, [bool]$isLocal)
        $newSumVm = [SystemSummaryViewModel]::new()
        $newSumVm.SetPollingIntervalMs([int]$stateContainer.IntervalMs)
        return [HostTabItemViewModel]::new($tabId, $compName, $title, $transport, $isLocal, $newSumVm)
    }

    $actionConnectDialog = {
        param([bool]$forceNewTab = $false)
        $cBytes = [System.IO.File]::ReadAllBytes($connXamlPath)
        $msConn = [System.IO.MemoryStream]::new($cBytes)
        $connWin = [System.Windows.Markup.XamlReader]::Load($msConn)
        $msConn.Close()

        $connWin.Owner = $window
        if ($appIconFrame) { $connWin.Icon = $appIconFrame }
        &$syncDialogThemeBrushes $connWin

        $rbRemote      = $connWin.FindName("RbRemoteHost")
        $rbLocal       = $connWin.FindName("RbLocalOnly")
        $gridInputs    = $connWin.FindName("GridRemoteInputs")
        $txtComp       = $connWin.FindName("TxtConnectComputer")
        $cmbRecent     = $connWin.FindName("CmbRecentHosts")
        $chkSaveRecent = $connWin.FindName("ChkSaveRecentHost")
        $cmbGroups     = $connWin.FindName("CmbHostGroups")
        $btnLoadGrp    = $connWin.FindName("BtnLoadHostGroup")
        $btnSaveGrp    = $connWin.FindName("BtnSaveHostGroup")
        $btnDelGrp     = $connWin.FindName("BtnDelHostGroup")
        $chkSsl        = $connWin.FindName("ChkUseSSL")
        $txtPort       = $connWin.FindName("TxtConnectPort")
        $btnPickCred   = $connWin.FindName("BtnPickCredential")
        $txtCredStatus = $connWin.FindName("TxtCredStatus")
        $chkOpenNewTab = $connWin.FindName("ChkOpenInNewTab")
        $bdConnectErr  = $connWin.FindName("BdConnectError")
        $txtConnectErr = $connWin.FindName("TxtConnectError")
        $btnRunDiag    = $connWin.FindName("BtnRunConnectDiag")
        $btnCopyFix    = $connWin.FindName("BtnCopyDiagFix")
        $txtDiagRes    = $connWin.FindName("TxtConnectDiagResult")
        $txtConnProg   = $connWin.FindName("TxtConnectProgress")
        $btnSubmit     = $connWin.FindName("BtnConnectSubmit")
        $groupPanel    = $connWin.FindName("BdHostGroups")
        $winrmOptions  = $connWin.FindName("ExpConnectionOptions")

        $hostsPath = Get-PSRPMHostsPath
        $hostsStoreState = @{ Store = (Read-PSRPMHostsStore -Path $hostsPath); SuppressSelect = $false }
        $hostsLocation = if ($hostsPath) { "Stored on this computer:`n$hostsPath" } else { "Host storage is unavailable." }
        $cmbRecent.ToolTip = "Restore settings for one of the last 20 hosts you chose to remember. Connection times are shown in local time.`n`n$hostsLocation"
        $cmbGroups.ToolTip = "Choose a saved group of computers.`n`n$hostsLocation"
        $chkSaveRecent.ToolTip = "Save this host and its transport settings after connecting successfully. Credentials are never saved.`n`n$hostsLocation"
        $chkSaveRecent.IsChecked = [bool]$stateContainer.RememberRecentHosts
        $saveRecentHost = ${function:Add-PSRPMRecentHost}
        $diagRunState    = @{ Gen = 0; FixCmd = ""; ActivePs = $null; ActiveRs = $null }

        $refreshHostCombos = {
            $hostsStoreState.SuppressSelect = $true
            try {
                if ($cmbRecent) {
                    $cmbRecent.Items.Clear()
                    $recentPrompt = if ($hostsStoreState.Store.Recent.Count -gt 0) { "Choose a recent host..." } else { "No recent hosts" }
                    [void]$cmbRecent.Items.Add($recentPrompt)
                    foreach ($r in $hostsStoreState.Store.Recent) {
                        $recentLabel = [string]$r['Host']
                        $lastConnected = [DateTimeOffset]::MinValue
                        if ([DateTimeOffset]::TryParse([string]$r['LastUsedUtc'], [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$lastConnected)) {
                            $recentLabel += "  |  " + $lastConnected.ToLocalTime().ToString("g")
                        }
                        [void]$cmbRecent.Items.Add($recentLabel)
                    }
                    $cmbRecent.SelectedIndex = 0
                    $cmbRecent.IsEnabled = ($hostsStoreState.Store.Recent.Count -gt 0)
                }
                if ($cmbGroups) {
                    $cmbGroups.Items.Clear()
                    if ($hostsStoreState.Store.Groups.Count -eq 0) {
                        [void]$cmbGroups.Items.Add("(No saved groups)")
                        $cmbGroups.SelectedIndex = 0
                        if ($btnLoadGrp) { $btnLoadGrp.IsEnabled = $false }
                        if ($btnDelGrp)  { $btnDelGrp.IsEnabled  = $false }
                    } else {
                        foreach ($gk in $hostsStoreState.Store.Groups.Keys) {
                            $savedGroup = $hostsStoreState.Store.Groups[$gk]
                            $cnt = if ($savedGroup['Tabs']) { $savedGroup['Tabs'].Count } else { @($savedGroup['Hosts']).Count }
                            [void]$cmbGroups.Items.Add("$gk ($cnt)")
                        }
                        $cmbGroups.SelectedIndex = 0
                        if ($btnLoadGrp) { $btnLoadGrp.IsEnabled = $true }
                        if ($btnDelGrp)  { $btnDelGrp.IsEnabled  = $true }
                    }
                }
            } finally {
                $hostsStoreState.SuppressSelect = $false
            }
        }
        $cmbGroups.add_SelectionChanged({
            $keys = @($hostsStoreState.Store.Groups.Keys)
            $index = $cmbGroups.SelectedIndex
            $btnLoadGrp.Content = if ($index -lt 0 -or $index -ge $keys.Count) { "Load" }
                elseif ($hostsStoreState.Store.Groups[$keys[$index]]['Tabs']) { "Open tabs" }
                else { "Use names" }
        })
        &$refreshHostCombos

        if ($cmbRecent) {
            $cmbRecent.add_SelectionChanged({
                if ($hostsStoreState.SuppressSelect) { return }
                $idx = $cmbRecent.SelectedIndex
                if ($idx -le 0 -or ($idx - 1) -ge $hostsStoreState.Store.Recent.Count) { return }
                $rec = $hostsStoreState.Store.Recent[$idx - 1]
                $rbRemote.IsChecked = $true
                if ($txtComp) { $txtComp.Text = [string]$rec['Host'] }
                if ($chkSsl)  { $chkSsl.IsChecked = [bool]$rec['UseSSL'] }
                if ($txtPort) { $txtPort.Text = if ([int]$rec['Port'] -gt 0) { [string]$rec['Port'] } else { "" } }
                if ($rec.UseSSL -or $rec.Port) { $winrmOptions.IsExpanded = $true }
                $hostsStoreState.SuppressSelect = $true
                $cmbRecent.SelectedIndex = 0
                $hostsStoreState.SuppressSelect = $false
            })
        }
        if ($btnLoadGrp) {
            $btnLoadGrp.add_Click({
                if (-not $cmbGroups -or $hostsStoreState.Store.Groups.Count -eq 0) { return }
                $gKeys = @($hostsStoreState.Store.Groups.Keys)
                $gi = $cmbGroups.SelectedIndex
                if ($gi -lt 0 -or $gi -ge $gKeys.Count) { return }
                $gObj = $hostsStoreState.Store.Groups[$gKeys[$gi]]
                if ($gObj['Tabs']) {
                    $availableTabs = [System.Collections.Generic.List[Object]]::new()
                    foreach ($openTab in $hostTabsCollection) { $availableTabs.Add($openTab) }
                    $missingTabs = [System.Collections.Generic.List[Object]]::new()
                    foreach ($savedTab in $gObj['Tabs']) {
                        $matchIndex = -1
                        for ($i = 0; $i -lt $availableTabs.Count; $i++) {
                            $openTab = $availableTabs[$i]
                            if (($savedTab.IsLocal -and $openTab.IsLocal) -or
                                (-not $savedTab.IsLocal -and -not $openTab.IsLocal -and
                                 $savedTab.ComputerName -eq $openTab.ComputerName -and
                                 $savedTab.Port -eq $openTab.Port -and $savedTab.UseSSL -eq $openTab.UseSSL)) {
                                $matchIndex = $i
                                break
                            }
                        }
                        if ($matchIndex -ge 0) { $availableTabs.RemoveAt($matchIndex) } else { $missingTabs.Add($savedTab) }
                    }
                    if ($missingTabs.Count -eq 0) {
                        &$setConnectBanner $false "All tabs in '$($gKeys[$gi])' are already open."
                    } elseif (($hostTabsCollection.Count + $missingTabs.Count) -gt 10) {
                        &$setConnectBanner $true "This group needs $($missingTabs.Count) additional tabs. Close enough tabs to stay within the 10-tab limit."
                    } else {
                        & $addDormantHostTabs $missingTabs.ToArray() $credHolder.Value $hostTabsCollection $engineHandle $fnCreateHostTabVm $refreshAllHostTabVisuals $writeAuditLog
                        $connWin.Close()
                    }
                    return
                }
                if ($txtComp) { $txtComp.Text = (@($gObj['Hosts']) -join ", ") }
                if ($chkSsl)  { $chkSsl.IsChecked = [bool]$gObj['UseSSL'] }
                if ($txtPort) { $txtPort.Text = if ([int]$gObj['Port'] -gt 0) { [string]$gObj['Port'] } else { "" } }
                if ($rbRemote) { $rbRemote.IsChecked = $true }
                if ($gObj.UseSSL -or $gObj.Port) { $winrmOptions.IsExpanded = $true }
            })
        }
        if ($btnSaveGrp) {
            $btnSaveGrp.add_Click({
                $rawList = if ($txtComp) { $txtComp.Text.Trim() } else { "" }
                $openTabCount = $hostTabsCollection.Count
                $promptWin = [System.Windows.Window]::new()
                $promptWin.Title = "Save Host Group"
                $promptWin.Width = 340
                $promptWin.SizeToContent = "Height"
                $promptWin.ResizeMode = [System.Windows.ResizeMode]::NoResize
                $promptWin.WindowStartupLocation = [System.Windows.WindowStartupLocation]::CenterOwner
                $promptWin.Owner = $connWin
                $promptWin.Background = $connWin.Background
                $promptWin.Foreground = $connWin.Foreground
                $spP = [System.Windows.Controls.StackPanel]::new()
                $spP.Margin = [System.Windows.Thickness]::new(14)
                $lblP = [System.Windows.Controls.TextBlock]::new()
                $lblP.Text = "Choose a group or enter a new name"
                $lblP.Foreground = $connWin.Foreground
                $lblP.Margin = [System.Windows.Thickness]::new(0,0,0,6)
                $namePicker = [System.Windows.Controls.ComboBox]::new()
                $namePicker.IsEditable = $true
                $namePicker.IsTextSearchEnabled = $false
                $namePicker.MaxDropDownHeight = 220
                $namePicker.ToolTip = "Choose an existing group to replace its members, or enter a new name (up to 64 characters)."
                [System.Windows.Automation.AutomationProperties]::SetName($namePicker, "Group name")
                foreach ($groupName in $hostsStoreState.Store.Groups.Keys) { [void]$namePicker.Items.Add($groupName) }
                if ($namePicker.Items.Count -gt 0) { $namePicker.SelectedIndex = $cmbGroups.SelectedIndex }
                $sourcePicker = [System.Windows.Controls.ComboBox]::new()
                $sourcePicker.Margin = [System.Windows.Thickness]::new(0,8,0,0)
                [System.Windows.Automation.AutomationProperties]::SetName($sourcePicker, "Group source")
                [void]$sourcePicker.Items.Add("Open tabs ($openTabCount)")
                [void]$sourcePicker.Items.Add("Computer names from the dialog")
                $sourcePicker.SelectedIndex = if ($openTabCount -gt 1 -or $rbLocal.IsChecked -or -not $rawList) { 0 } else { 1 }
                $memberPreview = [System.Windows.Controls.TextBlock]::new()
                $memberPreview.TextWrapping = "Wrap"
                $memberPreview.Foreground = $connWin.TryFindResource("BrushTextSecondary")
                $memberPreview.Margin = [System.Windows.Thickness]::new(0,6,0,4)
                $updateMemberPreview = {
                    $memberPreview.Text = if ($sourcePicker.SelectedIndex -eq 0) {
                        ($hostTabsCollection | ForEach-Object { "$($_.ComputerName) ($($_.Transport))" }) -join [Environment]::NewLine
                    } else { $rawList }
                }
                $sourcePicker.add_SelectionChanged($updateMemberPreview)
                &$updateMemberPreview
                $btnRowP = [System.Windows.Controls.StackPanel]::new()
                $btnRowP.Orientation = [System.Windows.Controls.Orientation]::Horizontal
                $btnRowP.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Right
                $btnRowP.Margin = [System.Windows.Thickness]::new(0,12,0,0)
                $bOkP = [System.Windows.Controls.Button]::new()
                $bOkP.Width = 104; $bOkP.Height = 26; $bOkP.IsDefault = $true; $bOkP.Margin = [System.Windows.Thickness]::new(0,0,6,0)
                $bCanP = [System.Windows.Controls.Button]::new()
                $bCanP.Content = "Cancel"; $bCanP.Width = 72; $bCanP.Height = 26; $bCanP.IsCancel = $true
                $updateSaveAction = [EventHandler]{
                    $enteredName = $namePicker.Text.Trim()
                    $bOkP.IsEnabled = $enteredName.Length -gt 0 -and $enteredName.Length -le 64
                    $bOkP.Content = if ($hostsStoreState.Store.Groups.Contains($enteredName)) { "Replace group" } else { "Create group" }
                }
                $nameTextProperty = [ComponentModel.DependencyPropertyDescriptor]::FromProperty(
                    [Windows.Controls.ComboBox]::TextProperty, [Windows.Controls.ComboBox])
                $nameTextProperty.AddValueChanged($namePicker, $updateSaveAction)
                $updateSaveAction.Invoke($namePicker, [EventArgs]::Empty)
                $bOkP.add_Click({ $promptWin.DialogResult = $true })
                [void]$btnRowP.Children.Add($bOkP)
                [void]$btnRowP.Children.Add($bCanP)
                [void]$spP.Children.Add($lblP)
                [void]$spP.Children.Add($namePicker)
                [void]$spP.Children.Add($sourcePicker)
                [void]$spP.Children.Add($memberPreview)
                [void]$spP.Children.Add($btnRowP)
                $promptWin.Content = $spP
                [void]$namePicker.Focus()
                try { $confirmed = $promptWin.ShowDialog() } finally { $nameTextProperty.RemoveValueChanged($namePicker, $updateSaveAction) }
                if ($confirmed -eq $true) {
                    $gName = $namePicker.Text.Trim()
                    if (-not [string]::IsNullOrWhiteSpace($gName)) {
                        try {
                            $storeToSave = Read-PSRPMHostsStore -Path $hostsPath
                            if ($sourcePicker.SelectedIndex -eq 0) {
                                $storeToSave.Groups[$gName] = [ordered]@{ Tabs = @(Get-PSRPMStoredGroupTabs -Tabs @($hostTabsCollection)) }
                            } else {
                                $parsedG = (Resolve-PSRPMComputerTargets -ComputerName @($rawList) -MaxCount 10).Targets
                                $pN = 0
                                [void][int]::TryParse($txtPort.Text.Trim(), [ref]$pN)
                                $storeToSave.Groups[$gName] = [ordered]@{
                                    Hosts  = @($parsedG)
                                    Port   = $pN
                                    UseSSL = [bool]$chkSsl.IsChecked
                                }
                            }
                            if (-not (Save-PSRPMHostsStore -Store $storeToSave -Path $hostsPath)) {
                                throw "The host storage path is unavailable."
                            }
                            $hostsStoreState.Store = Read-PSRPMHostsStore -Path $hostsPath
                            &$refreshHostCombos
                            $savedGroupIndex = [Array]::FindIndex([string[]]@($hostsStoreState.Store.Groups.Keys), [Predicate[string]]{ param($key) $key -eq $gName })
                            if ($savedGroupIndex -ge 0) {
                                $cmbGroups.SelectedIndex = $savedGroupIndex
                                &$setConnectBanner $false "Saved group $($cmbGroups.SelectedItem)."
                            } else {
                                &$setConnectBanner $true "The group could not be saved. Check the computer names and try again."
                            }
                        } catch {
                            &$setConnectBanner $true "Could not save host group '$gName': $($_.Exception.Message)"
                        }
                    }
                }
            })
        }
        if ($btnDelGrp) {
            $btnDelGrp.add_Click({
                if (-not $cmbGroups -or $hostsStoreState.Store.Groups.Count -eq 0) { return }
                $gKeys = @($hostsStoreState.Store.Groups.Keys)
                $gi = $cmbGroups.SelectedIndex
                if ($gi -lt 0 -or $gi -ge $gKeys.Count) { return }
                $hostsStoreState.Store.Groups.Remove($gKeys[$gi])
                [void](Save-PSRPMHostsStore -Store $hostsStoreState.Store)
                &$refreshHostCombos
            })
        }

        if ($chkOpenNewTab) {
            $chkOpenNewTab.IsChecked = [bool]$forceNewTab
        }

        # Context-aware defaults: Check active tab rather than launch-time mode
        $activeIsLocal = if ($script:ActiveHostTab) { [bool]$script:ActiveHostTab.IsLocal } else { ($stateContainer.ConnectionState -eq "LocalMode") }
        if ($activeIsLocal -and -not $forceNewTab) {
            if ($rbLocal)    { $rbLocal.IsChecked = $true }
        } else {
            if ($rbRemote)   { $rbRemote.IsChecked = $true }
        }

        $txtComp.Text = if ($forceNewTab) { "" } else { $stateContainer.TargetDisplayName }
        if ($forceNewTab) { $connWin.add_ContentRendered({ [void]$txtComp.Focus() }) }
        if (-not $forceNewTab -and $script:ActiveHostTab -and -not $script:ActiveHostTab.IsLocal) {
            if ($chkSsl)  { $chkSsl.IsChecked = [bool]$script:ActiveHostTab.UseSSL }
            if ($txtPort) { $txtPort.Text = if ($script:ActiveHostTab.Port -gt 0) { [string]$script:ActiveHostTab.Port } else { "" } }
        }
        $credHolder          = @{ Value = $Credential }
        if ($Credential) { $txtCredStatus.Text = $Credential.UserName }
        $winrmOptions.IsExpanded = [bool]($Credential -or $chkSsl.IsChecked -or $txtPort.Text)
        $connectAttemptState = @{ ActiveCancelToken = $null }

        $setConnectBanner = {
            param([bool]$isError, [string]$msg, [bool]$showDiagButton = $false)
            if ($isError) {
                if ($txtConnProg) { $txtConnProg.Visibility = [System.Windows.Visibility]::Collapsed }
                if ($txtConnectErr) { $txtConnectErr.Text = $msg }
                if ($bdConnectErr) { $bdConnectErr.Visibility = [System.Windows.Visibility]::Visible }
                if ($btnRunDiag) {
                    $btnRunDiag.Visibility = if ($showDiagButton) { [System.Windows.Visibility]::Visible } else { [System.Windows.Visibility]::Collapsed }
                    $btnRunDiag.IsEnabled = $true
                }
                if (-not $showDiagButton) {
                    if ($txtDiagRes) { $txtDiagRes.Visibility = [System.Windows.Visibility]::Collapsed; $txtDiagRes.Text = "" }
                    if ($btnCopyFix) { $btnCopyFix.Visibility = [System.Windows.Visibility]::Collapsed }
                }
            } else {
                $diagRunState.Gen++
                if ($bdConnectErr) { $bdConnectErr.Visibility = [System.Windows.Visibility]::Collapsed }
                if ($btnRunDiag)   { $btnRunDiag.Visibility = [System.Windows.Visibility]::Collapsed }
                if ($btnCopyFix)   { $btnCopyFix.Visibility = [System.Windows.Visibility]::Collapsed }
                if ($txtDiagRes)   { $txtDiagRes.Visibility = [System.Windows.Visibility]::Collapsed; $txtDiagRes.Text = "" }
                if (-not [string]::IsNullOrWhiteSpace($msg) -and $txtConnProg) {
                    $txtConnProg.Text = $msg
                    $txtConnProg.Visibility = [System.Windows.Visibility]::Visible
                } elseif ($txtConnProg) {
                    $txtConnProg.Visibility = [System.Windows.Visibility]::Collapsed
                }
            }
        }
        $setConnectBusy = {
            param([bool]$busy)
            if ($btnSubmit)     { $btnSubmit.IsEnabled     = (-not $busy) }
            if ($rbRemote)      { $rbRemote.IsEnabled      = (-not $busy) }
            if ($rbLocal)       { $rbLocal.IsEnabled       = (-not $busy) }
            if ($chkOpenNewTab) { $chkOpenNewTab.IsEnabled = (-not $busy) }
            $cmbRecent.IsEnabled = ((-not $busy) -and $hostsStoreState.Store.Recent.Count -gt 0)
            if ($gridInputs)    { $gridInputs.IsEnabled    = -not $busy }
            $gridInputs.Visibility = if ($rbLocal.IsChecked) { "Collapsed" } else { "Visible" }
            $groupPanel.IsEnabled = -not $busy
        }.GetNewClosure()

        $saveRememberRecentPreference = {
            param($sender, $eventArgs)
            $stateContainer.RememberRecentHosts = [bool]$sender.IsChecked
            if ($Defaults) { return }
            try {
                $recentPrefs = Read-PSRPMPreferences
                if ($recentPrefs.HadParseError) { throw "The preferences file could not be read." }
                $recentPrefs.Preferences.RememberRecentHosts = $stateContainer.RememberRecentHosts
                [void](Save-PSRPMPreferences -Preferences $recentPrefs.Preferences -Path $recentPrefs.Path)
            } catch {
                &$writeAuditLog "WARN" "Failed to save Remember Recent hosts preference: $($_.Exception.Message)"
                &$setConnectBanner $true "Your Recent hosts choice applies for this session, but PSRPM could not save it to your preferences."
            }
        }
        $chkSaveRecent.add_Checked($saveRememberRecentPreference)
        $chkSaveRecent.add_Unchecked($saveRememberRecentPreference)

        if ($btnCopyFix) {
            $btnCopyFix.add_Click({
                if (-not [string]::IsNullOrWhiteSpace($diagRunState.FixCmd)) {
                    [void](&$copyToClipboardSafe $diagRunState.FixCmd "CLIPBOARD" "Copied WinRM diagnostic fix command.")
                    if ($txtDiagRes) { $txtDiagRes.AppendText("`r`n[Copied fix command to clipboard]") }
                }
            })
        }
        if ($btnRunDiag) {
            $btnRunDiag.add_Click({
                $rawT = if ($txtComp) { $txtComp.Text.Trim() } else { "" }
                $firstT = ($rawT.Split(',') | Select-Object -First 1).Trim()
                if ([string]::IsNullOrWhiteSpace($firstT)) { return }
                $dPort = 0
                if ($txtPort -and -not [string]::IsNullOrWhiteSpace($txtPort.Text)) { [void][int]::TryParse($txtPort.Text.Trim(), [ref]$dPort) }
                $dSsl = [bool]($chkSsl -and $chkSsl.IsChecked)

                $diagRunState.Gen++
                $myGen = $diagRunState.Gen
                if ($btnRunDiag) { $btnRunDiag.IsEnabled = $false }
                if ($btnCopyFix) { $btnCopyFix.Visibility = [System.Windows.Visibility]::Collapsed }
                if ($txtDiagRes) {
                    $txtDiagRes.Text = "Running async WinRM preflight diagnostics for '$firstT'..."
                    $txtDiagRes.Visibility = [System.Windows.Visibility]::Visible
                }

                $rsD = [runspacefactory]::CreateRunspace()
                $rsD.Open()
                $psD = [powershell]::Create()
                $psD.Runspace = $rsD
                $diagRunState.ActiveRs = $rsD
                $diagRunState.ActivePs = $psD

                $diagFnSrc = (Get-Item Function:\Test-PSRPMWinRmPreflight).ScriptBlock.ToString()
                [void]$psD.AddScript({
                    param($fnBody, $tHost, $tPort, $tSsl)
                    try {
                        $fnSb = [scriptblock]::Create($fnBody)
                        return (& $fnSb $tHost $tPort $tSsl 1500)
                    } catch {
                        return @{ Summary = "Diagnostics error: $($_.Exception.Message)"; FixCommand = "" }
                    }
                }).AddArgument($diagFnSrc).AddArgument($firstT).AddArgument($dPort).AddArgument($dSsl)
                $hndD = $psD.BeginInvoke()

                $diagTimer = [System.Windows.Threading.DispatcherTimer]::new([System.Windows.Threading.DispatcherPriority]::Background, $connWin.Dispatcher)
                $diagTimer.Interval = [TimeSpan]::FromMilliseconds(80)
                $localConnWinD = $connWin
                $localDiagSt   = $diagRunState
                $localBtnRunD  = $btnRunDiag
                $localBtnCopyD = $btnCopyFix
                $localTxtDiagD = $txtDiagRes
                $localGenD     = $myGen
                $localPsD      = $psD
                $localRsD      = $rsD
                $localHndD     = $hndD
                $localTimerD   = $diagTimer
                $diagTimer.add_Tick({
                    if (-not $localHndD.IsCompleted) { return }
                    $localTimerD.Stop()
                    $resD = $null
                    try {
                        $outD = $localPsD.EndInvoke($localHndD)
                        if ($outD -and $outD.Count -gt 0) { $resD = $outD[0] }
                    } catch {
                        $resD = @{ Summary = "Diagnostics error: $($_.Exception.Message)"; FixCommand = "" }
                    } finally {
                        try { $localPsD.Dispose() } catch {}
                        try { $localRsD.Close(); $localRsD.Dispose() } catch {}
                        if ([Object]::ReferenceEquals($localDiagSt.ActivePs, $localPsD)) { $localDiagSt.ActivePs = $null }
                        if ([Object]::ReferenceEquals($localDiagSt.ActiveRs, $localRsD)) { $localDiagSt.ActiveRs = $null }
                    }
                    if ($localConnWinD -and $localConnWinD.IsLoaded -and $localDiagSt.Gen -eq $localGenD) {
                        if ($localBtnRunD)  { $localBtnRunD.IsEnabled = $true }
                        if ($localTxtDiagD) { $localTxtDiagD.Text = if ($resD) { [string]$resD.Summary } else { "No diagnostics output." }; $localTxtDiagD.Visibility = [System.Windows.Visibility]::Visible }
                        $localDiagSt.FixCmd = if ($resD) { [string]$resD.FixCommand } else { "" }
                        if ($localBtnCopyD) {
                            $localBtnCopyD.Visibility = if (-not [string]::IsNullOrWhiteSpace($localDiagSt.FixCmd)) { [System.Windows.Visibility]::Visible } else { [System.Windows.Visibility]::Collapsed }
                        }
                    }
                }.GetNewClosure())
                $diagTimer.Start()
            })
        }

        if ($forceNewTab -and $hostTabsCollection.Count -ge 10) {
            &$setConnectBanner $true "Maximum of 10 host tabs reached. Close an existing tab or uncheck 'Open in a new Host Tab' to switch the current tab."
        }

        $rbRemote.add_Checked({ &$setConnectBusy $false; &$setConnectBanner $false "" })
        $rbLocal.add_Checked({ &$setConnectBusy $false; &$setConnectBanner $false "" })
        &$setConnectBusy $false
        if ($txtComp) { $txtComp.add_TextChanged({ &$setConnectBanner $false "" }) }
        if ($txtPort) { $txtPort.add_TextChanged({ &$setConnectBanner $false "" }) }
        if ($chkOpenNewTab) {
            $updateConnectAction = {
                $btnSubmit.Content = if ($chkOpenNewTab.IsChecked) { "Open new tab" } else { "Use current tab" }
                &$setConnectBanner $false ""
            }
            $chkOpenNewTab.add_Checked($updateConnectAction)
            $chkOpenNewTab.add_Unchecked($updateConnectAction)
            $btnSubmit.Content = if ($chkOpenNewTab.IsChecked) { "Open new tab" } else { "Use current tab" }
        }

        $btnPickCred.add_Click({
            try {
                $c = Get-Credential
                if ($c) {
                    $credHolder.Value = $c
                    $txtCredStatus.Text = $c.UserName
                }
            } catch {}
        })

        $addDormantHostTabs = {
            param([object[]]$targets, $credVal, $tabsCol, $eng, $createTabFn, $refreshTabsFn, $logFn)
            if (-not $targets) { return }
            $payloadTargets = [System.Collections.Generic.List[Object]]::new()
            foreach ($target in $targets) {
                $localTab = [bool]$target.IsLocal
                $computer = if ($localTab) { [string]$env:COMPUTERNAME } else { [string]$target.ComputerName }
                $transLabel = if ($localTab) { "LOCAL" } elseif ($target.UseSSL) { "WINRM-SSL" } else { "WINRM" }
                $dId = [guid]::NewGuid().ToString("N")
                $dVm = & $createTabFn $dId $computer $computer $transLabel $localTab
                $dVm.Port      = [int]$target.Port
                $dVm.UseSSL    = [bool]$target.UseSSL
                $dVm.ConnState = if ($localTab) { "LocalMode" } else { "NotConnected" }
                $tabsCol.Add($dVm)
                $payloadTargets.Add(@{
                    TabId        = $dId
                    ComputerName = $computer
                    Target       = $computer
                    IsLocal      = $localTab
                    Credential   = if ($localTab) { $null } else { $credVal }
                    Port         = $dVm.Port
                    UseSSL       = $dVm.UseSSL
                })
            }
            if ($refreshTabsFn) { & $refreshTabsFn }
            if ($eng -and $eng.SendCommand -and $payloadTargets.Count -gt 0) {
                & $eng.SendCommand @{
                    CommandType = "AddDormantTabs"
                    Targets     = $payloadTargets.ToArray()
                } $null
            }
            if ($logFn) {
                &$logFn "INIT" "Added $($payloadTargets.Count) inactive host tab(s). Remote connections start when selected."
            }
        }

        $btnSubmit.add_Click({
            $useLocal = [bool]$rbLocal.IsChecked
            $compRaw  = $txtComp.Text.Trim()
            if (-not $useLocal -and [string]::IsNullOrWhiteSpace($compRaw)) {
                &$setConnectBanner $true "Please enter a remote computer name or comma-separated list of host names."
                if ($txtComp) { [void]$txtComp.Focus() }
                return
            }

            $portText = $txtPort.Text.Trim()
            $portNum  = 0
            if (-not $useLocal -and -not [string]::IsNullOrWhiteSpace($portText)) {
                if (-not [int]::TryParse($portText, [ref]$portNum) -or $portNum -lt 1 -or $portNum -gt 65535) {
                    &$setConnectBanner $true "Custom WinRM port must be a number between 1 and 65535 (or leave blank for default 5985 / 5986)."
                    if ($txtPort) { [void]$txtPort.Focus() }
                    return
                }
            }
            $useSslVal = [bool]$chkSsl.IsChecked
            $openNew   = if ($chkOpenNewTab) { [bool]$chkOpenNewTab.IsChecked } else { $false }

            $parsedTargets = @()
            $extraTargets  = @()
            $compName      = ""
            if ($useLocal) {
                if ($openNew -and $hostTabsCollection.Count -ge 10) {
                    &$setConnectBanner $true "Maximum of 10 host tabs reached per window. Close a tab or uncheck 'Open in a new Host Tab'."
                    return
                }
                $compName = "$env:COMPUTERNAME"
            } else {
                try {
                    $parsedTargets = (Resolve-PSRPMComputerTargets -ComputerName @($compRaw) -MaxCount 10).Targets
                } catch {
                    &$setConnectBanner $true $_.Exception.Message
                    if ($txtComp) { [void]$txtComp.Focus() }
                    return
                }
                $newTabSlots = if ($openNew) { $parsedTargets.Count } else { $parsedTargets.Count - 1 }
                if (($hostTabsCollection.Count + $newTabSlots) -gt 10) {
                    &$setConnectBanner $true ("Maximum of 10 host tabs allowed per window (currently {0} open, trying to add {1} new tab(s))." -f $hostTabsCollection.Count, $newTabSlots)
                    if ($txtComp) { [void]$txtComp.Focus() }
                    return
                }
                $compName = [string]$parsedTargets[0]
                if ($parsedTargets.Count -gt 1) {
                    $extraTargets = @(foreach ($extraName in $parsedTargets[1..($parsedTargets.Count - 1)]) {
                        @{ ComputerName = $extraName; IsLocal = $false; Port = $portNum; UseSSL = $useSslVal }
                    })
                }
            }

            $targetLabel = if ($useLocal) { "$env:COMPUTERNAME" } else { $compName }
            $rememberRemoteHost = (-not $useLocal -and [bool]$chkSaveRecent.IsChecked)
            # GetNewClosure captures variables in this handler's scope, not the dialog's parent scope.
            $localSaveRecentHost = $saveRecentHost
            $localHostsPath = $hostsPath

            &$setConnectBusy $true
            &$setConnectBanner $false $(if ($useLocal) { "Initializing Local-Only telemetry session for '$targetLabel'..." } else { "Connecting to '$targetLabel' via WinRM..." })

            $attemptCancel = @{ Cancelled = $false }
            $connectAttemptState.ActiveCancelToken = $attemptCancel

            if ($openNew) {
                &$writeAuditLog "CONNECT" "Opening new host session tab for '$targetLabel'..."
                $newTabId = [guid]::NewGuid().ToString("N")
                $addCmd = @{
                    CommandType  = "AddTabSession"
                    TabId        = $newTabId
                    ComputerName = $compName
                    IsLocal      = $useLocal
                    Credential   = $credHolder.Value
                    Port         = $portNum
                    UseSSL       = $useSslVal
                    CancelToken  = $attemptCancel
                }

                $localConnWin      = $connWin
                $localLog          = $writeAuditLog
                $localComp         = $compName
                $localEngine       = $engineHandle
                $localTabsCol      = $hostTabsCollection
                $localActionSel    = $actionSelectHostTab
                $localCreateTabVm  = $fnCreateHostTabVm
                $localRefreshTabs  = $refreshAllHostTabVisuals
                $localAddDormant   = $addDormantHostTabs
                $localExtraTargets = $extraTargets
                $localCredVal      = $credHolder.Value
                $localPortVal      = $portNum
                $localSslVal       = $useSslVal
                $localSetBanner    = $setConnectBanner
                $localSetBusy      = $setConnectBusy
                $localAttemptState = $connectAttemptState
                $localAttemptTok   = $attemptCancel

                & $localEngine.SendCommand $addCmd ({
                    param($res)
                    try {
                        if ($localAttemptState.ActiveCancelToken -eq $localAttemptTok) {
                            $localAttemptState.ActiveCancelToken = $null
                        }
                        if (-not $localConnWin -or -not $localConnWin.IsLoaded) { return }
                        &$localSetBusy $false
                        if ($res.Success) {
                            $tabTitle = $res.Target
                            if ($res.IsLocal) {
                                $localCount = 0
                                foreach ($t in $localTabsCol) { if ($t.IsLocal) { $localCount++ } }
                                if ($localCount -gt 0) {
                                    $tabTitle = "$($res.Target) #$($localCount + 1)"
                                }
                            }

                            $newTabVm = & $localCreateTabVm $res.TabId $res.Target $tabTitle $res.Transport ([bool]$res.IsLocal)
                            $newTabVm.Port   = if ($res.IsLocal) { 0 } else { $localPortVal }
                            $newTabVm.UseSSL = if ($res.IsLocal) { $false } else { $localSslVal }
                            if ($res.ConnState) { $newTabVm.ConnState = [string]$res.ConnState }
                            $localTabsCol.Add($newTabVm)

                            try {
                                & $localActionSel $newTabVm $localEngine
                            } catch {
                                &$localLog "ERROR" "SelectTab error: $($_.Exception.Message)"
                            }

                            if ($localExtraTargets -and $localExtraTargets.Count -gt 0) {
                                & $localAddDormant $localExtraTargets $localCredVal $localTabsCol $localEngine $localCreateTabVm $localRefreshTabs $localLog
                            }

                            if ($rememberRemoteHost -and -not $res.IsLocal) {
                                try {
                                    & $localSaveRecentHost -ComputerName $localComp -Port $localPortVal -UseSSL $localSslVal -Path $localHostsPath
                                } catch {
                                    &$localLog "ERROR" "Could not save '$localComp' to Recent hosts: $($_.Exception.Message)"
                                }
                            }
                            &$localLog "CONNECT" "Connected to $($tabTitle) ($($res.Transport)) in $($res.ElapsedMs)ms."
                            $localConnWin.Close()
                        } else {
                            &$localLog "ERROR" "Failed to connect to '$localComp': $($res.Error)"
                            &$localSetBanner $true "Connection to '$localComp' failed: $($res.Error)`nTip: Run WinRM Diagnostics below, or choose 'Local Host Only'." $true
                        }
                    } catch {
                        &$localLog "ERROR" "AddTabSession UI callback error: $($_.Exception.Message)"
                        if ($localConnWin -and $localConnWin.IsLoaded) { $localConnWin.Close() }
                    }
                }.GetNewClosure())
            } else {
                &$writeAuditLog "CONNECT" "Switching target to '$targetLabel'..."
                $switchCmd = @{
                    CommandType  = "SwitchTarget"
                    ComputerName = $compName
                    IsLocal      = $useLocal
                    Credential   = $credHolder.Value
                    Port         = $portNum
                    UseSSL       = $useSslVal
                    CancelToken  = $attemptCancel
                }

                $localConnWin      = $connWin
                $localLog          = $writeAuditLog
                $localComp         = $compName
                $curTab            = $script:ActiveHostTab
                $localEngine       = $engineHandle
                $localTabsCol      = $hostTabsCollection
                $localCreateTabVm  = $fnCreateHostTabVm
                $localRefreshTabs  = $refreshAllHostTabVisuals
                $localAddDormant   = $addDormantHostTabs
                $localExtraTargets = $extraTargets
                $localCredVal      = $credHolder.Value
                $localPortVal      = $portNum
                $localSslVal       = $useSslVal
                $localSyncTargetUi = $syncTargetSwitchUi
                $localSetBanner    = $setConnectBanner
                $localSetBusy      = $setConnectBusy
                $localAttemptState = $connectAttemptState
                $localAttemptTok   = $attemptCancel

                & $engineHandle.SendCommand $switchCmd ({
                    param($res)
                    try {
                        if ($localAttemptState.ActiveCancelToken -eq $localAttemptTok) {
                            $localAttemptState.ActiveCancelToken = $null
                        }
                        if (-not $localConnWin -or -not $localConnWin.IsLoaded) { return }
                        &$localSetBusy $false
                        if ($res.Success) {
                            if ($curTab) {
                                $curTab.Port   = if ($res.Message -and $res.Message.Contains('(LOCAL)')) { 0 } else { $localPortVal }
                                $curTab.UseSSL = if ($res.Message -and $res.Message.Contains('(LOCAL)')) { $false } else { $localSslVal }
                            }
                            & $localSyncTargetUi $curTab
                            if ($localExtraTargets -and $localExtraTargets.Count -gt 0) {
                                & $localAddDormant $localExtraTargets $localCredVal $localTabsCol $localEngine $localCreateTabVm $localRefreshTabs $localLog
                            }
                            if ($rememberRemoteHost) {
                                try {
                                    & $localSaveRecentHost -ComputerName $localComp -Port $localPortVal -UseSSL $localSslVal -Path $localHostsPath
                                } catch {
                                    &$localLog "ERROR" "Could not save '$localComp' to Recent hosts: $($_.Exception.Message)"
                                }
                            }
                            &$localLog "CONNECT" $res.Message
                            $localConnWin.Close()
                        } else {
                            &$localLog "ERROR" "Failed to connect to '$localComp': $($res.Error)"
                            &$localSetBanner $true "Connection to '$localComp' failed: $($res.Error)`nTip: Run WinRM Diagnostics below, or choose 'Local Host Only'." $true
                        }
                    } catch {
                        &$localLog "ERROR" "SwitchTarget UI callback error: $($_.Exception.Message)"
                        if ($localConnWin -and $localConnWin.IsLoaded) { $localConnWin.Close() }
                    }
                }.GetNewClosure())
            }
        })

        $connWin.add_Closed({
            $diagRunState.Gen++
            $pendingTok = $connectAttemptState.ActiveCancelToken
            if ($pendingTok) {
                $pendingTok.Cancelled = $true
                $connectAttemptState.ActiveCancelToken = $null
                if ($engineHandle -and $engineHandle.SendCommand) {
                    & $engineHandle.SendCommand @{ CommandType = "CancelConnectRequest" } $null
                }
                &$writeAuditLog "CONNECT" "Cancelled pending connection attempt; active session preserved."
            }
        })
        $connWin.FindName("BtnConnectCancel").add_Click({ $connWin.Close() })
        &$registerDialogRenderFlush $connWin
        [void]$connWin.ShowDialog()
    }

    $window.FindName("MenuConnectHost").add_Click({ &$actionConnectDialog $false })
    $window.FindName("BtnConnectHost").add_Click({ &$actionConnectDialog $false })

    $menuNewHostTab = $window.FindName("MenuNewHostTab")
    if ($menuNewHostTab) { $menuNewHostTab.add_Click({ &$actionConnectDialog $true }) }

    $menuCloseHostTab = $window.FindName("MenuCloseHostTab")
    if ($menuCloseHostTab) { $menuCloseHostTab.add_Click({ &$actionCloseHostTab $script:ActiveHostTab }) }

    $menuNextHostTab = $window.FindName("MenuNextHostTab")
    if ($menuNextHostTab) { $menuNextHostTab.add_Click({ &$cycleHostTab 1 }) }

    $menuPrevHostTab = $window.FindName("MenuPrevHostTab")
    if ($menuPrevHostTab) { $menuPrevHostTab.add_Click({ &$cycleHostTab -1 }) }

    $btnAddHostTab = $window.FindName("BtnAddHostTab")
    if ($btnAddHostTab) { $btnAddHostTab.add_Click({ &$actionConnectDialog $true }) }

    if ($hostTabBar) {
        $hostTabBar.add_PreviewMouseLeftButtonDown({
            param($sender, $e)
            if ($e.ClickCount -ne 2) { return }
            $dep = [System.Windows.DependencyObject]$e.OriginalSource
            while ($null -ne $dep -and $dep -ne $hostTabBar) {
                if ($dep -is [System.Windows.Controls.Primitives.ScrollBar]) { return }
                if ($dep -is [System.Windows.FrameworkElement] -and $dep.Name -in @("TabItemBorder", "BtnCloseHostTab", "BtnAddHostTab", "BtnFleetCheck")) {
                    return
                }
                if ($dep -is [System.Windows.Media.Visual] -or $dep -is [System.Windows.Media.Media3D.Visual3D]) {
                    $dep = [System.Windows.Media.VisualTreeHelper]::GetParent($dep)
                } else {
                    $dep = [System.Windows.LogicalTreeHelper]::GetParent($dep)
                }
            }
            $e.Handled = $true
            $localConnect = $actionConnectDialog
            [void]$window.Dispatcher.BeginInvoke(
                [System.Windows.Threading.DispatcherPriority]::Input,
                [Action]({ & $localConnect $true }.GetNewClosure())
            )
        })
    }

    $menuFile           = $window.FindName("MenuFile")
    $menuHostSessions   = $window.FindName("MenuHostSessions")
    $menuReconnectHost  = $window.FindName("MenuReconnectHost")
    $menuSwitchLocal    = $window.FindName("MenuSwitchLocal")
    $menuFleetCheckTabs = $window.FindName("MenuFleetCheckTabs")

    $actionFleetCheckTabs = {
        if (-not $hostTabsCollection -or $hostTabsCollection.Count -le 1) { return }
        if ($btnFleetCheck) { $btnFleetCheck.IsEnabled = $false }
        &$writeAuditLog "FLEET" "Running one-shot Fleet Check across $($hostTabsCollection.Count) open host tab(s)..."
        $localTabs = $hostTabsCollection
        $localBtnF = $btnFleetCheck
        $localLog  = $writeAuditLog
        & $engineHandle.SendCommand @{ CommandType = "FleetCheckTabs" } ({
            param($res)
            if ($localBtnF) { $localBtnF.IsEnabled = $true }
            if (-not $res.Success -or -not $res.Results) {
                & $localLog "WARN" "Fleet Check failed: $($res.Error)"
                return
            }
            $checked = 0; $skipped = 0; $errs = 0
            foreach ($r in @($res.Results)) {
                $tabMatch = $null
                foreach ($t in $localTabs) {
                    if ([string]$t.TabId -eq [string]$r.TabId) { $tabMatch = $t; break }
                }
                if (-not $tabMatch) { continue }
                if ([bool]$r.Skipped) {
                    $skipped++
                    continue
                }
                if ([bool]$r.Success) {
                    $checked++
                    $tabMatch.SetFleetSnapshot([double]$r.CpuPct, [double]$r.RamPct, [long]$r.RamUsedMB, [long]$r.RamTotalMB, [int]$r.Procs, "")
                } else {
                    $errs++
                    $tabMatch.SetFleetSnapshot(0.0, 0.0, 0L, 0L, 0, [string]$r.Error)
                }
            }
            & $localLog "FLEET" "Fleet Check complete in $($res.ElapsedMs)ms: $checked warm tab(s) sampled, $skipped dormant/offline skipped, $errs error(s)."
        }.GetNewClosure())
    }

    if ($btnFleetCheck)      { $btnFleetCheck.add_Click({ &$actionFleetCheckTabs }) }
    if ($menuFleetCheckTabs) { $menuFleetCheckTabs.add_Click({ &$actionFleetCheckTabs }) }

    $syncHostSessionMenuState = {
        $hasMultiTabs  = ($hostTabsCollection -and $hostTabsCollection.Count -gt 1)
        $isActiveLocal = ($script:ActiveHostTab -and [bool]$script:ActiveHostTab.IsLocal)
        $curConnState  = [string]$stateContainer.ConnectionState
        $canReconnect  = (-not $isActiveLocal -and $curConnState -in @("Disconnected", "Degraded", "NotConnected"))
        if ($menuReconnectHost)  { $menuReconnectHost.IsEnabled  = $canReconnect }
        if ($menuSwitchLocal)    { $menuSwitchLocal.IsEnabled    = (-not $isActiveLocal) }
        if ($menuFleetCheckTabs) { $menuFleetCheckTabs.IsEnabled = $hasMultiTabs }
        if ($menuNextHostTab)    { $menuNextHostTab.IsEnabled    = $hasMultiTabs }
        if ($menuPrevHostTab)    { $menuPrevHostTab.IsEnabled    = $hasMultiTabs }
        if ($menuCloseHostTab)   { $menuCloseHostTab.IsEnabled   = $hasMultiTabs }
    }
    if ($menuFile)         { $menuFile.add_SubmenuOpened($syncHostSessionMenuState) }
    if ($menuHostSessions) { $menuHostSessions.add_SubmenuOpened($syncHostSessionMenuState) }
    if ($menuReconnectHost) {
        $menuReconnectHost.add_Click({
            if ($script:ActiveHostTab -and $engineHandle -and -not $script:ActiveHostTab.IsLocal) {
                &$writeAuditLog "CONNECT" "Reconnecting WinRM session to '$($script:ActiveHostTab.Title)'..."
                & $engineHandle.SendCommand @{
                    CommandType = "ConnectTabSession"
                    TabId       = $script:ActiveHostTab.TabId
                } $null
            }
        })
    }

    if ($menuSwitchLocal) {
        $menuSwitchLocal.add_Click({
        $switchLocalCmd = @{
            CommandType  = "SwitchTarget"
            ComputerName = $env:COMPUTERNAME
            IsLocal      = $true
            Credential   = $null
            Port         = 0
            UseSSL       = $false
        }
        $localLog          = $writeAuditLog
        $curTab            = $script:ActiveHostTab
        $localSyncTargetUi = $syncTargetSwitchUi
        & $engineHandle.SendCommand $switchLocalCmd ({
            param($res)
            if ($res.Success) {
                & $localSyncTargetUi $curTab
                &$localLog "CONNECT" $res.Message
            }
        }.GetNewClosure())
        })
    }

    # 15. Forensic Snapshot Exports (Pure WPF Microsoft.Win32.SaveFileDialog + Filename & CSV Formula Hardening)
    $sanitizeExportFileToken = {
        param([string]$rawToken)
        if ([string]::IsNullOrWhiteSpace($rawToken)) { return "host" }
        $clean = ($rawToken.Trim() -replace '[^a-zA-Z0-9._\-]', '_')
        $clean = ($clean -replace '_+', '_').Trim('_')
        if ([string]::IsNullOrWhiteSpace($clean)) { return "host" }
        return $clean
    }
    $neutralizeCsvCell = {
        param([Object]$val)
        if ($null -eq $val -or ($val -isnot [string])) { return $val }
        $s = [string]$val
        if ($s.Length -gt 0 -and (($s -match '^\s*[=+\-@]') -or $s[0] -eq "`t" -or $s[0] -eq "`r")) {
            return ("'" + $s)
        }
        return $s
    }
    $protectCsvRows = {
        param([Object[]]$inputRows)
        $outList = [System.Collections.Generic.List[Object]]::new()
        foreach ($r in $inputRows) {
            if ($null -eq $r) { continue }
            $h = [ordered]@{}
            foreach ($prop in $r.PSObject.Properties) {
                $h[$prop.Name] = &$neutralizeCsvCell $prop.Value
            }
            [void]$outList.Add([PSCustomObject]$h)
        }
        return $outList
    }
    $sliceHistoryTail = {
        param([double[]]$arr, [int]$maxLen)
        if ($null -eq $arr -or $arr.Length -le $maxLen) { return $arr }
        $start = $arr.Length - $maxLen
        $sub = [double[]]::new($maxLen)
        [Array]::Copy($arr, $start, $sub, 0, $maxLen)
        return $sub
    }

    $exportSnapshot = {
        param([string]$format)
        $dlg = [Microsoft.Win32.SaveFileDialog]::new()
        $tsFile = (Get-Date).ToString("yyyyMMdd_HHmmss")
        $safeTarget = &$sanitizeExportFileToken ([string]$stateContainer.TargetDisplayName)
        if ($format -eq "JSON") {
            $dlg.Filter   = "JSON Forensic Snapshot (*.json)|*.json"
            $dlg.FileName = "PSRPM_Snapshot_${safeTarget}_$tsFile.json"
        } else {
            $dlg.Filter   = "CSV Process Snapshot (*.csv)|*.csv"
            $dlg.FileName = "PSRPM_Snapshot_${safeTarget}_$tsFile.csv"
        }

        if ($dlg.ShowDialog($window) -eq $true) {
            try {
                $includeNetCols = ([int]$stateContainer.NetEtwCap -eq 1)
                if (-not $includeNetCols) {
                    foreach ($vmCheck in $engineHandle.ProcessMap.Values) {
                        if ($vmCheck.NetTotalBps -gt 0L -or $vmCheck.TreeNetTotalBps -gt 0L) {
                            $includeNetCols = $true
                            break
                        }
                    }
                }
                $rows = foreach ($vm in $engineHandle.ProcessMap.Values) {
                    if ($includeNetCols) {
                        [PSCustomObject]@{
                            PID             = $vm.PID
                            ParentPID       = $vm.ParentPID
                            Name            = $vm.Name
                            CPU             = $vm.CPU
                            TreeCPU         = $vm.TreeCPU
                            NetRxBps        = $vm.NetRxBps
                            NetTxBps        = $vm.NetTxBps
                            NetTotalBps     = $vm.NetTotalBps
                            TreeNetRxBps    = $vm.TreeNetRxBps
                            TreeNetTxBps    = $vm.TreeNetTxBps
                            TreeNetTotalBps = $vm.TreeNetTotalBps
                            PrivateBytesKB  = [Math]::Round($vm.PrivateBytes / 1024.0, 0)
                            WorkingSetKB    = [Math]::Round($vm.MemoryBytes / 1024.0, 0)
                            Threads         = $vm.Threads
                            Handles         = $vm.Handles
                            Status          = $vm.Status
                            Category        = $vm.Category
                            Arch            = $vm.Architecture
                            User            = $vm.User
                            Description     = $vm.Description
                            CompanyName     = $vm.CompanyName
                            HostedServices  = $vm.HostedServices
                            StartTime       = $vm.StartTime
                            Path            = $vm.Path
                            CommandLine     = $vm.CommandLine
                        }
                    } else {
                        [PSCustomObject]@{
                            PID            = $vm.PID
                            ParentPID      = $vm.ParentPID
                            Name           = $vm.Name
                            CPU            = $vm.CPU
                            TreeCPU        = $vm.TreeCPU
                            PrivateBytesKB = [Math]::Round($vm.PrivateBytes / 1024.0, 0)
                            WorkingSetKB   = [Math]::Round($vm.MemoryBytes / 1024.0, 0)
                            Threads        = $vm.Threads
                            Handles        = $vm.Handles
                            Status         = $vm.Status
                            Category       = $vm.Category
                            Arch           = $vm.Architecture
                            User           = $vm.User
                            Description    = $vm.Description
                            CompanyName    = $vm.CompanyName
                            HostedServices = $vm.HostedServices
                            StartTime      = $vm.StartTime
                            Path           = $vm.Path
                            CommandLine    = $vm.CommandLine
                        }
                    }
                }
                if ($format -eq "JSON") {
                    $activeSumm = if ($script:ActiveHostTab -and $script:ActiveHostTab.SummaryVm) { $script:ActiveHostTab.SummaryVm } else { $summaryVm }
                    $hCpu   = $activeSumm.GetCpuHistory360()
                    $hKern  = $activeSumm.GetKernelHistory360()
                    $hCom   = $activeSumm.GetCommitHistory360()
                    $hRam   = $activeSumm.GetRamHistory360()
                    $hIoT   = $activeSumm.GetIoTotalHistory360()
                    $hIoW   = $activeSumm.GetIoWriteHistory360()
                    $hNetR  = $activeSumm.GetNetRxHistory360()
                    $hNetT  = $activeSumm.GetNetTxHistory360()
                    $hist360 = [PSCustomObject]@{
                        Cpu          = $hCpu
                        Kernel       = $hKern
                        CommitCharge = $hCom
                        RamPhysical  = $hRam
                        IoTotal      = $hIoT
                        IoWrite      = $hIoW
                        NetRx        = $hNetR
                        NetTx        = $hNetT
                    }
                    $hist240 = [PSCustomObject]@{
                        Cpu          = (&$sliceHistoryTail $hCpu  240)
                        Kernel       = (&$sliceHistoryTail $hKern 240)
                        CommitCharge = (&$sliceHistoryTail $hCom  240)
                        RamPhysical  = (&$sliceHistoryTail $hRam  240)
                        IoTotal      = (&$sliceHistoryTail $hIoT  240)
                        IoWrite      = (&$sliceHistoryTail $hIoW  240)
                        NetRx        = (&$sliceHistoryTail $hNetR 240)
                        NetTx        = (&$sliceHistoryTail $hNetT 240)
                    }
                    $hist120 = [PSCustomObject]@{
                        Cpu          = (&$sliceHistoryTail $hCpu  120)
                        Kernel       = (&$sliceHistoryTail $hKern 120)
                        CommitCharge = (&$sliceHistoryTail $hCom  120)
                        RamPhysical  = (&$sliceHistoryTail $hRam  120)
                        IoTotal      = (&$sliceHistoryTail $hIoT  120)
                        IoWrite      = (&$sliceHistoryTail $hIoW  120)
                        NetRx        = (&$sliceHistoryTail $hNetR 120)
                        NetTx        = (&$sliceHistoryTail $hNetT 120)
                    }
                    $activeTabKey = [string]$stateContainer.ActiveTabId
                    $ltStoreForExport = if ($engineHandle -and $engineHandle.LifetimeStores -and $engineHandle.LifetimeStores.ContainsKey($activeTabKey)) {
                        $engineHandle.LifetimeStores[$activeTabKey]
                    } else {
                        $null
                    }
                    $capStartUtcStr = ""
                    $exitedExportArr = @()
                    if ($ltStoreForExport) {
                        if ($ltStoreForExport.CaptureStartFt -gt 0L) {
                            try { $capStartUtcStr = [DateTime]::FromFileTimeUtc([long]$ltStoreForExport.CaptureStartFt).ToString("o") } catch {}
                        }
                        if ($ltStoreForExport.Exited -and $ltStoreForExport.Exited.Count -gt 0) {
                            $ltHostNow = if ($engineHandle.TimelineClock -and $engineHandle.TimelineClock.NowFileTime -gt 0L) {
                                [long]$engineHandle.TimelineClock.NowFileTime
                            } else {
                                [long]$ltStoreForExport.LastSeenFt
                            }
                            $ltRes = Get-PSRPMLifetimeRows -ProcessMap $null -Store $ltStoreForExport -OnlyRunning $false -ScaleToDisplayed $false -HostNowFt $ltHostNow
                            $exitedExportArr = @(ConvertTo-PSRPMLifetimeExportRows -Rows $ltRes.Rows)
                        }
                    }
                    $exportPkg = [PSCustomObject]@{
                        Target          = $stateContainer.TargetDisplayName
                        ExportTimeUtc   = [System.DateTime]::UtcNow.ToString("o")
                        CaptureStartUtc = $capStartUtcStr
                        SystemSummary   = [PSCustomObject]@{
                            CpuPercent      = [Math]::Round($activeSumm.CpuUsage, 2)
                            KernelPercent   = [Math]::Round($activeSumm.KernelCpuUsage, 2)
                            CommitChargeMB  = $activeSumm.CommitUsedMB
                            CommitLimitMB   = $activeSumm.CommitLimitMB
                            PhysicalTotalMB = $activeSumm.RamTotalMB
                            PhysicalUsedMB  = $activeSumm.RamUsedMB
                            PhysicalAvailMB = [Math]::Max(0L, ($activeSumm.RamTotalMB - $activeSumm.RamUsedMB))
                            ProcessCount    = $activeSumm.ProcessCount
                            ThreadCount     = $activeSumm.ThreadCount
                            HandleCount     = $activeSumm.HandleCount
                            History360      = $hist360
                            History240      = $hist240
                            History120      = $hist120
                        }
                        Processes       = $rows
                        ExitedProcesses = $exitedExportArr
                    }
                    $exportPkg | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $dlg.FileName -Encoding UTF8
                } else {
                    (&$protectCsvRows @($rows)) | Export-Csv -LiteralPath $dlg.FileName -NoTypeInformation -Encoding UTF8
                }
                &$writeAuditLog "EXPORT" "Exported $($rows.Count) processes ($format) to '$($dlg.FileName)'."
            } catch {
                [System.Windows.MessageBox]::Show($window, "Failed to export snapshot:`n$($_.Exception.Message)", "PSRPM - Export Error", [System.Windows.MessageBoxButton]::OK, [System.Windows.MessageBoxImage]::Error) | Out-Null
            }
        }
    }

    $actionCopyTriageSummary = {
        $activeSumm = if ($engineHandle -and $engineHandle.SummaryVm) { $engineHandle.SummaryVm } else { $summaryVm }
        $pMap       = if ($engineHandle) { $engineHandle.ProcessMap } else { $null }
        $sMap       = if ($engineHandle) { $engineHandle.ServicesMap } else { $null }
        $baseLbl    = if ($txtBaselineLabel) { [string]$txtBaselineLabel.Text } else { "" }
        $mdText = Format-PSRPMTriageSummary `
            -TargetName ([string]$stateContainer.TargetDisplayName) `
            -Transport ([string]$stateContainer.TransportBadge) `
            -PollLatencyMs ([int]$stateContainer.PollLatencyMs) `
            -SummaryVm $activeSumm `
            -ProcessMap $pMap `
            -ServicesMap $sMap `
            -HasBaseline ([bool]$stateContainer.HasBaseline) `
            -BaselineLabel $baseLbl
        $lineCnt = ($mdText -split "`r?`n").Count
        if (&$copyToClipboardSafe $mdText "CLIPBOARD" "Copied Triage Summary ($lineCnt lines) for '$($stateContainer.TargetDisplayName)' to clipboard.") {
            $statusCtrl = $window.FindName("StatusText")
            if ($statusCtrl) { $statusCtrl.Text = "Copied triage summary ($lineCnt lines) for $($stateContainer.TargetDisplayName) to clipboard." }
        }
    }

    $menuCopyTriage = $window.FindName("MenuCopyTriageSummary")
    if ($menuCopyTriage) { $menuCopyTriage.add_Click($actionCopyTriageSummary) }
    $window.FindName("MenuExportCsv").add_Click({ &$exportSnapshot "CSV" })
    $window.FindName("MenuExportJson").add_Click({ &$exportSnapshot "JSON" })
    $window.FindName("MenuExit").add_Click({ $window.Close() })

    # 15B. System Information Window & Interactive Graph Hover Telemetry
    $script:ActiveSysInfoWin    = $null
    $script:ActiveSysHoverState = $null

    $syncHoverTipBrushes = {
        param($tt, $resSource)
        if (-not $tt -or -not $resSource) { return }
        if ($resSource -is [System.Windows.Window]) { $resSource = $resSource.Resources }
        if (-not $resSource -or -not ($resSource -is [System.Collections.IDictionary])) { return }
        if ($resSource.Contains("BrushSurfaceBg"))   { $tt.Background  = $resSource["BrushSurfaceBg"] }
        if ($resSource.Contains("BrushTextPrimary")) { $tt.Foreground  = $resSource["BrushTextPrimary"] }
        if ($resSource.Contains("BrushAccent"))      { $tt.BorderBrush = $resSource["BrushAccent"] }
    }

    $createHoverTip = {
        param($ownerWin)
        $tt = [System.Windows.Controls.ToolTip]::new()
        $tt.Placement       = [System.Windows.Controls.Primitives.PlacementMode]::Relative
        $tt.HasDropShadow   = $true
        $tt.Padding         = [System.Windows.Thickness]::new(8, 5, 8, 5)
        $tt.BorderThickness = [System.Windows.Thickness]::new(1)
        $tt.FontFamily      = [System.Windows.Media.FontFamily]::new("Segoe UI")
        $tt.FontSize        = 11.5
        if ($ownerWin -and $ownerWin.Resources) {
            if ($ownerWin.Resources.Contains("BrushSurfaceBg"))   { $tt.Background  = $ownerWin.Resources["BrushSurfaceBg"] }
            if ($ownerWin.Resources.Contains("BrushTextPrimary")) { $tt.Foreground  = $ownerWin.Resources["BrushTextPrimary"] }
            if ($ownerWin.Resources.Contains("BrushAccent"))      { $tt.BorderBrush = $ownerWin.Resources["BrushAccent"] }
        }
        return $tt
    }

    $findVisualAncestorByTag = {
        param($obj, [string]$tagName)
        $cur = $obj
        while ($null -ne $cur) {
            if ($cur -is [System.Windows.FrameworkElement] -and ([string]$cur.Tag -eq $tagName)) {
                return $cur
            }
            if ($cur -is [System.Windows.Media.Visual] -or $cur -is [System.Windows.Media.Media3D.Visual3D]) {
                $cur = [System.Windows.Media.VisualTreeHelper]::GetParent($cur)
            } elseif ($cur -is [System.Windows.FrameworkContentElement]) {
                $cur = $cur.Parent
            } else {
                break
            }
        }
        return $null
    }

    $findVisualChildByTag = {
        param($root, [string]$tagName)
        if ($null -eq $root) { return $null }
        $queue = [System.Collections.Generic.Queue[Object]]::new()
        $queue.Enqueue($root)
        while ($queue.Count -gt 0) {
            $node = $queue.Dequeue()
            if ($node -is [System.Windows.FrameworkElement] -and ([string]$node.Tag -eq $tagName)) {
                return $node
            }
            if ($node -is [System.Windows.Media.Visual] -or $node -is [System.Windows.Media.Media3D.Visual3D]) {
                $cnt = [System.Windows.Media.VisualTreeHelper]::GetChildrenCount($node)
                for ($ci = 0; $ci -lt $cnt; $ci++) {
                    $queue.Enqueue([System.Windows.Media.VisualTreeHelper]::GetChild($node, $ci))
                }
            }
        }
        return $null
    }

    $closeHoverState = {
        param($hoverState)
        if (-not $hoverState) { return }
        if ($hoverState.ActiveEntry -and $hoverState.ActiveEntry.Crosshair) {
            $hoverState.ActiveEntry.Crosshair.Visibility = [System.Windows.Visibility]::Collapsed
        }
        if ($hoverState.ActiveCoreCrosshair) {
            $hoverState.ActiveCoreCrosshair.Visibility = [System.Windows.Visibility]::Collapsed
            $hoverState.ActiveCoreCrosshair = $null
        }
        $hoverState.ActiveEntry = $null
        if ($hoverState.ToolTip -and $hoverState.ToolTip.IsOpen) {
            $hoverState.ToolTip.IsOpen = $false
        }
    }

    $renderChartHoverAt = {
        param($hoverState, $entry, $ptSurface, $ptBorder, $syncTipFn)
        if (-not $hoverState -or -not $entry -or -not $entry.Border) { return }
        $summVm = if ($hoverState.DataSourceElement) { $hoverState.DataSourceElement.DataContext } else { $null }
        if (-not $summVm) { return }

        $tipText = ""
        if ($entry.IsStrip) {
            $tipText = $summVm.GetGraphHoverInfo("Net", 359, $false) + "`nDouble-click for Network tab"
        } else {
            $surf = $entry.Surface
            if (-not $surf) { return }
            $surfW = if ($surf.Width -gt 0 -and -not [double]::IsNaN($surf.Width)) { [double]$surf.Width } else { [double]$surf.ActualWidth }
            if ($surfW -le 1.0) { return }

            $count = if ($entry.IsCore) {
                60
            } elseif ($entry.IsMini) {
                30
            } elseif ($summVm -and $summVm.PSObject.Methods['GetActiveChartWindowCount']) {
                [int]$summVm.GetActiveChartWindowCount()
            } else {
                360
            }
            $clampedX = [Math]::Max(0.0, [Math]::Min($surfW, [double]$ptSurface.X))
            $frac = $clampedX / $surfW
            $idx  = [int][Math]::Round($frac * [double]($count - 1))
            $snapX = ($idx / [double][Math]::Max(1, $count - 1)) * $surfW
            $lineX = [Math]::Max(0.5, [Math]::Min($surfW - 0.5, $snapX))

            if ($entry.Crosshair) {
                $entry.Crosshair.X1 = $lineX
                $entry.Crosshair.X2 = $lineX
                if ($entry.Crosshair.Visibility -ne [System.Windows.Visibility]::Visible) {
                    $entry.Crosshair.Visibility = [System.Windows.Visibility]::Visible
                }
            }

            if ($entry.IsCore) {
                $tipText = $summVm.GetCoreHoverInfo($entry.CoreVm, $idx)
            } elseif ($entry.IsMini) {
                $tipText = $summVm.GetGraphHoverInfo([string]$entry.ChartKey, $idx, $true)
                if ($entry.FooterHint) { $tipText += "`n$($entry.FooterHint)" }
            } else {
                $rawIdx = [Math]::Max(0, (360 - $count) + $idx)
                $tipText = $summVm.GetGraphHoverInfo([string]$entry.ChartKey, $rawIdx, $false)
                if ($entry.FooterHint) { $tipText += "`n$($entry.FooterHint)" }
            }
        }

        if ([string]::IsNullOrWhiteSpace($tipText)) { return }
        $tt = $hoverState.ToolTip
        if (-not $tt) { return }
        $resDict = if ($hoverState.ResourceWindow) { $hoverState.ResourceWindow.Resources } else { $null }
        & $syncTipFn $tt $resDict
        $tt.PlacementTarget  = $entry.Border
        $tt.Content          = $tipText
        $tt.HorizontalOffset = [double]$ptBorder.X + 14.0
        $tt.VerticalOffset   = [double]$ptBorder.Y + 18.0
        if (-not $tt.IsOpen) { $tt.IsOpen = $true }
    }

    $bindChartHover = {
        param($hoverState, $border, $surface, $crosshair, [string]$chartKey, [bool]$isMini, [bool]$isStrip, [string]$footerHint)
        if (-not $hoverState -or -not $border) { return }
        $entry = @{
            Border     = $border
            Surface    = $surface
            Crosshair  = $crosshair
            ChartKey   = $chartKey
            IsMini     = $isMini
            IsCore     = $false
            IsStrip    = $isStrip
            CoreVm     = $null
            FooterHint = $footerHint
        }

        $localState    = $hoverState
        $localEntry    = $entry
        $localRender   = $renderChartHoverAt
        $localSyncTip  = $syncHoverTipBrushes
        $localClose    = $closeHoverState

        $border.add_MouseMove({
            param($s, $e)
            $ptBorder  = $e.GetPosition($localEntry.Border)
            $ptSurface = if ($localEntry.Surface) { $e.GetPosition($localEntry.Surface) } else { $ptBorder }
            if ($localState.ActiveCoreCrosshair) {
                $localState.ActiveCoreCrosshair.Visibility = [System.Windows.Visibility]::Collapsed
                $localState.ActiveCoreCrosshair = $null
            }
            if ($localState.ActiveEntry -and ($localState.ActiveEntry.Border -ne $localEntry.Border) -and $localState.ActiveEntry.Crosshair) {
                $localState.ActiveEntry.Crosshair.Visibility = [System.Windows.Visibility]::Collapsed
            }
            $localState.ActiveEntry  = $localEntry
            $localState.LastPtSurface = $ptSurface
            $localState.LastPtBorder  = $ptBorder
            & $localRender $localState $localEntry $ptSurface $ptBorder $localSyncTip
        }.GetNewClosure())

        $border.add_MouseLeave({
            param($s, $e)
            if ($localEntry.Crosshair) {
                $localEntry.Crosshair.Visibility = [System.Windows.Visibility]::Collapsed
            }
            if ($localState.ActiveEntry -and ($localState.ActiveEntry.Border -eq $localEntry.Border)) {
                & $localClose $localState
            }
        }.GetNewClosure())
    }

    $mainHoverState = @{
        ToolTip             = (& $createHoverTip $window)
        DataSourceElement   = $summaryBar
        ResourceWindow      = $window
        ActiveEntry         = $null
        ActiveCoreCrosshair = $null
        LastPtSurface       = [System.Windows.Point]::new(0, 0)
        LastPtBorder        = [System.Windows.Point]::new(0, 0)
    }
    $window.add_Deactivated({ & $closeHoverState $mainHoverState }.GetNewClosure())
    $window.add_StateChanged({
        if ($window.WindowState -eq [System.Windows.WindowState]::Minimized) {
            & $closeHoverState $mainHoverState
        }
    }.GetNewClosure())

    $actionShowSystemInfo = {
        param([int]$initialTabIndex = 0)
        if ($script:ActiveSysInfoWin -and $script:ActiveSysInfoWin.IsLoaded) {
            $tcExisting = $script:ActiveSysInfoWin.FindName("SysInfoTabControl")
            if ($tcExisting -and $initialTabIndex -ge 0 -and $initialTabIndex -lt $tcExisting.Items.Count) {
                $tcExisting.SelectedIndex = $initialTabIndex
            }
            if ($script:ActiveSysInfoWin.WindowState -eq [System.Windows.WindowState]::Minimized) {
                $script:ActiveSysInfoWin.WindowState = [System.Windows.WindowState]::Normal
            }
            [void]$script:ActiveSysInfoWin.Activate()
            return
        }

        $sBytes = [System.IO.File]::ReadAllBytes($sysInfoXamlPath)
        $msSys  = [System.IO.MemoryStream]::new($sBytes)
        $sysWin = [System.Windows.Markup.XamlReader]::Load($msSys)
        $msSys.Close()

        $activeSumm = if ($script:ActiveHostTab -and $script:ActiveHostTab.SummaryVm) { $script:ActiveHostTab.SummaryVm } else { $summaryVm }
        $sysWin.Owner       = $window
        if ($appIconFrame) { $sysWin.Icon = $appIconFrame }
        $sysWin.Title       = "System Information [$($stateContainer.TargetDisplayName)]"
        $sysWin.DataContext = $activeSumm

        # Propagate active theme resources from main window
        &$syncDialogThemeBrushes $sysWin
        $activeSumm.IsSysInfoOpen = $true
        $activeSumm.RefreshSysInfoGraphs()
        if ($activeSumm.ShowOneGraphPerCpu) {
            foreach ($cg in $activeSumm.CoreGraphs) { $cg.BuildCoreGeometry() }
        }

        $tcSys = $sysWin.FindName("SysInfoTabControl")
        if ($tcSys -and $initialTabIndex -ge 0 -and $initialTabIndex -lt $tcSys.Items.Count) {
            $tcSys.SelectedIndex = $initialTabIndex
        }

        $sysHoverState = @{
            ToolTip             = (& $createHoverTip $sysWin)
            DataSourceElement   = $sysWin
            ResourceWindow      = $sysWin
            ActiveEntry         = $null
            ActiveCoreCrosshair = $null
            LastPtSurface       = [System.Windows.Point]::new(0, 0)
            LastPtBorder        = [System.Windows.Point]::new(0, 0)
        }
        $script:ActiveSysHoverState = $sysHoverState

        if ($tcSys) {
            $localCloseTabHover = $closeHoverState
            $localTabState      = $sysHoverState
            $tcSys.add_SelectionChanged({ & $localCloseTabHover $localTabState }.GetNewClosure())
        }
        $localDeactClose = $closeHoverState
        $localDeactState = $sysHoverState
        $sysWin.add_Deactivated({ & $localDeactClose $localDeactState }.GetNewClosure())

        $qCpu    = $sysWin.FindName("QuadCpu")
        $qCommit = $sysWin.FindName("QuadCommit")
        $qRam    = $sysWin.FindName("QuadRam")
        $qIo     = $sysWin.FindName("QuadIo")
        if ($qCpu -and $tcSys) {
            $qCpu.add_MouseLeftButtonDown({ param($s,$e) if ($e.ClickCount -eq 2) { $tcSys.SelectedIndex = 1; $e.Handled = $true } }.GetNewClosure())
        }
        if ($qCommit -and $tcSys) {
            $qCommit.add_MouseLeftButtonDown({ param($s,$e) if ($e.ClickCount -eq 2) { $tcSys.SelectedIndex = 2; $e.Handled = $true } }.GetNewClosure())
        }
        if ($qRam -and $tcSys) {
            $qRam.add_MouseLeftButtonDown({ param($s,$e) if ($e.ClickCount -eq 2) { $tcSys.SelectedIndex = 2; $e.Handled = $true } }.GetNewClosure())
        }
        if ($qIo -and $tcSys) {
            $qIo.add_MouseLeftButtonDown({ param($s,$e) if ($e.ClickCount -eq 2) { $tcSys.SelectedIndex = 3; $e.Handled = $true } }.GetNewClosure())
        }
        $qNet = $sysWin.FindName("QuadNet")
        if ($qNet -and $tcSys) {
            $qNet.add_MouseLeftButtonDown({ param($s,$e) if ($e.ClickCount -eq 2) { $tcSys.SelectedIndex = 4; $e.Handled = $true } }.GetNewClosure())
        }
        $btnOpenNetTab = $sysWin.FindName("BtnOpenNetworkTab")
        if ($btnOpenNetTab -and $tcSys) {
            $btnOpenNetTab.add_Click({ $tcSys.SelectedIndex = 4 }.GetNewClosure())
        }

        # Wire interactive hover + crosshair tracking on all SysInfo charts
        & $bindChartHover $sysHoverState ($sysWin.FindName("BorderQuadCpuChart"))    ($sysWin.FindName("CanvasQuadCpu"))    ($sysWin.FindName("CrosshairQuadCpu"))    "Cpu"    $false $false "Double-click to open CPU tab"
        & $bindChartHover $sysHoverState ($sysWin.FindName("BorderQuadCommitChart")) ($sysWin.FindName("CanvasQuadCommit")) ($sysWin.FindName("CrosshairQuadCommit")) "Commit" $false $false "Double-click to open Memory tab"
        & $bindChartHover $sysHoverState ($sysWin.FindName("BorderQuadRamChart"))    ($sysWin.FindName("CanvasQuadRam"))    ($sysWin.FindName("CrosshairQuadRam"))    "Ram"    $false $false "Double-click to open Memory tab"
        & $bindChartHover $sysHoverState ($sysWin.FindName("BorderQuadIoChart"))     ($sysWin.FindName("CanvasQuadIo"))     ($sysWin.FindName("CrosshairQuadIo"))     "Io"     $false $false "Double-click to open I/O tab"
        & $bindChartHover $sysHoverState $qNet $null $null "Net" $false $true ""
        & $bindChartHover $sysHoverState ($sysWin.FindName("BorderSysCpuChart"))     ($sysWin.FindName("CanvasSysCpu"))     ($sysWin.FindName("CrosshairSysCpu"))     "Cpu"    $false $false ""
        & $bindChartHover $sysHoverState ($sysWin.FindName("BorderMemCommitChart"))  ($sysWin.FindName("CanvasMemCommit"))  ($sysWin.FindName("CrosshairMemCommit"))  "Commit" $false $false ""
        & $bindChartHover $sysHoverState ($sysWin.FindName("BorderMemRamChart"))     ($sysWin.FindName("CanvasMemRam"))     ($sysWin.FindName("CrosshairMemRam"))     "Ram"    $false $false ""
        & $bindChartHover $sysHoverState ($sysWin.FindName("BorderSysIoChart"))      ($sysWin.FindName("CanvasSysIo"))      ($sysWin.FindName("CrosshairSysIo"))      "Io"     $false $false ""
        & $bindChartHover $sysHoverState ($sysWin.FindName("BorderSysNetChart"))     ($sysWin.FindName("CanvasSysNet"))     ($sysWin.FindName("CrosshairSysNet"))     "Net"    $false $false ""

        $itemsCoreGraphs = $sysWin.FindName("ItemsCoreGraphs")
        if ($itemsCoreGraphs) {
            $localCoreState   = $sysHoverState
            $localFindAnc     = $findVisualAncestorByTag
            $localFindChild   = $findVisualChildByTag
            $localCoreRender  = $renderChartHoverAt
            $localCoreSyncTip = $syncHoverTipBrushes
            $localCoreClose   = $closeHoverState

            $itemsCoreGraphs.add_MouseMove({
                param($s, $e)
                $coreBorder = & $localFindAnc $e.OriginalSource "CoreChartBorder"
                if (-not $coreBorder) {
                    & $localCoreClose $localCoreState
                    return
                }
                $coreVm = $coreBorder.DataContext
                if (-not $coreVm) { return }
                $coreCanvas = & $localFindChild $coreBorder "CoreCanvas"
                if (-not $coreCanvas) { return }
                $coreCrosshair = & $localFindChild $coreBorder "CoreCrosshair"

                if ($localCoreState.ActiveCoreCrosshair -and ($localCoreState.ActiveCoreCrosshair -ne $coreCrosshair)) {
                    $localCoreState.ActiveCoreCrosshair.Visibility = [System.Windows.Visibility]::Collapsed
                }
                $localCoreState.ActiveCoreCrosshair = $coreCrosshair

                $ptBorder  = $e.GetPosition($coreBorder)
                $ptSurface = $e.GetPosition($coreCanvas)
                $coreEntry = @{
                    Border     = $coreBorder
                    Surface    = $coreCanvas
                    Crosshair  = $coreCrosshair
                    ChartKey   = "Core"
                    IsMini     = $false
                    IsCore     = $true
                    IsStrip    = $false
                    CoreVm     = $coreVm
                    FooterHint = ""
                }
                $localCoreState.ActiveEntry   = $coreEntry
                $localCoreState.LastPtSurface = $ptSurface
                $localCoreState.LastPtBorder  = $ptBorder
                & $localCoreRender $localCoreState $coreEntry $ptSurface $ptBorder $localCoreSyncTip
            }.GetNewClosure())

            $itemsCoreGraphs.add_MouseLeave({
                & $localCoreClose $localCoreState
            }.GetNewClosure())

            $scrollCoreGraphs = $sysWin.FindName("ScrollCoreGraphs")
            if ($scrollCoreGraphs) {
                $scrollCoreGraphs.add_ScrollChanged({
                    & $localCoreClose $localCoreState
                }.GetNewClosure())
            }
        }

        $chkPerCpu = $sysWin.FindName("ChkPerCpuGraph")
        if ($chkPerCpu) {
            $localSysWinChk    = $sysWin
            $localCpuHoverChk  = $sysHoverState
            $localCpuCloseFn   = $closeHoverState
            $chkPerCpu.add_Checked({
                & $localCpuCloseFn $localCpuHoverChk
                if ($localSysWinChk.DataContext) { $localSysWinChk.DataContext.SetPerCpuMode($true) }
            }.GetNewClosure())
            $chkPerCpu.add_Unchecked({
                & $localCpuCloseFn $localCpuHoverChk
                if ($localSysWinChk.DataContext) { $localSysWinChk.DataContext.SetPerCpuMode($false) }
            }.GetNewClosure())
        }

        $btnSysOk = $sysWin.FindName("BtnSysInfoOk")
        if ($btnSysOk) {
            $btnSysOk.add_Click({ $sysWin.Close() }.GetNewClosure())
        }

        $sysWin.add_KeyDown({
            param($s, $e)
            if ($e.Key -eq [System.Windows.Input.Key]::Escape) {
                $sysWin.Close()
                $e.Handled = $true
            }
        }.GetNewClosure())

        $localSysWinClose   = $sysWin
        $localSysHoverClose = $sysHoverState
        $localCloseHoverFn  = $closeHoverState
        $localClearSysWin   = {
            $script:ActiveSysInfoWin    = $null
            $script:ActiveSysHoverState = $null
        }
        $sysWin.add_Closed({
            & $localCloseHoverFn $localSysHoverClose
            if ($localSysWinClose.DataContext) {
                $localSysWinClose.DataContext.IsSysInfoOpen = $false
            }
            & $localClearSysWin
        }.GetNewClosure())

        $script:ActiveSysInfoWin = $sysWin
        &$registerDialogRenderFlush $sysWin
        $sysWin.Show()
    }

    $script:RebindActiveSysInfoWindow = {
        param([Object]$newTabVm)
        $sysWinRef = $script:ActiveSysInfoWin
        if (-not $sysWinRef -or -not $sysWinRef.IsLoaded) { return }

        if ($script:ActiveSysHoverState) {
            & $closeHoverState $script:ActiveSysHoverState
        }

        $oldSumm = $sysWinRef.DataContext
        $newSumm = if ($newTabVm -and $newTabVm.SummaryVm) { $newTabVm.SummaryVm } else { $summaryVm }
        if ($oldSumm -and ($oldSumm -ne $newSumm)) {
            $oldSumm.IsSysInfoOpen = $false
        }

        $sysWinRef.Title       = "System Information [$($stateContainer.TargetDisplayName)]"
        $sysWinRef.DataContext = $newSumm

        if ($newSumm) {
            $newSumm.IsSysInfoOpen = $true
            $newSumm.RefreshSysInfoGraphs()
            if ($newSumm.ShowOneGraphPerCpu -and $newSumm.CoreGraphs) {
                foreach ($cg in $newSumm.CoreGraphs) { $cg.BuildCoreGeometry() }
            }
            $chkPerCpuCtl = $sysWinRef.FindName("ChkPerCpuGraph")
            if ($chkPerCpuCtl) {
                $chkPerCpuCtl.IsChecked = [bool]$newSumm.ShowOneGraphPerCpu
            }
        }
    }

    $menuSysInfo    = $window.FindName("MenuSystemInfo")
    $cardMiniCpu    = $window.FindName("CardMiniCpu")
    $cardMiniCommit = $window.FindName("CardMiniCommit")
    $cardMiniRam    = $window.FindName("CardMiniRam")

    & $bindChartHover $mainHoverState $cardMiniCpu    ($window.FindName("GridMiniCpu"))    ($window.FindName("CrosshairMiniCpu"))    "Cpu"    $true $false ""
    & $bindChartHover $mainHoverState $cardMiniCommit ($window.FindName("GridMiniCommit")) ($window.FindName("CrosshairMiniCommit")) "Commit" $true $false ""
    & $bindChartHover $mainHoverState $cardMiniRam    ($window.FindName("GridMiniRam"))    ($window.FindName("CrosshairMiniRam"))    "Ram"    $true $false ""

    if ($menuSysInfo) {
        $menuSysInfo.add_Click({ &$actionShowSystemInfo 0 })
    }

    # 15C. Modeless Process Lifetime Tree Window (Ctrl+Shift+L) - Low-Overhead Dirty-Checked Live View
    $script:ActiveLifetimeWin        = $null
    $script:LifetimeWinState         = $null
    $script:RefreshActiveLifetimeWin = $null

    $fnGetLifetimeRows           = ${function:Get-PSRPMLifetimeRows}
    $fnConvertLifetimeExportRows = ${function:ConvertTo-PSRPMLifetimeExportRows}
    $fnFormatLifetimeClock       = ${function:Format-PSRPMLifetimeClock}
    $fnFormatLifetimeDuration    = ${function:Format-PSRPMLifetimeDuration}

    $menuViewRoot        = $window.FindName("MenuView")
    $menuProcessLifetime = $window.FindName("MenuProcessLifetime")
    if ($menuViewRoot -and $menuProcessLifetime) {
        $menuViewRoot.add_SubmenuOpened({
            $csNow = [string]$stateContainer.ConnectionState
            $menuProcessLifetime.IsEnabled = ($csNow -in @("Connected", "LocalMode"))
        })
    }

    $updateLifetimeDetailStrip = {
        $st = $script:LifetimeWinState
        if (-not $st -or -not $st.Grid) { return }
        $sel = $st.Grid.SelectedItem
        if ($null -eq $sel) {
            if ($st.TxtDetailCmd)  { $st.TxtDetailCmd.Text  = "Select a process row to inspect preserved command line, image path, and peak telemetry." }
            if ($st.TxtDetailMeta) { $st.TxtDetailMeta.Text = "" }
            if ($st.BtnFocus)      { $st.BtnFocus.IsEnabled      = $false }
            if ($st.BtnSelectMain) { $st.BtnSelectMain.IsEnabled = $false }
            if ($st.BtnProperties) { $st.BtnProperties.IsEnabled = $false }
            return
        }

        $cmdDisp = if (-not [string]::IsNullOrWhiteSpace([string]$sel.CommandLine) -and $sel.CommandLine -ne "N/A") {
            [string]$sel.CommandLine
        } elseif (-not [string]::IsNullOrWhiteSpace([string]$sel.Path) -and $sel.Path -ne "N/A") {
            [string]$sel.Path
        } else {
            "$($sel.Name) (command line unavailable)"
        }
        if ($st.TxtDetailCmd) {
            $st.TxtDetailCmd.Text    = $cmdDisp
            $st.TxtDetailCmd.ToolTip = $cmdDisp
        }

        $svcPart = if (-not [string]::IsNullOrWhiteSpace([string]$sel.HostedServices)) { " | Services: $($sel.HostedServices)" } else { "" }
        $pathPart = if (-not [string]::IsNullOrWhiteSpace([string]$sel.Path) -and $sel.Path -ne "N/A") { " | Path: $($sel.Path)" } else { "" }
        $metaLine = "Status: $($sel.StateLabel) | Window: $($sel.StartClock) -> $($sel.EndClock) ($($sel.DurationFormatted)) | Peak CPU: $($sel.PeakCPUFormatted) | Peak Private: $($sel.PeakPrivateFormatted)$svcPart$pathPart"
        if ($st.TxtDetailMeta) {
            $st.TxtDetailMeta.Text    = $metaLine
            $st.TxtDetailMeta.ToolTip = $metaLine
        }

        if ($st.BtnFocus) {
            $st.BtnFocus.IsEnabled = ($st.FocusKey -ne [string]$sel.Key)
        }
        $isLiveInMain = $false
        if ([bool]$sel.IsRunning -and $engineHandle -and $engineHandle.ProcessMap -and $engineHandle.ProcessMap.ContainsKey([int]$sel.PID)) {
            $liveVm = $engineHandle.ProcessMap[[int]$sel.PID]
            if ($liveVm -and ([long]$liveVm.CreateTime -eq [long]$sel.CreateTime -or [long]$sel.CreateTime -le 0L)) {
                $isLiveInMain = $true
            }
        }
        if ($st.BtnSelectMain) { $st.BtnSelectMain.IsEnabled = $isLiveInMain }
        if ($st.BtnProperties) { $st.BtnProperties.IsEnabled = $isLiveInMain }
    }

    $script:RefreshActiveLifetimeWin = {
        param([bool]$forceRebuild = $false)
        $ltWin = $script:ActiveLifetimeWin
        $st    = $script:LifetimeWinState
        if (-not $ltWin -or -not $ltWin.IsLoaded -or -not $st) { return }
        if (-not $forceRebuild -and $st.ChkAutoRefresh -and (-not [bool]$st.ChkAutoRefresh.IsChecked)) {
            return
        }

        try {
            $activeTabId = [string]$stateContainer.ActiveTabId
            $store = if ($engineHandle -and $engineHandle.LifetimeStores -and $engineHandle.LifetimeStores.ContainsKey($activeTabId)) {
                $engineHandle.LifetimeStores[$activeTabId]
            } else {
                $null
            }
            $storeGen  = if ($store) { [long]$store.Generation } else { -1L }
            $liveCount = if ($engineHandle -and $engineHandle.ProcessMap) { $engineHandle.ProcessMap.Count } else { 0 }
            $nowUtcTicks = [DateTime]::UtcNow.Ticks
            $tabChanged = ($st.LastTabId -ne $activeTabId)

            if ($tabChanged) {
                $st.FocusKey    = ""
                $st.SavedSearch = ""
                if ($st.BtnShowAll) { $st.BtnShowAll.Visibility = [System.Windows.Visibility]::Collapsed }
                $ltWin.Title = "Process Lifetime Tree [$($stateContainer.TargetDisplayName)]"
            }

            if (-not $forceRebuild -and -not $tabChanged -and $storeGen -eq $st.LastStoreGen -and $liveCount -eq $st.LastLiveCount) {
                if (($nowUtcTicks - [long]$st.LastAxisTicks) -lt 20000000L) {
                    return
                }
            }

            $st.LastTabId     = $activeTabId
            $st.LastStoreGen  = $storeGen
            $st.LastLiveCount = $liveCount
            $st.LastAxisTicks = $nowUtcTicks

            $isCompact = ($stateContainer.ContainsKey('IsCompactRows') -and [bool]$stateContainer.IsCompactRows)
            $ltWin.Resources["LifetimeRowHeight"] = if ($isCompact) { [double]16.0 } else { [double]24.0 }
            $ltWin.Resources["LifetimeFontSize"]  = if ($isCompact) { [double]11.0 } else { [double]13.0 }

            $hostNowFt = if ($engineHandle -and $engineHandle.TimelineClock -and $engineHandle.TimelineClock.NowFileTime -gt 0L) {
                [long]$engineHandle.TimelineClock.NowFileTime
            } elseif ($store -and $store.LastSeenFt -gt 0L) {
                [long]$store.LastSeenFt
            } else {
                [DateTime]::UtcNow.ToFileTimeUtc()
            }
            $effPpd = if ($stateContainer.ContainsKey('TreeGuidePixelsPerDip') -and [double]$stateContainer.TreeGuidePixelsPerDip -ge 0.5) {
                [double]$stateContainer.TreeGuidePixelsPerDip
            } else {
                1.0
            }

            $searchVal   = if ($st.TxtSearch) { [string]$st.TxtSearch.Text } else { "" }
            $onlyRunVal  = if ($st.ChkOnlyRunning) { [bool]$st.ChkOnlyRunning.IsChecked } else { $false }
            $scaleVal    = if ($st.ChkScaleDisplayed) { [bool]$st.ChkScaleDisplayed.IsChecked } else { $true }
            $focusKeyVal = [string]$st.FocusKey

            $selKeyBefore = if ($st.Grid -and $st.Grid.SelectedItem) { [string]$st.Grid.SelectedItem.Key } else { "" }

            $res = & $fnGetLifetimeRows `
                -ProcessMap $engineHandle.ProcessMap `
                -Store $store `
                -SearchText $searchVal `
                -OnlyRunning $onlyRunVal `
                -ScaleToDisplayed $scaleVal `
                -FocusKey $focusKeyVal `
                -HostNowFt $hostNowFt `
                -IsCompactRows $isCompact `
                -PixelsPerDip $effPpd

            $st.LastDisplayedRows = $res.Rows
            $st.Items.ReplaceOrder($res.Rows)

            if (-not [string]::IsNullOrEmpty($selKeyBefore)) {
                for ($ri = 0; $ri -lt $st.Items.Count; $ri++) {
                    if ([string]$st.Items[$ri].Key -eq $selKeyBefore) {
                        $st.Grid.SelectedIndex = $ri
                        break
                    }
                }
            }

            if ($st.ColTimeline) {
                $axStart = & $fnFormatLifetimeClock -FileTimeUtc ([long]$res.RangeStartFt) -SameDay ([bool]$res.SameDay)
                $axEnd   = & $fnFormatLifetimeClock -FileTimeUtc ([long]$res.RangeEndFt)   -SameDay ([bool]$res.SameDay)
                $st.ColTimeline.Header = [PSCustomObject]@{
                    AxisStart = $axStart
                    AxisTitle = "Timeline"
                    AxisEnd   = $axEnd
                }
            }

            if ($st.TxtSummary) {
                $capStartFmt = & $fnFormatLifetimeClock -FileTimeUtc ([long]$res.CaptureStartFt) -SameDay ([bool]$res.SameDay)
                $capEndFmt   = & $fnFormatLifetimeClock -FileTimeUtc ([long]$res.LiveEndFt)      -SameDay ([bool]$res.SameDay)
                $capSpanSec  = [Math]::Max(0.0, ([long]$res.LiveEndFt - [long]$res.CaptureStartFt) / 10000000.0)
                $capDurFmt   = & $fnFormatLifetimeDuration -Seconds $capSpanSec
                $intSecFmt   = ([double]$stateContainer.IntervalMs / 1000.0).ToString("0.##")
                $focusPrefix = if (-not [string]::IsNullOrWhiteSpace($focusKeyVal)) { "[Focused Subtree] " } else { "" }
                $st.TxtSummary.Text = ("{0}Captured {1} -> {2} ({3}, {4}s poll) | Showing {5} of {6} ({7} running, {8} exited)" -f `
                    $focusPrefix, $capStartFmt, $capEndFmt, $capDurFmt, $intSecFmt, $res.Rows.Count, $res.TotalCount, $res.DisplayedRunning, $res.DisplayedExited)
            }

            if ($st.TxtCoverageNote) {
                $notes = [System.Collections.Generic.List[string]]::new()
                $intMsCur = [int]$stateContainer.IntervalMs
                [void]$notes.Add("Poll-based ($($intMsCur) ms): processes that start and exit between polls are missed. Tip: View > Update Speed > High (500 ms).")
                if ($store -and $store.GapCount -gt 0) {
                    [void]$notes.Add("WARNING: $($store.GapCount) polling gap(s) detected (pause, tab switch, slow response, or reconnect); affected exits are marked Approx.")
                }
                if ($store -and $store.Truncated) {
                    [void]$notes.Add("WARNING: Exited history reached cap ($($store.MaxRecords)) and oldest records were evicted.")
                }
                $st.TxtCoverageNote.Text = ($notes -join "  ")
            }

            if ($st.EmptyOverlay) {
                if ($res.Rows.Count -eq 0) {
                    $st.EmptyOverlay.Visibility = [System.Windows.Visibility]::Visible
                    if ($st.TxtEmptyTitle) {
                        $st.TxtEmptyTitle.Text = if ($res.FocusMissing) { "Focused process is no longer in history" } else { "No processes match the current filter" }
                    }
                } else {
                    $st.EmptyOverlay.Visibility = [System.Windows.Visibility]::Collapsed
                }
            }
            if ($st.BtnShowAll) {
                $st.BtnShowAll.Visibility = if (-not [string]::IsNullOrWhiteSpace($focusKeyVal)) { [System.Windows.Visibility]::Visible } else { [System.Windows.Visibility]::Collapsed }
            }
            if ($st.TxtStatusError) { $st.TxtStatusError.Text = "" }
            &$updateLifetimeDetailStrip
        } catch {
            $errMsg = $_.Exception.Message
            if ($st.TxtStatusError) { $st.TxtStatusError.Text = "Refresh error: $errMsg" }
            &$writeAuditLog "ERROR" "Process Lifetime refresh failed: $errMsg"
        }
    }

    $enterLifetimeFocus = {
        $st = $script:LifetimeWinState
        if (-not $st -or -not $st.Grid -or -not $st.Grid.SelectedItem) { return }
        $selKey = [string]$st.Grid.SelectedItem.Key
        if ([string]::IsNullOrWhiteSpace($selKey)) { return }
        if ([string]::IsNullOrWhiteSpace($st.FocusKey)) {
            $st.SavedSearch = if ($st.TxtSearch) { [string]$st.TxtSearch.Text } else { "" }
        }
        $st.FocusKey = $selKey
        if ($st.TxtSearch -and $st.TxtSearch.Text.Length -gt 0) {
            $st.SuppressSearchDebounce = $true
            try { $st.TxtSearch.Text = "" } finally { $st.SuppressSearchDebounce = $false }
        }
        & $script:RefreshActiveLifetimeWin $true
    }

    $exitLifetimeFocus = {
        $st = $script:LifetimeWinState
        if (-not $st -or [string]::IsNullOrWhiteSpace($st.FocusKey)) { return }
        $restoreKey = [string]$st.FocusKey
        $restoreSearch = [string]$st.SavedSearch
        $st.FocusKey    = ""
        $st.SavedSearch = ""
        if ($st.TxtSearch) {
            $st.SuppressSearchDebounce = $true
            try { $st.TxtSearch.Text = $restoreSearch } finally { $st.SuppressSearchDebounce = $false }
        }
        & $script:RefreshActiveLifetimeWin $true
        if ($st.Grid) {
            for ($ri = 0; $ri -lt $st.Items.Count; $ri++) {
                if ([string]$st.Items[$ri].Key -eq $restoreKey) {
                    $st.Grid.SelectedIndex = $ri
                    $st.Grid.ScrollIntoView($st.Items[$ri])
                    break
                }
            }
        }
    }

    $exportLifetimeDisplayed = {
        param([string]$fmt)
        $st = $script:LifetimeWinState
        $ltWin = $script:ActiveLifetimeWin
        if (-not $st -or -not $ltWin) { return }
        $dlg = [Microsoft.Win32.SaveFileDialog]::new()
        $tsFile = (Get-Date).ToString("yyyyMMdd_HHmmss")
        $safeTargetLt = &$sanitizeExportFileToken ([string]$stateContainer.TargetDisplayName)
        if ($fmt -eq "JSON") {
            $dlg.Filter   = "JSON Process Lifetime (*.json)|*.json"
            $dlg.FileName = "PSRPM_Lifetime_${safeTargetLt}_$tsFile.json"
        } else {
            $dlg.Filter   = "CSV Process Lifetime (*.csv)|*.csv"
            $dlg.FileName = "PSRPM_Lifetime_${safeTargetLt}_$tsFile.csv"
        }
        if ($dlg.ShowDialog($ltWin) -eq $true) {
            try {
                $expRows = & $fnConvertLifetimeExportRows -Rows $st.LastDisplayedRows
                if ($fmt -eq "JSON") {
                    $pkg = [PSCustomObject]@{
                        Target        = $stateContainer.TargetDisplayName
                        ExportTimeUtc = [DateTime]::UtcNow.ToString("o")
                        RowCount      = $expRows.Count
                        Processes     = $expRows
                    }
                    $pkg | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $dlg.FileName -Encoding UTF8
                } else {
                    (&$protectCsvRows @($expRows)) | Export-Csv -LiteralPath $dlg.FileName -NoTypeInformation -Encoding UTF8
                }
                &$writeAuditLog "EXPORT" "Exported $($expRows.Count) process lifetime rows ($fmt) to '$($dlg.FileName)'."
            } catch {
                if ($st.TxtStatusError) { $st.TxtStatusError.Text = "Export failed: $($_.Exception.Message)" }
                &$writeAuditLog "ERROR" "Process Lifetime export failed: $($_.Exception.Message)"
            }
        }
    }

    $actionShowProcessLifetime = {
        $csNow = [string]$stateContainer.ConnectionState
        if ($csNow -notin @("Connected", "LocalMode")) { return }

        if ($script:ActiveLifetimeWin -and $script:ActiveLifetimeWin.IsLoaded) {
            & $script:RefreshActiveLifetimeWin $true
            if ($script:ActiveLifetimeWin.WindowState -eq [System.Windows.WindowState]::Minimized) {
                $script:ActiveLifetimeWin.WindowState = [System.Windows.WindowState]::Normal
            }
            [void]$script:ActiveLifetimeWin.Activate()
            return
        }
        if (-not [System.IO.File]::Exists($lifetimeXamlPath)) { return }

        $ltBytes = [System.IO.File]::ReadAllBytes($lifetimeXamlPath)
        $msLt    = [System.IO.MemoryStream]::new($ltBytes)
        $ltWin   = [System.Windows.Markup.XamlReader]::Load($msLt)
        $msLt.Close()

        $ltWin.Owner = $window
        if ($appIconFrame) { $ltWin.Icon = $appIconFrame }
        $ltWin.Title = "Process Lifetime Tree [$($stateContainer.TargetDisplayName)]"

        &$syncDialogThemeBrushes $ltWin
        &$registerChildWindow $ltWin

        $ltItems = [PSRPMProcessCollection]::new()
        $ltGrid  = $ltWin.FindName("GridProcessLifetime")
        if ($ltGrid) { $ltGrid.ItemsSource = $ltItems }

        $ltSearchTimer = [System.Windows.Threading.DispatcherTimer]::new([System.Windows.Threading.DispatcherPriority]::Background, $ltWin.Dispatcher)
        $ltSearchTimer.Interval = [TimeSpan]::FromMilliseconds(120)
        $ltSearchTimer.add_Tick({
            $stT = $script:LifetimeWinState
            if ($stT -and $stT.SearchTimer) { $stT.SearchTimer.Stop() }
            if ($script:RefreshActiveLifetimeWin) { & $script:RefreshActiveLifetimeWin $true }
        })

        $script:ActiveLifetimeWin = $ltWin
        $script:LifetimeWinState  = @{
            Window                 = $ltWin
            Grid                   = $ltGrid
            Items                  = $ltItems
            ColTimeline            = $ltWin.FindName("ColLifetimeTimeline")
            TxtSearch              = $ltWin.FindName("TxtLifetimeSearch")
            BtnClearSearch         = $ltWin.FindName("BtnLifetimeClearSearch")
            ChkOnlyRunning         = $ltWin.FindName("ChkLifetimeOnlyRunning")
            ChkScaleDisplayed      = $ltWin.FindName("ChkLifetimeScaleDisplayed")
            ChkAutoRefresh         = $ltWin.FindName("ChkLifetimeAutoRefresh")
            BtnFocus               = $ltWin.FindName("BtnLifetimeFocus")
            BtnShowAll             = $ltWin.FindName("BtnLifetimeShowAll")
            BtnRefresh             = $ltWin.FindName("BtnLifetimeRefresh")
            TxtSummary             = $ltWin.FindName("TxtLifetimeSummary")
            TxtCoverageNote        = $ltWin.FindName("TxtLifetimeCoverageNote")
            TxtDetailCmd           = $ltWin.FindName("TxtLifetimeDetailCmd")
            TxtDetailMeta          = $ltWin.FindName("TxtLifetimeDetailMeta")
            TxtStatusError         = $ltWin.FindName("TxtLifetimeStatusError")
            BtnSelectMain          = $ltWin.FindName("BtnLifetimeSelectMain")
            BtnProperties          = $ltWin.FindName("BtnLifetimeProperties")
            BtnExportCsv           = $ltWin.FindName("BtnLifetimeExportCsv")
            BtnExportJson          = $ltWin.FindName("BtnLifetimeExportJson")
            BtnClose               = $ltWin.FindName("BtnLifetimeClose")
            EmptyOverlay           = $ltWin.FindName("LifetimeEmptyOverlay")
            TxtEmptyTitle          = $ltWin.FindName("TxtLifetimeEmptyTitle")
            SearchTimer            = $ltSearchTimer
            SuppressSearchDebounce = $false
            FocusKey               = ""
            SavedSearch            = ""
            LastTabId              = [string]$stateContainer.ActiveTabId
            LastStoreGen           = -1L
            LastLiveCount          = -1
            LastAxisTicks          = 0L
            LastDisplayedRows      = @()
        }

        $st = $script:LifetimeWinState
        if ($st.TxtSearch) {
            $st.TxtSearch.add_TextChanged({
                $stCur = $script:LifetimeWinState
                if (-not $stCur -or $stCur.SuppressSearchDebounce) { return }
                if ([string]::IsNullOrEmpty($stCur.TxtSearch.Text)) {
                    $stCur.SearchTimer.Stop()
                    & $script:RefreshActiveLifetimeWin $true
                } else {
                    $stCur.SearchTimer.Stop()
                    $stCur.SearchTimer.Start()
                }
            })
        }
        if ($st.BtnClearSearch) {
            $st.BtnClearSearch.add_Click({
                $stCur = $script:LifetimeWinState
                if ($stCur -and $stCur.TxtSearch) {
                    $stCur.TxtSearch.Text = ""
                    [void]$stCur.TxtSearch.Focus()
                }
            })
        }
        if ($st.ChkOnlyRunning) {
            $st.ChkOnlyRunning.add_Click({ & $script:RefreshActiveLifetimeWin $true })
        }
        if ($st.ChkScaleDisplayed) {
            $st.ChkScaleDisplayed.add_Click({ & $script:RefreshActiveLifetimeWin $true })
        }
        if ($st.ChkAutoRefresh) {
            $st.ChkAutoRefresh.add_Click({
                $stCur = $script:LifetimeWinState
                if ($stCur -and $stCur.ChkAutoRefresh -and [bool]$stCur.ChkAutoRefresh.IsChecked) {
                    & $script:RefreshActiveLifetimeWin $true
                }
            })
        }
        if ($st.BtnRefresh)   { $st.BtnRefresh.add_Click({ & $script:RefreshActiveLifetimeWin $true }) }
        if ($st.BtnFocus)     { $st.BtnFocus.add_Click({ &$enterLifetimeFocus }) }
        if ($st.BtnShowAll)   { $st.BtnShowAll.add_Click({ &$exitLifetimeFocus }) }
        if ($st.BtnExportCsv) { $st.BtnExportCsv.add_Click({ &$exportLifetimeDisplayed "CSV" }) }
        if ($st.BtnExportJson){ $st.BtnExportJson.add_Click({ &$exportLifetimeDisplayed "JSON" }) }
        if ($st.BtnClose)     { $st.BtnClose.add_Click({ if ($script:ActiveLifetimeWin) { $script:ActiveLifetimeWin.Close() } }) }

        if ($st.BtnSelectMain) {
            $st.BtnSelectMain.add_Click({
                $stCur = $script:LifetimeWinState
                if ($stCur -and $stCur.Grid -and $stCur.Grid.SelectedItem -and [bool]$stCur.Grid.SelectedItem.IsRunning) {
                    &$selectProcessInMainGrid ([int]$stCur.Grid.SelectedItem.PID) $false
                    [void]$window.Activate()
                }
            })
        }
        if ($st.BtnProperties) {
            $st.BtnProperties.add_Click({
                $stCur = $script:LifetimeWinState
                if ($stCur -and $stCur.Grid -and $stCur.Grid.SelectedItem -and [bool]$stCur.Grid.SelectedItem.IsRunning) {
                    &$selectProcessInMainGrid ([int]$stCur.Grid.SelectedItem.PID) $false
                    &$actionShowProperties
                }
            })
        }

        if ($st.Grid) {
            $st.Grid.add_SelectionChanged({ &$updateLifetimeDetailStrip })
            $st.Grid.add_MouseDoubleClick({
                param($s, $e)
                $stCur = $script:LifetimeWinState
                if (-not $stCur -or -not $stCur.Grid -or -not $stCur.Grid.SelectedItem) { return }
                $dep = $e.OriginalSource -as [System.Windows.DependencyObject]
                $inRow = $false
                while ($null -ne $dep -and $dep -ne $stCur.Grid) {
                    if ($dep -is [System.Windows.Controls.DataGridRow]) {
                        $inRow = $true
                        break
                    }
                    if ($dep -is [System.Windows.Media.Visual] -or $dep -is [System.Windows.Media.Media3D.Visual3D]) {
                        $dep = [System.Windows.Media.VisualTreeHelper]::GetParent($dep)
                    } else {
                        $dep = [System.Windows.LogicalTreeHelper]::GetParent($dep)
                    }
                }
                if ($inRow) {
                    &$enterLifetimeFocus
                    $e.Handled = $true
                }
            })
        }

        $ltWin.add_PreviewKeyDown({
            param($s, $e)
            $stCur = $script:LifetimeWinState
            if (-not $stCur) { return }
            if ($e.Key -eq [System.Windows.Input.Key]::Escape) {
                if (-not [string]::IsNullOrWhiteSpace($stCur.FocusKey)) {
                    &$exitLifetimeFocus
                    $e.Handled = $true
                } elseif ($stCur.TxtSearch -and $stCur.TxtSearch.Text.Length -gt 0) {
                    $stCur.TxtSearch.Text = ""
                    $e.Handled = $true
                } else {
                    if ($script:ActiveLifetimeWin) { $script:ActiveLifetimeWin.Close() }
                    $e.Handled = $true
                }
            } elseif ($e.Key -eq [System.Windows.Input.Key]::F5) {
                & $script:RefreshActiveLifetimeWin $true
                $e.Handled = $true
            }
        })

        $ltWin.add_Closed({
            $stEnd = $script:LifetimeWinState
            if ($stEnd -and $stEnd.SearchTimer) {
                try { $stEnd.SearchTimer.Stop() } catch {}
            }
            $script:LifetimeWinState  = $null
            $script:ActiveLifetimeWin = $null
        })

        &$registerDialogRenderFlush $ltWin
        & $script:RefreshActiveLifetimeWin $true
        $ltWin.Show()
    }

    if ($menuProcessLifetime) {
        $menuProcessLifetime.add_Click({ &$actionShowProcessLifetime })
    }
    if ($cardMiniCpu) {
        $cardMiniCpu.add_MouseLeftButtonDown({
            param($s, $e)
            if ($e.ClickCount -eq 2) {
                &$actionShowSystemInfo 1
                $e.Handled = $true
            }
        })
    }
    $compactStatCpu    = $window.FindName("CompactStatCpu")
    $compactStatCommit = $window.FindName("CompactStatCommit")
    $compactStatRam    = $window.FindName("CompactStatRam")
    if ($compactStatCpu) {
        $compactStatCpu.add_MouseLeftButtonDown({
            param($s, $e)
            if ($e.ClickCount -eq 2) { &$actionShowSystemInfo 1; $e.Handled = $true }
        })
    }
    if ($compactStatCommit) {
        $compactStatCommit.add_MouseLeftButtonDown({
            param($s, $e)
            if ($e.ClickCount -eq 2) { &$actionShowSystemInfo 2; $e.Handled = $true }
        })
    }
    if ($compactStatRam) {
        $compactStatRam.add_MouseLeftButtonDown({
            param($s, $e)
            if ($e.ClickCount -eq 2) { &$actionShowSystemInfo 2; $e.Handled = $true }
        })
    }
    if ($cardMiniCommit) {
        $cardMiniCommit.add_MouseLeftButtonDown({
            param($s, $e)
            if ($e.ClickCount -eq 2) {
                &$actionShowSystemInfo 2
                $e.Handled = $true
            }
        })
    }
    if ($cardMiniRam) {
        $cardMiniRam.add_MouseLeftButtonDown({
            param($s, $e)
            if ($e.ClickCount -eq 2) {
                &$actionShowSystemInfo 2
                $e.Handled = $true
            }
        })
    }
    $borderTelemDisk = $window.FindName("BorderTelemDisk")
    if ($borderTelemDisk) {
        $borderTelemDisk.add_MouseLeftButtonDown({
            param($s, $e)
            if ($e.ClickCount -eq 2) {
                &$actionShowSystemInfo 3
                $e.Handled = $true
            }
        })
    } else {
        $txtTelemDiskRate = $window.FindName("TxtTelemDiskRate")
        if ($txtTelemDiskRate) {
            $txtTelemDiskRate.add_MouseLeftButtonDown({
                param($s, $e)
                if ($e.ClickCount -eq 2) {
                    &$actionShowSystemInfo 3
                    $e.Handled = $true
                }
            })
        }
    }
    $borderTelemNetRate = $window.FindName("BorderTelemNetRate")
    if ($borderTelemNetRate) {
        $borderTelemNetRate.add_MouseLeftButtonDown({
            param($s, $e)
            if ($e.ClickCount -eq 2) {
                &$actionShowSystemInfo 4
                $e.Handled = $true
            }
        })
    }

    # 15C. Help, Reference & About Modal Window (F1 or Help Menu)
    $actionShowHelp = {
        param([int]$initialTabIndex = 0)
        try {
            $hBytes = [System.IO.File]::ReadAllBytes($helpXamlPath)
            $msHelp = [System.IO.MemoryStream]::new($hBytes)
            $helpWin = [System.Windows.Markup.XamlReader]::Load($msHelp)
            $msHelp.Close()

            $helpWin.Owner = $window
            if ($appIconFrame) { $helpWin.Icon = $appIconFrame }
            if ($appLogo256) {
                $imgHelpHdr = $helpWin.FindName("ImgHelpHeaderIcon")
                if ($imgHelpHdr) { $imgHelpHdr.Source = $appLogo256 }
                $imgHelpAbt = $helpWin.FindName("ImgHelpAboutIcon")
                if ($imgHelpAbt) { $imgHelpAbt.Source = $appLogo256 }
            }
            &$syncDialogThemeBrushes $helpWin

            $tcHelp = $helpWin.FindName("HelpTabControl")
            if ($tcHelp -and $initialTabIndex -ge 0 -and $initialTabIndex -lt $tcHelp.Items.Count) {
                $tcHelp.SelectedIndex = $initialTabIndex
            }

            # Populate live diagnostic information in About tab
            $txtAboutHost = $helpWin.FindName("TxtAboutHost")
            if ($txtAboutHost) { $txtAboutHost.Text = "$env:COMPUTERNAME" }

            $txtAboutUser = $helpWin.FindName("TxtAboutUser")
            if ($txtAboutUser) { $txtAboutUser.Text = "$env:USERDOMAIN\$env:USERNAME" }

            # Update Help & About Window Version Badges dynamically from single source of truth
            $txtHeaderBadge = $helpWin.FindName("TxtHeaderBadge")
            if ($txtHeaderBadge) {
                $txtHeaderBadge.Text = "v$($script:AppVersion)"
            }

            $txtAboutVer = $helpWin.FindName("TxtAboutVersion")
            if ($txtAboutVer) {
                $txtAboutVer.Text = "$($script:AppVersion)"
            }

            $txtAboutTarget = $helpWin.FindName("TxtAboutTarget")
            if ($txtAboutTarget) { $txtAboutTarget.Text = "$($stateContainer.TargetDisplayName)" }

            $txtAboutTransport = $helpWin.FindName("TxtAboutTransport")
            if ($txtAboutTransport) { $txtAboutTransport.Text = "$($stateContainer.TransportBadge) ($($stateContainer.ConnectionState))" }

            $txtAboutPsVer = $helpWin.FindName("TxtAboutPsVersion")
            if ($txtAboutPsVer) { $txtAboutPsVer.Text = "$($PSVersionTable.PSVersion)" }

            $txtAboutClrVer = $helpWin.FindName("TxtAboutClrVersion")
            if ($txtAboutClrVer) { $txtAboutClrVer.Text = "$([Environment]::Version)" }

            $txtAboutArch = $helpWin.FindName("TxtAboutArch")
            if ($txtAboutArch) {
                $bitStr = if ([System.Environment]::Is64BitProcess) { "64-bit (x64)" } else { "32-bit (x86)" }
                $txtAboutArch.Text = "$bitStr on $($env:PROCESSOR_ARCHITECTURE)"
            }

            $btnHelpClose = $helpWin.FindName("BtnHelpClose")
            if ($btnHelpClose) {
                $btnHelpClose.add_Click({ $helpWin.Close() })
            }

            &$registerDialogRenderFlush $helpWin
            [void]$helpWin.ShowDialog()
        } catch {
            &$writeAuditLog "ERROR" "Failed to display Help window: $($_.Exception.Message)"
        }
    }

    $menuHelpTopics = $window.FindName("MenuHelpTopics")
    if ($menuHelpTopics) { $menuHelpTopics.add_Click({ &$actionShowHelp 0 }) }

    $menuHelpArchitecture = $window.FindName("MenuHelpArchitecture")
    if ($menuHelpArchitecture) { $menuHelpArchitecture.add_Click({ &$actionShowHelp 1 }) }

    $menuHelpConnectivity = $window.FindName("MenuHelpConnectivity")
    if ($menuHelpConnectivity) { $menuHelpConnectivity.add_Click({ &$actionShowHelp 2 }) }

    $menuHelpAbout = $window.FindName("MenuHelpAbout")
    if ($menuHelpAbout) { $menuHelpAbout.add_Click({ &$actionShowHelp 3 }) }

    $btnToolbarHelp = $window.FindName("BtnToolbarHelp")
    if ($btnToolbarHelp) { $btnToolbarHelp.add_Click({ &$actionShowHelp 0 }) }

    # 15C. Find Handle or DLL Window (Ctrl+Shift+F or Find Menu / Toolbar)
    $script:ActiveFindHandleWin  = $null
    $script:FindHandleControls   = @{}
    $script:FindHandleResultsCol = [System.Collections.ObjectModel.ObservableCollection[Object]]::new()
    $findSearchState = @{
        ActiveGen  = 0
        IsScanning = $false
        StartUtc   = [DateTime]::MinValue
        Query      = ""
        Target     = ""
        TabId      = ""
        Timer      = $null
    }

    $cancelHandleSearch = {
        param([string]$reasonText = "Search cancelled.")
        $findSearchState.ActiveGen = ([int]$findSearchState.ActiveGen) + 1
        $findSearchState.IsScanning = $false
        if ($findSearchState.Timer) {
            try { $findSearchState.Timer.Stop() } catch {}
        }
        $ctrls     = $script:FindHandleControls
        $btnSearch = $ctrls['BtnSearchHandle']
        $btnCancel = $ctrls['BtnCancelSearchHandle']
        $pbSearch  = $ctrls['PbHandleSearch']
        $txtStatus = $ctrls['TxtHandleStatus']
        if ($btnSearch) { $btnSearch.IsEnabled = $true }
        if ($btnCancel) { $btnCancel.Visibility = [System.Windows.Visibility]::Collapsed }
        if ($pbSearch)  { $pbSearch.Visibility  = [System.Windows.Visibility]::Collapsed }
        if ($txtStatus -and $reasonText) { $txtStatus.Text = $reasonText }
    }

    $script:ResetFindHandleForHostChange = {
        $wasScanning    = [bool]$findSearchState.IsScanning
        $hadResults     = ($script:FindHandleResultsCol -and $script:FindHandleResultsCol.Count -gt 0)
        $hasWin         = ($null -ne $script:ActiveFindHandleWin -and $script:ActiveFindHandleWin.IsLoaded)
        $targetLabel    = [string]$stateContainer.TargetDisplayName
        $activeTabIdNow = if ($script:ActiveHostTab) { [string]$script:ActiveHostTab.TabId } else { [string]$stateContainer.ActiveTabId }

        if ($wasScanning) {
            &$cancelHandleSearch "Host switched to '$targetLabel'; handle search cancelled."
        } else {
            $findSearchState.ActiveGen = ([int]$findSearchState.ActiveGen) + 1
            if ($hasWin -and $hadResults -and $script:FindHandleControls['TxtHandleStatus']) {
                $script:FindHandleControls['TxtHandleStatus'].Text = "Host switched to '$targetLabel'. Previous results cleared; search again to inspect handles."
            }
        }
        $findSearchState.Target = $targetLabel
        $findSearchState.TabId  = $activeTabIdNow

        if ($hadResults) {
            for ($i = $script:FindHandleResultsCol.Count - 1; $i -ge 0; $i--) {
                $script:FindHandleResultsCol.RemoveAt($i)
            }
        }
        if ($hasWin) {
            $script:ActiveFindHandleWin.Title = "Find Handle or DLL Substring [$targetLabel]"
        }
    }

    $executeHandleSearch = {
        $ctrls     = $script:FindHandleControls
        $txtBox    = $ctrls['TxtSearchHandle']
        $btnSearch = $ctrls['BtnSearchHandle']
        $btnCancel = $ctrls['BtnCancelSearchHandle']
        $pbSearch  = $ctrls['PbHandleSearch']
        $txtStatus = $ctrls['TxtHandleStatus']
        $findWin   = $script:ActiveFindHandleWin
        $localCol  = $script:FindHandleResultsCol

        $q = if ($txtBox) { $txtBox.Text.Trim() } else { "" }
        if ([string]::IsNullOrWhiteSpace($q)) {
            if ($txtStatus) { $txtStatus.Text = "Please enter a file name, folder path, DLL, or key substring to search." }
            return
        }

        $launchTabId  = if ($script:ActiveHostTab) { [string]$script:ActiveHostTab.TabId } else { [string]$stateContainer.ActiveTabId }
        $launchTarget = [string]$stateContainer.TargetDisplayName

        $findSearchState.ActiveGen  = ([int]$findSearchState.ActiveGen) + 1
        $findSearchState.IsScanning = $true
        $findSearchState.StartUtc   = [DateTime]::UtcNow
        $findSearchState.Query      = $q
        $findSearchState.Target     = $launchTarget
        $findSearchState.TabId      = $launchTabId
        $myGen       = [int]$findSearchState.ActiveGen
        $localState  = $findSearchState

        if ($btnSearch) { $btnSearch.IsEnabled = $false }
        if ($btnCancel) { $btnCancel.Visibility = [System.Windows.Visibility]::Visible }
        if ($pbSearch)  { $pbSearch.Visibility  = [System.Windows.Visibility]::Visible }
        if ($txtStatus) { $txtStatus.Text = "Searching across processes on '$launchTarget' for '$q'... (0.0s)" }
        if ($findSearchState.Timer) { $findSearchState.Timer.Start() }

        $cmdFind = @{
            CommandType = "FindHandles"
            Query       = $q
        }

        $localJss    = $jssAction
        $localQ      = $q
        $localTabId  = $launchTabId
        $localTarget = $launchTarget

        & $engineHandle.SendCommand $cmdFind ({
            param($res)
            if ($findWin -and $findWin.IsLoaded) {
                $findWin.Dispatcher.Invoke([Action]({
                    if ([int]$localState.ActiveGen -ne $myGen -or ($localTabId -and $localState.TabId -ne $localTabId)) { return }
                    $localState.IsScanning = $false
                    if ($localState.Timer) {
                        try { $localState.Timer.Stop() } catch {}
                    }
                    if ($btnSearch) { $btnSearch.IsEnabled = $true }
                    if ($btnCancel) { $btnCancel.Visibility = [System.Windows.Visibility]::Collapsed }
                    if ($pbSearch)  { $pbSearch.Visibility  = [System.Windows.Visibility]::Collapsed }
                    if ($res.Success -and $res.PayloadJson) {
                        $parsedList = $localJss.DeserializeObject($res.PayloadJson)
                        for ($i = $localCol.Count - 1; $i -ge 0; $i--) { $localCol.RemoveAt($i) }
                        if ($parsedList -and $parsedList.Count -gt 0) {
                            foreach ($item in $parsedList) {
                                [void]$localCol.Add([PSCustomObject]@{
                                    ProcessName = [string]$item['ProcessName']
                                    PID         = [int]$item['PID']
                                    Type        = [string]$item['Type']
                                    Handle      = [string]$item['Handle']
                                    Name        = [string]$item['Name']
                                    TabId       = $localTabId
                                    Host        = $localTarget
                                })
                            }
                            if ($txtStatus) {
                                $txtStatus.Text = "Found $($parsedList.Count) matching handle(s) and DLL(s) in $($res.ElapsedMs) ms."
                            }
                        } else {
                            if ($txtStatus) {
                                $txtStatus.Text = "0 matches found for '$localQ' ($($res.ElapsedMs) ms)."
                            }
                        }
                    } else {
                        if ($txtStatus) {
                            $txtStatus.Text = "Search failed: $($res.Error)"
                        }
                    }
                }))
            }
        }.GetNewClosure())
    }

    $closeSelectedHandle = {
        $gridHandles = $script:FindHandleControls['GridHandleResults']
        if (-not $gridHandles -or -not $gridHandles.SelectedItem) { return }
        $sel    = $gridHandles.SelectedItem
        $hVal   = [string]$sel.Handle
        $tVal   = [string]$sel.Type
        $pName  = [string]$sel.ProcessName
        $pidVal = [int]$sel.PID
        $nVal   = [string]$sel.Name

        $findOwner = if ($script:ActiveFindHandleWin -and $script:ActiveFindHandleWin.IsLoaded -and $script:ActiveFindHandleWin.IsVisible) { $script:ActiveFindHandleWin } else { $window }

        $curTabIdNow = if ($script:ActiveHostTab) { [string]$script:ActiveHostTab.TabId } else { [string]$stateContainer.ActiveTabId }
        $selTabId    = if ($sel.PSObject.Properties['TabId']) { [string]$sel.TabId } else { "" }
        $selHost     = if ($sel.PSObject.Properties['Host'])  { [string]$sel.Host }  else { "" }
        if ($selTabId -and $curTabIdNow -and $selTabId -ne $curTabIdNow) {
            $hostTag = if ($selHost) { " '$selHost'" } else { "" }
            [System.Windows.MessageBox]::Show(
                $findOwner,
                "Cannot close handle $hVal in '$pName' (PID $pidVal): search result belongs to host$hostTag ($selTabId), not active host '$($stateContainer.TargetDisplayName)'. Re-run search on the active host.",
                "PSRPM - Host Mismatch",
                [System.Windows.MessageBoxButton]::OK,
                [System.Windows.MessageBoxImage]::Warning
            ) | Out-Null
            return
        }

        if ($tVal -eq "DLL" -or [string]::IsNullOrWhiteSpace($hVal) -or $hVal -eq "N/A" -or ($tVal -and $tVal.StartsWith("["))) {
            [System.Windows.MessageBox]::Show(
                $findOwner,
                "Cannot close this handle entry ($($tVal): $nVal).",
                "PSRPM - Close Handle",
                [System.Windows.MessageBoxButton]::OK,
                [System.Windows.MessageBoxImage]::Information
            ) | Out-Null
            return
        }

        $warnMsg = "WARNING: Forcibly closing an active handle in '$pName' (PID $pidVal) can cause the target process to crash or become unstable.`n`nAre you sure you want to close handle $hVal ($nVal)?"
        $confirm = [System.Windows.MessageBox]::Show(
            $findOwner,
            $warnMsg,
            "PSRPM - Confirm Close Handle",
            [System.Windows.MessageBoxButton]::YesNo,
            [System.Windows.MessageBoxImage]::Warning
        )
        if ($confirm -ne [System.Windows.MessageBoxResult]::Yes) { return }

        $procCreateTime = if ($engineHandle -and $engineHandle.ProcessMap -and $engineHandle.ProcessMap.ContainsKey($pidVal)) {
            [long]$engineHandle.ProcessMap[$pidVal].CreateTime
        } else {
            0L
        }
        $procVmDummy = [PSCustomObject]@{
            PID        = $pidVal
            Name       = $pName
            CreateTime = $procCreateTime
        }
        $targetPid    = $pidVal
        $targetHnd    = $hVal
        $targetPName  = $pName
        $targetSel    = $sel
        $targetCol    = $script:FindHandleResultsCol
        $targetWin    = $script:ActiveFindHandleWin
        $targetStatus = $script:FindHandleControls['TxtHandleStatus']

        $closeCallback = {
            param($actionSuccess)
            if ($actionSuccess -eq $false) { return }
            $win = $targetWin
            if ($win -and $win.IsLoaded) {
                $win.Dispatcher.Invoke([Action]({
                    $col = $targetCol
                    if (-not $col) { return }
                    $removeIdx = -1
                    for ($i = $col.Count - 1; $i -ge 0; $i--) {
                        $item = $col[$i]
                        if ($item -eq $targetSel) {
                            $removeIdx = $i
                            break
                        }
                        $itemPid = [int]$item.PID
                        $itemHnd = [string]$item.Handle
                        $matchHnd = ($itemHnd.Trim().ToLowerInvariant() -eq $targetHnd.Trim().ToLowerInvariant())
                        if ($itemPid -eq $targetPid -and $matchHnd) {
                            $removeIdx = $i
                            break
                        }
                    }
                    if ($removeIdx -ge 0) {
                        [void]$col.RemoveAt($removeIdx)
                    }
                    $txtSt = $targetStatus
                    if ($txtSt) {
                        if ($removeIdx -ge 0) {
                            $txtSt.Text = "Successfully closed handle $targetHnd in '$targetPName' (PID $targetPid). Remaining matches: $($col.Count)."
                        } else {
                            $txtSt.Text = "Closed handle $targetHnd in '$targetPName' (PID $targetPid)."
                        }
                    }
                }))
            }
        }.GetNewClosure()

        &$invokeProcessAction "CloseHandle" $procVmDummy "Normal" $closeCallback $hVal "Mini" $tVal $nVal
    }

    $goToProcessInTree = {
        $gridHandles = $script:FindHandleControls['GridHandleResults']
        if (-not $gridHandles -or -not $gridHandles.SelectedItem) { return }
        $sel = $gridHandles.SelectedItem
        $findOwner = if ($script:ActiveFindHandleWin -and $script:ActiveFindHandleWin.IsLoaded -and $script:ActiveFindHandleWin.IsVisible) { $script:ActiveFindHandleWin } else { $window }
        $curTabIdNow = if ($script:ActiveHostTab) { [string]$script:ActiveHostTab.TabId } else { [string]$stateContainer.ActiveTabId }
        $selTabId    = if ($sel.PSObject.Properties['TabId']) { [string]$sel.TabId } else { "" }
        $selHost     = if ($sel.PSObject.Properties['Host'])  { [string]$sel.Host }  else { "" }
        if ($selTabId -and $curTabIdNow -and $selTabId -ne $curTabIdNow) {
            $hostTag = if ($selHost) { " '$selHost'" } else { "" }
            [System.Windows.MessageBox]::Show(
                $findOwner,
                "Search result belongs to host$hostTag ($selTabId), not active host '$($stateContainer.TargetDisplayName)'. Re-run search on the active host.",
                "PSRPM - Host Mismatch",
                [System.Windows.MessageBoxButton]::OK,
                [System.Windows.MessageBoxImage]::Warning
            ) | Out-Null
            return
        }
        &$jumpToProcessInMainGrid ([int]$sel.PID) $false ([string]$sel.ProcessName) $findOwner $true
    }

    $copySelectedPath = {
        $gridHandles = $script:FindHandleControls['GridHandleResults']
        if ($gridHandles -and $gridHandles.SelectedItem) {
            $sel = $gridHandles.SelectedItem
            if ($sel.Name) {
                [void](&$copyToClipboardSafe ([string]$sel.Name) "CLIPBOARD" "Copied object path '$($sel.Name)'.")
            }
        }
    }

    $actionShowFindHandle = {
        if ($script:ActiveFindHandleWin -and $script:ActiveFindHandleWin.IsLoaded) {
            if ($script:ActiveFindHandleWin.WindowState -eq [System.Windows.WindowState]::Minimized) {
                $script:ActiveFindHandleWin.WindowState = [System.Windows.WindowState]::Normal
            }
            $script:ActiveFindHandleWin.Activate()
            $txt = $script:FindHandleControls['TxtSearchHandle']
            if ($txt) { [void]$txt.Focus() }
            return
        }

        # Clear any previous search results so fresh modal opens cleanly
        for ($i = $script:FindHandleResultsCol.Count - 1; $i -ge 0; $i--) { $script:FindHandleResultsCol.RemoveAt($i) }

        $fBytes  = [System.IO.File]::ReadAllBytes($findHandleXamlPath)
        $msFind  = [System.IO.MemoryStream]::new($fBytes)
        $findWin = [System.Windows.Markup.XamlReader]::Load($msFind)
        $msFind.Close()

        $findWin.Owner = $window
        if ($appIconFrame) { $findWin.Icon = $appIconFrame }
        $findWin.Title = "Find Handle or DLL Substring [$($stateContainer.TargetDisplayName)]"

        # Apply active theme brushes from main window
        &$syncDialogThemeBrushes $findWin

        $txtSearchHandle      = $findWin.FindName("TxtSearchHandle")
        $btnSearchHandle      = $findWin.FindName("BtnSearchHandle")
        $btnCancelSearch      = $findWin.FindName("BtnCancelSearchHandle")
        $pbHandleSearch       = $findWin.FindName("PbHandleSearch")
        $txtHandleStatus      = $findWin.FindName("TxtHandleStatus")
        $gridHandles          = $findWin.FindName("GridHandleResults")
        $ctxCloseHandle       = $findWin.FindName("CtxCloseHandle")
        $ctxGoToProcess       = $findWin.FindName("CtxGoToProcess")
        $ctxCopyPath          = $findWin.FindName("CtxCopyPath")
        $btnCloseHandle       = $findWin.FindName("BtnCloseHandle")
        $btnGoToProcess       = $findWin.FindName("BtnGoToProcess")
        $btnCopyPath          = $findWin.FindName("BtnCopyPath")
        $btnCloseDlg          = $findWin.FindName("BtnCloseDlg")

        if ($txtSearchHandle) { $txtSearchHandle.Text = "" }
        if ($txtHandleStatus) { $txtHandleStatus.Text = "Enter a file name, folder path, DLL, or registry key to search across processes." }

        $script:ActiveFindHandleWin = $findWin
        $script:FindHandleControls = @{
            TxtSearchHandle       = $txtSearchHandle
            BtnSearchHandle       = $btnSearchHandle
            BtnCancelSearchHandle = $btnCancelSearch
            PbHandleSearch        = $pbHandleSearch
            TxtHandleStatus       = $txtHandleStatus
            GridHandleResults     = $gridHandles
        }

        $findSearchState.IsScanning = $false
        $findTimer = [System.Windows.Threading.DispatcherTimer]::new([System.Windows.Threading.DispatcherPriority]::Background, $findWin.Dispatcher)
        $findTimer.Interval = [TimeSpan]::FromMilliseconds(150)
        $findTimer.add_Tick({
            if ($findSearchState.IsScanning -and $script:FindHandleControls['TxtHandleStatus']) {
                $elSec = ([DateTime]::UtcNow - $findSearchState.StartUtc).TotalSeconds
                $script:FindHandleControls['TxtHandleStatus'].Text = ("Searching '{0}' across processes on '{1}'... ({2:F1}s)" -f $findSearchState.Query, $findSearchState.Target, $elSec)
            }
        })
        $findSearchState.Timer = $findTimer

        if ($gridHandles) {
            $gridHandles.ItemsSource = $script:FindHandleResultsCol
            $gridHandles.add_MouseDoubleClick({
                param($s, $e)
                $dg = $script:FindHandleControls['GridHandleResults']
                if (-not $dg) { return }
                $dep = [System.Windows.DependencyObject]$e.OriginalSource
                while ($dep -ne $null -and $dep -ne $dg) {
                    if ($dep -is [System.Windows.Controls.DataGridRow]) {
                        if ($dg.SelectedItem) {
                            &$goToProcessInTree
                        }
                        break
                    }
                    if ($dep -is [System.Windows.Media.Visual] -or $dep -is [System.Windows.Media.Media3D.Visual3D]) {
                        $dep = [System.Windows.Media.VisualTreeHelper]::GetParent($dep)
                    } else {
                        $dep = [System.Windows.LogicalTreeHelper]::GetParent($dep)
                    }
                }
            })
        }

        if ($btnSearchHandle) { $btnSearchHandle.add_Click({ &$executeHandleSearch }) }
        if ($btnCancelSearch) { $btnCancelSearch.add_Click({ &$cancelHandleSearch "Search cancelled by user." }) }
        if ($txtSearchHandle) {
            $txtSearchHandle.add_KeyDown({
                param($s, $e)
                if ($e.Key -eq [System.Windows.Input.Key]::Enter) {
                    &$executeHandleSearch
                    $e.Handled = $true
                }
            })
        }
        if ($btnCloseHandle) { $btnCloseHandle.add_Click({ &$closeSelectedHandle }) }
        if ($ctxCloseHandle) { $ctxCloseHandle.add_Click({ &$closeSelectedHandle }) }
        if ($btnGoToProcess) { $btnGoToProcess.add_Click({ &$goToProcessInTree }) }
        if ($ctxGoToProcess) { $ctxGoToProcess.add_Click({ &$goToProcessInTree }) }
        if ($btnCopyPath)    { $btnCopyPath.add_Click({ &$copySelectedPath }) }
        if ($ctxCopyPath)    { $ctxCopyPath.add_Click({ &$copySelectedPath }) }
        if ($btnCloseDlg)    { $btnCloseDlg.add_Click({ if ($script:ActiveFindHandleWin) { $script:ActiveFindHandleWin.Close() } }) }

        $findWin.add_KeyDown({
            param($s, $e)
            $dg = $script:FindHandleControls['GridHandleResults']
            $mods = [System.Windows.Input.Keyboard]::Modifiers
            $isCtrl = ($mods -band [System.Windows.Input.ModifierKeys]::Control) -ne 0
            if ($e.Key -eq [System.Windows.Input.Key]::Escape) {
                if ($findSearchState.IsScanning) {
                    &$cancelHandleSearch "Search cancelled by user."
                } elseif ($script:ActiveFindHandleWin) {
                    $script:ActiveFindHandleWin.Close()
                }
                $e.Handled = $true
            } elseif ($e.Key -eq [System.Windows.Input.Key]::Delete -and $dg -and $dg.IsKeyboardFocusWithin) {
                &$closeSelectedHandle
                $e.Handled = $true
            } elseif ($e.Key -eq [System.Windows.Input.Key]::Enter -and $dg -and $dg.IsKeyboardFocusWithin) {
                &$goToProcessInTree
                $e.Handled = $true
            } elseif ($isCtrl -and $e.Key -eq [System.Windows.Input.Key]::C -and $dg -and $dg.IsKeyboardFocusWithin) {
                &$copySelectedPath
                $e.Handled = $true
            }
        })

        $findWin.add_Closed({
            &$cancelHandleSearch ""
            $findSearchState.Timer = $null
            for ($i = $script:FindHandleResultsCol.Count - 1; $i -ge 0; $i--) { $script:FindHandleResultsCol.RemoveAt($i) }
            $script:ActiveFindHandleWin = $null
            $script:FindHandleControls.Clear()
        })

        &$registerDialogRenderFlush $findWin
        $findWin.Show()
        if ($txtSearchHandle) {
            [void]$txtSearchHandle.Focus()
        }
    }

    $menuFind            = $window.FindName("MenuFind")
    $menuFindFilter      = $window.FindName("MenuFindFilter")
    $menuFindClearFilter = $window.FindName("MenuFindClearFilter")
    $menuFindHandle      = $window.FindName("MenuFindHandle")
    $btnFindHandleOrDll  = $window.FindName("BtnFindHandleOrDll")
    if ($menuFindHandle)     { $menuFindHandle.add_Click({ &$actionShowFindHandle }) }
    if ($btnFindHandleOrDll) { $btnFindHandleOrDll.add_Click({ &$actionShowFindHandle }) }
    if ($menuFindFilter) {
        $menuFindFilter.add_Click({
            if ($mainTabs -and $mainTabs.SelectedIndex -eq 1 -and $txtSearchServices) {
                $txtSearchServices.Focus()
                $txtSearchServices.SelectAll()
            } elseif ($mainTabs -and $mainTabs.SelectedIndex -eq 2 -and $txtSearchNetwork) {
                $txtSearchNetwork.Focus()
                $txtSearchNetwork.SelectAll()
            } elseif ($txtSearch) {
                $txtSearch.Focus()
                $txtSearch.SelectAll()
            }
        })
    }
    if ($menuFindClearFilter) {
        $menuFindClearFilter.add_Click({
            if ($mainTabs -and $mainTabs.SelectedIndex -eq 1 -and $txtSearchServices) {
                $txtSearchServices.Text = ""
                if ($updateServicesFilter) { &$updateServicesFilter }
                if ($gridServices) { $gridServices.Focus() }
            } elseif ($mainTabs -and $mainTabs.SelectedIndex -eq 2 -and $txtSearchNetwork) {
                $txtSearchNetwork.Text = ""
                if ($refreshNetFiltersView) { &$refreshNetFiltersView }
                if ($netUiState -and $netUiState.SubMode -eq "Sockets" -and $gridNetworkSockets) { $gridNetworkSockets.Focus() }
                elseif ($gridNetworkTimeline) { $gridNetworkTimeline.Focus() }
            } else {
                if ($txtSearch) { $txtSearch.Text = "" }
                $stateContainer.FilterText = ""
                $stateContainer.CategoryFilter = ""
                if ($updateLegendFilterUi) { &$updateLegendFilterUi }
                if ($engineHandle -and $engineHandle.RefreshTree) { & $engineHandle.RefreshTree }
                if ($gridProcesses) { $gridProcesses.Focus() }
            }
        })
    }
    if ($menuFind) {
        $menuFind.add_SubmenuOpened({
            $hasActiveFilter = $false
            if ($mainTabs -and $mainTabs.SelectedIndex -eq 1) {
                $hasActiveFilter = ($txtSearchServices -and $txtSearchServices.Text.Length -gt 0)
            } elseif ($mainTabs -and $mainTabs.SelectedIndex -eq 2) {
                $hasActiveFilter = ($txtSearchNetwork -and $txtSearchNetwork.Text.Length -gt 0)
            } else {
                $hasActiveFilter = (($txtSearch -and $txtSearch.Text.Length -gt 0) -or -not [string]::IsNullOrEmpty([string]$stateContainer.CategoryFilter))
            }
            if ($menuFindClearFilter) { $menuFindClearFilter.IsEnabled = $hasActiveFilter }
        })
    }

    # 15B. Opt-In Per-Process Kernel Network Monitoring (ETW) Controls & Banner
    $menuViewNetEtw       = $window.FindName("MenuViewNetEtw")
    $menuColTreeNet       = $window.FindName("MenuColTreeNet")
    $menuColNetRxTx       = $window.FindName("MenuColNetRxTx")
    $btnToolbarNetEtw     = $window.FindName("BtnToolbarNetEtw")
    $ellNetEtwDot         = $window.FindName("EllNetEtwDot")
    $txtNetEtwBtn         = $window.FindName("TxtNetEtwBtn")
    $btnToolbarNetRxTx    = $window.FindName("BtnToolbarNetRxTx")
    $netEtwAlertBanner    = $window.FindName("NetEtwAlertBanner")
    $bdNetEtwBannerBadge  = $window.FindName("BdNetEtwBannerBadge")
    $txtNetEtwBannerBadge = $window.FindName("TxtNetEtwBannerBadge")
    $txtNetEtwBannerMsg   = $window.FindName("TxtNetEtwBannerMsg")
    $btnNetEtwResume      = $window.FindName("BtnNetEtwResume")
    $btnNetEtwTurnOff     = $window.FindName("BtnNetEtwTurnOff")
    $btnNetEtwDismiss     = $window.FindName("BtnNetEtwDismiss")
    $colNetTotal          = $window.FindName("ColNetTotal")
    $colTreeNet           = $window.FindName("ColTreeNet")
    $colNetRx             = $window.FindName("ColNetRx")
    $colNetTx             = $window.FindName("ColNetTx")

    $syncNetColumnVisibility = {
        &$applyColumnLayout $false
    }

    $updateNetEtwUi = {
        param([int]$cap, [int]$evRate)
        if ($script:ActiveHostTab) {
            $script:ActiveHostTab.NetEtwCap = $cap
            $script:ActiveHostTab.NetEtwEventsPerSec = $evRate
            $script:ActiveHostTab.EnableNetEtw = [bool]$stateContainer.EnableNetEtw
        }
        $isEnabled = [bool]$stateContainer.EnableNetEtw
        if ($menuViewNetEtw) { $menuViewNetEtw.IsChecked = $isEnabled }

        if ($ellNetEtwDot -and $txtNetEtwBtn) {
            switch ($cap) {
                1 {
                    $ellNetEtwDot.Fill = &$getFrozenBrush "#0EA5E9"
                    $txtNetEtwBtn.Text = if ($evRate -gt 0) { "Net ETW ($evRate/s)" } else { "Net ETW: ON" }
                }
                2 {
                    $ellNetEtwDot.Fill = &$getFrozenBrush "#F59E0B"
                    $txtNetEtwBtn.Text = "Net ETW (Paused)"
                }
                3 {
                    $ellNetEtwDot.Fill = &$getFrozenBrush "#64748B"
                    $txtNetEtwBtn.Text = "Net ETW (Admin)"
                }
                default {
                    $ellNetEtwDot.Fill = &$getFrozenBrush "#94A3B8"
                    $txtNetEtwBtn.Text = if ($isEnabled) { "Net ETW..." } else { "Net ETW" }
                }
            }
        }
        if ($btnToolbarNetRxTx) {
            $btnToolbarNetRxTx.Visibility = if ($cap -eq 1) { [System.Windows.Visibility]::Visible } else { [System.Windows.Visibility]::Collapsed }
        }
        if ($menuColTreeNet) {
            $menuColTreeNet.IsChecked = $script:ShowTreeNetCol
            $menuColTreeNet.IsEnabled = $isEnabled
        }
        if ($menuColNetRxTx) {
            $menuColNetRxTx.IsChecked = $script:ShowRxTxCols
            $menuColNetRxTx.IsEnabled = $isEnabled
        }

        &$syncNetColumnVisibility

        if ($netEtwAlertBanner) {
            if ($cap -eq 0 -or $cap -eq 1) {
                $script:NetBannerDismissedCap = 0
                if ($script:ActiveHostTab) { $script:ActiveHostTab.NetBannerDismissedCap = 0 }
                $netEtwAlertBanner.Visibility = [System.Windows.Visibility]::Collapsed
            } elseif ($script:NetBannerDismissedCap -ne $cap) {
                $palBanner = if ($stateContainer.ThemePalette) { $stateContainer.ThemePalette } else { [PSRPMThemeRegistry]::GetPalette($(if ($stateContainer.CurrentTheme) { $stateContainer.CurrentTheme } else { "Light" })) }
                $netEtwAlertBanner.Visibility = [System.Windows.Visibility]::Visible
                if ($cap -eq 2) {
                    $c2 = $palBanner.Banner.Cap2
                    $netEtwAlertBanner.Background  = &$getFrozenBrush $c2.Bg
                    $netEtwAlertBanner.BorderBrush = &$getFrozenBrush $c2.Border
                    if ($bdNetEtwBannerBadge)  { $bdNetEtwBannerBadge.Background = &$getFrozenBrush $c2.BadgeBg }
                    if ($txtNetEtwBannerBadge) { $txtNetEtwBannerBadge.Text = "CIRCUIT BREAKER" }
                    if ($txtNetEtwBannerMsg)   {
                        $txtNetEtwBannerMsg.Text = "Per-process Network ETW auto-paused after exceeding 25,000 events/sec ($evRate/s) to protect host CPU. Click Resume to restart."
                        $txtNetEtwBannerMsg.Foreground = &$getFrozenBrush $c2.Fg
                    }
                    if ($btnNetEtwResume) {
                        $btnNetEtwResume.Visibility  = [System.Windows.Visibility]::Visible
                        $btnNetEtwResume.Background  = &$getFrozenBrush $c2.BtnBg
                        $btnNetEtwResume.Foreground  = &$getFrozenBrush $c2.BtnFg
                    }
                    if ($btnNetEtwTurnOff) { $btnNetEtwTurnOff.Foreground = &$getFrozenBrush $c2.Fg }
                    if ($btnNetEtwDismiss) { $btnNetEtwDismiss.Foreground = &$getFrozenBrush $c2.MutedFg }
                } elseif ($cap -eq 3) {
                    $c3 = $palBanner.Banner.Cap3
                    $netEtwAlertBanner.Background  = &$getFrozenBrush $c3.Bg
                    $netEtwAlertBanner.BorderBrush = &$getFrozenBrush $c3.Border
                    if ($bdNetEtwBannerBadge)  { $bdNetEtwBannerBadge.Background = &$getFrozenBrush $c3.BadgeBg }
                    if ($txtNetEtwBannerBadge) { $txtNetEtwBannerBadge.Text = "TIER 1 FALLBACK" }
                    if ($txtNetEtwBannerMsg)   {
                        $txtNetEtwBannerMsg.Text = "Kernel Network ETW requires Administrators or Performance Log Users on target host. System-wide NET rate remains active."
                        $txtNetEtwBannerMsg.Foreground = &$getFrozenBrush $c3.Fg
                    }
                    if ($btnNetEtwResume)  { $btnNetEtwResume.Visibility  = [System.Windows.Visibility]::Collapsed }
                    if ($btnNetEtwTurnOff) { $btnNetEtwTurnOff.Foreground = &$getFrozenBrush $c3.Fg }
                    if ($btnNetEtwDismiss) { $btnNetEtwDismiss.Foreground = &$getFrozenBrush $c3.MutedFg }
                } else {
                    $ce = $palBanner.Banner.CapErr
                    $netEtwAlertBanner.Background  = &$getFrozenBrush $ce.Bg
                    $netEtwAlertBanner.BorderBrush = &$getFrozenBrush $ce.Border
                    if ($bdNetEtwBannerBadge)  { $bdNetEtwBannerBadge.Background = &$getFrozenBrush $ce.BadgeBg }
                    if ($txtNetEtwBannerBadge) { $txtNetEtwBannerBadge.Text = "ETW UNAVAILABLE" }
                    if ($txtNetEtwBannerMsg)   {
                        $txtNetEtwBannerMsg.Text = "Unable to start Microsoft-Windows-Kernel-Network ETW session on target host."
                        $txtNetEtwBannerMsg.Foreground = &$getFrozenBrush $ce.Fg
                    }
                    if ($btnNetEtwResume)  { $btnNetEtwResume.Visibility  = [System.Windows.Visibility]::Collapsed }
                    if ($btnNetEtwTurnOff) { $btnNetEtwTurnOff.Foreground = &$getFrozenBrush $ce.Fg }
                    if ($btnNetEtwDismiss) { $btnNetEtwDismiss.Foreground = &$getFrozenBrush $ce.MutedFg }
                }
            } else {
                $netEtwAlertBanner.Visibility = [System.Windows.Visibility]::Collapsed
            }
        }
        if ($script:OnNetEtwStateUpdated) {
            &$script:OnNetEtwStateUpdated
        }
    }
    $script:UpdateNetEtwUi = $updateNetEtwUi
    $stateContainer.OnNetEtwStateChanged = $updateNetEtwUi

    $setNetEtwEnabled = {
        param([bool]$enable, [bool]$resetBreaker = $false)
        $script:NetBannerDismissedCap = 0
        if ($script:ActiveHostTab) { $script:ActiveHostTab.NetBannerDismissedCap = 0 }
        $stateContainer.EnableNetEtw = $enable
        if (-not $enable) {
            $stateContainer.NetEtwCap = 0
            $stateContainer.NetEtwEventsPerSec = 0
            if ($engineHandle -and $engineHandle.ProcessMap) {
                foreach ($vmNet in $engineHandle.ProcessMap.Values) {
                    $vmNet.UpdateNetwork(0L, 0L)
                    $vmNet.UpdateTreeNetwork(0L, 0L)
                }
            }
        }
        if ($script:ActiveHostTab) { $script:ActiveHostTab.EnableNetEtw = $enable }
        &$updateNetEtwUi $(if ($enable) { if ($stateContainer.NetEtwCap -eq 1) { 1 } else { 0 } } else { 0 }) 0
        if ($engineHandle -and $engineHandle.SendCommand) {
            & $engineHandle.SendCommand @{
                CommandType  = "SetNetEtw"
                Enable       = $enable
                ResetBreaker = $resetBreaker
            } $null
        }
    }

    if ($btnToolbarNetEtw) {
        $btnToolbarNetEtw.add_Click({
            $want = (-not [bool]$stateContainer.EnableNetEtw)
            &$setNetEtwEnabled $want $want
        })
    }
    if ($menuViewNetEtw) {
        $menuViewNetEtw.add_Click({
            $want = [bool]$menuViewNetEtw.IsChecked
            &$setNetEtwEnabled $want $want
        })
    }
    if ($btnToolbarNetRxTx) {
        $btnToolbarNetRxTx.add_Click({
            $script:ShowRxTxCols = (-not $script:ShowRxTxCols)
            if ($menuColNetRxTx) { $menuColNetRxTx.IsChecked = $script:ShowRxTxCols }
            &$syncNetColumnVisibility
        })
    }
    if ($menuColNetRxTx) {
        $menuColNetRxTx.add_Click({
            $script:ShowRxTxCols = [bool]$menuColNetRxTx.IsChecked
            &$syncNetColumnVisibility
        })
    }
    if ($menuColTreeNet) {
        $menuColTreeNet.add_Click({
            $script:ShowTreeNetCol = [bool]$menuColTreeNet.IsChecked
            &$syncNetColumnVisibility
        })
    }
    if ($btnNetEtwResume)  { $btnNetEtwResume.add_Click({ &$setNetEtwEnabled $true $true }) }
    if ($btnNetEtwTurnOff) { $btnNetEtwTurnOff.add_Click({ &$setNetEtwEnabled $false $true }) }
    if ($btnNetEtwDismiss) {
        $btnNetEtwDismiss.add_Click({
            $script:NetBannerDismissedCap = [int]$stateContainer.NetEtwCap
            if ($script:ActiveHostTab) { $script:ActiveHostTab.NetBannerDismissedCap = [int]$stateContainer.NetEtwCap }
            if ($netEtwAlertBanner) { $netEtwAlertBanner.Visibility = [System.Windows.Visibility]::Collapsed }
        })
    }

    # 15D. Process Baseline Snapshot & Live Delta Markers (Ctrl+B / View Menu)
    $menuViewBaseline      = $window.FindName("MenuViewBaseline")
    $menuViewClearBaseline = $window.FindName("MenuViewClearBaseline")
    $badgeBaselineActive   = $window.FindName("BadgeBaselineActive")
    $txtBaselineLabel      = $window.FindName("TxtBaselineLabel")
    $btnClearBaseline      = $window.FindName("BtnClearBaseline")

    $syncBaselineUi = {
        $activeTab = $script:ActiveHostTab
        $hasBase = if ($activeTab) { [bool]$activeTab.HasBaseline } else { [bool]$stateContainer.HasBaseline }
        $baseTime = if ($activeTab -and $activeTab.BaselineTimeText) { [string]$activeTab.BaselineTimeText } else { "Now" }
        $stateContainer.HasBaseline = $hasBase
        $stateContainer.BaselineSnapshots = if ($activeTab) { $activeTab.BaselineSnapshots } else { $stateContainer.BaselineSnapshots }

        if ($hasBase) {
            if ($badgeBaselineActive) { $badgeBaselineActive.Visibility = [System.Windows.Visibility]::Visible }
            if ($txtBaselineLabel)    { $txtBaselineLabel.Text = "Baseline $baseTime" }
            if ($menuViewBaseline)    { $menuViewBaseline.Header = "Refresh Process _Baseline" }
            if ($menuViewClearBaseline) { $menuViewClearBaseline.IsEnabled = $true }
        } else {
            if ($badgeBaselineActive) { $badgeBaselineActive.Visibility = [System.Windows.Visibility]::Collapsed }
            if ($menuViewBaseline)    { $menuViewBaseline.Header = "Capture Process _Baseline" }
            if ($menuViewClearBaseline) { $menuViewClearBaseline.IsEnabled = $false }
        }
    }

    $actionSetBaseline = {
        $snapMap = @{}
        $capturedAt = [DateTime]::Now.ToString("HH:mm:ss")
        if ($engineHandle -and $engineHandle.ProcessMap) {
            foreach ($vm in $engineHandle.ProcessMap.Values) {
                $snapMap[[int]$vm.PID] = @{
                    CreateTime   = [string]$vm.CreateTime
                    CPU          = [double]$vm.CPU
                    PrivateBytes = [long]$vm.PrivateBytes
                    MemoryBytes  = [long]$vm.MemoryBytes
                    Handles      = [int]$vm.Handles
                }
                $vm.SetBaselineState($true, $false, [long]$vm.PrivateBytes, [long]$vm.MemoryBytes, [int]$vm.Handles, [double]$vm.CPU)
            }
        }
        $stateContainer.HasBaseline       = $true
        $stateContainer.BaselineSnapshots = $snapMap
        if ($script:ActiveHostTab) {
            $script:ActiveHostTab.HasBaseline       = $true
            $script:ActiveHostTab.BaselineTimeText  = $capturedAt
            $script:ActiveHostTab.BaselineSnapshots = $snapMap
        }
        &$syncBaselineUi
        if ($engineHandle -and $engineHandle.RefreshTree) { & $engineHandle.RefreshTree }
        &$writeAuditLog "BASELINE" "Captured baseline snapshot at $capturedAt across $($snapMap.Count) processes."
    }

    $actionClearBaseline = {
        if ($engineHandle -and $engineHandle.ProcessMap) {
            foreach ($vm in $engineHandle.ProcessMap.Values) {
                $vm.ClearBaseline()
            }
        }
        $stateContainer.HasBaseline       = $false
        $stateContainer.BaselineSnapshots = $null
        if ($script:ActiveHostTab) {
            $script:ActiveHostTab.HasBaseline       = $false
            $script:ActiveHostTab.BaselineTimeText  = ""
            $script:ActiveHostTab.BaselineSnapshots = @{}
        }
        &$syncBaselineUi
        if ($engineHandle -and $engineHandle.RefreshTree) { & $engineHandle.RefreshTree }
        &$writeAuditLog "BASELINE" "Cleared process baseline snapshot."
    }

    $actionToggleBaseline = {
        if ([bool]$stateContainer.HasBaseline) {
            &$actionClearBaseline
        } else {
            &$actionSetBaseline
        }
    }

    if ($menuViewBaseline)      { $menuViewBaseline.add_Click({ &$actionSetBaseline }) }
    if ($menuViewClearBaseline) { $menuViewClearBaseline.add_Click({ &$actionClearBaseline }) }
    if ($btnClearBaseline)      { $btnClearBaseline.add_Click({ &$actionClearBaseline }) }

    # 15E. Network Activity Controller (TCPView Active Sockets + ETW Activity Stream)
    $mainTabs                  = $window.FindName("MainTabControl")
    $btnNetModeSockets         = $window.FindName("BtnNetModeSockets")
    $btnNetModeTimeline        = $window.FindName("BtnNetModeTimeline")
    $btnNetRefreshSockets      = $window.FindName("BtnNetRefreshSockets")
    $chkNetAutoRefresh         = $window.FindName("ChkNetAutoRefresh")
    $btnNetCloseConn           = $window.FindName("BtnNetCloseConn")
    $panelNetSocketFilters     = $window.FindName("PanelNetSocketFilters")
    $panelNetTimelineFilters   = $window.FindName("PanelNetTimelineFilters")
    $chipNetTcp4               = $window.FindName("ChipNetTcp4")
    $chipNetTcp6               = $window.FindName("ChipNetTcp6")
    $chipNetUdp4               = $window.FindName("ChipNetUdp4")
    $chipNetUdp6               = $window.FindName("ChipNetUdp6")
    $chipNetEstablished        = $window.FindName("ChipNetEstablished")
    $chipNetListening          = $window.FindName("ChipNetListening")
    $chipNetSynSent            = $window.FindName("ChipNetSynSent")
    $chipNetTimeWait           = $window.FindName("ChipNetTimeWait")
    $chipNetRecv               = $window.FindName("ChipNetRecv")
    $chipNetSend               = $window.FindName("ChipNetSend")
    $btnNetClear               = $window.FindName("BtnNetClear")
    $btnNetExportCsv           = $window.FindName("BtnNetExportCsv")
    $txtNetActivitySummary     = $window.FindName("TxtNetActivitySummary")
    $txtNetStatusCounts        = $window.FindName("TxtNetStatusCounts")
    $txtSearchNetwork          = $window.FindName("TxtSearchNetwork")
    $btnClearSearchNetwork     = $window.FindName("BtnClearSearchNetwork")
    $netTabNoticeBanner        = $window.FindName("NetTabNoticeBanner")
    $txtNetBannerTitle         = $window.FindName("TxtNetBannerTitle")
    $txtNetBannerDetail        = $window.FindName("TxtNetBannerDetail")
    $btnNetBannerEnableEtw     = $window.FindName("BtnNetBannerEnableEtw")
    $btnNetBannerSwitchSockets = $window.FindName("BtnNetBannerSwitchSockets")
    $gridNetworkSockets        = $window.FindName("GridNetworkSockets")
    $gridNetworkTimeline       = $window.FindName("GridNetworkTimeline")
    $netEmptyStateOverlay      = $window.FindName("NetEmptyStateOverlay")
    $txtNetEmptyTitle          = $window.FindName("TxtNetEmptyTitle")
    $txtNetEmptyHint           = $window.FindName("TxtNetEmptyHint")

    $netSocketsCollection  = [System.Collections.ObjectModel.ObservableCollection[Object]]::new()
    $netTimelineCollection = [System.Collections.ObjectModel.ObservableCollection[Object]]::new()
    if ($gridNetworkSockets)  { $gridNetworkSockets.ItemsSource  = $netSocketsCollection }
    if ($gridNetworkTimeline) { $gridNetworkTimeline.ItemsSource = $netTimelineCollection }

    # Direct assignment avoids PowerShell enumerating an empty ListCollectionView (IEnumerable) into $null
    $netSocketsView  = [System.Windows.Data.CollectionViewSource]::GetDefaultView($netSocketsCollection)
    $netTimelineView = [System.Windows.Data.CollectionViewSource]::GetDefaultView($netTimelineCollection)

    $netUiState = @{
        SubMode        = "Sockets"
        InFlight       = $false
        FilterTcp4     = $true
        FilterTcp6     = $true
        FilterUdp4     = $true
        FilterUdp6     = $true
        FilterEst      = $false
        FilterListen   = $false
        FilterSynSent  = $false
        FilterTimeWait = $false
        FilterRecv     = $false
        FilterSend     = $false
        SearchText     = ""
    }

    if ($netSocketsView) {
        $netSocketsView.Filter = & {
            param($localFilterState, $localTestFilter)
            return ([Predicate[Object]]{
                param($item)
                if (-not $item) { return $false }
                $proto = [string]$item.Protocol
                $st    = [string]$item.State
                $protoMatch = switch ($proto) {
                    "TCP"   { [bool]$localFilterState.FilterTcp4 }
                    "TCPv6" { [bool]$localFilterState.FilterTcp6 }
                    "UDP"   { [bool]$localFilterState.FilterUdp4 }
                    "UDPv6" { [bool]$localFilterState.FilterUdp6 }
                    default { $true }
                }
                if (-not $protoMatch) { return $false }
                if ($localFilterState.FilterEst -or $localFilterState.FilterListen -or $localFilterState.FilterSynSent -or $localFilterState.FilterTimeWait) {
                    $matchState = (
                        ($localFilterState.FilterEst      -and ($st -eq "Established")) -or
                        ($localFilterState.FilterListen   -and ($st -eq "Listen" -or $st -eq "Listening")) -or
                        ($localFilterState.FilterSynSent  -and ($st -eq "Syn Sent")) -or
                        ($localFilterState.FilterTimeWait -and ($st -eq "Time Wait" -or $st -eq "Close Wait"))
                    )
                    if (-not $matchState) { return $false }
                }
                $q = [string]$localFilterState.SearchText
                if ($q) {
                    $pq = $localFilterState.ParsedQuery
                    if ($null -ne $pq -and $null -ne $localTestFilter) {
                        return (& $localTestFilter $pq $item "Socket")
                    }
                    return (
                        (([string]$item.ProcessName).IndexOf($q, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) -or
                        (([string]$item.PIDDisplay).IndexOf($q, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) -or
                        ($proto.IndexOf($q, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) -or
                        (([string]$item.LocalAddress).IndexOf($q, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) -or
                        (([string]$item.LocalPortDisplay).IndexOf($q, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) -or
                        (([string]$item.LocalEndpoint).IndexOf($q, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) -or
                        (([string]$item.RemoteAddress).IndexOf($q, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) -or
                        (([string]$item.RemotePortDisplay).IndexOf($q, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) -or
                        (([string]$item.RemoteEndpoint).IndexOf($q, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) -or
                        ($st.IndexOf($q, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) -or
                        (([string]$item.CreateTime).IndexOf($q, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) -or
                        (([string]$item.ModuleName).IndexOf($q, [System.StringComparison]::OrdinalIgnoreCase) -ge 0)
                    )
                }
                return $true
            }.GetNewClosure())
        } $netUiState $fnTestFilterMod
    }
    if ($netTimelineView) {
        $netTimelineView.Filter = & {
            param($localFilterState, $localTestFilter)
            return ([Predicate[Object]]{
                param($item)
                if (-not $item) { return $false }
                if ($localFilterState.FilterRecv -or $localFilterState.FilterSend) {
                    $matchDir = (($localFilterState.FilterRecv -and [bool]$item.IsRecv) -or ($localFilterState.FilterSend -and [bool]$item.IsSend))
                    if (-not $matchDir) { return $false }
                }
                $q = [string]$localFilterState.SearchText
                if ($q) {
                    $pq = $localFilterState.ParsedQuery
                    if ($null -ne $pq -and $null -ne $localTestFilter) {
                        return (& $localTestFilter $pq $item "Timeline")
                    }
                    return (
                        (([string]$item.ProcessName).IndexOf($q, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) -or
                        (([string]$item.PID).IndexOf($q, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) -or
                        (([string]$item.Operation).IndexOf($q, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) -or
                        (([string]$item.Detail).IndexOf($q, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) -or
                        (([string]$item.Category).IndexOf($q, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) -or
                        (([string]$item.User).IndexOf($q, [System.StringComparison]::OrdinalIgnoreCase) -ge 0)
                    )
                }
                return $true
            }.GetNewClosure())
        } $netUiState $fnTestFilterMod
    }

    $resolveNetBrushes = {
        $b = if ($stateContainer.ThemePalette -and $stateContainer.ThemePalette.Brushes) { $stateContainer.ThemePalette.Brushes } else { ([PSRPMThemeRegistry]::GetPalette("Light")).Brushes }
        return @{
            TcpBg      = if ($b['BrushBadgeTcpBg'])      { [string]$b['BrushBadgeTcpBg'] }      else { "#E0F2FE" }
            TcpFg      = if ($b['BrushBadgeTcpFg'])      { [string]$b['BrushBadgeTcpFg'] }      else { "#075985" }
            UdpBg      = if ($b['BrushBadgeUdpBg'])      { [string]$b['BrushBadgeUdpBg'] }      else { "#FEF3C7" }
            UdpFg      = if ($b['BrushBadgeUdpFg'])      { [string]$b['BrushBadgeUdpFg'] }      else { "#92400E" }
            EstBg      = if ($b['BrushStateEstBg'])      { [string]$b['BrushStateEstBg'] }      else { "#DCFCE7" }
            EstFg      = if ($b['BrushStateEstFg'])      { [string]$b['BrushStateEstFg'] }      else { "#166534" }
            ListenBg   = if ($b['BrushStateListenBg'])   { [string]$b['BrushStateListenBg'] }   else { "#E2E8F0" }
            ListenFg   = if ($b['BrushStateListenFg'])   { [string]$b['BrushStateListenFg'] }   else { "#334155" }
            TimeWaitBg = if ($b['BrushStateTimeWaitBg']) { [string]$b['BrushStateTimeWaitBg'] } else { "#FFEDD5" }
            TimeWaitFg = if ($b['BrushStateTimeWaitFg']) { [string]$b['BrushStateTimeWaitFg'] } else { "#9A3412" }
            OtherBg    = if ($b['BrushToolbarBg'])       { [string]$b['BrushToolbarBg'] }       else { "#F1F5F9" }
            OtherFg    = if ($b['BrushTextSecondary'])   { [string]$b['BrushTextSecondary'] }   else { "#334155" }
        }
    }

    $applyItemThemeColors = {
        param($item, [hashtable]$palMap)
        if (-not $item) { return }
        if ($item.PSObject.Properties['Protocol']) {
            $isUdp = ([string]$item.Protocol -like "UDP*")
            $item.ProtocolBg = if ($isUdp) { $palMap.UdpBg } else { $palMap.TcpBg }
            $item.ProtocolFg = if ($isUdp) { $palMap.UdpFg } else { $palMap.TcpFg }
            $st = [string]$item.State
            if ($st -eq "Established") {
                $item.StateBg = $palMap.EstBg; $item.StateFg = $palMap.EstFg
            } elseif ($st -eq "Listen" -or $st -eq "Listening") {
                $item.StateBg = $palMap.ListenBg; $item.StateFg = $palMap.ListenFg
            } elseif ($st -eq "Time Wait" -or $st -eq "Close Wait") {
                $item.StateBg = $palMap.TimeWaitBg; $item.StateFg = $palMap.TimeWaitFg
            } else {
                $item.StateBg = $palMap.OtherBg; $item.StateFg = $palMap.OtherFg
            }
        } elseif ($item.PSObject.Properties['Operation']) {
            if ([bool]$item.IsRecv -and [bool]$item.IsSend) {
                $item.OperationBg = $palMap.UdpBg; $item.OperationFg = $palMap.UdpFg
            } elseif ([bool]$item.IsRecv) {
                $item.OperationBg = $palMap.EstBg; $item.OperationFg = $palMap.EstFg
            } else {
                $item.OperationBg = $palMap.TcpBg; $item.OperationFg = $palMap.TcpFg
            }
        }
    }

    $script:RefreshNetworkThemeBrushes = {
        $palMap = &$resolveNetBrushes
        foreach ($sItem in $netSocketsCollection)  { &$applyItemThemeColors $sItem $palMap }
        foreach ($tItem in $netTimelineCollection) { &$applyItemThemeColors $tItem $palMap }
        if ($hostTabsCollection) {
            foreach ($hTab in $hostTabsCollection) {
                if ($hTab.NetworkSockets -and -not [Object]::ReferenceEquals($hTab.NetworkSockets, $netSocketsCollection)) {
                    foreach ($cs in $hTab.NetworkSockets) { &$applyItemThemeColors $cs $palMap }
                }
                if ($hTab.NetworkTimeline -and -not [Object]::ReferenceEquals($hTab.NetworkTimeline, $netTimelineCollection)) {
                    foreach ($ct in $hTab.NetworkTimeline) { &$applyItemThemeColors $ct $palMap }
                }
            }
        }
        if ($netSocketsCollection.Count -gt 0 -and $gridNetworkSockets -and $gridNetworkSockets.Items) { try { $gridNetworkSockets.Items.Refresh() } catch {} }
        if ($netTimelineCollection.Count -gt 0 -and $gridNetworkTimeline -and $gridNetworkTimeline.Items) { try { $gridNetworkTimeline.Items.Refresh() } catch {} }
    }

    $canCloseTcpSocket = {
        param($item)
        return ($null -ne $item -and [int]$item.PID -gt 4 -and $item.LifecycleState -ne "Del" -and $item.Protocol -eq "TCP" -and $item.State -ne "Listen" -and $item.State -ne "Time Wait")
    }

    $updateNetCloseBtnState = {
        $selItem = if ($gridNetworkSockets -and $netUiState.SubMode -eq "Sockets") { $gridNetworkSockets.SelectedItem } else { $null }
        $canClose = &$canCloseTcpSocket $selItem
        if ($btnNetCloseConn) { $btnNetCloseConn.IsEnabled = $canClose }
        $ctxClose = if ($gridNetworkSockets -and $gridNetworkSockets.ContextMenu) { $window.FindName("CtxNetSockCloseConn") } else { $null }
        if ($ctxClose) { $ctxClose.IsEnabled = $canClose }
    }

    $updateNetEmptyAndSummary = {
        $isSockets = ($netUiState.SubMode -eq "Sockets")
        $cap = [int]$stateContainer.NetEtwCap

        if ($netTabNoticeBanner) {
            if (-not $isSockets -and $cap -ne 1) {
                $netTabNoticeBanner.Visibility = [System.Windows.Visibility]::Visible
                if ($btnNetBannerSwitchSockets) { $btnNetBannerSwitchSockets.Visibility = [System.Windows.Visibility]::Visible }
                if ($cap -eq 3) {
                    if ($txtNetBannerTitle)  { $txtNetBannerTitle.Text = "TIER 1 MODE" }
                    if ($txtNetBannerDetail) { $txtNetBannerDetail.Text = "Per-process ETW telemetry requires Administrator rights on target host. Active Sockets still enumerate all TCP/UDP endpoints." }
                    if ($btnNetBannerEnableEtw) { $btnNetBannerEnableEtw.Visibility = [System.Windows.Visibility]::Collapsed }
                } elseif ($cap -eq 2) {
                    if ($txtNetBannerTitle)  { $txtNetBannerTitle.Text = "THROTTLED" }
                    if ($txtNetBannerDetail) { $txtNetBannerDetail.Text = "Network ETW paused by the high-volume safety circuit breaker. Click Resume Net ETW to continue capturing bursts." }
                    if ($btnNetBannerEnableEtw) {
                        $btnNetBannerEnableEtw.Content = "Resume Net ETW"
                        $btnNetBannerEnableEtw.Visibility = [System.Windows.Visibility]::Visible
                    }
                } else {
                    if ($txtNetBannerTitle)  { $txtNetBannerTitle.Text = "NET ETW OFF" }
                    if ($txtNetBannerDetail) { $txtNetBannerDetail.Text = "ETW Activity Stream builds its timeline from per-process Network ETW telemetry. Turn on Net ETW or switch to Active Sockets." }
                    if ($btnNetBannerEnableEtw) {
                        $btnNetBannerEnableEtw.Content = "Enable Net ETW"
                        $btnNetBannerEnableEtw.Visibility = [System.Windows.Visibility]::Visible
                    }
                }
            } else {
                $netTabNoticeBanner.Visibility = [System.Windows.Visibility]::Collapsed
            }
        }

        if ($isSockets) {
            $totCount = $netSocketsCollection.Count
            $visCount = if ($netSocketsView) { try { [int]$netSocketsView.Count } catch { $totCount } } else { $totCount }
            if ($txtNetStatusCounts) {
                $txtNetStatusCounts.Text = if ($script:ActiveHostTab -and $script:ActiveHostTab.NetworkStatusCountsText) {
                    [string]$script:ActiveHostTab.NetworkStatusCountsText
                } else {
                    "Endpoints: 0  |  Established: 0  |  Listening: 0  |  Time Wait: 0  |  Close Wait: 0"
                }
            }
            if ($txtNetActivitySummary) {
                $baseTxt = if ($script:ActiveHostTab -and $script:ActiveHostTab.NetworkSocketsSummary) { [string]$script:ActiveHostTab.NetworkSocketsSummary } else { "Not queried yet" }
                $txtNetActivitySummary.Text = if ($visCount -lt $totCount) { "$visCount of $totCount shown - $baseTxt" } else { $baseTxt }
            }
            &$updateNetCloseBtnState
            if ($netEmptyStateOverlay) {
                if ($visCount -eq 0) {
                    $netEmptyStateOverlay.Visibility = [System.Windows.Visibility]::Visible
                    if ($netUiState.InFlight) {
                        if ($txtNetEmptyTitle) { $txtNetEmptyTitle.Text = "Querying active sockets..." }
                        if ($txtNetEmptyHint)  { $txtNetEmptyHint.Text  = "Enumerating IPv4/IPv6 TCP and UDP tables on target host." }
                    } elseif ($totCount -eq 0) {
                        if ($txtNetEmptyTitle) { $txtNetEmptyTitle.Text = "No active sockets loaded" }
                        if ($txtNetEmptyHint)  { $txtNetEmptyHint.Text  = "Click Refresh to snapshot live TCP/UDP endpoints." }
                    } else {
                        if ($txtNetEmptyTitle) { $txtNetEmptyTitle.Text = "No sockets match active filters" }
                        if ($txtNetEmptyHint)  { $txtNetEmptyHint.Text  = "Clear the search filter or toggle protocol/state chips to view all $totCount sockets." }
                    }
                } else {
                    $netEmptyStateOverlay.Visibility = [System.Windows.Visibility]::Collapsed
                }
            }
        } else {
            $totEv = $netTimelineCollection.Count
            $visEv = if ($netTimelineView) { try { [int]$netTimelineView.Count } catch { $totEv } } else { $totEv }
            if ($txtNetStatusCounts) {
                $txtNetStatusCounts.Text = "ETW Stream: $totEv captured (max 2,000)"
            }
            if ($txtNetActivitySummary) {
                $txtNetActivitySummary.Text = if ($visEv -lt $totEv) { "$visEv of $totEv ETW events (max 2,000)" } else { "$totEv ETW events (max 2,000)" }
            }
            &$updateNetCloseBtnState
            if ($netEmptyStateOverlay) {
                if ($visEv -eq 0) {
                    $netEmptyStateOverlay.Visibility = [System.Windows.Visibility]::Visible
                    if ($cap -eq 3) {
                        if ($txtNetEmptyTitle) { $txtNetEmptyTitle.Text = "ETW telemetry requires Administrator privileges" }
                        if ($txtNetEmptyHint)  { $txtNetEmptyHint.Text  = "Switch to Active Sockets to inspect all open TCP/UDP endpoints." }
                    } elseif ($cap -ne 1) {
                        if ($txtNetEmptyTitle) { $txtNetEmptyTitle.Text = "ETW Activity Stream is idle" }
                        if ($txtNetEmptyHint)  { $txtNetEmptyHint.Text  = "Click Enable Net ETW above or press Ctrl+Shift+N to record per-process network bursts." }
                    } elseif ($totEv -eq 0) {
                        if ($txtNetEmptyTitle) { $txtNetEmptyTitle.Text = "Waiting for per-process network activity..." }
                        if ($txtNetEmptyHint)  { $txtNetEmptyHint.Text  = "Send and receive bursts from processes with active traffic will stream here automatically." }
                    } else {
                        if ($txtNetEmptyTitle) { $txtNetEmptyTitle.Text = "No events match active filters" }
                        if ($txtNetEmptyHint)  { $txtNetEmptyHint.Text  = "Clear the search filter or adjust Recv/Send chips." }
                    }
                } else {
                    $netEmptyStateOverlay.Visibility = [System.Windows.Visibility]::Collapsed
                }
            }
        }
    }
    $script:OnNetEtwStateUpdated = $updateNetEmptyAndSummary

    $getSocketRowKey = {
        param($rowItem)
        if (-not $rowItem) { return "" }
        if ($rowItem.PSObject.Properties['SocketKey'] -and $rowItem.SocketKey) {
            return [string]$rowItem.SocketKey
        }
        return "$($rowItem.PID)|$($rowItem.Protocol)|$($rowItem.LocalEndpoint)|$($rowItem.RemoteEndpoint)"
    }

    $applySocketSnapshotList = {
        param([System.Collections.Generic.List[Object]]$desired)
        if (-not $desired) { $desired = [System.Collections.Generic.List[Object]]::new() }
        $selKey = ""
        if ($gridNetworkSockets -and $gridNetworkSockets.SelectedItem) {
            $selKey = &$getSocketRowKey $gridNetworkSockets.SelectedItem
        }

        $desiredKeys = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        $uniqueDesired = [System.Collections.Generic.List[Object]]::new($desired.Count)
        foreach ($dItem in $desired) {
            $dk = &$getSocketRowKey $dItem
            if ($desiredKeys.Add($dk)) {
                $uniqueDesired.Add($dItem)
            }
        }

        $collectionMutated = $false
        $existingByKey = @{}
        for ($ri = $netSocketsCollection.Count - 1; $ri -ge 0; $ri--) {
            $oldItem = $netSocketsCollection[$ri]
            $ok = &$getSocketRowKey $oldItem
            if (-not $desiredKeys.Contains($ok) -or $existingByKey.ContainsKey($ok)) {
                $netSocketsCollection.RemoveAt($ri)
                $collectionMutated = $true
            } else {
                $existingByKey[$ok] = $oldItem
            }
        }

        $syncProps = @(
            'SocketKey', 'LifecycleState', 'PID', 'PIDDisplay', 'ProcessName', 'IconSource',
            'Protocol', 'ProtocolBg', 'ProtocolFg', 'State', 'StateBg', 'StateFg',
            'LocalAddress', 'LocalPort', 'LocalPortDisplay', 'RemoteAddress', 'RemotePort', 'RemotePortDisplay',
            'LocalEndpoint', 'RemoteEndpoint', 'CreateTimestamp', 'CreateTime', 'ModuleName',
            'SentPackets', 'RecvPackets', 'SentBytes', 'RecvBytes',
            'SentPacketsFormatted', 'RecvPacketsFormatted', 'SentBytesFormatted', 'RecvBytesFormatted'
        )
        $nNew = $uniqueDesired.Count
        for ($di = 0; $di -lt $nNew; $di++) {
            $want = $uniqueDesired[$di]
            $wk = &$getSocketRowKey $want
            if ($existingByKey.ContainsKey($wk)) {
                $curObj = $existingByKey[$wk]
                foreach ($pName in $syncProps) {
                    $newVal = $want.$pName
                    if ($curObj.$pName -ne $newVal) {
                        $curObj.$pName = $newVal
                        $collectionMutated = $true
                    }
                }
                if ($di -lt $netSocketsCollection.Count) {
                    if ((&$getSocketRowKey $netSocketsCollection[$di]) -ne $wk) {
                        $oldIdx = $netSocketsCollection.IndexOf($curObj)
                        if ($oldIdx -ge 0 -and $oldIdx -ne $di) {
                            $netSocketsCollection.Move($oldIdx, $di)
                            $collectionMutated = $true
                        }
                    }
                }
            } else {
                $netSocketsCollection.Insert($di, $want)
                $existingByKey[$wk] = $want
                $collectionMutated = $true
            }
        }
        for ($ri = $netSocketsCollection.Count - 1; $ri -ge $nNew; $ri--) {
            $netSocketsCollection.RemoveAt($ri)
            $collectionMutated = $true
        }

        if ($collectionMutated -and $netSocketsView) {
            try { $netSocketsView.Refresh() } catch {}
        }
        if ($selKey -and $gridNetworkSockets) {
            $curSelKey = if ($gridNetworkSockets.SelectedItem) { &$getSocketRowKey $gridNetworkSockets.SelectedItem } else { "" }
            if ($curSelKey -ne $selKey) {
                foreach ($cand in $netSocketsCollection) {
                    if ((&$getSocketRowKey $cand) -eq $selKey) {
                        $gridNetworkSockets.SelectedItem = $cand
                        break
                    }
                }
            }
        }
        if ($netSocketsCollection.Count -gt 0 -and $scheduleGridAutoFitOnce) {
            &$scheduleGridAutoFitOnce $gridNetworkSockets "SocketsDone"
        }
    }

    $refreshNetFiltersView = {
        $netUiState.SearchText  = if ($txtSearchNetwork) { $txtSearchNetwork.Text.Trim() } else { "" }
        $netUiState.ParsedQuery = if ($fnParseFilterMod -and $netUiState.SearchText.Length -gt 0) { & $fnParseFilterMod $netUiState.SearchText } else { $null }
        if ($netUiState.SubMode -eq "Sockets") {
            if ($netSocketsView) { try { $netSocketsView.Refresh() } catch {} }
        } else {
            if ($netTimelineView) { try { $netTimelineView.Refresh() } catch {} }
        }
        &$updateNetEmptyAndSummary
    }

    $refreshSocketsNow = {
        if ($netUiState.InFlight) { return }
        if (-not $engineHandle -or -not $engineHandle.SendCommand) { return }
        $netUiState.InFlight = $true
        $reqTab = $script:ActiveHostTab
        $reqTabId = if ($reqTab) { [string]$reqTab.TabId } else { "" }
        &$updateNetEmptyAndSummary

        $localUi = $netUiState
        $localApply = $applySocketSnapshotList
        $localResolve = $resolveNetBrushes
        $localPaint = $applyItemThemeColors
        $localUpd = $updateNetEmptyAndSummary
        $localLog = $writeAuditLog
        $localEngine = $engineHandle
        $localTabsCol = $hostTabsCollection
        $localGetActiveTab = { return $script:ActiveHostTab }
        $jssNet = [System.Web.Script.Serialization.JavaScriptSerializer]::new()
        $jssNet.MaxJsonLength = 67108864

        & $engineHandle.SendCommand @{
            CommandType     = "InspectPid"
            TargetPid       = 0
            VerifySignature = $false
            InspectMode     = "AllSockets"
        } ({
            param($res)
            $localUi.InFlight = $false
            try {
                if (-not $res -or -not $res.Success -or -not $res.PayloadJson) {
                    if ($reqTab) { $reqTab.NetworkSocketsSummary = "Socket query failed: $(if ($res) { $res.Error } else { 'No response' })" }
                    return
                }
                $parsed = $jssNet.DeserializeObject([string]$res.PayloadJson)
                if (-not $parsed -or -not [bool]$parsed["Success"]) {
                    if ($reqTab) { $reqTab.NetworkSocketsSummary = "Socket query error: $(if ($parsed) { $parsed['Error'] } else { 'Unknown' })" }
                    return
                }

                # Determine target ProcessMap (active tab vs background tab if user switched host tabs mid-flight)
                $curActiveTab = if ($localGetActiveTab) { & $localGetActiveTab } else { $null }
                $activeNow = ($curActiveTab -and $curActiveTab.TabId -eq $reqTabId) -or (-not $curActiveTab -and -not $reqTabId)
                $pMap = if ($activeNow) {
                    $localEngine.ProcessMap
                } elseif ($reqTab -and $reqTab.ProcessMap) {
                    $reqTab.ProcessMap
                } else {
                    $localEngine.ProcessMap
                }

                $palMap = & $localResolve
                $built = [System.Collections.Generic.List[Object]]::new()
                $tcp4Cnt = 0; $tcp6Cnt = 0; $udp4Cnt = 0; $udp6Cnt = 0
                $liveCount = 0; $cntEst = 0; $cntListen = 0; $cntTw = 0; $cntCw = 0

                $prevSnap = if ($reqTab -and $reqTab.NetworkPrevSnapshot) { $reqTab.NetworkPrevSnapshot } else { $null }
                $hasBaseline = ($null -ne $prevSnap -and $prevSnap.Count -gt 0)
                $nextSnap = @{}
                $liveKeys = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)

                $rawSockets = $parsed["Sockets"]
                if ($rawSockets) {
                    foreach ($row in $rawSockets) {
                        $rPid  = [int]$row["PID"]
                        $proto = [string]$row["Protocol"]
                        $stStr = [string]$row["State"]
                        switch ($proto) {
                            "TCP"   { $tcp4Cnt++ }
                            "TCPv6" { $tcp6Cnt++ }
                            "UDP"   { $udp4Cnt++ }
                            "UDPv6" { $udp6Cnt++ }
                        }
                        $liveCount++
                        if ($stStr -eq "Established") {
                            $cntEst++
                        } elseif ($stStr -eq "Listen" -or $stStr -eq "Listening") {
                            $cntListen++
                        } elseif ($stStr -eq "Time Wait") {
                            $cntTw++
                        } elseif ($stStr -eq "Close Wait") {
                            $cntCw++
                        }

                        $locAddr = if ($null -ne $row["LocalAddress"])  { [string]$row["LocalAddress"] }  else { "" }
                        $locPort = if ($null -ne $row["LocalPort"])     { [int]$row["LocalPort"] }       else { 0 }
                        $remAddr = if ($null -ne $row["RemoteAddress"]) { [string]$row["RemoteAddress"] } else { "" }
                        $remPort = if ($null -ne $row["RemotePort"])    { [int]$row["RemotePort"] }      else { 0 }
                        $locEp   = if ($null -ne $row["LocalEndpoint"]) { [string]$row["LocalEndpoint"] } else { "" }
                        $remEp   = if ($null -ne $row["RemoteEndpoint"]){ [string]$row["RemoteEndpoint"] }else { "" }
                        $cTs     = if ($null -ne $row["CreateTimestamp"]){ [long]$row["CreateTimestamp"] } else { 0L }
                        $cTime   = if ($null -ne $row["CreateTime"])    { [string]$row["CreateTime"] }    else { "" }
                        $rawMod  = if ($null -ne $row["ModuleName"])    { [string]$row["ModuleName"] }    else { "" }
                        $sentPkt = if ($null -ne $row["SentPackets"])   { [long]$row["SentPackets"] }   else { 0L }
                        $recvPkt = if ($null -ne $row["RecvPackets"])   { [long]$row["RecvPackets"] }   else { 0L }
                        $sentByt = if ($null -ne $row["SentBytes"])     { [long]$row["SentBytes"] }     else { 0L }
                        $recvByt = if ($null -ne $row["RecvBytes"])     { [long]$row["RecvBytes"] }     else { 0L }

                        $vm = if ($rPid -gt 0 -and $pMap -and $pMap.ContainsKey($rPid)) { $pMap[$rPid] } else { $null }
                        if ($rPid -eq 0 -and $stStr -eq "Time Wait") {
                            $pName      = "[Time Wait]"
                            $pidDisp    = ""
                            $iconSrc    = $null
                            $modName    = $rawMod
                        } else {
                            $pidDisp    = [string]$rPid
                            $iconSrc    = if ($vm) { $vm.IconSource } else { $null }
                            $pName      = if ($vm) { [string]$vm.Name } elseif ($rPid -eq 0) { "System Idle Process" } elseif ($rPid -eq 4) { "System" } elseif ($rawMod -match '\.exe$') { $rawMod } else { "PID $rPid" }
                            $modName    = if (-not [string]::IsNullOrWhiteSpace($rawMod)) {
                                $rawMod
                            } elseif ($vm -and $vm.HostedServices) {
                                [string]$vm.HostedServices
                            } elseif ($vm) {
                                [string]$vm.Name
                            } elseif ($rPid -eq 4) {
                                "System"
                            } else {
                                ""
                            }
                        }

                        $locPortDisp = if ($locPort -gt 0 -or ($locAddr -and $locAddr -ne "*")) { [string]$locPort } else { "" }
                        $remPortDisp = if ($remAddr -eq "*" -or [string]::IsNullOrWhiteSpace($remAddr)) { "" } else { [string]$remPort }

                        $baseKey = "$proto|$locAddr|$locPort|$remAddr|$remPort|$rPid"
                        $rowKey  = $baseKey
                        $dupSeq  = 1
                        while (-not $liveKeys.Add($rowKey)) {
                            $rowKey = "$baseKey#$dupSeq"
                            $dupSeq++
                        }

                        $lcState = ""
                        if ($hasBaseline) {
                            if (-not $prevSnap.ContainsKey($rowKey)) {
                                $lcState = "New"
                            } else {
                                $pEnt = $prevSnap[$rowKey]
                                if ($pEnt.State -ne $stStr -or $pEnt.SentBytes -ne $sentByt -or $pEnt.RecvBytes -ne $recvByt -or $pEnt.SentPackets -ne $sentPkt -or $pEnt.RecvPackets -ne $recvPkt) {
                                    $lcState = "Mod"
                                }
                            }
                        }
                        $nextSnap[$rowKey] = @{
                            State       = $stStr
                            SentPackets = $sentPkt
                            RecvPackets = $recvPkt
                            SentBytes   = $sentByt
                            RecvBytes   = $recvByt
                        }

                        $obj = [PSCustomObject]@{
                            SocketKey            = $rowKey
                            LifecycleState       = $lcState
                            PID                  = $rPid
                            PIDDisplay           = $pidDisp
                            ProcessName          = $pName
                            IconSource           = $iconSrc
                            Protocol             = $proto
                            ProtocolBg           = ""
                            ProtocolFg           = ""
                            State                = $stStr
                            StateBg              = ""
                            StateFg              = ""
                            LocalAddress         = $locAddr
                            LocalPort            = $locPort
                            LocalPortDisplay     = $locPortDisp
                            RemoteAddress        = $remAddr
                            RemotePort           = $remPort
                            RemotePortDisplay    = $remPortDisp
                            LocalEndpoint        = $locEp
                            RemoteEndpoint       = $remEp
                            CreateTimestamp      = $cTs
                            CreateTime           = $cTime
                            ModuleName           = $modName
                            SentPackets          = $sentPkt
                            RecvPackets          = $recvPkt
                            SentBytes            = $sentByt
                            RecvBytes            = $recvByt
                            SentPacketsFormatted = if ($sentPkt -gt 0L) { $sentPkt.ToString("N0") } else { "" }
                            RecvPacketsFormatted = if ($recvPkt -gt 0L) { $recvPkt.ToString("N0") } else { "" }
                            SentBytesFormatted   = if ($sentByt -gt 0L) { $sentByt.ToString("N0") } else { "" }
                            RecvBytesFormatted   = if ($recvByt -gt 0L) { $recvByt.ToString("N0") } else { "" }
                        }
                        & $localPaint $obj $palMap
                        $built.Add($obj)
                    }
                }

                # Retain vanished sockets for 1 refresh tick highlighted in Red ("Del"), matching Sysinternals TCPView
                if ($hasBaseline -and $reqTab -and $reqTab.NetworkSockets) {
                    foreach ($prevItem in $reqTab.NetworkSockets) {
                        if ($prevItem.SocketKey -and $prevItem.LifecycleState -ne "Del" -and -not $liveKeys.Contains($prevItem.SocketKey)) {
                            $delObj = [PSCustomObject]@{
                                SocketKey            = $prevItem.SocketKey
                                LifecycleState       = "Del"
                                PID                  = $prevItem.PID
                                PIDDisplay           = $prevItem.PIDDisplay
                                ProcessName          = $prevItem.ProcessName
                                IconSource           = $prevItem.IconSource
                                Protocol             = $prevItem.Protocol
                                ProtocolBg           = $prevItem.ProtocolBg
                                ProtocolFg           = $prevItem.ProtocolFg
                                State                = $prevItem.State
                                StateBg              = $prevItem.StateBg
                                StateFg              = $prevItem.StateFg
                                LocalAddress         = $prevItem.LocalAddress
                                LocalPort            = $prevItem.LocalPort
                                LocalPortDisplay     = $prevItem.LocalPortDisplay
                                RemoteAddress        = $prevItem.RemoteAddress
                                RemotePort           = $prevItem.RemotePort
                                RemotePortDisplay    = $prevItem.RemotePortDisplay
                                LocalEndpoint        = $prevItem.LocalEndpoint
                                RemoteEndpoint       = $prevItem.RemoteEndpoint
                                CreateTimestamp      = $prevItem.CreateTimestamp
                                CreateTime           = $prevItem.CreateTime
                                ModuleName           = $prevItem.ModuleName
                                SentPackets          = $prevItem.SentPackets
                                RecvPackets          = $prevItem.RecvPackets
                                SentBytes            = $prevItem.SentBytes
                                RecvBytes            = $prevItem.RecvBytes
                                SentPacketsFormatted = $prevItem.SentPacketsFormatted
                                RecvPacketsFormatted = $prevItem.RecvPacketsFormatted
                                SentBytesFormatted   = $prevItem.SentBytesFormatted
                                RecvBytesFormatted   = $prevItem.RecvBytesFormatted
                            }
                            & $localPaint $delObj $palMap
                            $built.Add($delObj)
                        }
                    }
                }

                $rateLabel   = if ($reqTab -and $reqTab.AutoRefreshSockets) { "Update: 2 sec" } else { "Update: Paused" }
                $countsText  = "Endpoints: $liveCount  |  Established: $cntEst  |  Listening: $cntListen  |  Time Wait: $cntTw  |  Close Wait: $cntCw"
                $snapSummary = "$liveCount endpoints ($tcp4Cnt TCP4, $tcp6Cnt TCP6, $udp4Cnt UDP4, $udp6Cnt UDP6) - $rateLabel - Snapshot $([DateTime]::Now.ToString('HH:mm:ss'))"
                if ($reqTab) {
                    $reqTab.NetworkPrevSnapshot     = $nextSnap
                    $reqTab.NetworkStatusCountsText = $countsText
                    $reqTab.NetworkSockets          = $built
                    $reqTab.HasLoadedSockets        = $true
                    $reqTab.NetworkSocketsSummary   = $snapSummary
                }
                if ($activeNow) {
                    & $localApply $built
                }
            } catch {
                if ($reqTab) { $reqTab.NetworkSocketsSummary = "Socket parse error: $($_.Exception.Message)" }
                if ($localLog) { & $localLog "ERROR" "AllSockets callback failed: $($_.Exception.Message)" }
            } finally {
                & $localUpd
            }
        }.GetNewClosure())
    }

    $netAutoTimer = [System.Windows.Threading.DispatcherTimer]::new(
        [System.Windows.Threading.DispatcherPriority]::Background,
        $window.Dispatcher
    )
    $netAutoTimer.Interval = [TimeSpan]::FromMilliseconds(2000)
    $netAutoTimer.add_Tick({
        $onNetTab = ($mainTabs -and $mainTabs.SelectedIndex -eq 2)
        if ($onNetTab -and $netUiState.SubMode -eq "Sockets" -and $script:ActiveHostTab -and $script:ActiveHostTab.AutoRefreshSockets -and -not [bool]$stateContainer.IsPaused) {
            if ($stateContainer.ConnectionState -notin @("Disconnected", "Reconnecting")) {
                &$refreshSocketsNow
            }
        } else {
            $netAutoTimer.Stop()
        }
    })

    $syncNetworkAutoTimer = {
        $onNetTab = ($mainTabs -and $mainTabs.SelectedIndex -eq 2)
        $wantAuto = ($script:ActiveHostTab -and [bool]$script:ActiveHostTab.AutoRefreshSockets)
        if ($onNetTab -and $netUiState.SubMode -eq "Sockets" -and $wantAuto -and -not [bool]$stateContainer.IsPaused) {
            if (-not $netAutoTimer.IsEnabled) { $netAutoTimer.Start() }
        } else {
            if ($netAutoTimer.IsEnabled) { $netAutoTimer.Stop() }
        }
    }
    $script:SyncNetworkAutoTimer = $syncNetworkAutoTimer

    $materializeNetBurstRow = {
        param([hashtable]$rec, [hashtable]$palMap)
        $isRx = [bool]$rec.IsRecv
        $isTx = [bool]$rec.IsSend
        $opName = if ($isRx -and $isTx) { "Recv + Send" } elseif ($isRx) { "Recv" } else { "Send" }
        $sessTot = [long]$rec.SessionBytes
        $evObj = [PSCustomObject]@{
            TimestampTicks        = [long]$rec.TimestampTicks
            TimeText              = [string]$rec.TimeText
            PID                   = [int]$rec.PID
            ProcessName           = [string]$rec.ProcessName
            IconSource            = $rec.IconSource
            Operation             = $opName
            OperationBg           = ""
            OperationFg           = ""
            IsRecv                = $isRx
            IsSend                = $isTx
            Detail                = ("Rx: {0} | Tx: {1}" -f [string]$rec.RxFmt, [string]$rec.TxFmt)
            RateBps               = [double]$rec.RateBps
            RateFormatted         = [string]$rec.RateFmt
            TreeRateBps           = [double]$rec.TreeRateBps
            TreeRateFormatted     = [string]$rec.TreeRateFmt
            SessionBytes          = $sessTot
            SessionTotalFormatted = if ($sessTot -gt 0L) { [SystemSummaryViewModel]::FormatBytesStatic([double]$sessTot) } else { "0 B" }
            Category              = [string]$rec.Category
            User                  = [string]$rec.User
        }
        &$applyItemThemeColors $evObj $palMap
        return $evObj
    }

    $flushPendingNetTimeline = {
        param($tabObj)
        if (-not $tabObj -or -not $tabObj.PendingNetTimeline -or $tabObj.PendingNetTimeline.Count -eq 0) { return }
        $palMap = &$resolveNetBrushes
        while ($tabObj.PendingNetTimeline.Count -gt 0) {
            $rec = $tabObj.PendingNetTimeline.Dequeue()
            $evObj = &$materializeNetBurstRow $rec $palMap
            $netTimelineCollection.Add($evObj)
        }
        while ($netTimelineCollection.Count -gt 2000) {
            $netTimelineCollection.RemoveAt(0)
        }
    }

    $setNetworkSubMode = {
        param([string]$mode)
        if ($mode -ne "Timeline") { $mode = "Sockets" }
        $netUiState.SubMode = $mode
        if ($script:ActiveHostTab) { $script:ActiveHostTab.NetworkSubMode = $mode }

        $isSock = ($mode -eq "Sockets")
        if ($btnNetModeSockets)        { $btnNetModeSockets.IsChecked  = $isSock }
        if ($btnNetModeTimeline)       { $btnNetModeTimeline.IsChecked = (-not $isSock) }
        if ($btnNetRefreshSockets)     { $btnNetRefreshSockets.Visibility = if ($isSock) { [System.Windows.Visibility]::Visible } else { [System.Windows.Visibility]::Collapsed } }
        if ($chkNetAutoRefresh)        { $chkNetAutoRefresh.Visibility    = if ($isSock) { [System.Windows.Visibility]::Visible } else { [System.Windows.Visibility]::Collapsed } }
        if ($btnNetCloseConn)          { $btnNetCloseConn.Visibility      = if ($isSock) { [System.Windows.Visibility]::Visible } else { [System.Windows.Visibility]::Collapsed } }
        if ($panelNetSocketFilters)    { $panelNetSocketFilters.Visibility   = if ($isSock) { [System.Windows.Visibility]::Visible } else { [System.Windows.Visibility]::Collapsed } }
        if ($panelNetTimelineFilters)  { $panelNetTimelineFilters.Visibility = if ($isSock) { [System.Windows.Visibility]::Collapsed } else { [System.Windows.Visibility]::Visible } }
        if ($btnNetClear)              { $btnNetClear.Visibility = if ($isSock) { [System.Windows.Visibility]::Collapsed } else { [System.Windows.Visibility]::Visible } }
        if ($gridNetworkSockets)       { $gridNetworkSockets.Visibility  = if ($isSock) { [System.Windows.Visibility]::Visible } else { [System.Windows.Visibility]::Collapsed } }
        if ($gridNetworkTimeline)      { $gridNetworkTimeline.Visibility = if ($isSock) { [System.Windows.Visibility]::Collapsed } else { [System.Windows.Visibility]::Visible } }

        &$syncNetworkAutoTimer
        if ($isSock -and $mainTabs -and $mainTabs.SelectedIndex -eq 2 -and $script:ActiveHostTab -and -not $script:ActiveHostTab.HasLoadedSockets -and ($stateContainer.ConnectionState -in @("Connected", "LocalMode"))) {
            &$refreshSocketsNow
        } elseif ($isSock -and $mainTabs -and $mainTabs.SelectedIndex -eq 2 -and $netSocketsCollection.Count -gt 0 -and $scheduleGridAutoFitOnce) {
            &$scheduleGridAutoFitOnce $gridNetworkSockets "SocketsDone"
        } elseif (-not $isSock -and $mainTabs -and $mainTabs.SelectedIndex -eq 2 -and $script:ActiveHostTab) {
            &$flushPendingNetTimeline $script:ActiveHostTab
            if ($netTimelineCollection.Count -gt 0 -and $scheduleGridAutoFitOnce) {
                &$scheduleGridAutoFitOnce $gridNetworkTimeline "TimelineDone"
            }
        }
        &$refreshNetFiltersView
    }

    if ($btnNetModeSockets)  { $btnNetModeSockets.add_Click({ &$setNetworkSubMode "Sockets" }) }
    if ($btnNetModeTimeline) { $btnNetModeTimeline.add_Click({ &$setNetworkSubMode "Timeline" }) }
    if ($btnNetRefreshSockets) { $btnNetRefreshSockets.add_Click({ &$refreshSocketsNow }) }
    if ($chkNetAutoRefresh) {
        $chkNetAutoRefresh.add_Click({
            $want = [bool]$chkNetAutoRefresh.IsChecked
            if ($script:ActiveHostTab) { $script:ActiveHostTab.AutoRefreshSockets = $want }
            &$syncNetworkAutoTimer
            if ($want -and $mainTabs -and $mainTabs.SelectedIndex -eq 2 -and $netUiState.SubMode -eq "Sockets") {
                &$refreshSocketsNow
            }
        })
    }

    foreach ($chipPair in @(
        @{ Ctrl = $chipNetTcp4;        Prop = "FilterTcp4" }
        @{ Ctrl = $chipNetTcp6;        Prop = "FilterTcp6" }
        @{ Ctrl = $chipNetUdp4;        Prop = "FilterUdp4" }
        @{ Ctrl = $chipNetUdp6;        Prop = "FilterUdp6" }
        @{ Ctrl = $chipNetEstablished; Prop = "FilterEst" }
        @{ Ctrl = $chipNetListening;   Prop = "FilterListen" }
        @{ Ctrl = $chipNetSynSent;     Prop = "FilterSynSent" }
        @{ Ctrl = $chipNetTimeWait;    Prop = "FilterTimeWait" }
        @{ Ctrl = $chipNetRecv;        Prop = "FilterRecv" }
        @{ Ctrl = $chipNetSend;        Prop = "FilterSend" }
    )) {
        if ($chipPair.Ctrl) {
            & {
                param($localPairCtrl, $localPairProp, $localUiRef, $localRefFn)
                $localPairCtrl.add_Click({
                    $localUiRef[$localPairProp] = [bool]$localPairCtrl.IsChecked
                    & $localRefFn
                }.GetNewClosure())
            } $chipPair.Ctrl $chipPair.Prop $netUiState $refreshNetFiltersView
        }
    }

    if ($txtSearchNetwork)      { $txtSearchNetwork.add_TextChanged({ &$refreshNetFiltersView }) }
    if ($btnClearSearchNetwork) {
        $btnClearSearchNetwork.add_Click({
            if ($txtSearchNetwork) { $txtSearchNetwork.Text = ""; $txtSearchNetwork.Focus() }
            &$refreshNetFiltersView
        })
    }
    if ($btnNetClear) {
        $btnNetClear.add_Click({
            for ($ri = $netTimelineCollection.Count - 1; $ri -ge 0; $ri--) {
                $netTimelineCollection.RemoveAt($ri)
            }
            if ($script:ActiveHostTab) {
                if ($script:ActiveHostTab.NetworkTimeline) { $script:ActiveHostTab.NetworkTimeline.Clear() }
                if ($script:ActiveHostTab.PendingNetTimeline) { $script:ActiveHostTab.PendingNetTimeline.Clear() }
            }
            &$updateNetEmptyAndSummary
        })
    }
    if ($btnNetBannerEnableEtw)    { $btnNetBannerEnableEtw.add_Click({ &$setNetEtwEnabled $true $true }) }
    if ($btnNetBannerSwitchSockets){ $btnNetBannerSwitchSockets.add_Click({ &$setNetworkSubMode "Sockets" }) }

    if ($btnNetExportCsv) {
        $btnNetExportCsv.add_Click({
            $dlgNet = [Microsoft.Win32.SaveFileDialog]::new()
            $tsNet = (Get-Date).ToString("yyyyMMdd_HHmmss")
            $safeTargetNet = &$sanitizeExportFileToken ([string]$stateContainer.TargetDisplayName)
            $isSock = ($netUiState.SubMode -eq "Sockets")
            $dlgNet.Filter = "CSV Network Telemetry (*.csv)|*.csv"
            $dlgNet.FileName = if ($isSock) { "PSRPM_Sockets_${safeTargetNet}_$tsNet.csv" } else { "PSRPM_NetTimeline_${safeTargetNet}_$tsNet.csv" }
            if ($dlgNet.ShowDialog($window) -eq $true) {
                try {
                    $exportList = [System.Collections.Generic.List[Object]]::new()
                    if ($isSock -and $netSocketsView) {
                        foreach ($r in $netSocketsView) {
                            $exportList.Add([PSCustomObject]@{
                                ProcessName    = $r.ProcessName
                                PID            = $r.PIDDisplay
                                Protocol       = $r.Protocol
                                State          = $r.State
                                LocalAddress   = $r.LocalAddress
                                LocalPort      = $r.LocalPortDisplay
                                RemoteAddress  = $r.RemoteAddress
                                RemotePort     = $r.RemotePortDisplay
                                CreateTime     = $r.CreateTime
                                ModuleName     = $r.ModuleName
                                SentPackets    = $r.SentPackets
                                RecvPackets    = $r.RecvPackets
                                SentBytes      = $r.SentBytes
                                RecvBytes      = $r.RecvBytes
                            })
                        }
                    } elseif (-not $isSock -and $netTimelineView) {
                        foreach ($r in $netTimelineView) {
                            $exportList.Add([PSCustomObject]@{
                                Time          = $r.TimeText
                                ProcessName   = $r.ProcessName
                                PID           = $r.PID
                                Operation     = $r.Operation
                                Detail        = $r.Detail
                                Rate          = $r.RateFormatted
                                TreeRate      = $r.TreeRateFormatted
                                SessionTotal  = $r.SessionTotalFormatted
                                Category      = $r.Category
                                User          = $r.User
                            })
                        }
                    }
                    (&$protectCsvRows @($exportList)) | Export-Csv -LiteralPath $dlgNet.FileName -NoTypeInformation -Encoding UTF8
                    &$writeAuditLog "EXPORT" "Exported $($exportList.Count) Network Activity rows to '$($dlgNet.FileName)'."
                } catch {
                    &$showMsgSafe $window $null "Failed to export CSV: $($_.Exception.Message)" "PSRPM - Export Error" ([System.Windows.MessageBoxButton]::OK) ([System.Windows.MessageBoxImage]::Error) | Out-Null
                }
            }
        })
    }

    # Network Activity Context Menu Actions (Filter, Go To Process, Open Properties -> TCP/IP Tab)
    $selectProcessInMainGrid = {
        param([int]$pidVal, [bool]$openTcpProps = $false)
        &$jumpToProcessInMainGrid $pidVal $openTcpProps "" $window $false
    }

    $closeSelectedTcpConn = {
        if (-not $gridNetworkSockets -or -not $gridNetworkSockets.SelectedItem) { return }
        $sel = $gridNetworkSockets.SelectedItem
        if (-not (&$canCloseTcpSocket $sel)) {
            return
        }
        $ownerWin = & $getDialogOwnerWindow
        $confirmClose = [System.Windows.MessageBox]::Show(
            $ownerWin,
            "Close TCP connection $($sel.LocalEndpoint) -> $($sel.RemoteEndpoint) owned by '$($sel.ProcessName)' (PID $(if ($sel.PIDDisplay) { $sel.PIDDisplay } else { $sel.PID }))?",
            "PSRPM - Close TCP Connection",
            [System.Windows.MessageBoxButton]::YesNo,
            [System.Windows.MessageBoxImage]::Warning
        )
        if ($confirmClose -ne [System.Windows.MessageBoxResult]::Yes) { return }

        $epSpec = "$($sel.LocalAddress)|$($sel.LocalPort)|$($sel.RemoteAddress)|$($sel.RemotePort)"
        $pIdNum = [int]$sel.PID
        $procTarget = if ($pIdNum -gt 0 -and $engineHandle -and $engineHandle.ProcessMap -and $engineHandle.ProcessMap.ContainsKey($pIdNum)) {
            $engineHandle.ProcessMap[$pIdNum]
        } else {
            [PSCustomObject]@{ PID = $pIdNum; Name = [string]$sel.ProcessName; CreateTime = 0L }
        }
        $afterCloseCb = & {
            param($localRefreshFn)
            return ({
                param([bool]$ok)
                if ($ok -and $localRefreshFn) { & $localRefreshFn }
            }.GetNewClosure())
        } $refreshSocketsNow
        &$invokeProcessAction "CloseTcpConnection" $procTarget "Normal" $afterCloseCb $epSpec
    }

    if ($btnNetCloseConn) { $btnNetCloseConn.add_Click({ &$closeSelectedTcpConn }) }
    if ($gridNetworkSockets) {
        $gridNetworkSockets.add_SelectionChanged({ &$updateNetCloseBtnState })
    }
    foreach ($netGridRef in @($gridNetworkSockets, $gridNetworkTimeline)) {
        if ($netGridRef) {
            & {
                param($gTarget, $localSelFn)
                $gTarget.add_PreviewMouseRightButtonDown({
                    param($sender, $e)
                    $dep = [System.Windows.DependencyObject]$e.OriginalSource
                    while ($null -ne $dep -and $dep -ne $gTarget) {
                        if ($dep -is [System.Windows.Controls.DataGridRow]) {
                            if (-not $dep.IsSelected -and $null -ne $dep.Item) {
                                $dep.IsSelected = $true
                                $gTarget.SelectedItem = $dep.Item
                            }
                            break
                        }
                        if ($dep -is [System.Windows.Media.Visual] -or $dep -is [System.Windows.Media.Media3D.Visual3D]) {
                            $dep = [System.Windows.Media.VisualTreeHelper]::GetParent($dep)
                        } else {
                            $dep = [System.Windows.LogicalTreeHelper]::GetParent($dep)
                        }
                    }
                }.GetNewClosure())
                $gTarget.add_MouseDoubleClick({
                    param($sender, $e)
                    $dep = [System.Windows.DependencyObject]$e.OriginalSource
                    while ($null -ne $dep -and $dep -ne $gTarget) {
                        if ($dep -is [System.Windows.Controls.DataGridRow] -and $null -ne $dep.Item) {
                            $rowPid = 0
                            try { $rowPid = [int]$dep.Item.PID } catch { $rowPid = 0 }
                            & $localSelFn $rowPid $true
                            $e.Handled = $true
                            break
                        }
                        if ($dep -is [System.Windows.Media.Visual] -or $dep -is [System.Windows.Media.Media3D.Visual3D]) {
                            $dep = [System.Windows.Media.VisualTreeHelper]::GetParent($dep)
                        } else {
                            $dep = [System.Windows.LogicalTreeHelper]::GetParent($dep)
                        }
                    }
                }.GetNewClosure())
            } $netGridRef $selectProcessInMainGrid
        }
    }
    $ctxNetSockCloseConn = $window.FindName("CtxNetSockCloseConn")
    if ($ctxNetSockCloseConn) { $ctxNetSockCloseConn.add_Click({ &$closeSelectedTcpConn }) }

    foreach ($ctxMap in @(
        @{ Name = "CtxNetSockFilterProc";    Mode = "FilterProc";   Grid = $gridNetworkSockets }
        @{ Name = "CtxNetSockFilterRemote";  Mode = "FilterRemote"; Grid = $gridNetworkSockets }
        @{ Name = "CtxNetSockGoToProcess";   Mode = "GoToProc";     Grid = $gridNetworkSockets }
        @{ Name = "CtxNetSockPropsTcp";      Mode = "PropsTcp";     Grid = $gridNetworkSockets }
        @{ Name = "CtxNetSockCopyDetails";   Mode = "CopyDetails";  Grid = $gridNetworkSockets }
        @{ Name = "CtxNetSockCopyLocal";     Mode = "CopyLocal";    Grid = $gridNetworkSockets }
        @{ Name = "CtxNetSockCopyRemote";    Mode = "CopyRemote";   Grid = $gridNetworkSockets }
        @{ Name = "CtxNetTimeFilterProc";    Mode = "FilterProc";   Grid = $gridNetworkTimeline }
        @{ Name = "CtxNetTimeGoToProcess";   Mode = "GoToProc";     Grid = $gridNetworkTimeline }
        @{ Name = "CtxNetTimePropsTcp";      Mode = "PropsTcp";     Grid = $gridNetworkTimeline }
        @{ Name = "CtxNetTimeCopyDetails";   Mode = "CopyDetails";  Grid = $gridNetworkTimeline }
    )) {
        $mCtrl = $window.FindName($ctxMap.Name)
        if ($mCtrl) {
            & {
                param($targetMenuCtrl, $localGridRef, $localMode, $localSearch, $localSelFn, $localCopyClip)
                $targetMenuCtrl.add_Click({
                    if (-not $localGridRef -or -not $localGridRef.SelectedItem) { return }
                    $row = $localGridRef.SelectedItem
                    switch ($localMode) {
                        "FilterProc" {
                            if ($localSearch) { $localSearch.Text = [string]$row.ProcessName }
                        }
                        "FilterRemote" {
                            $ipOnly = if ($row.PSObject.Properties['RemoteAddress'] -and $row.RemoteAddress) { [string]$row.RemoteAddress } else {
                                $ep = [string]$row.RemoteEndpoint
                                if ($ep -match '^\[([^\]]+)\]:\d+$') { $matches[1] } elseif ($ep -match '^([^:]+):\d+$') { $matches[1] } else { $ep }
                            }
                            if ($ipOnly -and $ipOnly -notin @("*", "*:*", "0.0.0.0", "::", "0:0:0:0:0:0:0:0") -and $localSearch) { $localSearch.Text = $ipOnly }
                        }
                        "GoToProc"  { & $localSelFn ([int]$row.PID) $false }
                        "PropsTcp"  { & $localSelFn ([int]$row.PID) $true }
                        "CopyDetails" {
                            if ($row.PSObject.Properties['LocalEndpoint']) {
                                $detailLines = @(
                                    "Process Name:   $($row.ProcessName)"
                                    "Process ID:     $($row.PIDDisplay)"
                                    "Protocol:       $($row.Protocol)"
                                    "State:          $($row.State)"
                                    "Local Address:  $($row.LocalAddress)"
                                    "Local Port:     $($row.LocalPortDisplay)"
                                    "Remote Address: $($row.RemoteAddress)"
                                    "Remote Port:    $($row.RemotePortDisplay)"
                                    "Create Time:    $($row.CreateTime)"
                                    "Module Name:    $($row.ModuleName)"
                                    "Sent Packets:   $($row.SentPacketsFormatted)"
                                    "Recv Packets:   $($row.RecvPacketsFormatted)"
                                    "Sent Bytes:     $($row.SentBytesFormatted)"
                                    "Recv Bytes:     $($row.RecvBytesFormatted)"
                                )
                                [void](&$localCopyClip ($detailLines -join "`r`n") "" "")
                            } else {
                                $detailLines = @(
                                    "Time:          $($row.TimeText)"
                                    "Process Name:  $($row.ProcessName)"
                                    "Process ID:    $($row.PID)"
                                    "Operation:     $($row.Operation)"
                                    "Detail:        $($row.Detail)"
                                    "Rate:          $($row.RateFormatted)"
                                    "Tree Rate:     $($row.TreeRateFormatted)"
                                    "Session Total: $($row.SessionTotalFormatted)"
                                    "Category:      $($row.Category)"
                                    "User:          $($row.User)"
                                )
                                [void](&$localCopyClip ($detailLines -join "`r`n") "" "")
                            }
                        }
                        "CopyLocal" { if ($row.LocalEndpoint)  { [void](&$localCopyClip ([string]$row.LocalEndpoint) "" "") } }
                        "CopyRemote"{ if ($row.RemoteEndpoint) { [void](&$localCopyClip ([string]$row.RemoteEndpoint) "" "") } }
                    }
                }.GetNewClosure())
            } $mCtrl $ctxMap.Grid $ctxMap.Mode $txtSearchNetwork $selectProcessInMainGrid $copyToClipboardSafe
        }
    }

    # Shared Auto-Fit & Header ContextMenu for Services, Network Sockets & Network Timeline Grids
    $gridAutoFitState = @{
        ServicesDone = $false
        SocketsDone  = $false
        TimelineDone = $false
    }
    $gridDefaultColWidths = @{}
    foreach ($gSpec in @(
        @{ Grid = $gridServices;        Key = "Services"; ResKey = "ServicesHeaderContextMenu" }
        @{ Grid = $gridNetworkSockets;  Key = "Sockets";  ResKey = "NetSocketsHeaderContextMenu" }
        @{ Grid = $gridNetworkTimeline; Key = "Timeline"; ResKey = "NetTimelineHeaderContextMenu" }
    )) {
        if ($gSpec.Grid) {
            $wArr = [System.Collections.Generic.List[Object]]::new()
            foreach ($col in $gSpec.Grid.Columns) { $wArr.Add($col.Width) }
            $gridDefaultColWidths[$gSpec.Key] = $wArr
        }
    }

    $autoFitDataGridColumns = {
        param([System.Windows.Controls.DataGrid]$dg)
        if (-not $dg -or -not $dg.IsVisible -or $dg.Columns.Count -eq 0) { return }
        foreach ($col in $dg.Columns) {
            if ($col.Visibility -eq [System.Windows.Visibility]::Visible) {
                $col.Width = [System.Windows.Controls.DataGridLength]::Auto
            }
        }
        $dg.UpdateLayout()
        foreach ($col in $dg.Columns) {
            if ($col.Visibility -eq [System.Windows.Visibility]::Visible) {
                $minW = [Math]::Max(52.0, [double]$col.MinWidth)
                $fitW = [Math]::Max($minW, [Math]::Min(420.0, [Math]::Ceiling([double]$col.ActualWidth + 10.0)))
                $col.Width = [System.Windows.Controls.DataGridLength]::new($fitW)
            }
        }
    }

    $scheduleGridAutoFitOnce = {
        param([System.Windows.Controls.DataGrid]$dg, [string]$stateKey)
        if (-not $dg -or [string]::IsNullOrWhiteSpace($stateKey) -or $gridAutoFitState[$stateKey]) { return }
        $localDg    = $dg
        $localKey   = $stateKey
        $localState = $gridAutoFitState
        $localFitFn = $autoFitDataGridColumns
        [void]$dg.Dispatcher.BeginInvoke(
            [System.Windows.Threading.DispatcherPriority]::Loaded,
            [Action]({
                if ($localState[$localKey]) { return }
                if (-not $localDg -or -not $localDg.IsVisible -or $localDg.Items.Count -eq 0) { return }
                $localState[$localKey] = $true
                & $localFitFn $localDg
            }.GetNewClosure())
        )
    }

    foreach ($gSpec in @(
        @{ Grid = $gridServices;        Key = "Services"; ResKey = "ServicesHeaderContextMenu" }
        @{ Grid = $gridNetworkSockets;  Key = "Sockets";  ResKey = "NetSocketsHeaderContextMenu" }
        @{ Grid = $gridNetworkTimeline; Key = "Timeline"; ResKey = "NetTimelineHeaderContextMenu" }
    )) {
        if ($gSpec.Grid) {
            $hdrCtx = $gSpec.Grid.TryFindResource($gSpec.ResKey)
            if ($hdrCtx) {
                $localGridForCtx = $gSpec.Grid
                $localKeyForCtx  = $gSpec.Key
                $localFitFnCtx   = $autoFitDataGridColumns
                $localDefMapCtx  = $gridDefaultColWidths
                $hdrCtx.add_Opened({
                    param($sender, $ev)
                    $sender.Items.Clear()
                    $miAutoFit = [System.Windows.Controls.MenuItem]::new()
                    $miAutoFit.Header = "Auto-Fit Visible Columns"
                    $miAutoFit.FontWeight = [System.Windows.FontWeights]::SemiBold
                    $miAutoFit.Tag = @{ Grid = $localGridForCtx; FitFn = $localFitFnCtx }
                    $miAutoFit.add_Click({
                        param($s, $ce)
                        if ($s -and $s.Tag -and $s.Tag.FitFn -and $s.Tag.Grid) {
                            & $s.Tag.FitFn $s.Tag.Grid
                        }
                    })
                    [void]$sender.Items.Add($miAutoFit)

                    $miResetW = [System.Windows.Controls.MenuItem]::new()
                    $miResetW.Header = "Reset Column Widths to Default"
                    $miResetW.Tag = @{ Grid = $localGridForCtx; Key = $localKeyForCtx; DefMap = $localDefMapCtx }
                    $miResetW.add_Click({
                        param($s, $ce)
                        if ($s -and $s.Tag -and $s.Tag.DefMap -and $s.Tag.DefMap.ContainsKey($s.Tag.Key)) {
                            $defs = $s.Tag.DefMap[$s.Tag.Key]
                            $gRef = $s.Tag.Grid
                            for ($ci = 0; $ci -lt $gRef.Columns.Count -and $ci -lt $defs.Count; $ci++) {
                                $gRef.Columns[$ci].Width = $defs[$ci]
                            }
                        }
                    })
                    [void]$sender.Items.Add($miResetW)
                }.GetNewClosure())
            }
        }
    }

    if ($servicesCollection) {
        $servicesCollection.add_CollectionChanged({
            if (-not $gridAutoFitState['ServicesDone'] -and $mainTabs -and $mainTabs.SelectedIndex -eq 1 -and $servicesCollection.Count -gt 0) {
                &$scheduleGridAutoFitOnce $gridServices "ServicesDone"
            }
        })
    }

    if ($mainTabs) {
        $mainTabs.add_SelectionChanged({
            param($s, $e)
            if ($e.OriginalSource -ne $mainTabs) { return }
            if ($updateProcessMenuState) { &$updateProcessMenuState }
            if ($mainTabs.SelectedIndex -eq 1) {
                if ($servicesCollection.Count -gt 0) {
                    &$scheduleGridAutoFitOnce $gridServices "ServicesDone"
                }
            }
            if ($mainTabs.SelectedIndex -eq 2) {
                if ($netUiState.SubMode -eq "Sockets" -and $script:ActiveHostTab -and -not $script:ActiveHostTab.HasLoadedSockets) {
                    &$refreshSocketsNow
                } elseif ($netUiState.SubMode -eq "Sockets" -and $netSocketsCollection.Count -gt 0) {
                    &$scheduleGridAutoFitOnce $gridNetworkSockets "SocketsDone"
                } elseif ($netUiState.SubMode -eq "Timeline" -and $script:ActiveHostTab) {
                    &$flushPendingNetTimeline $script:ActiveHostTab
                    if ($netTimelineCollection.Count -gt 0) {
                        &$scheduleGridAutoFitOnce $gridNetworkTimeline "TimelineDone"
                    }
                }
                &$syncNetworkAutoTimer
                &$updateNetEmptyAndSummary
            } else {
                if ($netAutoTimer.IsEnabled) { $netAutoTimer.Stop() }
            }
        })
    }

    # Engine OnTickProcessed Hook: Refresh Active Graph Hover ToolTips & Append ETW Network Bursts
    $stateContainer.OnTickProcessed = {
        param([double]$elapsedSec, [int]$netCap)
        foreach ($st in @($mainHoverState, $script:ActiveSysHoverState)) {
            if ($st -and $st.ActiveEntry -and $st.ToolTip -and $st.ToolTip.IsOpen) {
                if ($st.ActiveEntry.Border -and $st.ActiveEntry.Border.IsMouseOver) {
                    & $renderChartHoverAt $st $st.ActiveEntry $st.LastPtSurface $st.LastPtBorder $syncHoverTipBrushes
                } else {
                    & $closeHoverState $st
                }
            }
        }
        if ($script:RefreshActiveLifetimeWin) {
            & $script:RefreshActiveLifetimeWin $false
        }
        if ($netCap -ne 1 -or -not $engineHandle -or -not $engineHandle.ProcessMap) { return }
        $nowDt = [DateTime]::Now
        $nowTimeText = $nowDt.ToString("HH:mm:ss.f")
        $nowTicks = [long]$nowDt.Ticks
        $onNetTimeline = ($mainTabs -and $mainTabs.SelectedIndex -eq 2 -and $netUiState.SubMode -eq "Timeline")
        $pendingQueue = if (-not $onNetTimeline -and $script:ActiveHostTab -and $script:ActiveHostTab.PendingNetTimeline) { $script:ActiveHostTab.PendingNetTimeline } else { $null }

        if ($onNetTimeline) {
            if ($script:ActiveHostTab) {
                &$flushPendingNetTimeline $script:ActiveHostTab
            }
            if (-not $gridAutoFitState['TimelineDone'] -and $netTimelineCollection.Count -gt 0) {
                &$scheduleGridAutoFitOnce $gridNetworkTimeline "TimelineDone"
            }
            $palMap = &$resolveNetBrushes
            $addedAny = $false
            foreach ($vm in $engineHandle.ProcessMap.Values) {
                if ($vm.NetRxBps -le 0.0 -and $vm.NetTxBps -le 0.0) { continue }
                $sessTot = [long]($vm.SessionNetRxBytes + $vm.SessionNetTxBytes)
                $evObj = &$materializeNetBurstRow @{
                    TimestampTicks = $nowTicks
                    TimeText       = $nowTimeText
                    PID            = [int]$vm.PID
                    ProcessName    = [string]$vm.Name
                    IconSource     = $vm.IconSource
                    IsRecv         = ($vm.NetRxBps -gt 0.0)
                    IsSend         = ($vm.NetTxBps -gt 0.0)
                    RxFmt          = [string]$vm.NetRxFormatted
                    TxFmt          = [string]$vm.NetTxFormatted
                    RateBps        = [double]$vm.NetTotalBps
                    RateFmt        = [string]$vm.NetTotalFormatted
                    TreeRateBps    = [double]$vm.TreeNetTotalBps
                    TreeRateFmt    = [string]$vm.TreeNetTotalFormatted
                    SessionBytes   = $sessTot
                    Category       = [string]$vm.Category
                    User           = [string]$vm.User
                } $palMap
                $netTimelineCollection.Add($evObj)
                $addedAny = $true
            }
            while ($netTimelineCollection.Count -gt 2000) {
                $netTimelineCollection.RemoveAt(0)
            }
            if ($addedAny) {
                &$updateNetEmptyAndSummary
            }
        } elseif ($pendingQueue) {
            foreach ($vm in $engineHandle.ProcessMap.Values) {
                if ($vm.NetRxBps -le 0.0 -and $vm.NetTxBps -le 0.0) { continue }
                $sessTot = [long]($vm.SessionNetRxBytes + $vm.SessionNetTxBytes)
                $pendingQueue.Enqueue(@{
                    TimestampTicks = $nowTicks
                    TimeText       = $nowTimeText
                    PID            = [int]$vm.PID
                    ProcessName    = [string]$vm.Name
                    IconSource     = $vm.IconSource
                    IsRecv         = ($vm.NetRxBps -gt 0.0)
                    IsSend         = ($vm.NetTxBps -gt 0.0)
                    RxFmt          = [string]$vm.NetRxFormatted
                    TxFmt          = [string]$vm.NetTxFormatted
                    RateBps        = [double]$vm.NetTotalBps
                    RateFmt        = [string]$vm.NetTotalFormatted
                    TreeRateBps    = [double]$vm.TreeNetTotalBps
                    TreeRateFmt    = [string]$vm.TreeNetTotalFormatted
                    SessionBytes   = $sessTot
                    Category       = [string]$vm.Category
                    User           = [string]$vm.User
                })
                while ($pendingQueue.Count -gt 2000) {
                    [void]$pendingQueue.Dequeue()
                }
            }
        }
    }

    # Host Tab Switching & Host Reconnect Sync Hooks
    $script:SaveActiveTabFeatureState = {
        param($oldTab)
        if (-not $oldTab) { return }
        $snapSockets = [System.Collections.Generic.List[Object]]::new()
        foreach ($si in $netSocketsCollection) { $snapSockets.Add($si) }
        $oldTab.NetworkSockets = $snapSockets

        $snapTimeline = [System.Collections.Generic.List[Object]]::new()
        foreach ($ti in $netTimelineCollection) { $snapTimeline.Add($ti) }
        $oldTab.NetworkTimeline = $snapTimeline
        $oldTab.NetworkSubMode  = [string]$netUiState.SubMode
    }

    $script:RestoreActiveTabFeatureState = {
        param($newTab)
        &$syncBaselineUi
        if (-not $newTab) { return }

        &$applySocketSnapshotList $newTab.NetworkSockets
        for ($ri = $netTimelineCollection.Count - 1; $ri -ge 0; $ri--) {
            $netTimelineCollection.RemoveAt($ri)
        }
        if ($newTab.NetworkTimeline) {
            foreach ($ti in $newTab.NetworkTimeline) { $netTimelineCollection.Add($ti) }
        }
        if ($chkNetAutoRefresh) { $chkNetAutoRefresh.IsChecked = [bool]$newTab.AutoRefreshSockets }
        $targetMode = if ($newTab.NetworkSubMode) { [string]$newTab.NetworkSubMode } else { "Sockets" }
        &$setNetworkSubMode $targetMode
        &$refreshNetFiltersView
    }

    $script:ResetActiveTabFeatureState = {
        param($tabObj)
        if ($tabObj) {
            $tabObj.HasBaseline = $false
            $tabObj.BaselineTimeText = ""
            $tabObj.BaselineSnapshots = @{}
            $tabObj.HasLoadedSockets = $false
            $tabObj.NetworkSocketsSummary = "Not queried yet"
            $tabObj.NetworkStatusCountsText = "Endpoints: 0  |  Established: 0  |  Listening: 0  |  Time Wait: 0  |  Close Wait: 0"
            $tabObj.NetworkPrevSnapshot = @{}
            $tabObj.AutoRefreshSockets = $true
            if ($tabObj.NetworkSockets)     { $tabObj.NetworkSockets.Clear() }
            if ($tabObj.NetworkTimeline)    { $tabObj.NetworkTimeline.Clear() }
            if ($tabObj.PendingNetTimeline) { $tabObj.PendingNetTimeline.Clear() }
            if ($tabObj.SummaryVm) { $tabObj.SummaryVm.ResetNetAccumTimestamp() }
        }
        $stateContainer.HasBaseline = $false
        $stateContainer.BaselineSnapshots = $null
        if ($chkNetAutoRefresh) { $chkNetAutoRefresh.IsChecked = $true }
        &$syncBaselineUi
        &$applySocketSnapshotList ([System.Collections.Generic.List[Object]]::new())
        for ($ri = $netTimelineCollection.Count - 1; $ri -ge 0; $ri--) {
            $netTimelineCollection.RemoveAt($ri)
        }
        &$syncNetworkAutoTimer
        &$refreshNetFiltersView
    }

    # 16. Global Keyboard Accelerators
    $isInteractiveKeyTarget = {
        param($src)
        foreach ($cand in @($src, [System.Windows.Input.Keyboard]::FocusedElement)) {
            $dep = $cand -as [System.Windows.DependencyObject]
            while ($null -ne $dep) {
                if ($dep -is [System.Windows.Controls.Primitives.TextBoxBase] -or
                    $dep -is [System.Windows.Controls.PasswordBox] -or
                    $dep -is [System.Windows.Controls.Primitives.ButtonBase] -or
                    $dep -is [System.Windows.Controls.MenuItem] -or
                    $dep -is [System.Windows.Controls.Primitives.MenuBase] -or
                    $dep -is [System.Windows.Controls.TabItem] -or
                    $dep -is [System.Windows.Controls.ComboBox] -or
                    $dep -is [System.Windows.Controls.ComboBoxItem] -or
                    $dep -is [System.Windows.Controls.Slider] -or
                    $dep -is [System.Windows.Controls.Primitives.ScrollBar] -or
                    ($dep -is [System.Windows.FrameworkElement] -and $dep.Name -eq "TabItemBorder")) {
                    return $true
                }
                if ($dep -is [System.Windows.Controls.DataGrid] -or $dep -is [System.Windows.Window]) {
                    break
                }
                if ($dep -is [System.Windows.Media.Visual] -or $dep -is [System.Windows.Media.Media3D.Visual3D]) {
                    $dep = [System.Windows.Media.VisualTreeHelper]::GetParent($dep)
                } else {
                    $dep = [System.Windows.LogicalTreeHelper]::GetParent($dep)
                }
            }
        }
        return $false
    }

    $window.add_PreviewKeyDown({
        param($sender, $e)
        $mods = [System.Windows.Input.Keyboard]::Modifiers
        $isCtrl  = ($mods -band [System.Windows.Input.ModifierKeys]::Control) -ne 0
        $isShift = ($mods -band [System.Windows.Input.ModifierKeys]::Shift) -ne 0
        $isAlt   = ($mods -band [System.Windows.Input.ModifierKeys]::Alt) -ne 0
        $searchHasFocus = ($txtSearch.IsKeyboardFocusWithin -or ($txtMiniSearch -and $txtMiniSearch.IsKeyboardFocusWithin) -or ($txtSearchServices -and $txtSearchServices.IsKeyboardFocusWithin) -or ($txtSearchNetwork -and $txtSearchNetwork.IsKeyboardFocusWithin))

        if ($e.Key -eq [System.Windows.Input.Key]::F1) {
            &$actionShowHelp 0
            $e.Handled = $true
        } elseif ($isCtrl -and -not $isShift -and -not $isAlt -and $e.Key -eq [System.Windows.Input.Key]::F5) {
            &$actionFleetCheckTabs
            $e.Handled = $true
        } elseif ($e.Key -eq [System.Windows.Input.Key]::F5) {
            &$triggerImmediateRefresh
            $e.Handled = $true
        } elseif ($e.Key -eq [System.Windows.Input.Key]::Space -and -not $searchHasFocus -and -not (&$isInteractiveKeyTarget $e.OriginalSource)) {
            &$setPollingRate $stateContainer.IntervalMs (-not [bool]$stateContainer.IsPaused)
            $e.Handled = $true
        } elseif ($isCtrl -and $isAlt -and -not $isShift -and $e.Key -eq [System.Windows.Input.Key]::C) {
            &$actionCopyTriageSummary
            $e.Handled = $true
        } elseif ($isCtrl -and $isShift -and $e.Key -eq [System.Windows.Input.Key]::C) {
            $nextDensity = if ($stateContainer.LayoutMode -eq "Compact") { "Standard" } else { "Compact" }
            &$setLayoutMode $nextDensity
            $e.Handled = $true
        } elseif ($isCtrl -and $isShift -and $e.Key -eq [System.Windows.Input.Key]::M) {
            $nextMini = if ($stateContainer.LayoutMode -eq "Mini") { [string]$layoutState.PrevNonMiniMode } else { "Mini" }
            &$setLayoutMode $nextMini
            $e.Handled = $true
        } elseif ($isCtrl -and ($e.Key -eq [System.Windows.Input.Key]::OemPlus -or $e.Key -eq [System.Windows.Input.Key]::Add)) {
            &$stepUiScale 1
            $e.Handled = $true
        } elseif ($isCtrl -and ($e.Key -eq [System.Windows.Input.Key]::OemMinus -or $e.Key -eq [System.Windows.Input.Key]::Subtract)) {
            &$stepUiScale -1
            $e.Handled = $true
        } elseif ($isCtrl -and -not $isShift -and ($e.Key -eq [System.Windows.Input.Key]::D0 -or $e.Key -eq [System.Windows.Input.Key]::NumPad0)) {
            &$setUiScale 100 $false
            $e.Handled = $true
        } elseif ($isCtrl -and $e.Key -eq [System.Windows.Input.Key]::B) {
            if ($isShift) {
                &$actionClearBaseline
            } else {
                &$actionSetBaseline
            }
            $e.Handled = $true
        } elseif ($isCtrl -and $isShift -and $e.Key -eq [System.Windows.Input.Key]::N) {
            $want = (-not [bool]$stateContainer.EnableNetEtw)
            &$setNetEtwEnabled $want $want
            $e.Handled = $true
        } elseif ($isCtrl -and $isShift -and $e.Key -eq [System.Windows.Input.Key]::F) {
            &$actionShowFindHandle
            $e.Handled = $true
        } elseif ($isCtrl -and $e.Key -eq [System.Windows.Input.Key]::F) {
            if ($stateContainer.LayoutMode -eq "Mini" -and $txtMiniSearch) {
                $txtMiniSearch.Focus()
                $txtMiniSearch.SelectAll()
            } elseif ($mainTabs -and $mainTabs.SelectedIndex -eq 1 -and $txtSearchServices) {
                $txtSearchServices.Focus()
                $txtSearchServices.SelectAll()
            } elseif ($mainTabs -and $mainTabs.SelectedIndex -eq 2 -and $txtSearchNetwork) {
                $txtSearchNetwork.Focus()
                $txtSearchNetwork.SelectAll()
            } elseif ($txtSearch) {
                $txtSearch.Focus()
                $txtSearch.SelectAll()
            }
            $e.Handled = $true
        } elseif ($e.Key -eq [System.Windows.Input.Key]::Escape) {
            $escDep = $e.OriginalSource -as [System.Windows.DependencyObject]
            $escInMenu = $false
            while ($null -ne $escDep) {
                if ($escDep -is [System.Windows.Controls.MenuItem] -or $escDep -is [System.Windows.Controls.Primitives.MenuBase]) {
                    $escInMenu = $true
                    break
                }
                if ($escDep -is [System.Windows.Media.Visual] -or $escDep -is [System.Windows.Media.Media3D.Visual3D]) {
                    $escDep = [System.Windows.Media.VisualTreeHelper]::GetParent($escDep)
                } else {
                    $escDep = [System.Windows.LogicalTreeHelper]::GetParent($escDep)
                }
            }
            if (-not $escInMenu) {
                $activeTabIdx = if ($mainTabs) { [int]$mainTabs.SelectedIndex } else { 0 }
                if ($stateContainer.LayoutMode -eq "Mini") {
                    if (($txtMiniSearch -and ($txtMiniSearch.Text.Length -gt 0 -or $txtMiniSearch.IsKeyboardFocusWithin)) -or -not [string]::IsNullOrEmpty([string]$stateContainer.CategoryFilter)) {
                        if ($txtMiniSearch) { $txtMiniSearch.Text = "" }
                        if ($txtSearch) { $txtSearch.Text = "" }
                        $stateContainer.FilterText = ""
                        $stateContainer.CategoryFilter = ""
                        if ($updateLegendFilterUi) { &$updateLegendFilterUi }
                        & $engineHandle.RefreshTree
                        $gridProcesses.Focus()
                        $e.Handled = $true
                    }
                } elseif ($activeTabIdx -eq 2) {
                    if ($txtSearchNetwork -and ($txtSearchNetwork.Text.Length -gt 0 -or $txtSearchNetwork.IsKeyboardFocusWithin)) {
                        $txtSearchNetwork.Text = ""
                        &$refreshNetFiltersView
                        if ($netUiState.SubMode -eq "Sockets" -and $gridNetworkSockets) { $gridNetworkSockets.Focus() }
                        elseif ($gridNetworkTimeline) { $gridNetworkTimeline.Focus() }
                        $e.Handled = $true
                    }
                } elseif ($activeTabIdx -eq 1) {
                    if ($txtSearchServices -and ($txtSearchServices.Text.Length -gt 0 -or $txtSearchServices.IsKeyboardFocusWithin)) {
                        $txtSearchServices.Text = ""
                        &$updateServicesFilter
                        $gridServices.Focus()
                        $e.Handled = $true
                    }
                } else {
                    $hasProcFilter = ($txtSearch -and ($txtSearch.Text.Length -gt 0 -or $txtSearch.IsKeyboardFocusWithin)) -or (-not [string]::IsNullOrEmpty([string]$stateContainer.CategoryFilter))
                    if ($hasProcFilter) {
                        if ($txtSearch) { $txtSearch.Text = "" }
                        $stateContainer.FilterText = ""
                        $stateContainer.CategoryFilter = ""
                        if ($updateLegendFilterUi) { &$updateLegendFilterUi }
                        & $engineHandle.RefreshTree
                        $gridProcesses.Focus()
                        $e.Handled = $true
                    }
                }
            }
        } elseif ($isCtrl -and $isShift -and $e.Key -eq [System.Windows.Input.Key]::T) {
            &$setAlwaysOnTop (-not [bool]$window.Topmost)
            $e.Handled = $true
        } elseif ($isCtrl -and $e.Key -eq [System.Windows.Input.Key]::T) {
            &$setViewMode (-not [bool]$stateContainer.IsTreeMode)
            $e.Handled = $true
        } elseif ($isCtrl -and $e.Key -eq [System.Windows.Input.Key]::D) {
            &$cycleTheme
            $e.Handled = $true
        } elseif ($isCtrl -and $isShift -and $e.Key -eq [System.Windows.Input.Key]::L) {
            &$actionShowProcessLifetime
            $e.Handled = $true
        } elseif ($isCtrl -and $e.Key -eq [System.Windows.Input.Key]::L) {
            if ($stateContainer.LayoutMode -eq "Mini") {
                &$setLayoutMode ([string]$layoutState.PrevNonMiniMode)
            }
            &$toggleLogPane
            $e.Handled = $true
        } elseif ($isCtrl -and $e.Key -eq [System.Windows.Input.Key]::I) {
            &$actionShowSystemInfo 0
            $e.Handled = $true
        } elseif ($isCtrl -and $e.Key -eq [System.Windows.Input.Key]::K) {
            if ($isShift) {
                &$actionConnectDialog $true
            } else {
                &$actionConnectDialog $false
            }
            $e.Handled = $true
        } elseif ($isCtrl -and $e.Key -eq [System.Windows.Input.Key]::W) {
            &$actionCloseHostTab $script:ActiveHostTab
            $e.Handled = $true
        } elseif ($isCtrl -and $e.Key -eq [System.Windows.Input.Key]::Tab) {
            if ($isShift) {
                &$cycleHostTab -1
            } else {
                &$cycleHostTab 1
            }
            $e.Handled = $true
        } elseif ($isCtrl -and $e.Key -eq [System.Windows.Input.Key]::S) {
            &$exportSnapshot "CSV"
            $e.Handled = $true
        } elseif ($e.Key -eq [System.Windows.Input.Key]::Left -and $gridProcesses.IsKeyboardFocusWithin -and -not $searchHasFocus -and $stateContainer.IsTreeMode) {
            $sel = $gridProcesses.SelectedItem
            if ($sel) {
                if (($sel.HasChildren -or $sel.Children.Count -gt 0) -and $sel.IsExpanded) {
                    $sel.IsExpanded = $false
                    $sel.UpdateExpanderGeometry()
                    & $engineHandle.RefreshTree
                    $e.Handled = $true
                } elseif ($sel.ParentPID -gt 0 -and $engineHandle.ProcessMap.ContainsKey($sel.ParentPID)) {
                    $parentVm = $engineHandle.ProcessMap[$sel.ParentPID]
                    $gridProcesses.SelectedItem = $parentVm
                    $gridProcesses.ScrollIntoView($parentVm)
                    $e.Handled = $true
                }
            }
        } elseif ($e.Key -eq [System.Windows.Input.Key]::Right -and $gridProcesses.IsKeyboardFocusWithin -and -not $searchHasFocus -and $stateContainer.IsTreeMode) {
            $sel = $gridProcesses.SelectedItem
            if ($sel -and ($sel.HasChildren -or $sel.Children.Count -gt 0)) {
                if (-not $sel.IsExpanded) {
                    $sel.IsExpanded = $true
                    $sel.UpdateExpanderGeometry()
                    & $engineHandle.RefreshTree
                    $e.Handled = $true
                } elseif ($sel.Children.Count -gt 0) {
                    $firstChild = $sel.Children[0]
                    $gridProcesses.SelectedItem = $firstChild
                    $gridProcesses.ScrollIntoView($firstChild)
                    $e.Handled = $true
                }
            }
        } elseif ($e.Key -eq [System.Windows.Input.Key]::Delete -and $gridProcesses.IsKeyboardFocusWithin) {
            if ($isShift) {
                &$invokeProcessAction "KillTree" $null
            } else {
                &$invokeProcessAction "KillProcess" $null
            }
            $e.Handled = $true
        } elseif ($e.Key -eq [System.Windows.Input.Key]::Return -and $gridProcesses.IsKeyboardFocusWithin) {
            &$actionShowProperties
            $e.Handled = $true
        } elseif ($e.Key -eq [System.Windows.Input.Key]::Return -and $gridNetworkSockets -and $gridNetworkSockets.IsKeyboardFocusWithin -and $gridNetworkSockets.SelectedItem) {
            $rowPid = 0
            try { $rowPid = [int]$gridNetworkSockets.SelectedItem.PID } catch { $rowPid = 0 }
            &$selectProcessInMainGrid $rowPid $true
            $e.Handled = $true
        } elseif ($e.Key -eq [System.Windows.Input.Key]::Return -and $gridNetworkTimeline -and $gridNetworkTimeline.IsKeyboardFocusWithin -and $gridNetworkTimeline.SelectedItem) {
            $rowPid = 0
            try { $rowPid = [int]$gridNetworkTimeline.SelectedItem.PID } catch { $rowPid = 0 }
            &$selectProcessInMainGrid $rowPid $true
            $e.Handled = $true
        }
    })

    # 17. Deterministic Teardown on Window Close
    $window.add_Closed({
        try {
            & $closeHoverState $mainHoverState
            & $closeHoverState $script:ActiveSysHoverState
            if ($netAutoTimer) { $netAutoTimer.Stop() }
            try { if ($searchDebounceTimer) { $searchDebounceTimer.Stop() } } catch {}
            try { if ($script:ActiveLifetimeWin -and $script:ActiveLifetimeWin.IsLoaded) { $script:ActiveLifetimeWin.Close() } } catch {}
            try {
                if ($script:DumpMgrState) {
                    if ($script:DumpMgrState.CancelFlag) { $script:DumpMgrState.CancelFlag.Cancelled = $true }
                    if ($script:DumpMgrState.TransferTimer) { try { $script:DumpMgrState.TransferTimer.Stop() } catch {} }
                    if ($script:DumpMgrState.TransferPs) {
                        try { [void]$script:DumpMgrState.TransferPs.BeginStop($null, $null) } catch {}
                        try {
                            if ($script:DumpMgrState.TransferHandle -and $script:DumpMgrState.TransferHandle.AsyncWaitHandle) {
                                [void]$script:DumpMgrState.TransferHandle.AsyncWaitHandle.WaitOne(500)
                            }
                        } catch {}
                        try { $script:DumpMgrState.TransferPs.Dispose() } catch {}
                    }
                    if ($script:DumpMgrState.TransferRs) { try { $script:DumpMgrState.TransferRs.Close(); $script:DumpMgrState.TransferRs.Dispose() } catch {} }
                    $script:DumpMgrState.TransferTimer  = $null
                    $script:DumpMgrState.TransferHandle = $null
                    $script:DumpMgrState.TransferPs     = $null
                    $script:DumpMgrState.TransferRs     = $null
                    $script:DumpMgrState.CancelFlag     = $null
                    $script:DumpMgrState.IsTransferring = $false
                }
                if ($script:ActiveDumpMgrWin -and $script:ActiveDumpMgrWin.IsLoaded) { $script:ActiveDumpMgrWin.Close() }
            } catch {}
            if ($engineHandle -and $engineHandle.Dispose) {
                & $engineHandle.Dispose 3500
            }
        } catch {}
        finally {
            if ($isLocalMode -and ('PSRPM.EtwNetConsumerV2' -as [type])) {
                try {
                    [PSRPM.EtwNetConsumerV2]::Active = 0
                    $th = [PSRPM.EtwNetConsumerV2]::ActiveTraceHandle
                    if ($th -ne [uint64]::MaxValue -and $th -ne [uint64]0) {
                        [void][PSRPM.EtwNetConsumerV2]::CloseTrace($th)
                    }
                    $pb = 112 + [IntPtr]::Size
                    $pt = $pb + 512
                    $ptr = [IntPtr]::Zero
                    try {
                        $ptr = [System.Runtime.InteropServices.Marshal]::AllocHGlobal($pt)
                        for ($zi = 0; $zi -lt $pt; $zi += 8) { [System.Runtime.InteropServices.Marshal]::WriteInt64($ptr, $zi, 0L) }
                        [System.Runtime.InteropServices.Marshal]::WriteInt32($ptr, 0, $pt)
                        [System.Runtime.InteropServices.Marshal]::WriteInt32($ptr, 44, 0x00020000)
                        [System.Runtime.InteropServices.Marshal]::WriteInt32($ptr, 108 + [IntPtr]::Size, $pb)
                        [void][PSRPM.EtwNetConsumerV2]::ControlTraceW([uint64]0, "PSRPM_NetMon_$PID", $ptr, [uint32]1)
                    } finally {
                        if ($ptr -ne [IntPtr]::Zero) {
                            [System.Runtime.InteropServices.Marshal]::FreeHGlobal($ptr)
                            $ptr = [IntPtr]::Zero
                        }
                    }
                } catch {}
            }
            if ($session) {
                try { Remove-PSSession -Session $session -ErrorAction SilentlyContinue } catch {}
            }
            $script:UpdateNetEtwUi              = $null
            $script:OnNetEtwStateUpdated        = $null
            $script:SyncNetworkAutoTimer        = $null
            $script:RefreshNetworkThemeBrushes  = $null
            $script:SaveActiveTabFeatureState   = $null
            $script:RestoreActiveTabFeatureState= $null
            $script:ResetActiveTabFeatureState  = $null
            $script:ActiveHostTab               = $null
            $script:ActiveLifetimeWin           = $null
            $script:LifetimeWinState            = $null
            $script:RefreshActiveLifetimeWin    = $null
            $script:ActiveDumpMgrWin            = $null
            if ($script:DumpMgrControls) { $script:DumpMgrControls.Clear() }
        }
    })

    &$attachRenderResizeNudge $window
    [void]$window.ShowDialog()
}

function Start-RemoteProcessManager {
    <#
    .SYNOPSIS
        Alias wrapper for Start-PSRPM (backward-compatible with PSRTM command naming).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Position = 0, Mandatory = $false)]
        [ValidateNotNullOrEmpty()]
        [string[]]$ComputerName = @("localhost"),

        [Parameter(Mandatory = $false)]
        [System.Management.Automation.PSCredential]$Credential,

        [Parameter(Mandatory = $false)]
        [int]$Port = 0,

        [Parameter(Mandatory = $false)]
        [switch]$UseSSL,

        [Parameter(Mandatory = $false)]
        [ValidateRange(250, 60000)]
        [int]$RefreshIntervalMs = 1000,

        [Parameter(Mandatory = $false)]
        [Alias("Local")]
        [switch]$LocalOnly,

        [Parameter(Mandatory = $false)]
        [Alias("Wait")]
        [switch]$InProcess,

        [Parameter(Mandatory = $false)]
        [Alias("Background")]
        [switch]$NoWait,

        [Parameter(Mandatory = $false)]
        [ValidateSet("Light", "Dark", "TokyoNight", "TokyoNightLight", "Classic", "HighContrast")]
        [string]$Theme = "Light",

        [Parameter(Mandatory = $false)]
        [switch]$Dark,

        [Parameter(Mandatory = $false)]
        [Alias("Topmost")]
        [switch]$AlwaysOnTop,

        [Parameter(Mandatory = $false)]
        [string]$IconPath,

        [Parameter(Mandatory = $false)]
        [Alias("Default", "NoConfig", "NoPreferences")]
        [switch]$Defaults
    )
    Start-PSRPM @PSBoundParameters
}

Set-Alias -Name psrpm -Value Start-PSRPM -Scope Global -ErrorAction SilentlyContinue
Export-ModuleMember -Function Start-PSRPM, Start-RemoteProcessManager -Alias psrpm
