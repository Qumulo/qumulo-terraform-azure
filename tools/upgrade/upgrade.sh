#!/usr/bin/env bash
# Carry an existing deployment's settings into a newly downloaded release of this wrapper.
#
# Most people upgrade by downloading the new release's archive, unpacking it next to the old
# checkout, and moving over. This script does the moving: it reads the variable values and the
# backend settings the old checkout uses and writes them into the new checkout, in place. It
# changes nothing in Azure and never runs init, plan or apply: review the result, then run
# terraform init and terraform plan yourself, and read the plan before you apply.
#
# Usage:
#   tools/upgrade/upgrade.sh --from <old checkout> [--to <new checkout>] [--var-file <file>]...
#                            [--dry-run] [--force]
#   tools/upgrade/upgrade.sh --from <legacy azure-terraform-cnq checkout> --core-version <x.y.z>
#                            [--legacy-state <file>] [--legacy-storage-state <file>] [--dry-run] [--force]
#   tools/upgrade/upgrade.sh --in-place [<checkout>] [--from-ref <git ref>] [--ref <git ref>]
#                            [--var-file <file>]... [--dry-run]
#
#   --from          the checkout you deploy from today (the directory holding its terraform.tfvars)
#   --to            the new, unpacked release; defaults to the checkout this script belongs to
#   --var-file      a var file you pass to terraform with -var-file (e.g. prod.tfvars); repeat in the
#                   order you pass them. Terraform loads terraform.tfvars and *.auto.tfvars by itself;
#                   any other .tfvars in the old checkout is reported, not read.
#   --dry-run       report what would change, write nothing
#   --force         write even over a new checkout this script already filled in; local state already
#                   in the new checkout is moved aside (*.pre-upgrade-<time>), never deleted
#   --core-version  legacy only: the Qumulo Core version the cluster runs now (read it from the
#                   cluster's web UI or API); anything older than 7.9.2 is refused
#   --legacy-state  legacy only: the legacy compute root's state, from 'terraform state pull' in the
#                   legacy checkout; defaults to its terraform.tfstate when the state is local
#   --legacy-storage-state  legacy only: the same for persistent-storage/ (optional; adds the soft
#                   capacity limit, storage replication type and storage lock to the checks)
#
# In place (--in-place), for a git clone of this wrapper that you have already moved to the new
# release yourself (git pull, checkout or merge), keeping your own terraform.tfvars and backend.tf:
# the script reads the release's own terraform.tfvars and backend.tf from git (the tag --ref names,
# else the latest tag behind HEAD, fetching tags once when it is missing), carries the values your
# local files set into them, and writes them back in place. Values equal to the release's default are
# left out, and renamed and removed variables are handled as with --from. If any release changed the
# default of a variable that you don't set, the script stops and asks for the release you were on before
# (--from-ref). It then reads that release's defaults from git and keeps the old value, with a comment, so
# the upgrade itself changes nothing. Your previous files are kept
# as *.pre-upgrade-<time> and the release's as terraform.tfvars.release; tools/least-privilege is
# handled the same way when its terraform.tfvars differs from the release's. A backend block of the
# release's type gets your attribute values; any other backend.tf is left as it is, with a warning.
# It refuses a file that still has git conflict markers, never runs a git command that changes
# HEAD, the index, branches or stashes, and touches no state, hooks or keys. Rerunning it is safe.
#   <checkout>      the git work tree to update; defaults to the checkout this script belongs to
#   --from-ref      the release's tag (or any commit) the checkout was on before your git update, e.g.
#                   v1.4.5; needed only when the script asks. 'git reflog' shows where it was
#   --ref           the release's tag (or any commit) to take the release's files from
#
# What it carries, for releases v1.4.3 to v1.4.6 of this wrapper:
#   - Every variable you set, in terraform.tfvars, *.auto.tfvars, their .json forms and --var-file
#     files, written into the new checkout's terraform.tfvars. Values equal to the old default are
#     left out, so you get the new release's defaults. Renamed variables are renamed; removed ones
#     are reported. A value that only a TF_VAR_ environment variable supplies is used for the checks
#     but not written: keep it in your environment. The release's example terraform.tfvars is kept
#     as terraform.tfvars.release.
#   - backend.tf, unchanged (the release's own is kept as backend.tf.release), and any other .tf
#     file you added that holds a backend or cloud block.
#   - Local state (terraform.tfstate, its backup and terraform.tfstate.d) when no backend is set, or
#     the state file of a local backend with its own path.
#   - Files your variables point to by a relative path (hook scripts under hooks/, an SSH public key)
#     that the new checkout doesn't have.
#   - The same for tools/least-privilege, when you use it. It is read the way its README runs it:
#     the wrapper's var files first, then its own; only what its own files change is written there.
# It reports, and does not copy: release files you edited, other files you added, and the
# Terraform workspace you had selected.
#
# A legacy azure-terraform-cnq checkout (v1.0.0 to v1.3.3) moves to the wrapper only through an
# import of the running cluster, which you run yourself. The script writes the wrapper's
# terraform.tfvars for that cluster, taking each value from the legacy state where the state records
# it (names, resource groups, VM size and count, zones, subnet, Key Vault, password secret, floating
# IPs, NSG sources, identities) and from the legacy tfvars otherwise. Every legacy setting is either
# carried, or named in the output. The script ends with the import steps for that cluster;
# they are also in README.md, under "From the legacy azure-terraform-cnq module". The legacy
# backend is never carried: the wrapper needs a state of its own.
#
# Needs: bash 3.2 or later (macOS's own works), terraform 1.12 or later, jq, and sha256sum or shasum.
# Exit: 0 done; 1 usage, a refusal or a failure; 2 written, but the new release's variable checks
# reject a value (fix it before running plan).
set -euo pipefail

me=$(basename "$0")
# mktemp with a suffix: BSD mktemp only fills X's at the end of the template.
mktemp_sfx() { local f; f=$(mktemp "$1") && mv "$f" "$f$2" && echo "$f$2"; }
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
releases="$here/releases"
# What each release added, removed, renamed or changed in its variables, from the first legacy release on.
changes="$here/variable-changes.json"
marker="# Written by tools/upgrade/upgrade.sh"

die() { echo "$me: $*" >&2; exit 1; }
say() { echo "$*"; }
warnings=()
warn() { warnings+=("$*"); echo "WARNING: $*" >&2; }

old="" new="" dry=0 force=0 core="" legacy_state="" legacy_storage_state="" inplace=0 checkout="" ref="" from_ref=""
extra_files=()
while [ $# -gt 0 ]; do
  case "$1" in
    --in-place)
      inplace=1; shift
      if [ $# -gt 0 ] && [ "${1#-}" = "$1" ]; then checkout=$1; shift; fi ;;
    --ref) ref=${2-}; [ -n "$ref" ] || die "--ref needs a git ref"; shift 2 ;;
    --from-ref) from_ref=${2-}; [ -n "$from_ref" ] || die "--from-ref needs a git ref"; shift 2 ;;
    --from) old=${2-}; shift 2 || die "--from needs a directory" ;;
    --to) new=${2-}; shift 2 || die "--to needs a directory" ;;
    --dry-run) dry=1; shift ;;
    --force) force=1; shift ;;
    --core-version) core=${2-}; shift 2 || die "--core-version needs a version" ;;
    --legacy-state|--legacy-storage-state)
      [ -n "${2-}" ] && [ -f "$2" ] || die "$1 needs an existing file"
      f="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"
      if [ "$1" = --legacy-state ]; then legacy_state=$f; else legacy_storage_state=$f; fi
      shift 2 ;;
    --var-file)
      [ -n "${2-}" ] && [ -f "$2" ] || die "--var-file needs an existing file"
      extra_files+=("$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"); shift 2 ;;
    -h|--help) sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown argument: $1 (see --help)" ;;
  esac
done
if [ "$inplace" = 1 ]; then
  [ -z "$old$new" ] || die "--in-place doesn't take --from or --to (see --help)"
  [ "$force" = 0 ] || die "--in-place doesn't need --force: rerunning it is safe"
  [ -z "$core$legacy_state$legacy_storage_state" ] || die "--core-version, --legacy-state and --legacy-storage-state apply only to --from with a legacy checkout"
  [ -n "$checkout" ] || checkout=$(cd "$here/../.." && pwd)
  [ -d "$checkout" ] || die "--in-place: no such directory: $checkout"
  checkout=$(cd "$checkout" && pwd)
  command -v git >/dev/null || die "git is not installed"
  [ "$(git -C "$checkout" rev-parse --is-inside-work-tree 2>/dev/null || true)" = true ] \
    || die "--in-place: $checkout is not a git work tree; use --from <old checkout> for a release you unpacked from an archive"
  [ -f "$checkout/variables.tf" ] || die "--in-place: no variables.tf in $checkout"
  old=$checkout new=$checkout
else
  [ -z "$ref" ] || die "--ref applies only to --in-place"
  [ -z "$from_ref" ] || die "--from-ref applies only to --in-place"
  [ -n "$old" ] || die "--from is required (see --help)"
  [ -n "$new" ] || new=$(cd "$here/../.." && pwd)
  [ -d "$old" ] || die "--from: no such directory: $old"
  [ -d "$new" ] || die "--to: no such directory: $new"
  old=$(cd "$old" && pwd); new=$(cd "$new" && pwd)
  [ ! "$old" -ef "$new" ] || die "--from and --to are the same directory"
fi
for t in terraform jq; do command -v "$t" >/dev/null || die "$t is not installed"; done
if command -v sha256sum >/dev/null; then sha256() { sha256sum "$1" | cut -d' ' -f1; }
elif command -v shasum >/dev/null; then sha256() { shasum -a 256 "$1" | cut -d' ' -f1; }
else die "neither sha256sum nor shasum is installed"; fi
# The manifests hold the sums of LF files. Git for Windows checks text files out with CRLF.
sha256_lf() { local t; t=$(mktemp "$tmp/lf.XXXXXX"); tr -d '\r' <"$1" >"$t"; sha256 "$t"; rm -f "$t"; }
# a.b.c.d >= x.y.z, numerically (no sort -V on every platform)
ver_ge() { awk -v a="$1" -v b="$2" 'BEGIN { n = split(a, x, "."); m = split(b, y, "."); k = n > m ? n : m
  for (i = 1; i <= k; i++) { if ((x[i] + 0) > (y[i] + 0)) exit 0; if ((x[i] + 0) < (y[i] + 0)) exit 1 } exit 0 }'; }
[ "$inplace" = 1 ] || { [ -f "$new/variables.tf" ] && [ -f "$new/tools/upgrade/upgrade.sh" ]; } \
  || die "--to doesn't look like a release of this wrapper (no variables.tf or tools/upgrade): $new"

# Values, including secrets, pass through here; nobody else may read it, and it goes on any exit.
umask 077
tmp=$(mktemp -d "${TMPDIR:-/tmp}/cnq-upgrade.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

# rules-<module>.json: what became of the wrapper's old variables, over all releases: renamed
# {old: newest name}, removed {old: why}, and defaults [variables whose default changed].
# var_rules is the file of the module at hand.
for m in root least-privilege; do
  var_rules="$tmp/rules-$m.json"
  jq --arg m "$m" '
    [.wrapper[][if $m == "root" then $m else "tools/" + $m end] // {}] as $entries
    | (reduce ($entries[].renamed // {} | to_entries[]) as $n ({}; # jq 1.7 and older need these parentheses
        map_values(if . == $n.key then $n.value else . end) + {($n.key): $n.value})) as $renamed
    | ([$entries[].removed // {}] | add) as $removed
    | {
        renamed: ($renamed | with_entries(select($removed[.value] == null))),
        removed: ($removed + ($renamed | with_entries(select($removed[.value] != null) | .value = $removed[.value]))),
        defaults: [$entries[].changed // {} | to_entries[] | select(.value | has("default")) | .key]
      }' "$changes" >"$var_rules" || die "$(jq --version) could not process $changes; its message is above"
done
# old_names: the variables a later release renamed or removed.
old_names() { jq -r '.renamed + .removed | keys[]' "$var_rules"; }
env_names() { compgen -e | sed -n 's/^TF_VAR_//p'; }

# --- Terraform as the parser -------------------------------------------------------------------
# A probe is a throwaway root module holding only a variables.tf and one output that returns every
# variable. Applying it with the user's var files makes Terraform itself read them (HCL or JSON,
# any file), apply defaults and types, and run the variable validations; nothing leaves this
# machine. TF_VAR_* and TF_CLI_ARGS* are removed so the result reflects the files alone.
var_names() { grep -o -E '^variable[[:space:]]+"[A-Za-z0-9_]+"' "$1" | cut -d'"' -f2; }
# Variables with no default: a top-level "default =" line inside the block (blocks end at a "}" in
# column 1, as terraform fmt writes them).
var_required() {
  awk '/^variable[[:space:]]+"/ { n=$2; gsub(/"/, "", n); d=0; inblk=1; next }
       inblk && /^[[:space:]]+default[[:space:]]*=/ { d=1 }
       inblk && /^}/ { if (!d) print n; inblk=0 }' "$1"
}
# TF_VAR_ names in env_pass are kept: required values that only the environment supplies.
env_pass=" "
clean_env() {
  local -a unset_args=()
  local v
  while IFS= read -r v; do
    case "$env_pass" in *" $v "*) continue ;; esac
    unset_args+=(-u "$v")
  done < <(compgen -e | grep -E '^(TF_VAR_|TF_CLI_ARGS|TF_WORKSPACE$|TF_DATA_DIR$|TF_LOG)' || true)
  env ${unset_args[@]+"${unset_args[@]}"} CHECKPOINT_DISABLE=1 TF_IN_AUTOMATION=1 "$@"
}
# probe <variables.tf> <base dir> <out.json> [var file...]; prints Terraform's errors and returns 1
# on failure. Relative paths in the values (an SSH key, hook scripts) resolve against <base dir>, as
# they do when Terraform runs there: the probe links to everything in it except Terraform's own files.
# A write into the probe's directory can follow one of these links into <base dir>, so the logs go
# next to it.
probe() {
  local vtf=$1 base=$2 out=$3 d n e
  shift 3
  d=$(mktemp -d "$tmp/probe.XXXXXX")
  rm -f "$tmp/last-probe-error.log"
  cp "$vtf" "$d/variables.tf"
  for e in "$base"/* "$base"/.[!.]*; do
    [ -e "$e" ] || continue
    case "$(basename "$e")" in
      *.tf|*.tf.json|*.tfvars|*.tfvars.json|.terraform|.terraform.lock.hcl|terraform.tfstate*|errored.tfstate) continue ;;
    esac
    ln -s "$e" "$d/$(basename "$e")"
  done
  {
    echo 'output "values" {'
    echo '  sensitive = true'
    echo '  value = {'
    for n in $(var_names "$vtf"); do echo "    $n = var.$n"; done
    echo '  }'
    echo '}'
  } >"$d/probe_output.tf"
  local -a args=()
  local f
  for f in "$@"; do args+=("-var-file=$f"); done
  clean_env terraform -chdir="$d" init -input=false -no-color >"$d.init.log" 2>&1 \
    || { cat "$d.init.log" >&2; return 1; }
  if ! clean_env terraform -chdir="$d" apply -auto-approve -input=false -no-color -lock=false ${args[@]+"${args[@]}"} >"$d.apply.log" 2>&1; then
    # Terraform quotes the var-file line in its errors, value included even for a sensitive
    # variable, and before 1.13 also lists the values a failed check used, behind a box-drawing
    # character (UTF-8 E2 94 xx). Both kinds of line are dropped so no value reaches the terminal.
    sed -n '/^Error/,$p' "$d.apply.log" | sed -E '/^[[:space:]]+[0-9]+:/d' | LC_ALL=C sed -E $'/^[[:space:]]+\xe2\x94/d' | sed 's/^/  | /' >&2
    cp "$d.apply.log" "$tmp/last-probe-error.log"
    return 1
  fi
  clean_env terraform -chdir="$d" output -json values >"$out"
}

# A copy of variables.tf without its validation blocks, for reading defaults: a rule that ties
# variables together (exactly one of two set) would otherwise fail on the defaults alone.
strip_validations() {
  awk '
    skip { depth += gsub(/\{/, "{"); depth -= gsub(/\}/, "}"); if (depth <= 0) skip = 0; next }
    /^[[:space:]]+validation[[:space:]]*\{/ { skip = 1; depth = gsub(/\{/, "{") - gsub(/\}/, "}"); if (depth <= 0) skip = 0; next }
    { print }' "$1" >"$2"
}

# The var files Terraform would load from a directory, in its order (later ones win).
var_files() {
  local dir=$1 f
  for f in terraform.tfvars terraform.tfvars.json; do [ -f "$dir/$f" ] && printf '%s\n' "$dir/$f"; done
  find -L "$dir" -maxdepth 1 -type f \( -name '*.auto.tfvars' -o -name '*.auto.tfvars.json' \) | LC_ALL=C sort
  return 0
}

# missing_required: the variables Terraform said had no value, from the last failed probe.
missing_required() {
  # Terraform wraps its messages, so the words can sit on different lines.
  [ -f "$tmp/last-probe-error.log" ] || return 0
  tr '\n' ' ' <"$tmp/last-probe-error.log" \
    | grep -o -E 'input[[:space:]]+variable[[:space:]]+"[A-Za-z0-9_]+"[[:space:]]+is[[:space:]]+not[[:space:]]+set' \
    | cut -d'"' -f2 | sort -u
}

# read_set <dir> <out.json> [file...]: the values the var files set, as {name: value}. The files
# are the given ones (read first: least-privilege reads the wrapper's this way), then the ones
# Terraform loads from <dir> by itself, then --var-file ones for the wrapper root. Values equal to
# what Terraform would have without the directory's own files (the default, or the given files'
# value) are left out; required variables are kept. A required value only a TF_VAR_ supplies is
# used, recorded in env_only, and left out.
# rs_vtf, when set, is the variables.tf to read against instead of <dir>'s own.
env_only=" " rs_vtf=""
read_set() {
  local dir=$1 out=$2 vals base reqf m try vtf
  shift 2
  vtf=${rs_vtf:-$dir/variables.tf}
  local -a pre=() files=()
  local f
  for f in "$@"; do pre+=("$f"); done
  while IFS= read -r f; do files+=("$f"); done < <(var_files "$dir")
  if [ "$dir" = "$old" ]; then for f in ${extra_files[@]+"${extra_files[@]}"}; do files+=("$f"); done; fi
  vals=$(mktemp "$tmp/vals.XXXXXX"); base=$(mktemp "$tmp/base.XXXXXX"); reqf=$(mktemp_sfx "$tmp/req.XXXXXX" ".json")
  for try in 1 2; do
    probe "$vtf" "$dir" "$vals" ${pre[@]+"${pre[@]}"} ${files[@]+"${files[@]}"} 2>"$tmp/probe.err" && break
    local retry=0
    for m in $(missing_required); do
      if [ -n "$(printenv "TF_VAR_$m" || true)" ]; then env_pass="$env_pass TF_VAR_$m "; env_only="$env_only$m "; retry=1; fi
    done
    if [ "$try" = 2 ] || [ "$retry" = 0 ]; then
      cat "$tmp/probe.err" >&2
      echo "$me: Terraform could not read the variables in $dir (errors above)." >&2
      return 1
    fi
  done
  # The baseline: the same variables without the directory's own files, validations off. Required
  # variables that nothing else supplies are filled with their values.
  strip_validations "$vtf" "$tmp/novalid.tf"
  jq --argjson req "$(var_required "$vtf" | jq -R . | jq -s .)" \
    'with_entries(select(.key as $k | $req | index($k)))' "$vals" >"$reqf"
  probe "$tmp/novalid.tf" "$dir" "$base" "$reqf" ${pre[@]+"${pre[@]}"} 2>/dev/null \
    || { echo "$me: Terraform could not evaluate the defaults in $vtf" >&2; return 1; }
  # With given files, a required variable they supply counts only when the directory changes it.
  local keepreq='true'
  [ "${#pre[@]}" -gt 0 ] && keepreq='false'
  jq -n --slurpfile v "$vals" --slurpfile b "$base" --argjson keepreq "$keepreq" --arg envonly "$env_only" \
    --argjson req "$(var_required "$vtf" | jq -R . | jq -s .)" '
      ($envonly | split(" ") | map(select(. != ""))) as $eo
      | $v[0] | with_entries(select(.key as $k | ($eo | index($k) | not)
          and ((.value != $b[0][$k]) or ($keepreq and ($req | index($k))))))' >"$out"
  # The changed-default check compares this baseline with the new release's, built the same way
  # (with the given files), so values the given files supply never look like changed defaults.
  cp "$base" "$out.defaults"
  # Report var files Terraform doesn't load on its own and that weren't given with --var-file.
  local g
  for g in "$dir"/*.tfvars "$dir"/*.tfvars.json; do
    [ -f "$g" ] || continue
    case "$(basename "$g")" in terraform.tfvars|terraform.tfvars.json|*.auto.tfvars|*.auto.tfvars.json) continue ;; esac
    case " ${extra_files[*]-} " in *" $g "*) continue ;; esac
    if [ "$dir" = "$old" ] && [ ! -d "$old/persistent-storage" ]; then
      warn "$(basename "$g") in $dir isn't loaded by Terraform on its own, so it wasn't read. If you pass it with -var-file, rerun with --var-file $g."
    else
      warn "$(basename "$g") in $dir isn't loaded by Terraform on its own, so it wasn't read; carry its values over by hand if you use it."
    fi
  done
  return 0
}

# --- HCL output -------------------------------------------------------------------------------
# Renders JSON values as tfvars HCL. Null attributes inside objects are dropped (optional object
# attributes default to null anyway); "${" and "%{" are escaped so nothing is read as a template.
jq_hcl='def hcl:
  if type == "string" then tojson | gsub("\\$\\{"; "$${") | gsub("%\\{"; "%%{")
  elif type == "array" then "[" + (map(hcl) | join(", ")) + "]"
  elif type == "object" then
    (to_entries | map(select(.value != null))) as $e
    | if ($e | length) == 0 then "{}" else
      "{ " + ($e | map((if (.key | test("\\A[A-Za-z_][A-Za-z0-9_-]*\\z")) then .key else (.key | hcl) end) + " = " + (.value | hcl)) | join(", ")) + " }"
      end
  else tojson end;'

# write_tfvars <values.json> <order variables.tf> <out file> <header text> [comments.json]
write_tfvars() {
  local vals=$1 vtf=$2 out=$3 header=$4 comments=${5:-}
  [ -n "$comments" ] || { comments=$(mktemp "$tmp/c.XXXXXX"); echo '{}' >"$comments"; }
  local gen
  gen=$(mktemp_sfx "$tmp/gen.XXXXXX" ".tfvars")
  {
    printf '%s\n' "$marker" "$header" ""
    jq -r --argjson order "$(var_names "$vtf" | jq -R . | jq -s .)" --slurpfile c "$comments" "$jq_hcl"'
      . as $v
      | ([$order[] | select(. as $k | $v | has($k))] + ([$v | keys[]] - $order)) as $keys
      | $keys[] | . as $k
      | (($c[0][$k] // []) | map("# " + .) | join("\n")) as $cm
      | (if $cm == "" then "" else $cm + "\n" end) + $k + " = " + ($v[$k] | hcl)' "$vals"
  } >"$gen"
  if ! clean_env terraform fmt -list=false "$gen" >/dev/null 2>&1; then
    die "internal error: the generated values for $out do not parse"
  fi
  cp "$gen" "$out"
}

# --- Releases ----------------------------------------------------------------------------------
# identify <dir> <prefix>: the release whose manifest matches <dir>/variables.tf, or "unknown".
identify() {
  local dir=$1 prefix=$2 sum m
  sum=$(sha256_lf "$dir/variables.tf")
  for m in "$releases"/*.sha256; do
    if grep -q -x -F "$sum  ${prefix}variables.tf" "$m"; then basename "$m" .sha256; return; fi
  done
  echo unknown
}

# Files your variables point to by a relative path: copied into the new checkout when it lacks them.
# Hook file names are relative to hooks/ (main.tf reads hooks/<name>).
copy_referenced() {
  local vals=$1 odir=$2 ndir=$3 p
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    case "$p" in /*|'~'*|*..*) continue ;; esac
    [ -f "$odir/$p" ] || continue
    if [ ! -e "$ndir/$p" ]; then
      say "  copy  $p (a variable points to it)"
      [ "$dry" = 1 ] || { mkdir -p "$(dirname "$ndir/$p")"; cp -p "$odir/$p" "$ndir/$p"; }
    elif ! cmp -s "$odir/$p" "$ndir/$p"; then
      warn "$p differs between the old and new checkout; a variable points to it and the new one is kept. Compare them."
    fi
  done < <(jq -r '(del(.node_hooks_files, .provisioner_hooks_files) | .. | strings),
                  ([.node_hooks_files, .provisioner_hooks_files][] | select(. != null) | .. | strings | "hooks/" + .)' "$vals")
}

# TF_VAR_ environment variables keep working in the new checkout, except for renamed or removed ones.
warn_env_renames() {
  local label=$1 v to
  while IFS= read -r v; do
    to=$(jq -r --arg v "$v" '.renamed[$v] // empty' "$var_rules")
    if [ -n "$to" ]; then
      warn "$label: TF_VAR_$v is set; the variable is now $to, so rename it in your environment."
    elif jq -e --arg v "$v" '.removed | has($v)' "$var_rules" >/dev/null; then
      warn "$label: TF_VAR_$v is set; the new release has no such variable."
    fi
  done < <(env_names)
}

# map_names <set.json> <mapped.json> <new variables.tf> <label>: applies the renames and removals
# (var_rules), reported; <mapped.json> holds only the new release's variables.
map_names() {
  local set=$1 mapped=$2 nvtf=$3 label=$4 k to why newnames
  newnames=$(var_names "$nvtf" | jq -R . | jq -s .)
  jq --argjson new "$newnames" --slurpfile r "$var_rules" '
    . as $s
    | reduce ($r[0].renamed | to_entries[]) as $n (.;
        if ($s | has($n.key)) and ($s | has($n.value) | not) then .[$n.value] = $s[$n.key] else . end)
    | with_entries(select(.key as $k | $new | index($k)))' "$set" >"$mapped"
  for k in $(jq -r --argjson new "$newnames" 'keys[] | select(. as $k | $new | index($k) | not)' "$set"); do
    to=$(jq -r --arg k "$k" '.renamed[$k] // empty' "$var_rules")
    why=$(jq -r --arg k "$k" '.removed[$k] // empty' "$var_rules")
    if [ -n "$to" ]; then
      say "  rename $k -> $to"
    elif [ "$k" = provisioner_custom_image_id ]; then
      # custom_image_id took over its job, so the two values are compared.
      if [ "$(jq -r '.provisioner_custom_image_id == .custom_image_id' "$set")" = true ]; then
        say "  drop  $k (same as custom_image_id, which now covers the provisioner)"
      else
        warn "$label: $k is gone: $why. Yours differed ($(jq -r '.custom_image_id // "default image"' "$set") for the nodes); dropped."
      fi
    elif [ -n "$why" ]; then
      warn "$label: $k is gone; $why. Dropped."
    else
      warn "$label: $k isn't a variable in the new release; dropped."
    fi
  done
}

# keep_changed_defaults <set.json> <mapped.json> <comments.json> <new variables.tf> <base dir> [file...]
# Defaults that changed: a variable you left at the old release's default (<set.json>.defaults, from
# read_set) whose default differs in the new release gets the old value written, with a comment, so
# the upgrade itself changes nothing. The new defaults are read the same way, with the given files; the
# new release's required variables have none, so they stay out.
keep_changed_defaults() {
  local set=$1 mapped=$2 comments=$3 nvtf=$4 base=$5 ndefs env k
  shift 5
  ndefs=$(mktemp "$tmp/ndefs.XXXXXX")
  strip_validations "$nvtf" "$tmp/novalid-new.tf"
  awk -v req=" $(var_required "$nvtf" | tr '\n' ' ')" '
    /^variable[[:space:]]/ { n = $2; gsub(/"/, "", n); skip = index(req, " " n " ") } !skip' "$tmp/novalid-new.tf" >"$tmp/optional-new.tf"
  probe "$tmp/optional-new.tf" "$base" "$ndefs" "$@" || die "Terraform could not evaluate the defaults in $nvtf (errors above)"
  jq --slurpfile r "$var_rules" 'with_entries(.key |= ($r[0].renamed[.] // .))' "$set.defaults" >"$set.d" && mv "$set.d" "$set.defaults"
  env=" $(env_names | jq -R -r --slurpfile r "$var_rules" '$r[0].renamed[.] // .' | tr '\n' ' ')"
  for k in $(jq -r --slurpfile n "$ndefs" --slurpfile m "$mapped" --arg envonly "$env_only" \
      '($envonly | split(" ")) as $eo | to_entries[] | select(.key as $k | ($m[0] | has($k) | not) and ($eo | index($k) | not) and ($n[0] | has($k)) and ($n[0][$k] != .value)) | .key' \
      "$set.defaults"); do
    case "$env" in *" $k "*) say "  keep  $k from your environment (its default changed, but a TF_VAR_ sets it)"; continue ;; esac
    jq --arg k "$k" --slurpfile o "$set.defaults" '. + {($k): $o[0][$k]}' "$mapped" >"$mapped.n" && mv "$mapped.n" "$mapped"
    jq --arg k "$k" --arg was "$(jq -c --arg k "$k" '.[$k]' "$set.defaults")" --arg now "$(jq -c --arg k "$k" '.[$k]' "$ndefs")" \
      '. + {($k): ["The default changed from \($was) to \($now) in this release; the old value is kept so nothing changes. Delete this line to take the new default."]}' \
      "$comments" >"$comments.n" && mv "$comments.n" "$comments"
    say "  keep  $k at the old default (the default changed)"
  done
}

# --- One root module (the wrapper, or tools/least-privilege) ------------------------------------
# A backend block in a .tf file: backend "..." or an HCP Terraform cloud block.
has_backend_block() { grep -q -E '^[[:space:]]*(backend[[:space:]]+"|cloud[[:space:]]*\{)' "$1"; }
in_release() { [ "$1" != unknown ] && awk -v p="$2" '$2 == p { found = 1 } END { exit !found }' "$releases/$1.sha256"; }

# upgrade_root <old dir> <new dir> <label> <manifest prefix> <rules> [file...]
# The files are read before the directory's own (least-privilege reads the wrapper's this way).
# Sets the global rc to 2 when the new release rejects a value.
upgrade_root() {
  local odir=$1 ndir=$2 label=$3 prefix=$4 rules=$5
  shift 5
  var_rules="$tmp/rules-$rules.json"
  local rel set mapped comments check probed f b skip_vars=0 has_backend=0 stamp
  stamp=$(date -u +%Y%m%dT%H%M%SZ)
  say ""
  say "== $label"
  rel=$(identify "$odir" "$prefix")
  if [ "$rel" = unknown ]; then
    warn "$label: $odir/variables.tf matches no release from v1.4.3 to v1.4.6 (edited, or another version). Variables are mapped by name; check the result closely."
  else
    say "  old release: $rel"
  fi

  # Does the old checkout use a backend, and would the move have to replace local state? Settled
  # before anything is written, so a refusal leaves the new checkout untouched.
  for f in "$odir"/*.tf; do [ -f "$f" ] && has_backend_block "$f" && has_backend=1; done
  local old_state=0 new_state=0
  { [ -f "$odir/terraform.tfstate" ] || [ -d "$odir/terraform.tfstate.d" ]; } && old_state=1
  { [ -e "$ndir/terraform.tfstate" ] || [ -e "$ndir/terraform.tfstate.d" ]; } && new_state=1
  if [ "$dry" = 0 ] && [ -f "$ndir/terraform.tfvars" ] && grep -q -F "$marker" "$ndir/terraform.tfvars" && [ "$force" != 1 ]; then
    die "$ndir/terraform.tfvars was already written by this script; rerun with --force to replace it"
  fi
  if [ "$has_backend" = 0 ] && [ "$old_state" = 1 ] && [ "$new_state" = 1 ] && [ "$force" != 1 ]; then
    die "$label: the new checkout already has local state ($ndir); rerun with --force to move it aside and copy the old checkout's"
  fi
  local lpath
  for f in "$odir"/*.tf; do
    [ -f "$f" ] && grep -q -E '^[[:space:]]*backend[[:space:]]+"local"' "$f" || continue
    lpath=$(sed -n -E 's/^[[:space:]]*path[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' "$f" | head -1)
    case "$lpath" in ""|/*) continue ;; esac
    if [ -f "$odir/$lpath" ] && [ -e "$ndir/$lpath" ] && [ "$force" != 1 ]; then
      die "$label: $ndir/$lpath already exists; rerun with --force to move it aside and copy the old checkout's"
    fi
  done

  warn_env_renames "$label"

  set=$(mktemp "$tmp/set.XXXXXX")
  if ! read_set "$odir" "$set" "$@"; then
    [ "$rules" = least-privilege ] || exit 1
    warn "$label: its variables couldn't be read (errors above), so its terraform.tfvars is not written; carry the values over by hand. Its backend and state are still carried."
    skip_vars=1
  fi
  local eo
  for eo in $env_only; do say "  keep  $eo in your environment (TF_VAR_$eo supplies it; not written to a file)"; done

  mapped=$(mktemp "$tmp/mapped.XXXXXX"); comments=$(mktemp "$tmp/comments.XXXXXX")
  echo '{}' >"$comments"
  if [ "$skip_vars" = 0 ]; then
    say "  variables set: $(jq 'length' "$set")"
    map_names "$set" "$mapped" "$ndir/variables.tf" "$label"

    keep_changed_defaults "$set" "$mapped" "$comments" "$ndir/variables.tf" "$odir" "$@"

    if grep -q -F 'variable "ssh_public_key_id"' "$ndir/variables.tf" \
       && [ "$(jq -r --arg envonly "$env_only" '($envonly | split(" ")) as $eo | . as $m | any("ssh_public_key_path", "ssh_public_key_id", "ssh_public_key_keyvault_secret_id"; . as $k | ($m | has($k)) or ($eo | index($k) != null)) | if . then true else false end' "$mapped")" = false ] \
       && [ "$rules" = root ]; then
      warn "$label: no SSH public key is set; the new release needs exactly one of ssh_public_key_id, ssh_public_key_keyvault_secret_id, or ssh_public_key_path."
    fi

    # The new release's own checks on the values, run where Terraform will run: a path that leaves the
    # checkout (../keys/id.pub) is resolved against the new checkout; others against the old one,
    # whose files are copied below when the new checkout lacks them.
    check=$(mktemp_sfx "$tmp/check.XXXXXX" ".json"); probed=$(mktemp "$tmp/probed.XXXXXX")
    jq --arg n "$ndir" 'walk(if type == "string" and startswith("../") then $n + "/" + . else . end)' "$mapped" >"$check"
    if ! probe "$ndir/variables.tf" "$odir" "$probed" "$@" "$check"; then
      warn "$label: the new release rejects these values (Terraform's errors above). Fix terraform.tfvars before running plan."
      rc=2
    fi
    local up
    for up in $(jq -r '[.. | strings | select(startswith("../"))] | unique[]' "$mapped"); do
      if [ -e "$odir/$up" ] && [ ! -e "$ndir/$up" ]; then
        warn "$label: $up exists from the old checkout but not from the new one; fix the path in terraform.tfvars."
      fi
    done

    say "  writing $(jq 'length' "$mapped") variables"
    if [ "$dry" = 0 ]; then
      if [ -f "$ndir/terraform.tfvars" ] && ! grep -q -F "$marker" "$ndir/terraform.tfvars"; then
        mv "$ndir/terraform.tfvars" "$ndir/terraform.tfvars.release"
      fi
      write_tfvars "$mapped" "$ndir/variables.tf" "$ndir/terraform.tfvars" \
        "# Carried over from $odir ($rel) on $(date -u +%Y-%m-%d). Values equal to a default are left out.
# The release's example file is terraform.tfvars.release." "$comments"
      chmod 600 "$ndir/terraform.tfvars"
    fi
    copy_referenced "$mapped" "$odir" "$ndir"
  fi

  # Backend. backend.tf always comes over, even with its block commented out (local state), so the
  # new release's placeholder backend never takes over. Other files with a backend or cloud block
  # come over when you added them; a backend you put into a release file (of either release) is reported
  # instead, since copying the file would undo the release's changes to it.
  for f in "$odir"/*.tf; do
    [ -f "$f" ] || continue
    b=$(basename "$f")
    if [ "$b" != backend.tf ]; then
      has_backend_block "$f" || continue
      if in_release "$rel" "${prefix}$b" || { [ -e "$ndir/$b" ] && ! cmp -s "$f" "$ndir/$b"; }; then
        warn "$label: you added a backend to the release file $b; move that block into backend.tf in the new checkout (the new $b is the release's)."
        continue
      fi
    fi
    if [ -f "$ndir/$b" ] && cmp -s "$f" "$ndir/$b"; then continue; fi
    say "  copy  $b (backend settings)"
    if [ "$dry" = 0 ]; then
      [ -f "$ndir/$b" ] && [ ! -e "$ndir/$b.release" ] && mv "$ndir/$b" "$ndir/$b.release"
      cp -p "$f" "$ndir/$b"
    fi
  done
  if [ ! -f "$odir/backend.tf" ] && [ "$has_backend" = 0 ] && [ -f "$ndir/backend.tf" ] && has_backend_block "$ndir/backend.tf"; then
    say "  move  backend.tf aside to backend.tf.release (the old checkout has none: its state is local)"
    [ "$dry" = 1 ] || mv "$ndir/backend.tf" "$ndir/backend.tf.release"
  fi

  # A local backend with its own path: carry that state file too.
  for f in "$odir"/*.tf; do
    [ -f "$f" ] && grep -q -E '^[[:space:]]*backend[[:space:]]+"local"' "$f" || continue
    lpath=$(sed -n -E 's/^[[:space:]]*path[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' "$f" | head -1)
    [ -n "$lpath" ] || continue
    case "$lpath" in
      /*) say "  keep  local backend state at $lpath (an absolute path; it stays where it is)" ;;
      *)
        if [ -f "$odir/$lpath" ]; then
          say "  copy  $lpath (local backend state)"
          if [ "$dry" = 0 ]; then
            mkdir -p "$(dirname "$ndir/$lpath")"
            [ -e "$ndir/$lpath" ] && mv "$ndir/$lpath" "$ndir/$lpath.pre-upgrade-$stamp"
            cp -p "$odir/$lpath" "$ndir/$lpath"
            [ -f "$odir/$lpath.backup" ] && cp -p "$odir/$lpath.backup" "$ndir/$lpath.backup"
          fi
        fi ;;
    esac
  done

  # Local state, when no backend is set.
  if [ "$old_state" = 1 ]; then
    if [ "$has_backend" = 1 ]; then
      warn "$label: $odir has a local terraform.tfstate but a backend is configured, so it isn't in use; not copied."
    else
      if [ "$new_state" = 1 ]; then
        say "  move  the new checkout's local state aside (*.pre-upgrade-$stamp)"
        if [ "$dry" = 0 ]; then
          for f in terraform.tfstate terraform.tfstate.backup terraform.tfstate.d; do
            [ -e "$ndir/$f" ] && mv "$ndir/$f" "$ndir/$f.pre-upgrade-$stamp"
          done
        fi
      fi
      say "  copy  local state (no backend is configured)"
      if [ "$dry" = 0 ]; then
        for f in terraform.tfstate terraform.tfstate.backup; do [ -f "$odir/$f" ] && cp -p "$odir/$f" "$ndir/$f"; done
        [ -d "$odir/terraform.tfstate.d" ] && cp -Rp "$odir/terraform.tfstate.d" "$ndir/terraform.tfstate.d"
      fi
    fi
  fi
  if [ -f "$odir/.terraform/environment" ]; then
    warn "$label: workspace \"$(cat "$odir/.terraform/environment")\" was selected; after terraform init, run: terraform workspace select $(cat "$odir/.terraform/environment")"
  fi

  # Release files you edited, and other files you added (reported, not copied).
  if [ "$rel" != unknown ]; then
    local sum path
    while read -r sum path || [ -n "$sum" ]; do
      case "$path" in "$prefix"*) ;; *) continue ;; esac
      f=${path#"$prefix"}
      case "$f" in terraform.tfvars|backend.tf) continue ;; esac
      # The root pass leaves tools/least-privilege to its own pass.
      [ -z "$prefix" ] && case "$f" in tools/least-privilege/*) continue ;; esac
      [ -f "$odir/$f" ] || continue
      [ "$(sha256 "$odir/$f")" = "$sum" ] || [ "$(sha256_lf "$odir/$f")" = "$sum" ] || warn "$label: you edited the release file $f; the new release's version is used. Compare them."
    done <"$releases/$rel.sha256"
    while IFS= read -r f; do
      f=${f#"$odir/"}
      case "$f" in
        .terraform/*|.terraform.lock.hcl|terraform.tfstate*|*.tfvars|*.tfvars.json|*.tfplan|*.out|crash.log|*.log|*.release|*.pre-upgrade-*) continue ;;
      esac
      case " ${extra_files[*]-} " in *" $odir/$f "*) continue ;; esac
      in_release "$rel" "${prefix}$f" && continue
      [ -e "$ndir/$f" ] && continue
      has_backend_block "$odir/$f" 2>/dev/null && continue
      warn "$label: $f is not part of the release and wasn't copied; bring it over yourself if you need it."
    done < <(find -L "$odir" -maxdepth 1 -type f ! -name '.*' | LC_ALL=C sort)
  fi
  return 0
}

# --- Legacy azure-terraform-cnq ------------------------------------------------------------------
# A setting that is in use, that is, not null, false or empty.
jq_is_set='def is_set: . != null and . != false and . != "" and . != [] and . != {}; '
legacy() {
  local ps="$old/persistent-storage" c p cs st pst facts vals comments notes out k f
  say "== Legacy azure-terraform-cnq checkout: $old"
  [ -n "$core" ] || die "a legacy move needs --core-version: the Qumulo Core version the cluster runs now (read it from the cluster, not from tfvars)"
  [[ "$core" =~ ^[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || die "--core-version: not a release version (x.y.z or x.y.z.w): $core"
  if ! ver_ge "$core" 7.9.2; then
    die "Qumulo Core $core is older than 7.9.2. The provider recommends 7.9.2 or later: older versions may not work with the node images it uses. Upgrade Qumulo Core on the cluster first."
  fi

  # The legacy state is the record of what runs; tfvars often drift from it. Without it the
  # values can't be carried reliably, so the move stops.
  st=$legacy_state
  if [ -z "$st" ] && [ -f "$old/terraform.tfstate" ]; then
    for f in "$old"/*.tf; do
      [ -f "$f" ] && has_backend_block "$f" && die "the legacy checkout keeps its state in a backend ($(basename "$f")), so $old/terraform.tfstate is not its state. Run 'terraform state pull > legacy.tfstate' in $old and pass --legacy-state legacy.tfstate"
    done
    st="$old/terraform.tfstate"
  fi
  [ -n "$st" ] || die "no legacy state found. Run 'terraform state pull > legacy.tfstate' in $old (it reads the state wherever its backend keeps it) and pass --legacy-state legacy.tfstate"
  jq -e '.resources' "$st" >/dev/null 2>&1 || die "$st is not a Terraform state file"
  pst=$legacy_storage_state
  if [ -z "$pst" ] && [ -f "$ps/terraform.tfstate" ]; then
    pst="$ps/terraform.tfstate"
    for f in "$ps"/*.tf; do
      if [ -f "$f" ] && has_backend_block "$f"; then
        warn "legacy: persistent-storage/ keeps its state in a backend, so its terraform.tfstate is ignored; pass --legacy-storage-state for the storage checks."
        pst=""; break
      fi
    done
  fi
  if [ -n "$pst" ]; then jq -e '.resources' "$pst" >/dev/null 2>&1 || die "$pst is not a Terraform state file"; fi

  if [ "$dry" = 0 ] && [ -f "$new/terraform.tfvars" ] && grep -q -F "$marker" "$new/terraform.tfvars" && [ "$force" != 1 ]; then
    die "$new/terraform.tfvars was already written by this script; rerun with --force to replace it"
  fi

  c=$(mktemp "$tmp/lc.XXXXXX"); p=$(mktemp "$tmp/lp.XXXXXX")
  read_set "$old" "$c" || exit 1
  if [ -f "$ps/variables.tf" ]; then read_set "$ps" "$p" || exit 1; else echo '{}' >"$p"; echo '{}' >"$p.defaults"; warn "legacy: no persistent-storage/ next to the legacy compute root; its settings are only checked through the compute state."; fi

  # Facts from the states. Addresses cover every legacy tag (v1.0.0 to v1.3.3).
  facts=$(mktemp "$tmp/lf.XXXXXX")
  jq -n --slurpfile cst "$st" --slurpfile pst "${pst:-/dev/null}" '
    def inst($s; $m; $mode; $t; $n): [$s.resources[]? | select((.module // "") == $m and .mode == $mode and .type == $t and .name == $n) | .instances[]?];
    def a($s; $m; $mode; $t; $n): (inst($s; $m; $mode; $t; $n)[0].attributes // null);
    ($cst[0]) as $c | ($pst[0] // {}) as $p
    | inst($c; "module.qcluster"; "managed"; "azurerm_linux_virtual_machine"; "node") as $vms
    | (a($c; ""; "data"; "terraform_remote_state"; "persistent_storage").outputs.value // {}) as $rs
    | (a($c; "module.qcluster"; "managed"; "azurerm_linux_virtual_machine"; "node")) as $vm
    | {
        dun: ($c.outputs.deployment_unique_name.value // a($c; ""; "managed"; "null_resource"; "name_lock").triggers.deployment_unique_name),
        rg: (a($c; ""; "data"; "azurerm_resource_group"; "cluster").name // a($c; ""; "managed"; "azurerm_resource_group"; "cluster_resource_group").name // a($c; ""; "managed"; "azurerm_resource_group"; "cluster").name),
        subscription: (($vm.id // "") | split("/") | .[2] // null),
        location: $vm.location,
        sizes: ($vms | map(.attributes.size) | unique),
        nodes: ($vms | length),
        zones: ($vms | map(.attributes.zone // "") | unique),
        node_identity: ($vm.identity[0].type // null),
        node_identity_id: ($vm.identity[0].identity_ids // [] | if length == 1 then .[0] else null end),
        subnet_id: (a($c; "module.qcluster"; "managed"; "azurerm_network_interface"; "node").ip_configuration[0].subnet_id // a($c; ""; "data"; "azurerm_subnet"; "selected").id),
        key_vault_id: (a($c; ""; "data"; "azurerm_key_vault"; "cluster").id // a($c; "module.secrets"; "managed"; "azurerm_key_vault"; "cluster").id // a($c; "module.secrets"; "data"; "azurerm_key_vault"; "cluster").id // a($p; ""; "managed"; "azurerm_key_vault"; "cluster").id
          // ((($vm.id // "") | split("/") | .[2] // null) as $sub | ($rs.persistent_storage_resource_group // $p.outputs.persistent_storage_resource_group.value) as $prg | ($rs.keyvault_name // $p.outputs.keyvault_name.value) as $kvn
             | if $sub and $prg and $kvn then "/subscriptions/\($sub)/resourceGroups/\($prg)/providers/Microsoft.KeyVault/vaults/\($kvn)" else null end)),
        ps_rg: ($rs.persistent_storage_resource_group // $p.outputs.persistent_storage_resource_group.value),
        password_ref: ([inst($c; "module.secrets"; "managed"; "azurerm_key_vault_secret"; "cluster")[] | select(.index_key == "password") | .attributes | select(.key_vault_id and .name) | .key_vault_id + "/secrets/" + .name][0]),
        floats: a($c; "module.qprovisioner"; "data"; "azurerm_app_configuration_key"; "floating_ips").value,
        prov_identity: a($c; "module.qprovisioner"; "data"; "azurerm_user_assigned_identity"; "identity").id,
        ssh_cidrs: ([inst($c; "module.qcluster"; "managed"; "azurerm_network_security_rule"; "cluster_ingress")[] | select(.index_key == "SSH") | .attributes | (.source_address_prefixes // []) + (if (.source_address_prefix // "") != "" then [.source_address_prefix] else [] end)][0]),
        icmp: ([inst($c; "module.qcluster"; "managed"; "azurerm_network_security_rule"; "cluster_ingress")[] | select(.index_key == "ICMP")] | length > 0),
        ssh_key: $vm.admin_ssh_key[0].public_key,
        appconfig_public: a($c; "module.qprovisioner"; "managed"; "azurerm_app_configuration"; "deployment_config").public_network_access,
        uuid: $c.outputs.qumulo_cluster_uuid.value,
        accounts: (($rs.persistent_storage_accounts // null) | if . == null then (inst($p; ""; "managed"; "azurerm_storage_account"; "cnq_storage") | if length > 0 then length else null end) else length end),
        soft: $p.outputs.soft_capacity_limit.value,
        replication: a($p; ""; "managed"; "azurerm_storage_account"; "cnq_storage").account_replication_type,
        ps_lock: (inst($p; ""; "managed"; "azurerm_management_lock"; "resource-group-level") | length > 0),
        disk_types: ([$c.resources[]? | select((.module // "") | startswith("module.qcluster.module.disk[")) | select(.type == "azurerm_managed_disk") | .instances[].attributes.storage_account_type] | unique)
      }' >"$facts" || die "could not read $st"

  local dun rg
  dun=$(jq -r '.dun // empty' "$facts"); rg=$(jq -r '.rg // .dun // empty' "$facts")
  [ -n "$dun" ] || die "$st holds no deployment_unique_name; is it the legacy compute root's state (not persistent-storage's)?"
  jq -e '.key_vault_id' "$facts" >/dev/null || die "the legacy Key Vault isn't in $st$([ -n "$pst" ] || printf ', and no persistent-storage state was given'); the import needs it. Pass --legacy-storage-state, or find the vault (the one listing the cluster's storage accounts) and set key_vault_id by hand."
  [ "$(jq '.nodes' "$facts")" -gt 0 ] || die "$st holds no node VMs; the cluster is gone or the state is from before its first apply"
  say "  cluster: $dun in resource group $rg ($(jq -r '.nodes' "$facts") nodes)"

  # The merged settings hold secrets: they go to jq through a private file, never its command line.
  cs=$(mktemp "$tmp/lcs.XXXXXX")
  jq -n --slurpfile c "$c" --slurpfile p "$p" --slurpfile cd "$c.defaults" --slurpfile pd "$p.defaults" '{c: ($cd[0] + $c[0]), p: ($pd[0] + $p[0])}' >"$cs"

  # Refusals: states the wrapper can't take over as they are.
  local why
  why=$(jq -r --slurpfile s "$cs" '
    ($s[0].c) as $a | ($s[0].p) as $q
    | if (.sizes | length) > 1 then "the node VMs have different sizes (\(.sizes | join(", "))); the wrapper has one vm_type. Finish the legacy resize first."
      elif ($a.q_target_node_count != null and $a.q_target_node_count < $a.q_node_count) or ($a.q_cluster_node_count != null and $a.q_cluster_node_count < $a.q_node_count)
        then "the legacy tfvars ask for fewer cluster members than VMs (an unfinished shrink). Set q_node_count to the target, apply with the legacy module, then move."
      elif (($a.az_environment // "public") | IN("public", "usgovernment") | not) then "az_environment \($a.az_environment) is not one the wrapper supports (public or usgovernment)."
      elif ($q.az_subscription_id != null and .subscription != null and ($q.az_subscription_id | ascii_downcase) != (.subscription | ascii_downcase))
        then "the persistent storage is in another subscription than the cluster; the wrapper can'"'"'t express that."
      else empty end' "$facts")
  [ -z "$why" ] || die "legacy: $why"

  # Floating IPs as the legacy provisioner last sent them to Qumulo Core (a comma list; ranges a.b.c.x-y counted).
  local nfloat fsrc=state
  if jq -e '.floats == null' "$facts" >/dev/null; then
    fsrc=tfvars
    jq -n --slurpfile s "$cs" '($s[0].c.cluster_floating_ips // []) | if length > 24 then [.[0]] else . end | {floats: join(",")}' >"$facts.fl"
  else
    cp "$facts" "$facts.fl"
  fi
  nfloat=$(jq -r '
    (.floats // "") | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(. != ""))
    | map(if test("^([0-9]+\\.){3}[0-9]+-[0-9]+$") then ((split("-")[1] | tonumber) - (split("-")[0] | split(".")[3] | tonumber) + 1)
          elif test("^([0-9]+\\.){3}[0-9]+-([0-9]+\\.){3}[0-9]+$") then ((split("-")[1] | split(".")[3] | tonumber) - (split("-")[0] | split(".")[3] | tonumber) + 1)
          else 1 end) | add // 0' "$facts.fl")

  vals=$(mktemp_sfx "$tmp/lv.XXXXXX" ".json"); comments=$(mktemp "$tmp/lcm.XXXXXX")
  # variable-changes.json lists the settings that carry over as they are; the computed ones are worked out here.
  jq -n --slurpfile s "$cs" --slurpfile f "$facts" --slurpfile ch "$changes" --arg core "$core" --argjson nfloat "$nfloat" --arg old "$old" "$jq_is_set"'
    ($s[0].c) as $a | ($s[0].p) as $q | ($f[0]) as $f
    | ($a.deployment_name | ascii_downcase | gsub("^-+"; "") | .[0:15] | gsub("-+$"; "")) as $dn
    | reduce ($ch[0].legacy_to_wrapper.root | to_entries[] | select(.value.to and (.value.computed | not))) as $e
        ({azure_environment: "public", cluster_product_type: "HOT"}; if $a[$e.key] | is_set then .[$e.value.to] = $a[$e.key] else . end)
    | .deployment_name = $dn
    | .azure_subscription_id = ($f.subscription // $a.az_subscription_id)
    | .location = ($f.location // ($a.az_location | ascii_downcase | gsub("\\s"; "")))
    | .resource_group_name = ($f.rg // $f.dun)
    | .subnet_id = $f.subnet_id
    | (if ($f.zones | map(select(. != "")) | length) > 0 then .availability_zones = ($f.zones | map(select(. != ""))) else . end)
    | .vm_type = $f.sizes[0]
    | .node_count = $f.nodes
    | .cluster_version = $core
    | .admin_pwd_or_keyvault_secret_id = ($f.password_ref // $a.q_cluster_admin_password)
    | .networking_mode = "qumulo_managed"
    | .floating_ip_count = (if $nfloat >= 3 then $nfloat else 0 end)
    | (if $nfloat >= 3 and ($a.q_cluster_fqdn // "") != "" then .cluster_fqdn = $a.q_cluster_fqdn else . end)
    | .allow_cidrs = (if ($f.ssh_cidrs // []) != [] then $f.ssh_cidrs else ($a.q_cluster_allow_cidrs // ["10.0.0.0/16"]) end)
    | .nsg_allow_ingress_icmp = $f.icmp
    | .key_vault_id = $f.key_vault_id
    | (if $f.ps_rg != null and (($f.ps_rg | ascii_downcase) != (($f.rg // $f.dun) | ascii_downcase)) then .persistent_storage_resource_group = $f.ps_rg else . end)
    | .soft_capacity_limit_tb = ($f.soft // $q.q_cluster_soft_capacity_limit // 500)
    | (if ($f.node_identity // "" | test("UserAssigned")) and $f.node_identity_id != null then .cluster_node_identity_id = $f.node_identity_id else . end)
    | (if ($f.node_identity // "" | test("UserAssigned")) and $f.prov_identity != null then .provisioner_identity_id = $f.prov_identity else . end)
    | .deletion_protection = false
    | (if $f.appconfig_public == "Disabled" and $f.uuid != null then .cluster_uuid = $f.uuid else . end)
    | (if ($a.admin_ssh_public_key_path // "") != "" then
         .ssh_public_key_path = ($a.admin_ssh_public_key_path | if startswith("/") or startswith("~") then . else $old + "/" + ltrimstr("./") end)
       else . end)
    | with_entries(select(.value != null))' >"$vals"

  # deployment_name must still be a valid wrapper name after lowercasing.
  jq -e '.deployment_name | test("^[a-z0-9][a-z0-9-]{0,13}[a-z0-9]$")' "$vals" >/dev/null \
    || die "legacy: deployment_name $(jq -r '.c.deployment_name' "$cs") can't become a wrapper deployment_name (2-15 lowercase letters, digits, interior hyphens)"

  # The SSH key file: kept where it is when it exists, else written from the key in the legacy state.
  local keyfile="" keytmp=""
  if jq -e '.ssh_public_key_path' "$vals" >/dev/null; then
    f=$(jq -r '.ssh_public_key_path' "$vals")
    case "$f" in "~"*) f="$HOME${f#\~}" ;; esac
    if [ ! -f "$f" ]; then
      if jq -e '.ssh_key' "$facts" >/dev/null; then
        keyfile="legacy-admin-ssh-key.pub"; keytmp=$(mktemp_sfx "$tmp/key.XXXXXX" ".pub"); jq -r '.ssh_key' "$facts" >"$keytmp"
        warn "legacy: the SSH public key $f isn't on this machine; the key from the legacy state is written to $new/$keyfile instead."
        jq --arg k "$keyfile" '.ssh_public_key_path = $k' "$vals" >"$vals.n" && mv "$vals.n" "$vals"
      else
        warn "legacy: the SSH public key $f isn't on this machine; point ssh_public_key_path at a copy of it."
      fi
    fi
  elif jq -e '.ssh_key' "$facts" >/dev/null; then
    keyfile="legacy-admin-ssh-key.pub"; keytmp=$(mktemp_sfx "$tmp/key.XXXXXX" ".pub"); jq -r '.ssh_key' "$facts" >"$keytmp"
    jq --arg k "$keyfile" '.ssh_public_key_path = $k' "$vals" >"$vals.n" && mv "$vals.n" "$vals"
  fi

  jq -n --slurpfile s "$cs" --slurpfile f "$facts" --argjson nfloat "$nfloat" --arg fsrc "$fsrc" '
    ($s[0].c) as $a | ($f[0]) as $f
    | {
        deployment_name: ["The legacy deployment_name, lowercased for the wrapper. The cluster keeps its legacy resource names: the provider uses the unique name in the import ID (\($f.dun))."],
        resource_group_name: ["From the legacy state. The import ID must use exactly this string."],
        location: ["From the node VMs in the legacy state."],
        subnet_id: ["From the node NICs in the legacy state. After the import, compare it with subnet_id in terraform state show, letter case included: any difference replaces the cluster."],
        availability_zones: ["The zones the node VMs run in now (legacy state). A different list rebuilds every node."],
        vm_type: ["The size of the node VMs (legacy state). A different size rebuilds every node."],
        node_count: ["The number of node VMs (legacy state)."],
        cluster_name: ["From the legacy q_cluster_name. Check it against the name the cluster reports; it can'"'"'t change after the first apply."],
        cluster_version: ["The version the cluster runs now, from --core-version (the legacy tfvars said \($a.q_cluster_version // "nothing"))."],
        admin_pwd_or_keyvault_secret_id: (if $f.password_ref then ["The legacy Key Vault secret that holds the admin password. The legacy compute workspace owns this secret: never run destroy there after the move."] else ["The plaintext legacy password; prefer a Key Vault secret ID."] end),
        networking_mode: ["Qumulo Core manages the floating IPs of every legacy cluster. It can'"'"'t change after the import.", "To confirm it: GET /v1/network/settings returns 200 on a Qumulo Managed cluster."],
        floating_ip_count: [(if $fsrc == "state" then "The floating IPs the legacy provisioner last gave Qumulo Core (\($nfloat))." else "CHECK: from the legacy tfvars cluster_floating_ips (\($nfloat)); the state doesn'"'"'t record them." end) + " After the import, compare with length(floating_ips) in terraform state show."],
        allow_cidrs: ["The sources of the legacy NSG'"'"'s inbound rules (legacy state)."],
        nsg_allow_ingress_icmp: ["Whether the legacy NSG allowed ICMP (legacy state)."],
        tags: ["The legacy az_tags. Azure import doesn'"'"'t read tags back, so the first plan updates them in place."],
        key_vault_id: ["The legacy Key Vault (legacy state). The provider finds the storage accounts through it."],
        persistent_storage_resource_group: ["The legacy persistent-storage resource group (legacy state)."],
        soft_capacity_limit_tb: ["CHECK: set this to the cluster'"'"'s capacity limit (qq capacity_clamp_get, or GET /v1/capacity/clamp), in TB (decimal). The legacy setting can differ from it. The first apply records this value without comparing it, and the wrapper can never lower it later."],
        provisioner_identity_id: ["The legacy provisioner identity (legacy state). Import can'"'"'t recover it."],
        cluster_node_identity_id: ["The node VMs'"'"' identity (legacy state). The import recovers it too: if terraform state show differs (letter case included), copy that value here."],
        deletion_protection: ["false keeps the first plan free of changes, even if the cluster has delete locks: the provider looks only at its own and leaves others alone. true adds the provider'"'"'s locks to the VMs and storage accounts (needs Microsoft.Authorization/locks/*)."],
        cluster_uuid: ["From the legacy state: the App Configuration store is private, so the provider may not read it."],
        ssh_public_key_path: ["The legacy admin SSH key. Nodes the wrapper builds take it for user qumulo; legacy nodes keep it for adminuser."]
      }' >"$comments"

  # Warnings: what the move leaves behind or changes.
  local w wall
  wall=$(jq -r --slurpfile s "$cs" --slurpfile ch "$changes" --slurpfile cd "$c.defaults" --argjson nfloat "$nfloat" --arg fsrc "$fsrc" --arg rg "$rg" --arg dn "$(jq -r '.deployment_name' "$vals")" "$jq_is_set"'
    ($s[0].c) as $a | ($s[0].p) as $q
    | (if $a.deployment_name != $dn then "deployment_name \($a.deployment_name) becomes \($dn) (the wrapper takes 2-15 lowercase letters, digits and interior hyphens). The cluster keeps its legacy names; never change deployment_name after the first apply, or the provider plans a new cluster." else empty end),
      (if $nfloat == 1 or $nfloat == 2 then "the cluster has \($nfloat) floating IP(s); the wrapper accepts 0 or 3-100, so floating_ip_count is 0 and cluster_fqdn is left out. Qumulo Core keeps the addresses." else empty end),
      (if ($a.q_cluster_fqdn // "") != "" and $nfloat < 3 then "q_cluster_fqdn is left out: the wrapper sets cluster_fqdn only with floating IPs." else empty end),
      (if (.sizes[0] // "") != ($a.q_vm_type // "") then "the legacy tfvars say q_vm_type \($a.q_vm_type), but the nodes are \(.sizes[0]); the nodes win." else empty end),
      (if .nodes != $a.q_node_count then "the legacy tfvars say q_node_count \($a.q_node_count), but \(.nodes) node VMs run; the VMs win." else empty end),
      (if ($a.q_cluster_allow_cidrs // null) != null and .ssh_cidrs != null and ((.ssh_cidrs // []) | sort) != ($a.q_cluster_allow_cidrs | sort) then "the legacy NSG allows \((.ssh_cidrs // []) | join(", ")), not the tfvars'"'"' q_cluster_allow_cidrs; the NSG wins." else empty end),
      (if (.node_identity // "" | test("UserAssigned")) and .prov_identity == null then "the nodes use a user-assigned identity but the legacy provisioner had none. The provider then gives its provisioner VM an identity of its own and grants it access to the App Configuration store and a Key Vault secret, which needs the right to create role assignments. To avoid that, set provisioner_identity_id to an identity with the provisioner'"'"'s rights before the first apply." else empty end),
      (if (.node_identity // "" | test("UserAssigned") | not) and .prov_identity != null then "the legacy provisioner had a user-assigned identity but the nodes don'"'"'t; provisioner_identity_id is left out, since with it set the provider grants new nodes no access to the storage accounts and Key Vault." else empty end),
      (if $a.skip_rbac_role_creation == true and (.node_identity == null) then "skip_rbac_role_creation was set and the nodes have no identity; the provider will create a node identity and role assignments, which needs rights the legacy deployment avoided." else empty end),
      (if ($a.package_format // "deb") == "rpm" then "the nodes run RHEL. Nodes the wrapper builds later use the provider'"'"'s default (Ubuntu) image unless you set one, and setting one rebuilds every node." else empty end),
      (if (.disk_types | length) > 1 then "the nodes'"'"' data disks mix types (\(.disk_types | join(", "))). The provider then refuses to add nodes until every node is replaced." else empty end),
      (if $q.az_lock_rg == true and ((.ps_rg // "") | ascii_downcase) == ($rg | ascii_downcase) then "the persistent-storage delete lock is on the cluster resource group, so it blocks removing the provisioner VM, node replacement, scale-down and destroy. Lift it before the first apply." elif .ps_lock then "the legacy delete lock on the persistent-storage resource group stays; the wrapper doesn'"'"'t manage it." else empty end),
      (if $a.q_replacement_cluster == true then "this legacy checkout is a replacement deployment; the cluster taken over is its own (\(.dun)), not q_existing_deployment_unique_name." else empty end),
      (if ($a.az_tags // $a.tags // null) != ($q.az_tags // $q.tags // null) and ($q.az_tags // $q.tags // null) != null then "the persistent-storage tags differ from the compute tags; the wrapper has one tag map, applied to the storage accounts too." else empty end),
      (if .soft != null and .accounts != null and ([([((.soft / 200) | ceil), 5] | max), 100] | min) != .accounts then "the cluster has \(.accounts) storage accounts; the provider expects \([([((.soft / 200) | ceil), 5] | max), 100] | min) for \(.soft) TB, which skews later capacity increases." else empty end),
      (if $fsrc == "tfvars" then "the state doesn'"'"'t record the floating IPs the legacy provisioner gave Qumulo Core; floating_ip_count \($nfloat) is from the tfvars cluster_floating_ips. Check it against the cluster before the import." else empty end),
      (if $a.enable_trusted_launch == true and $cd[0].enable_trusted_launch != true then "Trusted Launch stays on the existing nodes; nodes the wrapper builds later get it only on v4 sizes." else empty end),
      (if ($a.private_ip_address_host_offset // null) != null and $a.private_ip_address_host_offset != $cd[0].private_ip_address_host_offset then "private_ip_address_host_offset no longer applies: nodes the wrapper adds get addresses from Azure." else empty end),
      (if ($a.az_storage_acnt_name // "") != "" then "the legacy install-package storage account \($a.az_storage_acnt_name) is no longer used (the provider downloads Qumulo Core itself); clean it up after the move." else empty end),
      # The dropped settings in use whose reason is a warning; several can share one.
      ([$ch[0].legacy_to_wrapper | (.root | to_entries[] | select($a[.key] | is_set)), (."persistent-storage" | to_entries[] | select($q[.key] | is_set))
        | .value | select(.warn) | .dropped] | reduce .[] as $m ([]; if index([$m]) then . else . + [$m] end) | .[])
    ' "$facts") || die "internal error: the legacy warnings could not be worked out"
  while IFS= read -r w; do [ -n "$w" ] && warn "legacy: $w"; done <<<"$wall"
  w=$(jq -r --slurpfile c "$c" --slurpfile p "$p" '
    def dropped: to_entries[] | select(.value.dropped and (.value.warn | not)) | .key;
    [.legacy_to_wrapper | (.root | dropped | select(in($c[0]))),
      (."persistent-storage" | dropped | select(in($p[0]) and $p[0][.] != $c[0][.]) | "persistent-storage/" + .)] | join(", ")' "$changes")
  [ -z "$w" ] || say "  not carried: $w (tools/upgrade/variable-changes.json says why)"

  # The new release's own checks on these values, run where Terraform will run.
  local check probed
  check=$(mktemp_sfx "$tmp/check.XXXXXX" ".json"); probed=$(mktemp "$tmp/probed.XXXXXX")
  if [ -n "$keyfile" ]; then jq --arg k "$keytmp" '.ssh_public_key_path = $k' "$vals" >"$check"; else cp "$vals" "$check"; fi
  if ! probe "$new/variables.tf" "$new" "$probed" "$check"; then
    warn "legacy: the new release rejects these values (Terraform's errors above). Fix terraform.tfvars before the import."
    rc=2
  fi

  local uuid
  uuid=$(jq -r '.uuid // "not recorded"' "$facts")
  import_id="$(jq -r '.azure_subscription_id' "$vals")/$rg/$dun"
  notes="# Converted from the legacy azure-terraform-cnq checkout $old on $(date -u +%Y-%m-%d), with its state.
# The release's example file is terraform.tfvars.release.
#
# Import the running cluster before you plan or apply. The steps are in README.md, under \"From the
# legacy azure-terraform-cnq module\".
#   Import ID:           $import_id
#   Legacy cluster UUID: $uuid (compare it with cluster_uuid after the import)
#
# Not written, on purpose: storage_replication_type (read from the storage accounts$(jq -r 'if .replication then "; legacy: " + .replication else "" end' "$facts")),
# images (setting one rebuilds every node), and the
# private-endpoint settings. nexus_api_token_or_keyvault_secret_id is needed (or QUMULO_NEXUS_API_TOKEN):
# a cluster not yet registered in Nexus shows a registration update on the first plan."

  # A legacy backend points at the legacy state: using it here would plan the legacy resources away.
  for f in "$old"/*.tf; do
    if [ -f "$f" ] && has_backend_block "$f"; then
      warn "legacy: $(basename "$f") holds the legacy backend and isn't carried; give the new checkout a state of its own."
      break
    fi
  done

  out="$new/terraform.tfvars"
  say "  writing $(jq 'length' "$vals") variables to $out"
  if [ "$dry" = 0 ]; then
    if [ -f "$out" ] && ! grep -q -F "$marker" "$out"; then mv "$out" "$new/terraform.tfvars.release"; fi
    write_tfvars "$vals" "$new/variables.tf" "$out" "$notes" "$comments"
    chmod 600 "$out"
    if [ -n "$keyfile" ]; then cp "$keytmp" "$new/$keyfile"; say "  wrote $new/$keyfile"; fi
  fi
  return 0
}

# --- In place (--in-place) -----------------------------------------------------------------------
# The checkout is already the new release (the user updated it with git); the release's pristine
# files come from git at $ref, the old release's variables.tf at $from_ref. Only read-only git
# commands run here, plus one 'git fetch --tags'.

# show_at <git ref> <path relative to the checkout> <out>: the file at that ref; fails when it doesn't have it.
show_at() {
  git -C "$checkout" cat-file -e "$1:./$2" 2>/dev/null || return 1
  git -C "$checkout" show "$1:./$2" >"$3"
}
rel_show() { show_at "$ref" "$1" "$2"; }
# same_text <a> <b>: equal apart from line endings (a checkout with core.autocrlf has CRLF files).
same_text() { cmp -s <(tr -d '\r' <"$1") <(tr -d '\r' <"$2"); }
has_conflict_markers() { grep -q -E '^(<<<<<<< |=======[[:space:]]*$|>>>>>>> )' "$1"; }
# pre_upgrade_name <file>: <file>.pre-upgrade-<stamp>, never an existing name.
pre_upgrade_name() {
  local n="$1.pre-upgrade-$stamp" i=2
  while [ -e "$n" ]; do n="$1.pre-upgrade-$stamp-$i"; i=$((i + 1)); done
  printf '%s\n' "$n"
}

# vars_match: the checkout's tracked .tf files, backend.tf aside, are the ones at $ref (line endings
# aside). A release that changes no variable still changes something here (main.tf, versions.tf).
vars_match() {
  git -C "$checkout" diff --quiet --ignore-cr-at-eol "$ref" -- '*.tf' \
    ':(exclude)backend.tf' ':(exclude)tools/least-privilege/backend.tf' 2>/dev/null
}
fetched=0
inplace_ref() {
  local d given=1
  if [ -z "$ref" ]; then
    given=0
    if ! d=$(git -C "$checkout" describe --tags --abbrev=0 2>/dev/null); then
      say "No release tag behind HEAD locally; fetching tags from the remote."
      fetched=1
      git -C "$checkout" fetch --tags >&2 || die "git fetch --tags failed in $checkout; pass the release's tag with --ref"
      d=$(git -C "$checkout" describe --tags --abbrev=0 2>/dev/null) \
        || die "no release tag behind HEAD in $checkout, even after fetching tags; pass the release's tag with --ref"
    fi
    ref=$d
    # The latest local tag behind HEAD may be an older release when the new release's tag was never
    # fetched: the checkout's .tf files tell.
    if ! vars_match; then
      if [ "$fetched" = 0 ]; then
        say "The checkout's .tf files aren't the ones at $ref, the latest local tag behind HEAD; fetching tags from the remote."
        fetched=1
        if git -C "$checkout" fetch --tags >&2; then
          d=$(git -C "$checkout" describe --tags --abbrev=0 2>/dev/null) && ref=$d
        fi
      fi
      vars_match || die "the .tf files in $checkout aren't the ones at $ref, the latest tag behind HEAD, so $ref isn't the release this checkout is on (its tag isn't fetched, or a .tf file was edited); pass the release's tag with --ref"
    fi
  fi
  if ! git -C "$checkout" cat-file -e "$ref:./terraform.tfvars" 2>/dev/null; then
    if [ "$fetched" = 0 ]; then
      say "$ref:terraform.tfvars isn't in the local repository; fetching tags from the remote."
      fetched=1
      git -C "$checkout" fetch --tags >&2 || die "git fetch --tags failed in $checkout"
    fi
    git -C "$checkout" cat-file -e "$ref:./terraform.tfvars" 2>/dev/null \
      || die "$ref has no terraform.tfvars for this checkout (not a release tag of this wrapper, or not fetched); pass the release's tag with --ref"
  fi
  if [ "$given" = 1 ] && ! vars_match; then
    warn "the .tf files in $checkout aren't the ones at $ref; check that $ref is the release this checkout is on (an edited .tf file shows this too)."
  fi
}
# inplace_from_ref: --from-ref names a commit with this wrapper's variables.tf, fetching tags once
# (shared with inplace_ref) when it isn't in the local repository.
inplace_from_ref() {
  if ! git -C "$checkout" cat-file -e "$from_ref:./variables.tf" 2>/dev/null; then
    if [ "$fetched" = 0 ]; then
      say "$from_ref:variables.tf isn't in the local repository; fetching tags from the remote."
      fetched=1
      git -C "$checkout" fetch --tags >&2 || die "git fetch --tags failed in $checkout"
    fi
    git -C "$checkout" cat-file -e "$from_ref:./variables.tf" 2>/dev/null \
      || die "--from-ref $from_ref has no variables.tf for this checkout (not a release tag of this wrapper, or not fetched); pass the tag of the release the checkout was on before your git update"
  fi
}

# backend_awk: reads a backend.tf. mode=parse prints "NONE", "UNSUPPORTED <why>" or "OK <type>"
# followed by one "name<TAB>value" line per attribute of the backend block. mode=merge (with
# attrs=<file of name<TAB>value>) prints the file with those values put into its backend block:
# attributes it sets are replaced (keeping its comments), the others are added at the block's end.
# Only one-line attributes are handled; nested blocks, lists, maps and multi-line values are UNSUPPORTED.
# shellcheck disable=SC2016 # awk program, not shell
backend_awk='
function trim(x) { sub(/^[ \t]+/, "", x); sub(/[ \t\r]+$/, "", x); return x }
# value at the start of s: sets PV (the value) and PR (what follows); 0 when not a one-line value.
function val(s,   i, c, esc, cut, j, t) {
  if (substr(s, 1, 1) == "\"") {
    esc = 0
    for (i = 2; i <= length(s); i++) {
      c = substr(s, i, 1)
      if (esc) { esc = 0; continue }
      if (c == "\\") { esc = 1; continue }
      if (c == "\"") { PV = substr(s, 1, i); PR = substr(s, i + 1); return 1 }
    }
    return 0
  }
  if (substr(s, 1, 2) == "<<") return 0
  cut = length(s) + 1
  i = index(s, "#"); if (i && i < cut) cut = i
  j = index(s, "//"); if (j && j < cut) cut = j
  PV = trim(substr(s, 1, cut - 1)); PR = substr(s, cut)
  if (PV == "" || index(PV, "\"")) return 0
  if (PV ~ /[\[\{\(]/) return 0
  return 1
}
function bad(why) { if (!err) err = why }
BEGIN {
  if (mode == "merge") while ((getline l < attrs) > 0) { t = index(l, "\t"); k = substr(l, 1, t - 1); A[k] = substr(l, t + 1); ORD[++na] = k }
}
{
  line = $0; s = trim(line)
  if (inblk) {
    if (s == "" || substr(s, 1, 1) == "#" || substr(s, 1, 2) == "//") { out[++no] = line; next }
    if (s ~ /^\}[ \t]*(#.*|\/\/.*)?$/) {
      inblk = 0
      for (i = 1; i <= na; i++) if (!(ORD[i] in SEEN)) out[++no] = ind ORD[i] " = " A[ORD[i]]
      out[++no] = line; next
    }
    if (match(s, /^[A-Za-z_][A-Za-z0-9_-]*[ \t]*=/)) {
      k = substr(s, 1, RLENGTH - 1); sub(/[ \t]+$/, "", k)
      if (!val(trim(substr(s, RLENGTH + 1)))) { bad("a multi-line or unparsed value for " k); next }
      if (trim(PR) != "" && trim(PR) !~ /^(#|\/\/)/) { bad("more than one value on a line (" k ")"); next }
      nattr++; NM[nattr] = k; VL[nattr] = PV
      if (ind == "") { match(line, /^[ \t]*/); ind = substr(line, 1, RLENGTH) }
      if (mode == "merge" && (k in A)) {
        SEEN[k] = 1
        match(line, /=[ \t]*/); pre = substr(line, 1, RSTART + RLENGTH - 1)
        rest = PR; out[++no] = pre A[k] (trim(rest) == "" ? "" : " " trim(rest))
      } else out[++no] = line
      next
    }
    bad("a nested block or an unparsed line in the backend block"); next
  }
  if (substr(s, 1, 1) == "#" || substr(s, 1, 2) == "//") { out[++no] = line; next }
  if (index(s, "/*")) bad("a /* */ comment")
  if (s ~ /^cloud[ \t]*\{/) { nb++; type = "cloud" }
  if (match(s, /^backend[ \t]+"[^"]*"[ \t]*\{/)) {
    nb++; type = substr(s, 1, RLENGTH); sub(/^backend[ \t]+"/, "", type); sub(/"[ \t]*\{$/, "", type)
    if (trim(substr(s, RLENGTH + 1)) !~ /^(#.*|\/\/.*)?$/) bad("a one-line backend block")
    else inblk = 1
  }
  out[++no] = line
}
END {
  if (nb > 1) bad("more than one backend or cloud block")
  if (inblk) bad("an unclosed backend block")
  if (mode == "merge") { for (i = 1; i <= no; i++) print out[i]; exit }
  if (nb == 0) { print "NONE"; exit }
  if (err) { print "UNSUPPORTED " err; exit }
  print "OK " type
  for (i = 1; i <= nattr; i++) print NM[i] "\t" VL[i]
}'

# backend_skel_awk: a backend.tf's lines outside its backend block's attributes, comments and blank
# lines left out, as "<line without whitespace><TAB><line as written, trimmed>".
# shellcheck disable=SC2016 # awk program, not shell
backend_skel_awk='
function strip(s,   i, c, q, esc) {
  q = 0; esc = 0
  for (i = 1; i <= length(s); i++) {
    c = substr(s, i, 1)
    if (q) { if (esc) esc = 0; else if (c == "\\") esc = 1; else if (c == "\"") q = 0; continue }
    if (c == "\"") { q = 1; continue }
    if (c == "#" || (c == "/" && substr(s, i + 1, 1) == "/")) return substr(s, 1, i - 1)
  }
  return s
}
{
  s = strip($0); sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s)
  if (s == "") next
  if (inblk) { if (s == "}") inblk = 0; else next }
  else if (s ~ /^backend[ \t]+"[^"]*"[ \t]*\{$/) inblk = 1
  n = s; gsub(/[ \t]+/, "", n)
  print n "\t" s
}'
# skel_only <a> <b>: the lines of skeleton <a> that <b> lacks, as written, " | " between them (five at most).
skel_only() {
  awk -F '\t' -v b="$2" '
    BEGIN { while ((getline l < b) > 0) { split(l, p, "\t"); seen[p[1]] = 1 } }
    !($1 in seen) { n++; if (n <= 5) out = out (n > 1 ? " | " : "") substr($0, length($1) + 2) }
    END { if (n > 5) out = out " | and " (n - 5) " more"; print out }' "$1"
}

# inplace_backend <dir> <path prefix> <label>
inplace_backend() {
  local dir=$1 prefix=$2 label=$3 lb rb lp rp ltype rtype u merged pre k same unset_rel
  lb="$dir/backend.tf"; rb=$(mktemp "$tmp/relbackend.XXXXXX")
  if ! rel_show "${prefix}backend.tf" "$rb"; then
    [ -f "$lb" ] && say "  keep  backend.tf ($ref has none)"
    return 0
  fi
  if [ ! -f "$lb" ]; then say "  skip  backend.tf (none in $dir)"; return 0; fi
  lp=$(mktemp "$tmp/lb.XXXXXX"); rp=$(mktemp "$tmp/rb.XXXXXX")
  tr -d '\r' <"$lb" | awk -v mode=parse "$backend_awk" >"$lp"
  tr -d '\r' <"$rb" | awk -v mode=parse "$backend_awk" >"$rp"
  ltype=$(head -1 "$lp"); rtype=$(head -1 "$rp")
  case "$rtype" in
    "OK cloud"|NONE|UNSUPPORTED*)
      if ! same_text "$lb" "$rb"; then
        warn "$label: the release's backend.tf at $ref has no backend block this script can merge into; your backend.tf is left as it is. Compare it with: git show $ref:${prefix}backend.tf"
      fi
      return 0 ;;
  esac
  rtype=${rtype#OK }
  case "$ltype" in
    NONE)
      warn "$label: your backend.tf has no backend block (local state), so it is left as it is; the release's has a backend \"$rtype\" block." ; return 0 ;;
    UNSUPPORTED*)
      warn "$label: your backend.tf has ${ltype#UNSUPPORTED }, which this script doesn't merge; it is left as it is. Compare it with: git show $ref:${prefix}backend.tf"; return 0 ;;
  esac
  ltype=${ltype#OK }
  if [ "$ltype" != "$rtype" ]; then
    warn "$label: your backend.tf uses a $( [ "$ltype" = cloud ] && echo 'cloud block' || echo "backend \"$ltype\"") and the release's a backend \"$rtype\"; yours is left as it is."
    return 0
  fi
  # Only the backend block's settings are merged: anything else in your file (other terraform
  # arguments, other blocks) must be what the release's has, or the merge would drop it.
  local lsk rsk only_l only_r found
  lsk=$(mktemp "$tmp/lsk.XXXXXX"); rsk=$(mktemp "$tmp/rsk.XXXXXX")
  tr -d '\r' <"$lb" | awk "$backend_skel_awk" >"$lsk"
  tr -d '\r' <"$rb" | awk "$backend_skel_awk" >"$rsk"
  if ! cmp -s <(cut -f1 "$lsk") <(cut -f1 "$rsk"); then
    only_l=$(skel_only "$lsk" "$rsk"); only_r=$(skel_only "$rsk" "$lsk")
    found=""
    [ -z "$only_l" ] || found="yours has: $only_l"
    [ -z "$only_r" ] || found="${found:+$found; }the release's has: $only_r"
    [ -n "$found" ] || found="the same lines in another order"
    warn "$label: outside the backend block's settings your backend.tf differs from the release's ($found), so it is left as it is and nothing is merged; carry your changes into the release's by hand. Compare it with: git show $ref:${prefix}backend.tf"
    return 0
  fi
  # The user's attributes into the release's file.
  u=$(mktemp "$tmp/battrs.XXXXXX"); tail -n +2 "$lp" >"$u"
  merged=$(mktemp_sfx "$tmp/backend.XXXXXX" ".tf")
  tr -d '\r' <"$rb" | awk -v mode=merge -v attrs="$u" "$backend_awk" >"$merged"
  if ! clean_env terraform fmt -list=false "$merged" >/dev/null 2>&1; then
    warn "$label: merging your backend.tf into the release's gave a file Terraform can't read; yours is left as it is."
    return 0
  fi
  # Release attributes you don't set keep the release's value; all-placeholder values mean unconfigured.
  unset_rel="" same=1 nstr=0
  while IFS="$(printf '\t')" read -r k _; do
    [ -n "$k" ] || continue
    if ! cut -f1 "$u" | grep -q -x -F "$k"; then unset_rel="$unset_rel $k"; fi
  done < <(tail -n +2 "$rp")
  while IFS="$(printf '\t')" read -r k v; do
    case "$v" in \"*) nstr=$((nstr + 1)) ;; *) continue ;; esac
    [ "$(awk -F '\t' -v k="$k" '$1 == k { print $2; exit }' "$u")" = "$v" ] || same=0
  done < <(tail -n +2 "$rp")
  [ -z "$unset_rel" ] || warn "$label: the release's backend.tf sets$unset_rel, which yours didn't; the release's values are used. Check them."
  [ "$same" = 0 ] || [ "$nstr" = 0 ] || warn "$label: the backend \"$rtype\" in backend.tf still has the release's placeholder values; it isn't configured. Set it before terraform init."
  if same_text "$merged" "$lb"; then say "  keep  backend.tf (already the release's, with your values)"; return 0; fi
  pre=$(pre_upgrade_name "$lb")
  say "  merge backend.tf: the release's at $ref with your backend \"$rtype\" values (yours kept as $(basename "$pre"))"
  if [ "$dry" = 0 ]; then
    cp -p "$lb" "$pre"
    cat "$merged" >"$lb"
  fi
  return 0
}

# tfvars_keys <var file>: the variable names it sets: a .json file's top-level keys, an HCL file's
# attributes at nesting depth 0 (strings, comments and heredocs skipped). Terraform only warns about
# a value for a variable that isn't declared, and the probes drop it; these names find them.
# shellcheck disable=SC2016 # awk program, not shell
tfvars_keys_awk='
{
  line = $0
  if (hd != "") { t = line; sub(/^[ \t]+/, "", t); sub(/[ \t]+$/, "", t); if (t == hd) hd = ""; next }
  if (!bc && depth == 0 && match(line, /^[ \t]*[A-Za-z_][A-Za-z0-9_-]*[ \t]*=/) && substr(line, RSTART + RLENGTH, 1) != "=") {
    k = substr(line, RSTART, RLENGTH - 1); gsub(/[ \t]/, "", k); print k
  }
  q = 0
  for (i = 1; i <= length(line); i++) {
    c = substr(line, i, 1)
    if (bc) { if (c == "*" && substr(line, i + 1, 1) == "/") { bc = 0; i++ }; continue }
    if (q) { if (c == "\\") i++; else if (c == "\"") q = 0; continue }
    if (c == "\"") { q = 1; continue }
    if (c == "#" || (c == "/" && substr(line, i + 1, 1) == "/")) break
    if (c == "/" && substr(line, i + 1, 1) == "*") { bc = 1; i++; continue }
    if (c == "<" && substr(line, i + 1, 1) == "<") {
      r = substr(line, i + 2); sub(/^-/, "", r); sub(/[ \t]+$/, "", r)
      if (r ~ /^[A-Za-z_][A-Za-z0-9_-]*$/) { hd = r; break }
    }
    if (c == "{" || c == "[" || c == "(") depth++
    else if (c == "}" || c == "]" || c == ")") depth--
  }
}'
tfvars_keys() {
  case "$1" in
    *.json) jq -r 'if type == "object" then keys_unsorted[] else empty end' "$1" 2>/dev/null || true ;;
    *) tr -d '\r' <"$1" | awk "$tfvars_keys_awk" ;;
  esac
}
# undeclared_keys <dir> <variables.tf>: the names <dir>'s own var files (and --var-file ones for the
# wrapper root) set that <variables.tf> doesn't declare, apart from the old names map_names handles; sorted.
undeclared_keys() {
  local dir=$1 vtf=$2 f
  local -a own=()
  while IFS= read -r f; do own+=("$f"); done < <(var_files "$dir")
  if [ "$dir" = "$checkout" ]; then for f in ${extra_files[@]+"${extra_files[@]}"}; do own+=("$f"); done; fi
  for f in ${own[@]+"${own[@]}"}; do tfvars_keys "$f"; done | LC_ALL=C sort -u \
    | grep -v -x -F -f <(var_names "$vtf"; old_names) || true
}

# nothing_to_carry <dir> <path prefix>: terraform.tfvars is missing or the release's own, and no other
# var file sets anything.
nothing_to_carry() {
  local rt; rt=$(mktemp "$tmp/rt.XXXXXX")
  [ -z "$(var_files "$1" | grep -v -x -F "$1/terraform.tfvars")" ] || return 1
  [ "$1" != "$checkout" ] || [ "${#extra_files[@]}" = 0 ] || return 1
  [ ! -f "$1/terraform.tfvars" ] || { rel_show "$2terraform.tfvars" "$rt" && same_text "$1/terraform.tfvars" "$rt"; }
}

# inplace_root <dir> <path prefix> <label> <rules> [file...]: the files are read before the
# directory's own, as in upgrade_root. Sets the global rc to 2 when the release rejects a value.
inplace_root() {
  local dir=$1 prefix=$2 label=$3 rules=$4
  shift 4
  var_rules="$tmp/rules-$rules.json"
  local lt="$dir/terraform.tfvars" rt set mapped aug probed gen pre n ovtf oldnames comments
  say ""
  say "== $label"
  if nothing_to_carry "$dir" "$prefix"; then
    say "  keep  terraform.tfvars: it is missing, or the release's own at $ref; nothing to carry"
    inplace_backend "$dir" "$prefix" "$label"
    return 0
  fi
  # The old release's variables.tf, the definitions your values were written against. Without --from-ref
  # they are read against this release's: need_from_ref found no changed default that matters to you.
  ovtf=$(mktemp_sfx "$tmp/oldvars.XXXXXX" ".tf")
  if [ -z "$from_ref" ]; then
    ovtf=""
  elif ! show_at "$from_ref" "${prefix}variables.tf" "$ovtf"; then
    warn "$label: $from_ref has no ${prefix}variables.tf, so its values are read against this release's variables and defaults that changed aren't checked."
    ovtf=""
  fi
  rt=$(mktemp "$tmp/reltfvars.XXXXXX")
  if ! rel_show "${prefix}terraform.tfvars" "$rt"; then
    say "  skip  terraform.tfvars ($ref has none)"
  else
    # Without a terraform.tfvars, only your other var files are read.
    [ -f "$lt" ] || lt=/dev/null
    warn_env_renames "$label"
    # Read against the old release's variables (validations off: the new release's checks run below),
    # as --from reads an old checkout, so the baseline holds the old defaults. Names only this release
    # declares (you may have added one already) and the old names the rename rules know are declared
    # too, with no default, so they are read but never count as a changed default.
    aug=$(mktemp_sfx "$tmp/aug.XXXXXX" ".tf")
    strip_validations "${ovtf:-$dir/variables.tf}" "$aug"
    oldnames=$(var_names "$aug" | jq -R . | jq -s .)
    for n in $(var_names "$dir/variables.tf") $(old_names); do
      var_names "$aug" | grep -q -x -F "$n" || printf '\nvariable "%s" {\n  type    = any\n  default = null\n}\n' "$n" >>"$aug"
    done
    set=$(mktemp "$tmp/set.XXXXXX")
    rs_vtf=$aug
    if ! read_set "$dir" "$set" "$@"; then
      rs_vtf=""
      [ "$rules" = least-privilege ] || exit 1
      warn "$label: its variables couldn't be read (errors above), so its terraform.tfvars is left as it is; carry the values over by hand."
      inplace_backend "$dir" "$prefix" "$label"
      return 0
    fi
    rs_vtf=""
    local eo
    for eo in $env_only; do say "  keep  $eo in your environment (TF_VAR_$eo supplies it; not written to a file)"; done
    say "  variables set: $(jq 'length' "$set")"
    mapped=$(mktemp "$tmp/mapped.XXXXXX"); comments=$(mktemp "$tmp/comments.XXXXXX")
    echo '{}' >"$comments"
    local dropped=0
    for n in $(undeclared_keys "$dir" "$aug"); do
      warn "$label: $n isn't a variable in the new release; dropped."
      dropped=1
    done
    map_names "$set" "$mapped" "$dir/variables.tf" "$label"
    if [ -n "$ovtf" ]; then
      # Only the old release's own variables have an old default to keep.
      jq --argjson o "$oldnames" 'with_entries(select(.key as $k | $o | index($k)))' "$set.defaults" >"$set.d" && mv "$set.d" "$set.defaults"
      keep_changed_defaults "$set" "$mapped" "$comments" "$dir/variables.tf" "$dir" "$@"
    fi
    if grep -q -F 'variable "ssh_public_key_id"' "$dir/variables.tf" && [ "$rules" = root ] \
       && [ "$(jq -r --arg envonly "$env_only" '($envonly | split(" ")) as $eo | . as $m | any("ssh_public_key_path", "ssh_public_key_id", "ssh_public_key_keyvault_secret_id"; . as $k | ($m | has($k)) or ($eo | index($k) != null)) | if . then true else false end' "$mapped")" = false ]; then
      warn "$label: no SSH public key is set; the release needs exactly one of ssh_public_key_id, ssh_public_key_keyvault_secret_id, or ssh_public_key_path."
    fi
    probed=$(mktemp "$tmp/probed.XXXXXX")
    cp "$mapped" "$mapped.json"
    if ! probe "$dir/variables.tf" "$dir" "$probed" "$@" "$mapped.json"; then
      warn "$label: this release rejects these values (Terraform's errors above). Fix terraform.tfvars before running plan."
      rc=2
    fi
    gen=$(mktemp "$tmp/inplace-gen.XXXXXX")
    pre=$(pre_upgrade_name "$dir/terraform.tfvars")
    local hdr="# Carried over in place ${from_ref:+from $from_ref }into the release's at $ref on "
    write_tfvars "$mapped" "$dir/variables.tf" "$gen" \
      "$hdr$(date -u +%Y-%m-%d).
# Values equal to a default are left out. The release's file is terraform.tfvars.release; your previous
# one is kept as terraform.tfvars.pre-upgrade-<time>." "$comments"
    # Already carried over: written by this script for the same refs, with the same values. Line
    # endings aside: a CRLF checkout (core.autocrlf, an editor) is the same file.
    local l1 l2
    l1=$(head -1 "$lt" | tr -d '\r'); l2=$(sed -n 2p "$lt" | tr -d '\r')
    if [ "$l1" = "$marker" ] && case "$l2" in "$hdr"*) true ;; *) false ;; esac \
       && cmp -s <(sed '1,/^$/d' "$gen") <(tr -d '\r' <"$lt" | sed '1,/^$/d'); then
      say "  keep  terraform.tfvars: already carried over at $ref, with the same $(jq 'length' "$mapped") values"
      if ! cmp -s "$rt" "$dir/terraform.tfvars.release"; then
        say "  update terraform.tfvars.release to the release's at $ref"
        [ "$dry" = 1 ] || cp "$rt" "$dir/terraform.tfvars.release"
      fi
    else
      say "  writing $(jq 'length' "$mapped") variables to terraform.tfvars ($([ "$lt" = /dev/null ] || printf 'yours kept as %s; ' "$(basename "$pre")")the release's as terraform.tfvars.release)"
      [ "$dropped" = 0 ] || say "  note  the dropped values aren't lost: your previous terraform.tfvars is kept as $(basename "$pre"), and other var files are left as they are"
      if [ "$dry" = 0 ]; then
        if [ "$lt" != /dev/null ]; then cp -p "$lt" "$pre"; chmod 600 "$pre"; fi
        cp "$rt" "$dir/terraform.tfvars.release"
        cp "$gen" "$dir/terraform.tfvars"
        chmod 600 "$dir/terraform.tfvars"
      fi
    fi
  fi
  inplace_backend "$dir" "$prefix" "$label"
  return 0
}

# need_from_ref: without --from-ref, stops when a release changed the default of a variable that neither
# your var files nor your environment set: only the old release tells the value you have now.
need_from_ref() {
  local m prefix dir f keys new names="" prev
  keys=$(mktemp "$tmp/keys.XXXXXX"); env_names >"$keys"
  for f in ${extra_files[@]+"${extra_files[@]}"}; do tfvars_keys "$f"; done >>"$keys"
  # least-privilege reads the wrapper's var files too, so the names add up.
  for m in root least-privilege; do
    prefix=""; [ "$m" = root ] || prefix="tools/$m/"
    dir="$checkout${prefix:+/tools/$m}"
    [ -f "$dir/variables.tf" ] || continue
    while IFS= read -r f; do tfvars_keys "$f"; done < <(var_files "$dir") >>"$keys"
    nothing_to_carry "$dir" "$prefix" && continue
    new=$(var_names "$dir/variables.tf" | jq -R . | jq -s .)
    names="$names$(jq -R . "$keys" | jq -s -r --argjson new "$new" --slurpfile r "$tmp/rules-$m.json" '
      $r[0].renamed as $to | map($to[.] // .) as $set
      | [$r[0].defaults[] | $to[.] // .] | unique[] | select(. as $k | ($new | index($k)) and ($set | index($k) | not)) | " " + .' | tr -d '\r\n')"
  done
  [ -n "$names" ] || return 0
  {
    echo "$me: --in-place needs --from-ref <git ref> here: the release (its tag) this checkout was on before"
    echo "your git update. A release changed the default of variables that you don't set:$names."
    echo "Their old value is kept only when the old release is known, so that the upgrade itself changes nothing."
    # A hint only, never used by itself: HEAD@{1} is wherever HEAD was before its last move.
    prev=$(git -C "$checkout" describe --tags --abbrev=0 'HEAD@{1}' 2>/dev/null || true)
    if [ -n "$prev" ] && [ "$prev" != "$ref" ]; then
      echo "Likely: --from-ref $prev (where the checkout was before its last move); check it."
    else
      echo "'git reflog' in $checkout shows where it was."
    fi
    echo "Nothing was written."
  } >&2
  exit 1
}

inplace_main() {
  local f lp="$checkout/tools/least-privilege" w
  [ "$dry" = 1 ] && say "Dry run: nothing is written."
  say "Checkout: $checkout (in place)"
  inplace_ref
  [ -z "$from_ref" ] || inplace_from_ref
  say "Release: $ref ($(git -C "$checkout" rev-parse --short "$ref^{commit}" 2>/dev/null || echo "$ref"))"
  [ -z "$from_ref" ] || say "From:    $from_ref ($(git -C "$checkout" rev-parse --short "$from_ref^{commit}" 2>/dev/null || echo "$from_ref")), the release before your git update"
  # A git update still in progress: refuse before anything is read or written.
  for f in "$checkout/terraform.tfvars" "$checkout/backend.tf" "$checkout"/*.auto.tfvars "$lp/terraform.tfvars" "$lp/backend.tf" "$lp"/*.auto.tfvars; do
    [ -f "$f" ] || continue
    has_conflict_markers "$f" && die "${f#"$checkout/"} still has git conflict markers (<<<<<<<, =======, >>>>>>>). Finish your git update (resolve the conflict, or check out the file) and rerun; nothing was written."
  done
  for f in ${extra_files[@]+"${extra_files[@]}"}; do
    has_conflict_markers "$f" && die "$f still has git conflict markers; resolve them and rerun; nothing was written."
  done
  for f in "$checkout" "$lp"; do
    for w in terraform.tfvars backend.tf; do
      [ ! -L "$f/$w" ] || die "$f/$w is a link, and this script would write through it. Replace it with a copy and rerun; nothing was written."
    done
  done
  [ -n "$from_ref" ] || need_from_ref
  # least-privilege reads the wrapper's var files first, as they are before this run rewrites them.
  local -a lp_pre=()
  while IFS= read -r f; do
    if [ "$f" = "$checkout/terraform.tfvars" ]; then cp "$f" "$tmp/wrapper-terraform.tfvars"; f="$tmp/wrapper-terraform.tfvars"; fi
    lp_pre+=("$f")
  done < <(var_files "$checkout")
  for f in ${extra_files[@]+"${extra_files[@]}"}; do lp_pre+=("$f"); done

  inplace_root "$checkout" "" "Wrapper" root
  if [ -f "$lp/variables.tf" ]; then
    env_only=" " env_pass=" "
    inplace_root "$lp" tools/least-privilege/ "tools/least-privilege" least-privilege ${lp_pre[@]+"${lp_pre[@]}"}
  fi

  say ""
  if [ "${#warnings[@]}" -gt 0 ]; then
    say "${#warnings[@]} warning(s):"
    for w in "${warnings[@]}"; do say "  - $w"; done
  fi
  say ""
  if [ "$dry" = 1 ]; then
    say "Dry run complete; nothing was written."
  else
    say "Done. Next, in $checkout: terraform init (add -reconfigure if backend.tf changed), then terraform"
    say "plan. Read the plan before applying: a change to vm_type, availability_zones or the image replaces"
    say "nodes even though the plan calls it an in-place update."
    say ""
    say "The *.pre-upgrade-* copies hold your old values, secrets included; they, terraform.tfvars.release"
    say "and backend.tf.release are ignored by git (.gitignore), so they are never committed by accident."
    say "Delete them once you no longer need them."
  fi
  exit "$rc"
}

# --- Main ------------------------------------------------------------------------------------
rc=0
if [ "$inplace" = 1 ]; then stamp=$(date -u +%Y%m%dT%H%M%SZ); inplace_main; fi
[ "$dry" = 1 ] && say "Dry run: nothing is written."
say "Old: $old"
say "New: $new"
[ -f "$old/variables.tf" ] || die "--from: no variables.tf in $old"
rc=0 is_legacy=0
if grep -q -E '^variable[[:space:]]+"q_vm_type"' "$old/variables.tf"; then
  is_legacy=1
  [ "${#extra_files[@]}" = 0 ] || die "--var-file isn't supported for a legacy checkout"
  legacy
else
  [ -z "$core$legacy_state$legacy_storage_state" ] || die "--core-version, --legacy-state and --legacy-storage-state apply only to a legacy azure-terraform-cnq checkout"
  upgrade_root "$old" "$new" "Wrapper" "" root
  lp_old="$old/tools/least-privilege" lp_new="$new/tools/least-privilege"
  if [ -f "$lp_old/variables.tf" ] && [ -f "$lp_new/variables.tf" ]; then
    used=0
    [ -f "$lp_old/terraform.tfstate" ] || [ -d "$lp_old/terraform.tfstate.d" ] || [ -d "$lp_old/.terraform" ] && used=1
    for f in "$lp_old"/*.auto.tfvars "$lp_old"/*.auto.tfvars.json; do [ -f "$f" ] && used=1; done
    # A terraform.tfvars that is any release's untouched example (the new one's included) means unused.
    if [ "$used" = 0 ] && [ -f "$lp_old/terraform.tfvars" ] && ! cmp -s "$lp_old/terraform.tfvars" "$lp_new/terraform.tfvars"; then
      lpsum=$(sha256_lf "$lp_old/terraform.tfvars")
      grep -q -x -F "$lpsum  tools/least-privilege/terraform.tfvars" "$releases"/*.sha256 || used=1
    fi
    if [ "$used" = 1 ]; then
      # Read the way its README runs it: the wrapper's var files first, then its own.
      lp_pre=()
      while IFS= read -r f; do lp_pre+=("$f"); done < <(var_files "$old")
      for f in ${extra_files[@]+"${extra_files[@]}"}; do lp_pre+=("$f"); done
      env_only=" " env_pass=" "
      upgrade_root "$lp_old" "$lp_new" "tools/least-privilege" tools/least-privilege/ least-privilege ${lp_pre[@]+"${lp_pre[@]}"}
    else
      say ""; say "== tools/least-privilege: not used in the old checkout (no state, no changed tfvars); skipped."
    fi
  fi
fi

say ""
if [ "${#warnings[@]}" -gt 0 ]; then
  say "${#warnings[@]} warning(s):"
  for w in "${warnings[@]}"; do say "  - $w"; done
fi
say ""
if [ "$dry" = 1 ]; then
  say "Dry run complete; nothing was written."
elif [ "$is_legacy" = 1 ]; then
  say "Done. The cluster isn't in the new checkout's Terraform state yet: without an import, a plan proposes"
  say "a second cluster. Next, in $new:"
  say "  1. In backend.tf, give the checkout an empty state of its own, never the legacy one."
  say "  2. Set the Nexus API token, which every command below needs: nexus_api_token_or_keyvault_secret_id in"
  say "     terraform.tfvars, or QUMULO_NEXUS_API_TOKEN in the environment."
  say "  3. terraform init"
  say "     If you deploy with tools/least-privilege, apply it now (see \"Using identities you already have\" in its"
  say "     README). The nodes' identity can't change after the import, nor provisioner_identity_id once it is set."
  say "  4. terraform import qumulo_filesystem_azure.cluster \"$import_id\""
  say "  5. Check the cluster's capacity limit (qq capacity_clamp_get, or GET /v1/capacity/clamp) and set"
  say "     soft_capacity_limit_tb to it, in TB (decimal; the cluster may report slightly less than the round"
  say "     number). The first apply records your value without comparing it, and the wrapper can never lower it"
  say "     later. To raise the limit, change the value in a separate apply after this one."
  say "  6. terraform plan"
  say "     A normal first plan updates the cluster in place, destroys nothing, and may add terraform_data"
  say "     resources for the hook watch. Many settings go from unset to a value. IP addresses show as \"known"
  say "     after apply\", which by itself does not mean that they change."
  say "     Stop if it destroys anything, or creates or replaces the cluster. Stop too if it changes vm_type,"
  say "     node_count, availability_zones or the image: that rebuilds or removes nodes, even though the plan"
  say "     calls it an in-place update."
  say "  7. terraform apply"
  say ""
  say "Import turns on local authentication (access keys) in the cluster's App Configuration store if it was off."
  say "The first apply registers the cluster with Nexus if it isn't registered yet, and can start a provisioner VM."
  say "If it does, it first deletes the legacy module's provisioner VM with its disk and network interface, and it"
  say "creates a Log Analytics workspace, a data collection endpoint, and a data collection rule for the provisioner's"
  say "log. The plan shows neither, and still says 0 to destroy."
  say "The cluster can pause for several seconds near the end of the first apply (about 10 in one test)."
  say "Never run terraform destroy in the legacy checkout afterwards: its state still lists this cluster's resources,"
  say "so it would delete them, Key Vault included. Once a plan in the new checkout shows no changes, move the legacy"
  say "state, and that of persistent-storage/, to an archive outside the legacy checkout."
else
  say "Done. Next, in $new: terraform init, then terraform plan. Read the plan before applying: a"
  say "change to vm_type, availability_zones or the image replaces nodes even though the plan calls it"
  say "an in-place update."
fi
exit "$rc"
