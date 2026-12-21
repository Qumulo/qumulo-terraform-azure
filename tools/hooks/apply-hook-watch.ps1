# PowerShell edition of apply-hook-watch.sh, run by terraform_data.hook_watch
# (hooks-watch.tf) when hooks_watch_shell is "powershell" or "pwsh". Streams each
# VM's newest hook log line into `terraform apply` whenever it changes, so a boot
# script blocked in a pre_run or post_run hook is visible in the apply output.
# tools/hooks/watch-hooks.ps1 is the standalone equivalent for any other window.
#
# Hooks log to the serial console as "[<hook_name>] message", where hook_name is
# the hook's file name with dashes as underscores (hooks/readme.md, "Hook
# contract"). WATCH_TAGS is the |-separated list of the wired hooks' names.
#
# Environment: WATCH_RG, WATCH_TAGS, WATCH_NODE_COUNT, WATCH_EXISTING_VMS
# (required); WATCH_POLL_SECONDS (default 30), WATCH_QUIET_SECONDS (default
# 180), WATCH_UNSEEN_QUIET_SECONDS (default 600), WATCH_MAX_SECONDS (default
# 7200).
#
# Exits 0 whenever the apply may have succeeded, and 1 when the operation it
# watched rolled back or ran out the provider's window, so that Terraform records
# terraform_data.hook_watch as tainted and the next apply runs the watch again. A
# problem of the watch's own exits 0 and never fails a deploy. The stand-down
# rules are the bash script's: every node already exists; a rollback (this
# provider's node VMs gone, or resources gone while no VM exists, for 3 polls in a
# row, exit 1); the provisioner VM removed with WATCH_NODE_COUNT nodes still there
# (it finished), unless it was there from the start; nothing changed for
# WATCH_QUIET_SECONDS (WATCH_UNSEEN_QUIET_SECONDS until every wired hook has
# logged once, unless a boot log or the listing fails 3 polls in a row); or the
# provider's own timeout window WATCH_MAX_SECONDS (exit 1).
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
$POLL = [int](Get-EnvOr 'WATCH_POLL_SECONDS' 30)
$QUIET = [int](Get-EnvOr 'WATCH_QUIET_SECONDS' 180)
$UNSEEN_QUIET = [Math]::Max($QUIET, [int](Get-EnvOr 'WATCH_UNSEEN_QUIET_SECONDS' 600))
$MAX = [int](Get-EnvOr 'WATCH_MAX_SECONDS' 7200)

if (-not $RG -or -not $TAGS) {
  Write-Output '[hook-watch] WATCH_RG or WATCH_TAGS not set; nothing to watch'
  exit 0
}
if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
  Write-Output '[hook-watch] az CLI not found on this machine; apply-side hook watch disabled (tools/hooks/watch-hooks.ps1 still works from a machine with az)'
  exit 0
}
if ($EXISTING -ge $NODE_COUNT) {
  Write-Output "[hook-watch] all $NODE_COUNT nodes already exist in $RG; this apply boots no VM, nothing to watch"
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
$lastActivity = $started
$lastFingerprint = ''
$peakResources = 0
$peakTagged = 0
$peakProvisioners = 0
$oldProvisioner = $null
$rollbackPolls = 0
$listFailures = 0
$readFailures = @{}
# The quiet window in force, kept from the last poll for the polls whose listing fails.
$quietNow = $UNSEEN_QUIET
Write-Output "[hook-watch] watching boot logs in $RG for hook lines: $TAGS"

while ($true) {
  # Resource names only: while the provider is building, the set grows every
  # minute or so, and a rollback shrinks it. Provisioning states are left out --
  # once the cluster runs, its floating-IP reconciler keeps updating NICs, which
  # would look like activity forever.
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
    if (((Get-Date) - $lastActivity).TotalSeconds -ge $window -or ((Get-Date) - $started).TotalSeconds -ge $MAX) {
      Write-Output "[hook-watch] could not list ${RG}; standing down"
      exit 0
    }
    Start-Sleep -Seconds $POLL
    continue
  }
  $listFailures = 0
  $resOut = @($resOut | Where-Object { $_ -is [string] })
  # JSON, because the tag name needs quotes in a query and cmd.exe (az is az.cmd) mangles them.
  $vms = @((@($vmOut | Where-Object { $_ -is [string] }) -join "`n") | ConvertFrom-Json | ForEach-Object { $_ })
  $resources = @($resOut | Where-Object { $_ } | Sort-Object)
  $vmRows = @($vms | ForEach-Object { "$($_.name)`t$($_.power)" } | Sort-Object)
  $vmNames = @($vms | ForEach-Object { $_.name } | Sort-Object)

  $hookLines = ''
  $unreadable = $false
  foreach ($vm in $vmNames) {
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
  }

  $fingerprint = ($resources -join "`n") + "`n" + ($vmRows -join "`n") + "`n" + $hookLines
  if ($fingerprint -ne $lastFingerprint) {
    $lastFingerprint = $fingerprint
    $lastActivity = Get-Date
  }
  $resourceCount = $resources.Count
  $vmCount = $vmNames.Count

  # $tagged: node VMs this provider created. $nodes adds adopted ones, which carry no tag: every VM but
  # the provisioner, an untagged VM named *-provisioner.
  $tagged = @($vms | Where-Object { $_.tags -and $_.tags.'qq:node_id' }).Count
  $provisioners = @($vms | Where-Object { -not ($_.tags -and $_.tags.'qq:node_id') -and $_.name -match '-provisioner$' }).Count
  $nodes = $vmCount - $provisioners
  # A provisioner here at the first poll was kept by an earlier failed operation. The provider deletes
  # it before launching its own, so its removal does not end the watch.
  if ($null -eq $oldProvisioner) { $oldProvisioner = $provisioners }
  $rollback = ''
  if ($tagged -lt $peakTagged) {
    $rollback = "node VMs were removed ($nodes of $NODE_COUNT remain)"
  } elseif ($vmCount -eq 0 -and $resourceCount -lt $peakResources) {
    $rollback = "resources are being removed from $RG before any VM booted"
  }
  # Azure can leave a resource out of one listing, so a rollback counts only when 3 polls in a row show it.
  if ($rollback) { $rollbackPolls++ } else { $rollbackPolls = 0 }
  if ($rollbackPolls -ge 3) {
    Write-Output "[hook-watch] ${rollback}: the operation is rolling back; standing down (the next apply runs this watch again)"
    exit 1
  }
  if ($provisioners -lt $peakProvisioners) {
    if ($oldProvisioner -gt 0) {
      $oldProvisioner = 0
      $peakProvisioners = $provisioners
    } elseif (-not $rollback -and $nodes -ge $NODE_COUNT) {
      Write-Output '[hook-watch] the provisioner VM was removed while the nodes remain: it finished; standing down'
      exit 0
    }
  }
  if ($resourceCount -gt $peakResources) { $peakResources = $resourceCount }
  if ($tagged -gt $peakTagged) { $peakTagged = $tagged }
  if ($provisioners -gt $peakProvisioners) { $peakProvisioners = $provisioners }

  # Until every wired hook has logged once, VMs can sit for minutes with nothing changing before a
  # hook starts (a post_run hook, or a provisioner hook during cluster formation): wait longer.
  # Not when a boot log keeps failing (a missing right, say): that would hide every hook.
  $quietNow = $QUIET
  if (-not $unreadable) { foreach ($tag in ($TAGS -split '\|')) { if (-not $seen.ContainsKey($tag)) { $quietNow = $UNSEEN_QUIET; break } } }
  if (((Get-Date) - $lastActivity).TotalSeconds -ge $quietNow) {
    Write-Output "[hook-watch] nothing changed in $RG for ${quietNow}s; standing down"
    exit 0
  }
  if (((Get-Date) - $started).TotalSeconds -ge $MAX) {
    Write-Output "[hook-watch] provider timeout window (${MAX}s) reached; standing down -- VMs still waiting keep logging to their boot-diagnostics serial logs (tools/hooks/watch-hooks.ps1); the next apply runs this watch again"
    exit 1
  }
  Start-Sleep -Seconds $POLL
}
