#!/usr/bin/env bash
# --in-place: a git clone of the wrapper that the user already moved to the new release with git.
# The fixtures are throwaway git repositories under $WORK: "remote" holds the release (v9.0.0) and a
# later one (v9.1.0, a changed example terraform.tfvars); each case clones it and edits the clone.
SUITE=tests-inplace; . "$(dirname "$0")/lib.sh"
# Git sees only this suite's own configuration (no user hooks, signing or aliases).
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$WORK/gitconfig" GIT_TERMINAL_PROMPT=0
# $WORK may sit inside a git work tree (the default, tests/work in this repository): git must not
# look above it, or a plain directory under it counts as a work tree.
GIT_CEILING_DIRECTORIES=$(native "$WORK"); export GIT_CEILING_DIRECTORIES
git config --global user.name upgrade-tests; git config --global user.email upgrade-tests@example.invalid
git config --global init.defaultBranch main; git config --global advice.detachedHead false
F=$WORK/old                       # the --from fixture: its tfvars use v1.4.3 names
TOKEN=ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQR

fresh_new remote
( cd remote && git init -q && git add -A && git commit -q -m "release 9.0.0" && git tag v9.0.0 \
  && printf '\n# example changed in 9.1.0\n' >>terraform.tfvars && git commit -q -am "release 9.1.0" && git tag v9.1.0 ) \
  || { echo "FAIL could not build the fixture repository"; exit 1; }
REL0=$(git -C remote show v9.0.0:terraform.tfvars) REL1=$(git -C remote show v9.1.0:terraform.tfvars)

# clone <dir>: a clone of the remote at v9.1.0, with the files the user's values point to.
clone() { rm -rf "$1"; git clone -q remote "$1" && cp -r "$F/keys" "$1/" && cp "$F/hooks/my-pre.sh" "$1/hooks/"; }
# edit_tfvars <dir>: the user's own values (old names included) plus one equal to the new default.
edit_tfvars() { cp "$F/terraform.tfvars" "$1/terraform.tfvars"; echo 'floating_ip_count = 3' >>"$1/terraform.tfvars"; }
# edit_backend <dir>: the release's azurerm block with the user's values, one attribute only the user sets.
edit_backend() {
  sed -i -e 's/"mytfstatestorage"/"realstore"/' -e 's/"my-tfstate-rg"/"state-rg"/' \
    -e 's#^\( *key *= *\).*#\1"prod/cnq.tfstate" \# my key#' -e '/^ *environment *=/d' \
    -e 's/^\( *\)backend "azurerm" {/&\n\1  subscription_id = "99999999-8888-7777-6666-555555555555"/' "$1/backend.tf"
}
# gitsnap <dir>: HEAD, the branch, the index, the stashes and the local branches.
gitsnap() {
  { git -C "$1" rev-parse HEAD; git -C "$1" symbolic-ref -q HEAD; cksum <"$1/.git/index"
    git -C "$1" stash list; git -C "$1" for-each-ref refs/heads; } 2>&1
}
pre_files() { find "$1" -maxdepth 1 -name "$2.pre-upgrade-*" | wc -l | tr -d ' '; }

# 1. Edited tfvars and backend carried in place; renames; a default dropped; git untouched.
clone c1; echo '# stashed' >>c1/README.md; git -C c1 stash push -q -m keep-me
edit_tfvars c1; edit_backend c1
cp c1/terraform.tfvars c1-tfvars.orig; cp c1/backend.tf c1-backend.orig
g0=$(gitsnap c1)
UI c1 --in-place --from-ref v9.0.0 >o1 2>&1; rc=$?
T1=c1/terraform.tfvars
[ $rc = 0 ] && head -1 $T1 | grep -q -F 'Written by' && grep -q -F 'at v9.1.0' $T1 && ok "edited tfvars carried in place (rc=0, header names the release tag)" || bad "carried rc=$rc"
[ "$(cat c1/terraform.tfvars.release)" = "$REL1" ] && ok ".release is the release's file at the tag" || bad ".release"
[ "$(pre_files c1 terraform.tfvars)" = 1 ] && cmp -s c1-tfvars.orig c1/terraform.tfvars.pre-upgrade-* && ok "previous tfvars kept as .pre-upgrade-<time>" || bad ".pre-upgrade tfvars"
private $T1 && private c1/terraform.tfvars.pre-upgrade-* && ok "tfvars and its saved copy 0600" || bad "mode"
grep -q -F "nexus_api_token_or_keyvault_secret_id = \"$TOKEN\"" <(sed 's/  */ /g' $T1) && grep -q -F 'rename nexus_api_token' o1 && ok "nexus_api_token renamed" || bad "rename"
! grep -q -E '^(nexus_api_token|nexus_registration_key|provisioner_custom_image_id) ' $T1 && grep -q -F 'nexus_registration_key is gone' o1 && grep -q -F 'provisioner_custom_image_id is gone' o1 && ok "removed variables dropped and reported" || bad "removed"
! grep -q -F floating_ip_count $T1 && grep -q 'vm_type *= "Standard_L16s_v3"' $T1 && grep -q 'node_count *= 3' $T1 && ok "value equal to the new default dropped, others kept" || bad "default drop"
grep -q -F "from v9.0.0 into the release's at v9.1.0 on" $T1 && grep -q -F 'From:    v9.0.0' o1 && ! grep -q -F "aren't checked" o1 && ok "header and summary name both releases; no changed-default caveat" || bad "from-ref header"
B=c1/backend.tf
grep -q 'storage_account_name *= "realstore"' $B && grep -q 'resource_group_name *= "state-rg"' $B && grep -q 'key *= "prod/cnq.tfstate"$' $B \
  && grep -q 'subscription_id *= "99999999' $B && grep -q -F 'environment          = "public" # "usgovernment" for Azure Government' $B \
  && grep -q -F '# Azure Blob Storage Backend (Default)' $B && ok "backend.tf: user's azurerm values in the release's file, its comments and extra attribute kept" || bad "backend merge"
grep -q -F 'sets environment, which yours didn' o1 && ok "release-only backend attribute reported" || bad "backend release-only warn"
[ "$(pre_files c1 backend.tf)" = 1 ] && cmp -s c1-backend.orig c1/backend.tf.pre-upgrade-* && ok "previous backend.tf kept" || bad ".pre-upgrade backend"
[ "$g0" = "$(gitsnap c1)" ] && git -C c1 stash list | grep -q -F keep-me && ok "git HEAD, branch, index, stash list unchanged" || bad "git changed"
[ -f c1/keys/id.pub ] && [ -f c1/hooks/my-pre.sh ] && [ ! -e c1/terraform.tfstate ] && ok "other files untouched" || bad "other files"

# 2. Rerun: no --force needed, nothing rewritten.
UI c1 --in-place --from-ref v9.0.0 >o2 2>&1; rc=$?
[ $rc = 0 ] && [ "$(pre_files c1 terraform.tfvars)" = 1 ] && [ "$(pre_files c1 backend.tf)" = 1 ] && grep -q -F 'already carried over' o2 && ok "rerun: rc=0, nothing rewritten" || bad "rerun rc=$rc"

# 3. Conflict markers refused, nothing written (tfvars, then backend.tf).
clone c3; edit_tfvars c3; printf '<<<<<<< HEAD\nnode_count = 4\n=======\nnode_count = 5\n>>>>>>> v9.1.0\n' >>c3/terraform.tfvars
cp c3/terraform.tfvars c3.orig; g3=$(gitsnap c3)
UI c3 --in-place --from-ref v9.0.0 >o3 2>&1; rc=$?
[ $rc = 1 ] && grep -q -F 'terraform.tfvars still has git conflict markers' o3 && cmp -s c3.orig c3/terraform.tfvars \
  && [ ! -e c3/terraform.tfvars.release ] && [ "$(pre_files c3 terraform.tfvars)" = 0 ] && [ "$g3" = "$(gitsnap c3)" ] && ok "tfvars conflict markers refused, nothing written" || bad "conflict tfvars rc=$rc"
clone c3b; edit_tfvars c3b; printf '<<<<<<< ours\n# x\n=======\n# y\n>>>>>>> theirs\n' >>c3b/backend.tf
UI c3b --in-place --from-ref v9.0.0 >o3b 2>&1; rc=$?
[ $rc = 1 ] && grep -q -F 'backend.tf still has git conflict markers' o3b && [ ! -e c3b/terraform.tfvars.release ] && [ "$(pre_files c3b backend.tf)" = 0 ] && ok "backend.tf conflict markers refused, nothing written" || bad "conflict backend rc=$rc"

# 4. tfvars identical to the release's: nothing to carry; an untouched backend is unconfigured.
clone c4; g4=$(gitsnap c4)
UI c4 --in-place --from-ref v9.0.0 >o4 2>&1; rc=$?
[ $rc = 0 ] && grep -q -F 'nothing to carry' o4 && [ "$(cat c4/terraform.tfvars)" = "$REL1" ] && [ ! -e c4/terraform.tfvars.release ] && [ "$(pre_files c4 terraform.tfvars)" = 0 ] && [ "$g4" = "$(gitsnap c4)" ] && ok "identical tfvars: no-op" || bad "identical rc=$rc"
grep -q -F "placeholder values; it isn't configured" o4 && [ "$(pre_files c4 backend.tf)" = 0 ] && ok "placeholder backend warned, not rewritten" || bad "placeholder warn"

# 5. Release tag missing locally: fetched from the remote. Without a remote: refused.
clone c5; git -C c5 tag -d v9.0.0 v9.1.0 >/dev/null
UI c5 --in-place --from-ref v9.0.0 >o5 2>&1; rc=$?
[ $rc = 0 ] && grep -q -F 'fetching tags' o5 && grep -q -F 'Release: v9.1.0' o5 && git -C c5 rev-parse -q --verify refs/tags/v9.1.0 >/dev/null && ok "missing tag fetched from the remote" || bad "fetch rc=$rc"
clone c5b; git -C c5b tag -d v9.0.0 v9.1.0 >/dev/null; git -C c5b remote remove origin
UI c5b --in-place --from-ref v9.0.0 >o5b 2>&1; rc=$?
[ $rc = 1 ] && grep -q -F -- "$(flag ref)" o5b && ok "no tag and no remote: refused, asks for $(flag ref)" || bad "no tag rc=$rc"

# 6. --ref override, with tools/least-privilege carried the same way.
clone c6; edit_tfvars c6; L=c6/tools/least-privilege
sed -i 's/^\(deployer_principal_id *= *\).*/\1"99999999-8888-7777-6666-555555555555"/' $L/terraform.tfvars
cp $L/terraform.tfvars c6-lp.orig; g6=$(gitsnap c6)
UI c6 --in-place --ref v9.0.0 --from-ref v9.0.0 >o6 2>&1; rc=$?
[ $rc = 0 ] && grep -q -F 'at v9.0.0' c6/terraform.tfvars && [ "$(cat c6/terraform.tfvars.release)" = "$REL0" ] && ok "--ref: the named release's files used" || bad "--ref rc=$rc"
head -1 $L/terraform.tfvars | grep -q -F 'Written by' && grep -q '99999999' $L/terraform.tfvars && [ "$(grep -c -E '^[a-z_]+ *=' $L/terraform.tfvars)" = 1 ] \
  && [ -f $L/terraform.tfvars.release ] && cmp -s c6-lp.orig $L/terraform.tfvars.pre-upgrade-* && ok "least-privilege tfvars carried (only its own change)" || bad "least-privilege"
[ "$g6" = "$(gitsnap c6)" ] && ok "git unchanged after --ref" || bad "git changed (--ref)"

# 7. Backends the merge doesn't handle: left alone, with a warning.
clone c7; printf 'terraform {\n  cloud {\n    organization = "x"\n    workspaces { name = "w" }\n  }\n}\n' >c7/backend.tf; cp c7/backend.tf c7.orig
UI c7 --in-place --from-ref v9.0.0 >o7 2>&1; rc=$?
[ $rc = 0 ] && cmp -s c7.orig c7/backend.tf && [ "$(pre_files c7 backend.tf)" = 0 ] && grep -q -F 'cloud block' o7 && grep -q -F 'left as it is' o7 && ok "cloud block: left alone, warned" || bad "cloud rc=$rc"
clone c7b; sed -i 's/^\( *\)use_azuread_auth .*/\1use_azuread_auth = true\n\1snapshot = [\n\1  "a",\n\1]/' c7b/backend.tf; cp c7b/backend.tf c7b.orig
UI c7b --in-place --from-ref v9.0.0 >o7b 2>&1; rc=$?
[ $rc = 0 ] && cmp -s c7b.orig c7b/backend.tf && [ "$(pre_files c7b backend.tf)" = 0 ] && grep -q -F "doesn't merge" o7b && ok "multi-line backend value: left alone, warned" || bad "multi-line rc=$rc"
clone c7c; sed -i 's/^terraform {/# &/; s/^  backend /# &/; s/^    \([a-z]\)/#     \1/; s/^  }/# &/; s/^}/# }/' c7c/backend.tf; cp c7c/backend.tf c7c.orig
UI c7c --in-place --from-ref v9.0.0 >o7c 2>&1; rc=$?
[ $rc = 0 ] && cmp -s c7c.orig c7c/backend.tf && grep -q -F 'no backend block (local state)' o7c && ok "commented-out backend (local state): left alone, warned" || bad "local rc=$rc"

# 8. --dry-run writes nothing; run here by another checkout's script, naming this checkout.
clone c8; edit_tfvars c8; edit_backend c8; cp c8/terraform.tfvars c8-t.orig; cp c8/backend.tf c8-b.orig; g8=$(gitsnap c8)
UI c1 --in-place "$(native "$WORK/c8")" --dry-run --from-ref v9.0.0 >o8 2>&1; rc=$?
[ $rc = 0 ] && grep -q -F 'Dry run complete' o8 && grep -q -F 'writing 14 variables' o8 && cmp -s c8-t.orig c8/terraform.tfvars && cmp -s c8-b.orig c8/backend.tf \
  && [ ! -e c8/terraform.tfvars.release ] && [ "$(pre_files c8 terraform.tfvars)" = 0 ] && [ "$(pre_files c8 backend.tf)" = 0 ] && [ "$g8" = "$(gitsnap c8)" ] && ok "--dry-run on a named checkout writes nothing" || bad "dry run rc=$rc"
[ "$(pre_files c1 terraform.tfvars)" = 1 ] && ok "dry run left the script's own checkout alone" || bad "dry run touched c1"

# 9. Usage refusals.
UI c4 --in-place --from c1 --from-ref v9.0.0 >o9 2>&1; [ $? = 1 ] && ok "--in-place with $(flag from) refused" || bad "--from refused"
mkdir -p notgit; UI c4 --in-place "$(native "$WORK/notgit")" --from-ref v9.0.0 >o9b 2>&1; [ $? = 1 ] && grep -q -F 'not a git work tree' o9b && ok "not a git work tree refused" || bad "not git"

# 10. backend.tf with more than the backend block's settings: left alone, warned with what was found.
clone c10; edit_tfvars c10; edit_backend c10
sed -i 's/^terraform {/&\n  required_version = ">= 1.9"/' c10/backend.tf; printf '\nlocals {\n  team = "x"\n}\n' >>c10/backend.tf; cp c10/backend.tf c10.orig
UI c10 --in-place --from-ref v9.0.0 >o10 2>&1; rc=$?
[ $rc = 0 ] && cmp -s c10.orig c10/backend.tf && [ "$(pre_files c10 backend.tf)" = 0 ] && grep -q -F 'outside the backend block' o10 \
  && grep -q -F 'required_version = ">= 1.9"' o10 && grep -q -F 'locals {' o10 && ok "backend.tf with other content: left alone, warned naming it" || bad "backend other content rc=$rc"
clone c10b; edit_tfvars c10b; edit_backend c10b
sed -i -e 's/^terraform {/terraform  {   # mine/' -e '1i # my own comment' -e 's/$/\r/' c10b/backend.tf; printf '\n\n' >>c10b/backend.tf
UI c10b --in-place --from-ref v9.0.0 >o10b 2>&1; rc=$?
[ $rc = 0 ] && [ "$(pre_files c10b backend.tf)" = 1 ] && grep -q 'storage_account_name *= "realstore"' c10b/backend.tf && ! grep -q -F 'outside the backend block' o10b \
  && ok "backend.tf differing only in comments, blank lines, spacing and CRLF: merged" || bad "backend cosmetic rc=$rc"

# 11. Values for variables the release doesn't declare: each reported, from every var file Terraform loads.
clone c11; edit_tfvars c11; echo 'not_a_var = "x"' >>c11/terraform.tfvars
printf 'tags = {\n  nested_key = "v"\n}\nother_typo = 1\n' >c11/extra.auto.tfvars; printf '{"json_typo": 1, "node_count": 3}\n' >c11/x.auto.tfvars.json
UI c11 --in-place --from-ref v9.0.0 >o11 2>&1; rc=$?
[ $rc = 0 ] && grep -q -F "not_a_var isn't a variable in the new release; dropped." o11 && grep -q -F "other_typo isn't a variable in the new release; dropped." o11 \
  && grep -q -F "json_typo isn't a variable in the new release; dropped." o11 && [ "$(grep -c -F "isn't a variable in the new release" o11)" = 6 ] \
  && ! grep -q -F nested_key o11 && ! grep -q -E '(nexus_api_token|nexus_registration_key|provisioner_custom_image_id|node_count) isn.t a variable' o11 \
  && ok "undeclared variables reported (HCL depth 0 and JSON keys; nested and renamed ones not)" || bad "undeclared rc=$rc"
[ "$(grep -c -F "the dropped values aren't lost" o11)" = 1 ] && grep -q -F 'kept as terraform.tfvars.pre-upgrade-' o11 && ! grep -q -F not_a_var c11/terraform.tfvars \
  && grep -q -F not_a_var c11/terraform.tfvars.pre-upgrade-* && ok "says once that the previous file keeps them" || bad "undeclared note"

# 12. Rerun after the checkout moves to a later release: rewritten for the new ref, .release refreshed.
clone c12; git -C c12 checkout -q v9.0.0; edit_tfvars c12
UI c12 --in-place --from-ref v9.0.0 >o12 2>&1; rc=$?
[ $rc = 0 ] && grep -q -F 'at v9.0.0' c12/terraform.tfvars && [ "$(cat c12/terraform.tfvars.release)" = "$REL0" ] && ok "carried at v9.0.0" || bad "c12 first rc=$rc"
cp c12/terraform.tfvars c12-mine; git -C c12 checkout -q -f main; cp c12-mine c12/terraform.tfvars
UI c12 --in-place --from-ref v9.0.0 >o12b 2>&1; rc=$?
[ $rc = 0 ] && ! grep -q -F 'already carried over' o12b && grep -q -F 'at v9.1.0' c12/terraform.tfvars && [ "$(cat c12/terraform.tfvars.release)" = "$REL1" ] \
  && [ "$(pre_files c12 terraform.tfvars)" = 2 ] && ok "rerun at a later release: header and .release follow the new ref" || bad "later release rc=$rc"
echo '# stale' >>c12/terraform.tfvars.release
UI c12 --in-place --from-ref v9.0.0 >o12c 2>&1; rc=$?
[ $rc = 0 ] && grep -q -F 'already carried over' o12c && [ "$(cat c12/terraform.tfvars.release)" = "$REL1" ] && [ "$(pre_files c12 terraform.tfvars)" = 2 ] \
  && ok "already carried over: a stale .release refreshed, nothing else written" || bad "stale .release rc=$rc"

# 13. A CRLF terraform.tfvars this script wrote is recognised on a rerun.
clone c13; edit_tfvars c13; UI c13 --in-place --from-ref v9.0.0 >o13 2>&1
sed -i 's/$/\r/' c13/terraform.tfvars; cp c13/terraform.tfvars c13-crlf
UI c13 --in-place --from-ref v9.0.0 >o13b 2>&1; rc=$?
[ $rc = 0 ] && grep -q -F 'already carried over' o13b && cmp -s c13-crlf c13/terraform.tfvars && [ "$(pre_files c13 terraform.tfvars)" = 1 ] \
  && ok "CRLF rerun: already carried over, not rewritten" || bad "CRLF rerun rc=$rc"

# 14. The latest local tag is an older release (the new tag not fetched): tags fetched; refused
#     without a remote; with --ref only a warning. v9.2.0, on a branch, changes variables.tf.
( cd remote && git checkout -q -b next && printf '\nvariable "added_in_920" {\n  type    = string\n  default = "x"\n}\n' >>variables.tf \
  && git commit -q -am "release 9.2.0" && git tag v9.2.0 && git checkout -q main ) || bad "could not add v9.2.0 to the fixture"
clone_next() { rm -rf "$1"; git clone -q -b next remote "$1" && cp -r "$F/keys" "$1/" && cp "$F/hooks/my-pre.sh" "$1/hooks/"; }
clone_next c14; git -C c14 tag -d v9.2.0 >/dev/null
UI c14 --in-place --from-ref v9.1.0 >o14 2>&1; rc=$?
[ $rc = 0 ] && grep -q -F 'fetching tags' o14 && grep -q -F 'Release: v9.2.0' o14 && ok "older local tag: tags fetched, the release's tag used" || bad "older tag fetch rc=$rc"
clone_next c14b; git -C c14b tag -d v9.2.0 >/dev/null; git -C c14b remote remove origin
UI c14b --in-place --from-ref v9.1.0 >o14b 2>&1; rc=$?
[ $rc = 1 ] && grep -q -F "aren't the ones at v9.1.0" o14b && grep -q -F -- "$(flag ref)" o14b && ok "older local tag, no remote: refused naming v9.1.0, asks for $(flag ref)" || bad "older tag refusal rc=$rc"
clone_next c14c
UI c14c --in-place --ref v9.1.0 --from-ref v9.1.0 >o14c 2>&1; rc=$?
[ $rc = 0 ] && grep -q -F ".tf files in" o14c && grep -q -F "aren't the ones at v9.1.0" o14c && grep -q -F 'Release: v9.1.0' o14c && ok "$(flag ref) naming another release: warned, not refused" || bad "--ref mismatch rc=$rc"

# 14d. A newer release that changes main.tf but no variable: its tag not fetched locally, an older tag
#      behind HEAD; the .tf files still tell, tags are fetched and the release's tag is used.
( cd remote && git checkout -q -b next3 main && printf '\n# changed in 9.3.0\n' >>main.tf \
  && git commit -q -am "release 9.3.0" && git tag v9.3.0 && git checkout -q main ) || bad "could not add v9.3.0 to the fixture"
rm -rf c14d; git clone -q -b next3 remote c14d && cp -r "$F/keys" c14d/ && cp "$F/hooks/my-pre.sh" c14d/hooks/
git -C c14d tag -d v9.3.0 >/dev/null
UI c14d --in-place --from-ref v9.1.0 >o14d 2>&1; rc=$?
[ $rc = 0 ] && grep -q -F 'fetching tags' o14d && grep -q -F 'Release: v9.3.0' o14d && ok "newer release changing only main.tf: tags fetched, v9.3.0 used" || bad "main.tf-only release rc=$rc"

# 16. v9.4.0 changes two defaults: floating_ip_count 3 -> 4 and provider_timeout_minutes 30 -> 45.
( cd remote && git checkout -q -b next4 main \
  && sed -i '/^variable "floating_ip_count"/,/^}/ s/^\( *default *= *\)3$/\14/' variables.tf \
  && sed -i '/^variable "provider_timeout_minutes"/,/^}/ s/^\( *default *= *\)30$/\145/' variables.tf \
  && [ "$(git diff --numstat | cut -f1)" = 2 ] \
  && jq '.wrapper += [{version: "v9.4.0", root: {changed: {floating_ip_count: {default: "4"}, provider_timeout_minutes: {default: "45"}}}}]' tools/upgrade/variable-changes.json >vc.tmp \
  && mv vc.tmp tools/upgrade/variable-changes.json && git commit -q -am "release 9.4.0" && git tag v9.4.0 && git checkout -q main ) \
  || bad "could not add v9.4.0 to the fixture"
clone_at() { rm -rf "$1"; git clone -q -b "$2" remote "$1" && cp -r "$F/keys" "$1/" && cp "$F/hooks/my-pre.sh" "$1/hooks/"; }
# from_mode <name> <tfvars> <old tag> <new tag>: --from on the same inputs, as unpacked archives; prints the body written.
from_mode() {
  rm -rf "$1-old" "$1-new"; mkdir "$1-old" "$1-new"
  git -C remote archive "$3" | tar -x -C "$1-old"; git -C remote archive "$4" | tar -x -C "$1-new"
  cp -r "$F/keys" "$1-old/"; cp "$F/hooks/my-pre.sh" "$1-old/hooks/"; cp "$2" "$1-old/terraform.tfvars"
  U "$1-new" --from "$(native "$WORK/$1-old")" >"$1-from.out" 2>&1 || echo "--from failed: $(cat "$1-from.out")" >&2
  body "$1-new/terraform.tfvars"
}
body() { tr -d '\r' <"$1" | sed '1,/^$/d'; }
# 16a. A default the user never set changed: the old one written, with --from's comment. The
#      compared files leave out the v1.4.3 names: the fixture's releases don't declare them, so
#      --from drops them unreported where --in-place still renames them.
new_names() { sed -i -E '/^(nexus_api_token|nexus_registration_key|provisioner_custom_image_id) /d' "$1"; echo "nexus_api_token_or_keyvault_secret_id = \"$TOKEN\"" >>"$1"; }
clone_at c16 next4; edit_tfvars c16; new_names c16/terraform.tfvars; cp c16/terraform.tfvars c16-tfvars.orig
UI c16 --in-place --from-ref v9.1.0 >o16 2>&1; rc=$?
T16=c16/terraform.tfvars
[ $rc = 0 ] && grep -q -x 'provider_timeout_minutes *= 30' $T16 \
  && grep -q -F '# The default changed from 30 to 45 in this release; the old value is kept so nothing changes. Delete this line to take the new default.' $T16 \
  && grep -q -F 'keep  provider_timeout_minutes at the old default (the default changed)' o16 && ok "unset variable whose default changed: old default kept, commented" || bad "changed default rc=$rc"
grep -q -x 'floating_ip_count *= 3' $T16 && grep -q -F '# The default changed from 3 to 4 in this release' $T16 \
  && grep -q -F 'keep  floating_ip_count at the old default' o16 && ok "value equal to the old default (not the new one): old value kept, commented" || bad "old-default value"
grep -q -F "from v9.1.0 into the release's at v9.4.0 on" $T16 && ok "header names both releases" || bad "header c16"
[ "$(body $T16)" = "$(from_mode c16f c16-tfvars.orig v9.1.0 v9.4.0)" ] && ok "same terraform.tfvars body as --from on the same inputs" || bad "c16 differs from --from"
UI c16 --in-place --from-ref v9.1.0 >o16b 2>&1; rc=$?
[ $rc = 0 ] && grep -q -F 'already carried over' o16b && [ "$(pre_files c16 terraform.tfvars)" = 1 ] && ok "rerun with the comments: already carried over" || bad "c16 rerun rc=$rc"
UI c16 --in-place --from-ref v9.0.0 >o16c 2>&1; rc=$?
[ $rc = 0 ] && ! grep -q -F 'already carried over' o16c && grep -q -F "from v9.0.0 into" $T16 && [ "$(pre_files c16 terraform.tfvars)" = 2 ] && ok "rerun naming another $(flag from-ref): rewritten" || bad "c16 other from-ref rc=$rc"
# 16b. Values equal to the new default but not the old (kept), and to both (left out): as --from does.
clone_at c16b next4; edit_tfvars c16b; new_names c16b/terraform.tfvars; printf 'provider_timeout_minutes = 45\nprovider_delete_timeout_minutes = null\n' >>c16b/terraform.tfvars; cp c16b/terraform.tfvars c16b-tfvars.orig
UI c16b --in-place --from-ref v9.1.0 >o16d 2>&1; rc=$?
T16=c16b/terraform.tfvars
[ $rc = 0 ] && grep -q -x 'provider_timeout_minutes *= 45' $T16 && ! grep -q -F 'from 30 to 45' $T16 && ! grep -q -F provider_delete_timeout_minutes $T16 \
  && [ "$(body $T16)" = "$(from_mode c16bf c16b-tfvars.orig v9.1.0 v9.4.0)" ] && ok "same terraform.tfvars body as --from (new-default value kept, unchanged default left out)" || bad "c16b differs from --from rc=$rc"

# 17. Without --from-ref: the same result when no default changed.
clone c17n; edit_tfvars c17n; cp -r c17n c17m
UI c17n --in-place >o17n 2>&1; rc=$?; UI c17m --in-place --from-ref v9.0.0 >o17m 2>&1
[ $rc = 0 ] && [ "$(body c17n/terraform.tfvars)" = "$(body c17m/terraform.tfvars)" ] && grep -q -F "in place into the release's at v9.1.0 on" c17n/terraform.tfvars && ! grep -q -F 'From: ' o17n \
  && ok "no $(flag from-ref), no default changed: same terraform.tfvars body as with it" || bad "no from-ref rc=$rc"
#     Refused, with a hint when HEAD@{1} is another tag, when a default changed that no var file sets.
clone_at c17 next4; git -C c17 checkout -q v9.0.0; git -C c17 checkout -q next4; edit_tfvars c17; cp c17/terraform.tfvars c17.orig; g17=$(gitsnap c17)
UI c17 --in-place >o17 2>&1; rc=$?
[ $rc = 1 ] && grep -q -F -- "needs $(flag from-ref)" o17 && grep -q -F "that you don't set: provider_timeout_minutes." o17 \
  && grep -q -F -- "Likely: $(flag from-ref) v9.0.0 (where the checkout was before its last move); check it." o17 \
  && cmp -s c17.orig c17/terraform.tfvars && [ ! -e c17/terraform.tfvars.release ] && [ "$g17" = "$(gitsnap c17)" ] && ok "unset variable whose default changed, no $(flag from-ref): refused, HEAD@{1}'s tag offered as likely" || bad "missing from-ref rc=$rc"
clone_at c17b next4; edit_tfvars c17b; UI c17b --in-place >o17b 2>&1; rc=$?
[ $rc = 1 ] && grep -q -F -- "needs $(flag from-ref)" o17b && ! grep -q -F 'Likely' o17b && ok "the same, no earlier tag: refused, no guess" || bad "missing from-ref no hint rc=$rc"
echo 'provider_timeout_minutes = 30' >c17b/mine.auto.tfvars; UI c17b --in-place >o17e 2>&1; rc=$?
[ $rc = 0 ] && ! grep -q -F -- "needs $(flag from-ref)" o17e && ok "the same, once a var file sets it: accepted" || bad "changed default that is set rc=$rc"
clone_at c17f next4; UI c17f --in-place >o17f 2>&1; rc=$?
[ $rc = 0 ] && ok "the release's own terraform.tfvars, no $(flag from-ref): accepted" || bad "untouched clone rc=$rc"
#     Refused: an unknown ref, and --from-ref without --in-place.
UI c17 --in-place --from-ref v8.8.8 >o17c 2>&1; rc=$?
[ $rc = 1 ] && grep -q -F -- "$(flag from-ref) v8.8.8 has no variables.tf" o17c && grep -q -F 'fetching tags' o17c && cmp -s c17.orig c17/terraform.tfvars && [ ! -e c17/terraform.tfvars.release ] \
  && ok "unknown $(flag from-ref): tags fetched once, refused, nothing written" || bad "unknown from-ref rc=$rc"
UI c4 --from-ref v9.0.0 >o17d 2>&1; rc=$?
[ $rc = 1 ] && grep -q -F -- "$(flag from-ref) applies only to $(flag in-place)" o17d && ok "$(flag from-ref) without $(flag in-place): refused" || bad "from-ref without in-place rc=$rc"

# 18. Settings only in other var files, with terraform.tfvars the release's own or missing.
clone_at c18 next4; cp "$F/terraform.tfvars" c18/prod.auto.tfvars; sed -i '/^provider_timeout_minutes/d' c18/terraform.tfvars; git -C c18 commit -q -am "no timeout" ; git -C c18 tag v9.5.0
UI c18 --in-place >o18 2>&1; rc=$?
[ $rc = 1 ] && grep -q -F "A release changed the default of variables that you don't set: provider_timeout_minutes." o18 && ok "settings in prod.auto.tfvars: a changed default is noticed" || bad "auto.tfvars, changed default rc=$rc"
UI c18 --in-place --from-ref v9.0.0 >o18b 2>&1; rc=$?
[ $rc = 0 ] && grep -q -x 'provider_timeout_minutes *= 30' c18/terraform.tfvars && grep -q '^nexus_api_token_or_keyvault_secret_id' c18/terraform.tfvars && ok "settings in prod.auto.tfvars: carried" || bad "auto.tfvars carried rc=$rc"
clone c18c; mv c18c/terraform.tfvars c18c.rel; cp "$F/terraform.tfvars" c18c/prod.tfvars
UI c18c --in-place --var-file "$(native "$WORK/c18c/prod.tfvars")" >o18c 2>&1; rc=$?
[ $rc = 0 ] && grep -q '^nexus_api_token_or_keyvault_secret_id' c18c/terraform.tfvars && cmp -s c18c.rel c18c/terraform.tfvars.release && [ "$(pre_files c18c terraform.tfvars)" = 0 ] && ok "settings only in a $(flag var-file) file, no terraform.tfvars: carried" || bad "var-file only rc=$rc"
clone c18d; echo 'deployer_principal_id = "99999999-8888-7777-6666-555555555555"' >c18d/tools/least-privilege/me.auto.tfvars; UI c18d --in-place >o18d 2>&1; rc=$?
[ $rc = 0 ] && grep -q '99999999' c18d/tools/least-privilege/terraform.tfvars && ok "least-privilege settings in an auto.tfvars: carried" || bad "least-privilege auto.tfvars rc=$rc"
clone_at c18e next4; edit_tfvars c18e; TF_VAR_provider_timeout_minutes=90 UI c18e --in-place >o18e 2>&1; rc=$?
[ $rc = 0 ] && ok "changed default that a TF_VAR_ sets, no $(flag from-ref): accepted" || bad "TF_VAR and changed default rc=$rc"

# 19. A linked terraform.tfvars or backend.tf is refused: writing would change the file it points to.
for x in terraform.tfvars backend.tf tools/least-privilege/terraform.tfvars; do
  clone c19; edit_tfvars c19; cp "c19/$x" c19.target; rm "c19/$x"; ln -s "$WORK/c19.target" "c19/$x"; cp c19.target c19.orig
  [ -L "c19/$x" ] || { echo "SKIP linked $x: no symbolic links here"; continue; }
  UI c19 --in-place >o19 2>&1; rc=$?
  [ $rc = 1 ] && grep -q -F "$x is a link" o19 && cmp -s c19.orig c19.target && [ -L "c19/$x" ] && ok "linked $x: refused" || bad "linked $x rc=$rc"
done

# 15. The repository's .gitignore keeps the copies out of commits; .gitattributes keeps *.sh LF.
grep -q -F 'ignored by git' o1 && grep -q -F 'secrets included' o1 && ok "summary says the copies are ignored by git and hold old values" || bad "summary gitignore note"
rm -rf gi; mkdir gi; git -C gi init -q; cp "$Q/.gitignore" "$Q/.gitattributes" gi/
ign=0; for x in terraform.tfvars.pre-upgrade-20260101T000000Z backend.tf.pre-upgrade-20260101T000000Z-2 terraform.tfvars.release backend.tf.release \
  tools/least-privilege/terraform.tfvars.release tools/least-privilege/terraform.tfvars.pre-upgrade-x; do git -C gi check-ignore -q --no-index "$x" || ign=1; done
for x in terraform.tfvars backend.tf tools/least-privilege/terraform.tfvars; do ! git -C gi check-ignore -q --no-index "$x" || ign=1; done
[ $ign = 0 ] && ok ".gitignore ignores *.pre-upgrade-* and the .release copies, not the files themselves" || bad ".gitignore"
[ "$(git -C gi check-attr eol -- hooks/a.sh tools/upgrade/upgrade.sh | sed 's/.*: //' | sort -u)" = lf ] && ok ".gitattributes: *.sh eol=lf" || bad ".gitattributes"
echo "== $pass passed, $fail failed"
