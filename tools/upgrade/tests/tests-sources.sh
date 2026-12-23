#!/usr/bin/env bash
# The script only reads the checkout it converts from. Every file there keeps its content, also ones
# named like the files the script or Terraform writes while reading values. In place, only the files
# the script is meant to change may differ.
SUITE=tests-sources; . "$(dirname "$0")/lib.sh"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$WORK/gitconfig" GIT_TERMINAL_PROMPT=0
GIT_CEILING_DIRECTORIES=$(native "$WORK"); export GIT_CEILING_DIRECTORIES

# bait <dir>: files of yours with names that the script or Terraform might write to.
bait() {
  local n
  mkdir -p "$1/linked"
  for n in init.log apply.log crash.log plan.out last-probe-error.log errored.tfstate .terraform.tfstate.lock.info \
    probe_output.tf .terraform.lock.hcl linked/init.log linked/apply.log linked/terraform.tfstate; do
    echo "# yours: $n" >"$1/$n"
  done
}
# sums <dir>: every file and link under it (git's own files aside) with its checksum.
sums() { (cd "$1" && find . -name .git -prune -o ! -type d -print | LC_ALL=C sort | while IFS= read -r f; do echo "$f $(cksum <"$f")"; done); }
# in_place_changed: what an in-place run may write.
in_place_changed='^\./(tools/least-privilege/)?(terraform\.tfvars|backend\.tf)(\.release|\.pre-upgrade-[^ ]*)? '
# unchanged <description> <expected exit code> <dir> [pattern of files that may change]
unchanged() {
  sums "$3" | grep -v -E "${4:-^$}" >after
  if [ "$rc" = "$2" ] && diff <(grep -v -E "${4:-^$}" before) after; then ok "$1"; else bad "$1 (rc=$rc, expected $2)"; fi
}

bait old; bait old/tools/least-privilege
echo 'deployer_principal_id = "99999999-8888-7777-6666-555555555555"' >old/tools/least-privilege/me.auto.tfvars
sums old >before
fresh_new n1; U n1 --from old >o1 2>&1; rc=$?
unchanged "wrapper: the old checkout is unchanged" 0 old
grep -q '99999999' n1/tools/least-privilege/terraform.tfvars && ok "wrapper: that run read tools/least-privilege too" || bad "least-privilege not read"
echo 'vm_type = ["not", "a", "string"]' >old/zzz.auto.tfvars; sums old >before
fresh_new n2; U n2 --from old >o2 2>&1; rc=$?
unchanged "wrapper, values that can't be read: the old checkout is unchanged" 1 old
echo 'nexus_api_token = "too-short"' >old/zzz.auto.tfvars; sums old >before
fresh_new n3; U n3 --from old >o3 2>&1; rc=$?
unchanged "wrapper, values the new release rejects: the old checkout is unchanged" 2 old
rm old/zzz.auto.tfvars

fresh_new c1
( cd c1 && git init -q && git add -A && git -c user.name=t -c user.email=t@example.invalid commit -q -m "release 9.0.0" && git tag v9.0.0 ) || bad "could not build the fixture repository"
cp old/terraform.tfvars c1/; cp -r old/keys c1/; cp old/hooks/my-pre.sh c1/hooks/
echo 'deployer_principal_id = "99999999-8888-7777-6666-555555555555"' >>c1/tools/least-privilege/terraform.tfvars
bait c1; bait c1/tools/least-privilege; rm c1/probe_output.tf c1/tools/least-privilege/probe_output.tf
cp -r c1 c2; echo 'nexus_api_token = "too-short"' >c2/zzz.auto.tfvars
sums c1 >before; UI c1 --in-place --from-ref v9.0.0 >o4 2>&1; rc=$?
unchanged "in place: only terraform.tfvars, backend.tf and their copies change" 0 c1 "$in_place_changed"
sums c2 >before; UI c2 --in-place --from-ref v9.0.0 >o5 2>&1; rc=$?
unchanged "in place, values the release rejects: the same" 2 c2 "$in_place_changed"

. "$T/legacy-lib.sh"
mkleg leg v1.3.3; gen_state leg/terraform.tfstate; gen_ps_state leg/persistent-storage/terraform.tfstate
bait leg; bait leg/persistent-storage; sums leg >before
fresh_new n6; bait n6; sums n6 >before-new; U n6 --from leg --core-version 7.10.0.1 >o6 2>&1; rc=$?
unchanged "legacy: the old checkout and its persistent-storage/ are unchanged" 0 leg
cp before-new before; unchanged "legacy: of the new checkout only terraform.tfvars changes" 0 n6 "$in_place_changed"
gen_state leg/terraform.tfstate '{"subnet":"not-a-subnet-id"}'; sums leg >before
fresh_new n7; bait n7; sums n7 >before-new; U n7 --from leg --core-version 7.10.0.1 >o7 2>&1; rc=$?
unchanged "legacy, values the new release rejects: the old checkout is unchanged" 2 leg
cp before-new before; unchanged "legacy, values the new release rejects: of the new checkout only terraform.tfvars changes" 2 n7 "$in_place_changed"
echo 'az_tags = "not a map"' >leg/persistent-storage/zzz.auto.tfvars; sums leg >before
fresh_new n8; U n8 --from leg --core-version 7.10.0.1 >o8 2>&1; rc=$?
unchanged "legacy, values that can't be read: the old checkout is unchanged" 1 leg
echo "== $pass passed, $fail failed"
