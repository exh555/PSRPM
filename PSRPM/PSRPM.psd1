@{
    # Script module or binary module file associated with this manifest.
    RootModule        = 'PSRPM.psm1'

    # Version number of this module.
    ModuleVersion     = '2.0.0'

    # Supported PSEditions
    CompatiblePSEditions = @('Desktop')

    # ID used to uniquely identify this module
    GUID              = '8f4d9a2c-51b7-4e63-9c1e-3a7f2b8d9014'

    # Author of this module
    Author            = 'exh555'

    # Company or vendor of this module
    CompanyName       = 'PSRPM'

    # Copyright statement for this module
    Copyright         = '(c) 2026 exh555. All rights reserved. MIT License.'

    # Description of the functionality provided by this module
    Description       = 'PSRPM (PowerShell Remote Process Manager) - Enterprise-grade, ultra-low-overhead, fileless remote and local process monitoring and management GUI built with WPF and native Reflection.Emit. Documentation & source: https://github.com/exh555/psrpm'

    # Minimum version of the Windows PowerShell engine required by this module
    PowerShellVersion = '5.1'

    # Functions to export from this module
    FunctionsToExport = @('Start-PSRPM', 'Start-RemoteProcessManager')

    # Cmdlets to export from this module
    CmdletsToExport   = @()

    # Variables to export from this module
    VariablesToExport = @()

    # Aliases to export from this module
    AliasesToExport   = @('psrpm')

    # List of all files packaged with this module
    FileList          = @(
        'PSRPM.psd1',
        'PSRPM.psm1',
        'Private\DataCollector.ps1',
        'Private\DeepInspector.ps1',
        'Private\ProcessActions.ps1',
        'Private\ProcessLifetime.ps1',
        'Private\RunspaceEngine.ps1',
        'Private\ViewModelClasses.ps1',
        'UI\MainWindow.xaml',
        'UI\PropertiesWindow.xaml',
        'UI\ConnectDialog.xaml',
        'UI\SystemInfoWindow.xaml',
        'UI\HelpWindow.xaml',
        'UI\ServiceDetailWindow.xaml',
        'UI\FindHandleWindow.xaml',
        'UI\SelectColumnsWindow.xaml',
        'UI\ProcessLifetimeWindow.xaml',
        'UI\AffinityDialog.xaml',
        'UI\DumpManagerWindow.xaml',
        'Assets\psrpm.ico',
        'Assets\psrpm.png',
        'Assets\psrpm.svg',
        'Assets\psrpm_16.png',
        'Assets\psrpm_16.svg',
        'Assets\psrpm_24.png',
        'Assets\psrpm_24.svg',
        'Assets\psrpm_256.png',
        'Assets\psrpm_256.svg',
        'Assets\psrpm_32.png',
        'Assets\psrpm_32.svg',
        'Assets\psrpm_48.png',
        'Assets\psrpm_48.svg'
    )

    # Private data to pass to the module specified in RootModule/ModuleToProcess
    PrivateData       = @{
        PSData = @{
            Tags         = @('ProcessManager', 'TaskManager', 'ProcessExplorer', 'WinRM', 'RemoteAdministration', 'WPF', 'Sysinternals', 'Security')
            ProjectUri   = 'https://github.com/exh555/psrpm'
            LicenseUri   = 'https://github.com/exh555/psrpm/blob/main/LICENSE'
            IconUri      = 'https://raw.githubusercontent.com/exh555/psrpm/main/PSRPM/Assets/psrpm_256.png'
            ReleaseNotes = @'
v2.0.0 - Process Lifetime Tree, Full Service Admin, Resource Throttling, Dump Streaming, Fleet Productivity & Brand Refresh:
- Added modeless View > Process Lifetime Tree (Ctrl+Shift+L) with poll-derived per-host ProcessLifetimeStore (10,000-record FIFO cap, Dead/PidReuse/ResyncPruned exit tracking, gap detection), Focus Subtree / Show All (Esc), ProcMon-style forensic detail strip, Select in Main Grid / Properties actions, CSV/JSON export, and opt-in inline Process Timeline column.
- Added per-process zero-WMI Disk I/O & Page Faults/s columns (with Disk I/O preset), advanced search grammar (AND/OR/! exclusions and scoped field prefixes), and Ctrl+Alt+C Markdown Triage Summary (0 WinRM roundtrips).
- Added full Windows Service Administration (Startup Type including Auto Delayed, lazy-loaded Failure Recovery rules, Stopped Auto / Pending chips, Kill Hung Service Process with co-hosted svchost.exe blast-radius warning) and Process Resource Throttling (interactive CPU Affinity dialog, I/O Priority, Trim Working Set).
- Added modeless Memory Dump Manager with isolated WinRM chunked GZIP streaming, end-to-end SHA-256 verification, optional delete-after-verify, and Admin UNC copy; plus Recent Hosts, Saved Host Groups (zero stored credentials), async WinRM Preflight Diagnostics, Fleet Check (Ctrl+F5), and PowerShell Console (Ctrl+Shift+P).
- Upgraded to 1-physical-pixel DPI-snapped filled tree geometry, whole-pixel grid typography (24px Standard / 16px Compact & Mini), 200% zoom Ideal clarity, off-thread icon extraction, ProcLoadingOverlay, redesigned PSRPM brand logo, comprehensive v2.0 README & Operator User Guide, and 13 crisp 96 DPI screenshots.
'@
        }
    }
}
