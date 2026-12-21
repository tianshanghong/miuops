#!/usr/bin/env bash
#
# Unit, integration, negative-fixture, CLI, and doc-drift tests for the S3
# backup retention policy (Object Lock + Lifecycle) and its idempotent update
# mode (`scripts/setup-s3-backup.sh --update-retention`, `miuops backup-retention`).
#
# Pure jq + mocked `aws` boundary; no real AWS calls are made.

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/scripts/setup-s3-backup.sh"
pass=0
fail=0
ok()  { printf 'ok   - %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf 'FAIL - %s\n' "$1"; fail=$((fail + 1)); }

command -v jq >/dev/null 2>&1 || { echo "FATAL: jq is required" >&2; exit 2; }

TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT

# ── A. Pure policy generators & negative fixtures ────────────────────────────
# Re-sourcing in library mode twice must succeed (no readonly var collisions).
# shellcheck source=/dev/null
if MIUOPS_S3_SETUP_LIB=1 . "$SCRIPT" && MIUOPS_S3_SETUP_LIB=1 . "$SCRIPT"; then
  ok "library mode sources cleanly twice (no readonly collision)"
else
  bad "library mode failed when sourced twice"
fi

if declare -F gen_object_lock_config >/dev/null 2>&1 && declare -F gen_lifecycle_policy >/dev/null 2>&1; then
  ok "library mode exports gen_object_lock_config and gen_lifecycle_policy"
else
  bad "library mode missing gen_object_lock_config or gen_lifecycle_policy"
fi

LOCK_JSON="$(gen_object_lock_config)"
LIFE_JSON="$(gen_lifecycle_policy)"

# jq invariant filters (reused on negative fixtures so every guard has teeth).
F_LOCK_GOVERNANCE='.ObjectLockEnabled=="Enabled" and .Rule.DefaultRetention.Mode=="GOVERNANCE"'
F_LOCK_DAYS_97='.Rule.DefaultRetention.Days==97'
F_ARCHIVE_RULE='[.Rules[]|select(.ID=="archive-and-expire" and .Status=="Enabled" and (.Filter=={}))]|length==1'
F_TRANSITION_7D_GIR='([.Rules[]|select(.ID=="archive-and-expire")|.Transitions]|.[0])==[{"Days":7,"StorageClass":"GLACIER_IR"}]'
F_EXPIRATION_97='([.Rules[]|select(.ID=="archive-and-expire")|.Expiration]|.[0])=={"Days":97}'
F_NONCURRENT_1D='([.Rules[]|select(.ID=="archive-and-expire")|.NoncurrentVersionExpiration]|.[0])=={"NoncurrentDays":1}'
F_NO_NC_TRANSITION='[.Rules[]|select(has("NoncurrentVersionTransitions"))]|length==0'
F_DELETE_MARKER_RULE='[.Rules[]|select(.ID=="cleanup-expired-delete-markers" and .Status=="Enabled" and (.Filter=={}) and (.Expiration=={"ExpiredObjectDeleteMarker":true}) and ((has("Transitions") or has("NoncurrentVersionExpiration") or has("NoncurrentVersionTransitions") or has("AbortIncompleteMultipartUpload"))|not))]|length==1'
F_MULTIPART_7D='[.Rules[]|select(.ID=="abort-incomplete-multipart-uploads" and .Status=="Enabled" and (.Filter=={}) and (.AbortIncompleteMultipartUpload=={"DaysAfterInitiation":7}))]|length==1'
F_NO_EARLY_DELETION='([.Rules[]|select(.ID=="archive-and-expire")|(.Expiration.Days - .Transitions[0].Days)]|.[0])>=90'

assert_jq_true() {
  local desc="$1" json="$2" filter="$3"
  if printf '%s' "$json" | jq -e "$filter" >/dev/null 2>&1; then
    ok "$desc"
  else
    bad "$desc"
  fi
}

assert_jq_false() {
  local desc="$1" json="$2" filter="$3"
  if printf '%s' "$json" | jq -e "$filter" >/dev/null 2>&1; then
    bad "$desc (unexpected match)"
  else
    ok "$desc"
  fi
}

assert_jq_true "Object Lock JSON is valid, Enabled, GOVERNANCE" "$LOCK_JSON" "$F_LOCK_GOVERNANCE"
assert_jq_true "Object Lock DefaultRetention.Days == 97" "$LOCK_JSON" "$F_LOCK_DAYS_97"
assert_jq_true "Lifecycle has single enabled archive-and-expire rule with empty Filter" "$LIFE_JSON" "$F_ARCHIVE_RULE"
assert_jq_true "Lifecycle transitions to GLACIER_IR at Day 7" "$LIFE_JSON" "$F_TRANSITION_7D_GIR"
assert_jq_true "Lifecycle expires current version at Day 97" "$LIFE_JSON" "$F_EXPIRATION_97"
assert_jq_true "Lifecycle expires noncurrent versions after 1 day" "$LIFE_JSON" "$F_NONCURRENT_1D"
assert_jq_true "Lifecycle omits NoncurrentVersionTransitions" "$LIFE_JSON" "$F_NO_NC_TRANSITION"
assert_jq_true "Lifecycle has dedicated cleanup-expired-delete-markers rule" "$LIFE_JSON" "$F_DELETE_MARKER_RULE"
assert_jq_true "Lifecycle aborts incomplete multipart uploads after 7 days" "$LIFE_JSON" "$F_MULTIPART_7D"
assert_jq_true "Lifecycle leaves >= 90 days in GLACIER_IR (no early-deletion fee)" "$LIFE_JSON" "$F_NO_EARLY_DELETION"

LOCK_DAYS="$(printf '%s' "$LOCK_JSON" | jq -r '.Rule.DefaultRetention.Days')"
EXPIRE_DAYS="$(printf '%s' "$LIFE_JSON" | jq -r '.Rules[]|select(.ID=="archive-and-expire")|.Expiration.Days')"
if [ "$LOCK_DAYS" = "$EXPIRE_DAYS" ]; then
  ok "Object Lock Days ($LOCK_DAYS) equals Lifecycle Expiration.Days ($EXPIRE_DAYS)"
else
  bad "Object Lock Days ($LOCK_DAYS) != Lifecycle Expiration.Days ($EXPIRE_DAYS)"
fi

# Negative fixtures: legacy 30d/90d/GLACIER policy + invalid combined ExpiredObjectDeleteMarker rule.
LEGACY_LOCK='{"ObjectLockEnabled":"Enabled","Rule":{"DefaultRetention":{"Mode":"GOVERNANCE","Days":30}}}'
LEGACY_LIFE='{
  "Rules": [
    {
      "ID": "archive-and-expire",
      "Status": "Enabled",
      "Filter": {},
      "Transitions": [{"Days": 30, "StorageClass": "GLACIER"}],
      "Expiration": {"Days": 90},
      "NoncurrentVersionTransitions": [{"NoncurrentDays": 30, "StorageClass": "GLACIER"}],
      "NoncurrentVersionExpiration": {"NoncurrentDays": 90}
    },
    {
      "ID": "abort-incomplete-multipart-uploads",
      "Status": "Enabled",
      "Filter": {},
      "AbortIncompleteMultipartUpload": {"DaysAfterInitiation": 7}
    }
  ]
}'
INVALID_COMBINED_DM='{
  "Rules": [
    {
      "ID": "cleanup-expired-delete-markers",
      "Status": "Enabled",
      "Filter": {},
      "Expiration": {"ExpiredObjectDeleteMarker": true},
      "NoncurrentVersionExpiration": {"NoncurrentDays": 1}
    }
  ]
}'
SHORT_GLACIER_LIFE='{
  "Rules": [
    {
      "ID": "archive-and-expire",
      "Status": "Enabled",
      "Filter": {},
      "Transitions": [{"Days": 7, "StorageClass": "GLACIER_IR"}],
      "Expiration": {"Days": 90},
      "NoncurrentVersionExpiration": {"NoncurrentDays": 1}
    }
  ]
}'

assert_jq_false "negative: legacy 30d lock trips 97d lock check" "$LEGACY_LOCK" "$F_LOCK_DAYS_97"
assert_jq_false "negative: legacy GLACIER transition trips GLACIER_IR 7d check" "$LEGACY_LIFE" "$F_TRANSITION_7D_GIR"
assert_jq_false "negative: legacy 90d expiration trips 97d check" "$LEGACY_LIFE" "$F_EXPIRATION_97"
assert_jq_false "negative: legacy 90d noncurrent trips 1d check" "$LEGACY_LIFE" "$F_NONCURRENT_1D"
assert_jq_false "negative: legacy NoncurrentVersionTransitions tripped" "$LEGACY_LIFE" "$F_NO_NC_TRANSITION"
assert_jq_false "negative: legacy missing delete-marker rule tripped" "$LEGACY_LIFE" "$F_DELETE_MARKER_RULE"
assert_jq_false "negative: legacy 90-30 < 90 trips early-deletion check" "$LEGACY_LIFE" "$F_NO_EARLY_DELETION"
assert_jq_false "negative: combined ExpiredObjectDeleteMarker + Noncurrent tripped" "$INVALID_COMBINED_DM" "$F_DELETE_MARKER_RULE"
assert_jq_false "negative: 90-7 < 90 trips early-deletion check" "$SHORT_GLACIER_LIFE" "$F_NO_EARLY_DELETION"

# ── B. setup-s3-backup.sh --update-retention integration tests (mock aws) ────
# $1 = mode (ok | absent | error | no_lock | lock_disabled | lock_put_fail)
# Remaining args passed directly to setup-s3-backup.sh.
# Echoes "<log-path> <out-path> <rc>".
run_update() {
  local mode="$1"
  shift
  local dir bin log out rc
  dir="$(mktemp -d "$TMP_ROOT/upd.XXXXXX")"
  bin="$dir/bin"
  log="$dir/aws.log"
  out="$dir/out.log"
  mkdir -p "$bin"
  cat > "$bin/aws" <<REC
#!/usr/bin/env bash
echo "\$*" >> "$log"
case "\$1 \$2" in
  "sts get-caller-identity")
    echo '{"Arn":"arn:aws:iam::123456789012:user/tester"}'
    ;;
  "s3api head-bucket")
    case "$mode" in
      absent) echo "An error occurred (404) when calling the HeadBucket operation: Not Found" >&2; exit 254 ;;
      error)  echo "An error occurred (403) when calling the HeadBucket operation: Forbidden" >&2; exit 254 ;;
      *)      exit 0 ;;
    esac
    ;;
  "s3api get-object-lock-configuration")
    case "$mode" in
      no_lock)
        echo "An error occurred (ObjectLockConfigurationNotFoundError) when calling the GetObjectLockConfiguration operation: Object Lock configuration does not exist for this bucket" >&2
        exit 254
        ;;
      lock_disabled)
        echo '{"ObjectLockConfiguration":{"ObjectLockEnabled":"Disabled"}}'
        ;;
      *)
        echo '{"ObjectLockConfiguration":{"ObjectLockEnabled":"Enabled","Rule":{"DefaultRetention":{"Mode":"GOVERNANCE","Days":30}}}}'
        ;;
    esac
    ;;
  "s3api put-object-lock-configuration")
    if [ "$mode" = "lock_put_fail" ]; then
      echo "An error occurred (AccessDenied) when calling the PutObjectLockConfiguration operation: Access Denied" >&2
      exit 254
    fi
    exit 0
    ;;
  "s3api put-bucket-lifecycle-configuration")
    exit 0
    ;;
  *)
    echo "UNEXPECTED_AWS_CALL: \$*" >&2
    exit 99
    ;;
esac
exit 0
REC
  chmod +x "$bin/aws"
  rc=0
  ( PATH="$bin:$PATH" bash "$SCRIPT" "$@" </dev/null >"$out" 2>&1 ) || rc=$?
  printf '%s %s %s' "$log" "$out" "$rc"
}

called() { [ -f "$1" ] && grep -qF -- "$2" "$1"; }
line_of() { grep -nF -- "$2" "$1" | head -1 | cut -d: -f1; }

# B1. Positive path via --bucket (no --server) + idempotent second run.
read -r log out rc <<< "$(run_update ok --update-retention --bucket wwang-fleet-backup --region us-west-2 --yes)"
[ "$rc" -eq 0 ] && ok "--update-retention --bucket succeeds without --server (rc=0)" \
  || bad "--update-retention --bucket failed (rc=$rc): $(cat "$out")"
called "$log" 'head-bucket --bucket wwang-fleet-backup --region us-west-2' \
  && ok "checks head-bucket with --region" || bad "missing head-bucket with --region"
called "$log" 'get-object-lock-configuration --bucket wwang-fleet-backup --region us-west-2' \
  && ok "checks get-object-lock-configuration with --region" || bad "missing get-object-lock-configuration"
l_head="$(line_of "$log" 's3api head-bucket')"
l_get="$(line_of "$log" 's3api get-object-lock-configuration')"
l_put_lock="$(line_of "$log" 's3api put-object-lock-configuration')"
l_put_life="$(line_of "$log" 's3api put-bucket-lifecycle-configuration')"
if [ -n "$l_head" ] && [ -n "$l_get" ] && [ -n "$l_put_lock" ] && [ -n "$l_put_life" ] \
   && [ "$l_head" -lt "$l_get" ] && [ "$l_get" -lt "$l_put_lock" ] && [ "$l_put_lock" -lt "$l_put_life" ]; then
  ok "exact call order: head-bucket -> get-object-lock -> put-object-lock -> put-lifecycle"
else
  bad "wrong call order (head=$l_head get=$l_get put_lock=$l_put_lock put_life=$l_put_life)"
fi
called "$log" '"Days": 97' && ok "put payloads contain 97-day retention" || bad "put payloads missing 97-day retention"
called "$log" '"StorageClass": "GLACIER_IR"' && ok "put lifecycle payload uses GLACIER_IR" || bad "put lifecycle payload missing GLACIER_IR"
called "$log" '"ExpiredObjectDeleteMarker": true' && ok "put lifecycle payload cleans expired delete markers" || bad "put lifecycle payload missing ExpiredObjectDeleteMarker"
for forbidden in create-bucket put-bucket-encryption put-public-access-block 'iam ' UNEXPECTED_AWS_CALL; do
  if called "$log" "$forbidden"; then
    bad "--update-retention unexpectedly called '$forbidden'"
  else
    ok "--update-retention never calls '$forbidden'"
  fi
done
grep -qi 'applies to new objects' "$out" && ok "output notes Object Lock default applies to new objects" \
  || bad "output missing note about Object Lock applying to new objects"

# Second run (idempotency check).
read -r log2 out2 rc2 <<< "$(run_update ok --update-retention --bucket wwang-fleet-backup --region us-west-2 --yes)"
[ "$rc2" -eq 0 ] && ok "--update-retention second run succeeds idempotently" \
  || bad "--update-retention second run failed (rc=$rc2): $(cat "$out2")"
called "$log2" 'put-bucket-lifecycle-configuration' && ok "second run re-applies lifecycle cleanly" \
  || bad "second run did not re-apply lifecycle"

# B2. Positive path via MIUOPS_BUCKET env var.
read -r log out rc <<< "$(MIUOPS_BUCKET=env-fleet-backup run_update ok --update-retention --region us-east-1 --yes)"
[ "$rc" -eq 0 ] && called "$log" 'put-object-lock-configuration --bucket env-fleet-backup --region us-east-1' \
  && ok "--update-retention honors MIUOPS_BUCKET and --region" \
  || bad "--update-retention with MIUOPS_BUCKET failed (rc=$rc): $(cat "$out")"

# B3. Fail-closed: absent bucket (404) -> never creates or puts.
read -r log out rc <<< "$(run_update absent --update-retention --bucket missing-bucket --region us-west-2 --yes)"
{ [ "$rc" -ne 0 ] && ! called "$log" create-bucket && ! called "$log" put-object-lock-configuration && ! called "$log" put-bucket-lifecycle-configuration && grep -qi 'refusing to create' "$out"; } \
  && ok "absent bucket (404) fails closed and refuses to create" \
  || bad "absent bucket did not fail closed (rc=$rc): $(cat "$out")"

# B4. Fail-closed: head-bucket 403/network error -> never puts.
read -r log out rc <<< "$(run_update error --update-retention --bucket locked-bucket --region us-west-2 --yes)"
{ [ "$rc" -ne 0 ] && ! called "$log" put-object-lock-configuration && ! called "$log" put-bucket-lifecycle-configuration; } \
  && ok "head-bucket 403 fails closed without modifying retention" \
  || bad "head-bucket 403 did not fail closed (rc=$rc)"

# B5. Fail-closed: Object Lock missing (NotFound error) -> never puts lock or lifecycle.
read -r log out rc <<< "$(run_update no_lock --update-retention --bucket unlocked-bucket --region us-west-2 --yes)"
{ [ "$rc" -ne 0 ] && ! called "$log" put-object-lock-configuration && ! called "$log" put-bucket-lifecycle-configuration && grep -qi 'Object Lock' "$out"; } \
  && ok "bucket without Object Lock fails closed before touching lifecycle" \
  || bad "bucket without Object Lock did not fail closed (rc=$rc): $(cat "$out")"

# B6. Fail-closed: ObjectLockEnabled != Enabled -> never puts lock or lifecycle.
read -r log out rc <<< "$(run_update lock_disabled --update-retention --bucket unlocked-bucket --region us-west-2 --yes)"
{ [ "$rc" -ne 0 ] && ! called "$log" put-object-lock-configuration && ! called "$log" put-bucket-lifecycle-configuration; } \
  && ok "ObjectLockEnabled=Disabled fails closed before touching lifecycle" \
  || bad "ObjectLockEnabled=Disabled did not fail closed (rc=$rc): $(cat "$out")"

# B7. Fail-closed ordering: put-object-lock failure stops BEFORE put-bucket-lifecycle.
read -r log out rc <<< "$(run_update lock_put_fail --update-retention --bucket wwang-fleet-backup --region us-west-2 --yes)"
{ [ "$rc" -ne 0 ] && called "$log" put-object-lock-configuration && ! called "$log" put-bucket-lifecycle-configuration; } \
  && ok "put-object-lock failure prevents put-bucket-lifecycle (atomic ordering)" \
  || bad "put-object-lock failure still ran lifecycle (rc=$rc)"

# B8. Fail-closed CLI / validation guards.
read -r log out rc <<< "$(run_update ok --update-retention --bucket wwang-fleet-backup --region us-west-2)"
{ [ "$rc" -ne 0 ] && ! called "$log" head-bucket && grep -qi 'Refusing to proceed' "$out"; } \
  && ok "non-interactive --update-retention without --yes fails closed" \
  || bad "non-interactive without --yes did not fail closed (rc=$rc): $(cat "$out")"

read -r log out rc <<< "$(run_update ok --update-retention --bucket wwang-fleet-backup --server web1 --yes)"
{ [ "$rc" -ne 0 ] && [ ! -s "$log" ] && grep -qi 'cannot be combined with --server' "$out"; } \
  && ok "--update-retention rejects --server before calling aws" \
  || bad "--update-retention did not reject --server (rc=$rc): $(cat "$out")"

read -r log out rc <<< "$(run_update ok --update-retention --bucket a-bucket --project b-proj --yes)"
{ [ "$rc" -ne 0 ] && [ ! -s "$log" ] && grep -qi 'mutually exclusive' "$out"; } \
  && ok "--bucket and --project are mutually exclusive" \
  || bad "--bucket + --project did not fail cleanly (rc=$rc): $(cat "$out")"

read -r log out rc <<< "$(run_update ok --update-retention --bucket 'BAD_BUCKET!' --region us-west-2 --yes)"
{ [ "$rc" -ne 0 ] && ! called "$log" head-bucket && grep -qi 'invalid bucket name' "$out"; } \
  && ok "invalid bucket name fails closed before s3api" \
  || bad "invalid bucket name did not fail closed (rc=$rc): $(cat "$out")"

read -r log out rc <<< "$(run_update ok --update-retention --bucket wwang-fleet-backup --region 'us_west;2' --yes)"
{ [ "$rc" -ne 0 ] && ! called "$log" head-bucket && grep -qi 'invalid AWS region' "$out"; } \
  && ok "invalid AWS region fails closed before s3api" \
  || bad "invalid AWS region did not fail closed (rc=$rc): $(cat "$out")"

for flag in --bucket --region --server --project; do
  read -r log out rc <<< "$(run_update ok "$flag")"
  { [ "$rc" -ne 0 ] && [ ! -s "$log" ] && grep -qi 'requires a value' "$out"; } \
    && ok "$flag without a value fails closed" \
    || bad "$flag without a value did not fail cleanly (rc=$rc): $(cat "$out")"
done

# ── C. `miuops backup-retention` CLI tests ───────────────────────────────────
run_cli_retention() {
  local gv="$1" hv="$2"
  shift 2
  local tool fleet rec err rc
  tool="$(mktemp -d "$TMP_ROOT/cli.XXXXXX")"
  fleet="$(mktemp -d "$TMP_ROOT/fleet.XXXXXX")"
  rec="$tool/rec"
  err="$tool/err"
  mkdir -p "$tool/scripts" "$fleet/fleet/group_vars" "$fleet/fleet/host_vars"
  [ -n "$gv" ] && printf '%s\n' "$gv" > "$fleet/fleet/group_vars/all.yml"
  [ -n "$hv" ] && printf '%s\n' "$hv" > "$fleet/fleet/host_vars/web1.yml"
  cat > "$tool/scripts/setup-s3-backup.sh" <<REC
#!/usr/bin/env bash
{ echo "BUCKET=\${MIUOPS_BUCKET:-<unset>}"; echo "FLEET_ROOT=\${MIUOPS_FLEET_ROOT:-<unset>}"; echo "ARGV=\$*"; } > "$rec"
exit 0
REC
  chmod +x "$tool/scripts/setup-s3-backup.sh"
  rc=0
  ( MIUOPS_TEST_SCRIPT_DIR="$tool" MIUOPS_FLEET_DIR="$fleet/fleet" \
      bash "$ROOT/miuops" backup-retention "$@" >/dev/null 2>"$err" ) || rc=$?
  if [ -f "$rec" ]; then
    printf 'RC=%s\n%s\n' "$rc" "$(cat "$rec")"
  else
    printf 'RC=%s\nNO_SCRIPT_CALL\n%s\n' "$rc" "$(cat "$err")"
  fi
}

# C1. Resolves from group_vars without --server, forwards --region/--yes, never passes --server or MIUOPS_FLEET_ROOT.
out="$(run_cli_retention 'backup_s3_bucket: fleet-bucket' '' --region us-west-2 --yes)"
{ printf '%s' "$out" | grep -q 'RC=0' \
  && printf '%s' "$out" | grep -q 'BUCKET=fleet-bucket' \
  && printf '%s' "$out" | grep -q 'FLEET_ROOT=<unset>' \
  && printf '%s' "$out" | grep -q 'ARGV=--update-retention --region us-west-2 --yes' \
  && ! printf '%s' "$out" | grep -q -- '--server'; } \
  && ok "miuops backup-retention resolves group_vars without --server and forwards flags" \
  || bad "miuops backup-retention group_vars path wrong: $out"

# C2. host_vars overrides group_vars when --server is passed; --server is NOT forwarded.
out="$(run_cli_retention 'backup_s3_bucket: fleet-bucket' 'backup_s3_bucket: host-bucket' --server web1 --yes)"
{ printf '%s' "$out" | grep -q 'RC=0' \
  && printf '%s' "$out" | grep -q 'BUCKET=host-bucket' \
  && printf '%s' "$out" | grep -q 'ARGV=--update-retention --yes' \
  && ! printf '%s' "$out" | grep -q -- '--server'; } \
  && ok "miuops backup-retention --server resolves host_vars override without forwarding --server" \
  || bad "miuops backup-retention --server path wrong: $out"

# C3. Unset bucket fails closed.
out="$(run_cli_retention '' '' --yes)"
{ printf '%s' "$out" | grep -q 'NO_SCRIPT_CALL' && ! printf '%s' "$out" | grep -q 'RC=0'; } \
  && ok "miuops backup-retention fails closed when no bucket is configured" \
  || bad "miuops backup-retention did not fail closed without bucket: $out"

# C4. Path traversal in --server fails closed.
out="$(run_cli_retention 'backup_s3_bucket: fleet-bucket' '' --server ../evil --yes)"
{ printf '%s' "$out" | grep -q 'NO_SCRIPT_CALL' && printf '%s' "$out" | grep -qi 'invalid server name'; } \
  && ok "miuops backup-retention rejects path traversal in --server" \
  || bad "miuops backup-retention did not reject '../evil': $out"

# C5. Unknown flag (--bucket) fails closed to preserve single-source-of-truth config.
out="$(run_cli_retention 'backup_s3_bucket: fleet-bucket' '' --bucket evil --yes)"
{ printf '%s' "$out" | grep -q 'NO_SCRIPT_CALL' && printf '%s' "$out" | grep -qi 'unknown argument'; } \
  && ok "miuops backup-retention rejects --bucket override flag" \
  || bad "miuops backup-retention did not reject --bucket: $out"

# ── D. Documentation drift guard ─────────────────────────────────────────────
for d in README.md roles/backup/README.md docs/ARCHITECTURE.md docs/DISASTER_RECOVERY.md docs/INSTALLATION.md; do
  if grep -qiE 'Governance,? 30 days|Glacier at 30 days|expire at 90' "$ROOT/$d"; then
    bad "$d still contains stale 30d/90d retention text"
  else
    ok "$d has no stale 30d/90d retention text"
  fi
  if grep -q '97' "$ROOT/$d"; then
    ok "$d references 97-day retention"
  else
    bad "$d missing 97-day retention reference"
  fi
done
for d in README.md roles/backup/README.md docs/DISASTER_RECOVERY.md docs/INSTALLATION.md; do
  if grep -qi 'Glacier Instant Retrieval' "$ROOT/$d"; then
    ok "$d documents Glacier Instant Retrieval"
  else
    bad "$d missing Glacier Instant Retrieval"
  fi
done

echo "== ${pass} passed, ${fail} failed =="
[ "$fail" -eq 0 ]
