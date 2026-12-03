#Requires -Version 5.1
# PSRPM Host Synchronization Engine & Single-Owner Runspace Coordinator
# Features:
# - Single-Owner PSSession Command Bus (ConcurrentQueue + AutoResetEvent <1ms wake)
# - Differential JSON Ingestion via JavaScriptSerializer
# - PID-Reuse-Safe Parent-Child Tree Builder with Pixel-Snapped Vector Guide Lines
# - Ancestor-Preserving Tree Filter & Sibling-Aware Column Sorting
# - Flicker-Free In-Place ObservableCollection Reconciliation (Zero .Clear() calls)

function ConvertFrom-PSRPMFilterQuery {
    param([string]$Query)
    $raw = if ($null -eq $Query) { "" } else { $Query.Trim() }
    if ($raw.Length -eq 0) { return $null }

    $knownFields = @{
        user    = $true; pid     = $true; session = $true; svc    = $true
        cat     = $true; name    = $true; path    = $true; cmd    = $true
        status  = $true; start   = $true; state   = $true; proto  = $true
        local   = $true; remote  = $true
    }

    $includeGroups = [System.Collections.Generic.List[Object]]::new()
    $excludeTerms  = [System.Collections.Generic.List[Object]]::new()

    $parts = $raw.Split([char[]]@(' ', "`t"), [System.StringSplitOptions]::RemoveEmptyEntries)
    foreach ($tok in $parts) {
        $isNeg = $false
        $body  = $tok
        if ($body.Length -gt 1 -and $body[0] -eq '!') {
            $isNeg = $true
            $body  = $body.Substring(1)
        }
        $orParts = $body.Split([char[]]@('|'), [System.StringSplitOptions]::RemoveEmptyEntries)
        if ($orParts.Count -eq 0) { continue }

        $atoms = [System.Collections.Generic.List[Object]]::new()
        foreach ($alt in $orParts) {
            $field = ""
            $val   = $alt
            $colonIdx = $alt.IndexOf(':')
            if ($colonIdx -gt 0 -and $colonIdx -lt ($alt.Length - 1)) {
                $candField = $alt.Substring(0, $colonIdx).ToLowerInvariant()
                if ($knownFields.ContainsKey($candField)) {
                    $field = $candField
                    $val   = $alt.Substring($colonIdx + 1)
                }
            }
            if ($val.Length -eq 0) { continue }

            $wc = $null
            $hasWc = ($val.IndexOf('*') -ge 0 -or $val.IndexOf('?') -ge 0)
            if ($hasWc) {
                $safePat = "*" + $val.Replace('`', '``').Replace('[', '`[').Replace(']', '`]') + "*"
                try {
                    $wObj = [System.Management.Automation.WildcardPattern]::new($safePat, [System.Management.Automation.WildcardOptions]::IgnoreCase)
                    [void]$wObj.IsMatch("")
                    $wc = $wObj
                } catch {
                    $wc = $null
                }
            }
            $atoms.Add(@{
                Field   = $field
                Value   = $val
                Wc      = $wc
                HasWc   = $hasWc
            })
        }

        if ($atoms.Count -eq 0) { continue }
        if ($isNeg) {
            foreach ($a in $atoms) { $excludeTerms.Add($a) }
        } else {
            $includeGroups.Add($atoms)
        }
    }

    if ($includeGroups.Count -eq 0 -and $excludeTerms.Count -eq 0) { return $null }
    return @{
        Raw           = $raw
        IncludeGroups = $includeGroups
        ExcludeTerms  = $excludeTerms
    }
}

function Test-PSRPMFilterQuery {
    param(
        [hashtable]$ParsedQuery,
        [Object]$Item,
        [string]$Mode = "Process"
    )
    if ($null -eq $ParsedQuery -or $null -eq $Item) { return $true }

    $testVal = {
        param([string]$candidate, [hashtable]$atom, [bool]$exactNumeric)
        if ($null -eq $candidate) { $candidate = "" }
        if ($atom.Wc) { return $atom.Wc.IsMatch($candidate) }
        if ($exactNumeric) { return $candidate.Equals($atom.Value, [System.StringComparison]::OrdinalIgnoreCase) }
        return ($candidate.IndexOf($atom.Value, [System.StringComparison]::OrdinalIgnoreCase) -ge 0)
    }

    $matchAtom = {
        param([hashtable]$atom)
        $fld = $atom.Field
        switch ($Mode) {
            "Process" {
                switch ($fld) {
                    "user"    { return (& $testVal ([string]$Item.User) $atom $false) }
                    "pid"     { return (& $testVal ([string]$Item.PIDDisplay) $atom (-not $atom.HasWc)) }
                    "session" { return (& $testVal ([string]$Item.SessionId) $atom (-not $atom.HasWc)) }
                    "svc"     { return (& $testVal ([string]$Item.HostedServices) $atom $false) }
                    "cat"     { return (& $testVal ([string]$Item.Category) $atom $false) }
                    "name"    { return (& $testVal ([string]$Item.Name) $atom $false) }
                    "path"    { return (& $testVal ([string]$Item.Path) $atom $false) }
                    "cmd"     { return (& $testVal ([string]$Item.CommandLine) $atom $false) }
                    "status"  { return (& $testVal ([string]$Item.Status) $atom $false) }
                    default {
                        return (
                            (& $testVal ([string]$Item.Name) $atom $false) -or
                            (& $testVal ([string]$Item.PIDDisplay) $atom $false) -or
                            (& $testVal ([string]$Item.Description) $atom $false) -or
                            (& $testVal ([string]$Item.CompanyName) $atom $false) -or
                            (& $testVal ([string]$Item.FileVersion) $atom $false) -or
                            (& $testVal ([string]$Item.User) $atom $false) -or
                            (& $testVal ([string]$Item.Path) $atom $false) -or
                            (& $testVal ([string]$Item.CommandLine) $atom $false) -or
                            (& $testVal ([string]$Item.HostedServices) $atom $false)
                        )
                    }
                }
            }
            "Service" {
                switch ($fld) {
                    "name"   { return ((& $testVal ([string]$Item.Name) $atom $false) -or (& $testVal ([string]$Item.DisplayName) $atom $false)) }
                    "pid"    { return (& $testVal ([string]$Item.PIDFormatted) $atom (-not $atom.HasWc)) }
                    "status" { return (& $testVal ([string]$Item.Status) $atom $false) }
                    "start"  { return (& $testVal ([string]$Item.StartType) $atom $false) }
                    "user"   { return (& $testVal ([string]$Item.User) $atom $false) }
                    "svc"    { return ((& $testVal ([string]$Item.Name) $atom $false) -or (& $testVal ([string]$Item.Dependencies) $atom $false)) }
                    default {
                        return (
                            (& $testVal ([string]$Item.Name) $atom $false) -or
                            (& $testVal ([string]$Item.DisplayName) $atom $false) -or
                            (& $testVal ([string]$Item.PIDFormatted) $atom $false) -or
                            (& $testVal ([string]$Item.Status) $atom $false) -or
                            (& $testVal ([string]$Item.StartType) $atom $false) -or
                            (& $testVal ([string]$Item.User) $atom $false) -or
                            (& $testVal ([string]$Item.Dependencies) $atom $false)
                        )
                    }
                }
            }
            "Socket" {
                switch ($fld) {
                    "name"   { return (& $testVal ([string]$Item.ProcessName) $atom $false) }
                    "pid"    { return ((& $testVal ([string]$Item.PID) $atom (-not $atom.HasWc)) -or (& $testVal ([string]$Item.PIDDisplay) $atom (-not $atom.HasWc))) }
                    "proto"  { return (& $testVal ([string]$Item.Protocol) $atom $false) }
                    "state"  { return (& $testVal ([string]$Item.State) $atom $false) }
                    "local"  { return ((& $testVal ([string]$Item.LocalEndpoint) $atom $false) -or (& $testVal ([string]$Item.LocalAddress) $atom $false)) }
                    "remote" { return ((& $testVal ([string]$Item.RemoteEndpoint) $atom $false) -or (& $testVal ([string]$Item.RemoteAddress) $atom $false)) }
                    "user"   { return (& $testVal ([string]$Item.User) $atom $false) }
                    "svc"    { return ((& $testVal ([string]$Item.ModuleName) $atom $false) -or (& $testVal ([string]$Item.OwnerModule) $atom $false)) }
                    default {
                        return (
                            (& $testVal ([string]$Item.ProcessName) $atom $false) -or
                            (& $testVal ([string]$Item.PIDDisplay) $atom $false) -or
                            (& $testVal ([string]$Item.PID) $atom $false) -or
                            (& $testVal ([string]$Item.Protocol) $atom $false) -or
                            (& $testVal ([string]$Item.State) $atom $false) -or
                            (& $testVal ([string]$Item.LocalEndpoint) $atom $false) -or
                            (& $testVal ([string]$Item.RemoteEndpoint) $atom $false) -or
                            (& $testVal ([string]$Item.ModuleName) $atom $false) -or
                            (& $testVal ([string]$Item.OwnerModule) $atom $false) -or
                            (& $testVal ([string]$Item.User) $atom $false)
                        )
                    }
                }
            }
            default {
                switch ($fld) {
                    "name"   { return (& $testVal ([string]$Item.ProcessName) $atom $false) }
                    "pid"    { return (& $testVal ([string]$Item.PID) $atom (-not $atom.HasWc)) }
                    "user"   { return (& $testVal ([string]$Item.User) $atom $false) }
                    "cat"    { return (& $testVal ([string]$Item.Category) $atom $false) }
                    default {
                        return (
                            (& $testVal ([string]$Item.ProcessName) $atom $false) -or
                            (& $testVal ([string]$Item.PID) $atom $false) -or
                            (& $testVal ([string]$Item.Operation) $atom $false) -or
                            (& $testVal ([string]$Item.Detail) $atom $false) -or
                            (& $testVal ([string]$Item.Category) $atom $false) -or
                            (& $testVal ([string]$Item.User) $atom $false)
                        )
                    }
                }
            }
        }
    }

    foreach ($ex in $ParsedQuery.ExcludeTerms) {
        if (& $matchAtom $ex) { return $false }
    }
    foreach ($grp in $ParsedQuery.IncludeGroups) {
        $grpHit = $false
        foreach ($a in $grp) {
            if (& $matchAtom $a) {
                $grpHit = $true
                break
            }
        }
        if (-not $grpHit) { return $false }
    }
    return $true
}

function Start-PSRPMEngine {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [Parameter(Mandatory = $false)]
        [System.Management.Automation.Runspaces.PSSession]$PSSession,

        [Parameter(Mandatory = $true)]
        [System.Windows.Window]$Window,

        [AllowEmptyCollection()]
        [Parameter(Mandatory = $true)]
        [System.Collections.ObjectModel.ObservableCollection[Object]]$ProcessCollection,

        [AllowEmptyCollection()]
        [Parameter(Mandatory = $false)]
        [System.Collections.ObjectModel.ObservableCollection[Object]]$ServicesCollection,

        [Parameter(Mandatory = $true)]
        [Object]$SummaryViewModel,

        [Parameter(Mandatory = $true)]
        [ScriptBlock]$CollectorScript,

        [Parameter(Mandatory = $true)]
        [ScriptBlock]$InspectorScript,

        [Parameter(Mandatory = $true)]
        [ScriptBlock]$ActionScript,

        [Parameter(Mandatory = $false)]
        [int]$IntervalMs = 1000,

        [Parameter(Mandatory = $false)]
        [bool]$IsLocal = $false,

        [Parameter(Mandatory = $false)]
        [string]$TargetName = "localhost",

        [Parameter(Mandatory = $false)]
        [string]$InitialTabId = "tab_0",

        [AllowNull()]
        [Parameter(Mandatory = $false)]
        [System.Windows.Controls.TextBox]$LogConsole,

        [AllowNull()]
        [Parameter(Mandatory = $false)]
        [hashtable]$InitialConnectionConfig = $null,

        [AllowNull()]
        [Parameter(Mandatory = $false)]
        [Object[]]$DormantTargets = $null,

        [Parameter(Mandatory = $false)]
        [string]$InitialConnectionState = "",

        [Parameter(Mandatory = $false)]
        [string]$InitialConnectionError = ""
    )

    Add-Type -AssemblyName System.Drawing -ErrorAction SilentlyContinue
    Add-Type -AssemblyName System.Web.Extensions -ErrorAction SilentlyContinue

    $resolvedInitConnState = if (-not [string]::IsNullOrWhiteSpace($InitialConnectionState)) {
        $InitialConnectionState
    } elseif ($IsLocal) {
        "LocalMode"
    } else {
        "Connected"
    }
    $resolvedInitBadge = if ($IsLocal) {
        "LOCAL"
    } elseif ($InitialConnectionConfig -and [bool]$InitialConnectionConfig.UseSSL) {
        "WINRM-SSL"
    } else {
        "WINRM"
    }

    $stateContainer = [hashtable]::Synchronized(@{
        IntervalMs          = $IntervalMs
        IsPaused            = $false
        IsTreeMode          = $true
        ShowTreeLines       = $true
        IsCompactRows       = $false
        TreeGuidePixelsPerDip = 1.0
        IsTimelineColVisible  = $false
        TreeSortNewestFirst = $false
        IsDarkTheme         = $false
        CurrentTheme        = "Light"
        ThemePalette        = $null
        EnableCategoryHighlights = $true
        SortProperty        = "PID"
        SortDescending      = $false
        CpuSortDeadband     = 0.0
        DynamicSortCadenceTicks = 1
        FilterText          = ""
        CategoryFilter      = ""
        ForceFullSync       = $true
        FullSyncGen         = 1L
        TabNeedsResync      = [hashtable]::Synchronized(@{})
        ClearHostMaps       = $false
        ActiveTabId         = $InitialTabId
        PayloadTabId        = $InitialTabId
        Payload             = $null
        PollLatencyMs       = 0
        PayloadBytes        = 0
        IsActiveTabLocal    = [bool]$IsLocal
        ConnectionState     = $resolvedInitConnState
        TargetDisplayName   = $TargetName
        TransportBadge      = $resolvedInitBadge
        LastErr             = if ($InitialConnectionError) { $InitialConnectionError } else { $null }
        VerboseTelemetryLog = $true
        LogAutoScroll       = $true
        IsAppendingLog      = $false
        IsStopping          = $false
        EnableNetEtw        = $false
        NetEtwCap           = 0
        NetEtwEventsPerSec  = 0
        ResetNetBreaker     = $false
        OnNetEtwStateChanged  = $null
        OnTickProcessed       = $null
        OnSessionStateChanged = $null
        OnActiveTabStatusSync = $null
        HasBaseline          = $false
        BaselineSnapshots    = $null
        LastSampleUtcTicks  = 0L
        TelemetryAgeMs      = 0
        FreshnessState      = "Fresh"
        CommandQueue         = [System.Collections.Concurrent.ConcurrentQueue[hashtable]]::new()
        ResultQueue          = [System.Collections.Concurrent.ConcurrentQueue[hashtable]]::new()
        SessionStateEvents   = [System.Collections.Concurrent.ConcurrentQueue[hashtable]]::new()
        WakeEvent            = [System.Threading.AutoResetEvent]::new($false)
        IconWakeEvent        = [System.Threading.AutoResetEvent]::new($false)
    })

    # Create Coordinator Background Runspace
    $iss = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    $rs  = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace($iss)
    $rs.Open()

    $ps = [System.Management.Automation.PowerShell]::Create()
    $ps.Runspace = $rs

    $collectorText = $CollectorScript.ToString()
    $inspectorText = $InspectorScript.ToString()
    $actionText    = $ActionScript.ToString()

    [void]$ps.AddScript({
        param(
            $session,
            $stateContainer,
            $collectorCode,
            $inspectorCode,
            $actionCode,
            $isLocalMode,
            $initTabId,
            $initConnCfg,
            $dormantTargets,
            $initConnState,
            $initConnError
        )

        $newLocalBundle = {
            $m = New-Module -ScriptBlock {}
            return @{
                Module      = $m
                CollectorSb = $m.NewBoundScriptBlock([scriptblock]::Create($collectorCode))
                InspectorSb = $m.NewBoundScriptBlock([scriptblock]::Create($inspectorCode))
                ActionSb    = $m.NewBoundScriptBlock([scriptblock]::Create($actionCode))
            }
        }
        $inspectorSb = [scriptblock]::Create($inspectorCode)
        $actionSb    = [scriptblock]::Create($actionCode)

        $asyncWorkerLoopText = {
            param($jobQueue, $doneQueue, $wakeEv, $state, $inspCode, $actCode, $coordWakeEv)
            $wInspSb = [scriptblock]::Create($inspCode)
            $wActSb  = [scriptblock]::Create($actCode)
            while (-not $state.IsStopping) {
                $job = $null
                while (-not $state.IsStopping -and $jobQueue.TryDequeue([ref]$job)) {
                    $swJob = [System.Diagnostics.Stopwatch]::StartNew()
                    try {
                        $jType = [string]$job.CommandType
                        $payload = $null
                        if ($jType -eq "InspectPid") {
                            $payload = & $wInspSb ([int]$job.TargetPid) ([bool]$job.VerifySignature) ([string]$job.InspectMode)
                        } elseif ($jType -eq "FindHandles") {
                            $payload = & $wInspSb 0 $false "FindHandles" ([string]$job.Query)
                        } elseif ($jType -eq "ProcessAction") {
                            $expHType = if ($job.ContainsKey('ExpectedHandleType')) { [string]$job.ExpectedHandleType } else { "" }
                            $expOName = if ($job.ContainsKey('ExpectedObjectName')) { [string]$job.ExpectedObjectName } else { "" }
                            $payload = & $wActSb ([string]$job.Action) ([int]$job.TargetPid) ([string]$job.ExpectedName) ([string]$job.ServiceName) ([string]$job.Priority) ([string]$job.HandleId) ([string]$job.DumpType) ([long]$job.ExpectedCreateTime) $expHType $expOName
                        } elseif ($jType -eq "BatchProcessAction") {
                            $resItems = [System.Collections.Generic.List[string]]::new()
                            $pids  = $job.TargetPids
                            $names = $job.TargetNames
                            $times = $job.TargetTimes
                            for ($ti = 0; $ti -lt $pids.Count; $ti++) {
                                $oneJson = & $wActSb ([string]$job.Action) ([int]$pids[$ti]) ([string]$names[$ti]) "" ([string]$job.Priority) "" ([string]$job.DumpType) ([long]$times[$ti])
                                if (-not [string]::IsNullOrWhiteSpace($oneJson)) {
                                    [void]$resItems.Add([string]$oneJson)
                                }
                            }
                            $payload = "[" + ($resItems -join ",") + "]"
                        }
                        $swJob.Stop()
                        $job['Success']     = $true
                        $job['PayloadJson'] = [string]$payload
                        $job['ElapsedMs']   = $swJob.ElapsedMilliseconds
                        $doneQueue.Enqueue($job)
                    } catch {
                        $swJob.Stop()
                        $job['Success']   = $false
                        $job['Error']     = $_.Exception.Message
                        $job['ElapsedMs'] = $swJob.ElapsedMilliseconds
                        $doneQueue.Enqueue($job)
                    }
                    if ($coordWakeEv) {
                        try { [void]$coordWakeEv.Set() } catch {}
                    }
                }
                if (-not $state.IsStopping) {
                    [void]$wakeEv.WaitOne(200)
                }
            }
        }.ToString()

        $script:CoordLocalWorker = $null
        $ensureLocalWorker = {
            if ($null -eq $script:CoordLocalWorker) {
                $wIss   = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
                $wRs    = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace($wIss)
                $wRs.Open()
                $wPs    = [System.Management.Automation.PowerShell]::Create()
                $wPs.Runspace = $wRs
                $wJobQ  = [System.Collections.Concurrent.ConcurrentQueue[hashtable]]::new()
                $wDoneQ = [System.Collections.Concurrent.ConcurrentQueue[hashtable]]::new()
                $wWake  = [System.Threading.AutoResetEvent]::new($false)
                $wState = [hashtable]::Synchronized(@{ IsStopping = $false })
                [void]$wPs.AddScript($asyncWorkerLoopText).AddArgument($wJobQ).AddArgument($wDoneQ).AddArgument($wWake).AddArgument($wState).AddArgument($inspectorCode).AddArgument($actionCode).AddArgument($stateContainer.WakeEvent)
                $wHnd = $wPs.BeginInvoke()
                $script:CoordLocalWorker = @{
                    Runspace  = $wRs
                    PowerShell = $wPs
                    Handle    = $wHnd
                    JobQueue  = $wJobQ
                    DoneQueue = $wDoneQ
                    WakeEvent = $wWake
                    State     = $wState
                }
            }
            return $script:CoordLocalWorker
        }

        $stopRemoteWorker = {
            param($sessObj)
            if (-not $sessObj -or $sessObj.IsLocal -or -not $sessObj.WorkerInitialized) { return }
            if ($sessObj.Session -and $sessObj.Session.State -eq 'Opened') {
                try {
                    Invoke-Command -Session $sessObj.Session -ScriptBlock {
                        if ($script:PSRPMAsyncWorker) {
                            try { $script:PSRPMAsyncWorker.State.IsStopping = $true } catch {}
                            try { [void]$script:PSRPMAsyncWorker.WakeEvent.Set() } catch {}
                            try { $script:PSRPMAsyncWorker.PowerShell.Dispose() } catch {}
                            try { $script:PSRPMAsyncWorker.Runspace.Close(); $script:PSRPMAsyncWorker.Runspace.Dispose() } catch {}
                            try { $script:PSRPMAsyncWorker.WakeEvent.Dispose() } catch {}
                            $script:PSRPMAsyncWorker = $null
                        }
                    } -ErrorAction SilentlyContinue
                } catch {}
            }
            $sessObj.WorkerInitialized = $false
        }

        $failSessionPendingJobs = {
            param($sessObj, [string]$reason)
            if (-not $sessObj -or -not $sessObj.PendingJobs -or $sessObj.PendingJobs.Count -eq 0) { return }
            $pKeys = @($sessObj.PendingJobs.Keys)
            foreach ($rk in $pKeys) {
                $pj = $sessObj.PendingJobs[$rk]
                [void]$sessObj.PendingJobs.Remove($rk)
                $pj['Success'] = $false
                $pj['Error']   = $reason
                $stateContainer.ResultQueue.Enqueue($pj)
            }
        }

        $submitAsyncJob = {
            param($sessObj, [hashtable]$jobDesc, [string]$jobTabId = "")
            $effTabId = if (-not [string]::IsNullOrWhiteSpace($jobTabId)) { $jobTabId } elseif ($jobDesc.ContainsKey('TabId') -and -not [string]::IsNullOrWhiteSpace([string]$jobDesc.TabId)) { [string]$jobDesc.TabId } else { $activeTabId }
            $jobDesc['TabId'] = $effTabId
            if ($sessObj) {
                $sessObj.PendingJobs[$jobDesc.RequestId] = $jobDesc
            }
            $useLoc = if ($sessObj) { [bool]$sessObj.IsLocal } else { $isLocalMode }
            if ($useLoc) {
                $lw = &$ensureLocalWorker
                $lw.JobQueue.Enqueue($jobDesc)
                [void]$lw.WakeEvent.Set()
            } else {
                $uSess = if ($sessObj) { $sessObj.Session } else { $session }
                if (-not $uSess -or $uSess.State -ne 'Opened') {
                    if ($sessObj) { [void]$sessObj.PendingJobs.Remove($jobDesc.RequestId) }
                    throw "WinRM session is not open for async job submission."
                }
                if ($sessObj -and -not $sessObj.WorkerInitialized) {
                    Invoke-Command -Session $uSess -ScriptBlock {
                        param($loopCode, $iCode, $aCode)
                        if (-not $script:PSRPMAsyncWorker) {
                            $wIss   = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
                            $wRs    = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace($wIss)
                            $wRs.Open()
                            $wPs    = [System.Management.Automation.PowerShell]::Create()
                            $wPs.Runspace = $wRs
                            $wJobQ  = [System.Collections.Concurrent.ConcurrentQueue[hashtable]]::new()
                            $wDoneQ = [System.Collections.Concurrent.ConcurrentQueue[hashtable]]::new()
                            $wWake  = [System.Threading.AutoResetEvent]::new($false)
                            $wState = [hashtable]::Synchronized(@{ IsStopping = $false })
                            [void]$wPs.AddScript($loopCode).AddArgument($wJobQ).AddArgument($wDoneQ).AddArgument($wWake).AddArgument($wState).AddArgument($iCode).AddArgument($aCode).AddArgument($null)
                            $wHnd = $wPs.BeginInvoke()
                            $script:PSRPMAsyncWorker = @{
                                Runspace   = $wRs
                                PowerShell = $wPs
                                Handle     = $wHnd
                                JobQueue   = $wJobQ
                                DoneQueue  = $wDoneQ
                                WakeEvent  = $wWake
                                State      = $wState
                            }
                        }
                    } -ArgumentList @($asyncWorkerLoopText, $inspectorCode, $actionCode) -ErrorAction Stop
                    $sessObj.WorkerInitialized = $true
                }
                $enqOk = Invoke-Command -Session $uSess -ScriptBlock {
                    param($j)
                    if ($script:PSRPMAsyncWorker) {
                        $script:PSRPMAsyncWorker.JobQueue.Enqueue($j)
                        [void]$script:PSRPMAsyncWorker.WakeEvent.Set()
                        $true
                    } else {
                        $false
                    }
                } -ArgumentList @($jobDesc) -ErrorAction Stop
                if (-not $enqOk) {
                    if ($sessObj) { $sessObj.WorkerInitialized = $false }
                    throw "Target async worker was not initialized on remote host."
                }
            }
        }

        $harvestAsyncJobs = {
            if ($script:CoordLocalWorker) {
                $dJob = $null
                while ($script:CoordLocalWorker.DoneQueue.TryDequeue([ref]$dJob)) {
                    $jTab = [string]$dJob.TabId
                    $rId  = [string]$dJob.RequestId
                    if ($sessions.ContainsKey($jTab) -and $sessions[$jTab].PendingJobs.ContainsKey($rId)) {
                        [void]$sessions[$jTab].PendingJobs.Remove($rId)
                        $stateContainer.ResultQueue.Enqueue($dJob)
                    }
                }
            }
            foreach ($sItem in $sessions.Values) {
                if (-not $sItem.IsLocal -and $sItem.PendingJobs.Count -gt 0 -and $sItem.Session -and $sItem.Session.State -eq 'Opened') {
                    try {
                        $remDone = Invoke-Command -Session $sItem.Session -ScriptBlock {
                            $list = [System.Collections.Generic.List[hashtable]]::new()
                            if ($script:PSRPMAsyncWorker) {
                                $it = $null
                                while ($script:PSRPMAsyncWorker.DoneQueue.TryDequeue([ref]$it)) {
                                    $list.Add($it)
                                }
                            }
                            return ,$list
                        } -ErrorAction Stop
                        if ($remDone) {
                            foreach ($rd in $remDone) {
                                if ($null -ne $rd -and $rd.ContainsKey('RequestId')) {
                                    $rId = [string]$rd['RequestId']
                                    if ($sItem.PendingJobs.ContainsKey($rId)) {
                                        [void]$sItem.PendingJobs.Remove($rId)
                                        $stateContainer.ResultQueue.Enqueue($rd)
                                    }
                                }
                            }
                        }
                    } catch {}
                }
            }
        }

        # Multi-Host Session Dictionary (TabId -> @{ Session, IsLocal, Target, Badge, CollectorSb, ... })
        $sessions = @{}
        $initBadge = if ($isLocalMode) { "LOCAL" } elseif ($initConnCfg -and [bool]$initConnCfg.UseSSL) { "WINRM-SSL" } else { "WINRM" }
        $initComp  = if ($isLocalMode) {
            "$env:COMPUTERNAME"
        } elseif ($initConnCfg -and $initConnCfg.ComputerName) {
            [string]$initConnCfg.ComputerName
        } elseif ($session) {
            $session.ComputerName
        } else {
            $stateContainer.TargetDisplayName
        }
        $effInitConnState = if (-not [string]::IsNullOrWhiteSpace($initConnState)) {
            [string]$initConnState
        } elseif ($isLocalMode) {
            "LocalMode"
        } else {
            "Connected"
        }
        $initLocalBundle = if ($isLocalMode) { &$newLocalBundle } else { $null }
        $sessions[$initTabId] = @{
            Session              = $session
            IsLocal              = $isLocalMode
            Target               = $stateContainer.TargetDisplayName
            Badge                = $initBadge
            CollectorSb          = if ($initLocalBundle) { $initLocalBundle.CollectorSb } else { $null }
            InspectorSb          = if ($initLocalBundle) { $initLocalBundle.InspectorSb } else { $null }
            ActionSb             = if ($initLocalBundle) { $initLocalBundle.ActionSb }    else { $null }
            CollectorInitialized = $false
            InspectorInitialized = $false
            ActionInitialized    = $false
            WorkerInitialized    = $false
            PendingJobs          = @{}
            ConnectionConfig     = @{
                ComputerName = $initComp
                IsLocal      = $isLocalMode
                Credential   = if ($initConnCfg) { $initConnCfg.Credential } else { $null }
                Port         = if ($initConnCfg) { [int]$initConnCfg.Port } else { 0 }
                UseSSL       = if ($initConnCfg) { [bool]$initConnCfg.UseSSL } else { ($initBadge -eq "WINRM-SSL") }
            }
            ConnState           = $effInitConnState
            ConsecutiveFailures = 0
            ReconnectAttempts   = 0
            NextReconnectTicks  = 0L
            BackoffSec          = 1
            NetEtwStarted       = $false
            LastConnectError    = if ($initConnError) { [string]$initConnError } else { $null }
        }
        $activeTabId = $initTabId

        if ($dormantTargets) {
            foreach ($dt in $dormantTargets) {
                if ($null -eq $dt -or -not $dt.TabId) { continue }
                $dtId    = [string]$dt.TabId
                $dtLocal = [bool]$dt.IsLocal
                $dtSsl   = [bool]$dt.UseSSL
                $dtBadge = if ($dtLocal) { "LOCAL" } elseif ($dtSsl) { "WINRM-SSL" } else { "WINRM" }
                $dtComp  = [string]$dt.ComputerName
                $dtTgt   = if ($dt.Target) { [string]$dt.Target } else { $dtComp }
                $sessions[$dtId] = @{
                    Session              = $null
                    IsLocal              = $dtLocal
                    Target               = $dtTgt
                    Badge                = $dtBadge
                    CollectorSb          = $null
                    CollectorInitialized = $false
                    InspectorInitialized = $false
                    ActionInitialized    = $false
                    WorkerInitialized    = $false
                    PendingJobs          = @{}
                    ConnectionConfig     = @{
                        ComputerName = $dtComp
                        IsLocal      = $dtLocal
                        Credential   = $dt.Credential
                        Port         = [int]$dt.Port
                        UseSSL       = $dtSsl
                    }
                    ConnState           = "NotConnected"
                    ConsecutiveFailures = 0
                    ReconnectAttempts   = 0
                    NextReconnectTicks  = 0L
                    BackoffSec          = 1
                    NetEtwStarted       = $false
                    LastConnectError    = $null
                }
            }
        }

        $pendingConnects = @{}
        $pendingDialogConnects = @{}
        $drainingConnects = [System.Collections.Generic.List[hashtable]]::new()
        $disposeSessionOwner = {
            param($sessObj)
            if (-not $sessObj) { return }
            if ($sessObj.ContainsKey('OwnerRunspace') -and $null -ne $sessObj.OwnerRunspace) {
                $oRs = $sessObj.OwnerRunspace
                $sessObj.OwnerRunspace = $null
                try { $oRs.Close() } catch {}
                try { $oRs.Dispose() } catch {}
            }
        }
        $emitSessionState = {
            param([string]$tId, [string]$cState, [string]$tName, [string]$msg, [string]$errText)
            if ($stateContainer -and $stateContainer.SessionStateEvents) {
                $stateContainer.SessionStateEvents.Enqueue(@{
                    TabId     = $tId
                    ConnState = $cState
                    Target    = $tName
                    Message   = $msg
                    Error     = $errText
                })
            }
        }

        $asyncConnectScriptText = {
            param($comp, $cred, $port, $useSsl, $wakeEv)
            $out = @{ Success = $false; Session = $null; Error = "" }
            try {
                $so = New-PSSessionOption -OpenTimeout 10000 -OperationTimeout 30000 -CancelTimeout 5000 -NoMachineProfile
                $sParams = @{
                    ComputerName  = $comp
                    SessionOption = $so
                    ErrorAction   = 'Stop'
                }
                if ($cred) { $sParams['Credential'] = $cred }
                if ($port -gt 0) { $sParams['Port'] = $port }
                if ($useSsl) { $sParams['UseSSL'] = $true }
                $s = New-PSSession @sParams
                $out.Success = $true
                $out.Session = $s
            } catch {
                $out.Error = $_.Exception.Message
            } finally {
                if ($wakeEv) {
                    try { [void]$wakeEv.Set() } catch {}
                }
            }
            return $out
        }.ToString()

        $cancelTabConnect = {
            param([string]$tId)
            if (-not $tId -or -not $pendingConnects.ContainsKey($tId)) { return }
            $pc = $pendingConnects[$tId]
            if ($pc) {
                $pc.Cancelled = $true
                try {
                    if ($pc.PowerShell) { [void]$pc.PowerShell.BeginStop($null, $null) }
                } catch {}
            }
        }

        $startTabConnectAsync = {
            param([string]$tId, [hashtable]$sessObj, [bool]$isAutoReconnect = $false)
            if (-not $tId -or -not $sessObj) { return }
            if ($sessObj.IsLocal) {
                if (-not $sessObj.CollectorSb) {
                    $bLoc = &$newLocalBundle
                    $sessObj.CollectorSb = $bLoc.CollectorSb
                    $sessObj.InspectorSb = $bLoc.InspectorSb
                    $sessObj.ActionSb    = $bLoc.ActionSb
                }
                $sessObj.ConnState = "LocalMode"
                $sessObj.LastConnectError = $null
                if ($activeTabId -eq $tId) {
                    $stateContainer.ConnectionState = "LocalMode"
                    $stateContainer.LastErr = $null
                    &$setFullSync $true
                }
                &$emitSessionState $tId "LocalMode" $sessObj.Target "Initialized local telemetry for '$($sessObj.Target)'." ""
                return
            }
            if ($pendingConnects.ContainsKey($tId)) {
                $existingPc = $pendingConnects[$tId]
                if ($existingPc -and -not $existingPc.Cancelled) { return }
                if ($existingPc) { [void]$drainingConnects.Add($existingPc) }
                $pendingConnects.Remove($tId)
            }
            $cfg = $sessObj.ConnectionConfig
            if (-not $cfg -or [string]::IsNullOrWhiteSpace($cfg.ComputerName)) {
                $sessObj.ConnState = "Disconnected"
                $sessObj.LastConnectError = "Missing target computer name."
                if ($activeTabId -eq $tId) {
                    $stateContainer.ConnectionState = "Disconnected"
                    $stateContainer.LastErr = $sessObj.LastConnectError
                }
                &$emitSessionState $tId "Disconnected" $sessObj.Target "" $sessObj.LastConnectError
                return
            }

            if ($isAutoReconnect) {
                $sessObj.ConnState = "Reconnecting"
                if ($activeTabId -eq $tId) {
                    $stateContainer.ConnectionState = "Reconnecting"
                }
            } else {
                $sessObj.ConnState = "Connecting"
                $sessObj.LastConnectError = $null
                $sessObj.ConsecutiveFailures = 0
                $sessObj.ReconnectAttempts = 0
                $sessObj.BackoffSec = 1
                if ($activeTabId -eq $tId) {
                    $stateContainer.ConnectionState = "Connecting"
                    $stateContainer.LastErr = $null
                }
                &$emitSessionState $tId "Connecting" $sessObj.Target "Connecting to '$($sessObj.Target)' via WinRM..." ""
            }

            $cIss = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
            $cRs  = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace($cIss)
            $cRs.Open()
            $cPs  = [System.Management.Automation.PowerShell]::Create()
            $cPs.Runspace = $cRs
            [void]$cPs.AddScript($asyncConnectScriptText).AddArgument([string]$cfg.ComputerName).AddArgument($cfg.Credential).AddArgument([int]$cfg.Port).AddArgument([bool]$cfg.UseSSL).AddArgument($stateContainer.WakeEvent)
            $cHnd = $cPs.BeginInvoke()

            $pendingConnects[$tId] = @{
                TabId           = $tId
                Runspace        = $cRs
                PowerShell      = $cPs
                Handle          = $cHnd
                Cancelled       = $false
                IsAutoReconnect = $isAutoReconnect
                Stopwatch       = [System.Diagnostics.Stopwatch]::StartNew()
            }
        }

        $startDialogConnectAsync = {
            param(
                [string]$cmdType,
                [string]$reqId,
                [string]$targetTabId,
                [string]$comp,
                $cred,
                [int]$port,
                [bool]$useSsl,
                $cancelToken
            )
            $cIss = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
            $cRs  = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace($cIss)
            $cRs.Open()
            $cPs  = [System.Management.Automation.PowerShell]::Create()
            $cPs.Runspace = $cRs
            [void]$cPs.AddScript($asyncConnectScriptText).AddArgument($comp).AddArgument($cred).AddArgument($port).AddArgument($useSsl).AddArgument($stateContainer.WakeEvent)
            $cHnd = $cPs.BeginInvoke()

            $pendingDialogConnects[$reqId] = @{
                CommandType  = $cmdType
                RequestId    = $reqId
                TargetTabId  = $targetTabId
                ComputerName = $comp
                Credential   = $cred
                Port         = $port
                UseSSL       = $useSsl
                CancelToken  = $cancelToken
                Runspace     = $cRs
                PowerShell   = $cPs
                Handle       = $cHnd
                Cancelled    = $false
                StopIssued   = $false
                Stopwatch    = [System.Diagnostics.Stopwatch]::StartNew()
            }
        }

        $harvestPendingConnects = {
            if ($pendingDialogConnects.Count -gt 0) {
                $dcKeys = @($pendingDialogConnects.Keys)
                foreach ($dcReqId in $dcKeys) {
                    $dc = $pendingDialogConnects[$dcReqId]
                    if (-not $dc) { $pendingDialogConnects.Remove($dcReqId); continue }
                    $isTokCancelled = ($dc.CancelToken -and [bool]$dc.CancelToken.Cancelled)
                    if (($dc.Cancelled -or $isTokCancelled) -and -not $dc.StopIssued) {
                        $dc.Cancelled  = $true
                        $dc.StopIssued = $true
                        try {
                            if ($dc.PowerShell) { [void]$dc.PowerShell.BeginStop($null, $null) }
                        } catch {}
                    }
                    if (-not $dc.Handle -or -not $dc.Handle.IsCompleted) { continue }
                    $pendingDialogConnects.Remove($dcReqId)
                    try { if ($dc.Stopwatch) { $dc.Stopwatch.Stop() } } catch {}
                    $dcElapsedMs = if ($dc.Stopwatch) { [int]$dc.Stopwatch.ElapsedMilliseconds } else { 0 }

                    $dcResObj = $null
                    $dcInvErr = $null
                    try {
                        $dcOutColl = $dc.PowerShell.EndInvoke($dc.Handle)
                        if ($dcOutColl -and $dcOutColl.Count -gt 0) {
                            $dcResObj = $dcOutColl[0]
                        }
                    } catch {
                        $dcInvErr = $_.Exception.Message
                    }
                    $dcRs = $dc.Runspace
                    $dcAdoptRs = $false
                    try { if ($dc.PowerShell) { $dc.PowerShell.Dispose() } } catch {}

                    $wasCancelled = [bool]$dc.Cancelled -or ($dc.CancelToken -and [bool]$dc.CancelToken.Cancelled)
                    if ($wasCancelled) {
                        if ($dcResObj -and $dcResObj.Session) {
                            try { Remove-PSSession -Session $dcResObj.Session -ErrorAction SilentlyContinue } catch {}
                        }
                        try { if ($dcRs) { $dcRs.Close(); $dcRs.Dispose() } } catch {}
                        continue
                    }

                    if ($dcResObj -and [bool]$dcResObj.Success -and $dcResObj.Session -and $dcResObj.Session.State -eq 'Opened') {
                        $dcBadge = if ([bool]$dc.UseSSL) { "WINRM-SSL" } else { "WINRM" }
                        $dcComp  = [string]$dc.ComputerName
                        $dcTabId = [string]$dc.TargetTabId

                        if ($dc.CommandType -eq "SwitchTarget") {
                            if (-not $sessions.ContainsKey($dcTabId)) {
                                if ($sessions.ContainsKey($activeTabId)) {
                                    $dcTabId = $activeTabId
                                } else {
                                    try { Remove-PSSession -Session $dcResObj.Session -ErrorAction SilentlyContinue } catch {}
                                    try { if ($dcRs) { $dcRs.Close(); $dcRs.Dispose() } } catch {}
                                    $stateContainer.ResultQueue.Enqueue(@{
                                        RequestId   = $dc.RequestId
                                        CommandType = "SwitchTarget"
                                        Success     = $false
                                        Error       = "Target host tab was closed before connection completed."
                                    })
                                    continue
                                }
                            }

                            # Make-before-break: new WinRM session is verified open, now safely tear down old session
                            &$cancelTabConnect $dcTabId
                            $oldSessObj = $sessions[$dcTabId]
                            if ($oldSessObj) {
                                &$failSessionPendingJobs $oldSessObj "Target switched."
                                &$stopRemoteWorker $oldSessObj
                                &$stopSessionNetEtw $oldSessObj
                                &$disposeLocalSession $oldSessObj
                                if ($oldSessObj.Session) {
                                    Remove-PSSession -Session $oldSessObj.Session -ErrorAction SilentlyContinue
                                }
                                &$disposeSessionOwner $oldSessObj
                            }

                            $sessions[$dcTabId] = @{
                                Session              = $dcResObj.Session
                                OwnerRunspace        = $dcRs
                                IsLocal              = $false
                                Target               = $dcComp
                                Badge                = $dcBadge
                                CollectorSb          = $null
                                CollectorInitialized = $false
                                InspectorInitialized = $false
                                ActionInitialized    = $false
                                WorkerInitialized    = $false
                                PendingJobs          = @{}
                                ConnectionConfig     = @{
                                    ComputerName = $dcComp
                                    IsLocal      = $false
                                    Credential   = $dc.Credential
                                    Port         = [int]$dc.Port
                                    UseSSL       = [bool]$dc.UseSSL
                                }
                                ConnState           = "Connected"
                                ConsecutiveFailures = 0
                                ReconnectAttempts   = 0
                                NextReconnectTicks  = 0L
                                BackoffSec          = 1
                                NetEtwStarted       = $false
                                LastConnectError    = $null
                            }

                            if ($activeTabId -eq $dcTabId) {
                                $stateContainer.IsActiveTabLocal  = $false
                                $stateContainer.ConnectionState   = "Connected"
                                $stateContainer.TargetDisplayName = $dcComp
                                $stateContainer.TransportBadge    = $dcBadge
                                $stateContainer.LastErr           = $null
                                $stateContainer.EnableNetEtw      = $false
                                $stateContainer.ClearHostMaps     = $true
                                if ($stateContainer.ContainsKey('TabNeedsResync') -and $null -ne $stateContainer.TabNeedsResync) {
                                    [void]$stateContainer.TabNeedsResync.Remove($dcTabId)
                                }
                                &$setFullSync $true
                                $nextScheduledUtcTicks = [DateTime]::UtcNow.Ticks
                            } elseif ($stateContainer.ContainsKey('TabNeedsResync') -and $null -ne $stateContainer.TabNeedsResync) {
                                $stateContainer.TabNeedsResync[$dcTabId] = $true
                            }

                            $dcAdoptRs = $true
                            $stateContainer.ResultQueue.Enqueue(@{
                                RequestId   = $dc.RequestId
                                CommandType = "SwitchTarget"
                                Success     = $true
                                Message     = "Connected to $dcComp ($dcBadge) in ${dcElapsedMs}ms."
                            })
                        } elseif ($dc.CommandType -eq "AddTabSession") {
                            $sessions[$dcTabId] = @{
                                Session              = $dcResObj.Session
                                OwnerRunspace        = $dcRs
                                IsLocal              = $false
                                Target               = $dcComp
                                Badge                = $dcBadge
                                CollectorSb          = $null
                                CollectorInitialized = $false
                                InspectorInitialized = $false
                                ActionInitialized    = $false
                                WorkerInitialized    = $false
                                PendingJobs          = @{}
                                ConnectionConfig     = @{
                                    ComputerName = $dcComp
                                    IsLocal      = $false
                                    Credential   = $dc.Credential
                                    Port         = [int]$dc.Port
                                    UseSSL       = [bool]$dc.UseSSL
                                }
                                ConnState           = "Connected"
                                ConsecutiveFailures = 0
                                ReconnectAttempts   = 0
                                NextReconnectTicks  = 0L
                                BackoffSec          = 1
                                NetEtwStarted       = $false
                                LastConnectError    = $null
                            }

                            if ($sessions.ContainsKey($activeTabId) -and $activeTabId -ne $dcTabId) {
                                &$stopSessionNetEtw $sessions[$activeTabId]
                            }
                            $activeTabId = $dcTabId
                            $stateContainer.ActiveTabId       = $dcTabId
                            $stateContainer.IsActiveTabLocal  = $false
                            $stateContainer.TargetDisplayName = $dcComp
                            $stateContainer.TransportBadge    = $dcBadge
                            $stateContainer.ConnectionState   = "Connected"
                            $stateContainer.LastErr           = $null
                            $stateContainer.EnableNetEtw      = $false
                            &$setFullSync $true
                            $nextScheduledUtcTicks = [DateTime]::UtcNow.Ticks

                            $dcAdoptRs = $true
                            $stateContainer.ResultQueue.Enqueue(@{
                                RequestId   = $dc.RequestId
                                CommandType = "AddTabSession"
                                Success     = $true
                                TabId       = $dcTabId
                                Target      = $dcComp
                                Transport   = $dcBadge
                                IsLocal     = $false
                                ConnState   = "Connected"
                                ElapsedMs   = $dcElapsedMs
                            })
                        }
                        if (-not $dcAdoptRs) {
                            try { Remove-PSSession -Session $dcResObj.Session -ErrorAction SilentlyContinue } catch {}
                            try { if ($dcRs) { $dcRs.Close(); $dcRs.Dispose() } } catch {}
                        }
                    } else {
                        if ($dcResObj -and $dcResObj.Session) {
                            try { Remove-PSSession -Session $dcResObj.Session -ErrorAction SilentlyContinue } catch {}
                        }
                        try { if ($dcRs) { $dcRs.Close(); $dcRs.Dispose() } } catch {}
                        $dcErrMsg = if ($dcResObj -and -not [string]::IsNullOrWhiteSpace($dcResObj.Error)) {
                            [string]$dcResObj.Error
                        } elseif ($dcInvErr) {
                            [string]$dcInvErr
                        } else {
                            "WinRM connection failed."
                        }
                        # Active session was never disconnected; report failure cleanly to dialog
                        $stateContainer.ResultQueue.Enqueue(@{
                            RequestId   = $dc.RequestId
                            CommandType = $dc.CommandType
                            Success     = $false
                            Error       = $dcErrMsg
                        })
                    }
                }
            }

            if ($drainingConnects.Count -gt 0) {
                for ($di = $drainingConnects.Count - 1; $di -ge 0; $di--) {
                    $dr = $drainingConnects[$di]
                    if (-not $dr) { $drainingConnects.RemoveAt($di); continue }
                    if ($dr.Handle -and -not $dr.Handle.IsCompleted) { continue }
                    $drainingConnects.RemoveAt($di)
                    $drResObj = $null
                    try {
                        if ($dr.PowerShell -and $dr.Handle) {
                            $drOutColl = $dr.PowerShell.EndInvoke($dr.Handle)
                            if ($drOutColl -and $drOutColl.Count -gt 0) {
                                $drResObj = $drOutColl[0]
                            }
                        }
                    } catch {}
                    $drRs = $dr.Runspace
                    try { if ($dr.PowerShell) { $dr.PowerShell.Dispose() } } catch {}
                    if ($drResObj -and $drResObj.Session) {
                        try { Remove-PSSession -Session $drResObj.Session -ErrorAction SilentlyContinue } catch {}
                    }
                    try { if ($drRs) { $drRs.Close(); $drRs.Dispose() } } catch {}
                }
            }

            if ($pendingConnects.Count -eq 0) { return }
            $pcKeys = @($pendingConnects.Keys)
            foreach ($tId in $pcKeys) {
                $pc = $pendingConnects[$tId]
                if (-not $pc -or -not $pc.Handle -or -not $pc.Handle.IsCompleted) { continue }
                $pendingConnects.Remove($tId)
                try { if ($pc.Stopwatch) { $pc.Stopwatch.Stop() } } catch {}
                $elapsedMs = if ($pc.Stopwatch) { [int]$pc.Stopwatch.ElapsedMilliseconds } else { 0 }

                $resObj = $null
                $invErr = $null
                try {
                    $outColl = $pc.PowerShell.EndInvoke($pc.Handle)
                    if ($outColl -and $outColl.Count -gt 0) {
                        $resObj = $outColl[0]
                    }
                } catch {
                    $invErr = $_.Exception.Message
                }
                $pcRs = $pc.Runspace
                try { if ($pc.PowerShell) { $pc.PowerShell.Dispose() } } catch {}

                if ($pc.Cancelled -or (-not $sessions.ContainsKey($tId))) {
                    if ($resObj -and $resObj.Session) {
                        try { Remove-PSSession -Session $resObj.Session -ErrorAction SilentlyContinue } catch {}
                    }
                    try { if ($pcRs) { $pcRs.Close(); $pcRs.Dispose() } } catch {}
                    continue
                }

                $sObj = $sessions[$tId]
                if ($resObj -and [bool]$resObj.Success -and $resObj.Session -and $resObj.Session.State -eq 'Opened') {
                    if ($sObj.Session) {
                        try { Remove-PSSession -Session $sObj.Session -ErrorAction SilentlyContinue } catch {}
                    }
                    &$disposeSessionOwner $sObj
                    $sObj.Session              = $resObj.Session
                    $sObj.OwnerRunspace        = $pcRs
                    $sObj.CollectorInitialized = $false
                    $sObj.InspectorInitialized = $false
                    $sObj.ActionInitialized    = $false
                    $sObj.WorkerInitialized    = $false
                    $sObj.ConnState            = "Connected"
                    $sObj.ConsecutiveFailures  = 0
                    $sObj.ReconnectAttempts    = 0
                    $sObj.BackoffSec           = 1
                    $sObj.LastConnectError     = $null
                    if ($activeTabId -eq $tId) {
                        $stateContainer.ConnectionState = "Connected"
                        $stateContainer.LastErr         = $null
                        &$setFullSync $true
                        $nextScheduledUtcTicks = [DateTime]::UtcNow.Ticks
                    } else {
                        if ($stateContainer.ContainsKey('TabNeedsResync') -and $null -ne $stateContainer.TabNeedsResync) {
                            $stateContainer.TabNeedsResync[$tId] = $true
                        }
                    }
                    &$emitSessionState $tId "Connected" $sObj.Target "Connected to '$($sObj.Target)' ($($sObj.Badge)) in ${elapsedMs}ms." ""
                } else {
                    if ($resObj -and $resObj.Session) {
                        try { Remove-PSSession -Session $resObj.Session -ErrorAction SilentlyContinue } catch {}
                    }
                    try { if ($pcRs) { $pcRs.Close(); $pcRs.Dispose() } } catch {}
                    $errMsg = if ($resObj -and -not [string]::IsNullOrWhiteSpace($resObj.Error)) {
                        [string]$resObj.Error
                    } elseif ($invErr) {
                        [string]$invErr
                    } else {
                        "WinRM connection failed."
                    }
                    if ($sObj.Session) {
                        try { Remove-PSSession -Session $sObj.Session -ErrorAction SilentlyContinue } catch {}
                    }
                    &$disposeSessionOwner $sObj
                    $sObj.Session = $null
                    if ([bool]$pc.IsAutoReconnect -and $sObj.ReconnectAttempts -lt 10) {
                        $sObj.ReconnectAttempts++
                        $attNow = [int]$sObj.ReconnectAttempts
                        $nextB = [Math]::Min(15, [int][Math]::Pow(2, [Math]::Min(4, $attNow - 1)))
                        $sObj.BackoffSec         = $nextB
                        $sObj.NextReconnectTicks = [DateTime]::UtcNow.Ticks + ($nextB * 10000000L)
                        $sObj.ConnState          = "Reconnecting"
                        $retryMsg                = "WinRM reconnect attempt $($attNow - 1)/10 failed ($errMsg). Retrying in ${nextB}s..."
                        $sObj.LastConnectError   = $retryMsg
                        if ($activeTabId -eq $tId) {
                            $stateContainer.ConnectionState = "Reconnecting"
                            $stateContainer.LastErr         = $retryMsg
                        }
                    } else {
                        $sObj.ConnState        = "Disconnected"
                        $sObj.LastConnectError = $errMsg
                        if ($activeTabId -eq $tId) {
                            $stateContainer.ConnectionState = "Disconnected"
                            $stateContainer.LastErr         = $errMsg
                        }
                        &$emitSessionState $tId "Disconnected" $sObj.Target "" $errMsg
                    }
                }
            }
        }

        $lastPollUtcTicks = 0L
        $nextScheduledUtcTicks = [DateTime]::UtcNow.Ticks
        $prevPausedState = [bool]$stateContainer.IsPaused

        $stopSessionNetEtw = {
            param($sessObj)
            if (-not $sessObj -or -not $sessObj.NetEtwStarted) { return }
            try {
                if ($sessObj.IsLocal) {
                    if ($sessObj.CollectorSb) {
                        & $sessObj.CollectorSb $false $false "Stop" | Out-Null
                    }
                } elseif ($sessObj.Session -and $sessObj.Session.State -eq 'Opened' -and $sessObj.CollectorInitialized) {
                    Invoke-Command -Session $sessObj.Session -ScriptBlock {
                        if ($script:PSRPMCollectorInvoker) {
                            & $script:PSRPMCollectorInvoker $false $false "Stop" | Out-Null
                        }
                    } -ErrorAction SilentlyContinue
                }
            } catch {}
            $sessObj.NetEtwStarted = $false
        }

        $disposeLocalSession = {
            param($sessObj)
            if (-not $sessObj) { return }
            if ($sessObj.IsLocal -and $sessObj.CollectorSb) {
                try {
                    if ($sessObj.CollectorInitialized) {
                        & $sessObj.CollectorSb $false $false "Dispose" | Out-Null
                    }
                } catch {}
                try {
                    if ($sessObj.CollectorSb.Module) {
                        Remove-Module -ModuleInfo $sessObj.CollectorSb.Module -Force -ErrorAction SilentlyContinue
                    }
                } catch {}
            }
            $sessObj.CollectorSb = $null
            $sessObj.InspectorSb = $null
            $sessObj.ActionSb    = $null
            $sessObj.CollectorInitialized = $false
        }

        $setFullSync = {
            param([bool]$val)
            [System.Threading.Monitor]::Enter($stateContainer.SyncRoot)
            try {
                $stateContainer.ForceFullSync = $val
                if ($val) {
                    $stateContainer.FullSyncGen = [long]$stateContainer.FullSyncGen + 1L
                }
            } finally {
                [System.Threading.Monitor]::Exit($stateContainer.SyncRoot)
            }
        }

        try {
        while (-not $stateContainer.IsStopping) {
            # 1. Drain High-Priority User Commands (Cooperative Quantum: at most 5 commands or 250 ms)
            $cmdBudgetSw = [System.Diagnostics.Stopwatch]::StartNew()
            $cmdCount = 0
            $cmd = $null
            while ($cmdCount -lt 5 -and $cmdBudgetSw.ElapsedMilliseconds -lt 250 -and $stateContainer.CommandQueue.TryDequeue([ref]$cmd)) {
                $cmdCount++
                if ($stateContainer.IsStopping) { break }
                $swCmd = [System.Diagnostics.Stopwatch]::StartNew()
                try {
                    $activeSessObj = if ($sessions.ContainsKey($activeTabId)) { $sessions[$activeTabId] } else { $null }
                    $reqTabId = if ($cmd.ContainsKey('TabId') -and -not [string]::IsNullOrWhiteSpace([string]$cmd.TabId)) { [string]$cmd.TabId } else { $activeTabId }
                    $targetSessObj = if ($sessions.ContainsKey($reqTabId)) { $sessions[$reqTabId] } else { $null }

                    switch ($cmd.CommandType) {
                        "InspectPid" {
                            if ($cmd.ContainsKey('TabId') -and -not [string]::IsNullOrWhiteSpace([string]$cmd.TabId) -and $null -eq $targetSessObj) {
                                throw "Target host tab '$reqTabId' is no longer open."
                            }
                            $cmdSess      = if ($targetSessObj) { $targetSessObj } else { $activeSessObj }
                            $targetPid    = [int]$cmd.TargetPid
                            $verifySig    = [bool]$cmd.VerifySignature
                            $inspectMode  = if ($cmd.InspectMode) { [string]$cmd.InspectMode } else { "Core" }
                            $inspectQuery = if ($cmd.ContainsKey('Query') -and $null -ne $cmd.Query) { [string]$cmd.Query } else { "" }
                            $useLocal     = if ($cmdSess) { [bool]$cmdSess.IsLocal } else { $isLocalMode }
                            $useSess      = if ($cmdSess) { $cmdSess.Session } else { $session }

                            if ($verifySig -or $inspectMode -in @("Modules", "Handles", "All", "AllSockets")) {
                                &$submitAsyncJob $cmdSess @{
                                    RequestId       = $cmd.RequestId
                                    CommandType     = "InspectPid"
                                    InspectMode     = $inspectMode
                                    TargetPid       = $targetPid
                                    VerifySignature = $verifySig
                                    Query           = $inspectQuery
                                    TabId           = $reqTabId
                                } $reqTabId
                            } else {
                                $jsonRes = if ($useLocal) {
                                    $locInsp = if ($cmdSess -and $cmdSess.InspectorSb) { $cmdSess.InspectorSb } else { $inspectorSb }
                                    & $locInsp $targetPid $verifySig $inspectMode $inspectQuery
                                } else {
                                    if ($cmdSess -and -not $cmdSess.InspectorInitialized) {
                                        Invoke-Command -Session $useSess -ScriptBlock {
                                            param($code)
                                            $script:PSRPMInspectorInvoker = [scriptblock]::Create($code)
                                        } -ArgumentList @($inspectorCode) -ErrorAction Stop
                                        $cmdSess.InspectorInitialized = $true
                                    }
                                    $resInsp = Invoke-Command -Session $useSess -ScriptBlock {
                                        param($p, $v, $m, $q)
                                        if ($script:PSRPMInspectorInvoker) {
                                            & $script:PSRPMInspectorInvoker $p $v $m $q
                                        } else {
                                            $null
                                        }
                                    } -ArgumentList @($targetPid, $verifySig, $inspectMode, $inspectQuery) -ErrorAction Stop

                                    if (-not $resInsp) {
                                        Invoke-Command -Session $useSess -ScriptBlock {
                                            param($code)
                                            $script:PSRPMInspectorInvoker = [scriptblock]::Create($code)
                                        } -ArgumentList @($inspectorCode) -ErrorAction Stop
                                        if ($cmdSess) { $cmdSess.InspectorInitialized = $true }
                                        $resInsp = Invoke-Command -Session $useSess -ScriptBlock {
                                            param($p, $v, $m, $q)
                                            if ($script:PSRPMInspectorInvoker) {
                                                & $script:PSRPMInspectorInvoker $p $v $m $q
                                            } else {
                                                $null
                                            }
                                        } -ArgumentList @($targetPid, $verifySig, $inspectMode, $inspectQuery) -ErrorAction Stop
                                    }
                                    $resInsp
                                }
                                $swCmd.Stop()
                                $stateContainer.ResultQueue.Enqueue(@{
                                    RequestId   = $cmd.RequestId
                                    CommandType = "InspectPid"
                                    InspectMode = $inspectMode
                                    TabId       = $reqTabId
                                    Success     = $true
                                    TargetPid   = $targetPid
                                    PayloadJson = [string]$jsonRes
                                    ElapsedMs   = $swCmd.ElapsedMilliseconds
                                })
                            }
                        }

                        "ProcessAction" {
                            if ($cmd.ContainsKey('TabId') -and -not [string]::IsNullOrWhiteSpace([string]$cmd.TabId) -and $null -eq $targetSessObj) {
                                throw "Target host tab '$reqTabId' is no longer open."
                            }
                            $cmdSess   = if ($targetSessObj) { $targetSessObj } else { $activeSessObj }
                            $actName   = [string]$cmd.Action
                            $tPid      = [int]$cmd.TargetPid
                            $expName   = [string]$cmd.ExpectedName
                            $svcName   = [string]$cmd.ServiceName
                            $prio      = [string]$cmd.Priority
                            $hId       = if ($cmd.HandleId) { [string]$cmd.HandleId } else { "" }
                            $dType     = if ($cmd.DumpType) { [string]$cmd.DumpType } else { "Mini" }
                            $expCreate = if ($cmd.ExpectedCreateTime) { [long]$cmd.ExpectedCreateTime } else { 0L }
                            $expHType  = if ($cmd.ContainsKey('ExpectedHandleType') -and $cmd.ExpectedHandleType) { [string]$cmd.ExpectedHandleType } else { "" }
                            $expOName  = if ($cmd.ContainsKey('ExpectedObjectName') -and $cmd.ExpectedObjectName) { [string]$cmd.ExpectedObjectName } else { "" }
                            $useLocal  = if ($cmdSess) { [bool]$cmdSess.IsLocal } else { $isLocalMode }
                            $useSess   = if ($cmdSess) { $cmdSess.Session } else { $session }

                            if ($actName -in @("CreateDump", "ControlService", "SetServiceConfig", "SetServiceRecovery")) {
                                &$submitAsyncJob $cmdSess @{
                                    RequestId          = $cmd.RequestId
                                    CommandType        = "ProcessAction"
                                    Action             = $actName
                                    TargetPid          = $tPid
                                    ExpectedName       = $expName
                                    ServiceName        = $svcName
                                    Priority           = $prio
                                    HandleId           = $hId
                                    DumpType           = $dType
                                    ExpectedCreateTime = $expCreate
                                    ExpectedHandleType = $expHType
                                    ExpectedObjectName = $expOName
                                    TabId              = $reqTabId
                                } $reqTabId
                            } else {
                                $jsonRes = if ($useLocal) {
                                    $locAct = if ($cmdSess -and $cmdSess.ActionSb) { $cmdSess.ActionSb } else { $actionSb }
                                    & $locAct $actName $tPid $expName $svcName $prio $hId $dType $expCreate $expHType $expOName
                                } else {
                                    if ($cmdSess -and -not $cmdSess.ActionInitialized) {
                                        Invoke-Command -Session $useSess -ScriptBlock {
                                            param($code)
                                            $script:PSRPMActionInvoker = [scriptblock]::Create($code)
                                        } -ArgumentList @($actionCode) -ErrorAction Stop
                                        $cmdSess.ActionInitialized = $true
                                    }
                                    Invoke-Command -Session $useSess -ScriptBlock {
                                        param($a, $p, $e, $s, $pr, $h, $dt, $ct, $ht, $on)
                                        if ($script:PSRPMActionInvoker) {
                                            & $script:PSRPMActionInvoker $a $p $e $s $pr $h $dt $ct $ht $on
                                        } else {
                                            $null
                                        }
                                    } -ArgumentList @($actName, $tPid, $expName, $svcName, $prio, $hId, $dType, $expCreate, $expHType, $expOName) -ErrorAction Stop
                                }
                                if ($actName -in @("SuspendProcess", "ResumeProcess", "KillHungService", "EmptyWorkingSet", "SetIoPriority", "SetAffinity") -and $reqTabId -eq $activeTabId) {
                                    $nextScheduledUtcTicks = [DateTime]::UtcNow.Ticks
                                }
                                $swCmd.Stop()
                                $stateContainer.ResultQueue.Enqueue(@{
                                    RequestId   = $cmd.RequestId
                                    CommandType = "ProcessAction"
                                    Action      = $actName
                                    TabId       = $reqTabId
                                    Success     = $true
                                    PayloadJson = [string]$jsonRes
                                    ElapsedMs   = $swCmd.ElapsedMilliseconds
                                })
                            }
                        }

                        "BatchProcessAction" {
                            if ($cmd.ContainsKey('TabId') -and -not [string]::IsNullOrWhiteSpace([string]$cmd.TabId) -and $null -eq $targetSessObj) {
                                throw "Target host tab '$reqTabId' is no longer open."
                            }
                            $cmdSess  = if ($targetSessObj) { $targetSessObj } else { $activeSessObj }
                            $actName  = [string]$cmd.Action
                            $prio     = if ($cmd.Priority) { [string]$cmd.Priority } else { "Normal" }
                            $dType    = if ($cmd.DumpType) { [string]$cmd.DumpType } else { "Mini" }
                            $targets  = @($cmd.Targets)
                            $useLocal = if ($cmdSess) { [bool]$cmdSess.IsLocal } else { $isLocalMode }
                            $useSess  = if ($cmdSess) { $cmdSess.Session } else { $session }

                            $tPids  = [int[]]::new($targets.Count)
                            $tNames = [string[]]::new($targets.Count)
                            $tTimes = [long[]]::new($targets.Count)
                            for ($ti = 0; $ti -lt $targets.Count; $ti++) {
                                $tObj = $targets[$ti]
                                $tPids[$ti]  = [int]$tObj.TargetPid
                                $tNames[$ti] = [string]$tObj.ExpectedName
                                $tTimes[$ti] = if ($tObj.ExpectedCreateTime) { [long]$tObj.ExpectedCreateTime } else { 0L }
                            }

                            if ($targets.Count -gt 3 -or $actName -eq "CreateDump") {
                                &$submitAsyncJob $cmdSess @{
                                    RequestId   = $cmd.RequestId
                                    CommandType = "BatchProcessAction"
                                    Action      = $actName
                                    Priority    = $prio
                                    DumpType    = $dType
                                    TargetPids  = $tPids
                                    TargetNames = $tNames
                                    TargetTimes = $tTimes
                                    TabId       = $reqTabId
                                } $reqTabId
                            } else {
                                $jsonRes = if ($useLocal) {
                                    $locAct = if ($cmdSess -and $cmdSess.ActionSb) { $cmdSess.ActionSb } else { $actionSb }
                                    $resItems = [System.Collections.Generic.List[string]]::new()
                                    for ($ti = 0; $ti -lt $tPids.Count; $ti++) {
                                        $oneJson = & $locAct $actName $tPids[$ti] $tNames[$ti] "" $prio "" $dType $tTimes[$ti]
                                        if (-not [string]::IsNullOrWhiteSpace($oneJson)) {
                                            [void]$resItems.Add([string]$oneJson)
                                        }
                                    }
                                    "[" + ($resItems -join ",") + "]"
                                } else {
                                    if ($cmdSess -and -not $cmdSess.ActionInitialized) {
                                        Invoke-Command -Session $useSess -ScriptBlock {
                                            param($code)
                                            $script:PSRPMActionInvoker = [scriptblock]::Create($code)
                                        } -ArgumentList @($actionCode) -ErrorAction Stop
                                        $cmdSess.ActionInitialized = $true
                                    }
                                    Invoke-Command -Session $useSess -ScriptBlock {
                                        param($a, $pids, $names, $times, $pr, $dt)
                                        $resItems = [System.Collections.Generic.List[string]]::new()
                                        if ($script:PSRPMActionInvoker) {
                                            for ($ti = 0; $ti -lt $pids.Count; $ti++) {
                                                $oneJson = & $script:PSRPMActionInvoker $a ([int]$pids[$ti]) ([string]$names[$ti]) "" $pr "" $dt ([long]$times[$ti])
                                                if (-not [string]::IsNullOrWhiteSpace($oneJson)) {
                                                    [void]$resItems.Add([string]$oneJson)
                                                }
                                            }
                                        }
                                        "[" + ($resItems -join ",") + "]"
                                    } -ArgumentList @($actName, $tPids, $tNames, $tTimes, $prio, $dType) -ErrorAction Stop
                                }
                                if ($actName -in @("SuspendProcess", "ResumeProcess", "KillHungService", "EmptyWorkingSet", "SetIoPriority", "SetAffinity") -and $reqTabId -eq $activeTabId) {
                                    $nextScheduledUtcTicks = [DateTime]::UtcNow.Ticks
                                }
                                $swCmd.Stop()
                                $stateContainer.ResultQueue.Enqueue(@{
                                    RequestId   = $cmd.RequestId
                                    CommandType = "BatchProcessAction"
                                    Action      = $actName
                                    TabId       = $reqTabId
                                    Success     = $true
                                    PayloadJson = [string]$jsonRes
                                    ElapsedMs   = $swCmd.ElapsedMilliseconds
                                })
                            }
                        }

                        "FindHandles" {
                            if ($cmd.ContainsKey('TabId') -and -not [string]::IsNullOrWhiteSpace([string]$cmd.TabId) -and $null -eq $targetSessObj) {
                                throw "Target host tab '$reqTabId' is no longer open."
                            }
                            $cmdSess = if ($targetSessObj) { $targetSessObj } else { $activeSessObj }
                            $query = [string]$cmd.Query
                            &$submitAsyncJob $cmdSess @{
                                RequestId   = $cmd.RequestId
                                CommandType = "FindHandles"
                                Query       = $query
                                TabId       = $reqTabId
                            } $reqTabId
                        }

                        "AddTabSession" {
                            $newTabId = [string]$cmd.TabId
                            $newComp  = [string]$cmd.ComputerName
                            $newLocal = [bool]$cmd.IsLocal
                            $newCred  = $cmd.Credential
                            $newPort  = [int]$cmd.Port
                            $newSsl   = [bool]$cmd.UseSSL
                            $cTok     = if ($cmd.ContainsKey('CancelToken')) { $cmd.CancelToken } else { $null }

                            if (-not $newLocal) {
                                &$startDialogConnectAsync "AddTabSession" ([string]$cmd.RequestId) $newTabId $newComp $newCred $newPort $newSsl $cTok
                                break
                            }

                            $badge      = "LOCAL"
                            $targetName = "$env:COMPUTERNAME"
                            $newLocalB  = &$newLocalBundle

                            $sessions[$newTabId] = @{
                                Session              = $null
                                IsLocal              = $true
                                Target               = $targetName
                                Badge                = $badge
                                CollectorSb          = $newLocalB.CollectorSb
                                InspectorSb          = $newLocalB.InspectorSb
                                ActionSb             = $newLocalB.ActionSb
                                CollectorInitialized = $false
                                InspectorInitialized = $false
                                ActionInitialized    = $false
                                WorkerInitialized    = $false
                                PendingJobs          = @{}
                                ConnectionConfig     = @{
                                    ComputerName = $newComp
                                    IsLocal      = $true
                                    Credential   = $null
                                    Port         = 0
                                    UseSSL       = $false
                                }
                                ConnState           = "LocalMode"
                                ConsecutiveFailures = 0
                                ReconnectAttempts   = 0
                                NextReconnectTicks  = 0L
                                BackoffSec          = 1
                                NetEtwStarted       = $false
                                LastConnectError    = $null
                            }

                            if ($sessions.ContainsKey($activeTabId) -and $activeTabId -ne $newTabId) {
                                &$stopSessionNetEtw $sessions[$activeTabId]
                            }
                            $activeTabId = $newTabId
                            $stateContainer.ActiveTabId       = $newTabId
                            $stateContainer.IsActiveTabLocal  = $true
                            $stateContainer.TargetDisplayName = $targetName
                            $stateContainer.TransportBadge    = $badge
                            $stateContainer.ConnectionState   = "LocalMode"
                            $stateContainer.LastErr           = $null
                            $stateContainer.EnableNetEtw      = $false
                            &$setFullSync $true

                            $swCmd.Stop()
                            $stateContainer.ResultQueue.Enqueue(@{
                                RequestId   = $cmd.RequestId
                                CommandType = "AddTabSession"
                                Success     = $true
                                TabId       = $newTabId
                                Target      = $targetName
                                Transport   = $badge
                                IsLocal     = $true
                                ConnState   = "LocalMode"
                                ElapsedMs   = $swCmd.ElapsedMilliseconds
                            })
                        }

                        "AddDormantTabs" {
                            $dtList = $cmd.Targets
                            $addedCount = 0
                            if ($dtList) {
                                foreach ($dt in $dtList) {
                                    if ($null -eq $dt -or -not $dt.TabId) { continue }
                                    $dtId    = [string]$dt.TabId
                                    if ($sessions.ContainsKey($dtId)) { continue }
                                    $dtLocal = [bool]$dt.IsLocal
                                    $dtSsl   = [bool]$dt.UseSSL
                                    $dtBadge = if ($dtLocal) { "LOCAL" } elseif ($dtSsl) { "WINRM-SSL" } else { "WINRM" }
                                    $dtComp  = [string]$dt.ComputerName
                                    $dtTgt   = if ($dt.Target) { [string]$dt.Target } else { $dtComp }
                                    $sessions[$dtId] = @{
                                        Session              = $null
                                        IsLocal              = $dtLocal
                                        Target               = $dtTgt
                                        Badge                = $dtBadge
                                        CollectorSb          = $null
                                        CollectorInitialized = $false
                                        InspectorInitialized = $false
                                        ActionInitialized    = $false
                                        WorkerInitialized    = $false
                                        PendingJobs          = @{}
                                        ConnectionConfig     = @{
                                            ComputerName = $dtComp
                                            IsLocal      = $dtLocal
                                            Credential   = $dt.Credential
                                            Port         = [int]$dt.Port
                                            UseSSL       = $dtSsl
                                        }
                                        ConnState           = if ($dtLocal) { "LocalMode" } else { "NotConnected" }
                                        ConsecutiveFailures = 0
                                        ReconnectAttempts   = 0
                                        NextReconnectTicks  = 0L
                                        BackoffSec          = 1
                                        NetEtwStarted       = $false
                                        LastConnectError    = $null
                                    }
                                    $addedCount++
                                }
                            }
                            $swCmd.Stop()
                            $stateContainer.ResultQueue.Enqueue(@{
                                RequestId   = $cmd.RequestId
                                CommandType = "AddDormantTabs"
                                Success     = $true
                                AddedCount  = $addedCount
                                ElapsedMs   = $swCmd.ElapsedMilliseconds
                            })
                        }

                        "ConnectTabSession" {
                            $cTabId = if ($cmd.ContainsKey('TabId') -and $cmd.TabId) { [string]$cmd.TabId } else { $activeTabId }
                            $started = $false
                            $alreadyConn = $false
                            if ($sessions.ContainsKey($cTabId)) {
                                $sObj = $sessions[$cTabId]
                                if ($cmd.ContainsKey('Credential') -and $null -ne $cmd.Credential -and $sObj.ConnectionConfig) {
                                    $sObj.ConnectionConfig.Credential = $cmd.Credential
                                }
                                if ($cmd.ContainsKey('Port') -and [int]$cmd.Port -ge 0 -and $sObj.ConnectionConfig) {
                                    $sObj.ConnectionConfig.Port = [int]$cmd.Port
                                }
                                if ($cmd.ContainsKey('UseSSL') -and $sObj.ConnectionConfig) {
                                    $sObj.ConnectionConfig.UseSSL = [bool]$cmd.UseSSL
                                    $sObj.Badge = if ($sObj.IsLocal) { "LOCAL" } elseif ([bool]$cmd.UseSSL) { "WINRM-SSL" } else { "WINRM" }
                                    if ($activeTabId -eq $cTabId) {
                                        $stateContainer.TransportBadge = $sObj.Badge
                                    }
                                }
                                if ($sObj.IsLocal -or ($sObj.Session -and $sObj.Session.State -eq 'Opened' -and $sObj.ConnState -in @("Connected", "Degraded"))) {
                                    $alreadyConn = $true
                                } elseif ($sObj.ConnState -eq "Reconnecting") {
                                    $sObj.NextReconnectTicks = 0L
                                    $started = $true
                                } elseif ($sObj.ConnState -ne "Connecting") {
                                    &$startTabConnectAsync $cTabId $sObj
                                    $started = $true
                                }
                            }
                            $swCmd.Stop()
                            $stateContainer.ResultQueue.Enqueue(@{
                                RequestId        = $cmd.RequestId
                                CommandType      = "ConnectTabSession"
                                Success          = $true
                                TabId            = $cTabId
                                Started          = $started
                                AlreadyConnected = $alreadyConn
                            })
                        }

                        "SelectTabSession" {
                            $selTabId = [string]$cmd.TabId
                            if ($sessions.ContainsKey($selTabId)) {
                                if ($activeTabId -ne $selTabId -and $sessions.ContainsKey($activeTabId)) {
                                    &$stopSessionNetEtw $sessions[$activeTabId]
                                }
                                $activeTabId = $selTabId
                                $curr = $sessions[$selTabId]
                                $stateContainer.ActiveTabId       = $selTabId
                                $stateContainer.IsActiveTabLocal  = [bool]$curr.IsLocal
                                $stateContainer.TargetDisplayName = $curr.Target
                                $stateContainer.TransportBadge    = $curr.Badge
                                $stateContainer.ConnectionState   = $curr.ConnState
                                $stateContainer.LastErr           = $curr.LastConnectError
                                if ($cmd.ContainsKey('EnableNetEtw')) {
                                    $stateContainer.EnableNetEtw = [bool]$cmd.EnableNetEtw
                                }
                                if ($cmd.ContainsKey('NetEtwCap')) {
                                    $stateContainer.NetEtwCap = [int]$cmd.NetEtwCap
                                }
                                if ($cmd.ContainsKey('NetEtwEventsPerSec')) {
                                    $stateContainer.NetEtwEventsPerSec = [int]$cmd.NetEtwEventsPerSec
                                }
                                $needSelFullSync = [bool]$cmd.ForceFullSync -or (
                                    $stateContainer.ContainsKey('TabNeedsResync') -and
                                    $null -ne $stateContainer.TabNeedsResync -and
                                    [bool]$stateContainer.TabNeedsResync[$selTabId]
                                )
                                if ($needSelFullSync) {
                                    &$setFullSync $true
                                }
                                if ($curr.ConnState -eq "NotConnected") {
                                    &$startTabConnectAsync $selTabId $curr
                                }
                            }
                            $swCmd.Stop()
                            $stateContainer.ResultQueue.Enqueue(@{
                                RequestId   = $cmd.RequestId
                                CommandType = "SelectTabSession"
                                Success     = $true
                                TabId       = $selTabId
                            })
                        }

                        "SetNetEtw" {
                            $reqEnable = [bool]$cmd.Enable
                            $reqReset  = if ($cmd.ContainsKey('ResetBreaker')) { [bool]$cmd.ResetBreaker } else { $false }
                            if ($reqTabId -and $activeTabId -and $reqTabId -ne $activeTabId) {
                                $swCmd.Stop()
                                $stateContainer.ResultQueue.Enqueue(@{
                                    RequestId   = $cmd.RequestId
                                    CommandType = "SetNetEtw"
                                    Success     = $false
                                    Error       = "Tab switched before SetNetEtw executed."
                                })
                                break
                            }
                            $stateContainer.EnableNetEtw = $reqEnable
                            if ($reqReset) {
                                $stateContainer.ResetNetBreaker = $true
                                if ($stateContainer.NetEtwCap -eq 2) { $stateContainer.NetEtwCap = 0 }
                            }
                            if (-not $reqEnable) {
                                if ($sessions.ContainsKey($activeTabId)) {
                                    &$stopSessionNetEtw $sessions[$activeTabId]
                                }
                                $stateContainer.NetEtwCap = 0
                                $stateContainer.NetEtwEventsPerSec = 0
                                $stateContainer.ResetNetBreaker = $false
                            } else {
                                &$setFullSync $false
                                $nextScheduledUtcTicks = [DateTime]::UtcNow.Ticks
                            }
                            $swCmd.Stop()
                            $stateContainer.ResultQueue.Enqueue(@{
                                RequestId   = $cmd.RequestId
                                CommandType = "SetNetEtw"
                                Success     = $true
                                Enabled     = $reqEnable
                            })
                        }

                        "StopNetEtw" {
                            $stateContainer.EnableNetEtw = $false
                            foreach ($sItem in $sessions.Values) {
                                &$stopSessionNetEtw $sItem
                            }
                            $stateContainer.NetEtwCap = 0
                            $stateContainer.NetEtwEventsPerSec = 0
                            $swCmd.Stop()
                            $stateContainer.ResultQueue.Enqueue(@{
                                RequestId   = $cmd.RequestId
                                CommandType = "StopNetEtw"
                                Success     = $true
                            })
                        }

                        "GetTabConnectionConfig" {
                            $cfgTabId = if ($cmd.ContainsKey('TabId') -and $cmd.TabId) { [string]$cmd.TabId } else { $activeTabId }
                            $cfgObj = $null
                            if ($sessions.ContainsKey($cfgTabId)) {
                                $sCfg = $sessions[$cfgTabId]
                                $cc = $sCfg.ConnectionConfig
                                $cfgObj = @{
                                    TabId        = $cfgTabId
                                    Target       = [string]$sCfg.Target
                                    ComputerName = if ($cc -and $cc.ComputerName) { [string]$cc.ComputerName } else { [string]$sCfg.Target }
                                    IsLocal      = [bool]$sCfg.IsLocal
                                    Credential   = if ($cc) { $cc.Credential } else { $null }
                                    Port         = if ($cc -and $cc.Port) { [int]$cc.Port } else { 0 }
                                    UseSSL       = if ($cc) { [bool]$cc.UseSSL } else { $false }
                                    ConnState    = [string]$sCfg.ConnState
                                }
                            }
                            $swCmd.Stop()
                            $stateContainer.ResultQueue.Enqueue(@{
                                RequestId   = $cmd.RequestId
                                CommandType = "GetTabConnectionConfig"
                                Success     = ($null -ne $cfgObj)
                                Config      = $cfgObj
                                Error       = if ($null -eq $cfgObj) { "Tab '$cfgTabId' not found." } else { $null }
                            })
                        }

                        "FleetCheckTabs" {
                            $fleetResults = [System.Collections.Generic.List[Object]]::new()
                            $fleetJss = [System.Web.Script.Serialization.JavaScriptSerializer]::new()
                            foreach ($fTabId in @($sessions.Keys)) {
                                $fsObj = $sessions[$fTabId]
                                if (-not $fsObj) { continue }
                                if (-not $fsObj.IsLocal -and $fsObj.ConnState -notin @("Connected", "Degraded")) {
                                    $fleetResults.Add(@{
                                        TabId     = $fTabId
                                        Target    = [string]$fsObj.Target
                                        Skipped   = $true
                                        ConnState = [string]$fsObj.ConnState
                                    })
                                    continue
                                }
                                try {
                                    $fRaw = if ($fsObj.IsLocal) {
                                        & $fsObj.CollectorSb $false $false "" $true $true $true
                                    } else {
                                        $fSess = $fsObj.Session
                                        if (-not $fSess -or $fSess.State -ne 'Opened') {
                                            throw "Session not open."
                                        }
                                        if (-not $fsObj.CollectorInitialized) {
                                            Invoke-Command -Session $fSess -ScriptBlock {
                                                param($code)
                                                $script:PSRPMCollectorInvoker = [scriptblock]::Create($code)
                                            } -ArgumentList @($collectorCode) -ErrorAction Stop
                                            $fsObj.CollectorInitialized = $true
                                        }
                                        Invoke-Command -Session $fSess -ScriptBlock {
                                            if ($script:PSRPMCollectorInvoker) {
                                                & $script:PSRPMCollectorInvoker $false $false "" $true $false $true
                                            } else { $null }
                                        } -ErrorAction Stop
                                    }
                                    $fDict = if ($fRaw -is [System.Collections.IDictionary]) {
                                        $fRaw
                                    } elseif ($fRaw) {
                                        $fleetJss.DeserializeObject([string]$fRaw)
                                    } else { $null }
                                    if ($fDict) {
                                        $fleetResults.Add(@{
                                            TabId      = $fTabId
                                            Target     = [string]$fsObj.Target
                                            Skipped    = $false
                                            Success    = $true
                                            CpuPct     = [double]$fDict['cpu']
                                            RamPct     = [double]$fDict['ramPct']
                                            RamUsedMB  = [long]$fDict['ramUsedMB']
                                            RamTotalMB = [long]$fDict['ramTotalMB']
                                            Procs      = [int]$fDict['procs']
                                            ColMs      = [int]$fDict['colMs']
                                        })
                                    } else {
                                        $fleetResults.Add(@{
                                            TabId   = $fTabId
                                            Target  = [string]$fsObj.Target
                                            Skipped = $false
                                            Success = $false
                                            Error   = "Empty SysOnly response."
                                        })
                                    }
                                } catch {
                                    $fleetResults.Add(@{
                                        TabId   = $fTabId
                                        Target  = [string]$fsObj.Target
                                        Skipped = $false
                                        Success = $false
                                        Error   = $_.Exception.Message
                                    })
                                }
                            }
                            $swCmd.Stop()
                            $stateContainer.ResultQueue.Enqueue(@{
                                RequestId   = $cmd.RequestId
                                CommandType = "FleetCheckTabs"
                                Success     = $true
                                Results     = $fleetResults.ToArray()
                                ElapsedMs   = $swCmd.ElapsedMilliseconds
                            })
                        }

                        "CloseTabSession" {
                            $closeTabId = [string]$cmd.TabId
                            &$cancelTabConnect $closeTabId
                            if ($sessions.ContainsKey($closeTabId)) {
                                $sessToClose = $sessions[$closeTabId]
                                &$failSessionPendingJobs $sessToClose "Tab session closed."
                                &$stopRemoteWorker $sessToClose
                                &$stopSessionNetEtw $sessToClose
                                &$disposeLocalSession $sessToClose
                                if ($sessToClose.Session) {
                                    Remove-PSSession -Session $sessToClose.Session -ErrorAction SilentlyContinue
                                }
                                &$disposeSessionOwner $sessToClose
                                $sessions.Remove($closeTabId)
                                if ($stateContainer.ContainsKey('TabNeedsResync') -and $null -ne $stateContainer.TabNeedsResync) {
                                    [void]$stateContainer.TabNeedsResync.Remove($closeTabId)
                                }
                            }

                            if ($activeTabId -eq $closeTabId) {
                                $remainKeys = @($sessions.Keys)
                                if ($remainKeys.Count -gt 0) {
                                    $prefNext = if ($cmd.ContainsKey('NextTabId')) { [string]$cmd.NextTabId } else { "" }
                                    if ($prefNext -and $sessions.ContainsKey($prefNext)) {
                                        $activeTabId = $prefNext
                                    } else {
                                        $activeTabId = $remainKeys[0]
                                    }
                                    $curr = $sessions[$activeTabId]
                                    $stateContainer.ActiveTabId       = $activeTabId
                                    $stateContainer.IsActiveTabLocal  = [bool]$curr.IsLocal
                                    $stateContainer.TargetDisplayName = $curr.Target
                                    $stateContainer.TransportBadge    = $curr.Badge
                                    $stateContainer.ConnectionState   = $curr.ConnState
                                    $hasExplicitNext = ($prefNext -and $prefNext -eq $activeTabId)
                                    $needCloseNextFull = (-not $hasExplicitNext) -or
                                        ($cmd.ContainsKey('NextForceFullSync') -and [bool]$cmd.NextForceFullSync) -or (
                                            $stateContainer.ContainsKey('TabNeedsResync') -and
                                            $null -ne $stateContainer.TabNeedsResync -and
                                            [bool]$stateContainer.TabNeedsResync[$activeTabId]
                                        )
                                    if ($needCloseNextFull) {
                                        &$setFullSync $true
                                    }
                                }
                            }

                            $swCmd.Stop()
                            $stateContainer.ResultQueue.Enqueue(@{
                                RequestId   = $cmd.RequestId
                                CommandType = "CloseTabSession"
                                Success     = $true
                                TabId       = $closeTabId
                            })
                        }

                        "CancelConnectRequest" {
                            foreach ($dcKey in @($pendingDialogConnects.Keys)) {
                                $dc = $pendingDialogConnects[$dcKey]
                                if ($dc -and ($dc.Cancelled -or ($dc.CancelToken -and [bool]$dc.CancelToken.Cancelled) -or ($cmd.ContainsKey('TargetRequestId') -and $dcKey -eq [string]$cmd.TargetRequestId))) {
                                    $dc.Cancelled = $true
                                    if (-not $dc.StopIssued) {
                                        $dc.StopIssued = $true
                                        try {
                                            if ($dc.PowerShell) { [void]$dc.PowerShell.BeginStop($null, $null) }
                                        } catch {}
                                    }
                                }
                            }
                        }

                        "SwitchTarget" {
                            $newComp  = [string]$cmd.ComputerName
                            $newLocal = [bool]$cmd.IsLocal
                            $newCred  = $cmd.Credential
                            $newPort  = [int]$cmd.Port
                            $newSsl   = [bool]$cmd.UseSSL
                            $cTok     = if ($cmd.ContainsKey('CancelToken')) { $cmd.CancelToken } else { $null }

                            # Make-before-break: probe remote WinRM session asynchronously without touching the active session
                            if (-not $newLocal) {
                                &$startDialogConnectAsync "SwitchTarget" ([string]$cmd.RequestId) $activeTabId $newComp $newCred $newPort $newSsl $cTok
                                break
                            }

                            # Local target: construct collector first, then swap and dispose old session
                            $newLocalB  = &$newLocalBundle
                            $badge      = "LOCAL"
                            $targetName = "$env:COMPUTERNAME"

                            &$cancelTabConnect $activeTabId
                            if ($sessions.ContainsKey($activeTabId)) {
                                &$failSessionPendingJobs $sessions[$activeTabId] "Target switched."
                                &$stopRemoteWorker $sessions[$activeTabId]
                                &$stopSessionNetEtw $sessions[$activeTabId]
                                &$disposeLocalSession $sessions[$activeTabId]
                                if ($sessions[$activeTabId].Session) {
                                    Remove-PSSession -Session $sessions[$activeTabId].Session -ErrorAction SilentlyContinue
                                }
                                &$disposeSessionOwner $sessions[$activeTabId]
                            }

                            $stateContainer.IsActiveTabLocal  = $true
                            $stateContainer.ConnectionState   = "LocalMode"
                            $stateContainer.TargetDisplayName = $targetName
                            $stateContainer.TransportBadge    = $badge
                            $stateContainer.LastErr           = $null

                            $sessions[$activeTabId] = @{
                                Session              = $null
                                IsLocal              = $true
                                Target               = $targetName
                                Badge                = $badge
                                CollectorSb          = $newLocalB.CollectorSb
                                InspectorSb          = $newLocalB.InspectorSb
                                ActionSb             = $newLocalB.ActionSb
                                CollectorInitialized = $false
                                InspectorInitialized = $false
                                ActionInitialized    = $false
                                WorkerInitialized    = $false
                                PendingJobs          = @{}
                                ConnectionConfig     = @{
                                    ComputerName = $newComp
                                    IsLocal      = $true
                                    Credential   = $null
                                    Port         = 0
                                    UseSSL       = $false
                                }
                                ConnState           = "LocalMode"
                                ConsecutiveFailures = 0
                                ReconnectAttempts   = 0
                                NextReconnectTicks  = 0L
                                BackoffSec          = 1
                                NetEtwStarted       = $false
                                LastConnectError    = $null
                            }
                            $stateContainer.EnableNetEtw = $false

                            $stateContainer.ClearHostMaps = $true
                            if ($stateContainer.ContainsKey('TabNeedsResync') -and $null -ne $stateContainer.TabNeedsResync) {
                                [void]$stateContainer.TabNeedsResync.Remove($activeTabId)
                            }
                            &$setFullSync $true
                            $nextScheduledUtcTicks = [DateTime]::UtcNow.Ticks
                            $swCmd.Stop()
                            $stateContainer.ResultQueue.Enqueue(@{
                                RequestId   = $cmd.RequestId
                                CommandType = "SwitchTarget"
                                Success     = $true
                                Message     = "Connected to $($stateContainer.TargetDisplayName) ($($stateContainer.TransportBadge)) in $($swCmd.ElapsedMilliseconds)ms."
                            })
                        }
                    }
                } catch {
                    $swCmd.Stop()
                    $stateContainer.ResultQueue.Enqueue(@{
                        RequestId   = $cmd.RequestId
                        CommandType = $cmd.CommandType
                        Success     = $false
                        Error       = $_.Exception.Message
                    })
                }
            }

            if ($stateContainer.IsStopping) { break }

            # 1b. Harvest Non-Blocking Async Worker Jobs & Async WinRM Connects
            &$harvestAsyncJobs
            &$harvestPendingConnects

            # 2. Periodic Telemetry Snapshot Poll on Active Host Session (Wall-Clock Anchored & Reconnect Protected)
            $nowTicks = [DateTime]::UtcNow.Ticks
            $isDue = ($nowTicks -ge $nextScheduledUtcTicks) -or [bool]$stateContainer.ForceFullSync
            $canPollSession = $sessions.ContainsKey($activeTabId)
            $activeSessObj = if ($canPollSession) { $sessions[$activeTabId] } else { $null }

            $curPaused = [bool]$stateContainer.IsPaused
            if ($curPaused -and -not $prevPausedState -and $activeSessObj -and $activeSessObj.NetEtwStarted) {
                &$stopSessionNetEtw $activeSessObj
            }
            $prevPausedState = $curPaused

            $isReconnectingBackoff = $false
            if ($activeSessObj -and -not $activeSessObj.IsLocal -and $activeSessObj.ConnState -eq "Reconnecting") {
                $isReconnectingBackoff = $true
                if (-not $pendingConnects.ContainsKey($activeTabId) -and $nowTicks -ge $activeSessObj.NextReconnectTicks) {
                    if ($activeSessObj.ReconnectAttempts -gt 10) {
                        $activeSessObj.ConnState = "Disconnected"
                        $stateContainer.ConnectionState = "Disconnected"
                    } else {
                        &$startTabConnectAsync $activeTabId $activeSessObj $true
                    }
                }
            }
            $skipNonPollable = $activeSessObj -and (-not $activeSessObj.IsLocal) -and ($activeSessObj.ConnState -in @("NotConnected", "Connecting", "Disconnected"))

            if (-not $curPaused -and $activeSessObj -and -not $skipNonPollable -and -not $isReconnectingBackoff -and $isDue -and ($null -eq $stateContainer.Payload -or $stateContainer.ForceFullSync)) {
                $pollStartTicks = [DateTime]::UtcNow.Ticks
                $swPoll = [System.Diagnostics.Stopwatch]::StartNew()
                try {
                    [System.Threading.Monitor]::Enter($stateContainer.SyncRoot)
                    try {
                        $forceFull     = [bool]$stateContainer.ForceFullSync
                        $syncGenBefore = [long]$stateContainer.FullSyncGen
                    } finally {
                        [System.Threading.Monitor]::Exit($stateContainer.SyncRoot)
                    }

                    $effEnableNetEtw = [bool]$stateContainer.EnableNetEtw
                    $netEtwAction = if ($stateContainer.ResetNetBreaker) {
                        $stateContainer.ResetNetBreaker = $false
                        "ResetBreaker"
                    } else { "" }
                    if ($effEnableNetEtw) { $activeSessObj.NetEtwStarted = $true }

                    $rawResult = if ($activeSessObj.IsLocal) {
                        $resLocal = & $activeSessObj.CollectorSb $forceFull $effEnableNetEtw $netEtwAction $true $true
                        $activeSessObj.CollectorInitialized = $true
                        $resLocal
                    } else {
                        $sRef = $activeSessObj.Session
                        if (-not $sRef -or $sRef.State -ne 'Opened') {
                            throw "WinRM session state is $(if ($sRef) { $sRef.State } else { 'Null' })."
                        }
                        if (-not $activeSessObj.CollectorInitialized) {
                            Invoke-Command -Session $sRef -ScriptBlock {
                                param($code)
                                $script:PSRPMCollectorInvoker = [scriptblock]::Create($code)
                            } -ArgumentList @($collectorCode) -ErrorAction Stop
                            $activeSessObj.CollectorInitialized = $true
                        }

                        $resTick = Invoke-Command -Session $sRef -ScriptBlock {
                            param($f, $enNet, $netAct)
                            if ($script:PSRPMCollectorInvoker) {
                                & $script:PSRPMCollectorInvoker $f $enNet $netAct
                            } else {
                                $null
                            }
                        } -ArgumentList @($forceFull, $effEnableNetEtw, $netEtwAction) -ErrorAction Stop

                        if (-not $resTick) {
                            $activeSessObj.CollectorInitialized = $false
                            throw "Collector invoker uninitialized on target host."
                        }
                        $resTick
                    }

                    $swPoll.Stop()
                    if ($rawResult) {
                        $pollFinishTicks = [DateTime]::UtcNow.Ticks
                        $lastPollUtcTicks = $pollFinishTicks
                        $stateContainer.LastSampleUtcTicks = $pollFinishTicks
                        $currInterval = [Math]::Max(250, [int]$stateContainer.IntervalMs)
                        $nextScheduledUtcTicks = $pollStartTicks + ([long]$currInterval * 10000L)
                        if ($nextScheduledUtcTicks -le $pollFinishTicks) {
                            $nextScheduledUtcTicks = $pollFinishTicks + 100000L
                        }

                        if ($rawResult -is [System.Collections.IDictionary]) {
                            $payloadOut    = $rawResult
                            $calcWireBytes = 0
                        } else {
                            $rawResultStr = [string]$rawResult
                            $payloadOut   = $rawResultStr
                            $calcWireBytes = if ($rawResultStr.StartsWith("GZIP:")) {
                                $b64Len = $rawResultStr.Length - 5
                                $pad = if ($rawResultStr.EndsWith("==")) { 2 } elseif ($rawResultStr.EndsWith("=")) { 1 } else { 0 }
                                [int](($b64Len * 3) / 4) - $pad
                            } else {
                                [System.Text.Encoding]::UTF8.GetByteCount($rawResultStr)
                            }
                        }

                        [System.Threading.Monitor]::Enter($stateContainer.SyncRoot)
                        try {
                            if ($null -ne $stateContainer.Payload) {
                                $overwrittenTabId = [string]$stateContainer.PayloadTabId
                                if ($overwrittenTabId -and ($overwrittenTabId -ne $activeTabId -or -not $forceFull)) {
                                    if ($stateContainer.ContainsKey('TabNeedsResync') -and $null -ne $stateContainer.TabNeedsResync) {
                                        $stateContainer.TabNeedsResync[$overwrittenTabId] = $true
                                    }
                                }
                            }
                            if ($forceFull -and ([long]$stateContainer.FullSyncGen -eq $syncGenBefore)) {
                                $stateContainer.ForceFullSync = $false
                            }
                            $stateContainer.PollLatencyMs = [int]$swPoll.ElapsedMilliseconds
                            $stateContainer.PayloadBytes  = $calcWireBytes
                            $stateContainer.PayloadTabId  = $activeTabId
                            $stateContainer.Payload       = $payloadOut
                        } finally {
                            [System.Threading.Monitor]::Exit($stateContainer.SyncRoot)
                        }

                        $stateContainer.ConnectionState = if ($activeSessObj.IsLocal) { "LocalMode" } else { "Connected" }
                        $stateContainer.LastErr         = $null

                        $activeSessObj.ConnState           = if ($activeSessObj.IsLocal) { "LocalMode" } else { "Connected" }
                        $activeSessObj.ConsecutiveFailures = 0
                        $activeSessObj.ReconnectAttempts   = 0
                        $activeSessObj.BackoffSec          = 1
                    }
                } catch {
                    $swPoll.Stop()
                    $currIntervalErr = [Math]::Max(250, [int]$stateContainer.IntervalMs)
                    $nextScheduledUtcTicks = [DateTime]::UtcNow.Ticks + ([long]$currIntervalErr * 10000L)
                    $activeSessObj.ConsecutiveFailures++
                    $fails = $activeSessObj.ConsecutiveFailures
                    if ($forceFull) {
                        &$setFullSync $true
                    }

                    if ($activeSessObj.IsLocal) {
                        $stateContainer.ConnectionState = "Disconnected"
                        $stateContainer.LastErr         = $_.Exception.Message
                    } else {
                        if ($fails -lt 3 -and $activeSessObj.Session -and $activeSessObj.Session.State -eq 'Opened') {
                            $activeSessObj.ConnState = "Degraded"
                            $stateContainer.ConnectionState = "Degraded"
                            $stateContainer.LastErr = "Telemetry poll warning: $($_.Exception.Message)"
                        } else {
                            &$failSessionPendingJobs $activeSessObj "WinRM connection interrupted."
                            $activeSessObj.WorkerInitialized = $false
                            $activeSessObj.ConnState = "Reconnecting"
                            $activeSessObj.ReconnectAttempts++
                            $attempts = $activeSessObj.ReconnectAttempts

                            if ($attempts -gt 10) {
                                $activeSessObj.ConnState = "Disconnected"
                                $stateContainer.ConnectionState = "Disconnected"
                                $stateContainer.LastErr = "WinRM reconnection failed after $attempts attempts: $($_.Exception.Message)"
                            } else {
                                $stateContainer.ConnectionState = "Reconnecting"
                                # Bounded exponential backoff: 1s -> 2s -> 4s -> 8s -> 15s (non-blocking; dispatched via $pendingConnects after backoff elapses)
                                $bSec = [Math]::Min(15, [int][Math]::Pow(2, [Math]::Min(4, $attempts - 1)))
                                $activeSessObj.BackoffSec = $bSec
                                $activeSessObj.NextReconnectTicks = [DateTime]::UtcNow.Ticks + ($bSec * 10000000L)
                                $stateContainer.LastErr = "WinRM link interrupted ($($_.Exception.Message)). Reconnecting in ${bSec}s (attempt $attempts/10)..."
                            }
                        }
                    }
                }
            }

            # 3. Dynamic Drift-Compensated Sleep (Zero Idle Busy-Spin when Paused / Disconnected / Waiting)
            $hasInFlightAsync = ($pendingConnects.Count -gt 0) -or ($pendingDialogConnects.Count -gt 0) -or ($drainingConnects.Count -gt 0)
            if (-not $hasInFlightAsync) {
                foreach ($sChk in $sessions.Values) {
                    if (-not $sChk.IsLocal -and $sChk.PendingJobs -and $sChk.PendingJobs.Count -gt 0) {
                        $hasInFlightAsync = $true
                        break
                    }
                }
            }

            $curIntMs = [Math]::Max(250, [int]$stateContainer.IntervalMs)
            if ($curPaused -or $skipNonPollable -or (-not $activeSessObj)) {
                $waitMs = if ($hasInFlightAsync) { 75 } else { 250 }
            } elseif ($isReconnectingBackoff) {
                $remBackoffMs = [int](($activeSessObj.NextReconnectTicks - [DateTime]::UtcNow.Ticks) / 10000L)
                $waitMs = [Math]::Max(50, [Math]::Min(500, $remBackoffMs))
                if ($hasInFlightAsync -and $waitMs -gt 75) { $waitMs = 75 }
            } elseif ($null -ne $stateContainer.Payload -and -not $stateContainer.ForceFullSync) {
                $waitMs = if ($hasInFlightAsync) { 75 } else { 100 }
            } else {
                $remTicks = $nextScheduledUtcTicks - [DateTime]::UtcNow.Ticks
                $waitMs   = [int]($remTicks / 10000L)
                if ($waitMs -gt $curIntMs) { $waitMs = $curIntMs }
                if ($waitMs -lt 10)        { $waitMs = 10 }
                if ($hasInFlightAsync -and $waitMs -gt 75) { $waitMs = 75 }
            }
            [void]$stateContainer.WakeEvent.WaitOne($waitMs)
        }
        } finally {
            if ($script:CoordLocalWorker) {
                $lw = $script:CoordLocalWorker
                $script:CoordLocalWorker = $null
                try { if ($lw.State) { $lw.State.IsStopping = $true } } catch {}
                try { if ($lw.WakeEvent) { [void]$lw.WakeEvent.Set() } } catch {}
                try {
                    if ($lw.Handle -and $lw.Handle.AsyncWaitHandle) {
                        [void]$lw.Handle.AsyncWaitHandle.WaitOne(500)
                    }
                    if ($lw.PowerShell -and $lw.Handle -and $lw.Handle.IsCompleted) {
                        [void]$lw.PowerShell.EndInvoke($lw.Handle)
                    }
                } catch {}
                try { if ($lw.PowerShell) { $lw.PowerShell.Dispose() } } catch {}
                try { if ($lw.Runspace) { $lw.Runspace.Close() } } catch {}
                try { if ($lw.Runspace) { $lw.Runspace.Dispose() } } catch {}
                try { if ($lw.WakeEvent) { $lw.WakeEvent.Dispose() } } catch {}
            }
            if ($pendingDialogConnects -and $pendingDialogConnects.Count -gt 0) {
                foreach ($dcKey in @($pendingDialogConnects.Keys)) {
                    $dc = $pendingDialogConnects[$dcKey]
                    $pendingDialogConnects.Remove($dcKey)
                    if (-not $dc) { continue }
                    $dc.Cancelled = $true
                    try { if ($dc.PowerShell) { [void]$dc.PowerShell.BeginStop($null, $null) } } catch {}
                    try {
                        if ($dc.Handle -and $dc.Handle.AsyncWaitHandle) {
                            [void]$dc.Handle.AsyncWaitHandle.WaitOne(300)
                        }
                        if ($dc.PowerShell -and $dc.Handle -and $dc.Handle.IsCompleted) {
                            $dcOut = $dc.PowerShell.EndInvoke($dc.Handle)
                            if ($dcOut -and $dcOut.Count -gt 0 -and $dcOut[0].Session) {
                                Remove-PSSession -Session $dcOut[0].Session -ErrorAction SilentlyContinue
                            }
                        }
                    } catch {}
                    try { if ($dc.PowerShell) { $dc.PowerShell.Dispose() } } catch {}
                    try { if ($dc.Runspace) { $dc.Runspace.Close() } } catch {}
                    try { if ($dc.Runspace) { $dc.Runspace.Dispose() } } catch {}
                }
            }
            if ($pendingConnects -and $pendingConnects.Count -gt 0) {
                foreach ($pcKey in @($pendingConnects.Keys)) {
                    $pc = $pendingConnects[$pcKey]
                    $pendingConnects.Remove($pcKey)
                    if (-not $pc) { continue }
                    $pc.Cancelled = $true
                    try { if ($pc.PowerShell) { [void]$pc.PowerShell.BeginStop($null, $null) } } catch {}
                    try {
                        if ($pc.Handle -and $pc.Handle.AsyncWaitHandle) {
                            [void]$pc.Handle.AsyncWaitHandle.WaitOne(300)
                        }
                        if ($pc.PowerShell -and $pc.Handle -and $pc.Handle.IsCompleted) {
                            $pcOut = $pc.PowerShell.EndInvoke($pc.Handle)
                            if ($pcOut -and $pcOut.Count -gt 0 -and $pcOut[0].Session) {
                                Remove-PSSession -Session $pcOut[0].Session -ErrorAction SilentlyContinue
                            }
                        }
                    } catch {}
                    try { if ($pc.PowerShell) { $pc.PowerShell.Dispose() } } catch {}
                    try { if ($pc.Runspace) { $pc.Runspace.Close() } } catch {}
                    try { if ($pc.Runspace) { $pc.Runspace.Dispose() } } catch {}
                }
            }
            if ($drainingConnects -and $drainingConnects.Count -gt 0) {
                for ($di = $drainingConnects.Count - 1; $di -ge 0; $di--) {
                    $dr = $drainingConnects[$di]
                    $drainingConnects.RemoveAt($di)
                    if (-not $dr) { continue }
                    $dr.Cancelled = $true
                    try { if ($dr.PowerShell) { [void]$dr.PowerShell.BeginStop($null, $null) } } catch {}
                    try {
                        if ($dr.Handle -and $dr.Handle.AsyncWaitHandle) {
                            [void]$dr.Handle.AsyncWaitHandle.WaitOne(300)
                        }
                        if ($dr.PowerShell -and $dr.Handle -and $dr.Handle.IsCompleted) {
                            $drOut = $dr.PowerShell.EndInvoke($dr.Handle)
                            if ($drOut -and $drOut.Count -gt 0 -and $drOut[0].Session) {
                                Remove-PSSession -Session $drOut[0].Session -ErrorAction SilentlyContinue
                            }
                        }
                    } catch {}
                    try { if ($dr.PowerShell) { $dr.PowerShell.Dispose() } } catch {}
                    $drRs = $dr.Runspace
                    try { if ($drRs) { $drRs.Close(); $drRs.Dispose() } } catch {}
                }
            }
            foreach ($sItem in $sessions.Values) {
                &$failSessionPendingJobs $sItem "Engine stopped."
                &$stopRemoteWorker $sItem
                &$stopSessionNetEtw $sItem
                &$disposeLocalSession $sItem
                if ($sItem.Session) {
                    Remove-PSSession -Session $sItem.Session -ErrorAction SilentlyContinue
                }
                &$disposeSessionOwner $sItem
            }
        }
    })

    [void]$ps.AddArgument($PSSession)
    [void]$ps.AddArgument($stateContainer)
    [void]$ps.AddArgument($collectorText)
    [void]$ps.AddArgument($inspectorText)
    [void]$ps.AddArgument($actionText)
    [void]$ps.AddArgument($IsLocal)
    [void]$ps.AddArgument($InitialTabId)
    [void]$ps.AddArgument($InitialConnectionConfig)
    [void]$ps.AddArgument($DormantTargets)
    [void]$ps.AddArgument($resolvedInitConnState)
    [void]$ps.AddArgument($InitialConnectionError)

    $asyncHandle = $ps.BeginInvoke()

    # Host UI State Dictionaries & Caches
    $summaryVmHolder = @{ Value = $SummaryViewModel }
    $processMap      = [System.Collections.Generic.Dictionary[int, Object]]::new()
    $servicesMap     = [System.Collections.Generic.Dictionary[string, Object]]::new()
    $pidServicesMap  = [System.Collections.Generic.Dictionary[int, System.Collections.Generic.List[string]]]::new()
    $iconCache       = @{}
    $iconPendingMap  = @{}
    $iconReqQueue    = [System.Collections.Concurrent.ConcurrentQueue[hashtable]]::new()
    $iconDoneQueue   = [System.Collections.Concurrent.ConcurrentQueue[hashtable]]::new()
    $iconWakeEv      = $stateContainer.IconWakeEvent
    $callbacks       = @{}
    $jss             = [System.Web.Script.Serialization.JavaScriptSerializer]::new()
    $jss.MaxJsonLength = 10485760

    # Background Off-UI-Thread Icon Extraction Worker (Frozen WPF BitmapSource is cross-thread agile; 0 ms UI-thread disk/AV stalls)
    $iconWorkerIss = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    $iconWorkerRs  = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace($iconWorkerIss)
    $iconWorkerRs.Open()
    $iconWorkerPs  = [System.Management.Automation.PowerShell]::Create()
    $iconWorkerPs.Runspace = $iconWorkerRs
    [void]$iconWorkerPs.AddScript({
        param($reqQ, $doneQ, $wakeEv, $state)
        Add-Type -AssemblyName System.Drawing -ErrorAction SilentlyContinue
        Add-Type -AssemblyName PresentationCore -ErrorAction SilentlyContinue
        Add-Type -AssemblyName WindowsBase -ErrorAction SilentlyContinue
        $drvLocalCache = @{}
        while (-not $state.IsStopping) {
            $req = $null
            while (-not $state.IsStopping -and $reqQ.TryDequeue([ref]$req)) {
                $k = [string]$req.Key
                $p = [string]$req.Path
                $bmpSrc = $null
                try {
                    # Strictly allow local drive-letter paths only (blocks UNC \\attacker\share and mapped Network drives -> zero outbound SMB/NTLMv2 coercion)
                    $isSafeLocalPath = (-not [string]::IsNullOrWhiteSpace($p)) -and
                        ($p.Length -ge 3) -and
                        (-not $p.StartsWith("\\")) -and
                        (-not $p.StartsWith("//")) -and
                        ($p[1] -eq ':') -and
                        ($p[2] -eq '\' -or $p[2] -eq '/')
                    if ($isSafeLocalPath) {
                        $drvLetter = $p.Substring(0, 1).ToUpperInvariant()
                        $isLocalDrv = $false
                        if ($drvLocalCache.ContainsKey($drvLetter)) {
                            $isLocalDrv = [bool]$drvLocalCache[$drvLetter]
                        } else {
                            try {
                                $dType = [System.IO.DriveInfo]::new($drvLetter).DriveType
                                $isLocalDrv = ($dType -ne [System.IO.DriveType]::Network -and $dType -ne [System.IO.DriveType]::Unknown -and $dType -ne [System.IO.DriveType]::NoRootDirectory)
                            } catch { $isLocalDrv = $false }
                            $drvLocalCache[$drvLetter] = $isLocalDrv
                        }
                        if ($isLocalDrv -and $req.IsRemote) {
                            # A remote path may only select a normal executable on the local Windows drive.
                            # Check parents in order so junctions and symlinks cannot redirect the lookup.
                            $windowsRoot = [System.IO.Path]::GetPathRoot([Environment]::SystemDirectory)
                            $isLocalDrv = $p.StartsWith($windowsRoot, [StringComparison]::OrdinalIgnoreCase) -and
                                $p.EndsWith('.exe', [StringComparison]::OrdinalIgnoreCase)
                            if ($isLocalDrv) {
                                $localPath = $windowsRoot
                                foreach ($part in $p.Substring(3).Split('\')) {
                                    if ($part -notmatch '^[^<>:"/\\|?*\x00-\x1F]+\z' -or $part -match '[. ]$' -or
                                        $part -match '^(?:CON|PRN|AUX|NUL|COM[0-9\u00b9\u00b2\u00b3]|LPT[0-9\u00b9\u00b2\u00b3]) *(?:\.|$)') {
                                        $isLocalDrv = $false
                                        break
                                    }
                                    $localPath = [System.IO.Path]::Combine($localPath, $part)
                                    if ([System.IO.File]::GetAttributes($localPath) -band [System.IO.FileAttributes]::ReparsePoint) {
                                        $isLocalDrv = $false
                                        break
                                    }
                                }
                            }
                        }
                        if ($isLocalDrv -and [System.IO.File]::Exists($p)) {
                            $ico = [System.Drawing.Icon]::ExtractAssociatedIcon($p)
                            if ($ico) {
                                try {
                                    $bmpSrc = [System.Windows.Interop.Imaging]::CreateBitmapSourceFromHIcon(
                                        $ico.Handle,
                                        [System.Windows.Int32Rect]::Empty,
                                        [System.Windows.Media.Imaging.BitmapSizeOptions]::FromWidthAndHeight(16, 16)
                                    )
                                    if ($bmpSrc -and $bmpSrc.CanFreeze) { $bmpSrc.Freeze() }
                                } finally {
                                    $ico.Dispose()
                                }
                            }
                        }
                    }
                } catch {}
                $doneQ.Enqueue(@{ Key = $k; Bmp = $bmpSrc })
            }
            if (-not $state.IsStopping) {
                [void]$wakeEv.WaitOne(250)
            }
        }
    }).AddArgument($iconReqQueue).AddArgument($iconDoneQueue).AddArgument($iconWakeEv).AddArgument($stateContainer)
    $iconWorkerHandle = $iconWorkerPs.BeginInvoke()

    $requestFullSync = {
        [System.Threading.Monitor]::Enter($stateContainer.SyncRoot)
        try {
            $stateContainer.ForceFullSync = $true
            $stateContainer.FullSyncGen   = [long]$stateContainer.FullSyncGen + 1L
        } finally {
            [System.Threading.Monitor]::Exit($stateContainer.SyncRoot)
        }
        [void]$stateContainer.WakeEvent.Set()
    }.GetNewClosure()

    $logPaneCtrl = if ($Window) { $Window.FindName("LogPane") } else { $null }

    $writeLogTextToConsole = {
        param([string]$text, [bool]$isWinMinimized = $false)
        if ($LogConsole -and -not [string]::IsNullOrEmpty($text)) {
            $atBottom = ($LogConsole.ViewportHeight -le 0) -or ($LogConsole.ExtentHeight -le $LogConsole.ViewportHeight) -or (($LogConsole.VerticalOffset + $LogConsole.ViewportHeight) -ge ($LogConsole.ExtentHeight - 24.0))
            $isPinned = [bool]$stateContainer.LogAutoScroll -and $atBottom
            try {
                $stateContainer.IsAppendingLog = $true
                if ($isPinned) {
                    if ($LogConsole.Text.Length -gt 72000) {
                        $LogConsole.Text = $LogConsole.Text.Substring($LogConsole.Text.Length - 48000)
                    }
                    $LogConsole.AppendText($text)
                    if ((-not $isWinMinimized) -and ($null -eq $logPaneCtrl -or $logPaneCtrl.Visibility -eq [System.Windows.Visibility]::Visible)) {
                        $LogConsole.ScrollToEnd()
                    }
                } else {
                    if ($LogConsole.Text.Length -gt 192000) {
                        $savedOffset = $LogConsole.VerticalOffset
                        $LogConsole.Text = $LogConsole.Text.Substring($LogConsole.Text.Length - 144000)
                        $LogConsole.ScrollToVerticalOffset([Math]::Max(0.0, $savedOffset - 1200.0))
                    }
                    $LogConsole.AppendText($text)
                }
            } finally {
                $stateContainer.IsAppendingLog = $false
            }
        }
    }.GetNewClosure()

    $appendLogSafe = {
        param([string]$text)
        $minFlag = ($null -ne $Window -and $Window.WindowState -eq [System.Windows.WindowState]::Minimized)
        &$writeLogTextToConsole $text $minFlag
    }.GetNewClosure()

    # Helper: Queue off-thread icon lookup on the UI host, including for WinRM rows.
    $queueProcessIcon = {
        param([Object]$vm)
        if ($null -eq $vm) { return }
        $exePath = [string]$vm.Path
        if ([string]::IsNullOrWhiteSpace($exePath) -or $exePath -eq "N/A") { return }
        if ($exePath.Length -lt 3 -or $exePath.StartsWith("\\") -or $exePath.StartsWith("//") -or $exePath[1] -ne ':' -or ($exePath[2] -ne '\' -and $exePath[2] -ne '/')) { return }
        $key = $exePath.ToLowerInvariant()
        $isRemote = -not [bool]$stateContainer.IsActiveTabLocal
        # Keep remote path validation independent of any cached local-tab result.
        if ($isRemote) { $key = 'remote:' + $key }
        if ($iconCache.ContainsKey($key)) {
            $cached = $iconCache[$key]
            if ($null -ne $cached -and ($cached -isnot [bool])) {
                $vm.SetIcon($cached)
            }
            return
        }
        $targetRec = @{ PID = [int]$vm.PID; CreateTime = [long]$vm.CreateTime; VM = $vm }
        if ($iconPendingMap.ContainsKey($key)) {
            [void]$iconPendingMap[$key].Add($targetRec)
            return
        }
        $waitList = [System.Collections.Generic.List[hashtable]]::new()
        [void]$waitList.Add($targetRec)
        $iconPendingMap[$key] = $waitList
        $iconReqQueue.Enqueue(@{ Key = $key; Path = $exePath; IsRemote = $isRemote })
        try { [void]$iconWakeEv.Set() } catch {}
    }.GetNewClosure()

    $drainResolvedIcons = {
        $item = $null
        $applied = 0
        while ($applied -lt 64 -and $iconDoneQueue.TryDequeue([ref]$item)) {
            $k   = [string]$item.Key
            $bmp = $item.Bmp
            if ($iconCache.Count -ge 512) { $iconCache.Clear() }
            $iconCache[$k] = if ($null -ne $bmp) { $bmp } else { $false }
            if ($iconPendingMap.ContainsKey($k)) {
                $waiters = $iconPendingMap[$k]
                $iconPendingMap.Remove($k)
                if ($null -ne $bmp) {
                    foreach ($w in $waiters) {
                        $wpid = [int]$w.PID
                        if ($processMap.ContainsKey($wpid)) {
                            $curVm = $processMap[$wpid]
                            if ([Object]::ReferenceEquals($curVm, $w.VM) -and [long]$curVm.CreateTime -eq [long]$w.CreateTime) {
                                $curVm.SetIcon($bmp)
                            }
                        }
                    }
                }
            }
            $applied++
        }
    }.GetNewClosure()

    $clearIconPending = {
        $iconPendingMap.Clear()
    }.GetNewClosure()

    $iconDrainTimer = [System.Windows.Threading.DispatcherTimer]::new([System.Windows.Threading.DispatcherPriority]::Background, $Window.Dispatcher)
    $iconDrainTimer.Interval = [TimeSpan]::FromMilliseconds(40)
    $iconDrainTimer.add_Tick({
        & $drainResolvedIcons
        if ($iconPendingMap.Count -eq 0 -and $iconDoneQueue.IsEmpty) {
            $iconDrainTimer.Stop()
        }
    }.GetNewClosure())

    # Helper: Reconcile ObservableCollection In-Place Without .Clear()
    $reconcileCollection = {
        param(
            [System.Collections.ObjectModel.ObservableCollection[Object]]$collection,
            [System.Collections.Generic.List[Object]]$desiredList,
            [System.Windows.Controls.DataGrid]$grid
        )

        # Fast-path: if count and reference order are identical, exit with zero allocations or collection mutations
        if ($collection.Count -eq $desiredList.Count) {
            $allSame = $true
            for ($i = 0; $i -lt $desiredList.Count; $i++) {
                if (-not [Object]::ReferenceEquals($collection[$i], $desiredList[$i])) {
                    $allSame = $false
                    break
                }
            }
            if ($allSame) { return }
        }

        $savedPrimary = $null
        $savedCurrent = $null
        $savedMulti = $null
        $isMultiGrid = $false
        if ($grid) {
            $savedPrimary = $grid.SelectedItem
            $savedCurrent = $grid.CurrentItem
            if ($grid.SelectionMode -ne [System.Windows.Controls.DataGridSelectionMode]::Single -and $null -ne $grid.SelectedItems -and $grid.SelectedItems.Count -gt 0) {
                $isMultiGrid = $true
                $savedMulti = [System.Collections.Generic.List[Object]]::new($grid.SelectedItems.Count)
                foreach ($selObj in @($grid.SelectedItems)) {
                    if ($null -ne $selObj) { [void]$savedMulti.Add($selObj) }
                }
            }
        }

        $n = $desiredList.Count
        $desiredIndex = [System.Collections.Generic.Dictionary[Object, int]]::new($n)
        for ($i = 0; $i -lt $n; $i++) {
            $desiredIndex[$desiredList[$i]] = $i
        }

        # Bulk-reorder fast path: atomic silent-swap + Replace avoids WPF VirtualizingStackPanel Move() container churn
        $usedAtomicReplace = $false
        if ($n -gt 0 -and $collection.Count -gt 0 -and (-not [bool]$stateContainer.IsTreeMode) -and ($null -ne $collection.PSObject.Methods['ReplaceOrder'])) {
            $diffSlots = 0
            $commonCnt = [Math]::Min($collection.Count, $n)
            for ($i = 0; $i -lt $commonCnt; $i++) {
                if (-not [Object]::ReferenceEquals($collection[$i], $desiredList[$i])) {
                    $diffSlots++
                    if ($diffSlots -gt 4) { break }
                }
            }
            if ($diffSlots -gt 4) {
                $collection.ReplaceOrder($desiredList)
                $usedAtomicReplace = $true
            }
        }

        if (-not $usedAtomicReplace) {
            # 1. Remove items no longer in desiredList (back-to-front)
            for ($i = $collection.Count - 1; $i -ge 0; $i--) {
                if (-not $desiredIndex.ContainsKey($collection[$i])) {
                    $collection.RemoveAt($i)
                }
            }

            # 2. Align order with desiredList using Exact (M - LIS) minimal moves
            $m = $collection.Count
            if ($m -eq 0) {
                for ($i = 0; $i -lt $n; $i++) {
                    $collection.Add($desiredList[$i])
                }
            } elseif ($n -gt 0) {
                $pos = [int[]]::new($m)
                for ($i = 0; $i -lt $m; $i++) {
                    $pos[$i] = $desiredIndex[$collection[$i]]
                }

                $tails   = [int[]]::new($m)
                $tailIdx = [int[]]::new($m)
                $prev    = [int[]]::new($m)
                $lisLen  = 0
                for ($i = 0; $i -lt $m; $i++) {
                    $x  = $pos[$i]
                    $lo = 0
                    $hi = $lisLen
                    while ($lo -lt $hi) {
                        $mid = ($lo + $hi) -shr 1
                        if ($tails[$mid] -lt $x) { $lo = $mid + 1 } else { $hi = $mid }
                    }
                    $tails[$lo]   = $x
                    $tailIdx[$lo] = $i
                    $prev[$i]     = if ($lo -gt 0) { $tailIdx[$lo - 1] } else { -1 }
                    if ($lo -eq $lisLen) { $lisLen++ }
                }

                $keepSet = [System.Collections.Generic.HashSet[Object]]::new()
                $k = if ($lisLen -gt 0) { $tailIdx[$lisLen - 1] } else { -1 }
                while ($k -ge 0) {
                    [void]$keepSet.Add($collection[$k])
                    $k = $prev[$k]
                }

                for ($i = 0; $i -lt $n; $i++) {
                    $want = $desiredList[$i]
                    if ($keepSet.Contains($want)) { continue }

                    $curIdx = $collection.IndexOf($want)
                    if ($i -eq 0) {
                        if ($curIdx -lt 0) {
                            $collection.Insert(0, $want)
                        } elseif ($curIdx -ne 0) {
                            $collection.Move($curIdx, 0)
                        }
                    } else {
                        $anchorIdx = $collection.IndexOf($desiredList[$i - 1])
                        if ($curIdx -lt 0) {
                            $collection.Insert($anchorIdx + 1, $want)
                        } else {
                            $targetIdx = if ($curIdx -lt $anchorIdx) { $anchorIdx } else { $anchorIdx + 1 }
                            if ($curIdx -ne $targetIdx) {
                                $collection.Move($curIdx, $targetIdx)
                            }
                        }
                    }
                }
            }
        }

        if ($grid -and ($isMultiGrid -or $null -ne $savedPrimary)) {
            if ($isMultiGrid -and $savedMulti -and $savedMulti.Count -gt 0) {
                $surviving = [System.Collections.Generic.List[Object]]::new()
                $survivingSet = [System.Collections.Generic.HashSet[Object]]::new()
                foreach ($s in $savedMulti) {
                    if ($desiredIndex.ContainsKey($s) -and $survivingSet.Add($s)) {
                        [void]$surviving.Add($s)
                    }
                }

                $currSel = $grid.SelectedItems
                $needsRestore = ($currSel.Count -ne $surviving.Count)
                if (-not $needsRestore) {
                    foreach ($s in $surviving) {
                        if (-not $currSel.Contains($s)) {
                            $needsRestore = $true
                            break
                        }
                    }
                }

                if ($needsRestore) {
                    for ($si = $currSel.Count - 1; $si -ge 0; $si--) {
                        $curItem = $currSel[$si]
                        if (-not $survivingSet.Contains($curItem)) {
                            $currSel.RemoveAt($si)
                        }
                    }
                    foreach ($s in $surviving) {
                        if (-not $currSel.Contains($s)) {
                            [void]$currSel.Add($s)
                        }
                    }
                }
            } elseif ($savedPrimary -and $desiredIndex.ContainsKey($savedPrimary) -and $grid.SelectedItem -ne $savedPrimary) {
                $grid.SelectedItem = $savedPrimary
            }
            if ($null -ne $savedCurrent -and $desiredIndex.ContainsKey($savedCurrent) -and -not [Object]::ReferenceEquals($grid.CurrentItem, $savedCurrent)) {
                try { $grid.CurrentItem = $savedCurrent } catch {}
            }
        }
    }.GetNewClosure()

    # Core View Builder (Tree-Grid & Flat List + Ancestor-Preserving Filter + Sibling Sort)
    $gridProcesses = $Window.FindName("GridProcesses")
    $txtMatchCount = $Window.FindName("TxtMatchCount")

    $treeCpuVisited    = [System.Collections.Generic.HashSet[int]]::new()
    $activeTreePids    = [System.Collections.Generic.HashSet[int]]::new()
    $touchedTreePids   = [System.Collections.Generic.HashSet[int]]::new()
    $treeCpuTabHolder  = @{ TabId = [string]$InitialTabId }
    $recalculateTreeCpu = {
        $curTreeTab = [string]$stateContainer.ActiveTabId
        if ($treeCpuTabHolder.TabId -ne $curTreeTab) {
            $treeCpuTabHolder.TabId = $curTreeTab
            $activeTreePids.Clear()
            foreach ($tVmSeed in $processMap.Values) {
                if ($tVmSeed.TreeCPU -gt 0.0 -or $tVmSeed.TreeNetRxBps -gt 0L -or $tVmSeed.TreeNetTxBps -gt 0L -or $tVmSeed.TreeIoReadBps -gt 0L -or $tVmSeed.TreeIoWriteBps -gt 0L) {
                    [void]$activeTreePids.Add($tVmSeed.PID)
                }
            }
        }
        $netTreeActive = ([int]$stateContainer.NetEtwCap -eq 1)
        $touchedTreePids.Clear()
        foreach ($prevPid in $activeTreePids) {
            if ($processMap.ContainsKey($prevPid)) {
                $pVmPrev = $processMap[$prevPid]
                $pVmPrev.PendingTreeCPU = 0.0
                $pVmPrev.PendingTreeIoRead = 0L
                $pVmPrev.PendingTreeIoWrite = 0L
                if ($netTreeActive) {
                    $pVmPrev.PendingTreeNetRx = 0L
                    $pVmPrev.PendingTreeNetTx = 0L
                }
                [void]$touchedTreePids.Add($prevPid)
            }
        }
        $activeTreePids.Clear()

        foreach ($vm in $processMap.Values) {
            $ownCpu = $vm.CPU
            $ownRx  = if ($netTreeActive) { $vm.NetRxBps } else { 0L }
            $ownTx  = if ($netTreeActive) { $vm.NetTxBps } else { 0L }
            $ownIoR = $vm.IoReadBps
            $ownIoW = $vm.IoWriteBps
            if ($ownCpu -le 0.0 -and $ownRx -le 0L -and $ownTx -le 0L -and $ownIoR -le 0L -and $ownIoW -le 0L) { continue }

            $selfPid = $vm.PID
            if ($touchedTreePids.Add($selfPid)) {
                $vm.PendingTreeCPU = 0.0
                $vm.PendingTreeIoRead = 0L
                $vm.PendingTreeIoWrite = 0L
                if ($netTreeActive) { $vm.PendingTreeNetRx = 0L; $vm.PendingTreeNetTx = 0L }
            }
            if ($ownCpu -gt 0.0) { $vm.PendingTreeCPU += $ownCpu }
            if ($ownIoR -gt 0L)  { $vm.PendingTreeIoRead += $ownIoR }
            if ($ownIoW -gt 0L)  { $vm.PendingTreeIoWrite += $ownIoW }
            if ($netTreeActive) {
                if ($ownRx -gt 0L) { $vm.PendingTreeNetRx += $ownRx }
                if ($ownTx -gt 0L) { $vm.PendingTreeNetTx += $ownTx }
            }

            $treeCpuVisited.Clear()
            [void]$treeCpuVisited.Add($selfPid)
            $curr = $vm
            $guard = 0
            while ($curr.ParentPID -gt 0 -and $curr.ParentPID -ne $curr.PID -and $processMap.ContainsKey($curr.ParentPID) -and $guard -lt 64) {
                $pPid = $curr.ParentPID
                if (-not $treeCpuVisited.Add($pPid)) { break }
                $parentVm = $processMap[$pPid]
                if ($parentVm.CreateTime -gt 0 -and $curr.CreateTime -gt 0 -and $parentVm.CreateTime -gt $curr.CreateTime) {
                    break
                }
                if ($touchedTreePids.Add($pPid)) {
                    $parentVm.PendingTreeCPU = 0.0
                    $parentVm.PendingTreeIoRead = 0L
                    $parentVm.PendingTreeIoWrite = 0L
                    if ($netTreeActive) { $parentVm.PendingTreeNetRx = 0L; $parentVm.PendingTreeNetTx = 0L }
                }
                if ($ownCpu -gt 0.0) { $parentVm.PendingTreeCPU += $ownCpu }
                if ($ownIoR -gt 0L)  { $parentVm.PendingTreeIoRead += $ownIoR }
                if ($ownIoW -gt 0L)  { $parentVm.PendingTreeIoWrite += $ownIoW }
                if ($netTreeActive) {
                    if ($ownRx -gt 0L) { $parentVm.PendingTreeNetRx += $ownRx }
                    if ($ownTx -gt 0L) { $parentVm.PendingTreeNetTx += $ownTx }
                }
                $curr = $parentVm
                $guard++
            }
        }

        foreach ($tPid in $touchedTreePids) {
            if (-not $processMap.ContainsKey($tPid)) { continue }
            $vm = $processMap[$tPid]
            $clampedCpu = [Math]::Max(0.0, [Math]::Min(100.0, [Math]::Round($vm.PendingTreeCPU, 2)))
            if ($vm.TreeCPU -ne $clampedCpu) {
                $vm.UpdateTreeCpu($clampedCpu)
            }
            $hasTreeNet = $false
            if ($netTreeActive) {
                if ($vm.TreeNetRxBps -ne $vm.PendingTreeNetRx -or $vm.TreeNetTxBps -ne $vm.PendingTreeNetTx) {
                    $vm.UpdateTreeNetwork($vm.PendingTreeNetRx, $vm.PendingTreeNetTx)
                }
                $hasTreeNet = ($vm.TreeNetRxBps -gt 0L -or $vm.TreeNetTxBps -gt 0L)
            }
            if ($vm.TreeIoReadBps -ne $vm.PendingTreeIoRead -or $vm.TreeIoWriteBps -ne $vm.PendingTreeIoWrite) {
                $vm.UpdateTreeIo($vm.PendingTreeIoRead, $vm.PendingTreeIoWrite)
            }
            $hasTreeIo = ($vm.TreeIoReadBps -gt 0L -or $vm.TreeIoWriteBps -gt 0L)
            if ($clampedCpu -gt 0.0 -or $hasTreeNet -or $hasTreeIo) {
                [void]$activeTreePids.Add($tPid)
            }
        }
    }.GetNewClosure()

    $procEmptyOverlay    = $Window.FindName("ProcEmptyStateOverlay")
    $txtProcEmptyTitle   = $Window.FindName("TxtProcEmptyTitle")
    $txtProcEmptyHint    = $Window.FindName("TxtProcEmptyHint")
    $procLoadingOverlay  = $Window.FindName("ProcLoadingOverlay")
    $txtProcLoadingTitle = $Window.FindName("TxtProcLoadingTitle")
    $txtProcLoadingHint  = $Window.FindName("TxtProcLoadingHint")
    $pbProcLoading       = $Window.FindName("PbProcLoading")
    $loadingUiCache      = @{ Vis = $null; Title = ""; Hint = ""; PbVis = $null }

    $syncProcLoadingOverlay = {
        if (-not $procLoadingOverlay) { return }
        if ($processMap.Count -gt 0) {
            if ($loadingUiCache.Vis -ne [System.Windows.Visibility]::Collapsed) {
                $loadingUiCache.Vis = [System.Windows.Visibility]::Collapsed
                $procLoadingOverlay.Visibility = [System.Windows.Visibility]::Collapsed
            }
            return
        }

        $cState  = [string]$stateContainer.ConnectionState
        $tName   = if ($stateContainer.TargetDisplayName) { [string]$stateContainer.TargetDisplayName } else { "host" }
        $isPau   = [bool]$stateContainer.IsPaused
        $lastErr = if ($stateContainer.LastErr) { [string]$stateContainer.LastErr } else { "" }

        $title = "Loading process snapshot..."
        $hint  = "Waiting for initial telemetry from $tName."
        if ($cState -eq "NotConnected") {
            $title = "Host tab is not connected"
            $hint  = "Click this tab or use File > Reconnect Active Host to establish a WinRM session to $tName."
        } elseif ($cState -eq "Connecting") {
            $title = "Connecting to $tName..."
            $hint  = "Establishing WinRM session and initializing fileless telemetry collector."
        } elseif ($cState -eq "Reconnecting") {
            $title = "Reconnecting to $tName..."
            $hint  = "Attempting automatic WinRM session recovery."
        } elseif ($cState -eq "Disconnected") {
            $title = "Disconnected from $tName"
            $hint  = if (-not [string]::IsNullOrWhiteSpace($lastErr)) { $lastErr } else { "Use File > Reconnect Active Host or Ctrl+K to reconnect." }
        } elseif ($isPau) {
            $title = "Telemetry polling is paused"
            $hint  = "Press Space or F5 to resume and load the initial process snapshot from $tName."
        }

        $showPb = (-not $isPau) -and ($cState -notin @("NotConnected", "Disconnected"))
        $wantPbVis = if ($showPb) { [System.Windows.Visibility]::Visible } else { [System.Windows.Visibility]::Collapsed }
        if ($pbProcLoading -and $loadingUiCache.PbVis -ne $wantPbVis) {
            $loadingUiCache.PbVis = $wantPbVis
            $pbProcLoading.Visibility = $wantPbVis
        }
        if ($loadingUiCache.Vis -ne [System.Windows.Visibility]::Visible) {
            $loadingUiCache.Vis = [System.Windows.Visibility]::Visible
            $procLoadingOverlay.Visibility = [System.Windows.Visibility]::Visible
        }
        if ($txtProcLoadingTitle -and $loadingUiCache.Title -ne $title) {
            $loadingUiCache.Title = $title
            $txtProcLoadingTitle.Text = $title
        }
        if ($txtProcLoadingHint -and $loadingUiCache.Hint -ne $hint) {
            $loadingUiCache.Hint = $hint
            $txtProcLoadingHint.Text = $hint
        }
    }.GetNewClosure()

    $procFilterCache = @{ Text = ""; Parsed = $null }
    $fnParseFilter   = (Get-Command ConvertFrom-PSRPMFilterQuery -ErrorAction SilentlyContinue).ScriptBlock
    $fnTestFilter    = (Get-Command Test-PSRPMFilterQuery -ErrorAction SilentlyContinue).ScriptBlock

    $updateViewCollections = {
        & $recalculateTreeCpu
        $isTreeMode = [bool]$stateContainer.IsTreeMode
        $sortProp   = [string]$stateContainer.SortProperty
        if (-not $sortProp) { $sortProp = "PID" }
        $sortDesc   = [bool]$stateContainer.SortDescending
        $filterTxt  = ([string]$stateContainer.FilterText).Trim()
        $catFilter  = ([string]$stateContainer.CategoryFilter).Trim()
        $hasFilter  = ($filterTxt.Length -gt 0) -or ($catFilter.Length -gt 0)

        # 1. Determine Filter Matches & Ancestor Chain
        $directMatches = [System.Collections.Generic.HashSet[int]]::new()
        $ancestorSet   = [System.Collections.Generic.HashSet[int]]::new()

        if ($hasFilter) {
            $parsedQ = $null
            if ($filterTxt.Length -gt 0) {
                if ($procFilterCache.Text -ceq $filterTxt) {
                    $parsedQ = $procFilterCache.Parsed
                } else {
                    $parsedQ = if ($fnParseFilter) { & $fnParseFilter $filterTxt } else { $null }
                    $procFilterCache.Text   = $filterTxt
                    $procFilterCache.Parsed = $parsedQ
                }
            }

            foreach ($kvp in $processMap.GetEnumerator()) {
                $vm = $kvp.Value

                $isMatch = $true
                if ($catFilter.Length -gt 0 -and $vm.Category -ne $catFilter) {
                    $isMatch = $false
                }
                if ($isMatch -and $null -ne $parsedQ) {
                    $isMatch = (& $fnTestFilter $parsedQ $vm "Process")
                }
                if ($isMatch) {
                    [void]$directMatches.Add($vm.PID)
                }
            }

            if ($isTreeMode) {
                foreach ($matchPid in $directMatches) {
                    $curr = $processMap[$matchPid]
                    $guard = 0
                    while ($curr -and $curr.ParentPID -gt 0 -and $processMap.ContainsKey($curr.ParentPID) -and $curr.ParentPID -ne $curr.PID -and $guard -lt 64) {
                        $parentVm = $processMap[$curr.ParentPID]
                        if ($parentVm.CreateTime -gt 0 -and $curr.CreateTime -gt 0 -and $parentVm.CreateTime -gt $curr.CreateTime) {
                            break
                        }
                        if (-not $directMatches.Contains($parentVm.PID)) {
                            [void]$ancestorSet.Add($parentVm.PID)
                        }
                        $curr = $parentVm
                        $guard++
                    }
                }
            }
        }

        if ($txtMatchCount) {
            $newMatchTxt = if ($hasFilter) { "$($directMatches.Count)/$($processMap.Count)" } else { "$($processMap.Count)" }
            if ($txtMatchCount.Text -ne $newMatchTxt) {
                $txtMatchCount.Text = $newMatchTxt
            }
        }

        # Fast Array.Sort helper (avoids PowerShell pipeline Sort-Object overhead)
        $isNumericSort = $sortProp -in @("PID", "ParentPID", "SessionId", "BasePriority", "CreateTime", "CPU", "TreeCPU", "PeakCPU", "CPUDelta", "MemoryBytes", "PrivateBytes", "PeakPrivateBytes", "PrivateBytesDelta", "MemoryDelta", "Threads", "Handles", "NetRxBps", "NetTxBps", "NetTotalBps", "TreeNetRxBps", "TreeNetTxBps", "TreeNetTotalBps", "IoTotalBps", "TreeIoTotalBps", "IoReadBps", "IoWriteBps", "PageFaultsPerSec")
        $cpuDeadband = if ($stateContainer.ContainsKey('CpuSortDeadband')) { [double]$stateContainer.CpuSortDeadband } else { 0.0 }
        $sortNodes = {
            param($list)
            $cnt = $list.Count
            if ($cnt -le 1) { return $list }
            $arr = $list.ToArray()
            if ($sortProp -eq "CreateTime") {
                # Exact 64-bit integer FILETIME sort (avoids 53-bit IEEE-754 double precision loss)
                $lKeys = [long[]]::new($cnt)
                if ($sortDesc) {
                    for ($idx = 0; $idx -lt $cnt; $idx++) { $lKeys[$idx] = -[long]$arr[$idx].CreateTime }
                } else {
                    for ($idx = 0; $idx -lt $cnt; $idx++) { $lKeys[$idx] = [long]$arr[$idx].CreateTime }
                }
                [Array]::Sort([Array]$lKeys, [Array]$arr)
                $idx = 0
                while ($idx -lt ($cnt - 1)) {
                    $j = $idx + 1
                    while ($j -lt $cnt -and $lKeys[$j] -eq $lKeys[$idx]) { $j++ }
                    $runLen = $j - $idx
                    if ($runLen -gt 1) {
                        $subItems = [Object[]]::new($runLen)
                        $subPids  = [int[]]::new($runLen)
                        for ($s = 0; $s -lt $runLen; $s++) {
                            $subItems[$s] = $arr[$idx + $s]
                            $subPids[$s]  = [int]$subItems[$s].PID
                        }
                        [Array]::Sort([Array]$subPids, [Array]$subItems)
                        for ($s = 0; $s -lt $runLen; $s++) {
                            $arr[$idx + $s] = $subItems[$s]
                        }
                    }
                    $idx = $j
                }
            } elseif ($isNumericSort) {
                $keys = [double[]]::new($cnt)
                $sign = if ($sortDesc) { -1.0 } else { 1.0 }
                switch ($sortProp) {
                    "PID"               { for ($idx = 0; $idx -lt $cnt; $idx++) { $keys[$idx] = $sign * [double]$arr[$idx].PID } }
                    "ParentPID"         { for ($idx = 0; $idx -lt $cnt; $idx++) { $keys[$idx] = $sign * [double]$arr[$idx].ParentPID } }
                    "SessionId"         { for ($idx = 0; $idx -lt $cnt; $idx++) { $keys[$idx] = $sign * [double]$arr[$idx].SessionId } }
                    "BasePriority"      { for ($idx = 0; $idx -lt $cnt; $idx++) { $keys[$idx] = $sign * [double]$arr[$idx].BasePriority } }
                    "CreateTime"        { for ($idx = 0; $idx -lt $cnt; $idx++) { $keys[$idx] = $sign * [double]$arr[$idx].CreateTime } }
                    "CPU"               {
                        for ($idx = 0; $idx -lt $cnt; $idx++) {
                            $cv = [double]$arr[$idx].CPU
                            if ($cpuDeadband -gt 0.0 -and $cv -lt $cpuDeadband) { $cv = 0.0 }
                            $keys[$idx] = ($sign * $cv) + ([double]$arr[$idx].PID * 1e-9)
                        }
                    }
                    "TreeCPU"           {
                        for ($idx = 0; $idx -lt $cnt; $idx++) {
                            $cv = [double]$arr[$idx].TreeCPU
                            if ($cpuDeadband -gt 0.0 -and $cv -lt $cpuDeadband) { $cv = 0.0 }
                            $keys[$idx] = ($sign * $cv) + ([double]$arr[$idx].PID * 1e-9)
                        }
                    }
                    "PeakCPU"           { for ($idx = 0; $idx -lt $cnt; $idx++) { $keys[$idx] = $sign * [double]$arr[$idx].PeakCPU } }
                    "CPUDelta"          { for ($idx = 0; $idx -lt $cnt; $idx++) { $keys[$idx] = $sign * [double]$arr[$idx].CPUDelta } }
                    "Threads"           { for ($idx = 0; $idx -lt $cnt; $idx++) { $keys[$idx] = ($sign * [double]$arr[$idx].Threads) + ([double]$arr[$idx].PID * 1e-9) } }
                    "Handles"           { for ($idx = 0; $idx -lt $cnt; $idx++) { $keys[$idx] = ($sign * [double]$arr[$idx].Handles) + ([double]$arr[$idx].PID * 1e-9) } }
                    "NetTotalBps"       { for ($idx = 0; $idx -lt $cnt; $idx++) { $keys[$idx] = $sign * [double]$arr[$idx].NetTotalBps } }
                    "TreeNetTotalBps"   { for ($idx = 0; $idx -lt $cnt; $idx++) { $keys[$idx] = $sign * [double]$arr[$idx].TreeNetTotalBps } }
                    "NetRxBps"          { for ($idx = 0; $idx -lt $cnt; $idx++) { $keys[$idx] = $sign * [double]$arr[$idx].NetRxBps } }
                    "NetTxBps"          { for ($idx = 0; $idx -lt $cnt; $idx++) { $keys[$idx] = $sign * [double]$arr[$idx].NetTxBps } }
                    "TreeNetRxBps"      { for ($idx = 0; $idx -lt $cnt; $idx++) { $keys[$idx] = $sign * [double]$arr[$idx].TreeNetRxBps } }
                    "TreeNetTxBps"      { for ($idx = 0; $idx -lt $cnt; $idx++) { $keys[$idx] = $sign * [double]$arr[$idx].TreeNetTxBps } }
                    "IoTotalBps"        { for ($idx = 0; $idx -lt $cnt; $idx++) { $keys[$idx] = $sign * [double]$arr[$idx].IoTotalBps } }
                    "TreeIoTotalBps"    { for ($idx = 0; $idx -lt $cnt; $idx++) { $keys[$idx] = $sign * [double]$arr[$idx].TreeIoTotalBps } }
                    "IoReadBps"         { for ($idx = 0; $idx -lt $cnt; $idx++) { $keys[$idx] = $sign * [double]$arr[$idx].IoReadBps } }
                    "IoWriteBps"        { for ($idx = 0; $idx -lt $cnt; $idx++) { $keys[$idx] = $sign * [double]$arr[$idx].IoWriteBps } }
                    "PageFaultsPerSec"  { for ($idx = 0; $idx -lt $cnt; $idx++) { $keys[$idx] = $sign * [double]$arr[$idx].PageFaultsPerSec } }
                    "MemoryBytes"       { for ($idx = 0; $idx -lt $cnt; $idx++) { $keys[$idx] = $sign * [double]$arr[$idx].MemoryBytes } }
                    "PrivateBytes"      { for ($idx = 0; $idx -lt $cnt; $idx++) { $keys[$idx] = $sign * [double]$arr[$idx].PrivateBytes } }
                    "PeakPrivateBytes"  { for ($idx = 0; $idx -lt $cnt; $idx++) { $keys[$idx] = $sign * [double]$arr[$idx].PeakPrivateBytes } }
                    "PrivateBytesDelta" { for ($idx = 0; $idx -lt $cnt; $idx++) { $keys[$idx] = $sign * [double]$arr[$idx].PrivateBytesDelta } }
                    "MemoryDelta"       { for ($idx = 0; $idx -lt $cnt; $idx++) { $keys[$idx] = $sign * [double]$arr[$idx].MemoryDelta } }
                    default             { for ($idx = 0; $idx -lt $cnt; $idx++) { $keys[$idx] = $sign * [double]$arr[$idx].PID } }
                }
                [Array]::Sort([Array]$keys, [Array]$arr)
                if ($sortProp -notin @("PID", "CPU", "TreeCPU", "Threads", "Handles")) {
                    $idx = 0
                    while ($idx -lt ($cnt - 1)) {
                        $j = $idx + 1
                        while ($j -lt $cnt -and $keys[$j] -eq $keys[$idx]) { $j++ }
                        $runLen = $j - $idx
                        if ($runLen -gt 1) {
                            $subItems = [Object[]]::new($runLen)
                            $subPids  = [int[]]::new($runLen)
                            for ($s = 0; $s -lt $runLen; $s++) {
                                $subItems[$s] = $arr[$idx + $s]
                                $subPids[$s]  = [int]$subItems[$s].PID
                            }
                            [Array]::Sort([Array]$subPids, [Array]$subItems)
                            for ($s = 0; $s -lt $runLen; $s++) {
                                $arr[$idx + $s] = $subItems[$s]
                            }
                        }
                        $idx = $j
                    }
                }
            } else {
                $keys = [string[]]::new($cnt)
                switch ($sortProp) {
                    "Name"        { for ($idx = 0; $idx -lt $cnt; $idx++) { $keys[$idx] = [string]$arr[$idx].Name } }
                    "Description" { for ($idx = 0; $idx -lt $cnt; $idx++) { $keys[$idx] = [string]$arr[$idx].Description } }
                    "CompanyName" { for ($idx = 0; $idx -lt $cnt; $idx++) { $keys[$idx] = [string]$arr[$idx].CompanyName } }
                    "User"        { for ($idx = 0; $idx -lt $cnt; $idx++) { $keys[$idx] = [string]$arr[$idx].UserDisplay } }
                    default       { for ($idx = 0; $idx -lt $cnt; $idx++) { $keys[$idx] = [string]$arr[$idx].$sortProp } }
                }
                [Array]::Sort([Array]$keys, [Array]$arr, [System.StringComparer]::OrdinalIgnoreCase)
                if ($sortDesc) {
                    [Array]::Reverse([Array]$keys)
                    [Array]::Reverse([Array]$arr)
                }
                $idx = 0
                while ($idx -lt ($cnt - 1)) {
                    $j = $idx + 1
                    while ($j -lt $cnt -and [string]::Equals($keys[$j], $keys[$idx], [System.StringComparison]::OrdinalIgnoreCase)) { $j++ }
                    $runLen = $j - $idx
                    if ($runLen -gt 1) {
                        $subItems = [Object[]]::new($runLen)
                        $subPids  = [int[]]::new($runLen)
                        for ($s = 0; $s -lt $runLen; $s++) {
                            $subItems[$s] = $arr[$idx + $s]
                            $subPids[$s]  = [int]$subItems[$s].PID
                        }
                        [Array]::Sort([Array]$subPids, [Array]$subItems)
                        for ($s = 0; $s -lt $runLen; $s++) {
                            $arr[$idx + $s] = $subItems[$s]
                        }
                    }
                    $idx = $j
                }
            }
            return $arr
        }

        $desiredList = [System.Collections.Generic.List[Object]]::new($processMap.Count)

        if ($isTreeMode) {
            # 2. Build Validated Parent-Child Hierarchy (CreationTime Checked - Tree Mode Only)
            $roots = [System.Collections.Generic.List[Object]]::new()
            $childrenMap = [System.Collections.Generic.Dictionary[int, System.Collections.Generic.List[Object]]]::new()

            foreach ($kvp in $processMap.GetEnumerator()) {
                $vm = $kvp.Value
                $pidVal = $vm.PID
                if ($hasFilter) {
                    if (-not $directMatches.Contains($pidVal) -and -not $ancestorSet.Contains($pidVal)) {
                        continue
                    }
                }

                $pPid = $vm.ParentPID
                $validParent = $false
                if ($pPid -gt 0 -and $pPid -ne $pidVal -and $processMap.ContainsKey($pPid)) {
                    $pVm = $processMap[$pPid]
                    if (-not $hasFilter -or $directMatches.Contains($pPid) -or $ancestorSet.Contains($pPid)) {
                        if ($pVm.CreateTime -le 0 -or $vm.CreateTime -le 0 -or $pVm.CreateTime -le $vm.CreateTime) {
                            $validParent = $true
                        }
                    }
                }

                if ($validParent) {
                    if (-not $childrenMap.ContainsKey($pPid)) {
                        $childrenMap[$pPid] = [System.Collections.Generic.List[Object]]::new()
                    }
                    $childrenMap[$pPid].Add($vm)
                } else {
                    $roots.Add($vm)
                }
            }

            # Reconcile vm.Children in-place only when membership changes (zero .Clear() calls)
            foreach ($kvp in $processMap.GetEnumerator()) {
                $pVm = $kvp.Value
                if (-not $childrenMap.ContainsKey($kvp.Key)) {
                    for ($ci = $pVm.Children.Count - 1; $ci -ge 0; $ci--) {
                        $pVm.Children.RemoveAt($ci)
                    }
                } else {
                    $newKids = $childrenMap[$kvp.Key]
                    $same = ($pVm.Children.Count -eq $newKids.Count)
                    if ($same) {
                        for ($ci = 0; $ci -lt $newKids.Count; $ci++) {
                            if (-not [Object]::ReferenceEquals($pVm.Children[$ci], $newKids[$ci])) {
                                $same = $false
                                break
                            }
                        }
                    }
                    if (-not $same) {
                        for ($ci = $pVm.Children.Count - 1; $ci -ge 0; $ci--) {
                            $pVm.Children.RemoveAt($ci)
                        }
                        foreach ($nk in $newKids) {
                            [void]$pVm.Children.Add($nk)
                        }
                    }
                }
            }

            $treeNewestFirst = [bool]$stateContainer.TreeSortNewestFirst
            $sortTreeLevel = {
                param($list)
                if (-not $treeNewestFirst) {
                    return (&$sortNodes $list)
                }
                $cnt = $list.Count
                if ($cnt -le 1) { return $list }
                $arr = $list.ToArray()
                $ctKeys = [long[]]::new($cnt)
                for ($idx = 0; $idx -lt $cnt; $idx++) {
                    $ctKeys[$idx] = -[long]$arr[$idx].CreateTime
                }
                [Array]::Sort([Array]$ctKeys, [Array]$arr)
                $idx = 0
                while ($idx -lt ($cnt - 1)) {
                    $j = $idx + 1
                    while ($j -lt $cnt -and $ctKeys[$j] -eq $ctKeys[$idx]) { $j++ }
                    $runLen = $j - $idx
                    if ($runLen -gt 1) {
                        $subItems = [Object[]]::new($runLen)
                        $subPids  = [int[]]::new($runLen)
                        for ($s = 0; $s -lt $runLen; $s++) {
                            $subItems[$s] = $arr[$idx + $s]
                            $subPids[$s]  = -[int]$subItems[$s].PID
                        }
                        [Array]::Sort([Array]$subPids, [Array]$subItems)
                        for ($s = 0; $s -lt $runLen; $s++) {
                            $arr[$idx + $s] = $subItems[$s]
                        }
                    }
                    $idx = $j
                }
                return $arr
            }

            $sortedRoots = @(&$sortTreeLevel $roots)
            $visited = [System.Collections.Generic.HashSet[int]]::new()
            $showTreeLines = if ($stateContainer.ContainsKey('ShowTreeLines')) { [bool]$stateContainer.ShowTreeLines } else { $true }
            $isCompactRows = ($stateContainer.ContainsKey('IsCompactRows') -and [bool]$stateContainer.IsCompactRows)
            $effPpd = if ($stateContainer.ContainsKey('TreeGuidePixelsPerDip') -and [double]$stateContainer.TreeGuidePixelsPerDip -ge 0.5) {
                [double]$stateContainer.TreeGuidePixelsPerDip
            } else {
                1.0
            }
            $dpiTag = [int][Math]::Round($effPpd * 1000.0)

            $dfsTraverse = {
                param($node, [int]$depth, [int]$ancMask, [bool]$isLast)
                if ($null -eq $node -or -not $visited.Add($node.PID)) { return }

                $hasChildren = $childrenMap.ContainsKey($node.PID) -and ($childrenMap[$node.PID].Count -gt 0)

                # O(1) Bitmask-Cached DPI-Snapped Filled Tree Connector Geometry (Zero per-node SVG string parsing)
                $geomObj = $null
                $geomKey = ""
                if ($showTreeLines -and $depth -gt 0) {
                    $gEntry = [PSRPMTreeGuideCache]::GetGuideEntry($depth, $ancMask, $isLast, $isCompactRows, $effPpd)
                    if ($null -ne $gEntry) {
                        $geomObj = $gEntry.Geometry
                        $geomKey = $gEntry.PathText
                    }
                }

                $opacity = if ($hasFilter -and $ancestorSet.Contains($node.PID) -and -not $directMatches.Contains($node.PID)) { 0.62 } else { 1.0 }
                $node.UpdateTreeStatePrebuilt($depth, $true, $hasChildren, $geomKey, $geomObj, $opacity, $isCompactRows)
                $desiredList.Add($node)

                $shouldExpand = $node.IsExpanded -or ($hasFilter -and $ancestorSet.Contains($node.PID))
                if ($shouldExpand -and $hasChildren -and $depth -lt 20) {
                    $kids = @(&$sortTreeLevel $childrenMap[$node.PID])
                    for ($k = 0; $k -lt $kids.Count; $k++) {
                        $hasNext = ($k -lt ($kids.Count - 1))
                        $nextMask = $ancMask
                        if ($hasNext) {
                            $nextMask = $nextMask -bor (1 -shl $depth)
                        }
                        & $dfsTraverse $kids[$k] ($depth + 1) $nextMask (-not $hasNext)
                    }
                }
            }

            for ($r = 0; $r -lt $sortedRoots.Count; $r++) {
                & $dfsTraverse $sortedRoots[$r] 0 0 ($r -eq ($sortedRoots.Count - 1))
            }
        } else {
            # Flat Mode: Global Sort (skip tree hierarchy building & Children reconciliation)
            $isCompactFlat = ($stateContainer.ContainsKey('IsCompactRows') -and [bool]$stateContainer.IsCompactRows)
            $flatIndentTarget = if ($isCompactFlat) { 12.0 } else { 16.0 }
            $flatCandidates = [System.Collections.Generic.List[Object]]::new($processMap.Count)
            foreach ($vm in $processMap.Values) {
                if (-not $hasFilter -or $directMatches.Contains($vm.PID)) {
                    if ($vm.IsTreeMode -or $vm.Level -ne 0 -or $vm.RowOpacity -ne 1.0 -or $vm.IndentWidth -ne $flatIndentTarget -or $vm.TreeGuideVisibility -ne "Visible" -or $vm.IsCompactRows -ne $isCompactFlat) {
                        $vm.UpdateTreeState(0, $false, $false, "", 1.0, $isCompactFlat)
                    }
                    $flatCandidates.Add($vm)
                }
            }
            $sortedFlat = &$sortNodes $flatCandidates
            if ($null -ne $sortedFlat) {
                if ($sortedFlat -is [System.Collections.Generic.IEnumerable[Object]]) {
                    $desiredList.AddRange([System.Collections.Generic.IEnumerable[Object]]$sortedFlat)
                } else {
                    [void]$desiredList.Add($sortedFlat)
                }
            }
        }

        &$reconcileCollection $ProcessCollection $desiredList $gridProcesses

        if ($procEmptyOverlay) {
            if ($hasFilter -and $desiredList.Count -eq 0 -and $processMap.Count -gt 0) {
                $parts = [System.Collections.Generic.List[string]]::new()
                if ($filterTxt.Length -gt 0) { [void]$parts.Add(("search '{0}'" -f $filterTxt)) }
                if ($catFilter.Length -gt 0) { [void]$parts.Add(("category '{0}'" -f $catFilter)) }
                if ($txtProcEmptyTitle) { $txtProcEmptyTitle.Text = "No processes match the active filter" }
                if ($txtProcEmptyHint)  { $txtProcEmptyHint.Text  = ("Filter: {0} (0 of {1} processes shown)." -f ($parts -join " + "), $processMap.Count) }
                $procEmptyOverlay.Visibility = [System.Windows.Visibility]::Visible
            } else {
                $procEmptyOverlay.Visibility = [System.Windows.Visibility]::Collapsed
            }
        }
    }.GetNewClosure()

    # UI DispatcherTimer (150ms responsiveness for commands & telemetry)
    $timer = [System.Windows.Threading.DispatcherTimer]::new([System.Windows.Threading.DispatcherPriority]::Normal, $Window.Dispatcher)
    $timer.Interval = [TimeSpan]::FromMilliseconds(150)

    $connDot           = $Window.FindName("ConnStatusDot")
    $txtTarget         = $Window.FindName("TxtTargetBadge")
    $miniStatusDot     = $Window.FindName("MiniStatusDot")
    $txtMiniHostName   = $Window.FindName("TxtMiniHostName")
    $txtTransport      = $Window.FindName("TxtTransportBadge")
    $txtLatency        = $Window.FindName("TxtLatencyBadge")
    $statusText        = $Window.FindName("StatusText")
    $badgePaused       = $Window.FindName("BadgePaused")
    $txtTelemTransport = $Window.FindName("TxtTelemTransport")
    $txtTelemPayload   = $Window.FindName("TxtTelemPayload")
    $txtTelemNetwork   = $Window.FindName("TxtTelemNetwork")
    $txtTelemDelta     = $Window.FindName("TxtTelemDelta")

    $telemStats = @{
        TotalWireBytes   = 0L
        TotalRawBytes    = 0L
        TotalTicks       = 0L
        TotalRttMs       = 0L
        LastReceivedSeq  = 0
        RttSamples       = [System.Collections.Generic.Queue[int]]::new(240)
        LastTickUtcTicks = 0L
    }

    $createProcessVm = { [ProcessItemViewModel]::new() }
    $createServiceVm = { [ServiceItemViewModel]::new() }
    $hasLifetimeType = ('ProcessLifetimeStore' -as [type]) -ne $null
    $createLifetimeStore = if ($hasLifetimeType) {
        { param([string]$tId, [int]$intMs) [ProcessLifetimeStore]::new($tId, $intMs) }
    } else {
        $null
    }
    $fnFormatLifetimeExitLine = if (Get-Command -Name "Format-PSRPMLifetimeExitLine" -ErrorAction SilentlyContinue) {
        ${function:Format-PSRPMLifetimeExitLine}
    } else {
        $null
    }
    $lifetimeStores = [System.Collections.Generic.Dictionary[string, Object]]::new([System.StringComparer]::Ordinal)
    $timelineClock  = [PSRPMTimelineClock]::new()
    [PSRPMTimelineToolTip]::Clock = $timelineClock
    $timelineState  = @{
        HasInitialized = $false
        RangeStart     = 0L
        LastUpdatedEnd = 0L
        WasVisible     = $false
        LastTabId      = [string]$InitialTabId
    }

    $getOrCreateLifetimeStore = {
        param([string]$tId, [int]$intMs)
        if (-not $createLifetimeStore) { return $null }
        $safeTab = if ([string]::IsNullOrWhiteSpace($tId)) { "tab_0" } else { $tId }
        if ($lifetimeStores.ContainsKey($safeTab)) {
            return $lifetimeStores[$safeTab]
        }
        $st = & $createLifetimeStore $safeTab $intMs
        $lifetimeStores[$safeTab] = $st
        return $st
    }.GetNewClosure()

    $removeLifetimeStore = {
        param([string]$tId)
        if (-not [string]::IsNullOrWhiteSpace($tId) -and $lifetimeStores.ContainsKey($tId)) {
            [void]$lifetimeStores.Remove($tId)
        }
    }.GetNewClosure()

    $updateTimelineColumn = {
        param([long]$hostNowFt, [bool]$forcePass = $false)
        $isVis = ($stateContainer.ContainsKey('IsTimelineColVisible') -and [bool]$stateContainer.IsTimelineColVisible)
        if (-not $isVis) {
            $timelineState.WasVisible = $false
            $timelineState.HasInitialized = $false
            return
        }

        $nowFt = if ($hostNowFt -gt 0L) { $hostNowFt } elseif ($timelineClock.NowFileTime -gt 0L) { $timelineClock.NowFileTime } else { [DateTime]::UtcNow.ToFileTimeUtc() }
        if ($processMap.Count -eq 0) {
            $timelineState.HasInitialized = $false
            $timelineState.WasVisible = $true
            return
        }

        $minCt = [long]::MaxValue
        foreach ($vm in $processMap.Values) {
            $ct = [long]$vm.CreateTime
            if ($ct -gt 0L -and $ct -lt $nowFt -and $ct -lt $minCt) {
                $minCt = $ct
            }
        }
        if ($minCt -eq [long]::MaxValue) {
            $minCt = $nowFt - 10000000L
        }

        $curTab = [string]$stateContainer.ActiveTabId
        $spanFt = [Math]::Max(10000000L, ($nowFt - $minCt))
        $stepThreshold = [Math]::Max(10000000L, [long][Math]::Ceiling([double]$spanFt / 1024.0))
        $needFullPass = $forcePass -or
            (-not [bool]$timelineState.HasInitialized) -or
            (-not [bool]$timelineState.WasVisible) -or
            ($timelineState.LastTabId -ne $curTab) -or
            ($minCt -ne [long]$timelineState.RangeStart) -or
            ($nowFt -lt [long]$timelineState.LastUpdatedEnd) -or
            (($nowFt - [long]$timelineState.LastUpdatedEnd) -ge $stepThreshold)

        if ($needFullPass) {
            foreach ($vm in $processMap.Values) {
                $vm.SetTimeline($minCt, $nowFt)
            }
            $timelineState.HasInitialized = $true
            $timelineState.WasVisible     = $true
            $timelineState.RangeStart     = $minCt
            $timelineState.LastUpdatedEnd = $nowFt
            $timelineState.LastTabId      = $curTab
        }
    }.GetNewClosure()

    $brushConv = [System.Windows.Media.BrushConverter]::new()
    $dotBrushes = @{
        "#F59E0B" = [System.Windows.Media.SolidColorBrush]$brushConv.ConvertFromString("#F59E0B")
        "#EA580C" = [System.Windows.Media.SolidColorBrush]$brushConv.ConvertFromString("#EA580C")
        "#EAB308" = [System.Windows.Media.SolidColorBrush]$brushConv.ConvertFromString("#EAB308")
        "#16A34A" = [System.Windows.Media.SolidColorBrush]$brushConv.ConvertFromString("#16A34A")
        "#DC2626" = [System.Windows.Media.SolidColorBrush]$brushConv.ConvertFromString("#DC2626")
        "#0284C7" = [System.Windows.Media.SolidColorBrush]$brushConv.ConvertFromString("#0284C7")
        "#64748B" = [System.Windows.Media.SolidColorBrush]$brushConv.ConvertFromString("#64748B")
    }
    foreach ($b in $dotBrushes.Values) { if ($b.CanFreeze) { $b.Freeze() } }

    $uiStatusCache = @{
        DotHex           = ""
        Target           = ""
        Transport        = ""
        Latency          = ""
        ToolTip          = ""
        PausedVis        = $null
        WasMinimized     = $false
        NeedsRestoreSync = $false
    }

    $restoreFromMinimized = {
        if ($uiStatusCache.WasMinimized) {
            $uiStatusCache.WasMinimized = $false
            $uiStatusCache.DotHex       = ""
            $uiStatusCache.Target       = ""
            $uiStatusCache.Transport    = ""
            $uiStatusCache.Latency      = ""
            $uiStatusCache.ToolTip      = ""
            $uiStatusCache.PausedVis    = $null

            $curSumRestore = $summaryVmHolder.Value
            if ($curSumRestore) {
                $curSumRestore.IsWindowMinimized = $false
                $curSumRestore.RefreshSparklines()
            }
            if ($uiStatusCache.NeedsRestoreSync -or $ProcessCollection.Count -eq 0) {
                $uiStatusCache.NeedsRestoreSync = $false
                & $updateViewCollections
            }
            & $updateTimelineColumn $timelineClock.NowFileTime $true
            & $syncProcLoadingOverlay
            if ($statusText -and $stateContainer.LastStatusText) {
                $statusText.Text = if ($stateContainer.IsPaused) { "[PAUSED] $($stateContainer.LastStatusText)" } else { [string]$stateContainer.LastStatusText }
            }
            if ($LogConsole -and [bool]$stateContainer.LogAutoScroll -and ($null -eq $logPaneCtrl -or $logPaneCtrl.Visibility -eq [System.Windows.Visibility]::Visible)) {
                try {
                    $stateContainer.IsAppendingLog = $true
                    $LogConsole.ScrollToEnd()
                } finally {
                    $stateContainer.IsAppendingLog = $false
                }
            }
        }
    }.GetNewClosure()

    if ($Window) {
        $Window.add_StateChanged({
            if ($Window.WindowState -ne [System.Windows.WindowState]::Minimized) {
                & $restoreFromMinimized
            }
        }.GetNewClosure())
    }

    $flashingPids       = [System.Collections.Generic.HashSet[int]]::new()
    $dynSortTickHolder  = @{ Count = 0 }
    $lastTabSyncHolder  = @{ TabId = [string]$InitialTabId }

    $tickHandler = {
        $isMinimized = ($null -ne $Window) -and ($Window.WindowState -eq [System.Windows.WindowState]::Minimized)
        if ($isMinimized) {
            $uiStatusCache.WasMinimized = $true
            $curSumMin = $summaryVmHolder.Value
            if ($curSumMin -and -not $curSumMin.IsWindowMinimized) {
                $curSumMin.IsWindowMinimized = $true
            }
        } elseif ($uiStatusCache.WasMinimized) {
            & $restoreFromMinimized
        }

        # 0. Telemetry Freshness & Age Tracking
        if ($stateContainer.LastSampleUtcTicks -gt 0L) {
            $ageMs = [int](([DateTime]::UtcNow.Ticks - [long]$stateContainer.LastSampleUtcTicks) / 10000L)
            $stateContainer.TelemetryAgeMs = $ageMs
            $targetInt = [Math]::Max(250, [int]$stateContainer.IntervalMs)
            if ($ageMs -le ($targetInt * 1.5)) {
                $stateContainer.FreshnessState = "Fresh"
            } elseif ($ageMs -le ($targetInt * 3.0)) {
                $stateContainer.FreshnessState = "Stale"
            } else {
                $stateContainer.FreshnessState = "Frozen"
            }
        }

        # 0b. Drain Any Completed Off-Thread Process Icons
        if (-not $iconDoneQueue.IsEmpty) {
            & $drainResolvedIcons
        }

        # 1. Drain Async Command Results
        $resItem = $null
        while ($stateContainer.ResultQueue.TryDequeue([ref]$resItem)) {
            $reqId = $resItem.RequestId
            if ($reqId -and $callbacks.ContainsKey($reqId)) {
                $cb = $callbacks[$reqId]
                $callbacks.Remove($reqId)
                try {
                    & $cb $resItem
                } catch {
                    if ($LogConsole) {
                        $tsErr = (Get-Date).ToString("HH:mm:ss.fff")
                        &$appendLogSafe "[$tsErr] [ERROR] Command callback error: $($_.Exception.Message)`r`n"
                    }
                    $stateContainer.LastErr = "Command callback error: $($_.Exception.Message)"
                }
            }
        }

        # 1b. Drain Async Session State Transitions (Dormant / Connecting / Connected / Offline)
        if ($stateContainer.SessionStateEvents) {
            $ssEv = $null
            while ($stateContainer.SessionStateEvents.TryDequeue([ref]$ssEv)) {
                if ($stateContainer.OnSessionStateChanged) {
                    try { & $stateContainer.OnSessionStateChanged $ssEv } catch {}
                }
            }
        }

        # 2. Check Target Switch / Reset Request (Zero .Clear() on live DataGrids)
        if ($stateContainer.ClearHostMaps) {
            $stateContainer.ClearHostMaps = $false
            $telemStats.LastReceivedSeq = 0
            $telemStats.RttSamples.Clear()
            $telemStats.LastTickUtcTicks = 0L
            $processMap.Clear()
            $servicesMap.Clear()
            $pidServicesMap.Clear()
            $flashingPids.Clear()
            $activeTreePids.Clear()
            $iconPendingMap.Clear()
            $dynSortTickHolder.Count = 0
            $clearTabId = [string]$stateContainer.ActiveTabId
            if (-not [string]::IsNullOrWhiteSpace($clearTabId) -and $lifetimeStores.ContainsKey($clearTabId)) {
                [void]$lifetimeStores.Remove($clearTabId)
            }
            $timelineState.HasInitialized = $false
            $timelineState.RangeStart     = 0L
            $timelineState.LastUpdatedEnd = 0L
            $emptyList = [System.Collections.Generic.List[Object]]::new()
            &$reconcileCollection $ProcessCollection $emptyList $gridProcesses
            if ($null -ne $ServicesCollection) {
                &$reconcileCollection $ServicesCollection $emptyList $null
            }
            & $syncProcLoadingOverlay
            $curSumVmReset = $summaryVmHolder.Value
            if ($curSumVmReset -and $curSumVmReset.CoreGraphs) {
                for ($gi = $curSumVmReset.CoreGraphs.Count - 1; $gi -ge 0; $gi--) {
                    $curSumVmReset.CoreGraphs.RemoveAt($gi)
                }
            }
            $telemStats.TotalWireBytes = 0L
            $telemStats.TotalRawBytes  = 0L
            $telemStats.TotalTicks     = 0L
            $telemStats.TotalRttMs     = 0L
        }

        # 3. Update Connection Status Indicators (dirty-checked & skipped while minimized)
        if (-not $isMinimized) {
            $cState = $stateContainer.ConnectionState
            $fState = $stateContainer.FreshnessState
            if ($connDot) {
                $wantHex = if ($cState -eq "NotConnected") {
                    "#64748B"
                } elseif ($cState -eq "Connecting") {
                    "#0284C7"
                } elseif ($stateContainer.IsPaused) {
                    "#F59E0B"
                } elseif ($cState -in @("Connected", "LocalMode")) {
                    if ($fState -eq "Frozen") {
                        "#EA580C"
                    } elseif ($fState -eq "Stale") {
                        "#EAB308"
                    } else {
                        "#16A34A"
                    }
                } elseif ($cState -eq "Degraded") {
                    "#EAB308"
                } elseif ($cState -eq "Reconnecting") {
                    "#EA580C"
                } else {
                    "#DC2626"
                }
                if ($uiStatusCache.DotHex -ne $wantHex) {
                    $uiStatusCache.DotHex = $wantHex
                    $connDot.Fill = $dotBrushes[$wantHex]
                    if ($miniStatusDot) { $miniStatusDot.Fill = $dotBrushes[$wantHex] }
                }
            }
            if ($txtTarget) {
                $wantTarget = [string]$stateContainer.TargetDisplayName
                if ($uiStatusCache.Target -ne $wantTarget) {
                    $uiStatusCache.Target = $wantTarget
                    $txtTarget.Text = $wantTarget
                    if ($txtMiniHostName) {
                        $txtMiniHostName.Text = $wantTarget
                        $txtMiniHostName.ToolTip = $wantTarget
                    }
                }
            }
            if ($txtTransport) {
                $wantTrans = [string]$stateContainer.TransportBadge
                if ($uiStatusCache.Transport -ne $wantTrans) {
                    $uiStatusCache.Transport = $wantTrans
                    $txtTransport.Text = $wantTrans
                }
            }
            if ($txtLatency) {
                $wantLat = if ($cState -eq "NotConnected") {
                    "Not Connected"
                } elseif ($cState -eq "Connecting") {
                    "Connecting..."
                } elseif ($stateContainer.IsPaused) {
                    "Paused"
                } elseif ($cState -eq "Reconnecting") {
                    "Reconnecting"
                } elseif ($cState -eq "Degraded") {
                    "$($stateContainer.PollLatencyMs) ms (Degraded)"
                } elseif ($cState -eq "Disconnected") {
                    "Offline"
                } else {
                    $ageTag = if ($fState -ne "Fresh" -and $stateContainer.TelemetryAgeMs -gt 0) { " ($fState)" } else { "" }
                    "$($stateContainer.PollLatencyMs) ms$ageTag"
                }
                $latChanged = $false
                if ($uiStatusCache.Latency -ne $wantLat) {
                    $uiStatusCache.Latency = $wantLat
                    $txtLatency.Text = $wantLat
                    $latChanged = $true
                }
                if ($latChanged -or $fState -ne "Fresh") {
                    $wantTip = "Poll Latency: $($stateContainer.PollLatencyMs) ms | Age: $($stateContainer.TelemetryAgeMs) ms | State: $cState ($fState)"
                    if ($uiStatusCache.ToolTip -ne $wantTip) {
                        $uiStatusCache.ToolTip = $wantTip
                        $txtLatency.ToolTip = $wantTip
                    }
                }
            }
            if ($badgePaused) {
                $wantVis = if ($stateContainer.IsPaused) { [System.Windows.Visibility]::Visible } else { [System.Windows.Visibility]::Collapsed }
                if ($uiStatusCache.PausedVis -ne $wantVis) {
                    $uiStatusCache.PausedVis = $wantVis
                    $badgePaused.Visibility = $wantVis
                }
            }
            $tabSyncKey = "$cState|$($stateContainer.IsPaused)|$($stateContainer.PollLatencyMs)"
            if ($uiStatusCache.ActiveTabSyncKey -ne $tabSyncKey) {
                $uiStatusCache.ActiveTabSyncKey = $tabSyncKey
                if ($stateContainer.OnActiveTabStatusSync) {
                    try { & $stateContainer.OnActiveTabStatusSync } catch {}
                }
            }
            & $syncProcLoadingOverlay
        }

        # 4. Consume Differential Telemetry Payload (Synchronized Hand-Off)
        $payloadStr   = $null
        $payloadTabId = $null
        $wireBytes    = 0
        $pollRttMs    = 0
        [System.Threading.Monitor]::Enter($stateContainer.SyncRoot)
        try {
            $payloadStr = $stateContainer.Payload
            if ($payloadStr) {
                $stateContainer.Payload = $null
                $payloadTabId = $stateContainer.PayloadTabId
                $wireBytes    = [int]$stateContainer.PayloadBytes
                $pollRttMs    = [int]$stateContainer.PollLatencyMs
            }
        } finally {
            [System.Threading.Monitor]::Exit($stateContainer.SyncRoot)
        }
        if (-not $payloadStr) { return }

        if ($payloadTabId -and $stateContainer.ActiveTabId -and $payloadTabId -ne $stateContainer.ActiveTabId) {
            if ($stateContainer.ContainsKey('TabNeedsResync') -and $null -ne $stateContainer.TabNeedsResync) {
                $stateContainer.TabNeedsResync[[string]$payloadTabId] = $true
            }
            return
        }

        try {
            $wasGzip  = $false
            $rawBytes = 0
            $data     = $null
            if ($payloadStr -is [System.Collections.IDictionary]) {
                $data = $payloadStr
                $wireBytes = 0
                $rawBytes  = 0
            } else {
                $payloadText = [string]$payloadStr
                $wasGzip = $payloadText.StartsWith("GZIP:")
                if ($wasGzip) {
                    $b64 = $payloadText.Substring(5)
                    $compBytes = [Convert]::FromBase64String($b64)
                    $wireBytes = $compBytes.Length
                    if ($wireBytes -gt 4194304) {
                        throw "Compressed telemetry payload exceeds 4 MB safety cap ($wireBytes bytes)."
                    }
                    $maxExpandedBytes = 10485760
                    $msIn  = $null
                    $gsIn  = $null
                    $msExp = $null
                    try {
                        $msIn  = [System.IO.MemoryStream]::new($compBytes, $false)
                        $gsIn  = [System.IO.Compression.GZipStream]::new($msIn, [System.IO.Compression.CompressionMode]::Decompress)
                        $msExp = [System.IO.MemoryStream]::new()
                        $buf   = [byte[]]::new(16384)
                        $totEx = 0
                        while (($nRead = $gsIn.Read($buf, 0, $buf.Length)) -gt 0) {
                            $totEx += $nRead
                            if ($totEx -gt $maxExpandedBytes) {
                                throw "Decompressed telemetry payload exceeds 10 MB safety cap."
                            }
                            $msExp.Write($buf, 0, $nRead)
                        }
                        $payloadText = [System.Text.Encoding]::UTF8.GetString($msExp.ToArray())
                    } finally {
                        if ($msExp) { try { $msExp.Dispose() } catch {} }
                        if ($gsIn)  { try { $gsIn.Dispose() } catch {} }
                        if ($msIn)  { try { $msIn.Dispose() } catch {} }
                    }
                }
                $rawBytes = [System.Text.Encoding]::UTF8.GetByteCount($payloadText)
                $data = $jss.DeserializeObject($payloadText)
            }
            if (-not $data) { return }

            $wireVer    = if ($data.ContainsKey('ver'))  { [int]$data['ver'] }  else { 1 }
            $seq        = [int]$data['seq']
            $isFullSnap = ($data.ContainsKey('full') -and [int]$data['full'] -eq 1)

            if ($isFullSnap -and $stateContainer.ContainsKey('TabNeedsResync') -and $null -ne $stateContainer.TabNeedsResync) {
                $ackTabId = if ($payloadTabId) { [string]$payloadTabId } else { [string]$stateContainer.ActiveTabId }
                if ($ackTabId) {
                    [void]$stateContainer.TabNeedsResync.Remove($ackTabId)
                }
            }

            $lastSeq = [int]$telemStats.LastReceivedSeq
            if ($lastSeq -gt 0 -and $seq -gt ($lastSeq + 1) -and -not $isFullSnap) {
                $gapCount = $seq - $lastSeq - 1
                if ($LogConsole) {
                    $tsGap = (Get-Date).ToString("HH:mm:ss.fff")
                    &$appendLogSafe "[$tsGap] [WARN] Telemetry sequence gap detected: expected #$($lastSeq + 1), received #$seq ($gapCount missed ticks). Triggering baseline resync.`r`n"
                }
                if ($stateContainer.ContainsKey('TabNeedsResync') -and $null -ne $stateContainer.TabNeedsResync -and $stateContainer.ActiveTabId) {
                    $stateContainer.TabNeedsResync[[string]$stateContainer.ActiveTabId] = $true
                }
                &$requestFullSync
            }
            $telemStats.LastReceivedSeq = $seq
            $isDark = [bool]$stateContainer.IsDarkTheme
            $currentTheme = if ($stateContainer.ContainsKey('CurrentTheme') -and $stateContainer.CurrentTheme) { [string]$stateContainer.CurrentTheme } elseif ($isDark) { "Dark" } else { "Light" }
            $enableCatHighlights = if ($stateContainer.ContainsKey('EnableCategoryHighlights')) { [bool]$stateContainer.EnableCategoryHighlights } else { $true }
            $structureChanged = $false

            # Opt-In Kernel Network ETW Status Transition
            $prevNetCap = [int]$stateContainer.NetEtwCap
            $prevNetEv  = [int]$stateContainer.NetEtwEventsPerSec
            $newNetCap  = if ($data.ContainsKey('netCap')) { [int]$data['netCap'] } else { 0 }
            $newNetEv   = if ($data.ContainsKey('netEv'))  { [int]$data['netEv'] }  else { 0 }
            $stateContainer.NetEtwCap = $newNetCap
            $stateContainer.NetEtwEventsPerSec = $newNetEv

            if ($prevNetCap -ne $newNetCap) {
                if ($newNetCap -ne 1) {
                    foreach ($kvp in $processMap.GetEnumerator()) {
                        $kvp.Value.UpdateNetwork(0L, 0L)
                        $kvp.Value.UpdateTreeNetwork(0L, 0L)
                    }
                    if ($newNetCap -in @(2, 3, 4)) {
                        $stateContainer.EnableNetEtw = $false
                    }
                    $structureChanged = $true
                }
                if ($LogConsole) {
                    $tsNet = (Get-Date).ToString("HH:mm:ss.fff")
                    if ($newNetCap -eq 1) {
                        &$appendLogSafe "[$tsNet] [NET-ETW] Enabled per-process kernel network monitoring (Microsoft-Windows-Kernel-Network).`r`n"
                    } elseif ($newNetCap -eq 2) {
                        &$appendLogSafe "[$tsNet] [NET-ETW] [WARN] Circuit breaker tripped ($newNetEv ev/s > 25,000/s threshold). Remote ETW session auto-paused.`r`n"
                    } elseif ($newNetCap -eq 3) {
                        &$appendLogSafe "[$tsNet] [NET-ETW] [INFO] Access denied starting ETW trace (Tier 1 fallback: system-wide NET rate active).`r`n"
                    } elseif ($newNetCap -eq 4) {
                        $errSuffix = if ($data.ContainsKey('netErr') -and -not [string]::IsNullOrWhiteSpace([string]$data['netErr'])) { " ($($data['netErr']))" } else { "" }
                        &$appendLogSafe "[$tsNet] [NET-ETW] [WARN] Kernel network ETW session unavailable on target host${errSuffix}.`r`n"
                    } elseif ($prevNetCap -eq 1) {
                        &$appendLogSafe "[$tsNet] [NET-ETW] Disabled per-process kernel network monitoring.`r`n"
                    }
                }
            }
            if (($prevNetCap -ne $newNetCap -or ($newNetCap -eq 1 -and $prevNetEv -ne $newNetEv)) -and $stateContainer.OnNetEtwStateChanged) {
                & $stateContainer.OnNetEtwStateChanged $newNetCap $newNetEv
            }

            $curActiveTabStr = if ($payloadTabId) { [string]$payloadTabId } else { [string]$stateContainer.ActiveTabId }
            $hostNowFt = if ($data.ContainsKey('timelineNow') -and [long]$data['timelineNow'] -gt 0L) {
                [long]$data['timelineNow']
            } else {
                [DateTime]::UtcNow.ToFileTimeUtc()
            }
            $timelineClock.NowFileTime = $hostNowFt
            $curLifetimeStore = & $getOrCreateLifetimeStore $curActiveTabStr ([int]$stateContainer.IntervalMs)
            if ($null -ne $curLifetimeStore) {
                $curLifetimeStore.TouchSeen($hostNowFt, [int]$stateContainer.IntervalMs)
            }
            $timelineStructureChanged = $false

            if ($lastTabSyncHolder.TabId -ne $curActiveTabStr) {
                $lastTabSyncHolder.TabId = $curActiveTabStr
                $flashingPids.Clear()
                $activeTreePids.Clear()
                $dynSortTickHolder.Count = 0
                foreach ($tVmChk in $processMap.Values) {
                    if ($tVmChk.LifecycleState -eq 1 -or $tVmChk.LifecycleState -eq 2) {
                        [void]$flashingPids.Add($tVmChk.PID)
                    }
                    if ($tVmChk.TreeCPU -gt 0.0 -or $tVmChk.TreeNetRxBps -gt 0L -or $tVmChk.TreeNetTxBps -gt 0L -or $tVmChk.TreeIoReadBps -gt 0L -or $tVmChk.TreeIoWriteBps -gt 0L) {
                        [void]$activeTreePids.Add($tVmChk.PID)
                    }
                }
            }

            # A. Clear Previous Tick's 1-Tick Lifecycle Flashes (New -> Normal, Exiting -> Remove)
            if ($flashingPids.Count -gt 0) {
                $exitingPidsToRemove = [System.Collections.Generic.List[int]]::new()
                foreach ($fPid in $flashingPids) {
                    if ($processMap.ContainsKey($fPid)) {
                        $fVm = $processMap[$fPid]
                        if ($fVm.LifecycleState -eq 1) {
                            $fVm.SetLifecycleState(0)
                        } elseif ($fVm.LifecycleState -eq 2) {
                            $exitingPidsToRemove.Add($fPid)
                        }
                    }
                }
                $flashingPids.Clear()
                foreach ($remPid in $exitingPidsToRemove) {
                    [void]$processMap.Remove($remPid)
                    $structureChanged = $true
                }
            }

            # B. Process Newly Exited PIDs (Flash Red on Tick N, Remove on Tick N+1)
            $deadArr = $data['dead']
            $exitedLogNames = [System.Collections.Generic.List[string]]::new()
            if ($deadArr -and $deadArr.Count -gt 0) {
                foreach ($dPid in $deadArr) {
                    $deadPidInt = [int]$dPid
                    if ($processMap.ContainsKey($deadPidInt)) {
                        $deadVm = $processMap[$deadPidInt]
                        $exitRec = $null
                        if ($null -ne $curLifetimeStore) {
                            $exitRec = $curLifetimeStore.AddExit($deadVm, $hostNowFt, $curLifetimeStore.PrevSeenFt, "Dead")
                        }
                        if ($null -ne $exitRec -and $null -ne $fnFormatLifetimeExitLine) {
                            $exitedLogNames.Add((& $fnFormatLifetimeExitLine $exitRec $hostNowFt))
                        } else {
                            $exitedLogNames.Add("$($deadVm.Name) ($deadPidInt)")
                        }
                        $deadVm.SetLifecycleState(2)
                        [void]$flashingPids.Add($deadPidInt)
                        $deadVm.UpdateDynamic(0.0, $deadVm.MemoryBytes, $deadVm.PrivateBytes, 0, 0, 0)
                        $deadVm.UpdateNetwork(0L, 0L)
                        $deadVm.UpdateIoRates(0L, 0L, 0L)
                    }
                }
            }

            # C. Process Differential Services Update (Added/Changed + Removed + Full Resync Pruning)
            $svcArr     = $data['svc']
            $svcDeadArr = $data['svcDead']
            $svcFullVal = if ($data.ContainsKey('svcFull')) { [int]$data['svcFull'] } else { 0 }
            $svcPruneNames = $null
            if ($svcFullVal -eq 1 -and $svcArr -and $svcArr.Count -gt 0 -and $servicesMap.Count -gt 0) {
                $liveSvcSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
                foreach ($ls in $svcArr) {
                    $lsName = [string]$ls['n']
                    if ($lsName) { [void]$liveSvcSet.Add($lsName) }
                }
                if ($liveSvcSet.Count -gt 0) {
                    foreach ($existingSvcName in $servicesMap.Keys) {
                        if (-not $liveSvcSet.Contains([string]$existingSvcName)) {
                            if ($null -eq $svcPruneNames) {
                                $svcPruneNames = [System.Collections.Generic.List[string]]::new()
                            }
                            $svcPruneNames.Add([string]$existingSvcName)
                        }
                    }
                }
            }
            $svcChanged = ($svcArr -and $svcArr.Count -gt 0) -or ($svcDeadArr -and $svcDeadArr.Count -gt 0) -or ($null -ne $svcPruneNames -and $svcPruneNames.Count -gt 0)
            if ($svcChanged) {
                if (($svcDeadArr -and $svcDeadArr.Count -gt 0) -or ($null -ne $svcPruneNames -and $svcPruneNames.Count -gt 0)) {
                    $deadSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
                    if ($svcDeadArr) {
                        foreach ($dn in $svcDeadArr) {
                            $dnStr = [string]$dn
                            [void]$deadSet.Add($dnStr)
                            if ($servicesMap.ContainsKey($dnStr)) {
                                [void]$servicesMap.Remove($dnStr)
                            }
                        }
                    }
                    if ($svcPruneNames) {
                        foreach ($pnStr in $svcPruneNames) {
                            [void]$deadSet.Add($pnStr)
                            if ($servicesMap.ContainsKey($pnStr)) {
                                [void]$servicesMap.Remove($pnStr)
                            }
                        }
                    }
                    if ($null -ne $ServicesCollection) {
                        for ($si = $ServicesCollection.Count - 1; $si -ge 0; $si--) {
                            if ($deadSet.Contains([string]$ServicesCollection[$si].Name)) {
                                $ServicesCollection.RemoveAt($si)
                            }
                        }
                    }
                }

                if ($svcArr -and $svcArr.Count -gt 0) {
                    foreach ($s in $svcArr) {
                        $sName = [string]$s['n']
                        $sDisp = [string]$s['d']
                        $sPid  = [int]$s['p']
                        $sSt   = [string]$s['st']
                        $sSm   = [string]$s['sm']
                        $sUsr  = [string]$s['u']
                        $sDep  = if ($s['dep']) { [string]$s['dep'] } else { "" }
                        $sRev  = if ($s['rev']) { [string]$s['rev'] } else { "" }
                        $sDesc = if ($s['dsc']) { [string]$s['dsc'] } else { "" }
                        $sBin  = if ($s['bin']) { [string]$s['bin'] } else { "" }

                        if ($servicesMap.ContainsKey($sName)) {
                            $servicesMap[$sName].UpdateService($sName, $sDisp, $sPid, $sSt, $sSm, $sUsr, $sDep, $sRev, $sDesc, $sBin)
                        } else {
                            $sVm = & $createServiceVm
                            $sVm.UpdateService($sName, $sDisp, $sPid, $sSt, $sSm, $sUsr, $sDep, $sRev, $sDesc, $sBin)
                            $servicesMap[$sName] = $sVm
                            if ($null -ne $ServicesCollection) {
                                $ServicesCollection.Add($sVm)
                            }
                        }
                    }
                }

                $pidServicesMap.Clear()
                foreach ($svcVmCur in $servicesMap.Values) {
                    if ($svcVmCur.PID -gt 0) {
                        if (-not $pidServicesMap.ContainsKey($svcVmCur.PID)) {
                            $pidServicesMap[$svcVmCur.PID] = [System.Collections.Generic.List[string]]::new()
                        }
                        $pidServicesMap[$svcVmCur.PID].Add($svcVmCur.Name)
                    }
                }

                foreach ($pKvp in $processMap.GetEnumerator()) {
                    $pVmItem = $pKvp.Value
                    $newHosted = if ($pidServicesMap.ContainsKey($pKvp.Key)) { ($pidServicesMap[$pKvp.Key] -join ", ") } else { "" }
                    if ($pVmItem.HostedServices -ne $newHosted) {
                        $pVmItem.HostedServices = $newHosted
                        $pVmItem.OnPropertyChanged('HostedServices')
                        if ($pVmItem.Name -eq "svchost.exe") {
                            $pVmItem.Description = if ($newHosted) { "Host Process for Windows Services ($newHosted)" } else { "Host Process for Windows Services" }
                            $pVmItem.OnPropertyChanged('Description')
                        }
                        $pVmItem.RefreshHoverToolTip()
                    }
                }

                if ($null -ne $ServicesCollection -and $Window) {
                    $txtSvcSum = $Window.FindName("TxtSvcSummary")
                    if ($txtSvcSum) {
                        $totCount = $ServicesCollection.Count
                        $runCount = 0
                        foreach ($svm in $ServicesCollection) {
                            if ($svm.Status -eq "Running") { $runCount++ }
                        }
                        $stopCount = $totCount - $runCount
                        $txtSvcBox = $Window.FindName("TxtSearchServices")
                        $sTerm = if ($txtSvcBox) { $txtSvcBox.Text.Trim() } else { "" }
                        if ([string]::IsNullOrWhiteSpace($sTerm)) {
                            $txtSvcSum.Text = "$totCount Services ($runCount Running, $stopCount Stopped)"
                        } else {
                            $cv = [System.Windows.Data.CollectionViewSource]::GetDefaultView($ServicesCollection)
                            $visCount = 0
                            if ($cv) { foreach ($ci in $cv) { $visCount++ } }
                            $txtSvcSum.Text = "$visCount of $totCount Services ($runCount Running, $stopCount Stopped)"
                        }
                    }
                }
            }

            # D. Ingest Static Metadata for Newly Spawned Processes (and Deferred Metadata Resolution)
            $snapshotLivePids = $null
            if ($isFullSnap) {
                $snapshotLivePids = [System.Collections.Generic.HashSet[int]]::new()
            }
            $metaArr = $data['meta']
            $spawnedLogNames = [System.Collections.Generic.List[string]]::new()
            $newSpawnedVms   = [System.Collections.Generic.List[Object]]::new()
            if ($metaArr -and $metaArr.Count -gt 0) {
                foreach ($m in $metaArr) {
                    try {
                        $pidVal = [int]$m['id']
                        if ($null -ne $snapshotLivePids) {
                            [void]$snapshotLivePids.Add($pidVal)
                        }
                        $newCt  = [long]$m['ct']
                        $vm = $null
                        $isBrandNew = $false
                        if ($processMap.ContainsKey($pidVal)) {
                            $existingVm = $processMap[$pidVal]
                            $wasExiting = ($existingVm.LifecycleState -eq 2)
                            if ($wasExiting -or ($existingVm.CreateTime -gt 0L -and $newCt -gt 0L -and [long]$existingVm.CreateTime -ne $newCt)) {
                                $reuseRec = $null
                                if (-not $wasExiting -and $null -ne $curLifetimeStore) {
                                    $reuseRec = $curLifetimeStore.AddExit($existingVm, $hostNowFt, $curLifetimeStore.PrevSeenFt, "PidReuse")
                                }
                                if (-not $wasExiting) {
                                    if ($null -ne $reuseRec -and $null -ne $fnFormatLifetimeExitLine) {
                                        $exitedLogNames.Add((& $fnFormatLifetimeExitLine $reuseRec $hostNowFt))
                                    } else {
                                        $exitedLogNames.Add("$($existingVm.Name) ($pidVal) [PID Reused]")
                                    }
                                }
                                [void]$processMap.Remove($pidVal)
                                $vm = & $createProcessVm
                                $processMap[$pidVal] = $vm
                                $isBrandNew = $true
                                $structureChanged = $true
                                $timelineStructureChanged = $true
                            } else {
                                if ([long]$existingVm.CreateTime -ne $newCt) {
                                    $timelineStructureChanged = $true
                                }
                                $vm = $existingVm
                            }
                        } else {
                            $vm = & $createProcessVm
                            $processMap[$pidVal] = $vm
                            $isBrandNew = $true
                            $structureChanged = $true
                            $timelineStructureChanged = $true
                        }

                        $vm.EnableCategoryHighlights = $enableCatHighlights
                        $vm.SetStaticMetadata($m, $isDark)
                        $vm.SetThemeMode($currentTheme)
                        if ($pidServicesMap.ContainsKey($pidVal)) {
                            $hostedStr = ($pidServicesMap[$pidVal] -join ", ")
                            $vm.HostedServices = $hostedStr
                            if ($vm.Name -eq "svchost.exe" -and $hostedStr) {
                                $vm.Description = "Host Process for Windows Services ($hostedStr)"
                                $vm.OnPropertyChanged('Description')
                            }
                            $vm.RefreshHoverToolTip()
                        }

                        if ([bool]$stateContainer.HasBaseline) {
                            $bSnaps = $stateContainer.BaselineSnapshots
                            if ($bSnaps -and $bSnaps.ContainsKey($pidVal) -and ([long]$bSnaps[$pidVal].CreateTime -eq [long]$vm.CreateTime)) {
                                $snap = $bSnaps[$pidVal]
                                $snapCpu = if ($snap.ContainsKey('CPU')) { [double]$snap.CPU } else { 0.0 }
                                $vm.SetBaselineState($true, $false, [long]$snap.PrivateBytes, [long]$snap.MemoryBytes, [int]$snap.Handles, $snapCpu)
                            } else {
                                $vm.SetBaselineState($true, $true, 0L, 0L, 0, 0.0)
                            }
                        }

                        # Queue Off-Thread 16x16 Icon Extraction (Path-Deduped, Zero UI-Thread Blocking)
                        & $queueProcessIcon $vm

                        # Flash Lime Green for 1 Tick if Spawned After Initial Load
                        if ($isBrandNew -and $seq -gt 1) {
                            $vm.SetLifecycleState(1)
                            [void]$flashingPids.Add($pidVal)
                            $newSpawnedVms.Add($vm)
                            if ($null -ne $curLifetimeStore) {
                                $curLifetimeStore.MarkSpawn()
                            }
                        }
                    } catch {}
                }
                if ($iconPendingMap.Count -gt 0 -and -not $iconDrainTimer.IsEnabled) {
                    $iconDrainTimer.Start()
                }

                # Second Pass: Resolve Parent & Grandparent Lineage for Newly Spawned Processes
                foreach ($spVm in $newSpawnedVms) {
                    $ppid = [int]$spVm.ParentPID
                    $lineageTag = ""
                    if ($ppid -gt 0 -and $ppid -ne $spVm.PID -and $processMap.ContainsKey($ppid)) {
                        $parentVm = $processMap[$ppid]
                        if ($parentVm.CreateTime -le 0 -or $spVm.CreateTime -le 0 -or $parentVm.CreateTime -le $spVm.CreateTime) {
                            $lineageTag = " <- Parent: $($parentVm.Name) ($ppid)"
                            $gppid = [int]$parentVm.ParentPID
                            if ($gppid -gt 0 -and $gppid -ne $ppid -and $gppid -ne $spVm.PID -and $processMap.ContainsKey($gppid)) {
                                $grandParentVm = $processMap[$gppid]
                                if ($grandParentVm.CreateTime -le 0 -or $parentVm.CreateTime -le 0 -or $grandParentVm.CreateTime -le $parentVm.CreateTime) {
                                    $lineageTag += " <- Grandparent: $($grandParentVm.Name) ($gppid)"
                                }
                            }
                        }
                    }
                    $spawnedLogNames.Add("$($spVm.Name) (PID $($spVm.PID), PPID $ppid, User: $($spVm.User))$lineageTag")
                }
            }

            # E. Ingest Differential Dynamic Tuples: [pid, cpu, wsBytes, privBytes, threads, handles, statusFlags (, netRxBps, netTxBps)]
            $dynArr = $data['dyn']
            if ($dynArr -and $dynArr.Count -gt 0) {
                foreach ($tuple in $dynArr) {
                    $pidVal = [int]$tuple[0]
                    if ($null -ne $snapshotLivePids) {
                        [void]$snapshotLivePids.Add($pidVal)
                    }
                    if ($processMap.ContainsKey($pidVal)) {
                        $vm = $processMap[$pidVal]
                        $vm.UpdateDynamic(
                            [double]$tuple[1],
                            [long]$tuple[2],
                            [long]$tuple[3],
                            [int]$tuple[4],
                            [int]$tuple[5],
                            [int]$tuple[6]
                        )
                        if ($tuple.Count -ge 9 -and $newNetCap -eq 1) {
                            $vm.UpdateNetwork([long]$tuple[7], [long]$tuple[8])
                        }
                        if ($tuple.Count -ge 12) {
                            $vm.UpdateIoRates([long]$tuple[9], [long]$tuple[10], [long]$tuple[11])
                        } elseif ($vm.IoTotalBps -gt 0L -or $vm.PageFaultsPerSec -gt 0L) {
                            $vm.UpdateIoRates(0L, 0L, 0L)
                        }
                    }
                }
            }

            # E2. Full-Snapshot Reconciliation: Mark Any Stale Cached PIDs Absent From Full Snapshot as Exiting
            if ($isFullSnap -and $null -ne $snapshotLivePids -and $snapshotLivePids.Count -gt 0) {
                foreach ($kvp in $processMap.GetEnumerator()) {
                    $pKey = [int]$kvp.Key
                    $pVm  = $kvp.Value
                    if (-not $snapshotLivePids.Contains($pKey) -and $pVm.LifecycleState -ne 2) {
                        $pruneRec = $null
                        if ($null -ne $curLifetimeStore) {
                            $pruneRec = $curLifetimeStore.AddExit($pVm, $hostNowFt, $curLifetimeStore.PrevSeenFt, "ResyncPruned")
                        }
                        if ($null -ne $pruneRec -and $null -ne $fnFormatLifetimeExitLine) {
                            $exitedLogNames.Add((& $fnFormatLifetimeExitLine $pruneRec $hostNowFt))
                        } else {
                            $exitedLogNames.Add("$($pVm.Name) ($pKey) [Resync Pruned]")
                        }
                        $pVm.SetLifecycleState(2)
                        [void]$flashingPids.Add($pKey)
                        $pVm.UpdateDynamic(0.0, $pVm.MemoryBytes, $pVm.PrivateBytes, 0, 0, 0)
                        $pVm.UpdateNetwork(0L, 0L)
                        $pVm.UpdateIoRates(0L, 0L, 0L)
                    }
                }
            }

            # F. Update System Summary Bar, Network Telemetry Badges & Audit Stream
            $telemStats.TotalWireBytes += $wireBytes
            $telemStats.TotalRawBytes  += $rawBytes
            $telemStats.TotalTicks++
            $telemStats.TotalRttMs     += $pollRttMs

            if (-not $isFullSnap) {
                if ($telemStats.RttSamples.Count -ge 240) { [void]$telemStats.RttSamples.Dequeue() }
                $telemStats.RttSamples.Enqueue($pollRttMs)
            }
            $p50Rtt = $pollRttMs
            $p95Rtt = $pollRttMs
            if ($telemStats.RttSamples.Count -gt 0) {
                $sortedRtt = [int[]]$telemStats.RttSamples.ToArray()
                [Array]::Sort($sortedRtt)
                $p50Idx = [int][Math]::Floor(($sortedRtt.Length - 1) * 0.50)
                $p95Idx = [int][Math]::Floor(($sortedRtt.Length - 1) * 0.95)
                $p50Rtt = $sortedRtt[$p50Idx]
                $p95Rtt = $sortedRtt[$p95Idx]
            }

            $wireKB       = [Math]::Round($wireBytes / 1024.0, 2)
            $rawKB        = [Math]::Round($rawBytes / 1024.0, 2)
            $gzipSavedPct = if ($rawBytes -gt 0 -and $rawBytes -gt $wireBytes) { [Math]::Round((1.0 - ($wireBytes / [double]$rawBytes)) * 100.0, 0) } else { 0 }

            $nowTickUtc = [DateTime]::UtcNow.Ticks
            $elapsedSec = if ($telemStats.LastTickUtcTicks -gt 0L) {
                [Math]::Max(0.1, ($nowTickUtc - $telemStats.LastTickUtcTicks) / 10000000.0)
            } else {
                [Math]::Max(0.25, $stateContainer.IntervalMs / 1000.0)
            }
            $telemStats.LastTickUtcTicks = $nowTickUtc
            $bwKBs        = [Math]::Round($wireKB / $elapsedSec, 2)
            $totRxKB      = [Math]::Round($telemStats.TotalWireBytes / 1024.0, 1)
            $totRawKB     = [Math]::Round($telemStats.TotalRawBytes / 1024.0, 1)

            $dynCount  = if ($dynArr)  { $dynArr.Count }  else { 0 }
            $metaCount = if ($metaArr) { $metaArr.Count } else { 0 }
            $deadCount = if ($deadArr) { $deadArr.Count } else { 0 }

            if ($txtTelemTransport) {
                $txtTelemTransport.Text = "$($stateContainer.TransportBadge) | RTT: ${pollRttMs}ms (P50: ${p50Rtt}ms / P95: ${p95Rtt}ms)"
                $txtTelemTransport.ToolTip = "$($stateContainer.TransportBadge) [$($stateContainer.TargetDisplayName)] | RTT: ${pollRttMs}ms (Delta P50: ${p50Rtt}ms, P95: ${p95Rtt}ms)"
            }
            if ($txtTelemPayload) {
                $encLabel = if ($wasGzip) { "${gzipSavedPct}% GZIP" } else { "Uncompressed" }
                $txtTelemPayload.Text = "Wire: $($wireKB.ToString('F2')) KB ($encLabel)"
                $txtTelemPayload.ToolTip = "Differential Wire: $($wireKB.ToString('F2')) KB -> Raw: $($rawKB.ToString('F2')) KB ($encLabel)"
            }
            if ($txtTelemNetwork) {
                $txtTelemNetwork.Text = "BW: $($bwKBs.ToString('F2')) KB/s | RX: $($totRxKB.ToString('F1')) KB"
                $txtTelemNetwork.ToolTip = "Bandwidth: $($bwKBs.ToString('F2')) KB/s | Total Wire RX: $($totRxKB.ToString('F1')) KB (Raw: $($totRawKB.ToString('F1')) KB)"
            }
            if ($txtTelemDelta) {
                $txtTelemDelta.Text = "Seq #$seq | Dyn: $dynCount (+${metaCount}/-${deadCount})"
                $txtTelemDelta.ToolTip = "Sequence #$seq | Dynamic Updates: $dynCount | New Processes (+Meta): $metaCount | Exited (-Exit): $deadCount"
            }

            $curSummaryVm = $summaryVmHolder.Value
            if ($curSummaryVm) {
                $curSummaryVm.IsWindowMinimized = $isMinimized
            }
            if ($curSummaryVm -and $data['hw']) {
                $curSummaryVm.UpdateHardwareInfo($data['hw'])
            }

            $sysArr = $data['sys']
            if ($curSummaryVm -and $sysArr -and $sysArr.Count -ge 8) {
                $curSummaryVm.UpdateSummary(
                    [double]$sysArr[0],
                    [long]$sysArr[1],
                    [long]$sysArr[2],
                    [int]$sysArr[3],
                    [int]$sysArr[4],
                    [int]$sysArr[5],
                    [long]$sysArr[6],
                    [long]$sysArr[7]
                )

                if ($sysArr.Count -ge 27) {
                    $curSummaryVm.UpdateExtendedTelemetry($sysArr, $data['cores'], $elapsedSec)
                }
                $curSummaryVm.UpdateNetEtwStatus($newNetCap, $newNetEv)
                $accumNet    = ($newNetCap -eq 1 -and $elapsedSec -ge 0.05 -and $elapsedSec -le 15.0)
                $needTopScan = ($sysArr.Count -ge 27)
                if ($accumNet -or $needTopScan) {
                    $bestCpuPid = 0; $bestCpuName = ""; $bestCpuVal = -1.0
                    $bestComPid = 0; $bestComName = ""; $bestComVal = -1L
                    $bestRamPid = 0; $bestRamName = ""; $bestRamVal = -1L
                    $bestNetPid = 0; $bestNetName = ""; $bestNetTot = 0L; $bestNetRx = 0L; $bestNetTx = 0L
                    $bestIoPid  = 0; $bestIoName  = ""; $bestIoTot  = 0L; $bestIoRd  = 0L; $bestIoWr  = 0L

                    foreach ($pVm in $processMap.Values) {
                        if ($accumNet -and ($pVm.NetRxBps -gt 0L -or $pVm.NetTxBps -gt 0L)) {
                            $addRx = [long]([double]$pVm.NetRxBps * $elapsedSec)
                            $addTx = [long]([double]$pVm.NetTxBps * $elapsedSec)
                            $pVm.AddSessionNetworkBytes($addRx, $addTx)
                        }
                        if (-not $needTopScan -or $pVm.PID -le 0 -or $pVm.LifecycleState -eq 2) { continue }
                        if ($pVm.CPU -gt $bestCpuVal) {
                            $bestCpuVal  = $pVm.CPU
                            $bestCpuPid  = $pVm.PID
                            $bestCpuName = $pVm.Name
                        }
                        if ($pVm.PrivateBytes -gt $bestComVal) {
                            $bestComVal  = $pVm.PrivateBytes
                            $bestComPid  = $pVm.PID
                            $bestComName = $pVm.Name
                        }
                        if ($pVm.MemoryBytes -gt $bestRamVal) {
                            $bestRamVal  = $pVm.MemoryBytes
                            $bestRamPid  = $pVm.PID
                            $bestRamName = $pVm.Name
                        }
                        if ($newNetCap -eq 1 -and $pVm.NetTotalBps -gt $bestNetTot) {
                            $bestNetTot  = $pVm.NetTotalBps
                            $bestNetPid  = $pVm.PID
                            $bestNetName = $pVm.Name
                            $bestNetRx   = $pVm.NetRxBps
                            $bestNetTx   = $pVm.NetTxBps
                        }
                        if ($pVm.IoTotalBps -gt $bestIoTot) {
                            $bestIoTot   = $pVm.IoTotalBps
                            $bestIoPid   = $pVm.PID
                            $bestIoName  = $pVm.Name
                            $bestIoRd    = $pVm.IoReadBps
                            $bestIoWr    = $pVm.IoWriteBps
                        }
                    }

                    if ($needTopScan) {
                        if ($bestCpuVal -lt 0.05) { $bestCpuPid = 0; $bestCpuName = ""; $bestCpuVal = 0.0 }
                        if ($bestComVal -lt 0L)   { $bestComVal = 0L }
                        if ($bestRamVal -lt 0L)   { $bestRamVal = 0L }
                        $curSummaryVm.RecordTopProcessSample(
                            [DateTime]::UtcNow.Ticks,
                            $bestCpuPid, $bestCpuName, $bestCpuVal,
                            $bestComPid, $bestComName, $bestComVal,
                            $bestRamPid, $bestRamName, $bestRamVal,
                            $bestNetPid, $bestNetName, $bestNetRx, $bestNetTx, $newNetCap
                        )
                        $curSummaryVm.RecordTopIoSample($bestIoPid, $bestIoName, $bestIoRd, $bestIoWr)
                    }
                }

                $netTag = if ($curSummaryVm.NetThroughputFormatted -and $curSummaryVm.NetThroughputFormatted -ne "Net: 0.0 KB/s" -and $curSummaryVm.NetThroughputFormatted -ne "NET: 0.0 KB/s") { " | $($curSummaryVm.NetThroughputFormatted)" } else { "" }
                $etwTag = switch ($newNetCap) {
                    1 { " | Net ETW: $newNetEv/s" }
                    2 { " | Net ETW: AUTO-PAUSED" }
                    3 { " | Net ETW: NON-ADMIN" }
                    default { "" }
                }
                $telemMsg = "CPU: $($curSummaryVm.CpuSummaryFormatted) | Commit: $($curSummaryVm.CommitSummaryFormatted) | Procs: $($curSummaryVm.ProcessCount) | RAM: $($curSummaryVm.RamPctFormatted)$netTag$etwTag | Wire: $($wireKB.ToString('F2')) KB (${pollRttMs} ms)"
                $stateContainer.LastStatusText = $telemMsg
                if ($statusText -and -not $isMinimized) {
                    if ($stateContainer.IsPaused) {
                        $statusText.Text = "[PAUSED] $telemMsg"
                    } else {
                        $statusText.Text = $telemMsg
                    }
                }
            }

            # Append Rich Telemetry & Process Lifecycle Events to Audit Console
            if ($LogConsole) {
                $ts = (Get-Date).ToString("HH:mm:ss.fff")
                $sbLog = [System.Text.StringBuilder]::new()
                $colMsVal    = if ($data.ContainsKey('colMs'))    { [int]$data['colMs'] }    else { 0 }
                $svcMsVal    = if ($data.ContainsKey('svcMs'))    { [int]$data['svcMs'] }    else { 0 }
                $svcFullVal  = if ($data.ContainsKey('svcFull'))  { [int]$data['svcFull'] }  else { 0 }
                $metaPendVal = if ($data.ContainsKey('metaPend')) { [int]$data['metaPend'] } else { 0 }
                $svcDeadCnt  = if ($svcDeadArr) { $svcDeadArr.Count } else { 0 }
                $svcUpdCnt   = if ($svcArr)     { $svcArr.Count }     else { 0 }

                if ($seq -eq 1 -or $isFullSnap) {
                    $svcCount = if ($svcArr) { $svcArr.Count } else { 0 }
                    $pendSyncTag = if ($metaPendVal -gt 0) { " (MetaPending: $metaPendVal)" } else { "" }
                    [void]$sbLog.AppendLine("[$ts] [SYNC #$seq] Full Snapshot from '$($stateContainer.TargetDisplayName)' ($($stateContainer.TransportBadge)) | RTT: ${pollRttMs}ms (Col: ${colMsVal}ms, SvcScan: ${svcMsVal}ms) | Wire: $($wireKB.ToString('F2')) KB -> Raw: $($rawKB.ToString('F2')) KB (GZIP ${gzipSavedPct}% saved) | Procs: $metaCount$pendSyncTag, Services: $svcCount")
                } elseif ($stateContainer.VerboseTelemetryLog) {
                    $svcSyncMode = if ($svcFullVal -eq 1) { "full" } else { "delta" }
                    $svcTag  = if ($svcUpdCnt -gt 0 -or $svcDeadCnt -gt 0 -or $svcMsVal -gt 0) { ", SvcSync ($svcSyncMode): +$svcUpdCnt/-$svcDeadCnt, SvcScan: ${svcMsVal}ms" } else { "" }
                    $pendTag = if ($metaPendVal -gt 0) { ", MetaPending: $metaPendVal" } else { "" }
                    [void]$sbLog.AppendLine("[$ts] [TELEM]   Seq #$($seq.ToString().PadLeft(4)) | RTT: $($pollRttMs.ToString().PadLeft(3))ms (Col: ${colMsVal}ms, P50: ${p50Rtt}ms, P95: ${p95Rtt}ms) | Wire: $($wireKB.ToString('F2').PadLeft(5)) KB -> Raw: $($rawKB.ToString('F2').PadLeft(5)) KB (GZIP ${gzipSavedPct}%) | BW: $($bwKBs.ToString('F2')) KB/s (RX: $($totRxKB.ToString('F1')) KB) | Dyn: $dynCount, +Meta: $metaCount, -Exit: $deadCount$svcTag$pendTag")
                }

                $maxAuditPerTick = 25
                $spTotal = $spawnedLogNames.Count
                $spShow  = [Math]::Min($spTotal, $maxAuditPerTick)
                for ($si = 0; $si -lt $spShow; $si++) {
                    [void]$sbLog.AppendLine("[$ts] [PROC+]   Spawned: $($spawnedLogNames[$si])")
                }
                if ($spTotal -gt $maxAuditPerTick) {
                    [void]$sbLog.AppendLine("[$ts] [PROC+]   ... +$($spTotal - $maxAuditPerTick) more spawned processes")
                }
                $exTotal = $exitedLogNames.Count
                $exShow  = [Math]::Min($exTotal, $maxAuditPerTick)
                for ($ei = 0; $ei -lt $exShow; $ei++) {
                    [void]$sbLog.AppendLine("[$ts] [PROC-]   Exited:  $($exitedLogNames[$ei])")
                }
                if ($exTotal -gt $maxAuditPerTick) {
                    [void]$sbLog.AppendLine("[$ts] [PROC-]   ... +$($exTotal - $maxAuditPerTick) more exited processes")
                }

                if ($sbLog.Length -gt 0) {
                    &$writeLogTextToConsole $sbLog.ToString() $isMinimized
                }
            }

            # G. Update Tree / Flat View Order (Realtime Dynamic Metric Re-sorting; deferred while minimized)
            $dynSortProps = @("CPU", "CPUDelta", "TreeCPU", "PeakCPU", "MemoryBytes", "PrivateBytes", "PeakPrivateBytes", "PrivateBytesDelta", "MemoryDelta", "Threads", "Handles", "Status", "NetRxBps", "NetTxBps", "NetTotalBps", "TreeNetRxBps", "TreeNetTxBps", "TreeNetTotalBps", "IoTotalBps", "TreeIoTotalBps", "IoReadBps", "IoWriteBps", "PageFaultsPerSec")
            $hasDynOrDead = ($dynArr -and $dynArr.Count -gt 0) -or ($deadArr -and $deadArr.Count -gt 0)
            $isDynSortActive = $hasDynOrDead -and ($stateContainer.SortProperty -in $dynSortProps)
            $sortCadence = if ($stateContainer.ContainsKey('DynamicSortCadenceTicks')) { [Math]::Max(1, [int]$stateContainer.DynamicSortCadenceTicks) } else { 1 }
            $allowDynSortTick = $true
            if ($isDynSortActive -and -not $structureChanged -and $sortCadence -gt 1) {
                $dynSortTickHolder.Count = ([int]$dynSortTickHolder.Count) + 1
                $allowDynSortTick = (([int]$dynSortTickHolder.Count % $sortCadence) -eq 0)
            } elseif ($structureChanged) {
                $dynSortTickHolder.Count = 0
            }
            $needsOrderPass = $structureChanged -or ($isDynSortActive -and $allowDynSortTick)
            if ($isMinimized) {
                if ($needsOrderPass -or $ProcessCollection.Count -eq 0 -or $hasDynOrDead) {
                    $uiStatusCache.NeedsRestoreSync = $true
                }
                $timelineState.HasInitialized = $false
            } else {
                & $updateTimelineColumn $hostNowFt ($structureChanged -or $timelineStructureChanged)
                if ($needsOrderPass -or $ProcessCollection.Count -eq 0) {
                    & $updateViewCollections
                } elseif ($hasDynOrDead) {
                    & $recalculateTreeCpu
                }
                & $syncProcLoadingOverlay
            }

            if ($stateContainer.OnTickProcessed) {
                try { & $stateContainer.OnTickProcessed $elapsedSec $newNetCap } catch {}
            }
        } catch {
            $stateContainer.LastErr = "UI Sync Error: $($_.Exception.Message)"
        }
    }.GetNewClosure()

    $timer.add_Tick($tickHandler)
    $timer.Start()

    $enqueueCommand = {
        param([hashtable]$cmdObj, [scriptblock]$onComplete)
        $reqId = [guid]::NewGuid().ToString("N")
        $cmdObj['RequestId'] = $reqId
        if (-not $cmdObj.ContainsKey('TabId') -or [string]::IsNullOrWhiteSpace([string]$cmdObj['TabId'])) {
            $cmdObj['TabId'] = [string]$stateContainer.ActiveTabId
        }
        if ($onComplete) {
            $callbacks[$reqId] = $onComplete
        }
        $stateContainer.CommandQueue.Enqueue($cmdObj)
        [void]$stateContainer.WakeEvent.Set()
    }.GetNewClosure()

    $setSummaryViewModel = {
        param([Object]$vm)
        if ($vm) { $summaryVmHolder.Value = $vm }
    }.GetNewClosure()

    $reconcileServices = {
        param([System.Collections.Generic.List[Object]]$desiredServices)
        if ($null -ne $ServicesCollection) {
            &$reconcileCollection $ServicesCollection $desiredServices $null
        }
    }.GetNewClosure()

    $disposeEngine = {
        param([int]$graceWaitMs = 3500)
        try {
            $stateContainer.OnTickProcessed       = $null
            $stateContainer.OnSessionStateChanged = $null
            $stateContainer.OnActiveTabStatusSync = $null
            $stateContainer.EnableNetEtw          = $false
            $stateContainer.IsStopping            = $true
        } catch {}
        try { if ($timer) { $timer.Stop() } } catch {}
        try { if ($iconDrainTimer) { $iconDrainTimer.Stop() } } catch {}
        try { if ($stateContainer.WakeEvent) { [void]$stateContainer.WakeEvent.Set() } } catch {}
        try { if ($stateContainer.IconWakeEvent) { [void]$stateContainer.IconWakeEvent.Set() } } catch {}
        try {
            if ($asyncHandle -and $asyncHandle.AsyncWaitHandle) {
                if ($asyncHandle.AsyncWaitHandle.WaitOne($graceWaitMs)) {
                    try { [void]$ps.EndInvoke($asyncHandle) } catch {}
                } else {
                    try { [void]$ps.BeginStop($null, $null) } catch {}
                    try { [void]$asyncHandle.AsyncWaitHandle.WaitOne(500) } catch {}
                }
            }
        } catch {}
        try {
            if ($iconWorkerHandle -and $iconWorkerHandle.AsyncWaitHandle) {
                if ($iconWorkerHandle.AsyncWaitHandle.WaitOne(1000)) {
                    try { [void]$iconWorkerPs.EndInvoke($iconWorkerHandle) } catch {}
                } else {
                    try { [void]$iconWorkerPs.BeginStop($null, $null) } catch {}
                    try { [void]$iconWorkerHandle.AsyncWaitHandle.WaitOne(300) } catch {}
                }
            }
        } catch {}
        try { if ($iconWorkerPs) { $iconWorkerPs.Dispose() } } catch {}
        try {
            if ($iconWorkerRs) {
                $iconWorkerRs.Close()
                $iconWorkerRs.Dispose()
            }
        } catch {}
        try { if ($stateContainer.IconWakeEvent) { $stateContainer.IconWakeEvent.Dispose() } } catch {}
        try { if ($ps) { $ps.Dispose() } } catch {}
        try {
            if ($rs) {
                $rs.Close()
                $rs.Dispose()
            }
        } catch {}
        try { if ($stateContainer.WakeEvent) { $stateContainer.WakeEvent.Dispose() } } catch {}
    }.GetNewClosure()

    return @{
        Runspace            = $rs
        PowerShell          = $ps
        Handle              = $asyncHandle
        IconRunspace        = $iconWorkerRs
        IconPowerShell      = $iconWorkerPs
        IconHandle          = $iconWorkerHandle
        IconDrainTimer      = $iconDrainTimer
        Timer               = $timer
        StateContainer      = $stateContainer
        ProcessMap          = $processMap
        ServicesMap         = $servicesMap
        PidServicesMap      = $pidServicesMap
        TelemStats          = $telemStats
        LifetimeStores      = $lifetimeStores
        TimelineClock       = $timelineClock
        RefreshTree         = $updateViewCollections
        RefreshTimeline     = $updateTimelineColumn
        SyncLoadingOverlay  = $syncProcLoadingOverlay
        RemoveLifetimeStore = $removeLifetimeStore
        SendCommand         = $enqueueCommand
        SetSummaryViewModel = $setSummaryViewModel
        ReconcileServices   = $reconcileServices
        ReconcileCollection = $reconcileCollection
        ClearIconPending    = $clearIconPending
        RequestFullSync     = $requestFullSync
        Dispose             = $disposeEngine
    }
}
