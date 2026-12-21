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
# Environment, exit codes and rules are the bash script's; see its header. Exit 1
# means the operation failed, so that Terraform records terraform_data.hook_watch as
# tainted and the next apply runs the watch again. A problem of the watch's own exits
# 0 and never fails a deploy.
$ErrorActionPreference = 'Continue'

function Get-EnvOr([string]$name, $default) {
  $v = [Environment]::GetEnvironmentVariable($name)
  if ([string]::IsNullOrEmpty($v)) { return $default }
  return $v
}

$RG = Get-EnvOr 'WATCH_RG' ''
$TAGS = Get-EnvOr 'WATCH_TAGS' ''
$NODE_COUNT = [int](Get-EnvOr 'WATCH_NODE_COUNT' 0)
$EXISTING = [int](Get-EnvOr 'WATCH_EXISTING_VMS' 0)
$SUFFIX = Get-EnvOr 'WATCH_APPCONFIG_SUFFIX' 'io'
$POLL = [int](Get-EnvOr 'WATCH_POLL_SECONDS' 30)
$QUIET = [int](Get-EnvOr 'WATCH_QUIET_SECONDS' 180)
$UNSEEN_QUIET = [Math]::Max($QUIET, [int](Get-EnvOr 'WATCH_UNSEEN_QUIET_SECONDS' 600))
$MAX = [int](Get-EnvOr 'WATCH_MAX_SECONDS' 7200)

if (-not $RG) {
  Write-Output '[hook-watch] WATCH_RG not set; nothing to watch'
  exit 0
}
if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
  Write-Output '[hook-watch] az CLI not found on this machine; no progress will be shown (tools/hooks/watch-hooks.ps1 still works from a machine with az)'
  exit 0
}
# Read-BootLog <resource group> <vm>: the VM's boot-diagnostics serial log as text, or $null with
# $script:BootLogErr set to the reason ($script:BootLogMissing when the log does not exist yet).
# `az vm boot-diagnostics get-boot-log` decodes the log as UTF-8 and fails outright on the invalid
# byte sequences a CNQ node's early boot leaves in it (systemd and kernel output interleaved), so this
# asks az for the log's address and downloads the bytes itself; invalid sequences become U+FFFD.
function Get-AzReason([string[]]$Lines) {
  $t = $Lines -join "`n"
  if ($t -match 'retrieveBootDiagnosticsData') { return 'the identity running this lacks Microsoft.Compute/virtualMachines/retrieveBootDiagnosticsData/action (tools/least-privilege grants it)' }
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
$quietNow = $UNSEEN_QUIET
$first = $null
$old = @()
$peakAdded = 0
$peakTagged = 0
$rollbackPolls = 0
$gonePolls = 0
$script:current = ''   # this operation's provisioner VM, once it exists
$script:status = ''
$script:statusErrors = 0
$script:statusFailures = 0
$script:statusOk = $false
$script:completed = $false

# Read-Status: prints the provisioner's status when it changed. The store is named after the deployment,
# as the provisioner is, and the provider resets the status before it launches the provisioner.
function Read-Status {
  if (-not $script:current) { return }
  $deployment = ($script:current -replace '-provisioner$', '').ToLowerInvariant()
  $out = @(& az appconfig kv show --endpoint "https://$deployment-deployment.azconfig.$SUFFIX" --key last-run-status --auth-mode login --query value -o tsv 2>&1)
  $code = $LASTEXITCODE
  $value = (@($out | Where-Object { $_ -is [string] }) -join ' ').Trim()
  if ($code -ne 0 -or -not $value) {
    $script:statusFailures++
    if ($script:statusFailures -eq 10) { Write-Output "[hook-watch] cannot read the provisioner's status: $(Get-AzReason @($out | ForEach-Object { "$_" }))" }
    return
  }
  $script:statusFailures = 0
  $script:statusOk = $true
  if ($value -cne $script:status) {
    $script:status = $value
    $script:statusErrors = 0
    $script:lastActivity = Get-Date
    # Normal for the first minute, but the full text reads like a failure.
    if ($value -like 'Waiting for node *') { $value = ($value -split '\. ')[0] }
    Write-Output "[hook-watch] provisioner: $value"
  }
  $script:completed = $script:status -ceq 'PROVISIONING COMPLETE'
  if ($script:status -cmatch 'Aborting|ERROR|FAILED') { $script:statusErrors++ }
  if ($script:statusErrors -ge 2) {
    Write-Output '[hook-watch] the provisioner failed; standing down (the next apply runs this watch again)'
    exit 1
  }
}

$bootLogs = if ($TAGS) { ", and its boot logs for hook lines: $TAGS" } else { '' }
Write-Output "[hook-watch] watching $RG$bootLogs"

while ($true) {
  # A listing that fails (throttling, a token refresh, the network) is not an empty group: skip
  # this poll rather than read it as a rollback.
  # A listing that keeps failing is reported once; the quiet and maximum windows still end the watch
  # (the plain quiet window once it has failed 3 times in a row: a missing right, not a blip).
  $resOut = @(& az resource list -g $RG --query '[].name' -o tsv 2>&1); $resOk = ($LASTEXITCODE -eq 0)
  $vmOut = @(); $vmOk = $false
  if ($resOk) { $vmOut = @(& az vm list -g $RG -d --query '[].{name: name, power: powerState, tags: tags}' -o json 2>&1); $vmOk = ($LASTEXITCODE -eq 0) }
  if (-not ($resOk -and $vmOk)) {
    $listFailures++
    if ($listFailures -eq 3) { Write-Output "[hook-watch] cannot list ${RG}: $(Get-AzReason @(@($resOut) + @($vmOut) | ForEach-Object { "$_" }))" }
    $window = if ($listFailures -ge 3) { $QUIET } else { $quietNow }
    if (((Get-Date) - $script:lastActivity).TotalSeconds -ge $window -or ((Get-Date) - $started).TotalSeconds -ge $MAX) {
      Write-Output "[hook-watch] could not list ${RG}; standing down"
      exit 0
    }
    Start-Sleep -Seconds $POLL
    continue
  }
  $listFailures = 0
  # Resource names only: provisioning states are left out, because once the cluster runs, its floating-IP
  # reconciler keeps updating NICs, which would look like activity forever.
  $resources = @($resOut | Where-Object { $_ -is [string] -and $_ } | Sort-Object -Unique)
  # JSON, because the tag name needs quotes in a query and cmd.exe (az is az.cmd) mangles them.
  $vms = @((@($vmOut | Where-Object { $_ -is [string] }) -join "`n") | ConvertFrom-Json | ForEach-Object { $_ })
  $vmRows = @($vms | ForEach-Object { "$($_.name)`t$($_.power)" } | Sort-Object)
  $vmNames = @($vms | ForEach-Object { $_.name } | Sort-Object)

  # $tagged: node VMs this provider created. $nodes adds adopted ones, which carry no tag: every VM but
  # a provisioner, an untagged VM named *-provisioner.
  $tagged = @($vms | Where-Object { $_.tags -and $_.tags.'qq:node_id' }).Count
  $provisioners = @($vms | Where-Object { -not ($_.tags -and $_.tags.'qq:node_id') -and $_.name -match '-provisioner$' } | ForEach-Object { $_.name } | Sort-Object)
  $nodes = $vmNames.Count - $provisioners.Count
  if ($null -eq $first) {
    # What was here before this operation. That can include provisioners kept by failed ones: a retried
    # create leaves the old one in place, a scale deletes it before it launches its own.
    $first = @{}
    foreach ($r in $resources) { $first[$r] = $true }
    $old = $provisioners
    $peakTagged = $tagged
  }
  # An old provisioner that is gone is no longer old: the same name can come back as this operation's.
  $old = @($old | Where-Object { $provisioners -contains $_ })
  $added = @($resources | Where-Object { -not $first.ContainsKey($_) }).Count

  if ($tagged -gt $peakTagged) {
    Write-Output "[hook-watch] node VMs: $nodes created"
    $peakTagged = $tagged
  }
  if ($added -gt $peakAdded) { $peakAdded = $added }
  if (-not $script:current) {
    $script:current = [string](@($provisioners | Where-Object { $old -notcontains $_ }) | Select-Object -First 1)
    if ($script:current) { Write-Output '[hook-watch] provisioner VM created; it configures the cluster next' }
  }

  $hookLines = ''
  $unreadable = $false
  if ($TAGS) { foreach ($vm in $vmNames) {
    $log = Read-BootLog $RG $vm
    # Consecutive read failures per VM: only a log that keeps failing counts as unreadable.
    if ($null -eq $log -and -not $script:BootLogMissing) { $readFailures[$vm] = 1 + [int]$readFailures[$vm] } else { $readFailures[$vm] = 0 }
    if ($readFailures[$vm] -ge 3) { $unreadable = $true }
    if ($null -eq $log -and $script:BootLogMissing) { continue }
    if ($null -eq $log) {
      # Each reason once per VM, so a missing right is reported, not repeated every poll.
      if ($lastErr[$vm] -ne $script:BootLogErr) {
        $lastErr[$vm] = $script:BootLogErr
        Write-Output "[hook-watch] cannot read ${vm}'s boot log: $($script:BootLogErr)"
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
      Write-Output "[hook-watch] ${vm}: $line"
    }
  } }

  $fingerprint = ($resources -join "`n") + "`n" + ($vmRows -join "`n") + "`n" + $hookLines
  if ($fingerprint -ne $lastFingerprint) {
    $lastFingerprint = $fingerprint
    $script:lastActivity = Get-Date
  }

  Read-Status

  $rollback = ''
  if ($tagged -lt $peakTagged -and (-not $script:current -or $EXISTING -lt $NODE_COUNT)) {
    $rollback = "node VMs were removed ($nodes of $NODE_COUNT remain)"
  } elseif (-not $script:current -and $added -lt $peakAdded) {
    $rollback = "new resources are being removed from $RG"
  }
  # Azure can leave a resource out of one listing, so a rollback counts only when 3 polls in a row show it.
  if ($rollback) { $rollbackPolls++ } else { $rollbackPolls = 0 }
  if ($rollbackPolls -ge 3) {
    Write-Output "[hook-watch] ${rollback}: the operation is rolling back; standing down (the next apply runs this watch again)"
    exit 1
  }

  if ($script:current -and $provisioners -notcontains $script:current) {
    $gonePolls++
    if (-not $rollback -and $nodes -ge $NODE_COUNT -and ($script:completed -or $gonePolls -ge 2)) {
      Write-Output '[hook-watch] the provisioner VM was removed while the nodes remain: it finished; standing down'
      exit 0
    }
  } else { $gonePolls = 0 }

  # The outcome is certain to show, so silence means nothing yet: see the bash script's header.
  if (-not $script:current) { $hold = $peakAdded -gt 0 }
  else { $hold = $gonePolls -eq 0 -and -not $script:completed -and $script:statusOk -and $script:statusFailures -lt 10 }
  $quietNow = $QUIET
  # A boot log that keeps failing (a missing right, say) would hide every hook: no reason to wait longer.
  if ($TAGS -and -not $unreadable) { foreach ($tag in ($TAGS -split '\|')) { if (-not $seen.ContainsKey($tag)) { $quietNow = $UNSEEN_QUIET; break } } }
  # The provisioner's first statuses can take minutes: its VM boots, and Azure grants the right to read them.
  if ($script:current -and -not $script:statusOk) { $quietNow = $UNSEEN_QUIET }
  if (-not $hold -and ((Get-Date) - $script:lastActivity).TotalSeconds -ge $quietNow) {
    Write-Output "[hook-watch] nothing changed in $RG for ${quietNow}s; standing down"
    exit 0
  }
  if (((Get-Date) - $started).TotalSeconds -ge $MAX) {
    Write-Output "[hook-watch] provider timeout window (${MAX}s) reached; standing down -- VMs still waiting keep logging to their boot-diagnostics serial logs (tools/hooks/watch-hooks.ps1); the next apply runs this watch again"
    exit 1
  }

  # Statuses can last only seconds, so they are read more often than the group is listed.
  $waited = 0
  while ($waited -lt $POLL) {
    $step = [Math]::Min(10, $POLL - $waited)
    Start-Sleep -Seconds $step
    $waited += $step
    if ($waited -lt $POLL) { Read-Status }
  }
}
