# Common setup for the upgrade test suites. Source it from a suite after setting SUITE.
#   IMPL=sh (default) tests upgrade.sh. IMPL=ps1 tests upgrade.ps1 under Windows PowerShell 5.1
#   (powershell.exe, what Windows ships), IMPL=pwsh under PowerShell 7; same assertions.
#   RELEASE_TAR: a tar of the new wrapper release (default: git archive origin/main of this repo).
#   LEGACY_TARS: a directory of <tag>.tar archives of azure-terraform-cnq (default: git archive from LEGREPO).
T=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
UPG=$(cd "$T/.." && pwd)
Q=${Q:-$(git -C "$T" rev-parse --show-toplevel 2>/dev/null)}
IMPL=${IMPL:-sh}
WORK=${UPG_WORK:-$T/work}/$IMPL/$SUITE
rm -rf "$WORK"; mkdir -p "$WORK"; cp -a "$T/fixtures/." "$WORK/"; cd "$WORK" || exit 1
fresh_new() {
  rm -rf "$1"; mkdir -p "$1"
  if [ -n "${RELEASE_TAR:-}" ]; then tar -x -C "$1" -f "$RELEASE_TAR"; else (cd "$Q" && git archive origin/main) | tar -x -C "$1"; fi
  mkdir -p "$1/tools/upgrade"; cp "$UPG/upgrade.sh" "$UPG/upgrade.ps1" "$1/tools/upgrade/"; cp -r "$UPG/releases" "$UPG/variable-changes.json" "$1/tools/upgrade/"
}
# release_file <file>: as fresh_new writes it. git archive, not git show: only archive converts to CRLF
# where Git for Windows is set to.
release_file() { if [ -n "${RELEASE_TAR:-}" ]; then tar -x -O -f "$RELEASE_TAR" "$1"; else (cd "$Q" && git archive origin/main "$1") | tar -x -O; fi; }
U() {
  local to=$1 x a=(); shift
  if [ "$IMPL" = ps1 ] || [ "$IMPL" = pwsh ]; then
    for x in "$@"; do case $x in
      --from) a+=(-From);; --to) a+=(-To);; --core-version) a+=(-CoreVersion);; --legacy-state) a+=(-LegacyState);;
      --legacy-storage-state) a+=(-LegacyStorageState);; --dry-run) a+=(-DryRun);; --force) a+=(-Force);; --var-file) a+=(-VarFile);;
      *) a+=("$x");; esac; done
    if [ "$IMPL" = ps1 ]; then
      # A PSModulePath inherited from PowerShell 7 (an ssh session, a pwsh parent) breaks 5.1 built-ins.
      timeout 300 env -u PSModulePath powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$WORK/$to/tools/upgrade/upgrade.ps1" -To "$to" "${a[@]}"
    else
      timeout 300 pwsh -NoProfile -NonInteractive -File "$WORK/$to/tools/upgrade/upgrade.ps1" -To "$to" "${a[@]}"
    fi
  else
    timeout 300 bash "$WORK/$to/tools/upgrade/upgrade.sh" --to "$to" "$@"
  fi
}
# UI <checkout> [args]: that checkout's own script in --in-place mode, sh spellings translated for
# PowerShell (--in-place [dir] -> -InPlace [-Checkout dir], --ref -> -Ref, --from-ref -> -FromRef).
UI() {
  local co=$1 x prev="" a=(); shift
  if [ "$IMPL" = ps1 ] || [ "$IMPL" = pwsh ]; then
    for x in "$@"; do
      if [ "$prev" = --in-place ] && [ "${x#-}" = "$x" ]; then a+=(-Checkout "$x"); prev=$x; continue; fi
      case $x in
        --in-place) a+=(-InPlace);; --ref) a+=(-Ref);; --from-ref) a+=(-FromRef);; --dry-run) a+=(-DryRun);; --var-file) a+=(-VarFile);; --force) a+=(-Force);;
        --from) a+=(-From);; --to) a+=(-To);;
        *) a+=("$x");; esac; prev=$x; done
    if [ "$IMPL" = ps1 ]; then
      timeout 300 env -u PSModulePath powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$WORK/$co/tools/upgrade/upgrade.ps1" "${a[@]}"
    else
      timeout 300 pwsh -NoProfile -NonInteractive -File "$WORK/$co/tools/upgrade/upgrade.ps1" "${a[@]}"
    fi
  else
    timeout 300 bash "$WORK/$co/tools/upgrade/upgrade.sh" "$@"
  fi
}
# private <file>: the file is readable by its owner only (mode 600 on POSIX; no inherited/other ACEs on Windows).
private() {
  case $(uname -s) in
    MINGW*|MSYS*|CYGWIN*) local acl; acl=$(icacls "$(cygpath -w "$1")" 2>/dev/null)
      ! grep -q -E '\(I\)|Everyone|BUILTIN\\Users|Authenticated Users' <<<"$acl" || { echo "    ACL of $1:"; echo "$acl" | sed 's/^/      /'; return 1; } ;;
    *) [ "$(stat -c %a "$1")" = 600 ] || { echo "    mode of $1 is $(stat -c %a "$1")"; return 1; } ;;
  esac
}
SCRIPT_NAME=upgrade.${IMPL/pwsh/ps1}
pass=0 fail=0; ok() { echo "PASS $*"; pass=$((pass+1)); }; bad() { echo "FAIL $*"; fail=$((fail+1)); }
# flag <name>: how the script under test spells an option in its messages (--core-version or -CoreVersion).
flag() {
  if [ "$IMPL" = ps1 ] || [ "$IMPL" = pwsh ]; then
    case $1 in core-version) echo -CoreVersion;; legacy-state) echo -LegacyState;; legacy-storage-state) echo -LegacyStorageState;;
      force) echo -Force;; from) echo -From;; to) echo -To;; dry-run) echo -DryRun;; var-file) echo -VarFile;;
      in-place) echo -InPlace;; ref) echo -Ref;; from-ref) echo -FromRef;; checkout) echo -Checkout;; *) echo "--$1";; esac
  else echo "--$1"; fi
}
# native <path>: the path as the script under test writes it (C:/... under Git Bash on Windows).
native() { case $(uname -s) in MINGW*|MSYS*|CYGWIN*) cygpath -m "$1";; *) echo "$1";; esac; }
