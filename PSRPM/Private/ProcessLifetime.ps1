#Requires -Version 5.1
# PSRPM Historical Process Lifetime Store & Tree Projection Engine
# Poll-derived per-host-tab lifecycle history (zero extra remote Win32/ETW overhead)
# 100% Pure PowerShell 5.1 Classes & Functions (Fileless, 7-bit ASCII)

class ProcessLifetimeRecord {
    [string]$Key
    [int]$PID
    [int]$ParentPID
    [long]$CreateTime
    [long]$ExitFt
    [long]$ExitLoFt
    [string]$ExitReason
    [bool]$Approx
    [string]$Name
    [string]$User
    [int]$SessionId
    [string]$Architecture
    [string]$Category
    [string]$Path
    [string]$CommandLine
    [string]$Description
    [string]$CompanyName
    [string]$HostedServices
    [double]$PeakCPU
    [long]$PeakPrivateBytes

    ProcessLifetimeRecord() {
        $this.Key              = ""
        $this.PID              = 0
        $this.ParentPID        = 0
        $this.CreateTime       = 0L
        $this.ExitFt           = 0L
        $this.ExitLoFt         = 0L
        $this.ExitReason       = "Dead"
        $this.Approx           = $false
        $this.Name             = ""
        $this.User             = "N/A"
        $this.SessionId        = 0
        $this.Architecture     = ""
        $this.Category         = "System"
        $this.Path             = "N/A"
        $this.CommandLine      = "N/A"
        $this.Description      = ""
        $this.CompanyName      = ""
        $this.HostedServices   = ""
        $this.PeakCPU          = 0.0
        $this.PeakPrivateBytes = 0L
    }
}

class ProcessLifetimeStore {
    [string]$TabId
    [long]$CaptureStartFt
    [long]$LastSeenFt
    [long]$PrevSeenFt
    [long]$LastSeenBeforeGap
    [int]$IntervalMs
    [int]$MaxRecords
    [bool]$Truncated
    [bool]$GapDetectedThisTick
    [int]$GapCount
    [System.Collections.Generic.List[Object]]$Gaps
    [System.Collections.Generic.Dictionary[string, Object]]$Exited
    [System.Collections.Generic.Queue[string]]$ExitOrder
    [long]$Generation

    ProcessLifetimeStore([string]$tabId, [int]$intervalMs) {
        $this.TabId               = if ([string]::IsNullOrWhiteSpace($tabId)) { "tab_0" } else { $tabId }
        $this.CaptureStartFt      = 0L
        $this.LastSeenFt          = 0L
        $this.PrevSeenFt          = 0L
        $this.LastSeenBeforeGap   = 0L
        $this.IntervalMs          = if ($intervalMs -ge 250) { $intervalMs } else { 1000 }
        $this.MaxRecords          = 10000
        $this.Truncated           = $false
        $this.GapDetectedThisTick = $false
        $this.GapCount            = 0
        $this.Gaps                = [System.Collections.Generic.List[Object]]::new()
        $this.Exited              = [System.Collections.Generic.Dictionary[string, Object]]::new([System.StringComparer]::Ordinal)
        $this.ExitOrder           = [System.Collections.Generic.Queue[string]]::new()
        $this.Generation          = 0L
    }

    static [string] MakeKey([int]$pidVal, [long]$createFt) {
        $ct = if ($createFt -gt 0L) { $createFt } else { 0L }
        return "${pidVal}_${ct}"
    }

    static [string] GetViewModelKey([object]$vm) {
        if ($vm.ObservedLifetimeKey) { return $vm.ObservedLifetimeKey }
        if ($vm.CreateTime -gt 0L) {
            return [ProcessLifetimeStore]::MakeKey($vm.PID, $vm.CreateTime)
        }
        $vm.ObservedLifetimeKey = "$($vm.PID)_observed_$([guid]::NewGuid().ToString('N'))"
        return $vm.ObservedLifetimeKey
    }

    [void] TouchSeen([long]$hostNowFt) {
        $this.TouchSeen($hostNowFt, $this.IntervalMs)
    }

    [void] TouchSeen([long]$hostNowFt, [int]$currentIntervalMs) {
        $safeInt = if ($currentIntervalMs -ge 250) { $currentIntervalMs } else { $this.IntervalMs }
        $effectiveInt = [Math]::Max($this.IntervalMs, $safeInt)
        $this.IntervalMs = $safeInt
        $this.GapDetectedThisTick = $false

        if ($hostNowFt -le 0L) {
            $hostNowFt = [DateTime]::UtcNow.ToFileTimeUtc()
        }

        if ($this.CaptureStartFt -le 0L) {
            $this.CaptureStartFt = $hostNowFt
            $this.PrevSeenFt     = $hostNowFt
            $this.LastSeenFt     = $hostNowFt
            $this.Generation++
            return
        }

        $deltaMs = ($hostNowFt - $this.LastSeenFt) / 10000.0
        if ($deltaMs -lt 0.0) {
            # A backwards clock jump invalidates the exit bounds for this tick.
            # Resume gap detection from the new clock value on the next tick.
            $this.PrevSeenFt = $hostNowFt
            $this.LastSeenFt = $hostNowFt
            $this.GapDetectedThisTick = $true
            $this.Generation++
            return
        }
        $gapThreshMs = ([double]$effectiveInt * 3.0) + 1000.0
        if ($deltaMs -gt $gapThreshMs) {
            $this.GapDetectedThisTick = $true
            $this.LastSeenBeforeGap   = $this.LastSeenFt
            $this.GapCount++
            $this.Generation++
            if ($this.Gaps.Count -lt 50) {
                $gapObj = [PSCustomObject]@{
                    StartFt    = $this.LastSeenFt
                    EndFt      = $hostNowFt
                    DurationMs = [long][Math]::Round($deltaMs)
                }
                $this.Gaps.Add($gapObj)
            }
        }

        $this.PrevSeenFt = $this.LastSeenFt
        $this.LastSeenFt = $hostNowFt
    }

    [void] MarkSpawn() {
        $this.Generation++
    }

    [Object] AddExit([Object]$vm, [long]$exitFt, [long]$exitLoFt, [string]$reason) {
        if ($null -eq $vm) { return $null }
        $pidVal   = [int]$vm.PID
        $createFt = [long]$vm.CreateTime
        $key      = [ProcessLifetimeStore]::GetViewModelKey($vm)

        if ($this.Exited.ContainsKey($key)) {
            return $this.Exited[$key]
        }

        while ($this.Exited.Count -ge $this.MaxRecords -and $this.ExitOrder.Count -gt 0) {
            $evictKey = $this.ExitOrder.Dequeue()
            [void]$this.Exited.Remove($evictKey)
            $this.Truncated = $true
        }

        $safeExitFt = if ($exitFt -gt 0L) { $exitFt } elseif ($this.LastSeenFt -gt 0L) { $this.LastSeenFt } else { [DateTime]::UtcNow.ToFileTimeUtc() }
        $safeLoFt   = if ($exitLoFt -gt 0L) { $exitLoFt } elseif ($this.PrevSeenFt -gt 0L) { $this.PrevSeenFt } else { $safeExitFt }
        if ($safeLoFt -gt $safeExitFt) { $safeLoFt = $safeExitFt }
        $safeReason = if ([string]::IsNullOrWhiteSpace($reason)) { "Dead" } else { $reason }

        $rec = [ProcessLifetimeRecord]::new()
        $rec.Key              = $key
        $rec.PID              = $pidVal
        $rec.ParentPID        = [int]$vm.ParentPID
        $rec.CreateTime       = $createFt
        $rec.ExitFt           = $safeExitFt
        $rec.ExitLoFt         = $safeLoFt
        $rec.ExitReason       = $safeReason
        $rec.Approx           = ($this.GapDetectedThisTick -or ($safeReason -eq "ResyncPruned"))
        $rec.Name             = if ($vm.Name) { [string]$vm.Name } else { "PID $pidVal" }
        $rec.User             = if ($vm.User) { [string]$vm.User } else { "N/A" }
        $rec.SessionId        = [int]$vm.SessionId
        $rec.Architecture     = if ($vm.Architecture) { [string]$vm.Architecture } else { "" }
        $rec.Category         = if ($vm.Category) { [string]$vm.Category } else { "System" }
        $rec.Path             = if ($vm.Path) { [string]$vm.Path } else { "N/A" }
        $rec.CommandLine      = if ($vm.CommandLine) { [string]$vm.CommandLine } else { "N/A" }
        $rec.Description      = if ($vm.Description) { [string]$vm.Description } else { "" }
        $rec.CompanyName      = if ($vm.CompanyName) { [string]$vm.CompanyName } else { "" }
        $rec.HostedServices   = if ($vm.HostedServices) { [string]$vm.HostedServices } else { "" }
        $rec.PeakCPU          = [double]$vm.PeakCPU
        $rec.PeakPrivateBytes = [long]$vm.PeakPrivateBytes

        $this.Exited[$key] = $rec
        $this.ExitOrder.Enqueue($key)
        $this.Generation++
        return $rec
    }

    [void] Reset() {
        $this.CaptureStartFt      = 0L
        $this.LastSeenFt          = 0L
        $this.PrevSeenFt          = 0L
        $this.LastSeenBeforeGap   = 0L
        $this.Truncated           = $false
        $this.GapDetectedThisTick = $false
        $this.GapCount            = 0
        $this.Gaps.Clear()
        $this.Exited.Clear()
        $this.ExitOrder.Clear()
        $this.Generation++
    }
}

$script:PSRPMLifetimeGridLengths = $null
function Get-PSRPMLifetimeGridLength {
    param([int]$bucket)
    if ($null -eq $script:PSRPMLifetimeGridLengths) {
        $arr = [Object[]]::new(513)
        $glType = [System.Windows.GridLength]
        $guStar = [System.Windows.GridUnitType]::Star
        for ($i = 0; $i -le 512; $i++) {
            $arr[$i] = [Activator]::CreateInstance($glType, @([double]$i, $guStar))
        }
        $script:PSRPMLifetimeGridLengths = $arr
    }
    $clamped = $bucket
    if ($clamped -lt 0) { $clamped = 0 }
    elseif ($clamped -gt 512) { $clamped = 512 }
    return $script:PSRPMLifetimeGridLengths[$clamped]
}

function Format-PSRPMLifetimeDuration {
    param([double]$Seconds)
    if ($Seconds -lt 0.0) { $Seconds = 0.0 }
    if ($Seconds -lt 1.0) { return "< 1s" }
    if ($Seconds -lt 10.0) { return ("{0:F1}s" -f $Seconds) }
    $totalSec = [long][Math]::Floor($Seconds)
    if ($totalSec -lt 60L) { return ("{0}s" -f $totalSec) }
    $mins = [long][Math]::Floor($totalSec / 60L)
    $remS = $totalSec % 60L
    if ($mins -lt 60L) {
        return ("{0}m {1:D2}s" -f $mins, $remS)
    }
    $hrs = [long][Math]::Floor($mins / 60L)
    $remM = $mins % 60L
    if ($hrs -lt 24L) {
        return ("{0}h {1:D2}m" -f $hrs, $remM)
    }
    $days = [long][Math]::Floor($hrs / 24L)
    $remH = $hrs % 24L
    return ("{0}d {1:D2}h" -f $days, $remH)
}

function Format-PSRPMLifetimeClock {
    param(
        [long]$FileTimeUtc,
        [bool]$SameDay = $true
    )
    if ($FileTimeUtc -le 0L) { return "N/A" }
    try {
        $dtLocal = [DateTime]::FromFileTimeUtc($FileTimeUtc).ToLocalTime()
        if ($SameDay) {
            return $dtLocal.ToString("HH:mm:ss")
        }
        return $dtLocal.ToString("MM-dd HH:mm")
    } catch {
        return "N/A"
    }
}

function Format-PSRPMLifetimeExitLine {
    param(
        [Object]$Record,
        [long]$HostNowFt = 0L
    )
    if ($null -eq $Record) { return "" }
    $endFt = if ($Record.ExitFt -gt 0L) { [long]$Record.ExitFt } elseif ($HostNowFt -gt 0L) { $HostNowFt } else { 0L }
    $durPart = ""
    if ($Record.CreateTime -gt 0L -and $endFt -ge $Record.CreateTime) {
        $durSec = ($endFt - $Record.CreateTime) / 10000000.0
        $durFmt = Format-PSRPMLifetimeDuration -Seconds $durSec
        $tilde  = if ([bool]$Record.Approx) { "~" } else { "" }
        $shortTag = if ($durSec -lt 5.0) { ", <5s" } else { "" }
        $durPart = ", ran ${tilde}${durFmt}${shortTag}"
    }
    $reasonTag = switch ([string]$Record.ExitReason) {
        "PidReuse"     { " [PID Reused]" }
        "ResyncPruned" { " [Resync Pruned]" }
        default        { if ([bool]$Record.Approx) { " [Approx]" } else { "" } }
    }
    return ("{0} (PID {1}{2}){3}" -f $Record.Name, $Record.PID, $durPart, $reasonTag)
}

class ProcessLifetimeRow {
    [string]$Key
    [int]$PID
    [string]$PIDDisplay
    [int]$ParentPID
    [string]$Name
    [string]$User
    [int]$SessionId
    [string]$Architecture
    [string]$Category
    [string]$Path
    [string]$CommandLine
    [string]$Description
    [string]$CompanyName
    [string]$HostedServices
    [double]$PeakCPU
    [string]$PeakCPUFormatted
    [long]$PeakPrivateBytes
    [string]$PeakPrivateFormatted
    [long]$CreateTime
    [long]$EffectiveStartFt
    [long]$ActualEndFt
    [long]$RangeStartFt
    [long]$RangeEndFt
    [bool]$IsRunning
    [string]$ExitReason
    [bool]$Approx
    [bool]$ShortLived
    [bool]$StartEstimated
    [bool]$StartedBeforeCap
    [string]$StateLabel
    [string]$BadgeText
    [string]$BadgeVisibility
    [string]$StartClock
    [string]$EndClock
    [double]$DurationSeconds
    [string]$DurationFormatted
    [int]$Level
    [double]$IndentWidth
    [Object]$TreeGuideGeometry
    [double]$RowOpacity
    [string]$BarKind
    [Object]$BarOffsetWidth
    [Object]$BarDurationWidth
    [Object]$BarTailWidth
    [string]$BarToolTip

    hidden [long]$_ExitFt
    hidden [long]$_ExitLoFt
    hidden [string]$_ResolvedParent

    ProcessLifetimeRow() {
        $this._ResolvedParent = ""
    }
}

function Get-PSRPMLifetimeRows {
    param(
        [Object]$ProcessMap,
        [Object]$Store,
        [string]$SearchText = "",
        [bool]$OnlyRunning = $false,
        [bool]$ScaleToDisplayed = $true,
        [string]$FocusKey = "",
        [long]$HostNowFt = 0L,
        [bool]$IsCompactRows = $false,
        [double]$PixelsPerDip = 1.0
    )

    $liveEndFt = if ($HostNowFt -gt 0L) {
        $HostNowFt
    } elseif ($Store -and $Store.LastSeenFt -gt 0L) {
        [long]$Store.LastSeenFt
    } else {
        [DateTime]::UtcNow.ToFileTimeUtc()
    }

    $captureStartFt = if ($Store -and $Store.CaptureStartFt -gt 0L) {
        [long]$Store.CaptureStartFt
    } else {
        $liveEndFt
    }

    # 1. Merge live processes + historical exited processes into single-allocation ProcessLifetimeRow nodes
    $estCap = 64
    if ($ProcessMap) { $estCap += $ProcessMap.Count }
    if ($Store -and $Store.Exited) { $estCap += $Store.Exited.Count }

    $allByKey   = [System.Collections.Generic.Dictionary[string, Object]]::new($estCap, [System.StringComparer]::Ordinal)
    $candsByPid = [System.Collections.Generic.Dictionary[int, System.Collections.Generic.List[Object]]]::new($estCap)

    $totalRunningCount = 0

    if ($Store -and $Store.Exited) {
        foreach ($kvp in $Store.Exited.GetEnumerator()) {
            $rec = $kvp.Value
            if ($null -eq $rec) { continue }
            $nodePid = [int]$rec.PID
            $ctVal   = [long]$rec.CreateTime
            $k = [string]$rec.Key
            if ([string]::IsNullOrEmpty($k)) {
                $ctSafe = if ($ctVal -gt 0L) { $ctVal } else { 0L }
                $k = "${nodePid}_${ctSafe}"
            }
            $startEst = ($ctVal -le 0L)
            $effStart = if ($startEst) { $captureStartFt } else { $ctVal }
            $exitFtVal = [long]$rec.ExitFt
            $actualEnd = if ($exitFtVal -gt 0L) { $exitFtVal } else { $liveEndFt }
            if ($actualEnd -lt $effStart) { $actualEnd = $effStart }
            $durSec = ($actualEnd - $effStart) / 10000000.0
            if ($durSec -lt 0.0) { $durSec = 0.0 }

            $entry = [ProcessLifetimeRow]::new()
            $entry.Key              = $k
            $entry.PID              = $nodePid
            $entry.ParentPID        = [int]$rec.ParentPID
            $entry.CreateTime       = $ctVal
            $entry.EffectiveStartFt = $effStart
            $entry.StartEstimated   = $startEst
            $entry.StartedBeforeCap = (-not $startEst -and $effStart -lt $captureStartFt)
            $entry.ActualEndFt      = $actualEnd
            $entry._ExitFt          = $exitFtVal
            $entry._ExitLoFt        = [long]$rec.ExitLoFt
            $entry.IsRunning        = $false
            $entry.ExitReason       = [string]$rec.ExitReason
            $entry.Approx           = [bool]$rec.Approx
            $entry.ShortLived       = (-not $startEst -and $durSec -lt 5.0)
            $entry.DurationSeconds  = [Math]::Round($durSec, 2)
            $entry.Name             = [string]$rec.Name
            $entry.User             = [string]$rec.User
            $entry.SessionId        = [int]$rec.SessionId
            $entry.Architecture     = [string]$rec.Architecture
            $entry.Category         = [string]$rec.Category
            $entry.Path             = [string]$rec.Path
            $entry.CommandLine      = [string]$rec.CommandLine
            $entry.Description      = [string]$rec.Description
            $entry.CompanyName      = [string]$rec.CompanyName
            $entry.HostedServices   = [string]$rec.HostedServices
            $entry.PeakCPU          = [double]$rec.PeakCPU
            $entry.PeakPrivateBytes = [long]$rec.PeakPrivateBytes

            $allByKey[$k] = $entry
            $candList = $null
            if (-not $candsByPid.TryGetValue($nodePid, [ref]$candList)) {
                $candList = [System.Collections.Generic.List[Object]]::new(2)
                $candsByPid[$nodePid] = $candList
            }
            $candList.Add($entry)
        }
    }

    if ($ProcessMap) {
        foreach ($kvp in $ProcessMap.GetEnumerator()) {
            $vm = $kvp.Value
            if ($null -eq $vm) { continue }
            $nodePid = [int]$vm.PID
            $ctVal   = [long]$vm.CreateTime
            $k = [ProcessLifetimeStore]::GetViewModelKey($vm)
            if ($allByKey.ContainsKey($k)) {
                # Already recorded as exited (e.g. during 1-tick red flash)
                continue
            }
            $isExitingFlash = ($vm.LifecycleState -eq 2)
            $startEst = ($ctVal -le 0L)
            $effStart = if ($startEst) { $captureStartFt } else { $ctVal }
            $actualEnd = $liveEndFt
            if ($actualEnd -lt $effStart) { $actualEnd = $effStart }
            $durSec = ($actualEnd - $effStart) / 10000000.0
            if ($durSec -lt 0.0) { $durSec = 0.0 }

            $entry = [ProcessLifetimeRow]::new()
            $entry.Key              = $k
            $entry.PID              = $nodePid
            $entry.ParentPID        = [int]$vm.ParentPID
            $entry.CreateTime       = $ctVal
            $entry.EffectiveStartFt = $effStart
            $entry.StartEstimated   = $startEst
            $entry.StartedBeforeCap = (-not $startEst -and $effStart -lt $captureStartFt)
            $entry.ActualEndFt      = $actualEnd
            $entry._ExitFt          = if ($isExitingFlash) { $liveEndFt } else { 0L }
            $entry._ExitLoFt        = 0L
            $entry.IsRunning        = (-not $isExitingFlash)
            $entry.ExitReason       = if ($isExitingFlash) { "Dead" } else { "" }
            $entry.Approx           = $false
            $entry.ShortLived       = ($isExitingFlash -and -not $startEst -and $durSec -lt 5.0)
            $entry.DurationSeconds  = [Math]::Round($durSec, 2)
            $entry.Name             = if ($vm.Name) { [string]$vm.Name } else { "PID $nodePid" }
            $entry.User             = if ($vm.User) { [string]$vm.User } else { "N/A" }
            $entry.SessionId        = [int]$vm.SessionId
            $entry.Architecture     = if ($vm.Architecture) { [string]$vm.Architecture } else { "" }
            $entry.Category         = if ($vm.Category) { [string]$vm.Category } else { "System" }
            $entry.Path             = if ($vm.Path) { [string]$vm.Path } else { "N/A" }
            $entry.CommandLine      = if ($vm.CommandLine) { [string]$vm.CommandLine } else { "N/A" }
            $entry.Description      = if ($vm.Description) { [string]$vm.Description } else { "" }
            $entry.CompanyName      = if ($vm.CompanyName) { [string]$vm.CompanyName } else { "" }
            $entry.HostedServices   = if ($vm.HostedServices) { [string]$vm.HostedServices } else { "" }
            $entry.PeakCPU          = [double]$vm.PeakCPU
            $entry.PeakPrivateBytes = [long]$vm.PeakPrivateBytes

            if ($entry.IsRunning) { $totalRunningCount++ }
            $allByKey[$k] = $entry
            $candList = $null
            if (-not $candsByPid.TryGetValue($nodePid, [ref]$candList)) {
                $candList = [System.Collections.Generic.List[Object]]::new(2)
                $candsByPid[$nodePid] = $candList
            }
            $candList.Add($entry)
        }
    }

    $totalMergedCount = $allByKey.Count
    $totalExitedCount = $totalMergedCount - $totalRunningCount

    # 2. Cycle-Safe Historical Parent Resolution
    # Rule: candidate.CreateTime <= child.CreateTime, candidate did not exit before child started, tie broken by PID/Key
    foreach ($node in $allByKey.Values) {
        $ppid = $node.ParentPID
        if ($ppid -le 0 -or $ppid -eq $node.PID) {
            continue
        }
        $cands = $null
        if (-not $candsByPid.TryGetValue($ppid, [ref]$cands)) {
            continue
        }
        $bestParent = $null
        $nodeCt = $node.CreateTime
        $nodeKey = $node.Key
        foreach ($cand in $cands) {
            if ($cand.Key -eq $nodeKey) { continue }
            $candCt = $cand.CreateTime
            if ($candCt -gt 0L -and $nodeCt -gt 0L -and $candCt -gt $nodeCt) {
                continue
            }
            if (-not $cand.IsRunning -and $cand._ExitFt -gt 0L -and $nodeCt -gt 0L -and $cand._ExitFt -lt $nodeCt) {
                continue
            }
            if ($null -eq $bestParent) {
                $bestParent = $cand
            } else {
                if ($candCt -gt $bestParent.CreateTime) {
                    $bestParent = $cand
                } elseif ($candCt -eq $bestParent.CreateTime -and [string]::CompareOrdinal($cand.Key, $bestParent.Key) -lt 0) {
                    $bestParent = $cand
                }
            }
        }
        if ($null -ne $bestParent) {
            $node._ResolvedParent = $bestParent.Key
        }
    }

    # Break any remaining cycle deterministically using a single reusable HashSet + verified-safe set (O(N))
    $verifiedSafe = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $seenWalk     = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($node in $allByKey.Values) {
        $pk0 = $node._ResolvedParent
        if ([string]::IsNullOrEmpty($pk0) -or $verifiedSafe.Contains($node.Key)) { continue }
        $seenWalk.Clear()
        [void]$seenWalk.Add($node.Key)
        $curKey = $pk0
        $brokeCycle = $false
        while (-not [string]::IsNullOrEmpty($curKey)) {
            if ($verifiedSafe.Contains($curKey)) { break }
            if (-not $seenWalk.Add($curKey)) {
                $node._ResolvedParent = ""
                $brokeCycle = $true
                break
            }
            $nextNode = $null
            if (-not $allByKey.TryGetValue($curKey, [ref]$nextNode)) { break }
            $curKey = $nextNode._ResolvedParent
        }
        if (-not $brokeCycle) {
            foreach ($sk in $seenWalk) { [void]$verifiedSafe.Add($sk) }
        }
    }

    # 3. Focus Subtree Filtering (-FocusKey) -- build fullChildrenMap only when focus is active
    $focusSet = $null
    $hasFocus = (-not [string]::IsNullOrWhiteSpace($FocusKey))
    if ($hasFocus) {
        if (-not $allByKey.ContainsKey($FocusKey)) {
            return [PSCustomObject]@{
                Rows              = [System.Collections.Generic.List[Object]]::new()
                RangeStartFt      = $captureStartFt
                RangeEndFt        = $liveEndFt
                CaptureStartFt    = $captureStartFt
                LiveEndFt         = $liveEndFt
                SameDay           = $true
                TotalCount        = $totalMergedCount
                TotalRunningCount = $totalRunningCount
                TotalExitedCount  = $totalExitedCount
                DisplayedRunning  = 0
                DisplayedExited   = 0
                FocusMissing      = $true
            }
        }
        $fullChildrenMap = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[Object]]]::new([System.StringComparer]::Ordinal)
        foreach ($node in $allByKey.Values) {
            $pk = $node._ResolvedParent
            if (-not [string]::IsNullOrEmpty($pk) -and $allByKey.ContainsKey($pk)) {
                $chList = $null
                if (-not $fullChildrenMap.TryGetValue($pk, [ref]$chList)) {
                    $chList = [System.Collections.Generic.List[Object]]::new(4)
                    $fullChildrenMap[$pk] = $chList
                }
                $chList.Add($node)
            }
        }
        $focusSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        $stack = [System.Collections.Generic.Stack[string]]::new()
        $stack.Push($FocusKey)
        while ($stack.Count -gt 0) {
            $fk = $stack.Pop()
            if (-not $focusSet.Add($fk)) { continue }
            $fKids = $null
            if ($fullChildrenMap.TryGetValue($fk, [ref]$fKids)) {
                foreach ($ch in $fKids) {
                    if (-not $focusSet.Contains($ch.Key)) {
                        $stack.Push($ch.Key)
                    }
                }
            }
        }
    }

    # 4. Search & OnlyRunning Filters (Ancestor-Preserving, bounded at FocusKey)
    $q = if ($SearchText) { $SearchText.Trim() } else { "" }
    $hasSearch = ($q.Length -gt 0)
    $directMatches = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $keepSet       = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)

    if (-not $hasFocus -and -not $OnlyRunning -and -not $hasSearch) {
        # Fast-path: no active filters -- keep every merged node directly without redundant ancestor walks
        foreach ($kAll in $allByKey.Keys) {
            [void]$keepSet.Add($kAll)
        }
    } else {
        $ordIC = [System.StringComparison]::OrdinalIgnoreCase
        foreach ($node in $allByKey.Values) {
            $nKey = $node.Key
            if ($hasFocus -and -not $focusSet.Contains($nKey)) { continue }
            if ($OnlyRunning -and -not $node.IsRunning) { continue }

            $isMatch = $true
            if ($hasSearch) {
                $pidStr = $node.PID.ToString()
                $isMatch = ($node.Name.IndexOf($q, $ordIC) -ge 0) -or
                           ($pidStr.IndexOf($q, $ordIC) -ge 0) -or
                           ($node.User.IndexOf($q, $ordIC) -ge 0) -or
                           ($node.CommandLine.IndexOf($q, $ordIC) -ge 0) -or
                           ($node.Path.IndexOf($q, $ordIC) -ge 0) -or
                           ($node.Description.IndexOf($q, $ordIC) -ge 0) -or
                           ($node.HostedServices.IndexOf($q, $ordIC) -ge 0)
            }
            if ($isMatch) {
                [void]$directMatches.Add($nKey)
                [void]$keepSet.Add($nKey)
                $walkKey = $nKey
                while ($true) {
                    if ($hasFocus -and $walkKey -eq $FocusKey) { break }
                    $wNode = $allByKey[$walkKey]
                    $pKey = $wNode._ResolvedParent
                    if ([string]::IsNullOrEmpty($pKey)) { break }
                    $pNode = $null
                    if (-not $allByKey.TryGetValue($pKey, [ref]$pNode)) { break }
                    if ($hasFocus -and -not $focusSet.Contains($pKey)) { break }
                    if ($OnlyRunning -and -not $pNode.IsRunning) { break }
                    if (-not $keepSet.Add($pKey)) {
                        # Ancestor already added along with its own parent chain
                        break
                    }
                    $walkKey = $pKey
                }
            }
        }
    }

    # 5. Build Visible Tree Roots & Children Maps + Compute Time Axis Range in Single Pass
    $visRoots = [System.Collections.Generic.List[Object]]::new()
    $visKids  = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[Object]]]::new([System.StringComparer]::Ordinal)

    $rangeStartFt = $captureStartFt
    $rangeEndFt   = $liveEndFt
    $minStart = [long]::MaxValue
    $maxEnd   = 0L

    foreach ($k in $keepSet) {
        $node = $allByKey[$k]
        if ($ScaleToDisplayed) {
            $clampedStart = if ($node.EffectiveStartFt -lt $captureStartFt) { $captureStartFt } else { $node.EffectiveStartFt }
            if ($clampedStart -lt $minStart) { $minStart = $clampedStart }
            if ($node.ActualEndFt -gt $maxEnd) { $maxEnd = $node.ActualEndFt }
        }
        $pk = $node._ResolvedParent
        $attachToParent = (-not [string]::IsNullOrEmpty($pk)) -and $keepSet.Contains($pk) -and (-not ($hasFocus -and $k -eq $FocusKey))
        if ($attachToParent) {
            $kidList = $null
            if (-not $visKids.TryGetValue($pk, [ref]$kidList)) {
                $kidList = [System.Collections.Generic.List[Object]]::new(4)
                $visKids[$pk] = $kidList
            }
            $kidList.Add($node)
        } else {
            $visRoots.Add($node)
        }
    }

    if ($ScaleToDisplayed -and $keepSet.Count -gt 0) {
        if ($minStart -lt [long]::MaxValue) { $rangeStartFt = $minStart }
        if ($maxEnd -gt 0L) { $rangeEndFt = $maxEnd }
    }

    $minSpanFt = 10000000L # 1 second minimum axis span
    if (($rangeEndFt - $rangeStartFt) -lt $minSpanFt) {
        $rangeEndFt = $rangeStartFt + $minSpanFt
    }
    $spanFt = [double]($rangeEndFt - $rangeStartFt)
    $invSpan512 = 512.0 / $spanFt

    $sameDay = $true
    try {
        $d1 = [DateTime]::FromFileTimeUtc($rangeStartFt).ToLocalTime().Date
        $d2 = [DateTime]::FromFileTimeUtc($rangeEndFt).ToLocalTime().Date
        $sameDay = ($d1 -eq $d2)
    } catch {}
    $clockFmt = if ($sameDay) { "HH:mm:ss" } else { "MM-dd HH:mm" }
    $capStartClockStr = "N/A"
    if ($captureStartFt -gt 0L) {
        try { $capStartClockStr = [DateTime]::FromFileTimeUtc($captureStartFt).ToLocalTime().ToString($clockFmt) } catch {}
    }
    $unknownStartLabel = "Unknown (<= $capStartClockStr)"

    # Ensure GridLength lookup table (0..512*) is initialized once and cache local reference
    if ($null -eq $script:PSRPMLifetimeGridLengths) {
        [void](Get-PSRPMLifetimeGridLength -bucket 0)
    }
    $glArr = $script:PSRPMLifetimeGridLengths

    # 6. Iterative Pre-Order DFS Flatten & In-Place Row Projection (Zero Per-Row Function Dispatches)
    $rowsOut       = [System.Collections.Generic.List[Object]]::new($keepSet.Count)
    $dispRunning   = 0
    $dispExited    = 0
    $treeStep      = if ($IsCompactRows) { 12.0 } else { 16.0 }
    $hasGuideCache = ('PSRPMTreeGuideCache' -as [type]) -ne $null

    $dfsNodeStack  = [System.Collections.Generic.Stack[Object]]::new(64)
    $dfsDepthStack = [System.Collections.Generic.Stack[int]]::new(64)
    $dfsMaskStack  = [System.Collections.Generic.Stack[int]]::new(64)
    $dfsLastStack  = [System.Collections.Generic.Stack[bool]]::new(64)

    $rootCount = $visRoots.Count
    if ($rootCount -eq 1) {
        $dfsNodeStack.Push($visRoots[0])
        $dfsDepthStack.Push(0)
        $dfsMaskStack.Push(0)
        $dfsLastStack.Push($true)
    } elseif ($rootCount -gt 1) {
        $rootArr  = $visRoots.ToArray()
        $rootKeys = [long[]]::new($rootCount)
        for ($i = 0; $i -lt $rootCount; $i++) {
            $rn = $rootArr[$i]
            $rootKeys[$i] = if ($rn.CreateTime -gt 0L) { [long]$rn.CreateTime } else { [long]$rn.EffectiveStartFt }
        }
        [Array]::Sort([Array]$rootKeys, [Array]$rootArr)
        $rIdx = 0
        while ($rIdx -lt ($rootCount - 1)) {
            $rEnd = $rIdx + 1
            while ($rEnd -lt $rootCount -and $rootKeys[$rEnd] -eq $rootKeys[$rIdx]) { $rEnd++ }
            $rLen = $rEnd - $rIdx
            if ($rLen -gt 1) {
                $subItems = [Object[]]::new($rLen)
                $subPids  = [int[]]::new($rLen)
                for ($s = 0; $s -lt $rLen; $s++) {
                    $subItems[$s] = $rootArr[$rIdx + $s]
                    $subPids[$s]  = [int]$subItems[$s].PID
                }
                [Array]::Sort([Array]$subPids, [Array]$subItems)
                for ($s = 0; $s -lt $rLen; $s++) {
                    $rootArr[$rIdx + $s] = $subItems[$s]
                }
            }
            $rIdx = $rEnd
        }
        for ($ri = $rootCount - 1; $ri -ge 0; $ri--) {
            $dfsNodeStack.Push($rootArr[$ri])
            $dfsDepthStack.Push(0)
            $dfsMaskStack.Push(0)
            $dfsLastStack.Push(($ri -eq ($rootCount - 1)))
        }
    }

    $visitedDfs = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    while ($dfsNodeStack.Count -gt 0) {
        $node    = $dfsNodeStack.Pop()
        $depth   = $dfsDepthStack.Pop()
        $ancMask = $dfsMaskStack.Pop()
        $isLast  = $dfsLastStack.Pop()
        if (-not $visitedDfs.Add($node.Key)) { continue }

        $isRun = $node.IsRunning
        if ($isRun) { $dispRunning++ } else { $dispExited++ }

        $effStartFt = $node.EffectiveStartFt
        $actEndFt   = $node.ActualEndFt
        $clampedStart = if ($effStartFt -lt $rangeStartFt) { $rangeStartFt } else { $effStartFt }
        $clampedEnd   = if ($actEndFt -gt $rangeEndFt) { $rangeEndFt } else { $actEndFt }
        if ($clampedEnd -lt $clampedStart) { $clampedEnd = $clampedStart }

        $leftBkt = [int][Math]::Floor(($clampedStart - $rangeStartFt) * $invSpan512)
        if ($leftBkt -lt 0) { $leftBkt = 0 }
        elseif ($leftBkt -gt 508) { $leftBkt = 508 }

        $barBkt = [int][Math]::Ceiling(($clampedEnd - $clampedStart) * $invSpan512)
        if ($barBkt -lt 4) { $barBkt = 4 } # Ensure sub-second / short-lived processes remain visibly clickable
        if (($leftBkt + $barBkt) -gt 512) {
            $barBkt = 512 - $leftBkt
            if ($barBkt -lt 2) {
                $barBkt = 2
                $leftBkt = 510
            }
        }
        $rightBkt = 512 - $leftBkt - $barBkt

        $exReason = $node.ExitReason
        $isApprox = $node.Approx
        $isShort  = $node.ShortLived

        $stateLabel = if ($isRun) {
            "Running"
        } elseif ($exReason -eq "PidReuse") {
            "Exited (PID Reused)"
        } elseif ($exReason -eq "ResyncPruned") {
            "Exited (Resync)"
        } elseif ($isApprox) {
            "Exited (Approx)"
        } else {
            "Exited"
        }

        $barKind = if ($isApprox -or $isShort) {
            "Approx"
        } elseif ($isRun) {
            "Running"
        } else {
            "Exited"
        }

        # Inline duration formatting (avoids per-row PS function dispatch)
        $durVal = $node.DurationSeconds
        if ($durVal -lt 0.0) { $durVal = 0.0 }
        $durBody = if ($durVal -lt 1.0) {
            "< 1s"
        } elseif ($durVal -lt 10.0) {
            "{0:F1}s" -f $durVal
        } else {
            $totS = [long][Math]::Floor($durVal)
            if ($totS -lt 60L) {
                "${totS}s"
            } else {
                $mins = [long][Math]::Floor($totS / 60L)
                $remS = $totS % 60L
                if ($mins -lt 60L) {
                    "{0}m {1:D2}s" -f $mins, $remS
                } else {
                    $hrs  = [long][Math]::Floor($mins / 60L)
                    $remM = $mins % 60L
                    if ($hrs -lt 24L) {
                        "{0}h {1:D2}m" -f $hrs, $remM
                    } else {
                        $days = [long][Math]::Floor($hrs / 24L)
                        $remH = $hrs % 24L
                        "{0}d {1:D2}h" -f $days, $remH
                    }
                }
            }
        }
        $durDisp = if ($isApprox) {
            "~$durBody"
        } elseif ($node.StartEstimated) {
            ">=$durBody"
        } else {
            $durBody
        }

        $startClock = if ($node.StartEstimated) {
            $unknownStartLabel
        } elseif ($node.CreateTime -gt 0L) {
            try { [DateTime]::FromFileTimeUtc($node.CreateTime).ToLocalTime().ToString($clockFmt) } catch { "N/A" }
        } else {
            "N/A"
        }
        $endClock = if ($isRun) {
            "Running"
        } elseif ($actEndFt -gt 0L) {
            $ec = try { [DateTime]::FromFileTimeUtc($actEndFt).ToLocalTime().ToString($clockFmt) } catch { "N/A" }
            if ($isApprox) { "~$ec" } else { $ec }
        } else {
            if ($isApprox) { "~N/A" } else { "N/A" }
        }

        $badgeText = if ($isRun) {
            ""
        } elseif ($isShort) {
            "<5s"
        } elseif ($exReason -eq "PidReuse") {
            "Reused"
        } elseif ($isApprox) {
            "Approx"
        } else {
            "Exited"
        }
        $badgeVis = if ($badgeText.Length -eq 0) { "Collapsed" } else { "Visible" }

        $visualDepth = if ($depth -gt 20) { 20 } else { $depth }
        $guideGeom = $null
        if ($visualDepth -gt 0 -and $hasGuideCache) {
            $guideGeom = [PSRPMTreeGuideCache]::GetGuideGeometry($visualDepth, $ancMask, $isLast, $IsCompactRows, $PixelsPerDip)
        }

        $peakPriv = $node.PeakPrivateBytes
        $peakMemFmt = if ($peakPriv -gt 0L) {
            $kb = [long][Math]::Round($peakPriv / 1024.0, 0)
            "$($kb.ToString('N0')) K"
        } else {
            "0 K"
        }
        $peakCpu = $node.PeakCPU
        $peakCpuFmt = if ($peakCpu -gt 0.0) {
            "$($peakCpu.ToString('F2'))%"
        } else {
            "0.00%"
        }

        $node.PIDDisplay           = $node.PID.ToString()
        $node.PeakCPUFormatted     = $peakCpuFmt
        $node.PeakPrivateFormatted = $peakMemFmt
        $node.RangeStartFt         = $rangeStartFt
        $node.RangeEndFt           = $rangeEndFt
        $node.StartedBeforeCap     = ($node.StartedBeforeCap -and ($effStartFt -lt $rangeStartFt))
        $node.StateLabel           = $stateLabel
        $node.BadgeText            = $badgeText
        $node.BadgeVisibility      = $badgeVis
        $node.StartClock           = $startClock
        $node.EndClock             = $endClock
        $node.DurationFormatted    = $durDisp
        $node.Level                = $depth
        $node.IndentWidth          = [double](($visualDepth + 1) * $treeStep)
        $node.TreeGuideGeometry    = $guideGeom
        $node.RowOpacity           = if ($hasSearch -and -not $directMatches.Contains($node.Key)) { 0.58 } else { 1.0 }
        $node.BarKind              = $barKind
        $node.BarOffsetWidth       = $glArr[$leftBkt]
        $node.BarDurationWidth     = $glArr[$barBkt]
        $node.BarTailWidth         = $glArr[$rightBkt]
        $node.BarToolTip           = "$($node.Name) (PID $($node.PID))`nStatus: $stateLabel`nStarted: $startClock | Ended: $endClock`nDuration: $durDisp | Peak CPU: $peakCpuFmt | Peak Private: $peakMemFmt"

        $rowsOut.Add($node)

        $kidListRef = $null
        if ($visKids.TryGetValue($node.Key, [ref]$kidListRef)) {
            $kCount = $kidListRef.Count
            $nextDepth = $depth + 1
            if ($kCount -eq 1) {
                $dfsNodeStack.Push($kidListRef[0])
                $dfsDepthStack.Push($nextDepth)
                $dfsMaskStack.Push($ancMask)
                $dfsLastStack.Push($true)
            } elseif ($kCount -gt 1) {
                $kidArr  = $kidListRef.ToArray()
                $kidKeys = [long[]]::new($kCount)
                for ($i = 0; $i -lt $kCount; $i++) {
                    $kn = $kidArr[$i]
                    $kidKeys[$i] = if ($kn.CreateTime -gt 0L) { [long]$kn.CreateTime } else { [long]$kn.EffectiveStartFt }
                }
                [Array]::Sort([Array]$kidKeys, [Array]$kidArr)
                $kIdx = 0
                while ($kIdx -lt ($kCount - 1)) {
                    $kEnd = $kIdx + 1
                    while ($kEnd -lt $kCount -and $kidKeys[$kEnd] -eq $kidKeys[$kIdx]) { $kEnd++ }
                    $kLen = $kEnd - $kIdx
                    if ($kLen -gt 1) {
                        $subItems = [Object[]]::new($kLen)
                        $subPids  = [int[]]::new($kLen)
                        for ($s = 0; $s -lt $kLen; $s++) {
                            $subItems[$s] = $kidArr[$kIdx + $s]
                            $subPids[$s]  = [int]$subItems[$s].PID
                        }
                        [Array]::Sort([Array]$subPids, [Array]$subItems)
                        for ($s = 0; $s -lt $kLen; $s++) {
                            $kidArr[$kIdx + $s] = $subItems[$s]
                        }
                    }
                    $kIdx = $kEnd
                }
                $maskWithLine = if ($depth -lt 20) { $ancMask -bor (1 -shl $depth) } else { $ancMask }
                for ($ki = $kCount - 1; $ki -ge 0; $ki--) {
                    $hasNext = ($ki -lt ($kCount - 1))
                    $childMask = if ($hasNext) { $maskWithLine } else { $ancMask }
                    $dfsNodeStack.Push($kidArr[$ki])
                    $dfsDepthStack.Push($nextDepth)
                    $dfsMaskStack.Push($childMask)
                    $dfsLastStack.Push((-not $hasNext))
                }
            }
        }
    }

    return [PSCustomObject]@{
        Rows              = $rowsOut
        RangeStartFt      = $rangeStartFt
        RangeEndFt        = $rangeEndFt
        CaptureStartFt    = $captureStartFt
        LiveEndFt         = $liveEndFt
        SameDay           = $sameDay
        TotalCount        = $totalMergedCount
        TotalRunningCount = $totalRunningCount
        TotalExitedCount  = $totalExitedCount
        DisplayedRunning  = $dispRunning
        DisplayedExited   = $dispExited
        FocusMissing      = $false
    }
}

function ConvertTo-PSRPMLifetimeExportRows {
    param([Object[]]$Rows)
    $out = [System.Collections.Generic.List[Object]]::new()
    if ($null -eq $Rows) { return $out.ToArray() }

    foreach ($r in $Rows) {
        if ($null -eq $r) { continue }
        $startUtc = ""
        if ($r.CreateTime -gt 0L) {
            try { $startUtc = [DateTime]::FromFileTimeUtc([long]$r.CreateTime).ToString("o") } catch {}
        }
        $endUtc = ""
        if (-not [bool]$r.IsRunning -and $r.ActualEndFt -gt 0L) {
            try { $endUtc = [DateTime]::FromFileTimeUtc([long]$r.ActualEndFt).ToString("o") } catch {}
        }

        $durSec = 0.0
        if ($null -ne $r.PSObject.Properties['DurationSeconds'] -and $null -ne $r.DurationSeconds) {
            $durSec = [Math]::Round([double]$r.DurationSeconds, 2)
        } elseif ($r.EffectiveStartFt -gt 0L -and $r.ActualEndFt -ge $r.EffectiveStartFt) {
            $durSec = [Math]::Round(([long]$r.ActualEndFt - [long]$r.EffectiveStartFt) / 10000000.0, 2)
        }

        $out.Add([PSCustomObject]@{
            PID                = [int]$r.PID
            ParentPID          = [int]$r.ParentPID
            Name               = [string]$r.Name
            State              = [string]$r.StateLabel
            ExitReason         = [string]$r.ExitReason
            Approximate        = [bool]$r.Approx
            ShortLived         = [bool]$r.ShortLived
            StartTimeUtc       = $startUtc
            EndTimeUtc         = $endUtc
            DurationSeconds    = $durSec
            DurationFormatted  = [string]$r.DurationFormatted
            User               = [string]$r.User
            SessionId          = [int]$r.SessionId
            Architecture       = [string]$r.Architecture
            Category           = [string]$r.Category
            PeakCPU            = [Math]::Round([double]$r.PeakCPU, 2)
            PeakPrivateBytesKB = [Math]::Round([long]$r.PeakPrivateBytes / 1024.0, 0)
            HostedServices     = [string]$r.HostedServices
            Path               = [string]$r.Path
            CommandLine        = [string]$r.CommandLine
        })
    }
    return $out.ToArray()
}
