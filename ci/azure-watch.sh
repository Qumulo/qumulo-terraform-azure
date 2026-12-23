#!/usr/bin/env bash
# shellcheck disable=SC2016  # jq's own variables, in single quotes
#
# The topology and provider side of the Azure test, beside the workflow azure.yml.
#
#   azure-watch.sh newest           the provider version to test: the one IN_PROVIDER_VERSION names,
#                                   or the newest release. Writes version=X.Y.Z to GITHUB_OUTPUT.
#   azure-watch.sh status pending   posts the commit status "azure / topology" on GITHUB_SHA
#   azure-watch.sh status final     the same with the result of both parts: RESULT (of the job), CODE, and TEXT
#                                   of topology, DEFAULT_RESULT, DEFAULT_CODE, and DEFAULT_TEXT of the default deploy
#   azure-watch.sh pass             one pass of the watch on main: keeps the issue about failed runs,
#                                   and starts at most one run
#
# "status" also reads VERSION, the provider version. All but "newest" need GH_TOKEN, the job's own token.
#
# What a pass starts, always by a workflow_dispatch on main, and only while no such run is unfinished:
#   1. the newest provider release, when no run "azure X.Y.Z" is on main: azure.yml with that version;
#   2. the same release, when no run "azure-topology X.Y.Z" is on main, and neither the head commit nor the
#      newest hand start without a version has a result with it: azure-topology.yml with that version;
#   3. in the evening, US Pacific time: azure-topology.yml with the newest release, unless one with it began on
#      main this evening, or the head commit has passed or failed with it, or a run with it began on the
#      commit today. A commit that was not tested, status error, is tried again the next evening. Nor does it
#      start when an earlier commit has passed or failed with that release and only documentation changed since.
#      When that is not certain, it starts. A failure whose other part was not tested does not count for this.
# A run counts as a start whatever its end, so a cancelled one is not started again; the issue names it.
# The run titles and the commit statuses are the only memory. A list that cannot be read starts nothing.
#
# Exit: 0 done; 1 something could not be read, started, or written; 64 usage error.

set -Eeuo pipefail
shopt -s inherit_errexit
# A trace would print the token.
set +x
umask 077
export LC_ALL=C

# The CI's constants, under the names its constant table gives them.
readonly STATUS_READ_TRIES=3         # STATUS_READ_TRIES, tries of one call
readonly PUBLIC_API_TIMEOUT=30       # PUBLIC_API_TIMEOUT, seconds: one call
readonly LOOKUP_POLL=10              # LOOKUP_POLL, seconds: between tries, and between lookups of a new run
readonly PROVIDER_ANSWER_MAX=1000000 # PROVIDER_ANSWER_MAX, bytes: of one answer of the provider registry
readonly DAILY_FROM_HOUR=22          # DAILY_FROM_HOUR, hour: US Pacific time, from which the daily topology may start
readonly DAILY_UNTIL_HOUR=3          # DAILY_UNTIL_HOUR, hour: the next morning, from which it may not
readonly DAILY_STARTS_MAX=3          # DAILY_STARTS_MAX, runs: of one workflow on main in 24 hours, whoever started them

readonly REGISTRY='https://qumulo-terraform-registry.s3.us-east-1.amazonaws.com/v1/providers/qumulo/qumulo'
readonly VERSION_RE='^(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})$'
readonly CONTEXT='azure / topology'
readonly STATUS_TEXT_MAX=140 # characters: GitHub's limit for the text of a status
readonly BOT='github-actions[bot]'
readonly ZONE='America/Los_Angeles'
readonly ISSUE_TITLE='Azure tests failed on main'

TOKEN=${GH_TOKEN-}
unset GH_TOKEN
API=${GITHUB_API_URL:-https://api.github.com}
WEB=${GITHUB_SERVER_URL:-https://github.com}
REPO=${GITHUB_REPOSITORY-}
WORK=''
trap 'if [[ -n "$WORK" ]]; then rm -rf -- "$WORK"; fi' EXIT
PROBLEM=0

usage() {
  printf 'usage: azure-watch.sh newest | status pending|final | pass\n' >&2
  exit 64
}

say() {
  printf '%s\n' "$*"
  if [[ -n "${GITHUB_STEP_SUMMARY-}" ]]; then printf -- '- %s\n' "$*" >>"$GITHUB_STEP_SUMMARY"; fi
}

problem() {
  printf '::error title=azure-watch::%s\n' "$*"
  PROBLEM=1
}

# ---------------------------------------------------------------------------
# GitHub
# ---------------------------------------------------------------------------

# call <tries> <method> <path below the repository> [<JSON body>]: sets CODE_HTTP, 000 for no answer, and leaves the
# answer in $WORK/answer. The token reaches curl on its standard input.
CODE_HTTP=000
call() {
  local tries=$1 method=$2 path=$3 body=${4-} try
  local -a args=(-sS --proto '=https' --max-time "$PUBLIC_API_TIMEOUT" -X "$method" -o "$WORK/answer" -w '%{http_code}'
    -H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28')
  if [[ -n "$body" ]]; then
    printf '%s' "$body" >"$WORK/body"
    args+=(-H 'Content-Type: application/json' --data-binary "@$WORK/body")
  fi
  for ((try = 1; ; try++)); do
    : >"$WORK/answer"
    CODE_HTTP=$(printf 'Authorization: Bearer %s\n' "$TOKEN" | curl "${args[@]}" -H @- "$API/repos/$REPO$path" 2>/dev/null) || true
    [[ "$CODE_HTTP" =~ ^[0-9]{3}$ ]] || CODE_HTTP=000
    [[ "$CODE_HTTP" == 000 || "$CODE_HTTP" == 5?? || "$CODE_HTTP" == 429 ]] || return 0
    ((try < tries)) || return 0
    sleep "$LOOKUP_POLL"
  done
}

# list <path> <the field that holds the list, or ''> <file> [<pages>]: up to that many pages of 100, or ten, as one
# JSON array.
# Sets CUT to 1 when there was more. Return 1 when a page could not be read.
CUT=0
list() {
  local path=$1 key=$2 file=$3 pages=${4:-10} page count join='?'
  if [[ "$path" == *\?* ]]; then join='&'; fi
  CUT=1
  printf '[]\n' >"$file"
  for ((page = 1; page <= pages; page++)); do
    call "$STATUS_READ_TRIES" GET "$path${join}per_page=100&page=$page"
    [[ "$CODE_HTTP" == 200 ]] || return 1
    jq -e --arg key "$key" 'if $key == "" then . else .[$key] end | arrays' "$WORK/answer" >"$WORK/page" 2>/dev/null || return 1
    count=$(jq length "$WORK/page")
    jq -s 'add' "$file" "$WORK/page" >"$file.next"
    mv -f -- "$file.next" "$file"
    if ((count < 100)); then
      CUT=0
      return 0
    fi
  done
}

# ---------------------------------------------------------------------------
# The provider's releases. The registry is not trusted: size, time, and form are limited.
# ---------------------------------------------------------------------------

# registry <path> <file>: one JSON object of the registry.
# Return: 0 read; 1 the registry says it is not there; 2 no usable answer.
registry() {
  local try status size
  for ((try = 1; try <= STATUS_READ_TRIES; try++)); do
    if ((try > 1)); then sleep "$LOOKUP_POLL"; fi
    : >"$WORK/headers"
    curl -sS --proto '=https' --max-time "$PUBLIC_API_TIMEOUT" -D "$WORK/headers" "$REGISTRY/$1" 2>/dev/null \
      | head -c "$((PROVIDER_ANSWER_MAX + 1))" >"$2" || continue
    status=$(sed -n 's/^HTTP\/[0-9.]* \([0-9][0-9][0-9]\).*/\1/p' "$WORK/headers" | tail -n 1)
    if [[ "$status" == 403 || "$status" == 404 ]]; then return 1; fi
    size=$(wc -c <"$2")
    if [[ "$status" == 200 ]] && ((size <= PROVIDER_ANSWER_MAX)) \
      && jq -e -s 'length == 1 and (.[0] | type) == "object"' "$2" >/dev/null 2>&1; then
      return 0
    fi
  done
  return 2
}

# read_versions: every plain X.Y.Z of the version list, the highest by number first, in VERSIONS.
VERSIONS=()
read_versions() {
  VERSIONS=()
  registry versions "$WORK/versions" || return 1
  jq -r --arg re "$VERSION_RE" '
    [.versions | if type == "array" then .[] else error("no list") end
      | if type == "object" then .version else empty end | strings
      | select(contains("\n") | not) | select(test($re))]
    | unique | sort_by(split(".") | map(tonumber)) | reverse[]' "$WORK/versions" >"$WORK/sorted" 2>/dev/null || return 1
  mapfile -t VERSIONS <"$WORK/sorted"
  ((${#VERSIONS[@]} > 0))
}

# find_available: AVAILABLE, the highest of the three highest versions whose linux/amd64 files are there. One
# that is listed and not there yet is passed over; one that cannot be read ends the search. Return 1 for none.
AVAILABLE=''
find_available() {
  local version rc
  AVAILABLE=''
  for version in "${VERSIONS[@]:0:3}"; do
    rc=0
    registry "$version/download/linux/amd64" "$WORK/download" || rc=$?
    if ((rc == 0)); then
      AVAILABLE=$version
      return 0
    fi
    if ((rc != 1)); then return 1; fi
  done
  return 1
}

command_newest() {
  local version=${IN_PROVIDER_VERSION-} listed
  if [[ -n "$version" && ! "$version" =~ $VERSION_RE ]]; then
    problem 'provider_version must be empty or X.Y.Z'
    return 0
  fi
  if ! read_versions; then
    problem 'the list of provider releases could not be read'
    return 0
  fi
  if [[ -z "$version" ]]; then
    if ! find_available; then
      problem 'no provider release could be found'
      return 0
    fi
    version=$AVAILABLE
  else
    for listed in "${VERSIONS[@]}"; do [[ "$listed" != "$version" ]] || break; done
    if [[ "$listed" != "$version" ]] || ! registry "$version/download/linux/amd64" "$WORK/download"; then
      problem "provider $version is not a release that can be installed"
      return 0
    fi
  fi
  say "provider $version"
  printf 'version=%s\n' "$version" >>"$GITHUB_OUTPUT"
}

# ---------------------------------------------------------------------------
# The commit status
# ---------------------------------------------------------------------------

# read_part <result> <code> <text>: PART_STATE and PART_TEXT of one part. A success needs both the job's success and
# the code pass: a result that is missing, skipped, or cancelled is an error.
PART_STATE='' PART_TEXT=''
read_part() {
  PART_STATE=error
  PART_TEXT=$3
  case $2 in
    pass) if [[ "$1" == success ]]; then PART_STATE=success; else PART_TEXT=''; fi ;;
    fail | refused-calls | leak | deadline | killed) PART_STATE=failure ;;
    *) ;;
  esac
  # The text is one of azure.yml's own; anything else is not shown.
  if [[ ! "$PART_TEXT" =~ ^[A-Za-z0-9\ :\;,/?().-]{1,100}$ ]]; then PART_TEXT='not tested: no result'; fi
}

# in_a_word <state>
in_a_word() {
  case $1 in
    success) printf 'passed' ;;
    failure) printf 'failed' ;;
    *) printf 'not tested' ;;
  esac
}

# both_parts <the longest text>: STATE and STATUS_TEXT of the two parts together. A part that failed makes a failure,
# otherwise one that was not tested an error. The text is that of the part that decided, topology's when both are
# the same, then the other's state in a word. A text that is too long loses its private run number, then its end.
STATE='' STATUS_TEXT=''
both_parts() {
  local state text name='topology: ' rest most
  read_part "${RESULT-}" "${CODE-}" "${TEXT-}"
  state=$PART_STATE text=$PART_TEXT
  read_part "${DEFAULT_RESULT-}" "${DEFAULT_CODE-}" "${DEFAULT_TEXT-}"
  rest="; default deploy $(in_a_word "$PART_STATE")"
  if [[ "$state" != failure && "$PART_STATE" == failure ]] || [[ "$state" == success && "$PART_STATE" == error ]]; then
    rest="; topology $(in_a_word "$state")"
    name='default deploy: ' state=$PART_STATE text=$PART_TEXT
  fi
  most=$(($1 - ${#name} - ${#rest}))
  if ((${#text} > most)); then text=${text% (private run *)}; fi
  STATE=$state
  STATUS_TEXT=$name${text:0:most}$rest
}

# command_status pending|final
command_status() {
  local state=pending text='running' tail body
  if [[ ! "${VERSION-}" =~ $VERSION_RE || ! "${GITHUB_SHA-}" =~ ^[0-9a-f]{40}$ || ! "${GITHUB_RUN_ID-}" =~ ^[1-9][0-9]{0,19}$ ]]; then
    problem 'no version, commit, or run to post a status for'
    return 0
  fi
  tail="; provider $VERSION"
  if [[ "$1" == final ]]; then
    both_parts "$((STATUS_TEXT_MAX - ${#tail}))"
    state=$STATE text=$STATUS_TEXT
  fi
  body=$(jq -cn --arg state "$state" --arg context "$CONTEXT" --arg text "$text$tail" \
    --arg url "$WEB/$REPO/actions/runs/$GITHUB_RUN_ID" '{state: $state, context: $context, description: $text, target_url: $url}')
  call "$STATUS_READ_TRIES" POST "/statuses/$GITHUB_SHA" "$body"
  if [[ "$CODE_HTTP" == 201 ]]; then
    say "$CONTEXT: $state, $text$tail"
  else
    problem "the status could not be posted (HTTP $CODE_HTTP)"
  fi
}

# read_status <commit> <version>: STATUS, the state of the newest final status of that commit and version, or none.
# HALF is 1 when its text says, in the words of both_parts, that the other part was not tested, otherwise 0.
# Return 1 when the statuses could not be read.
STATUS=none HALF=0
read_status() {
  local answer
  list "/commits/$1/statuses" '' "$WORK/statuses" || return 1
  answer=$(jq -r --arg context "$CONTEXT" --arg bot "$BOT" --arg tail "; provider $2" '
    [.[] | select(.context == $context and .creator.login == $bot and .state != "pending")
         | select(.description | strings | endswith($tail))] | sort_by(.id) | last
    | if . == null then "none 0" else "\(.state) \(if .description | endswith(" not tested" + $tail) then 1 else 0 end)" end' \
    "$WORK/statuses" 2>/dev/null) || return 1
  read -r STATUS HALF <<<"$answer"
}

# ---------------------------------------------------------------------------
# The runs on main
# ---------------------------------------------------------------------------

# runs <workflow file> <event> <query> <file> [<pages>]: its runs of that event, in $WORK/<file>, the newest first.
# CUT as list leaves it.
runs() {
  list "/actions/workflows/$1/runs?event=$2$3" workflow_runs "$WORK/runs" "${5:-10}" || return 1
  jq '[.[] | {id, event, title: .display_title, status, conclusion, attempt: .run_attempt, branch: .head_branch,
              sha: .head_sha, created: (.created_at | fromdateiso8601)}] | unique_by(.id) | reverse' \
    "$WORK/runs" >"$WORK/$4" 2>/dev/null
}

# has_run <workflow file> <jq condition> [<jq arguments>...]
has_run() {
  local file=$1 condition=$2
  shift 2
  jq -e "$@" "any(.[]; .branch == \"main\" and ($condition))" "$WORK/$file" >/dev/null
}

# start <workflow file> <version>: one dispatch, never repeated: when its answer is lost, the next pass finds
# the run in the list, or none. The pass stays until the list shows the run, so that a pass right after it does.
start() {
  local file=$1 version=$2 now count try
  now=$(date -u +%s)
  count=$(jq --argjson since "$((now - 86400))" '[.[] | select(.branch == "main" and .created > $since)] | length' "$WORK/$file")
  if ((count >= DAILY_STARTS_MAX)); then
    say "$file with provider $version not started: $count runs on main in the last 24 hours"
    return 0
  fi
  call 1 POST "/actions/workflows/$file/dispatches" "$(jq -cn --arg version "$version" '{ref: "main", inputs: {provider_version: $version}}')"
  case $CODE_HTTP in
    2??) say "started $file with provider $version" ;;
    000 | 5??) problem "the start of $file with provider $version got no clear answer (HTTP $CODE_HTTP)" ;;
    *)
      problem "the start of $file with provider $version was refused (HTTP $CODE_HTTP)"
      return 0
      ;;
  esac
  for ((try = 1; try <= 12; try++)); do
    sleep "$LOOKUP_POLL"
    # A minute of difference between the two clocks.
    if runs "$file" workflow_dispatch '&branch=main' "$file" && has_run "$file" '.created >= $since' --argjson since "$((now - 60))"; then return 0; fi
  done
  problem "no run of $file is listed yet"
}

# evening: prints when this evening's window began, as epoch seconds. Return: 1 outside it; 2 no time zone data.
evening() {
  local now hour day
  now=$(date -u +%s)
  [[ "$(TZ=$ZONE date -d "@$now" +%z)" =~ ^-0[78]00$ ]] || return 2
  hour=$((10#$(TZ=$ZONE date -d "@$now" +%H)))
  if ((hour >= DAILY_FROM_HOUR)); then
    day=$(TZ=$ZONE date -d "@$now" +%Y-%m-%d)
  elif ((hour < DAILY_UNTIL_HOUR)); then
    # An hour more than the window's end, so that a day of 23 or 25 hours gives the evening before too.
    day=$(TZ=$ZONE date -d "@$((now - (DAILY_UNTIL_HOUR + 1) * 3600))" +%Y-%m-%d)
  else
    return 1
  fi
  TZ=$ZONE date -d "$day $DAILY_FROM_HOUR:00" +%s
}

# tested_before <head> <version>: BEFORE, the commit of the newest topology run on main that has passed or failed with
# that version on another commit, and STATUS, its result. A failure whose other part was not tested is passed over:
# nothing else would test that part. Looks at ten commits. Return 1 for none, or when the statuses of one could not
# be read.
BEFORE=''
tested_before() {
  local commits
  commits=$(jq -r --arg head "$1" --arg version "$2" '
    [.[] | select(.branch == "main" and .sha != $head and (.title | IN("azure-topology newest", "azure-topology " + $version)))
         | .sha | strings | select(test("^[0-9a-f]{40}$"))]
    | reduce .[] as $sha ([]; if any(.[]; . == $sha) then . else . + [$sha] end) | .[:10][]' "$WORK/azure-topology.yml") || return 1
  # Not a pipe: BEFORE and STATUS must outlive the loop.
  while read -r BEFORE; do
    [[ -n "$BEFORE" ]] || return 1
    if ! read_status "$BEFORE" "$2"; then
      problem "the statuses of $BEFORE could not be read (HTTP $CODE_HTTP); it does not count as tested"
      return 1
    fi
    if [[ "$STATUS" == success || "$STATUS" == failure ]] && ((!HALF)); then return 0; fi
  done <<<"$commits"
  return 1
}

# is_documentation <path>: the rule of azure.yml's step "docs", with its list of exceptions. That step must not read a
# file of the tested commit, so the rule is there and here: change both together.
exclude=()
is_documentation() {
  local path=$1 item
  # Hook files are sent to the nodes: never documentation.
  [[ "$path" != hooks/* ]] || return 1
  for item in "${exclude[@]}"; do
    [[ "$path" != "$item" ]] || return 1
  done
  case $path in
    *.md | docs/* | images/* | LICENSE | .gitignore | .config/.terraform-docs.yml) return 0 ;;
    *) return 1 ;;
  esac
}

# only_documentation_since <from> <to>: return 0 when <to> is ahead of <from> and every path changed between them is
# documentation, the old name of a renamed file too. Return 1 otherwise, and whenever it is not certain.
only_documentation_since() {
  local state base count path
  local -a paths
  # The page is one of commits. The files are all on the first one, but GitHub lists no more than 300.
  call "$STATUS_READ_TRIES" GET "/compare/$1...$2?per_page=1&page=1"
  # A line break in a name becomes a "?", which changes nothing for the patterns.
  if [[ "$CODE_HTTP" != 200 ]] || ! jq -e -r '
    def text: if type == "string" then gsub("\n"; "?") else error("no text") end;
    "\(.files | if type == "array" then length else error("no list") end) \(.status | text) \(.merge_base_commit.sha | text)",
    (.files[] | (.filename | text), (if .status == "renamed" or .previous_filename != null then .previous_filename | text else empty end))' \
    "$WORK/answer" >"$WORK/changed" 2>/dev/null; then
    problem "the changes since $1 could not be read (HTTP $CODE_HTTP); they count as more than documentation"
    return 1
  fi
  mapfile -t paths <"$WORK/changed"
  read -r count state base <<<"${paths[0]}"
  if [[ "$state" != ahead || "$base" != "$1" ]] || ((count == 0 || count >= 300)); then
    say "the changes since $1 are not certain ($state, $count files): they count as more than documentation"
    return 1
  fi
  for path in "${paths[@]:1}"; do
    is_documentation "$path" || return 1
  done
}

# start_one <CUT of azure.yml's list> <CUT of azure-topology.yml's>: the pass's one start, by the rules at the top.
start_one() {
  local basic_cut=$1 topology_cut=$2 head release tested tried other rc=0 since
  if has_run azure.yml '.status != "completed"' || jq -e 'any(.[]; .status != "completed")' "$WORK/azure-topology.yml" >/dev/null; then
    # A topology run of another branch counts too: a second start would wait behind it, and a third would cancel that one.
    say 'nothing started: a run is not finished'
    return 0
  fi
  if ! find_available; then
    problem 'the provider releases could not be read; nothing started'
    return 0
  fi
  call "$STATUS_READ_TRIES" GET /branches/main
  head=$(jq -r '.commit.sha | strings' "$WORK/answer" 2>/dev/null) || head=''
  if [[ "$CODE_HTTP" != 200 || ! "$head" =~ ^[0-9a-f]{40}$ ]]; then
    problem "the head of main could not be read (HTTP $CODE_HTTP); nothing started"
    return 0
  fi
  if ! read_status "$head" "$AVAILABLE"; then
    problem "the statuses of main could not be read (HTTP $CODE_HTTP); nothing started"
    return 0
  fi
  tested=$STATUS

  release=${VERSIONS[0]}
  if [[ "$release" != "$AVAILABLE" ]]; then
    say "provider $release is listed and its files are not there yet"
  else
    if ! has_run azure.yml '.title == $title' --arg title "azure $release"; then
      if ((basic_cut)); then problem 'too many runs of azure.yml to read; nothing started'; else start azure.yml "$release"; fi
      return 0
    fi
    tried=$tested
    # The title of a hand start without a version does not name the release; the status on its commit does.
    other=$(jq -r '[.[] | select(.branch == "main" and .title == "azure-topology newest")][0].sha // ""' "$WORK/azure-topology.yml")
    if [[ "$tried" == none && "$other" =~ ^[0-9a-f]{40}$ && "$other" != "$head" ]]; then
      if ! read_status "$other" "$release"; then
        problem "the statuses of $other could not be read (HTTP $CODE_HTTP); nothing started"
        return 0
      fi
      tried=$STATUS
    fi
    if [[ "$tried" == none ]] && ! has_run azure-topology.yml '.title == $title' --arg title "azure-topology $release"; then
      if ((topology_cut)); then problem 'too many runs of azure-topology.yml to read; nothing started'; else start azure-topology.yml "$release"; fi
      return 0
    fi
  fi

  since=$(evening) || rc=$?
  if ((rc == 2)); then
    problem 'no time zone data for the daily topology'
  elif ((rc == 1)); then
    say 'nothing to start'
  elif [[ "$tested" == success || "$tested" == failure ]]; then
    say "nothing to start: $head has a topology result with provider $AVAILABLE: $tested"
  elif has_run azure-topology.yml '(.title | IN("azure-topology newest", "azure-topology " + $version))
      and (.created >= $since or (.created >= $day and .sha == $head and .conclusion != "cancelled"))' \
    --arg version "$AVAILABLE" --arg head "$head" --argjson since "$since" \
    --argjson day "$((since - (DAILY_FROM_HOUR - DAILY_UNTIL_HOUR) * 3600))"; then
    # The day of a commit begins where the window of the evening before ended.
    say "nothing to start: topology with provider $AVAILABLE began this evening, or on this commit today"
  elif tested_before "$head" "$AVAILABLE" && only_documentation_since "$BEFORE" "$head"; then
    say "nothing to start: only documentation changed since $BEFORE, which has a topology result with provider $AVAILABLE: $STATUS"
  else
    start azure-topology.yml "$AVAILABLE"
  fi
}

# ---------------------------------------------------------------------------
# The issue
# ---------------------------------------------------------------------------

# newest_result <workflow file>: NEWEST, "<state> <run id> <attempt> <commit> <provider version or newest>" of the
# newest run on main that says something, or nothing. The states:
#   passed, failed   its end. A push that changed documentation alone passed without a test and does not count.
#   cancelled        a hand start for a named version that no other run gave a result for
#   again            started again, and not finished or cancelled: its last result no longer holds
# A run for a version that is not listed, or older than one that has a state here, does not count.
# Return 1 when something could not be read.
NEWEST=''
newest_result() {
  local state id event rest try
  local -a files=("$WORK/$1")
  if [[ "$1" == azure.yml ]]; then files+=("$WORK/pushes"); fi
  jq -s --rawfile sorted "$WORK/sorted" '
    [add[] | select(.branch == "main") | .version = (if .event == "push" then "newest"
        else (.title | strings | (capture("\\Aazure(-topology)? (?<v>[0-9]+\\.[0-9]+\\.[0-9]+)\\z").v // "newest")) end)]
    | [.[] | select(.conclusion | IN("success", "failure", "timed_out", "startup_failure")) | .version] as $ended
    | [.[] | .state = (
        if .status != "completed" then (if .attempt > 1 then "again" else empty end)
        elif .conclusion == "success" then "passed"
        elif .conclusion | IN("failure", "timed_out", "startup_failure") then "failed"
        elif .conclusion == "cancelled" and .version != "newest" and (.version | IN($ended[]) | not) then "cancelled"
        elif .conclusion == "cancelled" and .attempt > 1 then "again"
        else empty end)]
    | [.[].version] as $named
    | ([$sorted | split("\n")[] | select(. != "" and IN($named[]))][0]) as $highest
    | [.[] | select(.version == "newest" or .version == $highest)] | sort_by(-.id)' \
    "${files[@]}" >"$WORK/results" 2>/dev/null || return 1
  for ((try = 1; try <= 20; try++)); do
    NEWEST=$(jq -r '.[0] | select(. != null) | "\(.state) \(.id) \(.event) \(.attempt) \(.sha) \(.version)"' "$WORK/results") || return 1
    [[ -n "$NEWEST" ]] || return 0
    read -r state id event rest <<<"$NEWEST"
    NEWEST="$state $id $rest"
    [[ "$event $state" == 'push passed' ]] || return 0
    # The step that runs the test is skipped for documentation, and no step is in a tested run.
    call "$STATUS_READ_TRIES" GET "/actions/runs/$id/jobs"
    [[ "$CODE_HTTP" == 200 ]] || return 1
    rest=$(jq -r '[.jobs[].steps[].conclusion] | length > 0 and all(. != "skipped")' "$WORK/answer" 2>/dev/null) || return 1
    if [[ "$rest" == true ]]; then return 0; fi
    jq '.[1:]' "$WORK/results" >"$WORK/results.next"
    mv -f -- "$WORK/results.next" "$WORK/results"
  done
  return 1
}

# keep_issue: a newest run of either workflow that failed, or was cancelled, opens the one issue, or is a comment on
# the open one, once an attempt; when both passed, the issue is closed. Only the issues this repository's workflows
# opened count.
keep_issue() {
  local file state id attempt sha version number open text='' lines='' line key note passes=0 again=0
  local -a failed=()
  for file in azure.yml azure-topology.yml; do
    if ! newest_result "$file"; then
      problem "the results of $file could not be read; the issue is left as it is"
      return 0
    fi
    [[ -n "$NEWEST" ]] || continue
    read -r state id attempt sha version <<<"$NEWEST"
    case $state in
      passed) passes=$((passes + 1)) ;;
      again) again=1 ;;
      *)
        note=''
        if [[ "$state" == cancelled ]]; then note=', cancelled without a result'; fi
        failed+=("${file%.yml}: commit $sha, provider $version$note: $WEB/$REPO/actions/runs/$id/attempts/$attempt")
        ;;
    esac
  done
  if ((${#failed[@]} == 0 && (again || passes == 0))); then return 0; fi

  if ! list '/issues?state=all' '' "$WORK/issues" || ! jq -r --arg bot "$BOT" --arg title "$ISSUE_TITLE" '
    [.[] | select(.user.login == $bot and .title == $title and (has("pull_request") | not))]
    | sort_by(.state != "open", -.number)[] | "\(.number) \(.state)"' "$WORK/issues" >"$WORK/ours" 2>/dev/null; then
    problem "the issues could not be read (HTTP $CODE_HTTP)"
    return 0
  fi

  if ((${#failed[@]} == 0)); then
    while read -r number open; do
      [[ "$open" == open ]] || continue
      call "$STATUS_READ_TRIES" PATCH "/issues/$number" '{"state":"closed"}'
      if [[ "$CODE_HTTP" != 200 ]]; then
        problem "issue $number could not be closed (HTTP $CODE_HTTP)"
        continue
      fi
      call 1 POST "/issues/$number/comments" '{"body":"The newest runs on main passed."}'
      say "issue $number closed"
    done <"$WORK/ours"
    return 0
  fi

  # The newest issue, the open one first, holds every run that was reported.
  number='' open=''
  read -r number open <"$WORK/ours" || true
  if [[ -n "$number" ]]; then
    if ! list "/issues/$number/comments" '' "$WORK/comments"; then
      problem "issue $number could not be read (HTTP $CODE_HTTP)"
      return 0
    fi
    text=$(jq -r --argjson number "$number" '.[] | select(.number == $number) | .body // ""' "$WORK/issues")
    text+=$'\n'$(jq -r --arg bot "$BOT" '.[] | select(.user.login == $bot) | .body // ""' "$WORK/comments")
  fi
  for line in "${failed[@]}"; do
    key=${line##*/actions/runs/}
    if ! grep -q -E "/actions/runs/$key([^0-9]|\$)" <<<"$text"; then lines+=$line$'\n'; fi
  done
  [[ -n "$lines" ]] || return 0
  if [[ "$open" == open ]] && ((CUT)); then
    # The run may be among the comments that were not read: another comment could be a repetition, every hour.
    say "issue $number has too many comments to read; none was added"
    return 0
  fi
  if [[ "$open" == open ]]; then
    call 1 POST "/issues/$number/comments" "$(jq -cn --arg body "$lines" '{body: $body}')"
  else
    call 1 POST /issues "$(jq -cn --arg title "$ISSUE_TITLE" --arg lines "$lines" '{title: $title,
      body: ($lines + "\nA later failed run is added as a comment. The issue is closed when the newest runs pass; see ci/README.md.")}')"
  fi
  if [[ "$CODE_HTTP" == 201 ]]; then
    say "failed runs reported: ${#failed[@]}"
  else
    problem "a failed run could not be reported (HTTP $CODE_HTTP)"
  fi
}

command_pass() {
  local basic_cut topology_cut
  if ! runs azure.yml workflow_dispatch '&branch=main' azure.yml; then
    problem "the runs of azure.yml could not be read (HTTP $CODE_HTTP); nothing started"
    return 0
  fi
  basic_cut=$CUT
  if ! runs azure-topology.yml workflow_dispatch '' azure-topology.yml; then
    problem "the runs of azure-topology.yml could not be read (HTTP $CODE_HTTP); nothing started"
    return 0
  fi
  topology_cut=$CUT
  # Only the issue needs the pushes, and of them the newest.
  if ! runs azure.yml push '&branch=main' pushes 1; then
    problem "the pushes to main could not be read (HTTP $CODE_HTTP); nothing started"
    return 0
  fi
  if ! read_versions; then
    problem 'the provider releases could not be read; nothing started'
    return 0
  fi
  keep_issue
  start_one "$basic_cut" "$topology_cut"
}

main() {
  local command="$*"
  [[ "$command" =~ ^(newest|status\ (pending|final)|pass)$ ]] || usage
  if [[ "$command" != newest && (-z "$TOKEN" || ! "$REPO" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$) ]]; then
    printf 'azure-watch.sh: GH_TOKEN or GITHUB_REPOSITORY is missing\n' >&2
    exit 64
  fi
  WORK=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/azure-watch.XXXXXX")
  case $command in
    newest) command_newest ;;
    'status pending') command_status pending ;;
    'status final') command_status final ;;
    pass) command_pass ;;
  esac
  exit "$PROBLEM"
}

main "$@"
