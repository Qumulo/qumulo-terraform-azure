# Watch boot hooks during a deploy, from any PowerShell window (edition of
# watch-hooks.sh).
#
# Hooks write their progress to /dev/console as "[<hook_name>] message", so
# boot diagnostics captures it. Every 30s this prints each VM's newest hook
# line from its boot-diagnostics serial log. Run alongside terraform apply;
# Ctrl-C to stop watching.
#
# Prerequisites: az logged in (az login). Run from the deployment repo root
# (.\tools\hooks\watch-hooks.ps1) or from anywhere: when the working directory
# holds no Terraform workspace, the script changes to its own parent directory.
#
# Usage: watch-hooks.ps1 [-ResourceGroup <name>] [-Tags '<hook_name>|<hook_name>|...']
#   ResourceGroup  defaults to the resource_group_unique_name output
#   Tags           defaults to every "[...]" line, including the boot
#                  script's own [main] and [install_package] lines
param(
  [string]$ResourceGroup = '',
  [string]$Tags = '[a-z0-9_-]+'
)
$ErrorActionPreference = 'Continue'

if (-not (Test-Path .terraform) -and -not (Test-Path terraform.tfstate)) {
  Set-Location (Join-Path $PSScriptRoot '..\..')
}
if (-not $ResourceGroup) {
  $ResourceGroup = "$(& terraform output -raw resource_group_unique_name 2>$null)".Trim()
}
if (-not $ResourceGroup) {
  Write-Error 'No resource group recorded in Terraform outputs (mid-first-apply). Pass it: watch-hooks.ps1 -ResourceGroup <your resource_group_name value>'
  exit 1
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

$pattern = "\[($Tags)\][^\p{Cc}\\]{0,300}"
Write-Output "Watching boot-diagnostics logs in $ResourceGroup every 30s for [$Tags] lines (Ctrl-C to stop)"
while ($true) {
  $stamp = Get-Date -Format 'HH:mm:ss'
  $out = @(& az vm list -g $ResourceGroup --query '[].name' -o tsv 2>&1)
  if ($LASTEXITCODE -ne 0) {
    Write-Output "$stamp cannot list the VMs in ${ResourceGroup}: $(Get-AzReason @($out | ForEach-Object { "$_" }))"
    Start-Sleep -Seconds 30
    continue
  }
  $vms = @($out | Where-Object { $_ -is [string] -and $_ })
  if ($vms.Count -eq 0) {
    Write-Output "$stamp no VMs in $ResourceGroup yet"
  } else {
    foreach ($vm in $vms) {
      $log = Read-BootLog $ResourceGroup $vm
      if ($null -eq $log -and $script:BootLogMissing) { Write-Output "$stamp ${vm}: no boot log yet (the VM has just been created)"; continue }
      if ($null -eq $log) { Write-Output "$stamp ${vm}: cannot read its boot log: $($script:BootLogErr)"; continue }
      $matches = [regex]::Matches($log, $pattern)
      if ($matches.Count -gt 0) { $line = $matches[$matches.Count - 1].Value }
      else { $line = 'no hook lines (not reached, done long ago, or log rolled)' }
      Write-Output "$stamp ${vm}: $line"
    }
  }
  Start-Sleep -Seconds 30
}
