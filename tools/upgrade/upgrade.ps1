<#
.SYNOPSIS
Carry an existing deployment's settings into a newly downloaded release of this wrapper.

.DESCRIPTION
Most people upgrade by downloading the new release's archive, unpacking it next to the old
checkout, and moving over. This script does the moving: it reads the variable values and the
backend settings the old checkout uses and writes them into the new checkout, in place. It
changes nothing in Azure and never runs init, plan or apply: review the result, then run
terraform init and terraform plan yourself, and read the plan before you apply.

Usage:
  tools/upgrade/upgrade.ps1 -From <old checkout> [-To <new checkout>] [-VarFile <file>[,<file>...]]
                            [-DryRun] [-Force]
  tools/upgrade/upgrade.ps1 -From <legacy azure-terraform-cnq checkout> -CoreVersion <x.y.z>
                            [-LegacyState <file>] [-LegacyStorageState <file>] [-DryRun] [-Force]
  tools/upgrade/upgrade.ps1 -InPlace [-Checkout <checkout>] [-FromRef <git ref>] [-Ref <git ref>]
                            [-VarFile <file>[,<file>...]] [-DryRun]

In place (-InPlace), for a git clone of this wrapper that you have already moved to the new
release yourself (git pull, checkout or merge), keeping your own terraform.tfvars and backend.tf:
the script reads the release's own terraform.tfvars and backend.tf from git (the tag -Ref names,
else the latest tag behind HEAD, fetching tags once when it is missing), carries the values your
local files set into them, and writes them back in place. Values equal to the release's default are
left out, and renamed and removed variables are handled as with -From. If any release changed the
default of a variable that you don't set, the script stops and asks for the release you were on before
(-FromRef). It then reads that release's defaults from git and keeps the old value, with a comment, so
the upgrade itself changes nothing. Your previous files are kept
as *.pre-upgrade-<time> and the release's as terraform.tfvars.release; tools/least-privilege is
handled the same way when its terraform.tfvars differs from the release's. A backend block of the
release's type gets your attribute values; any other backend.tf is left as it is, with a warning.
It refuses a file that still has git conflict markers, never runs a git command that changes
HEAD, the index, branches or stashes, and touches no state, hooks or keys. Rerunning it is safe.

What it carries, for releases v1.4.3 to v1.4.6 of this wrapper:
  - Every variable you set, in terraform.tfvars, *.auto.tfvars, their .json forms and -VarFile
    files, written into the new checkout's terraform.tfvars. Values equal to the old default are
    left out, so you get the new release's defaults. Renamed variables are renamed; removed ones
    are reported. A value that only a TF_VAR_ environment variable supplies is used for the checks
    but not written: keep it in your environment. The release's example terraform.tfvars is kept
    as terraform.tfvars.release.
  - backend.tf, unchanged (the release's own is kept as backend.tf.release), and any other .tf
    file you added that holds a backend or cloud block.
  - Local state (terraform.tfstate, its backup and terraform.tfstate.d) when no backend is set, or
    the state file of a local backend with its own path.
  - Files your variables point to by a relative path (hook scripts under hooks/, an SSH public key)
    that the new checkout doesn't have.
  - The same for tools/least-privilege, when you use it. It is read the way its README runs it:
    the wrapper's var files first, then its own; only what its own files change is written there.
It reports, and does not copy: release files you edited, other files you added, and the
Terraform workspace you had selected.

A legacy azure-terraform-cnq checkout (v1.0.0 to v1.3.3) moves to the wrapper only through an
import of the running cluster, which you run yourself. The script writes the wrapper's
terraform.tfvars for that cluster, taking each value from the legacy state where the state records
it (names, resource groups, VM size and count, zones, subnet, Key Vault, password secret, floating
IPs, NSG sources, identities) and from the legacy tfvars otherwise. Every legacy setting is either
carried, or named in the output. The script ends with the import steps for that cluster;
they are also in README.md, under "From the legacy azure-terraform-cnq module". The legacy
backend is never carried: the wrapper needs a state of its own.

Needs: Windows PowerShell 5.1 (built into Windows) or PowerShell 7, terraform 1.12 or later. Run
it with -ExecutionPolicy Bypass as in the examples: Windows refuses unsigned scripts from a
downloaded release otherwise. Exit: 0 done; 1 usage, a refusal or a
failure; 2 written, but the new release's variable checks reject a value (fix it before running
plan).

This is the PowerShell port of tools/upgrade/upgrade.sh; the two behave the same and recognise
each other's output.

.PARAMETER From
The checkout you deploy from today (the directory holding its terraform.tfvars).

.PARAMETER To
The new, unpacked release; defaults to the checkout this script belongs to.

.PARAMETER VarFile
The var files you pass to terraform with -var-file (e.g. prod.tfvars), as a list in the order you
pass them: -VarFile a.tfvars,b.tfvars (PowerShell takes a parameter only once). Terraform loads
terraform.tfvars and *.auto.tfvars by itself; any other .tfvars in the old checkout is reported,
not read.

.PARAMETER DryRun
Report what would change, write nothing.

.PARAMETER Force
Write even over a new checkout this script already filled in; local state already in the new
checkout is moved aside (*.pre-upgrade-<time>), never deleted.

.PARAMETER InPlace
Update the git work tree -Checkout names (default: the checkout this script belongs to) in place,
from the release's files at -Ref; see the description.

.PARAMETER Checkout
With -InPlace: the git work tree to update; defaults to the checkout this script belongs to.

.PARAMETER FromRef
With -InPlace: the release's tag (or any commit) the checkout was on before your git update, e.g.
v1.4.5; needed only when the script asks. 'git reflog' shows where it was.

.PARAMETER Ref
With -InPlace: the release's tag (or any commit) to take the release's files from; defaults to the
latest tag behind HEAD.

.PARAMETER CoreVersion
Legacy only: the Qumulo Core version the cluster runs now (read it from the cluster's web UI or
API); anything older than 7.9.2 is refused.

.PARAMETER LegacyState
Legacy only: the legacy compute root's state, from 'terraform state pull' in the legacy checkout;
defaults to its terraform.tfstate when the state is local.

.PARAMETER LegacyStorageState
Legacy only: the same for persistent-storage/ (optional; adds the soft capacity limit, storage
replication type and storage lock to the checks).

.EXAMPLE
powershell -ExecutionPolicy Bypass -File .\tools\upgrade\upgrade.ps1 -From ..\qumulo-terraform-azure-1.4.4

.EXAMPLE
powershell -ExecutionPolicy Bypass -File .\tools\upgrade\upgrade.ps1 -From ..\azure-terraform-cnq -CoreVersion 7.10.0.1

.EXAMPLE
powershell -ExecutionPolicy Bypass -File .\tools\upgrade\upgrade.ps1 -InPlace
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$From = '',
    [string]$To = '',
    [string[]]$VarFile = @(),
    [switch]$DryRun,
    [switch]$Force,
    [string]$CoreVersion = '',
    [string]$LegacyState = '',
    [string]$LegacyStorageState = '',
    [switch]$InPlace,
    [string]$Checkout = '',
    [string]$Ref = '',
    [string]$FromRef = ''
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 1.0
$PSNativeCommandUseErrorActionPreference = $false
# Windows PowerShell 5.1 (the one every Windows machine has) and PowerShell 7 both run this script.
# $IsWindows exists only in PowerShell 6 and later; Windows PowerShell runs only on Windows.
$OnWindows = ($PSVersionTable.PSEdition -ne 'Core') -or [bool](Get-Variable -Name IsWindows -ValueOnly -ErrorAction SilentlyContinue)

$me = Split-Path -Leaf $PSCommandPath
$here = $PSScriptRoot
$releases = Join-Path $here 'releases'
# The same marker as upgrade.sh, so each recognises a file the other wrote.
$marker = '# Written by tools/upgrade/upgrade.sh'
$Utf8NoBom = [System.Text.UTF8Encoding]::new($false)

$script:Warnings = [System.Collections.Generic.List[string]]::new()
$script:Dry = [bool]$DryRun
$script:ForceMode = [bool]$Force
$script:Core = $CoreVersion
# Full paths of -LegacyState and -LegacyStorageState ('' when not given).
$script:LegacyStatePath = ''
$script:LegacyStorageStatePath = ''
$script:Tmp = $null
$script:TfPath = $null
$script:Rc = 0
# Full paths of the -VarFile files, in order.
$script:ExtraFiles = [System.Collections.Generic.List[string]]::new()
# TF_VAR_ names kept by Invoke-Tf -Clean: required values that only the environment supplies.
$script:EnvPass = [System.Collections.Generic.List[string]]::new()
# Variable names whose value only a TF_VAR_ supplies (used, never written), in the order found.
$script:EnvOnly = [System.Collections.Generic.List[string]]::new()
# The full output of the last probe apply that failed (bash: $tmp/last-probe-error.log).
$script:LastProbeError = $null
# Errors of the last probe run with -Capture (bash: read_set's 2>"$tmp/probe.err").
$script:ProbeErr = ''
# -InPlace: the git work tree, git itself, the release's ref, the old release's ref (-FromRef),
# whether tags were fetched, and the time stamp of the *.pre-upgrade-<stamp> copies.
$script:CheckoutDir = ''
$script:GitPath = $null
$script:RefName = ''
$script:FromRefName = ''
$script:Fetched = $false
$script:InPlaceStamp = ''

# Leaving the script: die and the like throw this, the top level turns it into the exit code.
function Stop-Upgrade([int]$Code, [string]$Message) {
    if ($Message) { [Console]::Error.WriteLine("${me}: $Message") }
    $ex = [System.Exception]::new('cnq-upgrade-exit')
    $ex.Data['cnq-upgrade-exit'] = $Code
    throw $ex
}
function die([string]$Message) { Stop-Upgrade 1 $Message }
function say([string]$Message = '') { Write-Host -Object $Message }
function warn([string]$Message) {
    $script:Warnings.Add($Message)
    [Console]::Error.WriteLine("WARNING: $Message")
}

# --- Small file helpers -------------------------------------------------------------------------
# [IO.Path]::Join semantics (a separator between, none doubled, a rooted B still appended), which
# .NET Framework lacks.
function PathJoin([string]$A, [string]$B) {
    if ($A -ceq '') { return $B }
    if ($B -ceq '') { return $A }
    $seps = [char[]]@([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
    if ($seps -contains $A[$A.Length - 1] -or $seps -contains $B[0]) { return $A + $B }
    return $A + [IO.Path]::DirectorySeparatorChar + $B
}
# The same directory under another name (a link, a junction). Windows: a variables.tf held open for one
# name can't be opened by the other.
function Test-SameDir([string]$A, [string]$B) {
    if (-not $OnWindows) { & (Get-Command test -CommandType Application | Select-Object -First 1).Source $A -ef $B; return ($LASTEXITCODE -eq 0) }
    $fa = PathJoin $A 'variables.tf'; $fb = PathJoin $B 'variables.tf'
    if (-not ([IO.File]::Exists($fa) -and [IO.File]::Exists($fb))) { return $false }
    $held = [IO.File]::Open($fa, 'Open', 'Read', 'None')
    try { [IO.File]::Open($fb, 'Open', 'Read', 'None').Dispose(); return $false } catch [IO.IOException] { return $true } finally { $held.Dispose() }
}
function Test-Exists([string]$P) { return ([IO.File]::Exists($P) -or [IO.Directory]::Exists($P)) }
# A regular file, following symbolic links (what [ -f ] and find -L -type f accept).
function Test-FileFollow([string]$P) {
    if (-not [IO.File]::Exists($P)) { return $false }
    $fi = [IO.FileInfo]::new($P)
    if (($fi.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) { return $true }
    if ($null -eq $fi.PSObject.Methods['ResolveLinkTarget']) {
        # .NET Framework: File.Exists already followed the link; a link to a directory isn't a file.
        return -not [IO.Directory]::Exists($P)
    }
    try { $t = $fi.ResolveLinkTarget($true) } catch { return $false }
    return ($null -ne $t -and $t.Exists -and -not ($t -is [IO.DirectoryInfo]))
}
# File.Move with overwrite, which .NET Framework lacks: the destination file goes first.
function Move-FileOver([string]$Src, [string]$Dst) {
    if ([IO.File]::Exists($Dst)) { [IO.File]::Delete($Dst) }
    [IO.File]::Move($Src, $Dst)
}
# mv <path> <path.something>: renames a file, link or directory.
function Move-Aside([string]$Src, [string]$Dst) {
    if ([IO.Directory]::Exists($Src) -and -not [IO.File]::Exists($Src)) { [IO.Directory]::Move($Src, $Dst) }
    else { Move-FileOver $Src $Dst }
}
function Write-Utf8([string]$Path, [string]$Text) { [IO.File]::WriteAllText($Path, $Text, $Utf8NoBom) }
function Get-Sha256([string]$P) { return (Get-FileHash -LiteralPath $P -Algorithm SHA256).Hash.ToLowerInvariant() }
# The manifests hold the sums of LF files. Git for Windows checks text files out with CRLF.
function Get-Sha256Lf([string]$P) {
    $latin1 = [Text.Encoding]::GetEncoding(28591)
    $bytes = $latin1.GetBytes($latin1.GetString([IO.File]::ReadAllBytes($P)).Replace("`r", ''))
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '').ToLowerInvariant() } finally { $sha.Dispose() }
}
function Test-SameFile([string]$A, [string]$B) {
    if (-not ([IO.File]::Exists($A) -and [IO.File]::Exists($B))) { return $false }
    if ([IO.FileInfo]::new($A).Length -ne [IO.FileInfo]::new($B).Length) { return $false }
    return ((Get-Sha256 $A) -ceq (Get-Sha256 $B))
}
# Copies a file keeping its mode (File.Copy does on Linux and macOS) and modification time.
function Copy-FilePreserve([string]$Src, [string]$Dst) {
    [IO.File]::Copy($Src, $Dst, $true)
    try { [IO.File]::SetLastWriteTimeUtc($Dst, [IO.File]::GetLastWriteTimeUtc($Src)) } catch { }
}
function Copy-Tree([string]$Src, [string]$Dst) {
    $null = [IO.Directory]::CreateDirectory($Dst)
    foreach ($f in [IO.Directory]::GetFiles($Src)) { Copy-FilePreserve $f (PathJoin $Dst ([IO.Path]::GetFileName($f))) }
    foreach ($d in [IO.Directory]::GetDirectories($Src)) { Copy-Tree $d (PathJoin $Dst ([IO.Path]::GetFileName($d))) }
}
# Only the owner may read a written tfvars (it can hold secrets). On Windows that means an ACL with
# inheritance cut and access for the current user and SYSTEM only: a checkout outside the user profile
# (C:\work, a shared drive) otherwise inherits read access for every user of the machine.
function Set-PrivateMode([string]$Path) {
    if ($OnWindows) {
        try {
            $acl = [Security.AccessControl.FileSecurity]::new()
            $acl.SetAccessRuleProtection($true, $false)
            foreach ($sid in @([Security.Principal.WindowsIdentity]::GetCurrent().User, [Security.Principal.SecurityIdentifier]::new('S-1-5-18'))) {
                $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid, 'FullControl', 'Allow'))
            }
            $fi = [IO.FileInfo]::new($Path)
            if ($null -ne $fi.PSObject.Methods['SetAccessControl']) { $fi.SetAccessControl($acl) }
            else { [IO.FileSystemAclExtensions]::SetAccessControl($fi, $acl) }
        } catch {
            warn "could not restrict access to ${Path}: $($_.Exception.Message). It can hold secrets: restrict it yourself."
        }
        return
    }
    $chmod = Get-Command chmod -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $chmod) { return }
    & $chmod.Source 600 $Path | Out-Null
}
function Get-SortedFiles([string]$Dir) {
    $all = [IO.Directory]::GetFiles($Dir)
    [Array]::Sort($all, [StringComparer]::Ordinal)
    foreach ($f in $all) { $f }
}
function Get-FullDir([string]$P) {
    if ($P -ceq '~' -or $P.StartsWith('~/', [StringComparison]::Ordinal) -or $P.StartsWith('~\', [StringComparison]::Ordinal)) {
        $P = $HOME + $P.Substring(1)
    }
    # GetFullPath(path, base) is .NET Core only; a relative path is joined to the current directory.
    if (-not [IO.Path]::IsPathRooted($P)) { $P = PathJoin (Get-Location -PSProvider FileSystem).ProviderPath $P }
    $full = [IO.Path]::GetFullPath($P)
    $root = [IO.Path]::GetPathRoot($full)
    while ($full.Length -gt $root.Length -and
        ($full.EndsWith([IO.Path]::DirectorySeparatorChar) -or $full.EndsWith([IO.Path]::AltDirectorySeparatorChar))) {
        $full = $full.Substring(0, $full.Length - 1)
    }
    return $full
}
function New-TmpName([string]$Prefix, [string]$Suffix = '') {
    return (PathJoin $script:Tmp ($Prefix + '.' + [IO.Path]::GetRandomFileName().Replace('.', '') + $Suffix))
}
# Removes the temp dir. Links in the probe dirs are removed first, so a recursive delete can never
# reach what they point to.
function Remove-TempDir {
    $t = $script:Tmp
    if (-not $t -or -not [IO.Directory]::Exists($t)) { return }
    try {
        if ($OnWindows) {
            foreach ($pd in [IO.Directory]::GetDirectories($t)) {
                foreach ($e in [IO.Directory]::GetFileSystemEntries($pd)) {
                    $attr = [int][IO.File]::GetAttributes($e)
                    if (($attr -band [int][IO.FileAttributes]::ReparsePoint) -ne 0) {
                        if (($attr -band [int][IO.FileAttributes]::Directory) -ne 0) { [IO.Directory]::Delete($e, $false) } else { [IO.File]::Delete($e) }
                    }
                }
            }
            foreach ($f in [IO.Directory]::GetFiles($t, '*', [IO.SearchOption]::AllDirectories)) {
                [IO.File]::SetAttributes($f, [IO.FileAttributes]::Normal)
            }
            [IO.Directory]::Delete($t, $true)
        } else {
            & rm -rf -- $t | Out-Null
        }
    } catch {
        [Console]::Error.WriteLine("${me}: could not remove $t; delete it yourself (it may hold secrets).")
    }
}

# --- JSON ---------------------------------------------------------------------------------------
# Values are kept as: $null, [bool], [string], [JNum] (a number's JSON text), [JArr], and
# case-sensitive ordered dictionaries for objects. Windows PowerShell 5.1's ConvertFrom-Json reads
# the text (it keeps date-like strings as strings and decimals as written, such as 0.10); its result
# is converted to these types. PowerShell 7's makes dates of date-like strings, so every string goes
# through it with a "~" in front. Objects whose keys differ only in case are refused by ConvertFrom-Json.
class JNum {
    [string]$Raw
    JNum([string]$raw) { $this.Raw = $raw }
}
class JArr {
    [System.Collections.Generic.List[object]]$Items
    JArr() { $this.Items = [System.Collections.Generic.List[object]]::new() }
}
function New-JObj { return [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal) }
function Get-JKeys($Obj) { foreach ($k in $Obj.PSBase.Keys) { $k } }
function New-JStrArr([string[]]$Values) {
    $a = [JArr]::new()
    foreach ($v in $Values) { $a.Items.Add($v) }
    return $a
}
function ConvertFrom-JValue($V) {
    if ($null -eq $V -or $V -is [bool]) { return $V }
    if ($V -is [string]) { return $V.Substring(1) }
    if ($V -is [System.Management.Automation.PSCustomObject]) {
        $o = New-JObj
        foreach ($p in $V.PSObject.Properties) { $o[$p.Name.Substring(1)] = ConvertFrom-JValue $p.Value }
        return $o
    }
    if ($V -is [object[]]) {
        $a = [JArr]::new()
        foreach ($x in $V) { $a.Items.Add((ConvertFrom-JValue $x)) }
        return $a
    }
    $inv = [Globalization.CultureInfo]::InvariantCulture
    if ($V -is [double]) { return [JNum]::new($V.ToString('R', $inv)) }
    if ($V -is [decimal] -or $V -is [int] -or $V -is [long]) { return [JNum]::new($V.ToString($null, $inv)) }
    throw "internal error: unexpected JSON value type $($V.GetType().FullName)"
}
function ConvertFrom-JText([string]$Text) {
    $Text = [regex]::Replace($Text, '"((?>[^"\\]+|\\.)*)"', '"~$1"')
    # -InputObject keeps a top-level array as one value instead of sending its items down the pipeline.
    return (ConvertFrom-JValue (ConvertFrom-Json -InputObject $Text))
}

# A JSON string as jq writes it: only quotes, backslashes and control characters are escaped.
function ConvertTo-JString([string]$S) {
    $sb = [System.Text.StringBuilder]::new()
    $null = $sb.Append('"')
    foreach ($ch in $S.ToCharArray()) {
        $c = [int]$ch
        if ($c -eq 34) { $null = $sb.Append('\"') }
        elseif ($c -eq 92) { $null = $sb.Append('\\') }
        elseif ($c -eq 8) { $null = $sb.Append('\b') }
        elseif ($c -eq 9) { $null = $sb.Append('\t') }
        elseif ($c -eq 10) { $null = $sb.Append('\n') }
        elseif ($c -eq 12) { $null = $sb.Append('\f') }
        elseif ($c -eq 13) { $null = $sb.Append('\r') }
        elseif ($c -lt 32 -or $c -eq 127) { $null = $sb.Append('\u' + $c.ToString('x4')) }
        else { $null = $sb.Append($ch) }
    }
    $null = $sb.Append('"')
    return $sb.ToString()
}
# Compact JSON (jq -c).
function ConvertTo-JText($V) {
    if ($null -eq $V) { return 'null' }
    if ($V -is [bool]) { if ($V) { return 'true' } else { return 'false' } }
    if ($V -is [JNum]) { return $V.Raw }
    if ($V -is [string]) { return (ConvertTo-JString $V) }
    if ($V -is [JArr]) {
        $parts = @(foreach ($x in $V.Items) { ConvertTo-JText $x })
        return ('[' + ($parts -join ',') + ']')
    }
    if ($V -is [System.Collections.IDictionary]) {
        $parts = @(foreach ($k in @(Get-JKeys $V)) { (ConvertTo-JString $k) + ':' + (ConvertTo-JText ($V[$k])) })
        return ('{' + ($parts -join ',') + '}')
    }
    throw "internal error: unexpected value type $($V.GetType().FullName)"
}
# jq -r: a string as is, anything else as compact JSON. Also what jq's "\(...)" inserts.
function Get-JRaw($V) {
    if ($V -is [string]) { return $V }
    return (ConvertTo-JText $V)
}
function Test-JTruthy($V) {
    if ($null -eq $V) { return $false }
    if ($V -is [bool]) { return $V }
    return $true
}
# jq's a // b.
function Get-JAlt($A, $B) {
    if (Test-JTruthy $A) { return $A }
    return $B
}
function Test-JEqual($X, $Y) {
    if ($null -eq $X -or $null -eq $Y) { return ($null -eq $X -and $null -eq $Y) }
    if ($X -is [bool]) { return ($Y -is [bool] -and $X -eq $Y) }
    if ($X -is [string]) { return ($Y -is [string] -and [string]::Equals($X, $Y, [StringComparison]::Ordinal)) }
    if ($X -is [JNum]) {
        if (-not ($Y -is [JNum])) { return $false }
        $inv = [Globalization.CultureInfo]::InvariantCulture
        return ([double]::Parse($X.Raw, $inv) -eq [double]::Parse($Y.Raw, $inv))
    }
    if ($X -is [JArr]) {
        if (-not ($Y -is [JArr])) { return $false }
        if ($X.Items.Count -ne $Y.Items.Count) { return $false }
        for ($i = 0; $i -lt $X.Items.Count; $i++) {
            if (-not (Test-JEqual ($X.Items[$i]) ($Y.Items[$i]))) { return $false }
        }
        return $true
    }
    if ($X -is [System.Collections.IDictionary]) {
        if (-not ($Y -is [System.Collections.IDictionary])) { return $false }
        if ($X.PSBase.Count -ne $Y.PSBase.Count) { return $false }
        foreach ($k in @(Get-JKeys $X)) {
            if (-not $Y.Contains($k)) { return $false }
            if (-not (Test-JEqual ($X[$k]) ($Y[$k]))) { return $false }
        }
        return $true
    }
    return $false
}
# jq's length, as a number.
function Get-JLength($V) {
    if ($null -eq $V) { return [JNum]::new('0') }
    if ($V -is [JArr]) { return [JNum]::new([string]($V.Items.Count)) }
    if ($V -is [System.Collections.IDictionary]) { return [JNum]::new([string]($V.PSBase.Count)) }
    if ($V -is [string]) {
        $n = 0
        foreach ($ch in $V.ToCharArray()) { if (-not [char]::IsLowSurrogate($ch)) { $n++ } }
        return [JNum]::new([string]$n)
    }
    if ($V -is [JNum]) {
        $r = $V.Raw
        if ($r.StartsWith('-', [StringComparison]::Ordinal)) { $r = $r.Substring(1) }
        return [JNum]::new($r)
    }
    die "internal error: a boolean has no length"
}
# Every string in a value, depth first (jq's .. | strings).
function Get-JStrings($V) {
    if ($V -is [string]) { $V; return }
    if ($V -is [JArr]) { foreach ($x in $V.Items) { Get-JStrings $x }; return }
    if ($V -is [System.Collections.IDictionary]) { foreach ($k in @(Get-JKeys $V)) { Get-JStrings ($V[$k]) } }
}

# --- Terraform as the parser -------------------------------------------------------------------
# A probe is a throwaway root module holding only a variables.tf and one output that returns every
# variable. Applying it with the user's var files makes Terraform itself read them (HCL or JSON,
# any file), apply defaults and types, and run the variable validations; nothing leaves this
# machine. TF_VAR_* and TF_CLI_ARGS* are removed so the result reflects the files alone.
function Get-VarNames([string]$Vtf) {
    foreach ($line in [IO.File]::ReadAllLines($Vtf)) {
        $m = [regex]::Match($line, '^variable[ \t\n\r\f\v]+"([A-Za-z0-9_]+)"')
        if ($m.Success) { $m.Groups[1].Value }
    }
}
# Variables with no default: a top-level "default =" line inside the block (blocks end at a "}" in
# column 1, as terraform fmt writes them).
function Get-VarRequired([string]$Vtf) {
    $n = ''; $d = $false; $inblk = $false
    foreach ($line in [IO.File]::ReadAllLines($Vtf)) {
        if ($line -cmatch '^variable[ \t\n\r\f\v]+"') {
            $fields = [regex]::Split($line.Trim(), '[ \t]+')
            if ($fields.Count -ge 2) { $n = $fields[1].Replace('"', '') } else { $n = '' }
            $d = $false; $inblk = $true
            continue
        }
        if ($inblk -and $line -cmatch '^[ \t\n\r\f\v]+default[ \t\n\r\f\v]*=') { $d = $true }
        if ($inblk -and $line -cmatch '^}') {
            if (-not $d) { $n }
            $inblk = $false
        }
    }
}

# One argument for a Windows command line, quoted the way CommandLineToArgvW (and Go) split it back.
# .NET Framework's ProcessStartInfo has only the single Arguments string.
function ConvertTo-WinArg([string]$A) {
    if ($A -cne '' -and $A -notmatch '[\s"]') { return $A }
    $sb = [System.Text.StringBuilder]::new('"')
    $bs = 0
    foreach ($ch in $A.ToCharArray()) {
        if ($ch -eq [char]'\') { $bs++; continue }
        if ($ch -eq [char]'"') { $null = $sb.Append([char]92, 2 * $bs + 1).Append('"') }
        else { $null = $sb.Append([char]92, $bs).Append($ch) }
        $bs = 0
    }
    $null = $sb.Append([char]92, 2 * $bs).Append('"')
    return $sb.ToString()
}

# Runs terraform and returns its exit code and output. -Clean removes TF_VAR_*, TF_CLI_ARGS*,
# TF_WORKSPACE, TF_DATA_DIR and TF_LOG* from the environment for this one run (and restores them),
# except the TF_VAR_ names in $script:EnvPass.
$TfEnvPattern = '^(TF_VAR_|TF_CLI_ARGS|TF_WORKSPACE$|TF_DATA_DIR$|TF_LOG)'
function Invoke-Tf([string[]]$TfArgs, [switch]$Clean) {
    $saved = [System.Collections.Generic.List[object]]::new()
    if ($Clean) {
        $names = @(foreach ($entry in [Environment]::GetEnvironmentVariables().GetEnumerator()) { [string]$entry.Key })
        foreach ($name in $names) {
            if ($OnWindows) { $pass = $script:EnvPass -contains $name } else { $pass = $script:EnvPass -ccontains $name }
            if ($pass) { continue }
            if ($name -cmatch $TfEnvPattern -or ($OnWindows -and $name -match $TfEnvPattern)) {
                $saved.Add(@($name, [Environment]::GetEnvironmentVariable($name)))
                # A plain $null becomes an empty string, which .NET 9 (PowerShell 7.5) keeps as a value.
                [Environment]::SetEnvironmentVariable($name, [NullString]::Value)
            }
        }
        foreach ($name in @('CHECKPOINT_DISABLE', 'TF_IN_AUTOMATION')) {
            $saved.Add(@($name, [Environment]::GetEnvironmentVariable($name)))
            [Environment]::SetEnvironmentVariable($name, '1')
        }
    }
    try {
        $psi = [System.Diagnostics.ProcessStartInfo]::new($script:TfPath)
        if ($null -ne $psi.PSObject.Properties['ArgumentList']) { foreach ($arg in $TfArgs) { $psi.ArgumentList.Add($arg) } }
        else { $psi.Arguments = (@($TfArgs | ForEach-Object { ConvertTo-WinArg $_ }) -join ' ') }
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = $Utf8NoBom
        $psi.StandardErrorEncoding = $Utf8NoBom
        $proc = [System.Diagnostics.Process]::Start($psi)
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        $proc.WaitForExit()
        return [pscustomobject]@{ Code = $proc.ExitCode; Out = $outTask.Result; Err = $errTask.Result }
    } finally {
        foreach ($pair in $saved) {
            if ($null -eq $pair[1]) { $value = [NullString]::Value } else { $value = $pair[1] }
            [Environment]::SetEnvironmentVariable([string]$pair[0], $value)
        }
    }
}

# Puts <Target> into the probe dir as <Link>. Symbolic links on Linux and macOS; on Windows, where
# those need privileges, a copy for files and a junction for directories.
function Add-ProbeLink([string]$Target, [string]$Link) {
    $isDir = [IO.Directory]::Exists($Target)
    if (-not $OnWindows) {
        if ($isDir) { $null = [IO.Directory]::CreateSymbolicLink($Link, $Target) } else { $null = [IO.File]::CreateSymbolicLink($Link, $Target) }
        return
    }
    try {
        if ($isDir) {
            try { $null = New-Item -ItemType Junction -Path $Link -Target $Target } catch { Copy-Tree $Target $Link }
        } else {
            Copy-FilePreserve $Target $Link
        }
    } catch { }
}

# Where a probe's errors go: stderr, $script:ProbeErr (-Capture), or nowhere (-Quiet).
function Write-ProbeErr([string]$Text, [bool]$Quiet, [bool]$Capture) {
    if ($Quiet) { return }
    if ($Capture) { $script:ProbeErr += $Text } else { [Console]::Error.Write($Text) }
}

# Invoke-Probe <variables.tf> <base dir> [var files]: the variables' values as a dictionary, or
# $null after printing Terraform's errors. Relative paths in the values (an SSH key, hook scripts)
# resolve against <base dir>, as they do when Terraform runs there: the probe links to everything
# in it except Terraform's own files. A failed apply's whole output is kept in
# $script:LastProbeError (for Get-MissingRequired), -Quiet or not; each probe clears it first.
function Invoke-Probe {
    param([string]$Vtf, [string]$Base, [string[]]$VarFiles = @(), [switch]$Quiet, [switch]$Capture)
    if ($Capture) { $script:ProbeErr = '' }
    $script:LastProbeError = $null
    $q = [bool]$Quiet
    $cap = [bool]$Capture
    $d = New-TmpName 'probe'
    $null = [IO.Directory]::CreateDirectory($d)
    [IO.File]::Copy($Vtf, (PathJoin $d 'variables.tf'))
    foreach ($e in [IO.Directory]::GetFileSystemEntries($Base)) {
        $name = [IO.Path]::GetFileName($e)
        if ($name.StartsWith('..', [StringComparison]::Ordinal)) { continue }
        if (-not (Test-Exists $e)) { continue }
        if ($name -clike '*.tf' -or $name -clike '*.tf.json' -or $name -clike '*.tfvars' -or $name -clike '*.tfvars.json' -or
            $name -ceq '.terraform' -or $name -ceq '.terraform.lock.hcl' -or $name -clike 'terraform.tfstate*' -or $name -ceq 'errored.tfstate') { continue }
        Add-ProbeLink $e (PathJoin $d $name)
    }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('output "values" {')
    $lines.Add('  sensitive = true')
    $lines.Add('  value = {')
    foreach ($n in @(Get-VarNames $Vtf)) { $lines.Add("    $n = var.$n") }
    $lines.Add('  }')
    $lines.Add('}')
    Write-Utf8 (PathJoin $d 'probe_output.tf') (($lines -join "`n") + "`n")

    $r = Invoke-Tf -Clean -TfArgs @("-chdir=$d", 'init', '-input=false', '-no-color')
    if ($r.Code -ne 0) {
        Write-ProbeErr ($r.Out + $r.Err) $q $cap
        return $null
    }
    $tfArgs = [System.Collections.Generic.List[string]]::new()
    foreach ($a in @("-chdir=$d", 'apply', '-auto-approve', '-input=false', '-no-color', '-lock=false')) { $tfArgs.Add($a) }
    foreach ($f in $VarFiles) { $tfArgs.Add("-var-file=$f") }
    $r = Invoke-Tf -Clean -TfArgs $tfArgs.ToArray()
    if ($r.Code -ne 0) {
        $log = $r.Out
        if ($log.Length -gt 0 -and -not $log.EndsWith("`n")) { $log += "`n" }
        $log += $r.Err
        $script:LastProbeError = $log
        # Terraform quotes the var-file line in its errors, value included even for a sensitive
        # variable, and before 1.13 also lists the values a failed check used, behind a box-drawing
        # character. Both kinds of line are dropped so no value reaches the terminal.
        $ls = $log -split "\r?\n"
        $end = $ls.Count
        if ($end -gt 0 -and $ls[$end - 1] -ceq '') { $end-- }
        $start = -1
        for ($i = 0; $i -lt $end; $i++) {
            if ($ls[$i].StartsWith('Error', [StringComparison]::Ordinal)) { $start = $i; break }
        }
        if ($start -ge 0) {
            $sb = [System.Text.StringBuilder]::new()
            for ($i = $start; $i -lt $end; $i++) {
                if ($ls[$i] -cmatch '^[ \t\n\r\f\v]+[0-9]+:') { continue }
                if ($ls[$i] -cmatch '^\s+[\u2500-\u257F]') { continue }
                $null = $sb.Append('  | ' + $ls[$i] + "`n")
            }
            Write-ProbeErr $sb.ToString() $q $cap
        }
        return $null
    }
    $r = Invoke-Tf -Clean -TfArgs @("-chdir=$d", 'output', '-json', 'values')
    if ($r.Code -ne 0) {
        Write-ProbeErr $r.Err $q $cap
        return $null
    }
    return (ConvertFrom-JText $r.Out)
}

# A copy of variables.tf without its validation blocks, for reading defaults: a rule that ties
# variables together (exactly one of two set) would otherwise fail on the defaults alone.
function Get-CharCount([string]$S, [char]$C) {
    $n = 0
    foreach ($x in $S.ToCharArray()) { if ($x -eq $C) { $n++ } }
    return $n
}
function Remove-ValidationBlocks([string]$In, [string]$Out) {
    $sb = [System.Text.StringBuilder]::new()
    $skip = $false; $depth = 0
    foreach ($line in [IO.File]::ReadAllLines($In)) {
        if ($skip) {
            $depth += (Get-CharCount $line '{') - (Get-CharCount $line '}')
            if ($depth -le 0) { $skip = $false }
            continue
        }
        if ($line -cmatch '^[ \t\n\r\f\v]+validation[ \t\n\r\f\v]*\{') {
            $skip = $true
            $depth = (Get-CharCount $line '{') - (Get-CharCount $line '}')
            if ($depth -le 0) { $skip = $false }
            continue
        }
        $null = $sb.Append($line).Append("`n")
    }
    Write-Utf8 $Out $sb.ToString()
}

# The var files Terraform would load from a directory, in its order (later ones win). Symbolic
# links to files count (find -L).
function Get-VarFiles([string]$Dir) {
    foreach ($f in @('terraform.tfvars', 'terraform.tfvars.json')) {
        $p = PathJoin $Dir $f
        if (Test-FileFollow $p) { $p }
    }
    foreach ($p in @(Get-SortedFiles $Dir)) {
        $name = [IO.Path]::GetFileName($p)
        if (($name -clike '*.auto.tfvars' -or $name -clike '*.auto.tfvars.json') -and (Test-FileFollow $p)) { $p }
    }
}

# Get-MissingRequired: the variables Terraform said had no value, from the last failed probe.
function Get-MissingRequired {
    if ($null -eq $script:LastProbeError) { return }
    $names = [System.Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
    # Terraform wraps its messages, so the words can sit on different lines.
    $text = $script:LastProbeError.Replace("`n", ' ')
    foreach ($m in [regex]::Matches($text, 'input[ \t\n\r\f\v]+variable[ \t\n\r\f\v]+"([A-Za-z0-9_]+)"[ \t\n\r\f\v]+is[ \t\n\r\f\v]+not[ \t\n\r\f\v]+set')) {
        $null = $names.Add($m.Groups[1].Value)
    }
    foreach ($n in $names) { $n }
}

# Read-Set <dir> [files]: the values the var files set, as @{ Set; Defaults }, or $null. The files
# are the given ones (read first: least-privilege reads the wrapper's this way), then the ones
# Terraform loads from <dir> by itself, then -VarFile ones for the wrapper root. Values equal to
# what Terraform would have without the directory's own files (the default, or the given files'
# value) are left out; required variables are kept. A required value only a TF_VAR_ supplies is
# used, recorded in $script:EnvOnly, and left out. <VtfOverride>, when set, is the variables.tf to
# read against instead of <dir>'s own.
function Read-Set([string]$Dir, [string[]]$Pre = @(), [string]$VtfOverride = '') {
    $vtf = PathJoin $Dir 'variables.tf'
    $vtfShown = "$Dir/variables.tf"
    if ($VtfOverride -cne '') { $vtf = $VtfOverride; $vtfShown = $VtfOverride }
    $pre = [string[]]@($Pre | Where-Object { $null -ne $_ })
    $files = [System.Collections.Generic.List[string]]::new()
    foreach ($f in @(Get-VarFiles $Dir)) { $files.Add($f) }
    if ($Dir -ceq $script:OldDir) { foreach ($f in $script:ExtraFiles) { $files.Add($f) } }
    $all = [string[]]@(@($pre) + @($files.ToArray()))
    $vals = $null
    foreach ($try in @(1, 2)) {
        $vals = Invoke-Probe -Vtf $vtf -Base $Dir -VarFiles $all -Capture
        if ($null -ne $vals) { break }
        $retry = $false
        foreach ($m in @(Get-MissingRequired)) {
            if (-not [string]::IsNullOrEmpty([Environment]::GetEnvironmentVariable("TF_VAR_$m"))) {
                $script:EnvPass.Add("TF_VAR_$m")
                $script:EnvOnly.Add($m)
                $retry = $true
            }
        }
        if ($try -eq 2 -or -not $retry) {
            [Console]::Error.Write($script:ProbeErr)
            [Console]::Error.WriteLine("${me}: Terraform could not read the variables in $Dir (errors above).")
            return $null
        }
    }
    # The baseline: the same variables without the directory's own files, validations off. Required
    # variables that nothing else supplies are filled with their values.
    $novalid = PathJoin $script:Tmp 'novalid.tf'
    Remove-ValidationBlocks $vtf $novalid
    $req = @(Get-VarRequired $vtf)
    $reqObj = New-JObj
    foreach ($k in @(Get-JKeys $vals)) { if ($req -ccontains $k) { $reqObj[$k] = $vals[$k] } }
    $reqf = New-TmpName 'req' '.json'
    Write-Utf8 $reqf (ConvertTo-JText $reqObj)
    $base = Invoke-Probe -Vtf $novalid -Base $Dir -VarFiles ([string[]]@(@($reqf) + @($pre))) -Quiet
    if ($null -eq $base) {
        [Console]::Error.WriteLine("${me}: Terraform could not evaluate the defaults in $vtfShown")
        return $null
    }
    # With given files, a required variable they supply counts only when the directory changes it.
    $keepreq = ($pre.Count -eq 0)
    $set = New-JObj
    foreach ($k in @(Get-JKeys $vals)) {
        if ($script:EnvOnly -ccontains $k) { continue }
        $bv = $null
        if ($base.Contains($k)) { $bv = $base[$k] }
        if ((-not (Test-JEqual ($vals[$k]) $bv)) -or ($keepreq -and ($req -ccontains $k))) { $set[$k] = $vals[$k] }
    }
    # The changed-default check compares this baseline with the new release's, built the same way
    # (with the given files), so values the given files supply never look like changed defaults.
    $defs = $base
    # Report var files Terraform doesn't load on its own and that weren't given with -VarFile.
    $sorted = @(Get-SortedFiles $Dir)
    foreach ($pat in @('*.tfvars', '*.tfvars.json')) {
        foreach ($g in $sorted) {
            $name = [IO.Path]::GetFileName($g)
            if ($name.StartsWith('.', [StringComparison]::Ordinal) -or -not ($name -clike $pat) -or -not (Test-FileFollow $g)) { continue }
            if ($name -ceq 'terraform.tfvars' -or $name -ceq 'terraform.tfvars.json' -or $name -clike '*.auto.tfvars' -or $name -clike '*.auto.tfvars.json') { continue }
            $gp = PathJoin $Dir $name
            if ($script:ExtraFiles -ccontains $gp) { continue }
            if ($Dir -ceq $script:OldDir -and -not [IO.Directory]::Exists((PathJoin $script:OldDir 'persistent-storage'))) {
                warn "$name in $Dir isn't loaded by Terraform on its own, so it wasn't read. If you pass it with -var-file, rerun with -VarFile $gp."
            } else {
                warn "$name in $Dir isn't loaded by Terraform on its own, so it wasn't read; carry its values over by hand if you use it."
            }
        }
    }
    return @{ Set = $set; Defaults = $defs }
}

# --- HCL output -------------------------------------------------------------------------------
# Renders values as tfvars HCL. Null attributes inside objects are dropped (optional object
# attributes default to null anyway); "${" and "%{" are escaped so nothing is read as a template.
function ConvertTo-Hcl($V) {
    if ($V -is [string]) { return (ConvertTo-JString $V).Replace('${', '$${').Replace('%{', '%%{') }
    if ($V -is [JArr]) {
        $parts = @(foreach ($x in $V.Items) { ConvertTo-Hcl $x })
        return ('[' + ($parts -join ', ') + ']')
    }
    if ($V -is [System.Collections.IDictionary]) {
        $parts = @(foreach ($k in @(Get-JKeys $V)) {
                if ($null -ne $V[$k]) {
                    if ($k -cmatch '\A[A-Za-z_][A-Za-z0-9_-]*\z') { $key = $k } else { $key = ConvertTo-Hcl $k }
                    $key + ' = ' + (ConvertTo-Hcl ($V[$k]))
                }
            })
        if ($parts.Count -eq 0) { return '{}' }
        return ('{ ' + ($parts -join ', ') + ' }')
    }
    return (ConvertTo-JText $V)
}

# Write-Tfvars <values> <order variables.tf> <out file> <header text> [comments]
function Write-Tfvars($Vals, [string]$Vtf, [string]$Out, [string]$Header, $Comments) {
    $order = @(Get-VarNames $Vtf)
    $keys = [System.Collections.Generic.List[string]]::new()
    foreach ($n in $order) { if ($Vals.Contains($n)) { $keys.Add($n) } }
    $extra = [string[]]@(foreach ($k in @(Get-JKeys $Vals)) { if (-not ($order -ccontains $k)) { $k } })
    [Array]::Sort($extra, [StringComparer]::Ordinal)
    foreach ($k in $extra) { $keys.Add($k) }

    $sb = [System.Text.StringBuilder]::new()
    $null = $sb.Append($marker + "`n" + $Header + "`n" + "`n")
    foreach ($k in $keys) {
        $cm = ''
        if ($null -ne $Comments -and $Comments.Contains($k)) {
            $cm = (@(foreach ($c in $Comments[$k]) { '# ' + $c }) -join "`n")
        }
        if ($cm -cne '') { $null = $sb.Append($cm + "`n") }
        $null = $sb.Append($k + ' = ' + (ConvertTo-Hcl ($Vals[$k])) + "`n")
    }
    $gen = New-TmpName 'gen' '.tfvars'
    Write-Utf8 $gen $sb.ToString()
    $r = Invoke-Tf -Clean -TfArgs @('fmt', '-list=false', $gen)
    if ($r.Code -ne 0) { die "internal error: the generated values for $Out do not parse" }
    $bytes = [IO.File]::ReadAllBytes($gen)
    if (-not [IO.File]::Exists($Out)) {
        [IO.File]::WriteAllBytes($Out, [byte[]]@())
        Set-PrivateMode $Out
    }
    [IO.File]::WriteAllBytes($Out, $bytes)
    Set-PrivateMode $Out
}

# --- Releases ----------------------------------------------------------------------------------
function Get-Manifests {
    if (-not [IO.Directory]::Exists($releases)) { return }
    foreach ($m in @(Get-SortedFiles $releases)) {
        if ([IO.Path]::GetFileName($m) -clike '*.sha256') { $m }
    }
}
function Test-ManifestLine([string]$Manifest, [string]$Line) {
    if (-not [IO.File]::Exists($Manifest)) { return $false }
    foreach ($l in [IO.File]::ReadAllLines($Manifest)) { if ($l -ceq $Line) { return $true } }
    return $false
}
# Whether a manifest lists <path> (its second field).
function Test-ManifestPath([string]$Manifest, [string]$P) {
    if (-not [IO.File]::Exists($Manifest)) { return $false }
    foreach ($l in [IO.File]::ReadAllLines($Manifest)) {
        $fields = [regex]::Split($l.Trim(), '[ \t]+')
        if ($fields.Count -ge 2 -and $fields[1] -ceq $P) { return $true }
    }
    return $false
}
# Get-Release <dir> <prefix>: the release whose manifest matches <dir>/variables.tf, or "unknown".
function Get-Release([string]$Dir, [string]$Prefix) {
    $sum = Get-Sha256Lf (PathJoin $Dir 'variables.tf')
    foreach ($m in @(Get-Manifests)) {
        if (Test-ManifestLine $m "$sum  ${Prefix}variables.tf") {
            return [IO.Path]::GetFileNameWithoutExtension($m)
        }
    }
    return 'unknown'
}

# Files your variables point to by a relative path: copied into the new checkout when it lacks them.
# Hook file names are relative to hooks/ (main.tf reads hooks/<name>).
function Copy-Referenced($Vals, [string]$ODir, [string]$NDir) {
    $hookVars = @('node_hooks_files', 'provisioner_hooks_files')
    $rest = New-JObj
    foreach ($k in @(Get-JKeys $Vals)) { if (-not ($hookVars -ccontains $k)) { $rest[$k] = $Vals[$k] } }
    $paths = [System.Collections.Generic.List[string]]::new()
    foreach ($x in @(Get-JStrings $rest)) { $paths.Add($x) }
    foreach ($hv in $hookVars) {
        if ($Vals.Contains($hv) -and $null -ne $Vals[$hv]) {
            foreach ($x in @(Get-JStrings ($Vals[$hv]))) { $paths.Add('hooks/' + $x) }
        }
    }
    # As bash reads jq -r's output: a string with line breaks is one path per line.
    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($x in $paths) { foreach ($l in $x.Split([char]10)) { $lines.Add($l) } }
    $paths = $lines
    foreach ($p in $paths) {
        if ($p -ceq '') { continue }
        if ($p.StartsWith('/', [StringComparison]::Ordinal) -or $p.StartsWith('~', [StringComparison]::Ordinal) -or
            $p.Contains('..') -or [IO.Path]::IsPathRooted($p)) { continue }
        $src = PathJoin $ODir $p
        $dst = PathJoin $NDir $p
        if (-not [IO.File]::Exists($src)) { continue }
        if (-not (Test-Exists $dst)) {
            say "  copy  $p (a variable points to it)"
            if (-not $script:Dry) {
                $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($dst))
                Copy-FilePreserve $src $dst
            }
        } elseif (-not (Test-SameFile $src $dst)) {
            warn "$p differs between the old and new checkout; a variable points to it and the new one is kept. Compare them."
        }
    }
}

# variable-changes.json: what each release added, removed, renamed or changed in its variables, from the
# first legacy release on.
$script:Changes = $null
function Get-VariableChanges {
    if ($null -eq $script:Changes) {
        $p = PathJoin $here 'variable-changes.json'
        try { $script:Changes = ConvertFrom-JText ([IO.File]::ReadAllText($p)) } catch { die "could not read $p" }
    }
    return $script:Changes
}
# What became of the old variables of $script:Module, over all releases (bash: var_rules): Renamed {old:
# newest name}, Removed {old: why}, Defaults [variables whose default changed].
$script:Module = 'root'
function Get-VariableRules {
    $renamed = New-JObj; $removed = New-JObj; $defaults = @()
    foreach ($r in (Get-VariableChanges)['wrapper'].Items) {
        if (-not $r.Contains($script:Module)) { continue }
        $e = $r[$script:Module]
        if ($e.Contains('renamed')) {
            foreach ($k in @(Get-JKeys $e['renamed'])) {
                foreach ($o in @(Get-JKeys $renamed)) { if ($renamed[$o] -ceq $k) { $renamed[$o] = $e['renamed'][$k] } }
                $renamed[$k] = $e['renamed'][$k]
            }
        }
        if ($e.Contains('removed')) { foreach ($k in @(Get-JKeys $e['removed'])) { $removed[$k] = $e['removed'][$k] } }
        if ($e.Contains('changed')) {
            foreach ($k in @(Get-JKeys $e['changed'])) { if ($e['changed'][$k].Contains('default')) { $defaults += $k } }
        }
    }
    foreach ($o in @(Get-JKeys $renamed)) {
        if ($removed.Contains($renamed[$o])) { $removed[$o] = $removed[$renamed[$o]]; $renamed.Remove($o) }
    }
    return @{ Renamed = $renamed; Removed = $removed; Defaults = $defaults }
}
function Get-NewName($Rules, [string]$Name) { if ($Rules.Renamed.Contains($Name)) { return $Rules.Renamed[$Name] }; return $Name }
# The names of the TF_VAR_ environment variables, sorted.
function Get-EnvNames {
    $names = [string[]]@(foreach ($n in [Environment]::GetEnvironmentVariables().Keys) {
            if ($n.StartsWith('TF_VAR_', [StringComparison]::Ordinal)) { $n.Substring(7) }
        })
    [Array]::Sort($names, [StringComparer]::Ordinal)
    foreach ($n in $names) { $n }
}

# TF_VAR_ environment variables keep working in the new checkout, except for renamed or removed ones.
function Write-EnvRenameWarnings([string]$Label) {
    $rules = Get-VariableRules
    foreach ($v in @(Get-EnvNames)) {
        if ($rules.Renamed.Contains($v)) {
            warn "${Label}: TF_VAR_$v is set; the variable is now $($rules.Renamed[$v]), so rename it in your environment."
        } elseif ($rules.Removed.Contains($v)) {
            warn "${Label}: TF_VAR_$v is set; the new release has no such variable."
        }
    }
}

# Get-MappedNames <set> <new variables.tf> <label>: the values with the renames and removals applied
# (Get-VariableRules), reported; only the new release's variables are kept.
function Get-MappedNames($Set, [string]$NewVtf, [string]$Label) {
    $rules = Get-VariableRules
    $newNames = @(Get-VarNames $NewVtf)
    $mapped = New-JObj
    foreach ($k in @(Get-JKeys $Set)) { $mapped[$k] = $Set[$k] }
    foreach ($k in @(Get-JKeys $rules.Renamed)) {
        if ($Set.Contains($k) -and -not $Set.Contains($rules.Renamed[$k])) { $mapped[$rules.Renamed[$k]] = $Set[$k] }
    }
    foreach ($k in @(Get-JKeys $mapped)) { if (-not ($newNames -ccontains $k)) { $mapped.Remove($k) } }
    $gone = [string[]]@(foreach ($k in @(Get-JKeys $Set)) { if (-not ($newNames -ccontains $k)) { $k } })
    [Array]::Sort($gone, [StringComparer]::Ordinal)
    foreach ($k in $gone) {
        if ($rules.Renamed.Contains($k)) {
            say "  rename $k -> $($rules.Renamed[$k])"
        } elseif ($k -ceq 'provisioner_custom_image_id') {
            # custom_image_id took over its job, so the two values are compared.
            if (Test-JEqual ($Set[$k]) ($Set['custom_image_id'])) {
                say "  drop  $k (same as custom_image_id, which now covers the provisioner)"
            } else {
                $img = Get-JRaw (Get-JAlt ($Set['custom_image_id']) 'default image')
                warn "${Label}: $k is gone: $($rules.Removed[$k]). Yours differed ($img for the nodes); dropped."
            }
        } elseif ($rules.Removed.Contains($k)) {
            warn "${Label}: $k is gone; $($rules.Removed[$k]). Dropped."
        } else {
            warn "${Label}: $k isn't a variable in the new release; dropped."
        }
    }
    return $mapped
}

# Add-ChangedDefaults <mapped> <comments> <old defaults> <new variables.tf> <base dir> [files]
# Defaults that changed: a variable you left at the old release's default (Read-Set's Defaults) whose
# default differs in the new release gets the old value written into <mapped>, with a comment in
# <comments>, so the upgrade itself changes nothing. The new defaults are read the same way, with
# the given files; the new release's required variables have none, so they stay out.
function Add-ChangedDefaults($Mapped, $Comments, $OldDefs, [string]$NewVtf, [string]$Base, [string[]]$Pre = @()) {
    $Pre = [string[]]@($Pre | Where-Object { $null -ne $_ })
    $reqNew = @(Get-VarRequired $NewVtf)
    $novalidNew = PathJoin $script:Tmp 'novalid-new.tf'
    Remove-ValidationBlocks $NewVtf $novalidNew
    $skip = $false
    $optional = foreach ($line in [IO.File]::ReadAllLines($novalidNew)) {
        if ($line -cmatch '^variable\s+"([^"]+)"') { $skip = $reqNew -ccontains $Matches[1] }
        if (-not $skip) { $line }
    }
    Write-Utf8 $novalidNew ((@($optional) -join "`n") + "`n")
    $ndefs = Invoke-Probe -Vtf $novalidNew -Base $Base -VarFiles $Pre
    if ($null -eq $ndefs) { die "Terraform could not evaluate the defaults in $NewVtf (errors above)" }
    $rules = Get-VariableRules
    $envSet = @(foreach ($n in @(Get-EnvNames)) { Get-NewName $rules $n })
    $old = New-JObj
    foreach ($k in @(Get-JKeys $OldDefs)) { $old[(Get-NewName $rules $k)] = $OldDefs[$k] }
    $OldDefs = $old
    $changed = @(foreach ($k in @(Get-JKeys $OldDefs)) {
            if ((-not $Mapped.Contains($k)) -and -not ($script:EnvOnly -ccontains $k) -and $ndefs.Contains($k) -and
                (-not (Test-JEqual ($ndefs[$k]) ($OldDefs[$k])))) {
                if ($envSet -ccontains $k) { say "  keep  $k from your environment (its default changed, but a TF_VAR_ sets it)" } else { $k }
            }
        })
    foreach ($k in $changed) {
        $Mapped[$k] = $OldDefs[$k]
        $was = ConvertTo-JText ($OldDefs[$k])
        $now = ConvertTo-JText ($ndefs[$k])
        $Comments[$k] = [string[]]@("The default changed from $was to $now in this release; the old value is kept so nothing changes. Delete this line to take the new default.")
        say "  keep  $k at the old default (the default changed)"
    }
}

# --- One root module (the wrapper, or tools/least-privilege) ------------------------------------
# A backend block in a .tf file: backend "..." or an HCP Terraform cloud block.
function Test-BackendBlock([string]$P) {
    try {
        foreach ($line in [IO.File]::ReadAllLines($P)) {
            if ($line -cmatch '^[ \t\n\r\f\v]*(backend[ \t\n\r\f\v]+"|cloud[ \t\n\r\f\v]*\{)') { return $true }
        }
    } catch { }
    return $false
}
# A local backend's path in a .tf file: $null when the file has no backend "local", '' when the
# block sets no path (bash: the grep for backend "local", then the first path = "..." line).
function Get-LocalBackendPath([string]$P) {
    $lines = [IO.File]::ReadAllLines($P)
    $isLocal = $false
    foreach ($line in $lines) { if ($line -cmatch '^[ \t\n\r\f\v]*backend[ \t\n\r\f\v]+"local"') { $isLocal = $true; break } }
    if (-not $isLocal) { return $null }
    foreach ($line in $lines) {
        $m = [regex]::Match($line, '^[ \t\n\r\f\v]*path[ \t\n\r\f\v]*=[ \t\n\r\f\v]*"([^"]+)"')
        if ($m.Success) { return $m.Groups[1].Value }
    }
    return ''
}
# Whether release <rel>'s manifest lists <path>.
function Test-InRelease([string]$Rel, [string]$P) {
    if ($Rel -ceq 'unknown') { return $false }
    return (Test-ManifestPath (PathJoin $releases "$Rel.sha256") $P)
}
# The *.tf files of a directory (bash: "$dir"/*.tf with [ -f ]), sorted.
function Get-TfFiles([string]$Dir) {
    foreach ($f in @(Get-SortedFiles $Dir)) {
        $b = [IO.Path]::GetFileName($f)
        if ($b -clike '*.tf' -and -not $b.StartsWith('.', [StringComparison]::Ordinal) -and (Test-FileFollow $f)) { $f }
    }
}
# A copy of a value with every string that starts with ../ prefixed by <dir>/ (jq's walk).
function Convert-DotDotPaths($V, [string]$Dir) {
    if ($V -is [string]) {
        if ($V.StartsWith('../', [StringComparison]::Ordinal)) { return ($Dir + '/' + $V) }
        return $V
    }
    if ($V -is [JArr]) {
        $a = [JArr]::new()
        foreach ($x in $V.Items) { $a.Items.Add((Convert-DotDotPaths $x $Dir)) }
        return $a
    }
    if ($V -is [System.Collections.IDictionary]) {
        $o = New-JObj
        foreach ($k in @(Get-JKeys $V)) { $o[$k] = Convert-DotDotPaths ($V[$k]) $Dir }
        return $o
    }
    return $V
}

# Invoke-UpgradeRoot <old dir> <new dir> <label> <manifest prefix> <rules> [files]
# The files are read before the directory's own (least-privilege reads the wrapper's this way).
# Sets $script:Rc to 2 when the new release rejects a value.
function Invoke-UpgradeRoot([string]$ODir, [string]$NDir, [string]$Label, [string]$Prefix, [string]$Rules, [string[]]$Pre = @()) {
    $Pre = [string[]]@($Pre | Where-Object { $null -ne $_ })
    if ($Prefix -ceq '') { $script:Module = 'root' } else { $script:Module = 'tools/least-privilege' }
    $stamp = [DateTime]::UtcNow.ToString("yyyyMMdd'T'HHmmss'Z'", [Globalization.CultureInfo]::InvariantCulture)
    say ''
    say "== $Label"
    $rel = Get-Release $ODir $Prefix
    if ($rel -ceq 'unknown') {
        warn "${Label}: $ODir/variables.tf matches no release from v1.4.3 to v1.4.6 (edited, or another version). Variables are mapped by name; check the result closely."
    } else {
        say "  old release: $rel"
    }

    # Does the old checkout use a backend, and would the move have to replace local state? Settled
    # before anything is written, so a refusal leaves the new checkout untouched.
    $hasBackend = $false
    foreach ($f in @(Get-TfFiles $ODir)) { if (Test-BackendBlock $f) { $hasBackend = $true } }
    $oldState = ([IO.File]::Exists((PathJoin $ODir 'terraform.tfstate')) -or [IO.Directory]::Exists((PathJoin $ODir 'terraform.tfstate.d')))
    $newState = ((Test-Exists (PathJoin $NDir 'terraform.tfstate')) -or (Test-Exists (PathJoin $NDir 'terraform.tfstate.d')))
    $tv = PathJoin $NDir 'terraform.tfvars'
    if (-not $script:Dry -and [IO.File]::Exists($tv) -and [IO.File]::ReadAllText($tv).Contains($marker) -and -not $script:ForceMode) {
        die "$tv was already written by this script; rerun with -Force to replace it"
    }
    if (-not $hasBackend -and $oldState -and $newState -and -not $script:ForceMode) {
        die "${Label}: the new checkout already has local state ($NDir); rerun with -Force to move it aside and copy the old checkout's"
    }
    foreach ($f in @(Get-TfFiles $ODir)) {
        $lp = Get-LocalBackendPath $f
        if ($null -eq $lp -or $lp -ceq '' -or $lp.StartsWith('/', [StringComparison]::Ordinal) -or [IO.Path]::IsPathRooted($lp)) { continue }
        if ([IO.File]::Exists((PathJoin $ODir $lp)) -and (Test-Exists (PathJoin $NDir $lp)) -and -not $script:ForceMode) {
            die "${Label}: $(PathJoin $NDir $lp) already exists; rerun with -Force to move it aside and copy the old checkout's"
        }
    }

    Write-EnvRenameWarnings $Label

    $skipVars = $false
    $rs = Read-Set $ODir $Pre
    if ($null -eq $rs) {
        if ($Rules -cne 'least-privilege') { Stop-Upgrade 1 '' }
        warn "${Label}: its variables couldn't be read (errors above), so its terraform.tfvars is not written; carry the values over by hand. Its backend and state are still carried."
        $skipVars = $true
    }
    foreach ($eo in @($script:EnvOnly)) { say "  keep  $eo in your environment (TF_VAR_$eo supplies it; not written to a file)" }

    $nvtf = PathJoin $NDir 'variables.tf'
    if (-not $skipVars) {
        $set = $rs.Set
        $oldDefs = $rs.Defaults
        say "  variables set: $($set.PSBase.Count)"

        $mapped = Get-MappedNames $set $nvtf $Label
        $comments = New-JObj
        Add-ChangedDefaults $mapped $comments $oldDefs $nvtf $ODir $Pre

        $hasKey = $false
        foreach ($k in @('ssh_public_key_path', 'ssh_public_key_id', 'ssh_public_key_keyvault_secret_id')) {
            if ($mapped.Contains($k) -or ($script:EnvOnly -ccontains $k)) { $hasKey = $true }
        }
        if ([IO.File]::ReadAllText($nvtf).Contains('variable "ssh_public_key_id"') -and -not $hasKey -and $Rules -ceq 'root') {
            warn "${Label}: no SSH public key is set; the new release needs exactly one of ssh_public_key_id, ssh_public_key_keyvault_secret_id, or ssh_public_key_path."
        }

        # The new release's own checks on the values, run where Terraform will run: a path that leaves the
        # checkout (../keys/id.pub) is resolved against the new checkout; others against the old one,
        # whose files are copied below when the new checkout lacks them.
        $check = New-TmpName 'check' '.json'
        Write-Utf8 $check (ConvertTo-JText (Convert-DotDotPaths $mapped $NDir))
        $probed = Invoke-Probe -Vtf $nvtf -Base $ODir -VarFiles ([string[]]@(@($Pre) + @($check)))
        if ($null -eq $probed) {
            warn "${Label}: the new release rejects these values (Terraform's errors above). Fix terraform.tfvars before running plan."
            $script:Rc = 2
        }
        $ups = [System.Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
        foreach ($x in @(Get-JStrings $mapped)) { if ($x.StartsWith('../', [StringComparison]::Ordinal)) { $null = $ups.Add($x) } }
        foreach ($up in $ups) {
            if ((Test-Exists (PathJoin $ODir $up)) -and -not (Test-Exists (PathJoin $NDir $up))) {
                warn "${Label}: $up exists from the old checkout but not from the new one; fix the path in terraform.tfvars."
            }
        }

        say "  writing $($mapped.PSBase.Count) variables"
        if (-not $script:Dry) {
            if ([IO.File]::Exists($tv) -and -not [IO.File]::ReadAllText($tv).Contains($marker)) {
                Move-FileOver $tv (PathJoin $NDir 'terraform.tfvars.release')
            }
            $date = [DateTime]::UtcNow.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
            $header = "# Carried over from $ODir ($rel) on $date. Values equal to a default are left out.`n# The release's example file is terraform.tfvars.release."
            Write-Tfvars $mapped $nvtf $tv $header $comments
        }
        Copy-Referenced $mapped $ODir $NDir
    }

    # Backend. backend.tf always comes over, even with its block commented out (local state), so the
    # new release's placeholder backend never takes over. Other files with a backend or cloud block
    # come over when you added them; a backend you put into a release file (of either release) is
    # reported instead, since copying the file would undo the release's changes to it.
    foreach ($f in @(Get-TfFiles $ODir)) {
        $b = [IO.Path]::GetFileName($f)
        $nb = PathJoin $NDir $b
        if ($b -cne 'backend.tf') {
            if (-not (Test-BackendBlock $f)) { continue }
            if ((Test-InRelease $rel "$Prefix$b") -or ((Test-Exists $nb) -and -not (Test-SameFile $f $nb))) {
                warn "${Label}: you added a backend to the release file $b; move that block into backend.tf in the new checkout (the new $b is the release's)."
                continue
            }
        }
        if ([IO.File]::Exists($nb) -and (Test-SameFile $f $nb)) { continue }
        say "  copy  $b (backend settings)"
        if (-not $script:Dry) {
            if ([IO.File]::Exists($nb) -and -not (Test-Exists "$nb.release")) { [IO.File]::Move($nb, "$nb.release") }
            Copy-FilePreserve $f $nb
        }
    }
    $nbt = PathJoin $NDir 'backend.tf'
    if (-not [IO.File]::Exists((PathJoin $ODir 'backend.tf')) -and -not $hasBackend -and [IO.File]::Exists($nbt) -and (Test-BackendBlock $nbt)) {
        say '  move  backend.tf aside to backend.tf.release (the old checkout has none: its state is local)'
        if (-not $script:Dry) { Move-FileOver $nbt "$nbt.release" }
    }

    # A local backend with its own path: carry that state file too.
    foreach ($f in @(Get-TfFiles $ODir)) {
        $lpath = Get-LocalBackendPath $f
        if ($null -eq $lpath -or $lpath -ceq '') { continue }
        if ($lpath.StartsWith('/', [StringComparison]::Ordinal) -or [IO.Path]::IsPathRooted($lpath)) {
            say "  keep  local backend state at $lpath (an absolute path; it stays where it is)"
            continue
        }
        $os = PathJoin $ODir $lpath
        $ns = PathJoin $NDir $lpath
        if ([IO.File]::Exists($os)) {
            say "  copy  $lpath (local backend state)"
            if (-not $script:Dry) {
                $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($ns))
                if (Test-Exists $ns) { Move-Aside $ns "$ns.pre-upgrade-$stamp" }
                Copy-FilePreserve $os $ns
                if ([IO.File]::Exists("$os.backup")) { Copy-FilePreserve "$os.backup" "$ns.backup" }
            }
        }
    }

    # Local state, when no backend is set.
    if ($oldState) {
        if ($hasBackend) {
            warn "${Label}: $ODir has a local terraform.tfstate but a backend is configured, so it isn't in use; not copied."
        } else {
            if ($newState) {
                say "  move  the new checkout's local state aside (*.pre-upgrade-$stamp)"
                if (-not $script:Dry) {
                    foreach ($sf in @('terraform.tfstate', 'terraform.tfstate.backup', 'terraform.tfstate.d')) {
                        $np = PathJoin $NDir $sf
                        if (Test-Exists $np) { Move-Aside $np "$np.pre-upgrade-$stamp" }
                    }
                }
            }
            say '  copy  local state (no backend is configured)'
            if (-not $script:Dry) {
                foreach ($sf in @('terraform.tfstate', 'terraform.tfstate.backup')) {
                    if ([IO.File]::Exists((PathJoin $ODir $sf))) { Copy-FilePreserve (PathJoin $ODir $sf) (PathJoin $NDir $sf) }
                }
                $ostated = PathJoin $ODir 'terraform.tfstate.d'
                if ([IO.Directory]::Exists($ostated)) { Copy-Tree $ostated (PathJoin $NDir 'terraform.tfstate.d') }
            }
        }
    }
    $envFile = PathJoin (PathJoin $ODir '.terraform') 'environment'
    if ([IO.File]::Exists($envFile)) {
        $ws = [IO.File]::ReadAllText($envFile).TrimEnd([char]10)
        warn ('{0}: workspace "{1}" was selected; after terraform init, run: terraform workspace select {1}' -f $Label, $ws)
    }

    # Release files you edited, and other files you added (reported, not copied).
    if ($rel -cne 'unknown') {
        $manifest = PathJoin $releases "$rel.sha256"
        $blank = [char[]]@([char]' ', [char]9)
        foreach ($line in [IO.File]::ReadAllLines($manifest)) {
            $t = $line.Trim($blank)
            $i = $t.IndexOfAny($blank)
            if ($i -lt 0) { $sum = $t; $path = '' } else { $sum = $t.Substring(0, $i); $path = $t.Substring($i).TrimStart($blank) }
            if (-not $path.StartsWith($Prefix, [StringComparison]::Ordinal)) { continue }
            $f = $path.Substring($Prefix.Length)
            if ($f -ceq 'terraform.tfvars' -or $f -ceq 'backend.tf') { continue }
            # The root pass leaves tools/least-privilege to its own pass.
            if ($Prefix -ceq '' -and $f.StartsWith('tools/least-privilege/', [StringComparison]::Ordinal)) { continue }
            $of = PathJoin $ODir $f
            if (-not [IO.File]::Exists($of)) { continue }
            if ((Get-Sha256 $of) -cne $sum -and (Get-Sha256Lf $of) -cne $sum) { warn "${Label}: you edited the release file $f; the new release's version is used. Compare them." }
        }
        foreach ($of in @(Get-SortedFiles $ODir)) {
            $f = [IO.Path]::GetFileName($of)
            if ($f.StartsWith('.', [StringComparison]::Ordinal) -or -not (Test-FileFollow $of)) { continue }
            if ($f -clike 'terraform.tfstate*' -or $f -clike '*.tfvars' -or $f -clike '*.tfvars.json' -or
                $f -clike '*.tfplan' -or $f -clike '*.out' -or
                $f -ceq 'crash.log' -or $f -clike '*.log' -or $f -clike '*.release' -or $f -clike '*.pre-upgrade-*') { continue }
            if ($script:ExtraFiles -ccontains (PathJoin $ODir $f)) { continue }
            if (Test-InRelease $rel "$Prefix$f") { continue }
            if (Test-Exists (PathJoin $NDir $f)) { continue }
            if (Test-BackendBlock $of) { continue }
            warn "${Label}: $f is not part of the release and wasn't copied; bring it over yourself if you need it."
        }
    }
}

# --- Legacy azure-terraform-cnq ------------------------------------------------------------------
# a.b.c.d >= x.y.z, numerically: each part as a number, a missing part as 0 (bash: ver_ge's awk).
function ConvertTo-VerPart([string[]]$Parts, [int]$I) {
    if ($I -ge $Parts.Count) { return [double]0 }
    $n = [double]0
    if ([double]::TryParse($Parts[$I], [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$n)) { return $n }
    return [double]0
}
function Test-VersionGe([string]$A, [string]$B) {
    $pa = [string[]]@($A.Split('.'))
    $pb = [string[]]@($B.Split('.'))
    $k = [Math]::Max($pa.Count, $pb.Count)
    for ($i = 0; $i -lt $k; $i++) {
        $x = ConvertTo-VerPart $pa $i
        $y = ConvertTo-VerPart $pb $i
        if ($x -gt $y) { return $true }
        if ($x -lt $y) { return $false }
    }
    return $true
}

# jq's semantics, for reading the legacy states the way upgrade.sh's jq programs do. A jq run time
# error is thrown as an exception marked 'cnq-jq'; each caller turns it into what bash does when
# that jq program fails (a refusal, exit 5 under set -e, or the end of a warning stream).
function Stop-Jq([string]$Msg) {
    $ex = [System.Exception]::new("jq: error: $Msg")
    $ex.Data['cnq-jq'] = $true
    throw $ex
}
# The jq exception inside an error record, or $null.
function Get-JqError($Err) {
    $ex = $Err.Exception
    while ($null -ne $ex) {
        if ($ex.Data.Contains('cnq-jq')) { return $ex }
        $ex = $ex.InnerException
    }
    return $null
}
# In a catch block: a jq error prints jq's message and leaves with <code> (and <message>); anything
# else is thrown on.
function Resolve-JqError($Err, [int]$Code, [string]$Message = '') {
    $je = Get-JqError $Err
    if ($null -eq $je) { throw $Err }
    [Console]::Error.WriteLine($je.Message)
    Stop-Upgrade $Code $Message
}
function Get-JType($V) {
    if ($null -eq $V) { return 'null' }
    if ($V -is [bool]) { return 'boolean' }
    if ($V -is [JNum]) { return 'number' }
    if ($V -is [string]) { return 'string' }
    if ($V -is [JArr]) { return 'array' }
    return 'object'
}
function ConvertTo-JDouble([JNum]$N) {
    return [double]::Parse($N.Raw, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture)
}
# A number as jq prints it (integers without a fraction).
function Format-JDouble([double]$D) {
    $inv = [Globalization.CultureInfo]::InvariantCulture
    if ([Math]::Floor($D) -eq $D -and [Math]::Abs($D) -lt 1e17) { return $D.ToString('0', $inv) }
    return $D.ToString('R', $inv)
}
# .key
function Get-JF($V, [string]$K) {
    if ($null -eq $V) { return $null }
    if ($V -is [System.Collections.IDictionary]) {
        if ($V.Contains($K)) { return $V[$K] }
        return $null
    }
    Stop-Jq "Cannot index $(Get-JType $V) with ""$K"""
}
# .[i]
function Get-JI($V, [int]$I) {
    if ($null -eq $V) { return $null }
    if ($V -is [JArr]) {
        if ($I -ge 0 -and $I -lt $V.Items.Count) { return $V.Items[$I] }
        return $null
    }
    Stop-Jq "Cannot index $(Get-JType $V) with number"
}
# A path of keys (strings) and indexes (ints): .a[0].b
function Get-JP($V, [object[]]$Path) {
    $cur = $V
    foreach ($seg in $Path) {
        if ($seg -is [int]) { $cur = Get-JI $cur $seg } else { $cur = Get-JF $cur ([string]$seg) }
    }
    return $cur
}
# (path // default): an error in the path counts as no value, as with jq's //.
function Get-JPOr($V, [object[]]$Path, $Default) {
    $r = $null
    try { $r = Get-JP $V $Path } catch { if ($null -eq (Get-JqError $_)) { throw }; $r = $null }
    if (Test-JTruthy $r) { return $r }
    return $Default
}
# a // b // c, lazily: the first truthy result; errors in all but the last alternative count as
# no value. The locals have names the alternatives can't mean (they run in a child scope).
function Get-JOr([scriptblock[]]$JOrAlts) {
    for ($jorI = 0; $jorI -lt $JOrAlts.Count - 1; $jorI++) {
        $jorSb = $JOrAlts[$jorI]
        $jorV = $null
        try { $jorV = & $jorSb } catch { if ($null -eq (Get-JqError $_)) { throw }; continue }
        if (Test-JTruthy $jorV) { return $jorV }
    }
    $jorSb = $JOrAlts[$JOrAlts.Count - 1]
    return (& $jorSb)
}
# .[] (without ?), as an array.
function Get-JIter($V) {
    $out = [JArr]::new()
    if ($V -is [JArr]) { foreach ($x in $V.Items) { $out.Items.Add($x) }; return $out }
    if ($V -is [System.Collections.IDictionary]) { foreach ($k in @(Get-JKeys $V)) { $out.Items.Add($V[$k]) }; return $out }
    Stop-Jq "Cannot iterate over $(Get-JType $V)"
}
# length, as a number.
function Get-JCount($V) {
    if ($V -is [bool]) { Stop-Jq "boolean ($(ConvertTo-JText $V)) has no length" }
    return (ConvertTo-JDouble (Get-JLength $V))
}
# jq's order: null < false < true < numbers < strings < arrays < objects.
function Get-JRank($V) {
    if ($null -eq $V) { return 0 }
    if ($V -is [bool]) { if ($V) { return 2 } else { return 1 } }
    if ($V -is [JNum]) { return 3 }
    if ($V -is [string]) { return 4 }
    if ($V -is [JArr]) { return 5 }
    return 6
}
function Compare-J($X, $Y) {
    $rx = Get-JRank $X
    $ry = Get-JRank $Y
    if ($rx -ne $ry) { return [Math]::Sign($rx - $ry) }
    if ($rx -eq 3) {
        $dx = ConvertTo-JDouble $X
        $dy = ConvertTo-JDouble $Y
        if ($dx -lt $dy) { return -1 }
        if ($dx -gt $dy) { return 1 }
        return 0
    }
    if ($rx -eq 4) { return [Math]::Sign([string]::CompareOrdinal($X, $Y)) }
    if ($rx -eq 5) {
        $n = [Math]::Min($X.Items.Count, $Y.Items.Count)
        for ($i = 0; $i -lt $n; $i++) {
            $xi = $X.Items[$i]
            $yi = $Y.Items[$i]
            $r = Compare-J $xi $yi
            if ($r -ne 0) { return $r }
        }
        return [Math]::Sign($X.Items.Count - $Y.Items.Count)
    }
    if ($rx -eq 6) {
        $kx = [string[]]@(Get-JKeys $X)
        $ky = [string[]]@(Get-JKeys $Y)
        [Array]::Sort($kx, [StringComparer]::Ordinal)
        [Array]::Sort($ky, [StringComparer]::Ordinal)
        $r = Compare-J (New-JStrArr $kx) (New-JStrArr $ky)
        if ($r -ne 0) { return $r }
        foreach ($k in $kx) {
            $r = Compare-J ($X[$k]) ($Y[$k])
            if ($r -ne 0) { return $r }
        }
    }
    return 0
}
# sort (stable).
function Sort-J($V) {
    if (-not ($V -is [JArr])) { Stop-Jq "$(Get-JType $V) ($(ConvertTo-JText $V)) cannot be sorted, as it is not an array" }
    $out = [JArr]::new()
    foreach ($x in $V.Items) {
        $i = $out.Items.Count
        while ($i -gt 0) {
            $prev = $out.Items[$i - 1]
            if ((Compare-J $prev $x) -le 0) { break }
            $i--
        }
        $out.Items.Insert($i, $x)
    }
    return $out
}
# unique (sorted, without repeats).
function Get-JUnique($V) {
    $sorted = Sort-J $V
    $out = [JArr]::new()
    foreach ($x in $sorted.Items) {
        if ($out.Items.Count -gt 0) {
            $last = $out.Items[$out.Items.Count - 1]
            if ((Compare-J $last $x) -eq 0) { continue }
        }
        $out.Items.Add($x)
    }
    return $out
}
# join(sep): null as "", numbers and booleans as JSON.
function Join-J($V, [string]$Sep) {
    $items = Get-JIter $V
    $parts = [System.Collections.Generic.List[string]]::new()
    foreach ($x in $items.Items) {
        if ($null -eq $x) { $parts.Add('') }
        elseif ($x -is [string]) { $parts.Add($x) }
        elseif ($x -is [bool] -or $x -is [JNum]) { $parts.Add((ConvertTo-JText $x)) }
        else { Stop-Jq "Cannot join with $(Get-JType $x)" }
    }
    return ($parts -join $Sep)
}
# ascii_downcase: only A-Z change.
function ConvertTo-JLower($V) {
    if (-not ($V -is [string])) { Stop-Jq "$(Get-JType $V) ($(ConvertTo-JText $V)) cannot be ascii_downcased" }
    $sb = [System.Text.StringBuilder]::new()
    foreach ($ch in $V.ToCharArray()) {
        $ci = [int]$ch
        if ($ci -ge 65 -and $ci -le 90) { $null = $sb.Append([char]($ci + 32)) } else { $null = $sb.Append($ch) }
    }
    return $sb.ToString()
}
# split(sep) on a string, as an array of strings ("" splits to []).
function Split-J($V, [string]$Sep) {
    if (-not ($V -is [string])) { Stop-Jq "split input and separator must be strings" }
    if ($V -ceq '') { return [JArr]::new() }
    return (New-JStrArr ($V.Split([string[]]@($Sep), [StringSplitOptions]::None)))
}
# test(re) on a string.
function Test-JRegex($V, [string]$Pattern) {
    if (-not ($V -is [string])) { Stop-Jq "$(Get-JType $V) ($(ConvertTo-JText $V)) cannot be matched, as it is not a string" }
    return [regex]::IsMatch($V, $Pattern)
}
# a + b for two strings.
function Add-JStr($X, $Y) {
    if (-not ($X -is [string] -and $Y -is [string])) { Stop-Jq "$(Get-JType $X) and $(Get-JType $Y) cannot be added" }
    return ($X + $Y)
}
# .[0:n] of a string, counted in code points.
function Get-JPrefix([string]$S, [int]$N) {
    $sb = [System.Text.StringBuilder]::new()
    $count = 0
    for ($i = 0; $i -lt $S.Length -and $count -lt $N; $i++) {
        $null = $sb.Append($S[$i])
        if ([char]::IsHighSurrogate($S[$i]) -and $i + 1 -lt $S.Length -and [char]::IsLowSurrogate($S[$i + 1])) {
            $i++
            $null = $sb.Append($S[$i])
        }
        $count++
    }
    return $sb.ToString()
}

# A Terraform state file (jq -e '.resources'): the parsed state, or $null.
function Read-LegacyState([string]$P) {
    $j = $null
    try { $j = ConvertFrom-JText ([IO.File]::ReadAllText($P)) } catch { return $null }
    if (-not ($j -is [System.Collections.IDictionary])) { return $null }
    if (-not (Test-JTruthy ($j['resources']))) { return $null }
    return $j
}
# inst($s; $m; $mode; $t; $n): the instances of one resource of a state.
function Get-LegacyInstances($S, [string]$M, [string]$Mode, [string]$T, [string]$N) {
    $out = [JArr]::new()
    $all = [JArr]::new()
    try { $all = Get-JIter (Get-JF $S 'resources') } catch { if ($null -eq (Get-JqError $_)) { throw } }
    foreach ($res in $all.Items) {
        if (-not (Test-JEqual (Get-JPOr $res @('module') '') $M)) { continue }
        if (-not (Test-JEqual (Get-JF $res 'mode') $Mode)) { continue }
        if (-not (Test-JEqual (Get-JF $res 'type') $T)) { continue }
        if (-not (Test-JEqual (Get-JF $res 'name') $N)) { continue }
        $is = $null
        try { $is = Get-JIter (Get-JF $res 'instances') } catch { if ($null -eq (Get-JqError $_)) { throw }; continue }
        foreach ($x in $is.Items) { $out.Items.Add($x) }
    }
    return $out
}
# a($s; $m; $mode; $t; $n): the first instance's attributes, or $null.
function Get-LegacyAttr($S, [string]$M, [string]$Mode, [string]$T, [string]$N) {
    $r = $null
    try {
        $insts = Get-LegacyInstances $S $M $Mode $T $N
        $r = Get-JF (Get-JI $insts 0) 'attributes'
    } catch { if ($null -eq (Get-JqError $_)) { throw }; $r = $null }
    if (Test-JTruthy $r) { return $r }
    return $null
}
# The facts upgrade.sh's jq program reads from the states (bash: $facts). Addresses cover every
# legacy tag (v1.0.0 to v1.3.3).
function Get-LegacyFacts($CState, $PState) {
    $c = $CState
    $p = $PState
    if (-not (Test-JTruthy $p)) { $p = New-JObj }
    $vms = Get-LegacyInstances $c 'module.qcluster' 'managed' 'azurerm_linux_virtual_machine' 'node'
    $rs = Get-JPOr (Get-LegacyAttr $c '' 'data' 'terraform_remote_state' 'persistent_storage') @('outputs', 'value') (New-JObj)
    $vm = Get-LegacyAttr $c 'module.qcluster' 'managed' 'azurerm_linux_virtual_machine' 'node'
    $f = New-JObj
    $f['dun'] = Get-JOr @(
        { Get-JP $c @('outputs', 'deployment_unique_name', 'value') },
        { Get-JP (Get-LegacyAttr $c '' 'managed' 'null_resource' 'name_lock') @('triggers', 'deployment_unique_name') })
    $f['rg'] = Get-JOr @(
        { Get-JF (Get-LegacyAttr $c '' 'data' 'azurerm_resource_group' 'cluster') 'name' },
        { Get-JF (Get-LegacyAttr $c '' 'managed' 'azurerm_resource_group' 'cluster_resource_group') 'name' },
        { Get-JF (Get-LegacyAttr $c '' 'managed' 'azurerm_resource_group' 'cluster') 'name' })
    $f['subscription'] = Get-JPOr (Split-J (Get-JPOr $vm @('id') '') '/') @(2) $null
    $f['location'] = Get-JF $vm 'location'
    $sizes = [JArr]::new()
    foreach ($x in $vms.Items) { $sizes.Items.Add((Get-JP $x @('attributes', 'size'))) }
    $f['sizes'] = Get-JUnique $sizes
    $f['nodes'] = [JNum]::new([string]$vms.Items.Count)
    $zones = [JArr]::new()
    foreach ($x in $vms.Items) { $zones.Items.Add((Get-JPOr $x @('attributes', 'zone') '')) }
    $f['zones'] = Get-JUnique $zones
    $f['node_identity'] = Get-JPOr $vm @('identity', 0, 'type') $null
    $ids = Get-JPOr $vm @('identity', 0, 'identity_ids') ([JArr]::new())
    if ((Get-JCount $ids) -eq 1) { $f['node_identity_id'] = Get-JI $ids 0 } else { $f['node_identity_id'] = $null }
    $f['subnet_id'] = Get-JOr @(
        { Get-JP (Get-LegacyAttr $c 'module.qcluster' 'managed' 'azurerm_network_interface' 'node') @('ip_configuration', 0, 'subnet_id') },
        { Get-JF (Get-LegacyAttr $c '' 'data' 'azurerm_subnet' 'selected') 'id' })
    $f['key_vault_id'] = Get-JOr @(
        { Get-JF (Get-LegacyAttr $c '' 'data' 'azurerm_key_vault' 'cluster') 'id' },
        { Get-JF (Get-LegacyAttr $c 'module.secrets' 'managed' 'azurerm_key_vault' 'cluster') 'id' },
        { Get-JF (Get-LegacyAttr $c 'module.secrets' 'data' 'azurerm_key_vault' 'cluster') 'id' },
        { Get-JF (Get-LegacyAttr $p '' 'managed' 'azurerm_key_vault' 'cluster') 'id' },
        {
            # The vault's ID built from the subscription, the persistent-storage resource group and
            # the vault name (remote-state outputs first, then the persistent-storage outputs).
            $kvSub = Get-JPOr (Split-J (Get-JPOr $vm @('id') '') '/') @(2) $null
            $kvPrg = Get-JOr @(
                { Get-JF $rs 'persistent_storage_resource_group' },
                { Get-JP $p @('outputs', 'persistent_storage_resource_group', 'value') })
            $kvName = Get-JOr @(
                { Get-JF $rs 'keyvault_name' },
                { Get-JP $p @('outputs', 'keyvault_name', 'value') })
            if ((Test-JTruthy $kvSub) -and (Test-JTruthy $kvPrg) -and (Test-JTruthy $kvName)) {
                "/subscriptions/$(Get-JRaw $kvSub)/resourceGroups/$(Get-JRaw $kvPrg)/providers/Microsoft.KeyVault/vaults/$(Get-JRaw $kvName)"
            } else { $null }
        })
    $f['ps_rg'] = Get-JOr @(
        { Get-JF $rs 'persistent_storage_resource_group' },
        { Get-JP $p @('outputs', 'persistent_storage_resource_group', 'value') })
    $refs = [JArr]::new()
    foreach ($x in (Get-LegacyInstances $c 'module.secrets' 'managed' 'azurerm_key_vault_secret' 'cluster').Items) {
        if (-not (Test-JEqual (Get-JF $x 'index_key') 'password')) { continue }
        $at = Get-JF $x 'attributes'
        if (-not ((Test-JTruthy (Get-JF $at 'key_vault_id')) -and (Test-JTruthy (Get-JF $at 'name')))) { continue }
        $refs.Items.Add((Add-JStr (Add-JStr (Get-JF $at 'key_vault_id') '/secrets/') (Get-JF $at 'name')))
    }
    $f['password_ref'] = Get-JI $refs 0
    $f['floats'] = Get-JF (Get-LegacyAttr $c 'module.qprovisioner' 'data' 'azurerm_app_configuration_key' 'floating_ips') 'value'
    $f['prov_identity'] = Get-JF (Get-LegacyAttr $c 'module.qprovisioner' 'data' 'azurerm_user_assigned_identity' 'identity') 'id'
    $rules = Get-LegacyInstances $c 'module.qcluster' 'managed' 'azurerm_network_security_rule' 'cluster_ingress'
    $ssh = [JArr]::new()
    foreach ($x in $rules.Items) {
        if (-not (Test-JEqual (Get-JF $x 'index_key') 'SSH')) { continue }
        $at = Get-JF $x 'attributes'
        $list = Get-JPOr $at @('source_address_prefixes') ([JArr]::new())
        if (-not ($list -is [JArr])) { Stop-Jq "$(Get-JType $list) and array cannot be added" }
        $one = [JArr]::new()
        foreach ($y in $list.Items) { $one.Items.Add($y) }
        if (-not (Test-JEqual (Get-JPOr $at @('source_address_prefix') '') '')) { $one.Items.Add((Get-JF $at 'source_address_prefix')) }
        $ssh.Items.Add($one)
    }
    $f['ssh_cidrs'] = Get-JI $ssh 0
    $icmp = 0
    foreach ($x in $rules.Items) { if (Test-JEqual (Get-JF $x 'index_key') 'ICMP') { $icmp++ } }
    $f['icmp'] = ($icmp -gt 0)
    $f['ssh_key'] = Get-JP $vm @('admin_ssh_key', 0, 'public_key')
    $f['appconfig_public'] = Get-JF (Get-LegacyAttr $c 'module.qprovisioner' 'managed' 'azurerm_app_configuration' 'deployment_config') 'public_network_access'
    $f['uuid'] = Get-JP $c @('outputs', 'qumulo_cluster_uuid', 'value')
    $acc = Get-JOr @({ Get-JF $rs 'persistent_storage_accounts' }, { $null })
    if ($null -eq $acc) {
        $sa = Get-LegacyInstances $p '' 'managed' 'azurerm_storage_account' 'cnq_storage'
        if ($sa.Items.Count -gt 0) { $f['accounts'] = [JNum]::new([string]$sa.Items.Count) } else { $f['accounts'] = $null }
    } else {
        $f['accounts'] = [JNum]::new((Format-JDouble (Get-JCount $acc)))
    }
    $f['soft'] = Get-JP $p @('outputs', 'soft_capacity_limit', 'value')
    $f['replication'] = Get-JF (Get-LegacyAttr $p '' 'managed' 'azurerm_storage_account' 'cnq_storage') 'account_replication_type'
    $f['ps_lock'] = ((Get-LegacyInstances $p '' 'managed' 'azurerm_management_lock' 'resource-group-level').Items.Count -gt 0)
    $disks = [JArr]::new()
    $all = [JArr]::new()
    try { $all = Get-JIter (Get-JF $c 'resources') } catch { if ($null -eq (Get-JqError $_)) { throw } }
    foreach ($res in $all.Items) {
        $mod = Get-JPOr $res @('module') ''
        if (-not ($mod -is [string])) { Stop-Jq 'startswith() requires string inputs' }
        if (-not $mod.StartsWith('module.qcluster.module.disk[', [StringComparison]::Ordinal)) { continue }
        if (-not (Test-JEqual (Get-JF $res 'type') 'azurerm_managed_disk')) { continue }
        foreach ($x in (Get-JIter (Get-JF $res 'instances')).Items) { $disks.Items.Add((Get-JP $x @('attributes', 'storage_account_type'))) }
    }
    $f['disk_types'] = Get-JUnique $disks
    return $f
}

# Floating IPs as the legacy provisioner last sent them to Qumulo Core (a comma list; ranges a.b.c.x-y
# counted), as a number.
function Get-LegacyFloatCount($Floats) {
    $total = $null
    foreach ($x in (Split-J (Get-JAlt $Floats '') ',').Items) {
        $t = [regex]::Replace($x, '^\s+|\s+$', '')
        if ($t -ceq '') { continue }
        $inv = [Globalization.CultureInfo]::InvariantCulture
        if ($t -cmatch '\A([0-9]+\.){3}[0-9]+-[0-9]+\z') {
            $hi = [double]::Parse($t.Split('-')[1], $inv)
            $lo = [double]::Parse($t.Split('-')[0].Split('.')[3], $inv)
            $n = $hi - $lo + 1
        } elseif ($t -cmatch '\A([0-9]+\.){3}[0-9]+-([0-9]+\.){3}[0-9]+\z') {
            $hi = [double]::Parse($t.Split('-')[1].Split('.')[3], $inv)
            $lo = [double]::Parse($t.Split('-')[0].Split('.')[3], $inv)
            $n = $hi - $lo + 1
        } else {
            $n = [double]1
        }
        if ($null -eq $total) { $total = [double]$n } else { $total += $n }
    }
    if ($null -eq $total) { return [double]0 }
    return [double]$total
}

# A setting that is in use, that is, not null, false or empty.
function Test-InUse($V) {
    return -not ($null -eq $V -or (Test-JEqual $V $false) -or (Test-JEqual $V '') -or (Test-JEqual $V ([JArr]::new())) -or (Test-JEqual $V (New-JObj)))
}
function Invoke-Legacy {
    $old = $script:OldDir
    $new = $script:NewDir
    $core = $script:Core
    $psDir = PathJoin $old 'persistent-storage'
    say "== Legacy azure-terraform-cnq checkout: $old"
    if ($core -ceq '') { die 'a legacy move needs -CoreVersion: the Qumulo Core version the cluster runs now (read it from the cluster, not from tfvars)' }
    if (-not ($core -cmatch '\A[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?\z')) { die "-CoreVersion: not a release version (x.y.z or x.y.z.w): $core" }
    if (-not (Test-VersionGe $core '7.9.2')) {
        die "Qumulo Core $core is older than 7.9.2. The provider recommends 7.9.2 or later: older versions may not work with the node images it uses. Upgrade Qumulo Core on the cluster first."
    }

    # The legacy state is the record of what runs; tfvars often drift from it. Without it the
    # values can't be carried reliably, so the move stops.
    $st = $script:LegacyStatePath
    if ($st -ceq '' -and (Test-FileFollow (PathJoin $old 'terraform.tfstate'))) {
        foreach ($tf in @(Get-TfFiles $old)) {
            if (Test-BackendBlock $tf) {
                die "the legacy checkout keeps its state in a backend ($([IO.Path]::GetFileName($tf))), so $(PathJoin $old 'terraform.tfstate') is not its state. Run 'terraform state pull > legacy.tfstate' in $old and pass -LegacyState legacy.tfstate"
            }
        }
        $st = PathJoin $old 'terraform.tfstate'
    }
    if ($st -ceq '') { die "no legacy state found. Run 'terraform state pull > legacy.tfstate' in $old (it reads the state wherever its backend keeps it) and pass -LegacyState legacy.tfstate" }
    $cState = Read-LegacyState $st
    if ($null -eq $cState) { die "$st is not a Terraform state file" }
    $pst = $script:LegacyStorageStatePath
    if ($pst -ceq '' -and (Test-FileFollow (PathJoin $psDir 'terraform.tfstate'))) {
        $pst = PathJoin $psDir 'terraform.tfstate'
        foreach ($tf in @(Get-TfFiles $psDir)) {
            if (Test-BackendBlock $tf) {
                warn 'legacy: persistent-storage/ keeps its state in a backend, so its terraform.tfstate is ignored; pass -LegacyStorageState for the storage checks.'
                $pst = ''
                break
            }
        }
    }
    $pState = $null
    if ($pst -cne '') {
        $pState = Read-LegacyState $pst
        if ($null -eq $pState) { die "$pst is not a Terraform state file" }
    }

    $out = PathJoin $new 'terraform.tfvars'
    if (-not $script:Dry -and [IO.File]::Exists($out) -and [IO.File]::ReadAllText($out).Contains($marker) -and -not $script:ForceMode) {
        die "$out was already written by this script; rerun with -Force to replace it"
    }

    $cr = Read-Set $old
    if ($null -eq $cr) { Stop-Upgrade 1 '' }
    if ([IO.File]::Exists((PathJoin $psDir 'variables.tf'))) {
        $pr = Read-Set $psDir
        if ($null -eq $pr) { Stop-Upgrade 1 '' }
    } else {
        $pr = @{ Set = (New-JObj); Defaults = (New-JObj) }
        warn 'legacy: no persistent-storage/ next to the legacy compute root; its settings are only checked through the compute state.'
    }

    # Facts from the states.
    $fx = $null
    try { $fx = Get-LegacyFacts $cState $pState } catch { Resolve-JqError $_ 1 "could not read $st" }

    $dun = ''
    if (Test-JTruthy ($fx['dun'])) { $dun = Get-JRaw ($fx['dun']) }
    $rg = ''
    $rgv = Get-JAlt (Get-JAlt ($fx['rg']) ($fx['dun'])) $null
    if ($null -ne $rgv) { $rg = Get-JRaw $rgv }
    if ($dun -ceq '') { die "$st holds no deployment_unique_name; is it the legacy compute root's state (not persistent-storage's)?" }
    if (-not (Test-JTruthy ($fx['key_vault_id']))) {
        $noPs = if ($pst -ceq '') { ', and no persistent-storage state was given' } else { '' }
        die "the legacy Key Vault isn't in $st$noPs; the import needs it. Pass -LegacyStorageState, or find the vault (the one listing the cluster's storage accounts) and set key_vault_id by hand."
    }
    $nodes = ConvertTo-JDouble ($fx['nodes'])
    if (-not ($nodes -gt 0)) { die "$st holds no node VMs; the cluster is gone or the state is from before its first apply" }
    say "  cluster: $dun in resource group $rg ($(Get-JRaw ($fx['nodes'])) nodes)"

    # The legacy values: the set ones over the defaults, for compute ($a) and persistent storage ($q).
    $a = New-JObj
    foreach ($k in @(Get-JKeys $cr.Defaults)) { $a[$k] = $cr.Defaults[$k] }
    foreach ($k in @(Get-JKeys $cr.Set)) { $a[$k] = $cr.Set[$k] }
    $q = New-JObj
    foreach ($k in @(Get-JKeys $pr.Defaults)) { $q[$k] = $pr.Defaults[$k] }
    foreach ($k in @(Get-JKeys $pr.Set)) { $q[$k] = $pr.Set[$k] }

    # Refusals: states the wrapper can't take over as they are.
    $why = ''
    try {
        $tnc = $a['q_target_node_count']
        $cnc = $a['q_cluster_node_count']
        $nc = $a['q_node_count']
        $azEnv = Get-JAlt ($a['az_environment']) 'public'
        if ($fx['sizes'].Items.Count -gt 1) {
            $why = "the node VMs have different sizes ($(Join-J ($fx['sizes']) ', ')); the wrapper has one vm_type. Finish the legacy resize first."
        } elseif (($null -ne $tnc -and (Compare-J $tnc $nc) -lt 0) -or ($null -ne $cnc -and (Compare-J $cnc $nc) -lt 0)) {
            $why = 'the legacy tfvars ask for fewer cluster members than VMs (an unfinished shrink). Set q_node_count to the target, apply with the legacy module, then move.'
        } elseif (-not ((Test-JEqual $azEnv 'public') -or (Test-JEqual $azEnv 'usgovernment'))) {
            $why = "az_environment $(Get-JRaw ($a['az_environment'])) is not one the wrapper supports (public or usgovernment)."
        } elseif ($null -ne $q['az_subscription_id'] -and $null -ne $fx['subscription'] -and
            ((ConvertTo-JLower ($q['az_subscription_id'])) -cne (ConvertTo-JLower ($fx['subscription'])))) {
            $why = "the persistent storage is in another subscription than the cluster; the wrapper can't express that."
        }
    } catch { Resolve-JqError $_ 5 }
    if ($why -cne '') { die "legacy: $why" }

    # Floating IPs as the legacy provisioner last sent them to Qumulo Core. When the state has no
    # floating_ips data source, the tfvars cluster_floating_ips stand in (more than 24 entries: only
    # the first, as the legacy module's max_length bug sent them).
    $fsrc = 'state'
    $floats = $fx['floats']
    $nfloat = [double]0
    try {
        if ($null -eq $floats) {
            $fsrc = 'tfvars'
            $cfl = Get-JAlt ($a['cluster_floating_ips']) ([JArr]::new())
            if ((Get-JCount $cfl) -gt 24) {
                $one = [JArr]::new()
                $one.Items.Add((Get-JI $cfl 0))
                $cfl = $one
            }
            $floats = Join-J $cfl ','
        }
        $nfloat = Get-LegacyFloatCount $floats
    } catch { Resolve-JqError $_ 5 }
    $nfloatText = Format-JDouble $nfloat

    # The wrapper's values. variable-changes.json lists the settings that carry over as they are; the
    # computed ones are worked out here.
    $v = New-JObj
    $v['azure_environment'] = 'public'
    $v['cluster_product_type'] = 'HOT'
    $legacyTo = (Get-VariableChanges)['legacy_to_wrapper']
    foreach ($k in @(Get-JKeys $legacyTo['root'])) {
        $rule = $legacyTo['root'][$k]
        if ($rule.Contains('to') -and -not $rule.Contains('computed') -and (Test-InUse ($a[$k]))) { $v[$rule['to']] = $a[$k] }
    }
    try {
        $dn = ConvertTo-JLower ($a['deployment_name'])
        $dn = [regex]::Replace($dn, '^-+', '')
        $dn = Get-JPrefix $dn 15
        $dn = [regex]::Replace($dn, '-+$', '')
        $v['deployment_name'] = $dn
        $v['azure_subscription_id'] = Get-JAlt ($fx['subscription']) ($a['az_subscription_id'])
        if (Test-JTruthy ($fx['location'])) { $v['location'] = $fx['location'] }
        else { $v['location'] = [regex]::Replace((ConvertTo-JLower ($a['az_location'])), '\s', '') }
        $v['resource_group_name'] = Get-JAlt ($fx['rg']) ($fx['dun'])
        $v['subnet_id'] = $fx['subnet_id']
        $zs = [JArr]::new()
        foreach ($z in $fx['zones'].Items) { if (-not (Test-JEqual $z '')) { $zs.Items.Add($z) } }
        if ($zs.Items.Count -gt 0) { $v['availability_zones'] = $zs }
        $v['vm_type'] = Get-JI ($fx['sizes']) 0
        $v['node_count'] = $fx['nodes']
        $v['cluster_version'] = $core
        $v['admin_pwd_or_keyvault_secret_id'] = Get-JAlt ($fx['password_ref']) ($a['q_cluster_admin_password'])
        $v['networking_mode'] = 'qumulo_managed'
        if ($nfloat -ge 3) { $v['floating_ip_count'] = [JNum]::new($nfloatText) } else { $v['floating_ip_count'] = [JNum]::new('0') }
        if ($nfloat -ge 3 -and -not (Test-JEqual (Get-JAlt ($a['q_cluster_fqdn']) '') '')) { $v['cluster_fqdn'] = $a['q_cluster_fqdn'] }
        if (-not (Test-JEqual (Get-JAlt ($fx['ssh_cidrs']) ([JArr]::new())) ([JArr]::new()))) { $v['allow_cidrs'] = $fx['ssh_cidrs'] }
        else { $v['allow_cidrs'] = Get-JAlt ($a['q_cluster_allow_cidrs']) (New-JStrArr @('10.0.0.0/16')) }
        $v['nsg_allow_ingress_icmp'] = $fx['icmp']
        $v['key_vault_id'] = $fx['key_vault_id']
        if ($null -ne $fx['ps_rg'] -and
            ((ConvertTo-JLower ($fx['ps_rg'])) -cne (ConvertTo-JLower (Get-JAlt ($fx['rg']) ($fx['dun']))))) {
            $v['persistent_storage_resource_group'] = $fx['ps_rg']
        }
        $v['soft_capacity_limit_tb'] = Get-JAlt (Get-JAlt ($fx['soft']) ($q['q_cluster_soft_capacity_limit'])) ([JNum]::new('500'))
        $userAssigned = Test-JRegex (Get-JAlt ($fx['node_identity']) '') 'UserAssigned'
        if ($userAssigned -and $null -ne $fx['node_identity_id']) { $v['cluster_node_identity_id'] = $fx['node_identity_id'] }
        if ($userAssigned -and $null -ne $fx['prov_identity']) { $v['provisioner_identity_id'] = $fx['prov_identity'] }
        $v['deletion_protection'] = $false
        if ((Test-JEqual ($fx['appconfig_public']) 'Disabled') -and $null -ne $fx['uuid']) { $v['cluster_uuid'] = $fx['uuid'] }
        if (-not (Test-JEqual (Get-JAlt ($a['admin_ssh_public_key_path']) '') '')) {
            $kp = $a['admin_ssh_public_key_path']
            if (-not ($kp -is [string])) { Stop-Jq 'startswith() requires string inputs' }
            # Relative paths are relative to the legacy checkout. On Windows a drive path (C:\keys\a.pub) is
            # absolute too, and the result uses forward slashes, which Terraform takes on every platform.
            if (-not ([IO.Path]::IsPathRooted($kp) -or $kp.StartsWith('~', [StringComparison]::Ordinal))) {
                if ($kp.StartsWith('./', [StringComparison]::Ordinal)) { $kp = $kp.Substring(2) }
                $kp = [IO.Path]::GetFullPath((PathJoin $old $kp))
            }
            if ($OnWindows) { $kp = $kp.Replace('\', '/') }
            $v['ssh_public_key_path'] = $kp
        }
    } catch { Resolve-JqError $_ 5 }
    $vals = New-JObj
    foreach ($k in @(Get-JKeys $v)) { if ($null -ne $v[$k]) { $vals[$k] = $v[$k] } }

    # deployment_name must still be a valid wrapper name after lowercasing.
    if (-not ($vals['deployment_name'] -cmatch '^[a-z0-9][a-z0-9-]{0,13}[a-z0-9]$')) {
        die "legacy: deployment_name $(Get-JRaw ($a['deployment_name'])) can't become a wrapper deployment_name (2-15 lowercase letters, digits, interior hyphens)"
    }

    # The SSH key file: kept where it is when it exists, else written from the key in the legacy state.
    $keyfile = ''
    $keytmp = ''
    if (Test-JTruthy ($vals['ssh_public_key_path'])) {
        $kf = Get-JRaw ($vals['ssh_public_key_path'])
        if ($kf.StartsWith('~', [StringComparison]::Ordinal)) { $kf = $HOME + $kf.Substring(1) }
        if (-not (Test-FileFollow $kf)) {
            if (Test-JTruthy ($fx['ssh_key'])) {
                $keyfile = 'legacy-admin-ssh-key.pub'
                $keytmp = New-TmpName 'key' '.pub'
                Write-Utf8 $keytmp ((Get-JRaw ($fx['ssh_key'])) + "`n")
                warn "legacy: the SSH public key $kf isn't on this machine; the key from the legacy state is written to $new/$keyfile instead."
                $vals['ssh_public_key_path'] = $keyfile
            } else {
                warn "legacy: the SSH public key $kf isn't on this machine; point ssh_public_key_path at a copy of it."
            }
        }
    } elseif (Test-JTruthy ($fx['ssh_key'])) {
        $keyfile = 'legacy-admin-ssh-key.pub'
        $keytmp = New-TmpName 'key' '.pub'
        Write-Utf8 $keytmp ((Get-JRaw ($fx['ssh_key'])) + "`n")
        $vals['ssh_public_key_path'] = $keyfile
    }

    $said = Get-JRaw (Get-JAlt ($a['q_cluster_version']) 'nothing')
    $comments = New-JObj
    $comments['deployment_name'] = [string[]]@("The legacy deployment_name, lowercased for the wrapper. The cluster keeps its legacy resource names: the provider uses the unique name in the import ID ($(Get-JRaw ($fx['dun']))).")
    $comments['resource_group_name'] = [string[]]@('From the legacy state. The import ID must use exactly this string.')
    $comments['location'] = [string[]]@('From the node VMs in the legacy state.')
    $comments['subnet_id'] = [string[]]@('From the node NICs in the legacy state. After the import, compare it with subnet_id in terraform state show, letter case included: any difference replaces the cluster.')
    $comments['availability_zones'] = [string[]]@('The zones the node VMs run in now (legacy state). A different list rebuilds every node.')
    $comments['vm_type'] = [string[]]@('The size of the node VMs (legacy state). A different size rebuilds every node.')
    $comments['node_count'] = [string[]]@('The number of node VMs (legacy state).')
    $comments['cluster_name'] = [string[]]@("From the legacy q_cluster_name. Check it against the name the cluster reports; it can't change after the first apply.")
    $comments['cluster_version'] = [string[]]@("The version the cluster runs now, from -CoreVersion (the legacy tfvars said $said).")
    if (Test-JTruthy ($fx['password_ref'])) {
        $comments['admin_pwd_or_keyvault_secret_id'] = [string[]]@('The legacy Key Vault secret that holds the admin password. The legacy compute workspace owns this secret: never run destroy there after the move.')
    } else {
        $comments['admin_pwd_or_keyvault_secret_id'] = [string[]]@('The plaintext legacy password; prefer a Key Vault secret ID.')
    }
    $comments['networking_mode'] = [string[]]@("Qumulo Core manages the floating IPs of every legacy cluster. It can't change after the import.", "To confirm it: GET /v1/network/settings returns 200 on a Qumulo Managed cluster.")
    if ($fsrc -ceq 'state') { $fipc = "The floating IPs the legacy provisioner last gave Qumulo Core ($nfloatText)." }
    else { $fipc = "CHECK: from the legacy tfvars cluster_floating_ips ($nfloatText); the state doesn't record them." }
    $comments['floating_ip_count'] = [string[]]@($fipc + ' After the import, compare with length(floating_ips) in terraform state show.')
    $comments['allow_cidrs'] = [string[]]@("The sources of the legacy NSG's inbound rules (legacy state).")
    $comments['nsg_allow_ingress_icmp'] = [string[]]@('Whether the legacy NSG allowed ICMP (legacy state).')
    $comments['tags'] = [string[]]@("The legacy az_tags. Azure import doesn't read tags back, so the first plan updates them in place.")
    $comments['key_vault_id'] = [string[]]@('The legacy Key Vault (legacy state). The provider finds the storage accounts through it.')
    $comments['persistent_storage_resource_group'] = [string[]]@('The legacy persistent-storage resource group (legacy state).')
    $comments['soft_capacity_limit_tb'] = [string[]]@("CHECK: set this to the cluster's capacity limit (qq capacity_clamp_get, or GET /v1/capacity/clamp), in TB (decimal). The legacy setting can differ from it. The first apply records this value without comparing it, and the wrapper can never lower it later.")
    $comments['provisioner_identity_id'] = [string[]]@("The legacy provisioner identity (legacy state). Import can't recover it.")
    $comments['cluster_node_identity_id'] = [string[]]@("The node VMs' identity (legacy state). The import recovers it too: if terraform state show differs (letter case included), copy that value here.")
    $comments['deletion_protection'] = [string[]]@('false keeps the first plan free of changes, even if the cluster has delete locks: the provider looks only at its own and leaves others alone. true adds the provider''s locks to the VMs and storage accounts (needs Microsoft.Authorization/locks/*).')
    $comments['cluster_uuid'] = [string[]]@('From the legacy state: the App Configuration store is private, so the provider may not read it.')
    $comments['ssh_public_key_path'] = [string[]]@('The legacy admin SSH key. Nodes the wrapper builds take it for user qumulo; legacy nodes keep it for adminuser.')

    # Warnings: what the move leaves behind or changes, in the order upgrade.sh's jq program emits
    # them. All are worked out before any is given: a jq error there is fatal, as in bash.
    $dnNew = Get-JRaw ($vals['deployment_name'])
    $legacyWarnings = @(
        { if (-not (Test-JEqual ($a['deployment_name']) $dnNew)) { "deployment_name $(Get-JRaw ($a['deployment_name'])) becomes $dnNew (the wrapper takes 2-15 lowercase letters, digits and interior hyphens). The cluster keeps its legacy names; never change deployment_name after the first apply, or the provider plans a new cluster." } },
        { if ($nfloat -eq 1 -or $nfloat -eq 2) { "the cluster has $nfloatText floating IP(s); the wrapper accepts 0 or 3-100, so floating_ip_count is 0 and cluster_fqdn is left out. Qumulo Core keeps the addresses." } },
        { if (-not (Test-JEqual (Get-JAlt ($a['q_cluster_fqdn']) '') '') -and $nfloat -lt 3) { 'q_cluster_fqdn is left out: the wrapper sets cluster_fqdn only with floating IPs.' } },
        { if (-not (Test-JEqual (Get-JAlt (Get-JI ($fx['sizes']) 0) '') (Get-JAlt ($a['q_vm_type']) ''))) { "the legacy tfvars say q_vm_type $(Get-JRaw ($a['q_vm_type'])), but the nodes are $(Get-JRaw (Get-JI ($fx['sizes']) 0)); the nodes win." } },
        { if (-not (Test-JEqual ($fx['nodes']) ($a['q_node_count']))) { "the legacy tfvars say q_node_count $(Get-JRaw ($a['q_node_count'])), but $(Get-JRaw ($fx['nodes'])) node VMs run; the VMs win." } },
        {
            if ((Test-JTruthy ($a['q_cluster_allow_cidrs'])) -and $null -ne $fx['ssh_cidrs']) {
                $sshList = Get-JAlt ($fx['ssh_cidrs']) ([JArr]::new())
                # jq evaluates the right side of != first.
                $tfvSorted = Sort-J ($a['q_cluster_allow_cidrs'])
                if (-not (Test-JEqual (Sort-J $sshList) $tfvSorted)) { "the legacy NSG allows $(Join-J $sshList ', '), not the tfvars' q_cluster_allow_cidrs; the NSG wins." }
            }
        },
        { if ((Test-JRegex (Get-JAlt ($fx['node_identity']) '') 'UserAssigned') -and $null -eq $fx['prov_identity']) { "the nodes use a user-assigned identity but the legacy provisioner had none. The provider then gives its provisioner VM an identity of its own and grants it access to the App Configuration store and a Key Vault secret, which needs the right to create role assignments. To avoid that, set provisioner_identity_id to an identity with the provisioner's rights before the first apply." } },
        { if (-not (Test-JRegex (Get-JAlt ($fx['node_identity']) '') 'UserAssigned') -and $null -ne $fx['prov_identity']) { "the legacy provisioner had a user-assigned identity but the nodes don't; provisioner_identity_id is left out, since with it set the provider grants new nodes no access to the storage accounts and Key Vault." } },
        { if ((Test-JEqual ($a['skip_rbac_role_creation']) $true) -and $null -eq $fx['node_identity']) { 'skip_rbac_role_creation was set and the nodes have no identity; the provider will create a node identity and role assignments, which needs rights the legacy deployment avoided.' } },
        { if (Test-JEqual (Get-JAlt ($a['package_format']) 'deb') 'rpm') { "the nodes run RHEL. Nodes the wrapper builds later use the provider's default (Ubuntu) image unless you set one, and setting one rebuilds every node." } },
        { if ($fx['disk_types'].Items.Count -gt 1) { "the nodes' data disks mix types ($(Join-J ($fx['disk_types']) ', ')). The provider then refuses to add nodes until every node is replaced." } },
        { if ((Test-JEqual ($q['az_lock_rg']) $true) -and ((ConvertTo-JLower (Get-JAlt ($fx['ps_rg']) '')) -ceq (ConvertTo-JLower $rg))) { 'the persistent-storage delete lock is on the cluster resource group, so it blocks removing the provisioner VM, node replacement, scale-down and destroy. Lift it before the first apply.' } elseif (Test-JTruthy ($fx['ps_lock'])) { "the legacy delete lock on the persistent-storage resource group stays; the wrapper doesn't manage it." } },
        { if (Test-JEqual ($a['q_replacement_cluster']) $true) { "this legacy checkout is a replacement deployment; the cluster taken over is its own ($(Get-JRaw ($fx['dun']))), not q_existing_deployment_unique_name." } },
        {
            $ct = Get-JAlt (Get-JAlt ($a['az_tags']) ($a['tags'])) $null
            $pt = Get-JAlt (Get-JAlt ($q['az_tags']) ($q['tags'])) $null
            if (-not (Test-JEqual $ct $pt) -and $null -ne $pt) { 'the persistent-storage tags differ from the compute tags; the wrapper has one tag map, applied to the storage accounts too.' }
        },
        {
            if ($null -ne $fx['soft'] -and $null -ne $fx['accounts']) {
                if (-not ($fx['soft'] -is [JNum])) { Stop-Jq "$(Get-JType ($fx['soft'])) and number cannot be divided" }
                $want = [Math]::Min([Math]::Max([Math]::Ceiling((ConvertTo-JDouble ($fx['soft'])) / 200), 5), 100)
                $have = $fx['accounts']
                if (-not ($have -is [JNum] -and (ConvertTo-JDouble $have) -eq $want)) {
                    "the cluster has $(Get-JRaw $have) storage accounts; the provider expects $(Format-JDouble $want) for $(Get-JRaw ($fx['soft'])) TB, which skews later capacity increases."
                }
            }
        },
        { if ($fsrc -ceq 'tfvars') { "the state doesn't record the floating IPs the legacy provisioner gave Qumulo Core; floating_ip_count $nfloatText is from the tfvars cluster_floating_ips. Check it against the cluster before the import." } },
        { if ((Test-JEqual ($a['enable_trusted_launch']) $true) -and -not (Test-JEqual ($cr.Defaults['enable_trusted_launch']) $true)) { 'Trusted Launch stays on the existing nodes; nodes the wrapper builds later get it only on v4 sizes.' } },
        { if ((Test-JTruthy ($a['private_ip_address_host_offset'])) -and -not (Test-JEqual ($a['private_ip_address_host_offset']) ($cr.Defaults['private_ip_address_host_offset']))) { 'private_ip_address_host_offset no longer applies: nodes the wrapper adds get addresses from Azure.' } },
        { if (-not (Test-JEqual (Get-JAlt ($a['az_storage_acnt_name']) '') '')) { "the legacy install-package storage account $(Get-JRaw ($a['az_storage_acnt_name'])) is no longer used (the provider downloads Qumulo Core itself); clean it up after the move." } },
        {
            # The dropped settings in use whose reason is a warning; several can share one.
            $seen = [System.Collections.Generic.List[string]]::new()
            foreach ($pair in @(@('root', $a), @('persistent-storage', $q))) {
                $list = $legacyTo[$pair[0]]
                foreach ($k in @(Get-JKeys $list)) {
                    if ($list[$k].Contains('warn') -and (Test-InUse ($pair[1][$k])) -and -not ($seen -ccontains $list[$k]['dropped'])) { $seen.Add($list[$k]['dropped']) }
                }
            }
            $seen -join "`n"
        }
    )
    $wall = [System.Collections.Generic.List[string]]::new()
    try {
        foreach ($wsb in $legacyWarnings) {
            $wout = & $wsb
            if ($null -eq $wout) { continue }
            # As bash reads jq -r's output: one warning per line.
            foreach ($wl in ([string]$wout).Split([char]10)) { $wall.Add($wl) }
        }
    } catch { Resolve-JqError $_ 1 'internal error: the legacy warnings could not be worked out' }
    foreach ($wl in $wall) { if ($wl -cne '') { warn "legacy: $wl" } }
    $left = @(foreach ($m in @('root', 'persistent-storage')) {
            $list = $legacyTo[$m]
            if ($m -ceq 'root') { $set = $cr.Set; $lead = '' } else { $set = $pr.Set; $lead = 'persistent-storage/' }
            foreach ($k in @(Get-JKeys $list)) {
                if (-not $list[$k].Contains('dropped') -or $list[$k].Contains('warn') -or -not $set.Contains($k)) { continue }
                if ($m -ceq 'root' -or -not (Test-JEqual ($set[$k]) ($cr.Set[$k]))) { $lead + $k }
            }
        })
    if ($left.Count -gt 0) { say "  not carried: $($left -join ', ') (tools/upgrade/variable-changes.json says why)" }

    # The new release's own checks on these values, run where Terraform will run.
    $check = New-TmpName 'check' '.json'
    $checkVals = New-JObj
    foreach ($k in @(Get-JKeys $vals)) { $checkVals[$k] = $vals[$k] }
    if ($keyfile -cne '') { $checkVals['ssh_public_key_path'] = $keytmp }
    Write-Utf8 $check (ConvertTo-JText $checkVals)
    $probed = Invoke-Probe -Vtf (PathJoin $new 'variables.tf') -Base $new -VarFiles ([string[]]@($check))
    if ($null -eq $probed) {
        warn "legacy: the new release rejects these values (Terraform's errors above). Fix terraform.tfvars before the import."
        $script:Rc = 2
    }

    $script:ImportId = "$(Get-JRaw ($vals['azure_subscription_id']))/$rg/$dun"
    $uuid = Get-JRaw (Get-JAlt ($fx['uuid']) 'not recorded')
    $repl = ''
    try {
        if (Test-JTruthy ($fx['replication'])) { $repl = Add-JStr '; legacy: ' ($fx['replication']) }
    } catch { Resolve-JqError $_ 5 }
    $date = [DateTime]::UtcNow.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
    $notes = @(
        "# Converted from the legacy azure-terraform-cnq checkout $old on $date, with its state.",
        "# The release's example file is terraform.tfvars.release.",
        '#',
        '# Import the running cluster before you plan or apply. The steps are in README.md, under "From the',
        '# legacy azure-terraform-cnq module".',
        "#   Import ID:           $($script:ImportId)",
        "#   Legacy cluster UUID: $uuid (compare it with cluster_uuid after the import)",
        '#',
        "# Not written, on purpose: storage_replication_type (read from the storage accounts$repl),",
        '# images (setting one rebuilds every node), and the',
        '# private-endpoint settings. nexus_api_token_or_keyvault_secret_id is needed (or QUMULO_NEXUS_API_TOKEN):',
        '# a cluster not yet registered in Nexus shows a registration update on the first plan.') -join "`n"

    # A legacy backend points at the legacy state: using it here would plan the legacy resources away.
    foreach ($tf in @(Get-TfFiles $old)) {
        if (Test-BackendBlock $tf) {
            warn "legacy: $([IO.Path]::GetFileName($tf)) holds the legacy backend and isn't carried; give the new checkout a state of its own."
            break
        }
    }

    say "  writing $($vals.PSBase.Count) variables to $out"
    if (-not $script:Dry) {
        if ([IO.File]::Exists($out) -and -not [IO.File]::ReadAllText($out).Contains($marker)) {
            Move-FileOver $out (PathJoin $new 'terraform.tfvars.release')
        }
        Write-Tfvars $vals (PathJoin $new 'variables.tf') $out $notes $comments
        if ($keyfile -cne '') {
            $kdst = PathJoin $new $keyfile
            if (-not [IO.File]::Exists($kdst)) {
                [IO.File]::WriteAllBytes($kdst, [byte[]]@())
                Set-PrivateMode $kdst
            }
            [IO.File]::WriteAllBytes($kdst, [IO.File]::ReadAllBytes($keytmp))
            say "  wrote $kdst"
        }
    }
}

# --- In place (-InPlace) -------------------------------------------------------------------------
# The checkout is already the new release (the user updated it with git); the release's pristine
# files come from git at $script:RefName, the old release's variables.tf at $script:FromRefName.
# Only read-only git commands run here, plus one 'git fetch --tags'.

# Runs git and returns its exit code, its output as bytes and as text, and its errors.
function Invoke-Git([string[]]$GitArgs) {
    $psi = [System.Diagnostics.ProcessStartInfo]::new($script:GitPath)
    if ($null -ne $psi.PSObject.Properties['ArgumentList']) { foreach ($arg in $GitArgs) { $psi.ArgumentList.Add($arg) } }
    else { $psi.Arguments = (@($GitArgs | ForEach-Object { ConvertTo-WinArg $_ }) -join ' ') }
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardErrorEncoding = $Utf8NoBom
    $proc = [System.Diagnostics.Process]::Start($psi)
    $errTask = $proc.StandardError.ReadToEndAsync()
    # The bytes as git wrote them (git show): no decoding, no line-ending changes.
    $ms = [IO.MemoryStream]::new()
    $proc.StandardOutput.BaseStream.CopyTo($ms)
    $proc.WaitForExit()
    $bytes = $ms.ToArray()
    return [pscustomobject]@{ Code = $proc.ExitCode; Bytes = $bytes; Out = $Utf8NoBom.GetString($bytes); Err = $errTask.Result }
}
# git -C <checkout> <args>
function Invoke-CoGit([string[]]$GitArgs) { return (Invoke-Git ([string[]]@(@('-C', $script:CheckoutDir) + @($GitArgs)))) }
# <ref>:./<path>, relative to the checkout (the wrapper may be a folder of a larger repository).
function Get-RelSpec([string]$P) { return ($script:RefName + ':./' + $P) }
# Save-GitFile <git ref> <path relative to the checkout> <out>: the file at that ref; $false when
# the ref doesn't have it (bash: show_at).
function Save-GitFile([string]$GitRef, [string]$P, [string]$Out) {
    $spec = $GitRef + ':./' + $P
    $r = Invoke-CoGit @('cat-file', '-e', $spec)
    if ($r.Code -ne 0) { return $false }
    $r = Invoke-CoGit @('show', $spec)
    if ($r.Code -ne 0) { [Console]::Error.Write($r.Err); return $false }
    [IO.File]::WriteAllBytes($Out, [byte[]]$r.Bytes)
    return $true
}
# Save-RelFile <path relative to the checkout> <out>: the file at the release's ref.
function Save-RelFile([string]$P, [string]$Out) { return (Save-GitFile $script:RefName $P $Out) }
# git fetch --tags, its output on stderr (as bash's >&2).
function Invoke-FetchTags {
    $r = Invoke-CoGit @('fetch', '--tags')
    [Console]::Error.Write($r.Out)
    [Console]::Error.Write($r.Err)
    return ($r.Code -eq 0)
}
# A file's bytes without carriage returns, as base64 (bash: tr -d '\r').
function Get-NoCrKey([string]$P) {
    $b = [IO.File]::ReadAllBytes($P)
    $l = [System.Collections.Generic.List[byte]]::new($b.Length)
    foreach ($x in $b) { if ($x -ne 13) { $l.Add($x) } }
    return [Convert]::ToBase64String($l.ToArray())
}
# Equal apart from line endings (a checkout with core.autocrlf has CRLF files).
function Test-SameText([string]$A, [string]$B) {
    if (-not ([IO.File]::Exists($A) -and [IO.File]::Exists($B))) { return $false }
    return ((Get-NoCrKey $A) -ceq (Get-NoCrKey $B))
}
function Test-ConflictMarkers([string]$P) {
    foreach ($line in [IO.File]::ReadAllLines($P)) {
        if ($line -cmatch '^(<<<<<<< |=======[ \t\n\r\f\v]*$|>>>>>>> )') { return $true }
    }
    return $false
}
# <file>.pre-upgrade-<stamp>, never an existing name.
function Get-PreUpgradeName([string]$P) {
    $n = "$P.pre-upgrade-$($script:InPlaceStamp)"
    $i = 2
    while (Test-Exists $n) { $n = "$P.pre-upgrade-$($script:InPlaceStamp)-$i"; $i++ }
    return $n
}
# A file's lines without carriage returns (bash: tr -d '\r' | ...); no last empty line for a final newline.
function Get-NoCrLines([string]$P) {
    $t = [IO.File]::ReadAllText($P).Replace("`r", '')
    if ($t -ceq '') { return }
    $ls = $t.Split([char]10)
    $end = $ls.Count
    if ($ls[$end - 1] -ceq '') { $end-- }
    for ($i = 0; $i -lt $end; $i++) { $ls[$i] }
}
# What follows a file's header, up to and including its first empty line (bash: sed '1,/^$/d').
function Get-TfvarsBody([string]$Text) {
    $ls = $Text.Replace("`r", '').Split([char]10)
    for ($i = 1; $i -lt $ls.Count; $i++) {
        if ($ls[$i] -ceq '') { return [string]::Join("`n", $ls, $i + 1, $ls.Count - $i - 1) }
    }
    return ''
}

# The checkout's tracked .tf files, backend.tf aside, are the ones at the ref (line endings aside).
# A release that changes no variable still changes something here (main.tf, versions.tf).
function Test-VarsMatch {
    $r = Invoke-CoGit @('diff', '--quiet', '--ignore-cr-at-eol', $script:RefName, '--', '*.tf', ':(exclude)backend.tf', ':(exclude)tools/least-privilege/backend.tf')
    return ($r.Code -eq 0)
}

function Resolve-InPlaceRef {
    $co = $script:CheckoutDir
    $given = $true
    if ($script:RefName -ceq '') {
        $given = $false
        $r = Invoke-CoGit @('describe', '--tags', '--abbrev=0')
        if ($r.Code -ne 0) {
            say 'No release tag behind HEAD locally; fetching tags from the remote.'
            $script:Fetched = $true
            if (-not (Invoke-FetchTags)) { die "git fetch --tags failed in $co; pass the release's tag with -Ref" }
            $r = Invoke-CoGit @('describe', '--tags', '--abbrev=0')
            if ($r.Code -ne 0) { die "no release tag behind HEAD in $co, even after fetching tags; pass the release's tag with -Ref" }
        }
        $script:RefName = $r.Out.Trim()
        # The latest local tag behind HEAD may be an older release when the new release's tag was never
        # fetched: the checkout's .tf files tell.
        if (-not (Test-VarsMatch)) {
            if (-not $script:Fetched) {
                say "The checkout's .tf files aren't the ones at $($script:RefName), the latest local tag behind HEAD; fetching tags from the remote."
                $script:Fetched = $true
                if (Invoke-FetchTags) {
                    $r = Invoke-CoGit @('describe', '--tags', '--abbrev=0')
                    if ($r.Code -eq 0) { $script:RefName = $r.Out.Trim() }
                }
            }
            if (-not (Test-VarsMatch)) {
                die "the .tf files in $co aren't the ones at $($script:RefName), the latest tag behind HEAD, so $($script:RefName) isn't the release this checkout is on (its tag isn't fetched, or a .tf file was edited); pass the release's tag with -Ref"
            }
        }
    }
    $r = Invoke-CoGit @('cat-file', '-e', (Get-RelSpec 'terraform.tfvars'))
    if ($r.Code -ne 0) {
        if (-not $script:Fetched) {
            say "$($script:RefName):terraform.tfvars isn't in the local repository; fetching tags from the remote."
            $script:Fetched = $true
            if (-not (Invoke-FetchTags)) { die "git fetch --tags failed in $co" }
        }
        $r = Invoke-CoGit @('cat-file', '-e', (Get-RelSpec 'terraform.tfvars'))
        if ($r.Code -ne 0) {
            die "$($script:RefName) has no terraform.tfvars for this checkout (not a release tag of this wrapper, or not fetched); pass the release's tag with -Ref"
        }
    }
    if ($given -and -not (Test-VarsMatch)) {
        warn "the .tf files in $co aren't the ones at $($script:RefName); check that $($script:RefName) is the release this checkout is on (an edited .tf file shows this too)."
    }
}
# -FromRef names a commit with this wrapper's variables.tf, fetching tags once (shared with
# Resolve-InPlaceRef) when it isn't in the local repository.
function Resolve-InPlaceFromRef {
    $co = $script:CheckoutDir
    $spec = $script:FromRefName + ':./variables.tf'
    $r = Invoke-CoGit @('cat-file', '-e', $spec)
    if ($r.Code -ne 0) {
        if (-not $script:Fetched) {
            say "$($script:FromRefName):variables.tf isn't in the local repository; fetching tags from the remote."
            $script:Fetched = $true
            if (-not (Invoke-FetchTags)) { die "git fetch --tags failed in $co" }
        }
        $r = Invoke-CoGit @('cat-file', '-e', $spec)
        if ($r.Code -ne 0) {
            die "-FromRef $($script:FromRefName) has no variables.tf for this checkout (not a release tag of this wrapper, or not fetched); pass the tag of the release the checkout was on before your git update"
        }
    }
}

# Reads a backend.tf's lines (bash: backend_awk). -Mode parse: Head is "NONE", "UNSUPPORTED <why>"
# or "OK <type>", Names and Values the backend block's attributes. -Mode merge (with -AttrNames and
# -AttrValues): Out is the file with those values put into its backend block: attributes it sets are
# replaced (keeping its comments), the others are added at the block's end. Only one-line attributes
# are handled; nested blocks, lists, maps and multi-line values are UNSUPPORTED.
function Get-BackendTrim([string]$X) { return ($X -creplace '^[ \t]+', '' -creplace '[ \t\r]+$', '') }
# The one-line value at the start of <S>: @{ V = value; R = what follows }, or $null.
function Get-BackendVal([string]$S) {
    if ($S.StartsWith('"', [StringComparison]::Ordinal)) {
        $esc = $false
        for ($i = 1; $i -lt $S.Length; $i++) {
            $c = $S[$i]
            if ($esc) { $esc = $false; continue }
            if ($c -eq [char]'\') { $esc = $true; continue }
            if ($c -eq [char]'"') { return @{ V = $S.Substring(0, $i + 1); R = $S.Substring($i + 1) } }
        }
        return $null
    }
    if ($S.StartsWith('<<', [StringComparison]::Ordinal)) { return $null }
    $cut = $S.Length
    $i = $S.IndexOf([char]'#')
    if ($i -ge 0 -and $i -lt $cut) { $cut = $i }
    $j = $S.IndexOf('//', [StringComparison]::Ordinal)
    if ($j -ge 0 -and $j -lt $cut) { $cut = $j }
    $pv = Get-BackendTrim ($S.Substring(0, $cut))
    if ($pv -ceq '' -or $pv.Contains('"')) { return $null }
    if ($pv -cmatch '[\[\{\(]') { return $null }
    return @{ V = $pv; R = $S.Substring($cut) }
}
function Read-BackendLines {
    param([string[]]$Lines, [string]$Mode, [string[]]$AttrNames = @(), [string[]]$AttrValues = @())
    $attrA = [System.Collections.Hashtable]::new([StringComparer]::Ordinal)
    $seen = [System.Collections.Hashtable]::new([StringComparer]::Ordinal)
    for ($i = 0; $i -lt $AttrNames.Count; $i++) { $attrA[$AttrNames[$i]] = $AttrValues[$i] }
    $out = [System.Collections.Generic.List[string]]::new()
    $names = [System.Collections.Generic.List[string]]::new()
    $values = [System.Collections.Generic.List[string]]::new()
    $inblk = $false; $ind = ''; $nb = 0; $btype = ''; $err = ''
    foreach ($line in $Lines) {
        $s = Get-BackendTrim $line
        if ($inblk) {
            if ($s -ceq '' -or $s.StartsWith('#', [StringComparison]::Ordinal) -or $s.StartsWith('//', [StringComparison]::Ordinal)) { $out.Add($line); continue }
            if ($s -cmatch '^\}[ \t]*(#.*|//.*)?$') {
                $inblk = $false
                foreach ($k in $AttrNames) { if (-not $seen.ContainsKey($k)) { $out.Add($ind + $k + ' = ' + $attrA[$k]) } }
                $out.Add($line)
                continue
            }
            $m = [regex]::Match($s, '^[A-Za-z_][A-Za-z0-9_-]*[ \t]*=')
            if ($m.Success) {
                $k = $s.Substring(0, $m.Length - 1).TrimEnd([char[]]@([char]' ', [char]9))
                $pv = Get-BackendVal (Get-BackendTrim ($s.Substring($m.Length)))
                if ($null -eq $pv) { if ($err -ceq '') { $err = "a multi-line or unparsed value for $k" }; continue }
                $rest = Get-BackendTrim ($pv.R)
                if ($rest -cne '' -and $rest -cnotmatch '^(#|//)') { if ($err -ceq '') { $err = "more than one value on a line ($k)" }; continue }
                $names.Add($k)
                $values.Add($pv.V)
                if ($ind -ceq '') { $ind = [regex]::Match($line, '^[ \t]*').Value }
                if ($Mode -ceq 'merge' -and $attrA.ContainsKey($k)) {
                    $seen[$k] = $true
                    $em = [regex]::Match($line, '=[ \t]*')
                    $lead = $line.Substring(0, $em.Index + $em.Length)
                    if ($rest -ceq '') { $out.Add($lead + $attrA[$k]) } else { $out.Add($lead + $attrA[$k] + ' ' + $rest) }
                } else {
                    $out.Add($line)
                }
                continue
            }
            if ($err -ceq '') { $err = 'a nested block or an unparsed line in the backend block' }
            continue
        }
        if ($s.StartsWith('#', [StringComparison]::Ordinal) -or $s.StartsWith('//', [StringComparison]::Ordinal)) { $out.Add($line); continue }
        if ($s.Contains('/*') -and $err -ceq '') { $err = 'a /* */ comment' }
        if ($s -cmatch '^cloud[ \t]*\{') { $nb++; $btype = 'cloud' }
        $m = [regex]::Match($s, '^backend[ \t]+"([^"]*)"[ \t]*\{')
        if ($m.Success) {
            $nb++
            $btype = $m.Groups[1].Value
            if ((Get-BackendTrim ($s.Substring($m.Length))) -cnotmatch '^(#.*|//.*)?$') {
                if ($err -ceq '') { $err = 'a one-line backend block' }
            } else {
                $inblk = $true
            }
        }
        $out.Add($line)
    }
    if ($nb -gt 1 -and $err -ceq '') { $err = 'more than one backend or cloud block' }
    if ($inblk -and $err -ceq '') { $err = 'an unclosed backend block' }
    if ($nb -eq 0) { $head = 'NONE' } elseif ($err -cne '') { $head = "UNSUPPORTED $err" } else { $head = "OK $btype" }
    return [pscustomobject]@{ Head = $head; Names = $names.ToArray(); Values = $values.ToArray(); Out = $out.ToArray() }
}

# A backend.tf's lines outside its backend block's attributes (bash: backend_skel_awk), comments and
# blank lines left out: N is the line without whitespace, S the line as written, trimmed.
function Get-BackendSkel([string[]]$Lines) {
    $inblk = $false
    foreach ($line in $Lines) {
        $q = $false; $esc = $false; $cut = $line.Length
        for ($i = 0; $i -lt $line.Length; $i++) {
            $c = $line[$i]
            if ($q) {
                if ($esc) { $esc = $false } elseif ($c -eq [char]'\') { $esc = $true } elseif ($c -eq [char]'"') { $q = $false }
                continue
            }
            if ($c -eq [char]'"') { $q = $true; continue }
            if ($c -eq [char]'#' -or ($c -eq [char]'/' -and $i + 1 -lt $line.Length -and $line[$i + 1] -eq [char]'/')) { $cut = $i; break }
        }
        $s = $line.Substring(0, $cut) -creplace '^[ \t]+', '' -creplace '[ \t]+$', ''
        if ($s -ceq '') { continue }
        if ($inblk) {
            if ($s -ceq '}') { $inblk = $false } else { continue }
        } elseif ($s -cmatch '^backend[ \t]+"[^"]*"[ \t]*\{$') {
            $inblk = $true
        }
        [pscustomobject]@{ N = ($s -creplace '[ \t]+', ''); S = $s }
    }
}
# The lines of skeleton <A> that <B> lacks, as written, " | " between them (five at most; bash: skel_only).
function Get-SkelOnly($A, $B) {
    $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($x in @($B)) { $null = $seen.Add($x.N) }
    $parts = [System.Collections.Generic.List[string]]::new()
    $cnt = 0
    foreach ($x in @($A)) {
        if ($seen.Contains($x.N)) { continue }
        $cnt++
        if ($cnt -le 5) { $parts.Add($x.S) }
    }
    $res = [string]::Join(' | ', $parts.ToArray())
    if ($cnt -gt 5) { $res += " | and $($cnt - 5) more" }
    return $res
}

# Invoke-InPlaceBackend <dir> <path prefix> <label>
function Invoke-InPlaceBackend([string]$Dir, [string]$Prefix, [string]$Label) {
    $relRef = $script:RefName
    $lb = PathJoin $Dir 'backend.tf'
    $rb = New-TmpName 'relbackend'
    if (-not (Save-RelFile "${Prefix}backend.tf" $rb)) {
        if ([IO.File]::Exists($lb)) { say "  keep  backend.tf ($relRef has none)" }
        return
    }
    if (-not [IO.File]::Exists($lb)) { say "  skip  backend.tf (none in $Dir)"; return }
    $lp = Read-BackendLines -Lines ([string[]]@(Get-NoCrLines $lb)) -Mode 'parse'
    $rp = Read-BackendLines -Lines ([string[]]@(Get-NoCrLines $rb)) -Mode 'parse'
    $ltype = $lp.Head
    $rtype = $rp.Head
    if ($rtype -ceq 'OK cloud' -or $rtype -ceq 'NONE' -or $rtype.StartsWith('UNSUPPORTED', [StringComparison]::Ordinal)) {
        if (-not (Test-SameText $lb $rb)) {
            warn "${Label}: the release's backend.tf at $relRef has no backend block this script can merge into; your backend.tf is left as it is. Compare it with: git show ${relRef}:${Prefix}backend.tf"
        }
        return
    }
    $rtype = $rtype.Substring(3)
    if ($ltype -ceq 'NONE') {
        warn "${Label}: your backend.tf has no backend block (local state), so it is left as it is; the release's has a backend `"$rtype`" block."
        return
    }
    if ($ltype.StartsWith('UNSUPPORTED', [StringComparison]::Ordinal)) {
        warn "${Label}: your backend.tf has $($ltype.Substring(12)), which this script doesn't merge; it is left as it is. Compare it with: git show ${relRef}:${Prefix}backend.tf"
        return
    }
    $ltype = $ltype.Substring(3)
    if ($ltype -cne $rtype) {
        if ($ltype -ceq 'cloud') { $what = 'cloud block' } else { $what = "backend `"$ltype`"" }
        warn "${Label}: your backend.tf uses a $what and the release's a backend `"$rtype`"; yours is left as it is."
        return
    }
    # Only the backend block's settings are merged: anything else in your file (other terraform
    # arguments, other blocks) must be what the release's has, or the merge would drop it.
    $lSkel = @(Get-BackendSkel ([string[]]@(Get-NoCrLines $lb)))
    $rSkel = @(Get-BackendSkel ([string[]]@(Get-NoCrLines $rb)))
    $sameSkel = ($lSkel.Count -eq $rSkel.Count)
    if ($sameSkel) {
        for ($i = 0; $i -lt $lSkel.Count; $i++) { if ($lSkel[$i].N -cne $rSkel[$i].N) { $sameSkel = $false; break } }
    }
    if (-not $sameSkel) {
        $onlyMine = Get-SkelOnly $lSkel $rSkel
        $onlyRel = Get-SkelOnly $rSkel $lSkel
        $found = ''
        if ($onlyMine -cne '') { $found = "yours has: $onlyMine" }
        if ($onlyRel -cne '') { if ($found -cne '') { $found += '; ' }; $found += "the release's has: $onlyRel" }
        if ($found -ceq '') { $found = 'the same lines in another order' }
        warn "${Label}: outside the backend block's settings your backend.tf differs from the release's ($found), so it is left as it is and nothing is merged; carry your changes into the release's by hand. Compare it with: git show ${relRef}:${Prefix}backend.tf"
        return
    }
    # The user's attributes into the release's file.
    $mr = Read-BackendLines -Lines ([string[]]@(Get-NoCrLines $rb)) -Mode 'merge' -AttrNames $lp.Names -AttrValues $lp.Values
    $merged = New-TmpName 'backend' '.tf'
    $mtext = ''
    foreach ($l in $mr.Out) { $mtext += $l + "`n" }
    Write-Utf8 $merged $mtext
    $r = Invoke-Tf -Clean -TfArgs @('fmt', '-list=false', $merged)
    if ($r.Code -ne 0) {
        warn "${Label}: merging your backend.tf into the release's gave a file Terraform can't read; yours is left as it is."
        return
    }
    # Release attributes you don't set keep the release's value; all-placeholder values mean unconfigured.
    $unsetRel = ''
    $same = $true
    $nstr = 0
    foreach ($k in $rp.Names) {
        if ($k -ceq '') { continue }
        if (-not ($lp.Names -ccontains $k)) { $unsetRel += " $k" }
    }
    for ($i = 0; $i -lt $rp.Names.Count; $i++) {
        $v = $rp.Values[$i]
        if (-not $v.StartsWith('"', [StringComparison]::Ordinal)) { continue }
        $nstr++
        $uv = $null
        for ($j = 0; $j -lt $lp.Names.Count; $j++) { if ($lp.Names[$j] -ceq $rp.Names[$i]) { $uv = $lp.Values[$j]; break } }
        if (-not ($uv -ceq $v)) { $same = $false }
    }
    if ($unsetRel -cne '') { warn "${Label}: the release's backend.tf sets$unsetRel, which yours didn't; the release's values are used. Check them." }
    if ($same -and $nstr -ne 0) { warn "${Label}: the backend `"$rtype`" in backend.tf still has the release's placeholder values; it isn't configured. Set it before terraform init." }
    if (Test-SameText $merged $lb) { say "  keep  backend.tf (already the release's, with your values)"; return }
    $savedName = Get-PreUpgradeName $lb
    say "  merge backend.tf: the release's at $relRef with your backend `"$rtype`" values (yours kept as $([IO.Path]::GetFileName($savedName)))"
    if (-not $script:Dry) {
        Copy-FilePreserve $lb $savedName
        [IO.File]::WriteAllBytes($lb, [IO.File]::ReadAllBytes($merged))
    }
}

# The variable names a var file sets (bash: tfvars_keys): a .json file's top-level keys, an HCL file's
# attributes at nesting depth 0 (strings, comments and heredocs skipped). Terraform only warns about a
# value for a variable that isn't declared, and the probes drop it; these names find them.
function Get-TfvarsKeys([string]$P) {
    if ($P -clike '*.json') {
        try { $o = ConvertFrom-JText ([IO.File]::ReadAllText($P)) } catch { return }
        if ($o -is [System.Collections.IDictionary]) { Get-JKeys $o }
        return
    }
    $depth = 0; $hd = ''; $bc = $false
    foreach ($line in @(Get-NoCrLines $P)) {
        if ($hd -cne '') {
            if (($line -creplace '^[ \t]+', '' -creplace '[ \t]+$', '') -ceq $hd) { $hd = '' }
            continue
        }
        if (-not $bc -and $depth -eq 0) {
            $m = [regex]::Match($line, '^[ \t]*([A-Za-z_][A-Za-z0-9_-]*)[ \t]*=')
            if ($m.Success -and ($m.Length -ge $line.Length -or $line[$m.Length] -ne [char]'=')) { $m.Groups[1].Value }
        }
        $q = $false
        for ($i = 0; $i -lt $line.Length; $i++) {
            $c = $line[$i]
            if ($i + 1 -lt $line.Length) { $nx = $line[$i + 1] } else { $nx = [char]0 }
            if ($bc) { if ($c -eq [char]'*' -and $nx -eq [char]'/') { $bc = $false; $i++ }; continue }
            if ($q) { if ($c -eq [char]'\') { $i++ } elseif ($c -eq [char]'"') { $q = $false }; continue }
            if ($c -eq [char]'"') { $q = $true; continue }
            if ($c -eq [char]'#' -or ($c -eq [char]'/' -and $nx -eq [char]'/')) { break }
            if ($c -eq [char]'/' -and $nx -eq [char]'*') { $bc = $true; $i++; continue }
            if ($c -eq [char]'<' -and $nx -eq [char]'<') {
                $hr = $line.Substring($i + 2) -creplace '^-', '' -creplace '[ \t]+$', ''
                if ($hr -cmatch '^[A-Za-z_][A-Za-z0-9_-]*$') { $hd = $hr; break }
            }
            if ($c -eq [char]'{' -or $c -eq [char]'[' -or $c -eq [char]'(') { $depth++ }
            elseif ($c -eq [char]'}' -or $c -eq [char]']' -or $c -eq [char]')') { $depth-- }
        }
    }
}
# The names <dir>'s own var files (and -VarFile ones for the wrapper root) set that <vtf> doesn't
# declare, apart from the old names Get-MappedNames handles; sorted (bash: undeclared_keys).
function Get-UndeclaredKeys([string]$Dir, [string]$Vtf) {
    $own = [System.Collections.Generic.List[string]]::new()
    foreach ($f in @(Get-VarFiles $Dir)) { $own.Add($f) }
    if ($Dir -ceq $script:CheckoutDir) { foreach ($f in $script:ExtraFiles) { $own.Add($f) } }
    $rules = Get-VariableRules
    $declared = @(Get-VarNames $Vtf)
    $found = [System.Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
    foreach ($f in $own) { foreach ($k in @(Get-TfvarsKeys $f)) { $null = $found.Add($k) } }
    foreach ($k in $found) {
        if ($rules.Renamed.Contains($k) -or $rules.Removed.Contains($k)) { continue }
        if ($declared -ccontains $k) { continue }
        $k
    }
}

# terraform.tfvars is missing or the release's own, and no other var file sets anything (bash:
# nothing_to_carry).
function Test-NothingToCarry([string]$Dir, [string]$Prefix) {
    $lt = PathJoin $Dir 'terraform.tfvars'
    if (@(Get-VarFiles $Dir | Where-Object { $_ -cne $lt }).Count -gt 0) { return $false }
    if ($Dir -ceq $script:CheckoutDir -and $script:ExtraFiles.Count -gt 0) { return $false }
    $rt = New-TmpName 'rt'
    return (-not [IO.File]::Exists($lt) -or ((Save-RelFile "${Prefix}terraform.tfvars" $rt) -and (Test-SameText $lt $rt)))
}

# Invoke-InPlaceRoot <dir> <path prefix> <label> <rules> [files]: the files are read before the
# directory's own, as in Invoke-UpgradeRoot. Sets $script:Rc to 2 when the release rejects a value.
function Invoke-InPlaceRoot([string]$Dir, [string]$Prefix, [string]$Label, [string]$Rules, [string[]]$Pre = @()) {
    $Pre = [string[]]@($Pre | Where-Object { $null -ne $_ })
    if ($Prefix -ceq '') { $script:Module = 'root' } else { $script:Module = 'tools/least-privilege' }
    $relRef = $script:RefName
    $lt = PathJoin $Dir 'terraform.tfvars'
    $vtf = PathJoin $Dir 'variables.tf'
    say ''
    say "== $Label"
    if (Test-NothingToCarry $Dir $Prefix) {
        say "  keep  terraform.tfvars: it is missing, or the release's own at $relRef; nothing to carry"
        Invoke-InPlaceBackend $Dir $Prefix $Label
        return
    }
    # The old release's variables.tf, the definitions your values were written against. Without -FromRef
    # they are read against this release's: Assert-FromRef found no changed default that matters to you.
    $ovtf = New-TmpName 'oldvars' '.tf'
    if ($script:FromRefName -ceq '') {
        $ovtf = ''
    } elseif (-not (Save-GitFile $script:FromRefName "${Prefix}variables.tf" $ovtf)) {
        warn "${Label}: $($script:FromRefName) has no ${Prefix}variables.tf, so its values are read against this release's variables and defaults that changed aren't checked."
        $ovtf = ''
    }
    $rt = New-TmpName 'reltfvars'
    if (-not (Save-RelFile "${Prefix}terraform.tfvars" $rt)) {
        say "  skip  terraform.tfvars ($relRef has none)"
    } else {
        # Without a terraform.tfvars, only your other var files are read.
        $hasLt = [IO.File]::Exists($lt)
        Write-EnvRenameWarnings $Label
        # Read against the old release's variables (validations off: the new release's checks run
        # below), as -From reads an old checkout, so the baseline holds the old defaults. Names only
        # this release declares (you may have added one already) and the old names the rename rules
        # know are declared too, with no default, so they are read but never count as a changed default.
        $aug = New-TmpName 'aug' '.tf'
        if ($ovtf -cne '') { Remove-ValidationBlocks $ovtf $aug } else { Remove-ValidationBlocks $vtf $aug }
        $augText = [IO.File]::ReadAllText($aug)
        $oldNames = @(Get-VarNames $aug)
        $known = [System.Collections.Generic.List[string]]::new()
        foreach ($n in $oldNames) { $known.Add($n) }
        $varRules = Get-VariableRules
        foreach ($n in @(@(Get-VarNames $vtf) + @(Get-JKeys $varRules.Renamed) + @(Get-JKeys $varRules.Removed))) {
            if (-not ($known -ccontains $n)) {
                $augText += "`nvariable `"$n`" {`n  type    = any`n  default = null`n}`n"
                $known.Add($n)
            }
        }
        Write-Utf8 $aug $augText
        $rs = Read-Set $Dir $Pre $aug
        if ($null -eq $rs) {
            if ($Rules -cne 'least-privilege') { Stop-Upgrade 1 '' }
            warn "${Label}: its variables couldn't be read (errors above), so its terraform.tfvars is left as it is; carry the values over by hand."
            Invoke-InPlaceBackend $Dir $Prefix $Label
            return
        }
        foreach ($eo in @($script:EnvOnly)) { say "  keep  $eo in your environment (TF_VAR_$eo supplies it; not written to a file)" }
        $set = $rs.Set
        say "  variables set: $($set.PSBase.Count)"
        $comments = New-JObj
        $dropped = $false
        foreach ($k in @(Get-UndeclaredKeys $Dir $aug)) {
            warn "${Label}: $k isn't a variable in the new release; dropped."
            $dropped = $true
        }
        $mapped = Get-MappedNames $set $vtf $Label
        if ($ovtf -cne '') {
            # Only the old release's own variables have an old default to keep.
            $oldDefs = New-JObj
            foreach ($k in @(Get-JKeys $rs.Defaults)) { if ($oldNames -ccontains $k) { $oldDefs[$k] = $rs.Defaults[$k] } }
            Add-ChangedDefaults $mapped $comments $oldDefs $vtf $Dir $Pre
        }
        $hasKey = $false
        foreach ($k in @('ssh_public_key_path', 'ssh_public_key_id', 'ssh_public_key_keyvault_secret_id')) {
            if ($mapped.Contains($k) -or ($script:EnvOnly -ccontains $k)) { $hasKey = $true }
        }
        if ([IO.File]::ReadAllText($vtf).Contains('variable "ssh_public_key_id"') -and $Rules -ceq 'root' -and -not $hasKey) {
            warn "${Label}: no SSH public key is set; the release needs exactly one of ssh_public_key_id, ssh_public_key_keyvault_secret_id, or ssh_public_key_path."
        }
        $check = New-TmpName 'mapped' '.json'
        Write-Utf8 $check (ConvertTo-JText $mapped)
        $probed = Invoke-Probe -Vtf $vtf -Base $Dir -VarFiles ([string[]]@(@($Pre) + @($check)))
        if ($null -eq $probed) {
            warn "${Label}: this release rejects these values (Terraform's errors above). Fix terraform.tfvars before running plan."
            $script:Rc = 2
        }
        $gen = New-TmpName 'inplace-gen' '.tfvars'
        $savedName = Get-PreUpgradeName $lt
        $date = [DateTime]::UtcNow.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
        if ($script:FromRefName -ceq '') { $fromText = '' } else { $fromText = "from $($script:FromRefName) " }
        $hdrLead = "# Carried over in place ${fromText}into the release's at $relRef on "
        $header = "$hdrLead$date.`n" +
            "# Values equal to a default are left out. The release's file is terraform.tfvars.release; your previous`n" +
            "# one is kept as terraform.tfvars.pre-upgrade-<time>."
        Write-Tfvars $mapped $vtf $gen $header $comments
        # Already carried over: written by this script for the same refs, with the same values. Line
        # endings aside: a CRLF checkout (core.autocrlf, an editor) is the same file.
        if ($hasLt) { $ltText = [IO.File]::ReadAllText($lt) } else { $ltText = '' }
        $ltLines = $ltText.Replace("`r", '').Split([char]10)
        $first = $ltLines[0]
        if ($ltLines.Count -gt 1) { $second = $ltLines[1] } else { $second = '' }
        if ($first -ceq $marker -and $second.StartsWith($hdrLead, [StringComparison]::Ordinal) -and
            ((Get-TfvarsBody ([IO.File]::ReadAllText($gen))) -ceq (Get-TfvarsBody $ltText))) {
            say "  keep  terraform.tfvars: already carried over at $relRef, with the same $($mapped.PSBase.Count) values"
            $relCopy = PathJoin $Dir 'terraform.tfvars.release'
            if (-not (Test-SameFile $rt $relCopy)) {
                say "  update terraform.tfvars.release to the release's at $relRef"
                if (-not $script:Dry) { [IO.File]::WriteAllBytes($relCopy, [IO.File]::ReadAllBytes($rt)) }
            }
        } else {
            say "  writing $($mapped.PSBase.Count) variables to terraform.tfvars ($(if ($hasLt) { "yours kept as $([IO.Path]::GetFileName($savedName)); " })the release's as terraform.tfvars.release)"
            if ($dropped) { say "  note  the dropped values aren't lost: your previous terraform.tfvars is kept as $([IO.Path]::GetFileName($savedName)), and other var files are left as they are" }
            if (-not $script:Dry) {
                if ($hasLt) {
                    [IO.File]::WriteAllBytes($savedName, [byte[]]@())
                    Set-PrivateMode $savedName
                    [IO.File]::WriteAllBytes($savedName, [IO.File]::ReadAllBytes($lt))
                    try { [IO.File]::SetLastWriteTimeUtc($savedName, [IO.File]::GetLastWriteTimeUtc($lt)) } catch { }
                }
                [IO.File]::WriteAllBytes((PathJoin $Dir 'terraform.tfvars.release'), [IO.File]::ReadAllBytes($rt))
                [IO.File]::WriteAllBytes($lt, [IO.File]::ReadAllBytes($gen))
                Set-PrivateMode $lt
            }
        }
    }
    Invoke-InPlaceBackend $Dir $Prefix $Label
}

# Without -FromRef, stops when a release changed the default of a variable that neither your var files
# nor your environment set: only the old release tells the value you have now (bash: need_from_ref).
function Assert-FromRef {
    $co = $script:CheckoutDir
    $files = [System.Collections.Generic.List[string]]::new()
    foreach ($f in $script:ExtraFiles) { $files.Add($f) }
    $names = ''
    # least-privilege reads the wrapper's var files too, so the names add up.
    foreach ($m in @('root', 'tools/least-privilege')) {
        if ($m -ceq 'root') { $prefix = ''; $dir = $co } else { $prefix = "$m/"; $dir = PathJoin $co $m }
        $vtf = PathJoin $dir 'variables.tf'
        if (-not [IO.File]::Exists($vtf)) { continue }
        foreach ($f in @(Get-VarFiles $dir)) { $files.Add($f) }
        if (Test-NothingToCarry $dir $prefix) { continue }
        $script:Module = $m
        $rules = Get-VariableRules
        $set = @(foreach ($k in @(@(Get-EnvNames) + @(foreach ($f in $files) { Get-TfvarsKeys $f }))) { Get-NewName $rules $k })
        $changed = [string[]]@(foreach ($k in $rules.Defaults) { Get-NewName $rules $k })
        [Array]::Sort($changed, [StringComparer]::Ordinal)
        $new = @(Get-VarNames $vtf)
        $last = ''
        foreach ($k in $changed) {
            if ($k -cne $last -and $new -ccontains $k -and -not ($set -ccontains $k)) { $names += " $k" }
            $last = $k
        }
    }
    if ($names -ceq '') { return }
    # A hint only, never used by itself: HEAD@{1} is wherever HEAD was before its last move.
    $hint = "'git reflog' in $co shows where it was."
    $prev = Invoke-CoGit @('describe', '--tags', '--abbrev=0', 'HEAD@{1}')
    if ($prev.Code -eq 0 -and $prev.Out.Trim() -cne '' -and $prev.Out.Trim() -cne $script:RefName) {
        $hint = "Likely: -FromRef $($prev.Out.Trim()) (where the checkout was before its last move); check it."
    }
    [Console]::Error.WriteLine("${me}: -InPlace needs -FromRef <git ref> here: the release (its tag) this checkout was on before")
    [Console]::Error.WriteLine("your git update. A release changed the default of variables that you don't set:$names.")
    [Console]::Error.WriteLine('Their old value is kept only when the old release is known, so that the upgrade itself changes nothing.')
    [Console]::Error.WriteLine($hint)
    [Console]::Error.WriteLine('Nothing was written.')
    Stop-Upgrade 1 ''
}

function Invoke-InPlace {
    $co = $script:CheckoutDir
    $lpDir = PathJoin $co 'tools/least-privilege'
    if ($script:Dry) { say 'Dry run: nothing is written.' }
    say "Checkout: $co (in place)"
    Resolve-InPlaceRef
    if ($script:FromRefName -cne '') { Resolve-InPlaceFromRef }
    $short = $script:RefName
    $r = Invoke-CoGit @('rev-parse', '--short', ($script:RefName + '^{commit}'))
    if ($r.Code -eq 0) { $short = $r.Out.Trim() }
    say "Release: $($script:RefName) ($short)"
    if ($script:FromRefName -cne '') {
        $short = $script:FromRefName
        $r = Invoke-CoGit @('rev-parse', '--short', ($script:FromRefName + '^{commit}'))
        if ($r.Code -eq 0) { $short = $r.Out.Trim() }
        say "From:    $($script:FromRefName) ($short), the release before your git update"
    }
    # A git update still in progress: refuse before anything is read or written.
    $checkFiles = [System.Collections.Generic.List[string]]::new()
    foreach ($d in @($co, $lpDir)) {
        $checkFiles.Add((PathJoin $d 'terraform.tfvars'))
        $checkFiles.Add((PathJoin $d 'backend.tf'))
        if ([IO.Directory]::Exists($d)) {
            foreach ($f in @(Get-SortedFiles $d)) {
                $b = [IO.Path]::GetFileName($f)
                if ($b -clike '*.auto.tfvars' -and -not $b.StartsWith('.', [StringComparison]::Ordinal)) { $checkFiles.Add($f) }
            }
        }
    }
    foreach ($f in $checkFiles) {
        if (-not (Test-FileFollow $f)) { continue }
        if (Test-ConflictMarkers $f) {
            $shown = $f
            foreach ($sep in @([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)) {
                if ($f.StartsWith("$co$sep", [StringComparison]::Ordinal)) { $shown = $f.Substring($co.Length + 1); break }
            }
            die "$shown still has git conflict markers (<<<<<<<, =======, >>>>>>>). Finish your git update (resolve the conflict, or check out the file) and rerun; nothing was written."
        }
    }
    foreach ($f in $script:ExtraFiles) {
        if (Test-ConflictMarkers $f) { die "$f still has git conflict markers; resolve them and rerun; nothing was written." }
    }
    foreach ($d in @($co, $lpDir)) {
        foreach ($n in @('terraform.tfvars', 'backend.tf')) {
            $f = PathJoin $d $n
            if ([IO.File]::Exists($f) -and (Get-Item -LiteralPath $f -Force).LinkType -ceq 'SymbolicLink') {
                die "$f is a link, and this script would write through it. Replace it with a copy and rerun; nothing was written."
            }
        }
    }
    if ($script:FromRefName -ceq '') { Assert-FromRef }
    # least-privilege reads the wrapper's var files first, as they are before this run rewrites them.
    $lpPre = [System.Collections.Generic.List[string]]::new()
    $wtv = PathJoin $co 'terraform.tfvars'
    foreach ($f in @(Get-VarFiles $co)) {
        if ($f -ceq $wtv) {
            $snap = PathJoin $script:Tmp 'wrapper-terraform.tfvars'
            [IO.File]::WriteAllBytes($snap, [IO.File]::ReadAllBytes($f))
            $lpPre.Add($snap)
        } else {
            $lpPre.Add($f)
        }
    }
    foreach ($f in $script:ExtraFiles) { $lpPre.Add($f) }

    Invoke-InPlaceRoot $co '' 'Wrapper' 'root'
    if ([IO.File]::Exists((PathJoin $lpDir 'variables.tf'))) {
        $script:EnvOnly.Clear()
        $script:EnvPass.Clear()
        Invoke-InPlaceRoot $lpDir 'tools/least-privilege/' 'tools/least-privilege' 'least-privilege' $lpPre.ToArray()
    }

    say ''
    if ($script:Warnings.Count -gt 0) {
        say "$($script:Warnings.Count) warning(s):"
        foreach ($w in $script:Warnings) { say "  - $w" }
    }
    say ''
    if ($script:Dry) {
        say 'Dry run complete; nothing was written.'
    } else {
        say "Done. Next, in ${co}: terraform init (add -reconfigure if backend.tf changed), then terraform"
        say 'plan. Read the plan before applying: a change to vm_type, availability_zones or the image replaces'
        say 'nodes even though the plan calls it an in-place update.'
        say ''
        say 'The *.pre-upgrade-* copies hold your old values, secrets included; they, terraform.tfvars.release'
        say 'and backend.tf.release are ignored by git (.gitignore), so they are never committed by accident.'
        say 'Delete them once you no longer need them.'
    }
}

# --- Main ------------------------------------------------------------------------------------
$exitCode = 0
try {
    foreach ($vf in @($VarFile)) {
        if ([string]::IsNullOrEmpty($vf)) { die '-VarFile needs an existing file' }
        $vfull = Get-FullDir $vf
        if (-not (Test-FileFollow $vfull)) { die '-VarFile needs an existing file' }
        $script:ExtraFiles.Add($vfull)
    }
    foreach ($sp in @('LegacyState', 'LegacyStorageState')) {
        if (-not $PSBoundParameters.ContainsKey($sp)) { continue }
        $sv = [string]$PSBoundParameters[$sp]
        if ([string]::IsNullOrEmpty($sv)) { die "-$sp needs an existing file" }
        $sfull = Get-FullDir $sv
        if (-not (Test-FileFollow $sfull)) { die "-$sp needs an existing file" }
        if ($sp -ceq 'LegacyState') { $script:LegacyStatePath = $sfull } else { $script:LegacyStorageStatePath = $sfull }
    }
    if ($PSBoundParameters.ContainsKey('Ref') -and $Ref -ceq '') { die '-Ref needs a git ref' }
    if ($PSBoundParameters.ContainsKey('FromRef') -and $FromRef -ceq '') { die '-FromRef needs a git ref' }
    if ($InPlace) {
        if ($From -cne '' -or $To -cne '') { die "-InPlace doesn't take -From or -To (see Get-Help on this script)" }
        if ($script:ForceMode) { die "-InPlace doesn't need -Force: rerunning it is safe" }
        if (($script:Core + $script:LegacyStatePath + $script:LegacyStorageStatePath) -cne '') {
            die '-CoreVersion, -LegacyState and -LegacyStorageState apply only to -From with a legacy checkout'
        }
        if ($Checkout -ceq '') { $coDir = Get-FullDir (PathJoin $here '../..') } else { $coDir = Get-FullDir $Checkout }
        if (-not [IO.Directory]::Exists($coDir)) { die "-InPlace: no such directory: $(if ($Checkout -ceq '') { $coDir } else { $Checkout })" }
        $gitCmd = Get-Command git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -eq $gitCmd) { die 'git is not installed' }
        $script:GitPath = $gitCmd.Source
        $script:CheckoutDir = $coDir
        $script:RefName = $Ref
        $wt = Invoke-CoGit @('rev-parse', '--is-inside-work-tree')
        if ($wt.Code -ne 0 -or $wt.Out.Trim() -cne 'true') {
            die "-InPlace: $coDir is not a git work tree; use -From <old checkout> for a release you unpacked from an archive"
        }
        if (-not [IO.File]::Exists((PathJoin $coDir 'variables.tf'))) { die "-InPlace: no variables.tf in $coDir" }
        $script:FromRefName = $FromRef
        $oldDir = $coDir
        $newDir = $coDir
    } else {
        if ($Ref -cne '') { die '-Ref applies only to -InPlace' }
        if ($FromRef -cne '') { die '-FromRef applies only to -InPlace' }
        if ($Checkout -cne '') { die '-Checkout applies only to -InPlace' }
        if ($From -ceq '') { die '-From is required (see Get-Help on this script)' }
        if ($To -ceq '') { $newDir = Get-FullDir (PathJoin $here '../..') } else { $newDir = Get-FullDir $To }
        $oldDir = Get-FullDir $From
        if (-not [IO.Directory]::Exists($oldDir)) { die "-From: no such directory: $From" }
        if (-not [IO.Directory]::Exists($newDir)) { die "-To: no such directory: $(if ($To -ceq '') { $newDir } else { $To })" }
        if (Test-SameDir $oldDir $newDir) { die '-From and -To are the same directory' }
    }
    $tfCmd = Get-Command terraform -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $tfCmd) { die 'terraform is not installed' }
    $script:TfPath = $tfCmd.Source
    if (-not $InPlace -and -not ([IO.File]::Exists((PathJoin $newDir 'variables.tf')) -and [IO.File]::Exists((PathJoin $newDir 'tools/upgrade/upgrade.sh')))) {
        die "-To doesn't look like a release of this wrapper (no variables.tf or tools/upgrade): $newDir"
    }
    $script:OldDir = $oldDir
    $script:NewDir = $newDir

    # Values, including secrets, pass through here; nobody else may read it, and it goes on any exit.
    $tmpDir = PathJoin ([IO.Path]::GetTempPath()) ('cnq-upgrade.' + [IO.Path]::GetRandomFileName().Replace('.', ''))
    $null = [IO.Directory]::CreateDirectory($tmpDir)
    $script:Tmp = $tmpDir
    if (-not $OnWindows) {
        & chmod 700 $tmpDir | Out-Null
        if ($LASTEXITCODE -ne 0) { die "could not make $tmpDir private" }
    }
    if ($InPlace) {
        $script:InPlaceStamp = [DateTime]::UtcNow.ToString("yyyyMMdd'T'HHmmss'Z'", [Globalization.CultureInfo]::InvariantCulture)
        $script:Rc = 0
        $null = Invoke-InPlace
        # Leaves through the top level's exit-code handling, as bash's exit "$rc".
        Stop-Upgrade ([int]$script:Rc) ''
    }

    if ($script:Dry) { say 'Dry run: nothing is written.' }
    say "Old: $oldDir"
    say "New: $newDir"
    if (-not [IO.File]::Exists((PathJoin $oldDir 'variables.tf'))) { die "-From: no variables.tf in $oldDir" }
    $script:Rc = 0
    $isLegacy = $false
    foreach ($line in [IO.File]::ReadAllLines((PathJoin $oldDir 'variables.tf'))) {
        if ($line -cmatch '^variable[ \t\n\r\f\v]+"q_vm_type"') { $isLegacy = $true; break }
    }
    if ($isLegacy) {
        if ($script:ExtraFiles.Count -ne 0) { die "-VarFile isn't supported for a legacy checkout" }
        $null = Invoke-Legacy
    } else {
        if (($script:Core + $script:LegacyStatePath + $script:LegacyStorageStatePath) -cne '') {
            die '-CoreVersion, -LegacyState and -LegacyStorageState apply only to a legacy azure-terraform-cnq checkout'
        }
        $null = Invoke-UpgradeRoot $oldDir $newDir 'Wrapper' '' 'root'
        $lpOld = PathJoin $oldDir 'tools/least-privilege'
        $lpNew = PathJoin $newDir 'tools/least-privilege'
        if ([IO.File]::Exists((PathJoin $lpOld 'variables.tf')) -and [IO.File]::Exists((PathJoin $lpNew 'variables.tf'))) {
            $used = $false
            if ([IO.File]::Exists((PathJoin $lpOld 'terraform.tfstate')) -or [IO.Directory]::Exists((PathJoin $lpOld 'terraform.tfstate.d')) -or
                [IO.Directory]::Exists((PathJoin $lpOld '.terraform'))) { $used = $true }
            foreach ($f in @(Get-SortedFiles $lpOld)) {
                $n = [IO.Path]::GetFileName($f)
                if (-not $n.StartsWith('.', [StringComparison]::Ordinal) -and ($n -clike '*.auto.tfvars' -or $n -clike '*.auto.tfvars.json') -and
                    (Test-FileFollow $f)) { $used = $true }
            }
            # A terraform.tfvars that is any release's untouched example (the new one's included) means unused.
            $lpTv = PathJoin $lpOld 'terraform.tfvars'
            if (-not $used -and [IO.File]::Exists($lpTv) -and -not (Test-SameFile $lpTv (PathJoin $lpNew 'terraform.tfvars'))) {
                $lpLine = "$(Get-Sha256Lf $lpTv)  tools/least-privilege/terraform.tfvars"
                $known = $false
                foreach ($m in @(Get-Manifests)) { if (Test-ManifestLine $m $lpLine) { $known = $true; break } }
                if (-not $known) { $used = $true }
            }
            if ($used) {
                # Read the way its README runs it: the wrapper's var files first, then its own.
                $lpPre = [System.Collections.Generic.List[string]]::new()
                foreach ($f in @(Get-VarFiles $oldDir)) { $lpPre.Add($f) }
                foreach ($f in $script:ExtraFiles) { $lpPre.Add($f) }
                $script:EnvOnly.Clear()
                $script:EnvPass.Clear()
                $null = Invoke-UpgradeRoot $lpOld $lpNew 'tools/least-privilege' 'tools/least-privilege/' 'least-privilege' $lpPre.ToArray()
            } else {
                say ''
                say '== tools/least-privilege: not used in the old checkout (no state, no changed tfvars); skipped.'
            }
        }
    }

    say ''
    if ($script:Warnings.Count -gt 0) {
        say "$($script:Warnings.Count) warning(s):"
        foreach ($w in $script:Warnings) { say "  - $w" }
    }
    say ''
    if ($script:Dry) {
        say 'Dry run complete; nothing was written.'
    } elseif ($isLegacy) {
        say 'Done. The cluster isn''t in the new checkout''s Terraform state yet: without an import, a plan proposes'
        say "a second cluster. Next, in ${newDir}:"
        say '  1. In backend.tf, give the checkout an empty state of its own, never the legacy one.'
        say '  2. Set the Nexus API token, which every command below needs: nexus_api_token_or_keyvault_secret_id in'
        say '     terraform.tfvars, or QUMULO_NEXUS_API_TOKEN in the environment.'
        say '  3. terraform init'
        say '     If you deploy with tools/least-privilege, apply it now (see "Using identities you already have" in its'
        say '     README). The nodes'' identity can''t change after the import, nor provisioner_identity_id once it is set.'
        say "  4. terraform import qumulo_filesystem_azure.cluster ""$($script:ImportId)"""
        say '  5. Check the cluster''s capacity limit (qq capacity_clamp_get, or GET /v1/capacity/clamp) and set'
        say '     soft_capacity_limit_tb to it, in TB (decimal; the cluster may report slightly less than the round'
        say '     number). The first apply records your value without comparing it, and the wrapper can never lower it'
        say '     later. To raise the limit, change the value in a separate apply after this one.'
        say '  6. terraform plan'
        say '     A normal first plan updates the cluster in place, destroys nothing, and may add terraform_data'
        say '     resources for the hook watch. Many settings go from unset to a value. IP addresses show as "known'
        say '     after apply", which by itself does not mean that they change.'
        say '     Stop if it destroys anything, or creates or replaces the cluster. Stop too if it changes vm_type,'
        say '     node_count, availability_zones or the image: that rebuilds or removes nodes, even though the plan'
        say '     calls it an in-place update.'
        say '  7. terraform apply'
        say ''
        say 'Import turns on local authentication (access keys) in the cluster''s App Configuration store if it was off.'
        say 'The first apply registers the cluster with Nexus if it isn''t registered yet, and can start a provisioner VM.'
        say 'If it does, it first deletes the legacy module''s provisioner VM with its disk and network interface, and it'
        say 'creates a Log Analytics workspace, a data collection endpoint, and a data collection rule for the provisioner''s'
        say 'log. The plan shows neither, and still says 0 to destroy.'
        say 'The cluster can pause for several seconds near the end of the first apply (about 10 in one test).'
        say 'Never run terraform destroy in the legacy checkout afterwards: its state still lists this cluster''s resources,'
        say 'so it would delete them, Key Vault included. Once a plan in the new checkout shows no changes, move the legacy'
        say 'state, and that of persistent-storage/, to an archive outside the legacy checkout.'
    } else {
        say "Done. Next, in ${newDir}: terraform init, then terraform plan. Read the plan before applying: a"
        say 'change to vm_type, availability_zones or the image replaces nodes even though the plan calls it'
        say 'an in-place update.'
    }
    $exitCode = [int]$script:Rc
} catch {
    $code = $null
    $ex = $_.Exception
    while ($null -ne $ex) {
        if ($ex.Data.Contains('cnq-upgrade-exit')) { $code = [int]$ex.Data['cnq-upgrade-exit']; break }
        $ex = $ex.InnerException
    }
    if ($null -eq $code) {
        [Console]::Error.WriteLine("${me}: unexpected error: $($_.Exception.Message)")
        [Console]::Error.WriteLine($_.ScriptStackTrace)
        $code = 1
    }
    $exitCode = $code
} finally {
    Remove-TempDir
}
exit $exitCode
