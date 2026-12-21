# PowerShell edition of apply-hook-watch.sh, run by terraform_data.hook_watch
# (hooks-watch.tf) when hooks_watch_shell is "powershell" or "pwsh". Prints what a
# cluster operation is doing while Terraform shows only "Still creating...": the VMs
# as they appear, the provisioner's status from App Configuration, and each VM's
# newest hook log line. tools/hooks/watch-hooks.ps1 is the standalone equivalent for
# the hook lines in any other window.
#
# Hooks log to the serial console as "[<hook_name>] message", where hook_name is
# the hook's file name with dashes as underscores (hooks/readme.md, "Hook
# contract"). WATCH_TAGS is the |-separated list of the wired hooks' names, empty
# when none is wired.
#
# Environment, exit codes and rules are the bash script's; see its header. In a console
# window it moves to the background in the same way, except that Ctrl-C stops it: Windows
# sends that to every process in the window.
$ErrorActionPreference = 'Continue'

# The background copy's own mark: the Terraform process it belongs to.
$TERRAFORM = [Environment]::GetEnvironmentVariable('WATCH_TERRAFORM_PID')
function Test-Orphaned { return ($TERRAFORM -and -not (Get-Process -Id $TERRAFORM -ErrorAction SilentlyContinue)) }
function Write-Line([string]$Text) {
  # Nothing may appear in the window once Terraform has returned to the prompt.
  if (Test-Orphaned) { exit 0 }
  Write-Output "[hook-watch] $Text"
}

function Get-EnvOr([string]$name, $default) {
  $v = [Environment]::GetEnvironmentVariable($name)
  if ([string]::IsNullOrEmpty($v)) { return $default }
  return $v
}

$RG = Get-EnvOr 'WATCH_RG' ''
$TAGS = Get-EnvOr 'WATCH_TAGS' ''
$SUFFIX = Get-EnvOr 'WATCH_APPCONFIG_SUFFIX' 'io'
$POLL = [int](Get-EnvOr 'WATCH_POLL_SECONDS' 30)
$QUIET = [int](Get-EnvOr 'WATCH_QUIET_SECONDS' 180)
$UNSEEN_QUIET = [Math]::Max($QUIET, [int](Get-EnvOr 'WATCH_UNSEEN_QUIET_SECONDS' 600))
$MAX = [int](Get-EnvOr 'WATCH_MAX_SECONDS' 7200)

if (-not $RG) {
  Write-Line 'WATCH_RG not set; nothing to watch'
  exit 0
}
if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
  Write-Line 'az CLI not found on this machine; no progress will be shown (tools/hooks/watch-hooks.ps1 still works from a machine with az)'
  exit 0
}
# Read-BootLog <resource group> <vm>: the VM's boot-diagnostics serial log as text, or $null with
# $script:BootLogErr set to the reason ($script:BootLogMissing when the log does not exist yet).
# `az vm boot-diagnostics get-boot-log` decodes the log as UTF-8 and fails outright on the invalid
# byte sequences a CNQ node's early boot leaves in it (systemd and kernel output interleaved), so this
# asks az for the log's address and downloads the bytes itself; invalid sequences become U+FFFD.
function Get-AzReason([string[]]$Lines) {
  $t = $Lines -join "`n"
  if ($t -match 'AuthorizationFailed' -and $t -match 'retrieveBootDiagnosticsData') { return 'the identity running this lacks Microsoft.Compute/virtualMachines/retrieveBootDiagnosticsData/action (tools/least-privilege grants it)' }
  if ($t -match "AuthorizationFailed") {
    if ($t -match "perform action '[^']+'") { return "not authorized: $($Matches[0])" }
    return 'not authorized (AuthorizationFailed)'
  }
  if ($t -match 'az login|AADSTS|expired') { return 'az is not logged in or its login expired (run az login)' }
  $e = @($Lines | Where-Object { $_ -match '^ERROR:' } | Select-Object -First 1)
  if ($e.Count -gt 0) {
    $r = $e[0] -replace '^ERROR: *', ''
    if ($r.Length -gt 200) { $r = $r.Substring(0, 200) }
    return $r
  }
  return 'az failed'
}
$script:BootLogErr = ''
function Read-BootLog([string]$Rg, [string]$Vm) {
  $script:BootLogErr = ''
  $script:BootLogMissing = $false
  $out = @(& az vm boot-diagnostics get-boot-log-uris -g $Rg -n $Vm --query serialConsoleLogBlobUri -o tsv 2>&1)
  $code = $LASTEXITCODE
  $uri = @($out | Where-Object { $_ -is [string] -and $_ -match '^[a-z]+://' }) | Select-Object -First 1
  if ($code -ne 0 -or -not $uri) {
    $script:BootLogErr = Get-AzReason @($out | ForEach-Object { "$_" })
    return $null
  }
  try {
    # Windows PowerShell 5.1 may not offer TLS 1.2 by default.
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $bytes = (New-Object Net.WebClient).DownloadData($uri)
  } catch {
    $status = $null
    $we = $_.Exception.InnerException
    if ($we -is [Net.WebException] -and $null -ne $we.Response) { $status = [int]$we.Response.StatusCode }
    # A VM that has just been created has no serial log yet.
    if ($status -eq 404) { $script:BootLogErr = 'not written yet'; $script:BootLogMissing = $true; return $null }
    $script:BootLogErr = "the serial log download failed$(if ($status) { " (HTTP $status)" })"
    return $null
  }
  return [Text.Encoding]::UTF8.GetString($bytes)
}

if (-not $TERRAFORM -and (Get-EnvOr 'WATCH_FOREGROUND' '0') -ne '1' -and [Environment]::OSVersion.Platform -eq 'Win32NT') {
  & cmd.exe /c 'type nul > CON' 2>$null
  $parent = (Get-CimInstance Win32_Process -Filter "ProcessId=$PID" -ErrorAction SilentlyContinue).ParentProcessId
  if ($LASTEXITCODE -eq 0 -and $parent) {
    # All three streams are redirected, because Terraform waits until nothing holds the ones it gave this script.
    $env:WATCH_TERRAFORM_PID = "$parent"
    $env:WATCH_SCRIPT = $PSCommandPath
    $env:WATCH_HOST = (Get-Process -Id $PID).Path
    & cmd.exe /c 'start "" /b "%WATCH_HOST%" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "%WATCH_SCRIPT%" > CON 2>&1 < NUL'
    exit 0
  }
}

# A bounded match that stops at any control character: early boot logs are one
# giant ANSI blob with no newlines, and a line-based match would return the blob.
$pattern = "\[($TAGS)\][^\p{Cc}\\]{0,300}"
$lastLine = @{}
$lastErr = @{}
$seen = @{}
$started = Get-Date
$script:lastActivity = $started
$lastFingerprint = ''
$listFailures = 0
$readFailures = @{}
# The quiet window in force, kept from the last poll for the polls whose listing fails.
$quietNow = $QUIET
$firstResources = $null
$firstIds = @{}
$newNodes = 0
$nodesGone = 0
$accounts = 0
$accountsGone = 0
$created = $false      # this operation has created something
$script:current = ''   # this operation's provisioner VM, once it exists
$currentId = ''
$gonePolls = 0
$script:status = ''
$script:statusErrors = 0
$script:statusOk = $false
$script:statusOff = $false
$script:statusTold = $false
$script:completed = $false

# Invoke-Limited <seconds> <az arguments>: az's output, exit code, and whether it ran out of time. The
# arguments must need no quoting.
function Invoke-Limited([int]$Seconds, [string]$Arguments) {
  $info = New-Object Diagnostics.ProcessStartInfo
  $info.FileName = (Get-Command az -CommandType Application | Select-Object -First 1).Source
  $info.Arguments = $Arguments
  $info.UseShellExecute = $false
  $info.RedirectStandardOutput = $true
  $info.RedirectStandardError = $true
  $process = [Diagnostics.Process]::Start($info)
  $stdout = $process.StandardOutput.ReadToEndAsync()
  $stderr = $process.StandardError.ReadToEndAsync()
  if (-not $process.WaitForExit($Seconds * 1000)) {
    # az.cmd runs Python as a child, which outlives it unless the whole tree is stopped.
    if (Get-Command taskkill -ErrorAction SilentlyContinue) { & taskkill /T /F /PID $process.Id 2>&1 | Out-Null } else { try { $process.Kill() } catch { } }
    return @{ TimedOut = $true; Code = 1; Out = '' }
  }
  $process.WaitForExit()
  [void]$stderr.Result
  return @{ TimedOut = $false; Code = $process.ExitCode; Out = $stdout.Result }
}

# Stop-Failed <reason>: the operation has failed, and the provider rolls back what it can.
function Stop-Failed([string]$Reason) {
  if ($TERRAFORM) {
    Write-Line "$Reason. Terraform is cleaning up, which can take many minutes: let it finish"
    exit 0
  }
  Write-Line "$Reason; standing down (the next apply runs this watch again)"
  exit 1
}

# Test-Idle <seconds>: whether the watch should end because nothing changed for so long. Only when Terraform waits.
function Test-Idle([int]$Seconds) { return (-not $TERRAFORM -and ((Get-Date) - $script:lastActivity).TotalSeconds -ge $Seconds) }

# Test-Listing <az output> <exit code>: whether the listing can be used. A group that does not exist (yet, or
# any more) is an empty one.
function Test-Listing($Out, [int]$Code) { return ($Code -eq 0 -or (@($Out | ForEach-Object { "$_" }) -join ' ') -match 'ResourceGroupNotFound') }

# Read-Status: prints the provisioner's status when it changed. The store is named after the deployment,
# as the provisioner is, and the provider resets the status before it launches the provisioner.
function Read-Status {
  if (-not $script:current -or $script:statusOff) { return }
  $deployment = ($script:current -replace '-provisioner$', '').ToLowerInvariant()
  $read = Invoke-Limited 25 "appconfig kv show --endpoint https://$deployment-deployment.azconfig.$SUFFIX --key last-run-status --auth-mode login --query value -o tsv"
  if ($read.TimedOut) {
    # Reachable only through a private endpoint, for example: each further read would hang as long.
    $script:statusOff = $true
    Write-Line "the provisioner's status cannot be reached from this machine; following the VMs instead"
    return
  }
  $value = if ($read.Code -eq 0) { ($read.Out -replace '\s+', ' ').Trim() } else { '' }
  if (-not $value) {
    if (-not $script:statusOk -and -not $script:statusTold) {
      $script:statusTold = $true
      Write-Line "the provisioner's status is not readable yet (Azure can take about 15 minutes to apply a new role); following the VMs meanwhile"
    }
    return
  }
  $script:statusOk = $true
  if ($value -cne $script:status) {
    $script:status = $value
    $script:statusErrors = 0
    $script:lastActivity = Get-Date
    # Normal for the first minute, but the full text reads like a failure.
    if ($value -like 'Waiting for node *') { $value = ($value -split '\. ')[0] }
    Write-Line "provisioner: $value"
  }
  $script:completed = $script:status -ceq 'PROVISIONING COMPLETE'
  if ($script:status -cmatch 'Aborting|ERROR|FAILED') { $script:statusErrors++ }
  if ($script:statusErrors -ge 2) {
    Stop-Failed 'the provisioner failed'
  }
}

$bootLogs = if ($TAGS) { ", and its boot logs for hook lines: $TAGS" } else { '' }
Write-Line "watching $RG$bootLogs"

while ($true) {
  # A listing that fails (throttling, a token refresh, the network) is not an empty group: skip this poll.
  # A listing that keeps failing is reported once; the quiet and maximum windows still end the watch.
  $resOut = @(& az resource list -g $RG --query '[].[type, name]' -o tsv 2>&1); $resOk = Test-Listing $resOut $LASTEXITCODE
  $vmOut = @(); $vmOk = $false
  if ($resOk) { $vmOut = @(& az vm list -g $RG -d --query '[].{name: name, power: powerState, tags: tags, id: vmId}' -o json 2>&1); $vmOk = Test-Listing $vmOut $LASTEXITCODE }
  if (-not ($resOk -and $vmOk)) {
    $listFailures++
    if ($listFailures -eq 3) { Write-Line "cannot list ${RG}: $(Get-AzReason @(@($resOut) + @($vmOut) | ForEach-Object { "$_" }))" }
    if ((Test-Idle $quietNow) -or ((Get-Date) - $started).TotalSeconds -ge $MAX) {
      Write-Line "could not list ${RG}; standing down"
      exit 0
    }
    Start-Sleep -Seconds $POLL
    if (Test-Orphaned) { exit 0 }
    continue
  }
  $listFailures = 0
  # Types and names only: provisioning states are left out, because once the cluster runs, its floating-IP
  # reconciler keeps updating NICs, which would look like activity forever.
  $resources = @($resOut | Where-Object { $_ -is [string] -and $_ } | Sort-Object -Unique)
  # JSON, because the tag name needs quotes in a query and cmd.exe (az is az.cmd) mangles them.
  $vms = @((@($vmOut | Where-Object { $_ -is [string] }) -join "`n") | Where-Object { $_ } | ConvertFrom-Json | ForEach-Object { $_ })
  if ($null -eq $firstResources) {
    # What was here before this operation: its nodes, and any provisioner a failed operation left.
    $firstResources = @{}
    foreach ($r in $resources) { $firstResources[$r] = $true }
    foreach ($v in $vms) { $firstIds["$($v.id)"] = $true }
  }

  # Everything below looks only at what this operation created. VMs are told apart by ID, because the
  # provider can delete an old provisioner and create the new one under the same name between two polls.
  $added = @($resources | Where-Object { -not $firstResources.ContainsKey($_) })
  $new = @($vms | Where-Object { -not $firstIds.ContainsKey("$($_.id)") } | Sort-Object name)
  if ($added.Count -gt 0 -or $new.Count -gt 0) { $created = $true }

  $nodes = @($new | Where-Object { $_.tags -and $_.tags.'qq:node_id' }).Count
  if ($nodes -gt $newNodes) {
    Write-Line "node VMs: $nodes created"
    $newNodes = $nodes
  }
  if ($nodes -eq 0 -and $newNodes -gt 0) { $nodesGone++ } else { $nodesGone = 0 }

  $provisioner = @($new | Where-Object { -not ($_.tags -and $_.tags.'qq:node_id') -and $_.name -match '-provisioner$' }) | Select-Object -First 1
  if ($provisioner) {
    $gonePolls = 0
    if ("$($provisioner.id)" -ne $currentId) {
      $script:current = $provisioner.name
      $currentId = "$($provisioner.id)"
      $script:statusErrors = 0
      Write-Line 'provisioner VM created; it configures the cluster next'
    }
  } elseif ($script:current) { $gonePolls++ }

  $n = @($added | Where-Object { $_ -match '^Microsoft\.Storage/storageAccounts\b' }).Count
  if ($n -gt $accounts) { $accounts = $n }
  if ($n -eq 0 -and $accounts -gt 0) { $accountsGone++ } else { $accountsGone = 0 }
  if ($accountsGone -ge 3) {
    Stop-Failed 'the storage accounts this operation created are gone: it is rolling back'
  }
  # Likely rather than certain, so it is only worth a message.
  if ($TERRAFORM -and $nodesGone -ge 2) { Stop-Failed 'the new node VMs are being removed: the operation is probably rolling back' }

  $hookLines = ''
  $unreadable = $false
  if ($TAGS) { foreach ($vm in @($new | ForEach-Object { $_.name })) {
    $log = Read-BootLog $RG $vm
    # Consecutive read failures per VM: only a log that keeps failing counts as unreadable.
    if ($null -eq $log -and -not $script:BootLogMissing) { $readFailures[$vm] = 1 + [int]$readFailures[$vm] } else { $readFailures[$vm] = 0 }
    if ($readFailures[$vm] -ge 3) { $unreadable = $true }
    if ($null -eq $log -and $script:BootLogMissing) { continue }
    if ($null -eq $log) {
      # Each reason once per VM, so a missing right is reported, not repeated every poll. Not on the first
      # failure: a VM that is being deleted fails one read.
      if ($readFailures[$vm] -ge 2 -and $lastErr[$vm] -ne $script:BootLogErr) {
        $lastErr[$vm] = $script:BootLogErr
        Write-Line "cannot read ${vm}'s boot log: $($script:BootLogErr)"
      }
      continue
    }
    $found = [regex]::Matches($log, $pattern)
    if ($found.Count -eq 0) { continue }
    $line = $found[$found.Count - 1].Value
    # Which wired hooks have logged anywhere so far (the quiet window below depends on it).
    foreach ($m in $found) { $seen[$m.Groups[1].Value] = $true }
    $hookLines += "$vm=$line`n"
    if ($lastLine[$vm] -ne $line) {
      $lastLine[$vm] = $line
      Write-Line "${vm}: $line"
    }
  } }

  $vmRows = @($vms | ForEach-Object { "$($_.name)`t$($_.power)`t$($_.id)" } | Sort-Object)
  $fingerprint = ($resources -join "`n") + "`n" + ($vmRows -join "`n") + "`n" + $hookLines
  if ($fingerprint -ne $lastFingerprint) {
    $lastFingerprint = $fingerprint
    $script:lastActivity = Get-Date
  }

  Read-Status

  # Not when the nodes or storage accounts went with it: a rollback can delete the whole group.
  if ($nodesGone -eq 0 -and $accountsGone -eq 0 -and ($gonePolls -ge 2 -or ($gonePolls -ge 1 -and $script:completed))) {
    Write-Line 'the provisioner VM was removed: it finished'
    exit 0
  }

  # A status that is not final, from a provisioner whose nodes are still there: silence means nothing yet.
  $hold = $script:statusOk -and -not $script:completed -and $gonePolls -eq 0 -and $nodesGone -lt 3
  $quietNow = $QUIET
  if ($created -and $nodesGone -lt 3) {
    if (-not $script:statusOk) { $quietNow = $UNSEEN_QUIET }
    # A boot log that keeps failing (a missing right, say) would hide every hook: no reason to wait longer.
    if ($TAGS -and -not $unreadable) { foreach ($tag in ($TAGS -split '\|')) { if (-not $seen.ContainsKey($tag)) { $quietNow = $UNSEEN_QUIET; break } } }
  }
  if (-not $hold -and (Test-Idle $quietNow)) {
    Write-Line "nothing changed in $RG for ${quietNow}s; standing down"
    exit 0
  }
  if (((Get-Date) - $started).TotalSeconds -ge $MAX) {
    Write-Line "provider timeout window (${MAX}s) reached; standing down -- VMs still waiting keep logging to their boot-diagnostics serial logs (tools/hooks/watch-hooks.ps1)"
    exit 0
  }

  # Statuses can last only seconds, so they are read more often than the group is listed.
  $waited = 0
  while ($waited -lt $POLL) {
    $step = [Math]::Min(10, $POLL - $waited)
    Start-Sleep -Seconds $step
    $waited += $step
    if (Test-Orphaned) { exit 0 }
    if ($waited -lt $POLL) { Read-Status }
  }
}
