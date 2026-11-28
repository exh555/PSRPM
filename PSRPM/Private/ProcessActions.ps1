#Requires -Version 5.1
# PSRPM Remote & Local Process & Service Control Actions
# 100% Fileless Reflection.Emit P/Invoke for Native Actions
# Best-Effort Hierarchical Tree Termination with Pinned Handles & CreationTime Validation

$script:PSRPMActionScriptBlock = {
    param(
        [string]$Action,
        [int]$TargetPid = 0,
        [string]$ExpectedName = "",
        [string]$ServiceName = "",
        [string]$Priority = "Normal",
        [string]$HandleId = "",
        [string]$DumpType = "Mini",
        [long]$ExpectedStartTime = 0L,
        [string]$ExpectedHandleType = "",
        [string]$ExpectedObjectName = ""
    )

    if (-not ('PSRPM.NativeActionsV5' -as [type])) {
        $dynAsm = [AppDomain]::CurrentDomain.DefineDynamicAssembly(
            [System.Reflection.AssemblyName]::new("PSRPMNativeActionsV5Asm"),
            [System.Reflection.Emit.AssemblyBuilderAccess]::Run
        )
        $dynMod = $dynAsm.DefineDynamicModule("PSRPMNativeActionsV5Mod")
        $tb = $dynMod.DefineType("PSRPM.NativeActionsV5", [System.Reflection.TypeAttributes]"Public,Abstract,Sealed")

        $dllImpCtor = [System.Runtime.InteropServices.DllImportAttribute].GetConstructor(@([string]))
        $fSetLast   = [System.Runtime.InteropServices.DllImportAttribute].GetField("SetLastError")
        $fCharSet   = [System.Runtime.InteropServices.DllImportAttribute].GetField("CharSet")
        $fCallConv  = [System.Runtime.InteropServices.DllImportAttribute].GetField("CallingConvention")
        $fEntryPt   = [System.Runtime.InteropServices.DllImportAttribute].GetField("EntryPoint")

        $addPInvoke = {
            param($name, $dll, $retType, [type[]]$paramTypes)
            $mb = $tb.DefineMethod(
                $name,
                [System.Reflection.MethodAttributes]"Public,Static,PinvokeImpl",
                $retType, $paramTypes
            )
            $mb.SetImplementationFlags([System.Reflection.MethodImplAttributes]::PreserveSig)
            $cab = [System.Reflection.Emit.CustomAttributeBuilder]::new(
                $dllImpCtor,
                @($dll),
                @($fSetLast, $fCharSet, $fCallConv, $fEntryPt),
                @([bool]$true, [System.Runtime.InteropServices.CharSet]::Unicode, [System.Runtime.InteropServices.CallingConvention]::Winapi, $name)
            )
            $mb.SetCustomAttribute($cab)
        }

        &$addPInvoke "OpenProcess"                "kernel32.dll" ([IntPtr]) @([uint32], [int], [int])
        &$addPInvoke "CloseHandle"                "kernel32.dll" ([int])    @([IntPtr])
        &$addPInvoke "GetCurrentProcess"          "kernel32.dll" ([IntPtr]) @()
        &$addPInvoke "DuplicateHandle"            "kernel32.dll" ([int])    @([IntPtr], [IntPtr], [IntPtr], [IntPtr].MakeByRefType(), [uint32], [int], [uint32])
        &$addPInvoke "TerminateProcess"           "kernel32.dll" ([int])    @([IntPtr], [uint32])
        &$addPInvoke "GetProcessTimes"            "kernel32.dll" ([int])    @([IntPtr], [long].MakeByRefType(), [long].MakeByRefType(), [long].MakeByRefType(), [long].MakeByRefType())
        &$addPInvoke "QueryFullProcessImageNameW" "kernel32.dll" ([int])    @([IntPtr], [uint32], [System.Text.StringBuilder], [int].MakeByRefType())
        &$addPInvoke "GetFileType"                "kernel32.dll" ([uint32]) @([IntPtr])
        &$addPInvoke "GetFinalPathNameByHandleW"  "kernel32.dll" ([uint32]) @([IntPtr], [System.Text.StringBuilder], [uint32], [uint32])
        &$addPInvoke "SetPriorityClass"           "kernel32.dll" ([int])    @([IntPtr], [uint32])
        &$addPInvoke "GetProcessAffinityMask"     "kernel32.dll" ([int])    @([IntPtr], [IntPtr].MakeByRefType(), [IntPtr].MakeByRefType())
        &$addPInvoke "SetProcessAffinityMask"     "kernel32.dll" ([int])    @([IntPtr], [IntPtr])
        &$addPInvoke "SetProcessWorkingSetSizeEx" "kernel32.dll" ([int])    @([IntPtr], [IntPtr], [IntPtr], [uint32])
        &$addPInvoke "NtSuspendProcess"           "ntdll.dll"    ([int])    @([IntPtr])
        &$addPInvoke "NtResumeProcess"            "ntdll.dll"    ([int])    @([IntPtr])
        &$addPInvoke "NtSetInformationProcess"    "ntdll.dll"    ([int])    @([IntPtr], [int], [IntPtr], [int])
        &$addPInvoke "NtQuerySystemInformation"   "ntdll.dll"    ([int])    @([int], [IntPtr], [int], [int].MakeByRefType())
        &$addPInvoke "NtQueryObject"              "ntdll.dll"    ([int])    @([IntPtr], [int], [IntPtr], [int], [int].MakeByRefType())
        &$addPInvoke "GetProcessMemoryInfo"       "psapi.dll"    ([int])    @([IntPtr], [IntPtr], [uint32])
        &$addPInvoke "MiniDumpWriteDump"          "dbghelp.dll"  ([int])    @([IntPtr], [uint32], [IntPtr], [int], [IntPtr], [IntPtr], [IntPtr])
        &$addPInvoke "GetExtendedTcpTable"        "iphlpapi.dll" ([uint32]) @([IntPtr], [uint32].MakeByRefType(), [int], [int], [int], [uint32])
        &$addPInvoke "SetTcpEntry"                "iphlpapi.dll" ([int])    @([IntPtr])
        &$addPInvoke "OpenSCManagerW"             "advapi32.dll" ([IntPtr]) @([IntPtr], [IntPtr], [uint32])
        &$addPInvoke "OpenServiceW"               "advapi32.dll" ([IntPtr]) @([IntPtr], [string], [uint32])
        &$addPInvoke "QueryServiceConfigW"        "advapi32.dll" ([int])    @([IntPtr], [IntPtr], [uint32], [uint32].MakeByRefType())
        &$addPInvoke "ChangeServiceConfigW"       "advapi32.dll" ([int])    @([IntPtr], [uint32], [uint32], [uint32], [IntPtr], [IntPtr], [IntPtr], [IntPtr], [IntPtr], [IntPtr], [IntPtr])
        &$addPInvoke "ChangeServiceConfig2W"      "advapi32.dll" ([int])    @([IntPtr], [uint32], [IntPtr])
        &$addPInvoke "CloseServiceHandle"         "advapi32.dll" ([int])    @([IntPtr])

        [void]$tb.CreateType()
    }

    $res = @{
        Success = $false
        Status  = "Failed"
        ErrorId = ""
        Action  = $Action
        PID     = $TargetPid
        Message = ""
    }

    $verifyProcessIdentity = {
        param([IntPtr]$hTarget, [int]$procId, [long]$expStart, [string]$expImgName)
        if ($expStart -gt 0L) {
            $ftC = 0L; $ftE = 0L; $ftK = 0L; $ftU = 0L
            if ([PSRPM.NativeActionsV5]::GetProcessTimes($hTarget, [ref]$ftC, [ref]$ftE, [ref]$ftK, [ref]$ftU) -eq 0) {
                $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                throw "PID $procId identity verification failed: unable to query CreationTime (Win32 Error: $err). Aborting action."
            }
            if ([Math]::Abs($ftC - $expStart) -gt 100000L) {
                throw "PID $procId reuse detected (CreationTime mismatch). Aborting action."
            }
        }
        if (-not [string]::IsNullOrWhiteSpace($expImgName)) {
            $sbImg = [System.Text.StringBuilder]::new(1024)
            $imgCap = $sbImg.Capacity
            if ([PSRPM.NativeActionsV5]::QueryFullProcessImageNameW($hTarget, 0, $sbImg, [ref]$imgCap) -eq 0) {
                $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                throw "PID $procId identity verification failed: unable to query executable image name (Win32 Error: $err). Aborting action."
            }
            $actLeaf  = [System.IO.Path]::GetFileName($sbImg.ToString())
            $baseLeaf = if ($actLeaf.EndsWith(".exe", [System.StringComparison]::OrdinalIgnoreCase)) { $actLeaf.Substring(0, $actLeaf.Length - 4) } else { $actLeaf }
            $expLeaf  = if ($expImgName.EndsWith(".exe", [System.StringComparison]::OrdinalIgnoreCase)) { $expImgName.Substring(0, $expImgName.Length - 4) } else { $expImgName }
            if (-not $baseLeaf.Equals($expLeaf, [System.StringComparison]::OrdinalIgnoreCase)) {
                throw "PID $procId reuse detected (expected '$expImgName', found '$actLeaf'). Aborting action."
            }
        }
    }

    try {
        switch ($Action) {
            "KillProcess" {
                if ($TargetPid -le 4) {
                    throw "Cannot terminate critical system process (PID $TargetPid)."
                }
                $needsIdentityCheck = ($ExpectedStartTime -gt 0L) -or (-not [string]::IsNullOrWhiteSpace($ExpectedName))
                # Open with PROCESS_QUERY_LIMITED_INFORMATION (0x1000) | PROCESS_TERMINATE (0x0001)
                $hProc = [PSRPM.NativeActionsV5]::OpenProcess(0x1001, 0, $TargetPid)
                if ($hProc -eq [IntPtr]::Zero) {
                    if ($needsIdentityCheck) {
                        $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                        throw "PID $TargetPid identity verification failed: cannot open with query+terminate access (Win32 Error: $err)."
                    }
                    # Fallback to PROCESS_TERMINATE (0x0001) only when no identity expectations were supplied
                    $hProc = [PSRPM.NativeActionsV5]::OpenProcess(0x0001, 0, $TargetPid)
                }
                if ($hProc -eq [IntPtr]::Zero) {
                    $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                    throw "Cannot open process (PID $TargetPid) for termination (Win32 Error: $err)."
                }
                try {
                    &$verifyProcessIdentity $hProc $TargetPid $ExpectedStartTime $ExpectedName
                    if ([PSRPM.NativeActionsV5]::TerminateProcess($hProc, 1) -eq 0) {
                        $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                        throw "TerminateProcess failed on PID $TargetPid (Win32 Error: $err)."
                    }
                    $res.Success = $true
                    $res.Status  = "Success"
                    $res.Message = "Terminated process '$ExpectedName' (PID: $TargetPid)."
                } finally {
                    [void][PSRPM.NativeActionsV5]::CloseHandle($hProc)
                }
            }

            "KillTree" {
                if ($TargetPid -le 4) {
                    throw "Cannot terminate process tree rooted at system process (PID $TargetPid)."
                }
                # Fast Sub-Millisecond Native Snapshot via NtQuerySystemInformation(5) (Zero WMI, < 3 ms)
                $sysBufSize = 524288 # 512 KB
                $sysBufPtr  = [IntPtr]::Zero
                $childrenByParent = @{}
                $createTimeByPid  = @{}
                $nameByPid        = @{}

                try {
                    $sysBufPtr = [System.Runtime.InteropServices.Marshal]::AllocHGlobal($sysBufSize)
                    $retLen = 0
                    $status = [PSRPM.NativeActionsV5]::NtQuerySystemInformation(5, $sysBufPtr, $sysBufSize, [ref]$retLen)
                    $reallocAttempts = 0
                    while ($status -eq -1073741820 -and $reallocAttempts -lt 6 -and $sysBufSize -lt 67108864) { # STATUS_INFO_LENGTH_MISMATCH
                        $reallocAttempts++
                        [System.Runtime.InteropServices.Marshal]::FreeHGlobal($sysBufPtr)
                        $sysBufPtr = [IntPtr]::Zero
                        $sysBufSize = [Math]::Min(67108864, [Math]::Max($sysBufSize * 2, $retLen + 65536))
                        $sysBufPtr = [System.Runtime.InteropServices.Marshal]::AllocHGlobal($sysBufSize)
                        $status = [PSRPM.NativeActionsV5]::NtQuerySystemInformation(5, $sysBufPtr, $sysBufSize, [ref]$retLen)
                    }

                    if ($status -ne 0) {
                        throw "NtQuerySystemInformation failed while enumerating process tree (NTSTATUS 0x$($status.ToString('X8')))."
                    }
                    $is64        = ([IntPtr]::Size -eq 8)
                    $offPid      = if ($is64) { 80 } else { 68 }
                    $offPpid     = if ($is64) { 88 } else { 72 }
                    $offNamePtr  = if ($is64) { 64 } else { 60 }
                    $spiSize     = if ($is64) { 256 } else { 184 }
                    $validLen    = if ($retLen -gt 0 -and $retLen -le $sysBufSize) { $retLen } else { $sysBufSize }
                    $offset      = 0

                    while (($offset + $spiSize) -le $validLen) {
                        $curPtr     = [IntPtr]::Add($sysBufPtr, $offset)
                        $nextOffset = [System.Runtime.InteropServices.Marshal]::ReadInt32($curPtr, 0)
                        if ($nextOffset -lt 0) { break }
                        $cTime      = [System.Runtime.InteropServices.Marshal]::ReadInt64($curPtr, 32)
                        $itemPid  = [System.Runtime.InteropServices.Marshal]::ReadIntPtr($curPtr, $offPid).ToInt32()
                        $itemPpid = [System.Runtime.InteropServices.Marshal]::ReadIntPtr($curPtr, $offPpid).ToInt32()

                        $pName = ""
                        $nameLen = ([int][System.Runtime.InteropServices.Marshal]::ReadInt16($curPtr, 56) -band 0xFFFF)
                        if ($nameLen -gt 0) {
                            $nameBuf = [System.Runtime.InteropServices.Marshal]::ReadIntPtr($curPtr, $offNamePtr)
                            if ($nameBuf -ne [IntPtr]::Zero) {
                                $pName = [System.Runtime.InteropServices.Marshal]::PtrToStringUni($nameBuf, [int]($nameLen / 2))
                            }
                        }

                        if ($itemPid -gt 0) {
                            $createTimeByPid[$itemPid] = $cTime
                            $nameByPid[$itemPid]       = $pName
                            if (-not $childrenByParent.ContainsKey($itemPpid)) {
                                $childrenByParent[$itemPpid] = [System.Collections.Generic.List[int]]::new()
                            }
                            $childrenByParent[$itemPpid].Add($itemPid)
                        }

                        if ($nextOffset -le 0 -or ($offset + $nextOffset) -gt $validLen) { break }
                        $offset += $nextOffset
                    }
                } finally {
                    if ($sysBufPtr -ne [IntPtr]::Zero) {
                        [System.Runtime.InteropServices.Marshal]::FreeHGlobal($sysBufPtr)
                        $sysBufPtr = [IntPtr]::Zero
                    }
                }

                if (-not $createTimeByPid.ContainsKey($TargetPid)) {
                    throw "Target PID $TargetPid is not running in current process snapshot."
                }
                if ($ExpectedStartTime -gt 0L -and $createTimeByPid[$TargetPid] -gt 0L) {
                    if ([Math]::Abs([long]$createTimeByPid[$TargetPid] - $ExpectedStartTime) -gt 100000L) {
                        throw "PID $TargetPid reuse detected (snapshot CreationTime mismatch). Aborting tree termination."
                    }
                }

                $orderedTree = [System.Collections.Generic.List[int]]::new()
                $visited     = [System.Collections.Generic.HashSet[int]]::new()

                $collectDescendants = {
                    param([int]$currPid)
                    if (-not $visited.Add($currPid)) { return }
                    $orderedTree.Add($currPid)
                    if ($childrenByParent.ContainsKey($currPid)) {
                        $parentCreate = if ($createTimeByPid.ContainsKey($currPid)) { $createTimeByPid[$currPid] } else { 0L }
                        foreach ($childPid in $childrenByParent[$currPid]) {
                            if ($childPid -eq $currPid) { continue }
                            $childCreate = if ($createTimeByPid.ContainsKey($childPid)) { $createTimeByPid[$childPid] } else { 0L }
                            # Validation: Child creation must be >= parent creation
                            if ($parentCreate -eq 0L -or $childCreate -eq 0L -or $childCreate -ge $parentCreate) {
                                & $collectDescendants $childPid
                            }
                        }
                    }
                }

                & $collectDescendants $TargetPid

                # Open & Pin handles for all processes in the tree (always keep PROCESS_QUERY_LIMITED_INFORMATION 0x1000)
                $openHandles = @{}
                $failedPids  = [System.Collections.Generic.List[int]]::new()

                try {
                    foreach ($pIdVal in $orderedTree) {
                        if ($pIdVal -le 4) { continue }
                        # Open with PROCESS_SUSPEND_RESUME (0x0800) | PROCESS_QUERY_LIMITED_INFORMATION (0x1000) | PROCESS_TERMINATE (0x0001)
                        $h = [PSRPM.NativeActionsV5]::OpenProcess(0x1801, 0, $pIdVal)
                        if ($h -eq [IntPtr]::Zero) {
                            # Fallback without suspend, keeping query + terminate rights
                            $h = [PSRPM.NativeActionsV5]::OpenProcess(0x1001, 0, $pIdVal)
                        }
                        if ($h -ne [IntPtr]::Zero) {
                            $expTimeForPid = if ($pIdVal -eq $TargetPid -and $ExpectedStartTime -gt 0L) {
                                $ExpectedStartTime
                            } elseif ($createTimeByPid.ContainsKey($pIdVal)) {
                                [long]$createTimeByPid[$pIdVal]
                            } else {
                                0L
                            }
                            $expNameForPid = if ($pIdVal -eq $TargetPid -and $ExpectedName) {
                                $ExpectedName
                            } elseif ($nameByPid.ContainsKey($pIdVal)) {
                                [string]$nameByPid[$pIdVal]
                            } else {
                                ""
                            }
                            $verified = $false
                            try {
                                &$verifyProcessIdentity $h $pIdVal $expTimeForPid $expNameForPid
                                $verified = $true
                            } catch {
                                $verified = $false
                                if ($pIdVal -eq $TargetPid) {
                                    [void][PSRPM.NativeActionsV5]::CloseHandle($h)
                                    $h = [IntPtr]::Zero
                                    throw
                                }
                            }
                            if ($verified) {
                                $openHandles[$pIdVal] = $h
                            } else {
                                if ($h -ne [IntPtr]::Zero) {
                                    [void][PSRPM.NativeActionsV5]::CloseHandle($h)
                                    $h = [IntPtr]::Zero
                                }
                                $failedPids.Add($pIdVal)
                            }
                        } else {
                            if ($pIdVal -eq $TargetPid) {
                                $errRoot = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                                throw "Cannot terminate process tree: unable to open root PID $TargetPid (Win32 Error: $errRoot)."
                            }
                            $failedPids.Add($pIdVal)
                        }
                    }

                    $selfPid = [int]$PID
                    $treeContainsSelf = $orderedTree.Contains($selfPid)

                    # Phase 1: Top-Down Suspend (skip when tree contains host $PID to avoid self-deadlock before termination)
                    if (-not $treeContainsSelf) {
                        foreach ($pIdVal in $orderedTree) {
                            if ($openHandles.ContainsKey($pIdVal)) {
                                [void][PSRPM.NativeActionsV5]::NtSuspendProcess($openHandles[$pIdVal])
                            }
                        }
                    }

                    # Phase 2: Bottom-Up Termination (Leaves first, root last; defer host $PID until last)
                    $killedCount = 0
                    $deferSelfKill = $false
                    for ($i = $orderedTree.Count - 1; $i -ge 0; $i--) {
                        $killId = $orderedTree[$i]
                        if ($killId -eq $selfPid) {
                            if ($openHandles.ContainsKey($killId)) {
                                $deferSelfKill = $true
                            }
                            continue
                        }
                        if ($openHandles.ContainsKey($killId)) {
                            $ok = [PSRPM.NativeActionsV5]::TerminateProcess($openHandles[$killId], 1)
                            if ($ok -ne 0) {
                                $killedCount++
                            } else {
                                $failedPids.Add($killId)
                            }
                        }
                    }

                    if ($deferSelfKill -and $openHandles.ContainsKey($selfPid)) {
                        $hSelf = $openHandles[$selfPid]
                        [void]$openHandles.Remove($selfPid)
                        foreach ($hOther in $openHandles.Values) {
                            try { [void][PSRPM.NativeActionsV5]::NtResumeProcess($hOther) } catch {}
                            try { [void][PSRPM.NativeActionsV5]::CloseHandle($hOther) } catch {}
                        }
                        $openHandles.Clear()
                        $okSelf = [PSRPM.NativeActionsV5]::TerminateProcess($hSelf, 1)
                        try { [void][PSRPM.NativeActionsV5]::CloseHandle($hSelf) } catch {}
                        if ($okSelf -ne 0) {
                            $killedCount++
                        } else {
                            $failedPids.Add($selfPid)
                        }
                    }

                    $script:LastSvcRefresh = [DateTime]::MinValue
                    try { [AppDomain]::CurrentDomain.SetData("PSRPM_ForceSvcRefresh", $true) } catch {}
                    $res.Success         = ($killedCount -gt 0)
                    $res.Status          = if ($failedPids.Count -eq 0) { "Success" } elseif ($killedCount -gt 0) { "PartialSuccess" } else { "Failed" }
                    $res.TotalTargets    = $orderedTree.Count
                    $res.SuccessfulCount = $killedCount
                    $res.FailedCount     = $failedPids.Count
                    $res.Message         = "Terminated process tree rooted at PID $TargetPid ($killedCount of $($orderedTree.Count) processes terminated)."
                } finally {
                    # Phase 3: Guaranteed Cleanup & Resumption (Resume any survivors, close all pinned handles)
                    foreach ($h in $openHandles.Values) {
                        try { [void][PSRPM.NativeActionsV5]::NtResumeProcess($h) } catch {}
                        try { [void][PSRPM.NativeActionsV5]::CloseHandle($h) } catch {}
                    }
                }
            }

            "SuspendProcess" {
                if ($TargetPid -le 4) {
                    throw "Cannot suspend critical system process (PID $TargetPid)."
                }
                if ($TargetPid -eq [int]$PID) {
                    throw "Cannot suspend PSRPM's own host process (PID $TargetPid)."
                }
                # PROCESS_SUSPEND_RESUME (0x0800) | PROCESS_QUERY_LIMITED_INFORMATION (0x1000)
                $hProc = [PSRPM.NativeActionsV5]::OpenProcess(0x1800, 0, $TargetPid)
                if ($hProc -eq [IntPtr]::Zero) {
                    $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                    throw "Access denied opening PID $TargetPid for PROCESS_SUSPEND_RESUME | QUERY (Win32 Error: $err)."
                }
                try {
                    &$verifyProcessIdentity $hProc $TargetPid $ExpectedStartTime $ExpectedName
                    $ntStatus = [PSRPM.NativeActionsV5]::NtSuspendProcess($hProc)
                    if ($ntStatus -ne 0) {
                        throw "NtSuspendProcess failed with NTSTATUS 0x$($ntStatus.ToString('X8'))."
                    }
                } finally {
                    [void][PSRPM.NativeActionsV5]::CloseHandle($hProc)
                }
                if ($script:LastDynState -and $script:ActivePidToKey -and $script:ActivePidToKey.ContainsKey($TargetPid)) {
                    $script:LastDynState.Remove($script:ActivePidToKey[$TargetPid])
                }
                $res.Success = $true
                $res.Status  = "Success"
                $res.Message = "Suspended process '$ExpectedName' (PID: $TargetPid)."
            }

            "ResumeProcess" {
                if ($TargetPid -le 4) {
                    throw "Cannot resume critical system process (PID $TargetPid)."
                }
                # PROCESS_SUSPEND_RESUME (0x0800) | PROCESS_QUERY_LIMITED_INFORMATION (0x1000)
                $hProc = [PSRPM.NativeActionsV5]::OpenProcess(0x1800, 0, $TargetPid)
                if ($hProc -eq [IntPtr]::Zero) {
                    $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                    throw "Access denied opening PID $TargetPid for PROCESS_SUSPEND_RESUME | QUERY (Win32 Error: $err)."
                }
                try {
                    &$verifyProcessIdentity $hProc $TargetPid $ExpectedStartTime $ExpectedName
                    $ntStatus = [PSRPM.NativeActionsV5]::NtResumeProcess($hProc)
                    if ($ntStatus -ne 0) {
                        throw "NtResumeProcess failed with NTSTATUS 0x$($ntStatus.ToString('X8'))."
                    }
                } finally {
                    [void][PSRPM.NativeActionsV5]::CloseHandle($hProc)
                }
                if ($script:LastDynState -and $script:ActivePidToKey -and $script:ActivePidToKey.ContainsKey($TargetPid)) {
                    $script:LastDynState.Remove($script:ActivePidToKey[$TargetPid])
                }
                $res.Success = $true
                $res.Status  = "Success"
                $res.Message = "Resumed process '$ExpectedName' (PID: $TargetPid)."
            }

            "CloseHandle" {
                if ($TargetPid -le 4) {
                    throw "Cannot close handle on protected System process (PID $TargetPid)."
                }
                if ([string]::IsNullOrWhiteSpace($HandleId)) {
                    throw "HandleId is required to close handle."
                }
                $hValLong = 0L
                if ($HandleId.StartsWith("0x", [System.StringComparison]::OrdinalIgnoreCase)) {
                    $hValLong = [Convert]::ToInt64($HandleId.Substring(2), 16)
                } else {
                    $hValLong = [long]$HandleId
                }
                $targetHandle = [IntPtr]$hValLong

                # Open target process with PROCESS_QUERY_LIMITED_INFORMATION (0x1000) | PROCESS_DUP_HANDLE (0x0040)
                $hProc = [PSRPM.NativeActionsV5]::OpenProcess(0x1040, 0, $TargetPid)
                if ($hProc -eq [IntPtr]::Zero) {
                    $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                    throw "Failed to open target process (PID $TargetPid) with PROCESS_DUP_HANDLE | QUERY (Win32 Error: $err)."
                }

                try {
                    &$verifyProcessIdentity $hProc $TargetPid $ExpectedStartTime $ExpectedName

                    # Dual-Phase Verification: Probe handle validity & object identity first with DUPLICATE_SAME_ACCESS (0x02)
                    $dupProbe = [IntPtr]::Zero
                    $objBuf   = [IntPtr]::Zero
                    $hCurrentProc = [PSRPM.NativeActionsV5]::GetCurrentProcess()
                    try {
                        $probeRet = [PSRPM.NativeActionsV5]::DuplicateHandle($hProc, $targetHandle, $hCurrentProc, [ref]$dupProbe, 0, 0, 2)
                        if ($probeRet -eq 0) {
                            $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                            throw "Handle verification failed: Handle $HandleId in process (PID: $TargetPid) is invalid or already closed (Win32 Error: $err)."
                        }

                        if (-not [string]::IsNullOrWhiteSpace($ExpectedHandleType) -or -not [string]::IsNullOrWhiteSpace($ExpectedObjectName)) {
                            $ptrSzH = [IntPtr]::Size
                            $objBuf = [System.Runtime.InteropServices.Marshal]::AllocHGlobal(4096)
                            $oRet   = 0
                            $actualType = ""
                            if ([PSRPM.NativeActionsV5]::NtQueryObject($dupProbe, 2, $objBuf, 4096, [ref]$oRet) -eq 0) {
                                $tLen = ([int][System.Runtime.InteropServices.Marshal]::ReadInt16($objBuf, 0) -band 0xFFFF)
                                $tPtr = [System.Runtime.InteropServices.Marshal]::ReadIntPtr($objBuf, $ptrSzH)
                                if ($tLen -gt 0 -and $tPtr -ne [IntPtr]::Zero) {
                                    $actualType = [System.Runtime.InteropServices.Marshal]::PtrToStringUni($tPtr, [int]($tLen / 2))
                                }
                            }
                            if (-not [string]::IsNullOrWhiteSpace($ExpectedHandleType) -and -not $actualType.Equals($ExpectedHandleType, [System.StringComparison]::OrdinalIgnoreCase)) {
                                throw "Handle $HandleId slot reuse detected (expected type '$ExpectedHandleType', found '$actualType'). Aborting CloseHandle."
                            }
                            if (-not [string]::IsNullOrWhiteSpace($ExpectedObjectName)) {
                                $actualName = ""
                                if ($actualType -eq "File") {
                                    $ftProbe = [PSRPM.NativeActionsV5]::GetFileType($dupProbe)
                                    if ($ftProbe -eq 1) {
                                        $sbFP = [System.Text.StringBuilder]::new(1024)
                                        $fpLen = [PSRPM.NativeActionsV5]::GetFinalPathNameByHandleW($dupProbe, $sbFP, [uint32]1024, [uint32]0)
                                        if ($fpLen -gt 0) {
                                            $actualName = $sbFP.ToString() -replace '^\\\\\?\\UNC\\', '\\' -replace '^\\\\\?\\', ''
                                        }
                                    }
                                } else {
                                    $oRet2 = 0
                                    if ([PSRPM.NativeActionsV5]::NtQueryObject($dupProbe, 1, $objBuf, 4096, [ref]$oRet2) -eq 0) {
                                        $nLen = ([int][System.Runtime.InteropServices.Marshal]::ReadInt16($objBuf, 0) -band 0xFFFF)
                                        $nPtr = [System.Runtime.InteropServices.Marshal]::ReadIntPtr($objBuf, $ptrSzH)
                                        if ($nLen -gt 0 -and $nPtr -ne [IntPtr]::Zero) {
                                            $actualName = [System.Runtime.InteropServices.Marshal]::PtrToStringUni($nPtr, [int]($nLen / 2))
                                        }
                                    }
                                }
                                $normExp = $ExpectedObjectName.Trim().Replace('/', '\')
                                $normAct = $actualName.Trim().Replace('/', '\')
                                if (-not $normAct.Equals($normExp, [System.StringComparison]::OrdinalIgnoreCase)) {
                                    throw "Handle $HandleId slot reuse detected (expected object '$ExpectedObjectName', found '$actualName'). Aborting CloseHandle."
                                }
                            }
                        }
                    } finally {
                        if ($objBuf -ne [IntPtr]::Zero) {
                            [System.Runtime.InteropServices.Marshal]::FreeHGlobal($objBuf)
                            $objBuf = [IntPtr]::Zero
                        }
                        if ($dupProbe -ne [IntPtr]::Zero) {
                            [void][PSRPM.NativeActionsV5]::CloseHandle($dupProbe)
                            $dupProbe = [IntPtr]::Zero
                        }
                    }

                    # Execution Phase: Close source handle via DUPLICATE_CLOSE_SOURCE (0x01)
                    $dup = [IntPtr]::Zero
                    $ret = [PSRPM.NativeActionsV5]::DuplicateHandle($hProc, $targetHandle, [IntPtr]::Zero, [ref]$dup, 0, 0, 1)
                    if ($ret -eq 0) {
                        $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                        throw "DuplicateHandle(DUPLICATE_CLOSE_SOURCE) failed with Win32 error code: $err."
                    }
                    $res.Success = $true
                    $res.Status  = "Success"
                    $res.Message = "Closed handle $HandleId in process (PID: $TargetPid)."
                } finally {
                    [void][PSRPM.NativeActionsV5]::CloseHandle($hProc)
                }
            }

            "CreateDump" {
                if ($TargetPid -le 4) {
                    throw "Cannot generate memory dump for System process (PID $TargetPid)."
                }

                # Open process first with PROCESS_QUERY_INFORMATION (0x0400) | PROCESS_VM_READ (0x0010) and verify identity
                $hProc = [PSRPM.NativeActionsV5]::OpenProcess(0x0410, 0, $TargetPid)
                if ($hProc -eq [IntPtr]::Zero) {
                    $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                    throw "Failed to open process (PID $TargetPid) for memory dump (Win32 error: $err)."
                }

                $dumpCreated = $false
                $dumpFilePath = ""
                try {
                    &$verifyProcessIdentity $hProc $TargetPid $ExpectedStartTime $ExpectedName

                    $pName = $ExpectedName
                    if ([string]::IsNullOrWhiteSpace($pName)) {
                        $sbDumpImg = [System.Text.StringBuilder]::new(1024)
                        $dumpImgCap = $sbDumpImg.Capacity
                        if ([PSRPM.NativeActionsV5]::QueryFullProcessImageNameW($hProc, 0, $sbDumpImg, [ref]$dumpImgCap) -ne 0) {
                            $pName = [System.IO.Path]::GetFileNameWithoutExtension($sbDumpImg.ToString())
                        }
                    }
                    if ([string]::IsNullOrWhiteSpace($pName)) { $pName = "PID_$TargetPid" }
                    if ($pName.EndsWith(".exe", [System.StringComparison]::OrdinalIgnoreCase)) {
                        $pName = $pName.Substring(0, $pName.Length - 4)
                    }

                    $wsBytes = 0L
                    $is64Pmc = ([IntPtr]::Size -eq 8)
                    $pmcSize = if ($is64Pmc) { 72 } else { 40 }
                    $pmcPtr  = [System.Runtime.InteropServices.Marshal]::AllocHGlobal($pmcSize)
                    try {
                        for ($zi = 0; $zi -lt $pmcSize; $zi += 4) { [System.Runtime.InteropServices.Marshal]::WriteInt32($pmcPtr, $zi, 0) }
                        [System.Runtime.InteropServices.Marshal]::WriteInt32($pmcPtr, 0, $pmcSize)
                        if ([PSRPM.NativeActionsV5]::GetProcessMemoryInfo($hProc, $pmcPtr, [uint32]$pmcSize) -ne 0) {
                            $wsBytes = if ($is64Pmc) {
                                [System.Runtime.InteropServices.Marshal]::ReadInt64($pmcPtr, 16)
                            } else {
                                ([long][System.Runtime.InteropServices.Marshal]::ReadInt32($pmcPtr, 12) -band 0xFFFFFFFFL)
                            }
                        }
                    } finally {
                        [System.Runtime.InteropServices.Marshal]::FreeHGlobal($pmcPtr)
                        $pmcPtr = [IntPtr]::Zero
                    }

                    $curIdent = [System.Security.Principal.WindowsIdentity]::GetCurrent()
                    try {
                        $curUserSid = $curIdent.User
                        $isAdmin = [System.Security.Principal.WindowsPrincipal]::new($curIdent).IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
                    } finally {
                        if ($curIdent) { $curIdent.Dispose() }
                    }

                    # Stage dumps in a privilege-scoped private directory (never shared C:\temp)
                    $tempDir = if ($isAdmin) {
                        [System.IO.Path]::Combine($env:SystemRoot, "Temp", "PSRPM_Dumps")
                    } else {
                        [System.IO.Path]::Combine($env:LOCALAPPDATA, "PSRPM", "Dumps")
                    }

                    $adminSid  = [System.Security.Principal.SecurityIdentifier]::new("S-1-5-32-544")
                    $systemSid = [System.Security.Principal.SecurityIdentifier]::new("S-1-5-18")

                    $dirAcl = [System.Security.AccessControl.DirectorySecurity]::new()
                    $dirAcl.SetOwner($curUserSid)
                    $dirAcl.SetAccessRuleProtection($true, $false)
                    $dirAcl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new($adminSid,  "FullControl", "ContainerInherit,ObjectInherit", "None", "Allow"))
                    $dirAcl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new($systemSid, "FullControl", "ContainerInherit,ObjectInherit", "None", "Allow"))
                    $dirAcl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new($curUserSid,"FullControl", "ContainerInherit,ObjectInherit", "None", "Allow"))

                    if (-not [System.IO.Directory]::Exists($tempDir)) {
                        $parentDir = [System.IO.Path]::GetDirectoryName($tempDir)
                        if ($parentDir -and -not [System.IO.Directory]::Exists($parentDir)) {
                            [void][System.IO.Directory]::CreateDirectory($parentDir)
                        }
                        [void][System.IO.Directory]::CreateDirectory($tempDir, $dirAcl)
                    }

                    # Reject junctions / symlinks and untrusted owners on the dump staging directory
                    if (([System.IO.File]::GetAttributes($tempDir) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                        throw "Cannot generate memory dump: directory '$tempDir' is a reparse point."
                    }
                    $ownerSid = [System.IO.Directory]::GetAccessControl($tempDir).GetOwner([System.Security.Principal.SecurityIdentifier])
                    if ($ownerSid.Value -notin @($adminSid.Value, $systemSid.Value, $curUserSid.Value)) {
                        throw "Cannot generate memory dump: untrusted owner ($($ownerSid.Value)) on '$tempDir'."
                    }

                    # Pre-flight disk space check on drive
                    $driveRoot = [System.IO.Path]::GetPathRoot($tempDir)
                    if (-not $driveRoot) { $driveRoot = "C:\" }
                    $di = [System.IO.DriveInfo]::new($driveRoot)
                    $freeBytes = $di.AvailableFreeSpace
                    $neededBytes = if ($DumpType -eq "Full") { $wsBytes + 524288000L } else { 104857600L }
                    if ($freeBytes -lt $neededBytes) {
                        throw "Insufficient disk space on $driveRoot (Available: $([Math]::Round($freeBytes/1MB,1)) MB, Required: $([Math]::Round($neededBytes/1MB,1)) MB)."
                    }

                    $ts = (Get-Date).ToString("yyyyMMdd_HHmmss")
                    $randTag = [guid]::NewGuid().ToString("N").Substring(0, 8)
                    $cleanPName = (($pName -replace '[^A-Za-z0-9_\-\.]', '_') -replace '\.{2,}', '_')
                    if ([string]::IsNullOrWhiteSpace($cleanPName)) { $cleanPName = "PID_$TargetPid" }
                    $dumpFileName = "PSRPM_Dump_${cleanPName}_PID${TargetPid}_${DumpType}_${ts}_${randTag}.dmp"
                    $dumpFilePath = [System.IO.Path]::Combine($tempDir, $dumpFileName)

                    # MiniDumpNormal = 0x00000000; MiniDumpWithFullMemory = 0x00000002
                    $dumpTypeFlags = if ($DumpType -eq "Full") { 2 } else { 0 }
                    # Build non-inherited ACL with explicit Owner protecting process dump (SYSTEM + Administrators + Current User only)
                    $acl = [System.Security.AccessControl.FileSecurity]::new()
                    $acl.SetOwner($curUserSid)
                    $acl.SetAccessRuleProtection($true, $false)
                    $acl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new($adminSid,   "FullControl", "Allow"))
                    $acl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new($systemSid,  "FullControl", "Allow"))
                    $acl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new($curUserSid, "FullControl", "Allow"))

                    $sw = [System.Diagnostics.Stopwatch]::StartNew()
                    # FileMode.CreateNew fails if file pre-exists (prevents pre-creation ownership & overwrite attacks)
                    $fs = [System.IO.FileStream]::new(
                        $dumpFilePath,
                        [System.IO.FileMode]::CreateNew,
                        [System.Security.AccessControl.FileSystemRights]::FullControl,
                        [System.IO.FileShare]::None,
                        65536,
                        [System.IO.FileOptions]::None,
                        $acl
                    )
                    try {
                        $hFile = $fs.SafeFileHandle.DangerousGetHandle()
                        $ok = [PSRPM.NativeActionsV5]::MiniDumpWriteDump($hProc, [uint32]$TargetPid, $hFile, $dumpTypeFlags, [IntPtr]::Zero, [IntPtr]::Zero, [IntPtr]::Zero)
                        if ($ok -eq 0) {
                            $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                            throw "MiniDumpWriteDump failed (Win32 error: $err)."
                        }
                        $dumpCreated = $true
                    } finally {
                        $fs.Close()
                        if (-not $dumpCreated -and $dumpFilePath -and [System.IO.File]::Exists($dumpFilePath)) {
                            try { [System.IO.File]::Delete($dumpFilePath) } catch {}
                        }
                    }
                    $sw.Stop()

                    $fi = [System.IO.FileInfo]::new($dumpFilePath)
                    $fileSizeMB = [Math]::Round($fi.Length / 1MB, 2)
                    $res.Success       = $true
                    $res.Status        = "Success"
                    $res.Message       = "Created $DumpType Dump for '$pName' (PID: $TargetPid) at '$dumpFilePath' ($fileSizeMB MB in $($sw.ElapsedMilliseconds) ms)."
                    $res.DumpPath      = $dumpFilePath
                    $res.FileSizeBytes = $fi.Length
                    $res.ElapsedMs     = $sw.ElapsedMilliseconds
                } finally {
                    [void][PSRPM.NativeActionsV5]::CloseHandle($hProc)
                }
            }

            "SetPriority" {
                if ($TargetPid -le 4) {
                    throw "Cannot change priority of critical system process (PID $TargetPid)."
                }
                $prioFlagMap = @{
                    Idle        = [uint32]0x00000040
                    BelowNormal = [uint32]0x00004000
                    Normal      = [uint32]0x00000020
                    AboveNormal = [uint32]0x00008000
                    High        = [uint32]0x00000080
                }
                if (-not $prioFlagMap.ContainsKey($Priority)) {
                    throw "Refused priority '$Priority': allowed values are Idle, BelowNormal, Normal, AboveNormal, High."
                }
                # PROCESS_QUERY_LIMITED_INFORMATION (0x1000) | PROCESS_SET_INFORMATION (0x0200)
                $hId = [PSRPM.NativeActionsV5]::OpenProcess(0x1200, 0, $TargetPid)
                if ($hId -eq [IntPtr]::Zero) {
                    $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                    throw "PID $TargetPid identity verification failed opening process for priority change (Win32 Error: $err)."
                }
                try {
                    &$verifyProcessIdentity $hId $TargetPid $ExpectedStartTime $ExpectedName
                    if ([PSRPM.NativeActionsV5]::SetPriorityClass($hId, $prioFlagMap[$Priority]) -eq 0) {
                        $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                        throw "SetPriorityClass failed on PID $TargetPid (Win32 Error: $err)."
                    }
                } finally {
                    [void][PSRPM.NativeActionsV5]::CloseHandle($hId)
                }
                $res.Success = $true
                $res.Status  = "Success"
                $res.Message = "Set priority of '$ExpectedName' (PID: $TargetPid) to $Priority."
            }

            "ControlService" {
                # ExpectedName holds the service operation: Start, Stop, or Restart
                $op = $ExpectedName
                if ($op -notin @("Start", "Stop", "Restart")) {
                    throw "Unknown service operation '$op'."
                }
                if ([string]::IsNullOrWhiteSpace($ServiceName) -or $ServiceName.IndexOfAny([char[]]@('*', '?', '[', ']')) -ge 0) {
                    throw "Refused service operation: wildcard or invalid service name '$ServiceName'."
                }

                Add-Type -AssemblyName System.ServiceProcess -ErrorAction SilentlyContinue
                $sc = [System.ServiceProcess.ServiceController]::new($ServiceName)
                try {
                    $sc.Refresh()
                    $timeout = [TimeSpan]::FromSeconds(30)
                    $swSvcOp = [System.Diagnostics.Stopwatch]::StartNew()
                    if ($op -eq "Start") {
                        if ($sc.Status -ne [System.ServiceProcess.ServiceControllerStatus]::Running) {
                            $sc.Start()
                            $sc.WaitForStatus([System.ServiceProcess.ServiceControllerStatus]::Running, $timeout)
                        }
                    } elseif ($op -eq "Stop") {
                        if ($sc.Status -ne [System.ServiceProcess.ServiceControllerStatus]::Stopped) {
                            $sc.Stop()
                            $sc.WaitForStatus([System.ServiceProcess.ServiceControllerStatus]::Stopped, $timeout)
                        }
                    } elseif ($op -eq "Restart") {
                        if ($sc.Status -ne [System.ServiceProcess.ServiceControllerStatus]::Stopped) {
                            $sc.Stop()
                            $sc.WaitForStatus([System.ServiceProcess.ServiceControllerStatus]::Stopped, $timeout)
                        }
                        $remSec = [Math]::Max(5.0, 30.0 - $swSvcOp.Elapsed.TotalSeconds)
                        $sc.Start()
                        $sc.WaitForStatus([System.ServiceProcess.ServiceControllerStatus]::Running, [TimeSpan]::FromSeconds($remSec))
                    }
                } finally {
                    $sc.Dispose()
                }

                $script:LastSvcRefresh = [DateTime]::MinValue
                try { [AppDomain]::CurrentDomain.SetData("PSRPM_ForceSvcRefresh", $true) } catch {}
                $res.Success = $true
                $res.Status  = "Success"
                $res.Message = "Service '$ServiceName' action '$op' completed successfully."
            }

            "CloseTcpConnection" {
                if ($TargetPid -le 4) {
                    throw "Cannot close TCP connection owned by critical system process (PID $TargetPid); connection could not be closed."
                }
                if ([string]::IsNullOrWhiteSpace($HandleId)) {
                    throw "HandleId is required to close a TCP connection (expected 'LocalIP|LocalPort|RemoteIP|RemotePort')."
                }
                $epParts = $HandleId.Split('|')
                if ($epParts.Count -ne 4) {
                    throw "Invalid TCP endpoint specification '$HandleId'."
                }
                $locIpObj = $null
                $remIpObj = $null
                if (-not [System.Net.IPAddress]::TryParse($epParts[0], [ref]$locIpObj) -or
                    -not [System.Net.IPAddress]::TryParse($epParts[2], [ref]$remIpObj)) {
                    throw "Invalid IPv4 address in endpoint '$HandleId'."
                }
                if ($locIpObj.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork -or
                    $remIpObj.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) {
                    throw "Windows SetTcpEntry API supports closing IPv4 TCP connections only."
                }
                $locPort = 0
                $remPort = 0
                if (-not [int]::TryParse($epParts[1], [ref]$locPort) -or
                    -not [int]::TryParse($epParts[3], [ref]$remPort) -or
                    $locPort -lt 1 -or $locPort -gt 65535 -or $remPort -lt 0 -or $remPort -gt 65535) {
                    throw "Invalid TCP port range in endpoint '$HandleId'."
                }

                # Verify owning process still matches ExpectedName and ExpectedStartTime
                $hOwnerProc = [PSRPM.NativeActionsV5]::OpenProcess(0x1000, 0, $TargetPid)
                if ($hOwnerProc -eq [IntPtr]::Zero) {
                    $errOpen = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                    throw "PID $TargetPid identity verification failed: cannot open owning process (Win32 Error: $errOpen); connection could not be closed."
                }
                try {
                    &$verifyProcessIdentity $hOwnerProc $TargetPid $ExpectedStartTime $ExpectedName
                } finally {
                    [void][PSRPM.NativeActionsV5]::CloseHandle($hOwnerProc)
                }

                $locBytes = $locIpObj.GetAddressBytes()
                $remBytes = $remIpObj.GetAddressBytes()
                $locAddrInt = [BitConverter]::ToInt32($locBytes, 0)
                $remAddrInt = [BitConverter]::ToInt32($remBytes, 0)
                $locPortNet = (($locPort -band 0xFF) -shl 8) -bor (($locPort -shr 8) -band 0xFF)
                $remPortNet = (($remPort -band 0xFF) -shl 8) -bor (($remPort -shr 8) -band 0xFF)

                # Enumerate TCP_TABLE_OWNER_PID_ALL (5) for AF_INET (2) to verify tuple existence and TargetPid ownership
                $tblSize = [uint32]65536
                $tblPtr  = [IntPtr]::Zero
                $matchedOwnerPid = -1
                try {
                    $tblPtr = [System.Runtime.InteropServices.Marshal]::AllocHGlobal([int]$tblSize)
                    $tblRet = [PSRPM.NativeActionsV5]::GetExtendedTcpTable($tblPtr, [ref]$tblSize, 0, 2, 5, 0)
                    $tblTry = 0
                    while ($tblRet -eq 122 -and $tblTry -lt 4 -and $tblSize -le 16777216) {
                        $tblTry++
                        [System.Runtime.InteropServices.Marshal]::FreeHGlobal($tblPtr)
                        $tblPtr = [IntPtr]::Zero
                        $tblPtr = [System.Runtime.InteropServices.Marshal]::AllocHGlobal([int]$tblSize)
                        $tblRet = [PSRPM.NativeActionsV5]::GetExtendedTcpTable($tblPtr, [ref]$tblSize, 0, 2, 5, 0)
                    }
                    if ($tblRet -ne 0) {
                        throw "GetExtendedTcpTable failed while verifying TCP connection ownership (Win32 error $tblRet); connection could not be closed."
                    }
                    $numRows = ([long][System.Runtime.InteropServices.Marshal]::ReadInt32($tblPtr, 0) -band 0xFFFFFFFFL)
                    for ($ri = 0L; $ri -lt $numRows; $ri++) {
                        $rOff = 4 + ([int]$ri * 24)
                        if (($rOff + 24) -gt [int]$tblSize) { break }
                        $rLocAddr = [System.Runtime.InteropServices.Marshal]::ReadInt32($tblPtr, $rOff + 4)
                        $rLocPort = ([System.Runtime.InteropServices.Marshal]::ReadInt32($tblPtr, $rOff + 8) -band 0xFFFF)
                        $rRemAddr = [System.Runtime.InteropServices.Marshal]::ReadInt32($tblPtr, $rOff + 12)
                        $rRemPort = ([System.Runtime.InteropServices.Marshal]::ReadInt32($tblPtr, $rOff + 16) -band 0xFFFF)
                        if ($rLocAddr -eq $locAddrInt -and $rLocPort -eq $locPortNet -and $rRemAddr -eq $remAddrInt -and $rRemPort -eq $remPortNet) {
                            $matchedOwnerPid = [int](([long][System.Runtime.InteropServices.Marshal]::ReadInt32($tblPtr, $rOff + 20) -band 0xFFFFFFFFL))
                            break
                        }
                    }
                } finally {
                    if ($tblPtr -ne [IntPtr]::Zero) {
                        [System.Runtime.InteropServices.Marshal]::FreeHGlobal($tblPtr)
                        $tblPtr = [IntPtr]::Zero
                    }
                }

                if ($matchedOwnerPid -lt 0) {
                    throw "TCP connection $($epParts[0]):$locPort -> $($epParts[2]):$remPort could not be closed or no longer exists in active IPv4 table."
                }
                if ($matchedOwnerPid -ne $TargetPid) {
                    throw "Refused closing TCP connection $($epParts[0]):$locPort -> $($epParts[2]):${remPort}: ownership mismatch (expected PID $TargetPid, actual PID $matchedOwnerPid); could not be closed."
                }

                $rowPtr = [System.Runtime.InteropServices.Marshal]::AllocHGlobal(20)
                try {
                    # MIB_TCPROW: +0 dwState (12 = MIB_TCP_STATE_DELETE_TCB), +4 dwLocalAddr, +8 dwLocalPort, +12 dwRemoteAddr, +16 dwRemotePort
                    [System.Runtime.InteropServices.Marshal]::WriteInt32($rowPtr, 0, 12)
                    [System.Runtime.InteropServices.Marshal]::Copy($locBytes, 0, [IntPtr]($rowPtr.ToInt64() + 4), 4)
                    [System.Runtime.InteropServices.Marshal]::WriteInt32($rowPtr, 8, $locPortNet)
                    [System.Runtime.InteropServices.Marshal]::Copy($remBytes, 0, [IntPtr]($rowPtr.ToInt64() + 12), 4)
                    [System.Runtime.InteropServices.Marshal]::WriteInt32($rowPtr, 16, $remPortNet)

                    $setRet = [PSRPM.NativeActionsV5]::SetTcpEntry($rowPtr)
                    if ($setRet -ne 0) {
                        if ($setRet -eq 5 -or $setRet -eq 740) {
                            throw "Access denied closing TCP connection $($epParts[0]):$locPort -> $($epParts[2]):$remPort (Administrator privileges required; Win32 error $setRet)."
                        }
                        if ($setRet -eq 317 -or $setRet -eq 87 -or $setRet -eq 1168) {
                            throw "TCP connection $($epParts[0]):$locPort -> $($epParts[2]):$remPort could not be closed or no longer exists (Win32 error $setRet)."
                        }
                        throw "SetTcpEntry failed for $($epParts[0]):$locPort -> $($epParts[2]):$remPort (Win32 error $setRet)."
                    }
                    $res.Success = $true
                    $res.Status  = "Success"
                    $res.Message = "Closed TCP connection $($epParts[0]):$locPort -> $($epParts[2]):$remPort."
                } finally {
                    if ($rowPtr -ne [IntPtr]::Zero) {
                        [System.Runtime.InteropServices.Marshal]::FreeHGlobal($rowPtr)
                        $rowPtr = [IntPtr]::Zero
                    }
                }
            }

            "SetServiceConfig" {
                if ([string]::IsNullOrWhiteSpace($ServiceName) -or $ServiceName.IndexOfAny([char[]]@('*', '?', '[', ']')) -ge 0) {
                    throw "Refused service config update: wildcard or invalid service name '$ServiceName'."
                }
                $targetMode = ([string]$Priority).Trim()
                $startCode = [uint32]::MaxValue
                $wantDelayed = $false
                switch ($targetMode) {
                    "Auto"           { $startCode = [uint32]2; $wantDelayed = $false }
                    "Automatic"      { $startCode = [uint32]2; $wantDelayed = $false; $targetMode = "Auto" }
                    "Auto (Delayed)" { $startCode = [uint32]2; $wantDelayed = $true }
                    "Manual"         { $startCode = [uint32]3; $wantDelayed = $false }
                    "Disabled"       { $startCode = [uint32]4; $wantDelayed = $false }
                    default          { throw "Refused startup type '$targetMode': allowed values are Auto, Auto (Delayed), Manual, Disabled." }
                }

                $hScm = [PSRPM.NativeActionsV5]::OpenSCManagerW([IntPtr]::Zero, [IntPtr]::Zero, [uint32]0x0001)
                if ($hScm -eq [IntPtr]::Zero) {
                    $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                    throw "OpenSCManagerW failed for '$ServiceName' (Win32 Error: $err)."
                }
                $hSvc   = [IntPtr]::Zero
                $cfgBuf = [IntPtr]::Zero
                $delBuf = [IntPtr]::Zero
                try {
                    # SERVICE_QUERY_CONFIG (0x0001) | SERVICE_CHANGE_CONFIG (0x0002)
                    $hSvc = [PSRPM.NativeActionsV5]::OpenServiceW($hScm, $ServiceName, [uint32]0x0003)
                    if ($hSvc -eq [IntPtr]::Zero) {
                        $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                        throw "Failed to open service '$ServiceName' for configuration change (Win32 Error: $err)."
                    }
                    # Refuse modifying kernel/file-system driver services
                    $cbNeed = [uint32]0
                    [void][PSRPM.NativeActionsV5]::QueryServiceConfigW($hSvc, [IntPtr]::Zero, [uint32]0, [ref]$cbNeed)
                    if ($cbNeed -gt 0 -and $cbNeed -le 65536) {
                        $cfgBuf = [System.Runtime.InteropServices.Marshal]::AllocHGlobal([int]$cbNeed)
                        $cbOut  = [uint32]0
                        if ([PSRPM.NativeActionsV5]::QueryServiceConfigW($hSvc, $cfgBuf, $cbNeed, [ref]$cbOut) -ne 0) {
                            $sType = [System.Runtime.InteropServices.Marshal]::ReadInt32($cfgBuf, 0)
                            if (($sType -band 0x3) -ne 0) {
                                throw "Refused startup type change on kernel/filesystem driver service '$ServiceName'."
                            }
                        }
                    }

                    $noChg = [uint32]::MaxValue
                    $okCfg = [PSRPM.NativeActionsV5]::ChangeServiceConfigW(
                        $hSvc, $noChg, $startCode, $noChg,
                        [IntPtr]::Zero, [IntPtr]::Zero, [IntPtr]::Zero,
                        [IntPtr]::Zero, [IntPtr]::Zero, [IntPtr]::Zero, [IntPtr]::Zero
                    )
                    if ($okCfg -eq 0) {
                        $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                        throw "ChangeServiceConfigW failed for '$ServiceName' (Win32 Error: $err)."
                    }

                    if ($startCode -eq [uint32]2) {
                        $delBuf = [System.Runtime.InteropServices.Marshal]::AllocHGlobal(4)
                        [System.Runtime.InteropServices.Marshal]::WriteInt32($delBuf, 0, $(if ($wantDelayed) { 1 } else { 0 }))
                        $okDel = [PSRPM.NativeActionsV5]::ChangeServiceConfig2W($hSvc, [uint32]3, $delBuf)
                        if ($okDel -eq 0) {
                            $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                            throw "ChangeServiceConfig2W(DelayedAutoStart) failed for '$ServiceName' (Win32 Error: $err)."
                        }
                    }
                } finally {
                    if ($delBuf -ne [IntPtr]::Zero) {
                        [System.Runtime.InteropServices.Marshal]::FreeHGlobal($delBuf)
                        $delBuf = [IntPtr]::Zero
                    }
                    if ($cfgBuf -ne [IntPtr]::Zero) {
                        [System.Runtime.InteropServices.Marshal]::FreeHGlobal($cfgBuf)
                        $cfgBuf = [IntPtr]::Zero
                    }
                    if ($hSvc   -ne [IntPtr]::Zero) { [void][PSRPM.NativeActionsV5]::CloseServiceHandle($hSvc) }
                    if ($hScm   -ne [IntPtr]::Zero) { [void][PSRPM.NativeActionsV5]::CloseServiceHandle($hScm) }
                }

                try { [AppDomain]::CurrentDomain.SetData("PSRPM_ForceSvcStaticRefresh", $true) } catch {}
                try { [AppDomain]::CurrentDomain.SetData("PSRPM_ForceSvcRefresh", $true) } catch {}
                $res.Success   = $true
                $res.Status    = "Success"
                $res.StartType = $targetMode
                $res.Message   = "Updated service '$ServiceName' startup type to '$targetMode'."
            }

            "SetServiceRecovery" {
                if ([string]::IsNullOrWhiteSpace($ServiceName) -or $ServiceName.IndexOfAny([char[]]@('*', '?', '[', ']')) -ge 0) {
                    throw "Refused service recovery update: wildcard or invalid service name '$ServiceName'."
                }
                $rParts = ([string]$HandleId).Split('|')
                if ($rParts.Count -ne 5) {
                    throw "Refused service recovery update: expected 'resetDays|delayMin|act1|act2|act3', got '$HandleId'."
                }
                $resetDays = 0; $delayMin = 1; $a1 = 0; $a2 = 0; $a3 = 0
                if (-not [int]::TryParse($rParts[0], [ref]$resetDays) -or
                    -not [int]::TryParse($rParts[1], [ref]$delayMin) -or
                    -not [int]::TryParse($rParts[2], [ref]$a1) -or
                    -not [int]::TryParse($rParts[3], [ref]$a2) -or
                    -not [int]::TryParse($rParts[4], [ref]$a3)) {
                    throw "Refused service recovery update: non-numeric parameters."
                }
                if ($resetDays -lt 0 -or $resetDays -gt 3650 -or $delayMin -lt 0 -or $delayMin -gt 1440) {
                    throw "Refused service recovery update: resetDays (0-3650) or delayMin (0-1440) out of range."
                }
                foreach ($ac in @($a1, $a2, $a3)) {
                    if ($ac -notin @(0, 1, 2, 3)) {
                        throw "Refused service recovery update: invalid SC_ACTION code $ac."
                    }
                }

                $hScm = [PSRPM.NativeActionsV5]::OpenSCManagerW([IntPtr]::Zero, [IntPtr]::Zero, [uint32]0x0001)
                if ($hScm -eq [IntPtr]::Zero) {
                    $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                    throw "OpenSCManagerW failed for '$ServiceName' (Win32 Error: $err)."
                }
                $hSvc  = [IntPtr]::Zero
                $faPtr = [IntPtr]::Zero
                $acPtr = [IntPtr]::Zero
                try {
                    # SERVICE_CHANGE_CONFIG (0x0002) | SERVICE_START (0x0010, required by SCM when configuring SC_ACTION_RESTART)
                    $hSvc = [PSRPM.NativeActionsV5]::OpenServiceW($hScm, $ServiceName, [uint32]0x0012)
                    if ($hSvc -eq [IntPtr]::Zero) {
                        $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                        throw "Failed to open service '$ServiceName' for recovery update (Win32 Error: $err)."
                    }
                    $is64Fa = ([IntPtr]::Size -eq 8)
                    $faSize = if ($is64Fa) { 40 } else { 20 }
                    $faPtr  = [System.Runtime.InteropServices.Marshal]::AllocHGlobal($faSize)
                    for ($zi = 0; $zi -lt $faSize; $zi += 4) { [System.Runtime.InteropServices.Marshal]::WriteInt32($faPtr, $zi, 0) }

                    $acPtr  = [System.Runtime.InteropServices.Marshal]::AllocHGlobal(24) # 3 * sizeof(SC_ACTION=8)
                    $delayMs = [int]($delayMin * 60000)
                    $actsArr = @($a1, $a2, $a3)
                    for ($ai = 0; $ai -lt 3; $ai++) {
                        [System.Runtime.InteropServices.Marshal]::WriteInt32($acPtr, $ai * 8, $actsArr[$ai])
                        [System.Runtime.InteropServices.Marshal]::WriteInt32($acPtr, ($ai * 8) + 4, $(if ($actsArr[$ai] -eq 0) { 0 } else { $delayMs }))
                    }

                    $resetSec = [int]($resetDays * 86400)
                    [System.Runtime.InteropServices.Marshal]::WriteInt32($faPtr, 0, $resetSec)
                    if ($is64Fa) {
                        [System.Runtime.InteropServices.Marshal]::WriteIntPtr($faPtr, 8,  [IntPtr]::Zero) # preserve lpRebootMsg
                        [System.Runtime.InteropServices.Marshal]::WriteIntPtr($faPtr, 16, [IntPtr]::Zero) # preserve lpCommand
                        [System.Runtime.InteropServices.Marshal]::WriteInt32($faPtr, 24, 3)
                        [System.Runtime.InteropServices.Marshal]::WriteIntPtr($faPtr, 32, $acPtr)
                    } else {
                        [System.Runtime.InteropServices.Marshal]::WriteIntPtr($faPtr, 4,  [IntPtr]::Zero)
                        [System.Runtime.InteropServices.Marshal]::WriteIntPtr($faPtr, 8,  [IntPtr]::Zero)
                        [System.Runtime.InteropServices.Marshal]::WriteInt32($faPtr, 12, 3)
                        [System.Runtime.InteropServices.Marshal]::WriteIntPtr($faPtr, 16, $acPtr)
                    }

                    if ([PSRPM.NativeActionsV5]::ChangeServiceConfig2W($hSvc, [uint32]2, $faPtr) -eq 0) {
                        $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                        throw "ChangeServiceConfig2W(FailureActions) failed for '$ServiceName' (Win32 Error: $err)."
                    }
                } finally {
                    if ($acPtr -ne [IntPtr]::Zero) {
                        [System.Runtime.InteropServices.Marshal]::FreeHGlobal($acPtr)
                        $acPtr = [IntPtr]::Zero
                    }
                    if ($faPtr -ne [IntPtr]::Zero) {
                        [System.Runtime.InteropServices.Marshal]::FreeHGlobal($faPtr)
                        $faPtr = [IntPtr]::Zero
                    }
                    if ($hSvc  -ne [IntPtr]::Zero) { [void][PSRPM.NativeActionsV5]::CloseServiceHandle($hSvc) }
                    if ($hScm  -ne [IntPtr]::Zero) { [void][PSRPM.NativeActionsV5]::CloseServiceHandle($hScm) }
                }

                $res.Success = $true
                $res.Status  = "Success"
                $res.Message = "Updated failure recovery actions for service '$ServiceName'."
            }

            "KillHungService" {
                if ($TargetPid -le 4) {
                    throw "Cannot terminate critical system process (PID $TargetPid) for service '$ServiceName'."
                }
                if ($TargetPid -eq $PID) {
                    throw "Refused KillHungService: cannot terminate PSRPM host process (PID $TargetPid)."
                }
                $hProc = [PSRPM.NativeActionsV5]::OpenProcess(0x1001, 0, $TargetPid)
                if ($hProc -eq [IntPtr]::Zero) {
                    $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                    throw "Failed to open hung service host PID $TargetPid (Win32 Error: $err)."
                }
                try {
                    &$verifyProcessIdentity $hProc $TargetPid $ExpectedStartTime $ExpectedName
                    if ([PSRPM.NativeActionsV5]::TerminateProcess($hProc, 1) -eq 0) {
                        $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                        throw "TerminateProcess failed on service host PID $TargetPid (Win32 Error: $err)."
                    }
                } finally {
                    [void][PSRPM.NativeActionsV5]::CloseHandle($hProc)
                }
                try { [AppDomain]::CurrentDomain.SetData("PSRPM_ForceSvcRefresh", $true) } catch {}
                $res.Success = $true
                $res.Status  = "Success"
                $res.Message = "Terminated hung service host process '$ExpectedName' (PID: $TargetPid) for service '$ServiceName'."
            }

            "GetAffinity" {
                if ($TargetPid -le 4) {
                    throw "Cannot query CPU affinity for critical system process (PID $TargetPid)."
                }
                $hProc = [PSRPM.NativeActionsV5]::OpenProcess(0x1000, 0, $TargetPid)
                if ($hProc -eq [IntPtr]::Zero) {
                    $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                    throw "Failed to open process PID $TargetPid to read CPU affinity (Win32 Error: $err)."
                }
                try {
                    &$verifyProcessIdentity $hProc $TargetPid $ExpectedStartTime $ExpectedName
                    $pMask = [IntPtr]::Zero
                    $sMask = [IntPtr]::Zero
                    if ([PSRPM.NativeActionsV5]::GetProcessAffinityMask($hProc, [ref]$pMask, [ref]$sMask) -eq 0) {
                        $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                        throw "GetProcessAffinityMask failed on PID $TargetPid (Win32 Error: $err)."
                    }
                    $pLong = if ([IntPtr]::Size -eq 8) { $pMask.ToInt64() } else { ([long]$pMask.ToInt32() -band 0xFFFFFFFFL) }
                    $sLong = if ([IntPtr]::Size -eq 8) { $sMask.ToInt64() } else { ([long]$sMask.ToInt32() -band 0xFFFFFFFFL) }
                    $totProcs = [Environment]::ProcessorCount
                    $res.Success        = $true
                    $res.Status         = "Success"
                    $res.ProcessMaskHex = $pLong.ToString("X")
                    $res.SystemMaskHex  = $sLong.ToString("X")
                    $res.ProcessorCount = $totProcs
                    $res.MultiGroup     = ($totProcs -gt 64)
                    $res.Message        = "Queried CPU affinity for '$ExpectedName' (PID: $TargetPid)."
                } finally {
                    [void][PSRPM.NativeActionsV5]::CloseHandle($hProc)
                }
            }

            "SetAffinity" {
                if ($TargetPid -le 4) {
                    throw "Cannot change affinity of critical system process (PID $TargetPid)."
                }
                $rawMaskStr = ([string]$HandleId).Trim()
                if ([string]::IsNullOrWhiteSpace($rawMaskStr)) {
                    throw "Refused SetAffinity: CPU affinity mask cannot be empty."
                }
                $maskLong = 0L
                if ($rawMaskStr.StartsWith("0x", [System.StringComparison]::OrdinalIgnoreCase)) {
                    $maskLong = [Convert]::ToInt64($rawMaskStr.Substring(2), 16)
                } else {
                    $maskLong = [Convert]::ToInt64($rawMaskStr, 16)
                }
                if ($maskLong -eq 0L) {
                    throw "Refused SetAffinity: at least one CPU core must be selected."
                }

                # PROCESS_QUERY_LIMITED_INFORMATION (0x1000) | PROCESS_SET_INFORMATION (0x0200)
                $hProc = [PSRPM.NativeActionsV5]::OpenProcess(0x1200, 0, $TargetPid)
                if ($hProc -eq [IntPtr]::Zero) {
                    $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                    throw "Failed to open process PID $TargetPid for affinity change (Win32 Error: $err)."
                }
                try {
                    &$verifyProcessIdentity $hProc $TargetPid $ExpectedStartTime $ExpectedName
                    $curPMask = [IntPtr]::Zero
                    $curSMask = [IntPtr]::Zero
                    if ([PSRPM.NativeActionsV5]::GetProcessAffinityMask($hProc, [ref]$curPMask, [ref]$curSMask) -ne 0) {
                        $sysLong = if ([IntPtr]::Size -eq 8) { $curSMask.ToInt64() } else { ([long]$curSMask.ToInt32() -band 0xFFFFFFFFL) }
                        if ($sysLong -ne 0L -and (($maskLong -band (-bnot $sysLong)) -ne 0L)) {
                            throw "Refused SetAffinity: mask 0x$($maskLong.ToString('X')) contains cores outside system group mask 0x$($sysLong.ToString('X'))."
                        }
                    }
                    $newMaskPtr = if ([IntPtr]::Size -eq 8) { [IntPtr]::new($maskLong) } else { [IntPtr]::new([int]($maskLong -band 0xFFFFFFFFL)) }
                    if ([PSRPM.NativeActionsV5]::SetProcessAffinityMask($hProc, $newMaskPtr) -eq 0) {
                        $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                        throw "SetProcessAffinityMask failed on PID $TargetPid (Win32 Error: $err)."
                    }
                } finally {
                    [void][PSRPM.NativeActionsV5]::CloseHandle($hProc)
                }
                $res.Success = $true
                $res.Status  = "Success"
                $res.Message = "Set CPU affinity of '$ExpectedName' (PID: $TargetPid) to 0x$($maskLong.ToString('X'))."
            }

            "SetIoPriority" {
                if ($TargetPid -le 4) {
                    throw "Cannot change I/O priority of critical system process (PID $TargetPid)."
                }
                $ioPrioMap = @{
                    VeryLow = 0
                    Low     = 1
                    Normal  = 2
                }
                if (-not $ioPrioMap.ContainsKey($Priority)) {
                    throw "Refused I/O priority '$Priority': allowed values are VeryLow, Low, Normal."
                }
                $ioVal = [int]$ioPrioMap[$Priority]
                $hProc = [PSRPM.NativeActionsV5]::OpenProcess(0x1200, 0, $TargetPid)
                if ($hProc -eq [IntPtr]::Zero) {
                    $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                    throw "Failed to open process PID $TargetPid for I/O priority change (Win32 Error: $err)."
                }
                $pBuf = [IntPtr]::Zero
                try {
                    &$verifyProcessIdentity $hProc $TargetPid $ExpectedStartTime $ExpectedName
                    $pBuf = [System.Runtime.InteropServices.Marshal]::AllocHGlobal(4)
                    [System.Runtime.InteropServices.Marshal]::WriteInt32($pBuf, 0, $ioVal)
                    # ProcessIoPriority = 33
                    $ntSt = [PSRPM.NativeActionsV5]::NtSetInformationProcess($hProc, 33, $pBuf, 4)
                    if ($ntSt -ne 0) {
                        $hexSt = ("{0:X8}" -f ($ntSt -band 0xFFFFFFFF))
                        throw "NtSetInformationProcess(ProcessIoPriority) failed on PID $TargetPid (NTSTATUS 0x$hexSt)."
                    }
                } finally {
                    if ($pBuf -ne [IntPtr]::Zero) {
                        [System.Runtime.InteropServices.Marshal]::FreeHGlobal($pBuf)
                        $pBuf = [IntPtr]::Zero
                    }
                    [void][PSRPM.NativeActionsV5]::CloseHandle($hProc)
                }
                $res.Success = $true
                $res.Status  = "Success"
                $res.Message = "Set I/O priority of '$ExpectedName' (PID: $TargetPid) to $Priority."
            }

            "EmptyWorkingSet" {
                if ($TargetPid -le 4) {
                    throw "Cannot trim working set of critical system process (PID $TargetPid)."
                }
                # PROCESS_QUERY_LIMITED_INFORMATION (0x1000) | PROCESS_SET_QUOTA (0x0100)
                $hProc = [PSRPM.NativeActionsV5]::OpenProcess(0x1100, 0, $TargetPid)
                if ($hProc -eq [IntPtr]::Zero) {
                    $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                    throw "Failed to open process PID $TargetPid to trim working set (Win32 Error: $err)."
                }
                try {
                    &$verifyProcessIdentity $hProc $TargetPid $ExpectedStartTime $ExpectedName
                    $readWsBytes = {
                        $is64P = ([IntPtr]::Size -eq 8)
                        $pSz   = if ($is64P) { 72 } else { 40 }
                        $ptr   = [System.Runtime.InteropServices.Marshal]::AllocHGlobal($pSz)
                        try {
                            for ($zi = 0; $zi -lt $pSz; $zi += 4) { [System.Runtime.InteropServices.Marshal]::WriteInt32($ptr, $zi, 0) }
                            [System.Runtime.InteropServices.Marshal]::WriteInt32($ptr, 0, $pSz)
                            if ([PSRPM.NativeActionsV5]::GetProcessMemoryInfo($hProc, $ptr, [uint32]$pSz) -ne 0) {
                                if ($is64P) { return [System.Runtime.InteropServices.Marshal]::ReadInt64($ptr, 16) }
                                return ([long][System.Runtime.InteropServices.Marshal]::ReadInt32($ptr, 12) -band 0xFFFFFFFFL)
                            }
                        } finally {
                            [System.Runtime.InteropServices.Marshal]::FreeHGlobal($ptr)
                            $ptr = [IntPtr]::Zero
                        }
                        return 0L
                    }
                    $beforeWs = &$readWsBytes
                    $negOne   = if ([IntPtr]::Size -eq 8) { [IntPtr]::new(-1L) } else { [IntPtr]::new(-1) }
                    if ([PSRPM.NativeActionsV5]::SetProcessWorkingSetSizeEx($hProc, $negOne, $negOne, [uint32]0) -eq 0) {
                        $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                        throw "SetProcessWorkingSetSizeEx failed on PID $TargetPid (Win32 Error: $err)."
                    }
                    $afterWs = &$readWsBytes
                    $befMB = [Math]::Round($beforeWs / 1MB, 1)
                    $aftMB = [Math]::Round($afterWs / 1MB, 1)
                    $res.BeforeWorkingSetBytes = $beforeWs
                    $res.AfterWorkingSetBytes  = $afterWs
                    $res.Success = $true
                    $res.Status  = "Success"
                    $res.Message = "Trimmed working set of '$ExpectedName' (PID: $TargetPid): $befMB MB -> $aftMB MB."
                } finally {
                    [void][PSRPM.NativeActionsV5]::CloseHandle($hProc)
                }
            }

            "ListDumps" {
                $curIdent = [System.Security.Principal.WindowsIdentity]::GetCurrent()
                try {
                    $curUserSid = $curIdent.User
                    $isAdmin = [System.Security.Principal.WindowsPrincipal]::new($curIdent).IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
                } finally {
                    if ($curIdent) { $curIdent.Dispose() }
                }
                $dumpDir = if ($isAdmin) {
                    [System.IO.Path]::Combine($env:SystemRoot, "Temp", "PSRPM_Dumps")
                } else {
                    [System.IO.Path]::Combine($env:LOCALAPPDATA, "PSRPM", "Dumps")
                }
                $adminSid  = [System.Security.Principal.SecurityIdentifier]::new("S-1-5-32-544")
                $systemSid = [System.Security.Principal.SecurityIdentifier]::new("S-1-5-18")
                $items = [System.Collections.Generic.List[Object]]::new()

                if ([System.IO.Directory]::Exists($dumpDir)) {
                    if (([System.IO.File]::GetAttributes($dumpDir) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                        throw "Refused listing dumps: directory '$dumpDir' is a reparse point."
                    }
                    $ownerSid = [System.IO.Directory]::GetAccessControl($dumpDir).GetOwner([System.Security.Principal.SecurityIdentifier])
                    if ($ownerSid.Value -notin @($adminSid.Value, $systemSid.Value, $curUserSid.Value)) {
                        throw "Refused listing dumps: untrusted owner ($($ownerSid.Value)) on '$dumpDir'."
                    }
                    $di = [System.IO.DirectoryInfo]::new($dumpDir)
                    $files = @($di.GetFiles("PSRPM_Dump_*.dmp") | Sort-Object LastWriteTimeUtc -Descending)
                    foreach ($f in $files) {
                        if (($f.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                        if ($f.Name -notmatch '^PSRPM_Dump_[A-Za-z0-9_\-\.]+\.dmp$') { continue }
                        $items.Add(@{
                            FileName     = [string]$f.Name
                            FullPath     = [string]$f.FullName
                            SizeBytes    = [long]$f.Length
                            LastWriteUtc = $f.LastWriteTimeUtc.ToString("yyyy-MM-dd HH:mm:ss 'UTC'")
                        })
                    }
                }
                $res.Success    = $true
                $res.Status     = "Success"
                $res.StagingDir = $dumpDir
                $res.IsAdmin    = [bool]$isAdmin
                $res.Dumps      = $items.ToArray()
                $res.Message    = "Enumerated $($items.Count) memory dump file(s) in '$dumpDir'."
            }

            "ReadDumpChunk" {
                $rawName = ([string]$HandleId).Trim()
                if ($rawName -notmatch '^PSRPM_Dump_[A-Za-z0-9_\-\.]+\.dmp$' -or $rawName.Contains('..') -or $rawName.IndexOfAny([char[]]@('\', '/', ':')) -ge 0) {
                    throw "Refused dump read: invalid dump file name '$rawName'."
                }
                $offset = [long]$ExpectedStartTime
                if ($offset -lt 0L) {
                    throw "Refused dump read: negative offset $offset."
                }
                $reqChunk = if ($TargetPid -gt 0) { [int]$TargetPid } else { 196608 }
                if ($reqChunk -lt 4096) { $reqChunk = 4096 }
                if ($reqChunk -gt 196608) { $reqChunk = 196608 }

                $curIdent = [System.Security.Principal.WindowsIdentity]::GetCurrent()
                try {
                    $curUserSid = $curIdent.User
                    $isAdmin = [System.Security.Principal.WindowsPrincipal]::new($curIdent).IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
                } finally {
                    if ($curIdent) { $curIdent.Dispose() }
                }
                $dumpDir = if ($isAdmin) {
                    [System.IO.Path]::Combine($env:SystemRoot, "Temp", "PSRPM_Dumps")
                } else {
                    [System.IO.Path]::Combine($env:LOCALAPPDATA, "PSRPM", "Dumps")
                }
                if (-not [System.IO.Directory]::Exists($dumpDir)) {
                    throw "Dump staging directory '$dumpDir' does not exist."
                }
                $adminSid  = [System.Security.Principal.SecurityIdentifier]::new("S-1-5-32-544")
                $systemSid = [System.Security.Principal.SecurityIdentifier]::new("S-1-5-18")
                if (([System.IO.File]::GetAttributes($dumpDir) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                    throw "Refused dump read: directory '$dumpDir' is a reparse point."
                }
                $ownerSid = [System.IO.Directory]::GetAccessControl($dumpDir).GetOwner([System.Security.Principal.SecurityIdentifier])
                if ($ownerSid.Value -notin @($adminSid.Value, $systemSid.Value, $curUserSid.Value)) {
                    throw "Refused dump read: untrusted owner ($($ownerSid.Value)) on '$dumpDir'."
                }
                $fullDumpPath = [System.IO.Path]::Combine($dumpDir, $rawName)
                if (-not [System.IO.File]::Exists($fullDumpPath)) {
                    throw "Dump file '$rawName' no longer exists."
                }
                if (([System.IO.File]::GetAttributes($fullDumpPath) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                    throw "Refused dump read: file '$rawName' is a reparse point."
                }

                $fs = [System.IO.FileStream]::new($fullDumpPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
                try {
                    $fLen = [long]$fs.Length
                    if ($offset -gt $fLen) { $offset = $fLen }
                    [void]$fs.Seek($offset, [System.IO.SeekOrigin]::Begin)
                    $toRead = [int][Math]::Min([long]$reqChunk, $fLen - $offset)
                    $buf = [byte[]]::new($toRead)
                    $readTotal = 0
                    while ($readTotal -lt $toRead) {
                        $n = $fs.Read($buf, $readTotal, $toRead - $readTotal)
                        if ($n -le 0) { break }
                        $readTotal += $n
                    }
                    $msGz = [System.IO.MemoryStream]::new()
                    try {
                        $gz = [System.IO.Compression.GZipStream]::new($msGz, [System.IO.Compression.CompressionLevel]::Fastest, $true)
                        try {
                            if ($readTotal -gt 0) { $gz.Write($buf, 0, $readTotal) }
                        } finally {
                            $gz.Dispose()
                        }
                        $b64 = [Convert]::ToBase64String($msGz.ToArray())
                    } finally {
                        $msGz.Dispose()
                    }
                    $nextOff = $offset + [long]$readTotal
                    $res.Success       = $true
                    $res.Status        = "Success"
                    $res.FileName      = $rawName
                    $res.Offset        = $offset
                    $res.NextOffset    = $nextOff
                    $res.RawLen        = $readTotal
                    $res.FileSizeBytes = $fLen
                    $res.Eof           = ($nextOff -ge $fLen)
                    $res.DataB64       = $b64
                    $res.Message       = "Read $readTotal bytes at offset $offset."
                } finally {
                    $fs.Dispose()
                }
            }

            "HashDump" {
                $rawName = ([string]$HandleId).Trim()
                if ($rawName -notmatch '^PSRPM_Dump_[A-Za-z0-9_\-\.]+\.dmp$' -or $rawName.Contains('..') -or $rawName.IndexOfAny([char[]]@('\', '/', ':')) -ge 0) {
                    throw "Refused dump hash: invalid dump file name '$rawName'."
                }
                $curIdent = [System.Security.Principal.WindowsIdentity]::GetCurrent()
                try {
                    $curUserSid = $curIdent.User
                    $isAdmin = [System.Security.Principal.WindowsPrincipal]::new($curIdent).IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
                } finally {
                    if ($curIdent) { $curIdent.Dispose() }
                }
                $dumpDir = if ($isAdmin) {
                    [System.IO.Path]::Combine($env:SystemRoot, "Temp", "PSRPM_Dumps")
                } else {
                    [System.IO.Path]::Combine($env:LOCALAPPDATA, "PSRPM", "Dumps")
                }
                if (-not [System.IO.Directory]::Exists($dumpDir)) {
                    throw "Dump staging directory '$dumpDir' does not exist."
                }
                $adminSid  = [System.Security.Principal.SecurityIdentifier]::new("S-1-5-32-544")
                $systemSid = [System.Security.Principal.SecurityIdentifier]::new("S-1-5-18")
                if (([System.IO.File]::GetAttributes($dumpDir) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                    throw "Refused dump hash: directory '$dumpDir' is a reparse point."
                }
                $ownerSid = [System.IO.Directory]::GetAccessControl($dumpDir).GetOwner([System.Security.Principal.SecurityIdentifier])
                if ($ownerSid.Value -notin @($adminSid.Value, $systemSid.Value, $curUserSid.Value)) {
                    throw "Refused dump hash: untrusted owner ($($ownerSid.Value)) on '$dumpDir'."
                }
                $fullDumpPath = [System.IO.Path]::Combine($dumpDir, $rawName)
                if (-not [System.IO.File]::Exists($fullDumpPath)) {
                    throw "Dump file '$rawName' no longer exists."
                }
                if (([System.IO.File]::GetAttributes($fullDumpPath) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                    throw "Refused dump hash: file '$rawName' is a reparse point."
                }
                $sha = [System.Security.Cryptography.SHA256]::Create()
                $fs  = [System.IO.FileStream]::new($fullDumpPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read, 65536)
                try {
                    $hashBytes = $sha.ComputeHash($fs)
                    $hexHash = ([BitConverter]::ToString($hashBytes) -replace '-', '').ToUpperInvariant()
                    $res.Success       = $true
                    $res.Status        = "Success"
                    $res.FileName      = $rawName
                    $res.FileSizeBytes = [long]$fs.Length
                    $res.Sha256        = $hexHash
                    $res.Message       = "Computed SHA-256 for '$rawName'."
                } finally {
                    $fs.Dispose()
                    $sha.Dispose()
                }
            }

            "DeleteDump" {
                $rawName = ([string]$HandleId).Trim()
                if ($rawName -notmatch '^PSRPM_Dump_[A-Za-z0-9_\-\.]+\.dmp$' -or $rawName.Contains('..') -or $rawName.IndexOfAny([char[]]@('\', '/', ':')) -ge 0) {
                    throw "Refused dump deletion: invalid dump file name '$rawName'."
                }
                $curIdent = [System.Security.Principal.WindowsIdentity]::GetCurrent()
                try {
                    $curUserSid = $curIdent.User
                    $isAdmin = [System.Security.Principal.WindowsPrincipal]::new($curIdent).IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
                } finally {
                    if ($curIdent) { $curIdent.Dispose() }
                }
                $dumpDir = if ($isAdmin) {
                    [System.IO.Path]::Combine($env:SystemRoot, "Temp", "PSRPM_Dumps")
                } else {
                    [System.IO.Path]::Combine($env:LOCALAPPDATA, "PSRPM", "Dumps")
                }
                if (-not [System.IO.Directory]::Exists($dumpDir)) {
                    throw "Dump staging directory '$dumpDir' does not exist."
                }
                $adminSid  = [System.Security.Principal.SecurityIdentifier]::new("S-1-5-32-544")
                $systemSid = [System.Security.Principal.SecurityIdentifier]::new("S-1-5-18")
                if (([System.IO.File]::GetAttributes($dumpDir) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                    throw "Refused dump deletion: directory '$dumpDir' is a reparse point."
                }
                $ownerSid = [System.IO.Directory]::GetAccessControl($dumpDir).GetOwner([System.Security.Principal.SecurityIdentifier])
                if ($ownerSid.Value -notin @($adminSid.Value, $systemSid.Value, $curUserSid.Value)) {
                    throw "Refused dump deletion: untrusted owner ($($ownerSid.Value)) on '$dumpDir'."
                }
                $fullDumpPath = [System.IO.Path]::Combine($dumpDir, $rawName)
                if (-not [System.IO.File]::Exists($fullDumpPath)) {
                    throw "Dump file '$rawName' does not exist."
                }
                if (([System.IO.File]::GetAttributes($fullDumpPath) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                    throw "Refused dump deletion: file '$rawName' is a reparse point."
                }
                [System.IO.File]::Delete($fullDumpPath)
                $res.Success         = $true
                $res.Status          = "Success"
                $res.DeletedFileName = $rawName
                $res.FullPath        = $fullDumpPath
                $res.Message         = "Deleted dump file '$rawName' from '$dumpDir'."
            }

            default {
                throw "Unknown action '$Action'."
            }
        }
    } catch {
        $res.Success = $false
        $errMsg = [string]$_.Exception.Message
        $innerEx = $_.Exception.InnerException
        if ($errMsg -match "reuse detected|identity verification failed|Cannot terminate|Cannot suspend|Cannot resume|Cannot close handle|Cannot close TCP connection|Access denied closing TCP connection|Cannot generate memory dump|Cannot change priority|Cannot change affinity|Cannot query CPU affinity|Cannot change I/O priority|Cannot trim working set|Refused|no longer exists in active IPv4 table") {
            $res.Status  = "Refused"
            $res.ErrorId = "PSRPM.Process.Refused"
        } else {
            $res.Status  = "Failed"
            $res.ErrorId = "PSRPM.Process.Failed"
        }

        $win32Hints = @{
            5    = "Access denied. Run PSRPM elevated as Administrator or check if target is a Protected Process Light (PPL)."
            87   = "Target PID, handle, or connection no longer exists or already exited."
            299  = "Partial memory copy (bitness mismatch or target exited during inspection)."
            740  = "Operation requires elevated Administrator privileges."
            1053 = "Service did not respond to the control request in time."
            1055 = "Service database is currently locked by another SCM operation; retry shortly."
            1056 = "An instance of the service is already running."
            1058 = "Service is disabled; set Startup Type to Manual or Automatic first."
            1060 = "Specified service is not installed on the target host."
            1062 = "Service has not been started (already stopped)."
            1072 = "Service has been marked for deletion and cannot be modified until reboot."
        }
        $ntHints = @{
            "C0000022" = "Access denied (NTSTATUS STATUS_ACCESS_DENIED); target may require elevation or PPL protection prevents access."
            "C000010A" = "Process is already in the middle of terminating (STATUS_PROCESS_IS_TERMINATING)."
        }

        $detectedCode = $null
        if ($errMsg -match 'Win32 [Ee]rror:?\s*(\d+)') {
            $detectedCode = [int]$Matches[1]
        } elseif ($innerEx -is [System.ComponentModel.Win32Exception]) {
            $detectedCode = [int]$innerEx.NativeErrorCode
            $errMsg = "$errMsg (Win32 Error: $detectedCode)"
        }

        if ($null -ne $detectedCode -and $win32Hints.ContainsKey($detectedCode)) {
            $errMsg = "$errMsg Hint: $($win32Hints[$detectedCode])"
        } elseif ($errMsg -match 'NTSTATUS\s+0x([0-9A-Fa-f]+)') {
            $ntHex = $Matches[1].ToUpperInvariant()
            if ($ntHints.ContainsKey($ntHex)) {
                $errMsg = "$errMsg Hint: $($ntHints[$ntHex])"
            }
        }
        $res.Message = $errMsg
    }

    Add-Type -AssemblyName System.Web.Extensions -ErrorAction SilentlyContinue
    $jss = [System.Web.Script.Serialization.JavaScriptSerializer]::new()
    $jss.MaxJsonLength = 4194304
    return $jss.Serialize($res)
}
