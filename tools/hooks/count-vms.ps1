# External data program for hooks-watch.tf, PowerShell edition of count-vms.sh: how
# many node VMs the deployment resource group holds at plan time. Reads
# {"resource_group": "..."} on stdin, prints {"count": "N"}. A missing group, a
# missing az CLI, or a logged-out az all count as 0 -- the watch then runs and
# reports the az problem itself.
$ErrorActionPreference = 'Continue'
$rg = $null
try { $rg = ([Console]::In.ReadToEnd() | ConvertFrom-Json).resource_group } catch { }
$count = 0
if ($rg -and (Get-Command az -ErrorAction SilentlyContinue)) {
  # Every VM but a provisioner kept by a failed operation: an untagged VM named *-provisioner. Only
  # nodes this provider created carry the tag. Read as JSON and counted here: on Windows az is az.cmd,
  # and cmd.exe mangles a query with parentheses or quotes.
  $out = @(& az vm list -g $rg --query '[].{name: name, tags: tags}' -o json 2>$null)
  if ($LASTEXITCODE -eq 0) {
    try {
      $vms = @(($out -join "`n") | ConvertFrom-Json | ForEach-Object { $_ })
      $count = @($vms | Where-Object { ($_.tags -and $_.tags.'qq:node_id') -or $_.name -notmatch '-provisioner$' }).Count
    } catch { }
  }
}
Write-Output ('{"count": "' + $count + '"}')
