#!/bin/sh
# Acceptance checks for the Tagline IDL, run by `make check` (Makefile).
# Usage: run_checks.sh CHECKER IDL_ROOT CASES MAPPING_DOC OPENAPI
#   1. every *.thrift under IDL_ROOT passes CHECKER (check_idl.awk);
#   2. every case in CASES ("#case MESSAGE" followed by IDL text) is rejected
#      with MESSAGE, proving each rule is enforced;
#   3. the declarations and mapping rows delivered so far are present;
#   4. every operation of the Pigeon OPENAPI snapshot has a mapping row.
set -u

checker=$1
root=$2
cases=$3
mapping=$4
openapi=$5
status=0
passes=0

fail() {
  echo "FAIL: $*"
  status=1
}

pass() {
  passes=$((passes + 1))
}

files=$(find "$root" -name '*.thrift' | LC_ALL=C sort)
if [ -z "$files" ]; then
  fail "no IDL files under $root"
  exit 1
fi

# shellcheck disable=SC2086 # word splitting of the file list is intended
if awk -f "$checker" $files; then
  for f in $files; do pass; done
else
  fail "IDL convention violations above"
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/idl-check.XXXXXX") || exit 1
trap 'rm -rf "$work"' EXIT

# Split the cases file: "#case MESSAGE" starts a case whose body follows.
awk -v dir="$work" '
  /^#case / {
    if (out != "") close(out)
    n++
    out = sprintf("%s/case%02d.thrift", dir, n)
    msg = substr($0, 7)
    print msg > (out ".expect")
    close(out ".expect")
    printf "" > out
    next
  }
  out != "" { print > out }
' "$cases"

count=0
for f in "$work"/case*.thrift; do
  [ -e "$f" ] || break
  count=$((count + 1))
  expect=$(cat "$f.expect")
  if out=$(awk -f "$checker" "$f" 2>&1); then
    fail "$f was accepted; expected rejection: $expect"
  elif printf '%s\n' "$out" | grep -F -- "$expect" >/dev/null; then
    pass
  else
    fail "$f rejected without '$expect'; got:"
    printf '%s\n' "$out"
  fi
done
if [ "$count" -eq 0 ]; then
  fail "no negative cases found in $cases"
fi

require() {
  file=$1
  shift
  for decl in "$@"; do
    if grep -F -x -- "$decl" "$file" >/dev/null; then
      pass
    else
      fail "$file lacks the line '$decl'"
    fi
  done
}

common="$root/v1/common.thrift"
system="$root/v1/system.thrift"

require "$common" \
  'namespace py tagline.rpc.v1' \
  'typedef string Eui64' \
  'typedef string Id' \
  'typedef i64 Timestamp' \
  'struct RequestContext {' \
  '  1: required string api_key' \
  '  2: optional string request_id' \
  '  3: optional string idempotency_key' \
  '  4: optional Id acting_tenant_id' \
  '  5: optional string traceparent' \
  '  6: optional string tracestate' \
  'struct PageRequest {' \
  '  1: optional i32 limit' \
  '  2: optional string cursor' \
  'exception Unauthenticated {' \
  'exception PermissionDenied {' \
  '  1: required string required_scope' \
  'exception InvalidArgument {' \
  'exception NotFound {' \
  'exception Conflict {' \
  '  2: optional Revision current_revision' \
  'exception ResourceInUse {' \
  '  1: required list<ResourceRef> dependents' \
  'exception Overloaded {' \
  '  1: required i64 retry_after_ms' \
  'exception Unavailable {'

require "$system" \
  'namespace py tagline.rpc.v1' \
  'include "common.thrift"' \
  'service SystemService {' \
  '  ServerInfo getServerInfo(1: common.RequestContext ctx)' \
  '  SystemStatus status(1: common.RequestContext ctx)' \
  '  1: required string api_version' \
  '  2: required list<string> feature_flags' \
  '  3: required common.Timestamp server_time' \
  '  4: required ComponentHealth storage' \
  '  5: required ComponentHealth join_service' \
  '  6: required list<ListenerHealth> listeners' \
  '  10: optional StatusMetrics metrics'

tenancy="$root/v1/tenancy.thrift"

require "$tenancy" \
  'namespace py tagline.rpc.v1' \
  'include "common.thrift"' \
  'service TenantService {' \
  '  TenantPage listTenants(1: common.RequestContext ctx,' \
  '  Tenant getTenant(1: common.RequestContext ctx, 2: common.Id tenant_id)' \
  '  Tenant updateTenant(1: common.RequestContext ctx,' \
  '  void deleteTenant(1: common.RequestContext ctx, 2: common.Id tenant_id)' \
  '  TenantBootstrapResult bootstrap(1: common.RequestContext ctx,' \
  'struct TenantBootstrap {' \
  '  3: required common.Eui64 gateway_eui' \
  '  6: required common.Id device_profile_id' \
  'service UserService {' \
  '  UserPage listUsers(1: common.RequestContext ctx, 2: common.PageRequest page)' \
  '  User getUser(1: common.RequestContext ctx, 2: common.Id user_id)' \
  '  User createUser(1: common.RequestContext ctx, 2: UserCreate user)' \
  '  User updateUser(1: common.RequestContext ctx,' \
  '  void deleteUser(1: common.RequestContext ctx, 2: common.Id user_id)' \
  '  3: required string password' \
  '  3: optional string password' \
  '  5: required list<string> roles' \
  'service ApiKeyService {' \
  '  ApiKeyPage listApiKeys(1: common.RequestContext ctx,' \
  '  ApiKey getApiKey(1: common.RequestContext ctx, 2: common.Id key_id)' \
  '  CreatedApiKey createApiKey(1: common.RequestContext ctx,' \
  '  void revokeApiKey(1: common.RequestContext ctx, 2: common.Id key_id)' \
  'struct CreatedApiKey {' \
  '  1: required ApiKey key' \
  '  2: required string secret'

# Updates carry expected_revision (ADR-0006 §10.2).
for m in updateTenant updateUser; do
  if grep -A 3 -- " $m(" "$tenancy" |
    grep -F -- '3: common.Revision expected_revision,' >/dev/null; then
    pass
  else
    fail "$tenancy: $m lacks 3: common.Revision expected_revision"
  fi
done

# Write-only secrets never appear on output structs: no password field
# outside UserCreate/UserUpdate, and `secret` only in CreatedApiKey.
leaks=$(awk '
  /^(struct|exception) [A-Za-z_]+ \{$/ { block = $2; next }
  /^\}$/ { block = ""; next }
  block != "" && /^ *[0-9]+: (required|optional) [^ ]+ password$/ &&
    block != "UserCreate" && block != "UserUpdate" { print block ".password" }
  block != "" && /^ *[0-9]+: (required|optional) [^ ]+ [a-z_]*secret$/ &&
    block != "CreatedApiKey" { print block "." $NF }
' "$tenancy")
if [ -z "$leaks" ]; then
  pass
else
  fail "$tenancy exposes write-only secrets in: $leaks"
fi

require "$common" \
  'typedef string DevAddr'

network="$root/v1/network.thrift"
devices="$root/v1/devices.thrift"

require "$network" \
  'namespace py tagline.rpc.v1' \
  'include "common.thrift"' \
  'service NetworkPolicyService {' \
  '  NetworkPolicyPage listNetworkPolicies(1: common.RequestContext ctx,' \
  '  NetworkPolicy getNetworkPolicy(1: common.RequestContext ctx,' \
  '  NetworkPolicy createNetworkPolicy(1: common.RequestContext ctx,' \
  '  NetworkPolicy updateNetworkPolicy(1: common.RequestContext ctx,' \
  '  void deleteNetworkPolicy(1: common.RequestContext ctx,' \
  'service AreaService {' \
  '  AreaPage listAreas(1: common.RequestContext ctx, 2: common.PageRequest page)' \
  '  Area getArea(1: common.RequestContext ctx, 2: common.Id area_id)' \
  '  Area createArea(1: common.RequestContext ctx, 2: AreaWrite area)' \
  '  Area updateArea(1: common.RequestContext ctx,' \
  '  void deleteArea(1: common.RequestContext ctx, 2: common.Id area_id)' \
  'service GatewayService {' \
  '  GatewayPage listGateways(1: common.RequestContext ctx,' \
  '  Gateway getGateway(1: common.RequestContext ctx,' \
  '  Gateway createGateway(1: common.RequestContext ctx,' \
  '  Gateway updateGateway(1: common.RequestContext ctx,' \
  '  void deleteGateway(1: common.RequestContext ctx,' \
  'struct GatewayStatus {' \
  '  16: optional GatewayStatus status' \
  '  4: required string net_id'

require "$devices" \
  'namespace py tagline.rpc.v1' \
  'include "common.thrift"' \
  'service DeviceGroupService {' \
  '  DeviceGroupPage listDeviceGroups(1: common.RequestContext ctx,' \
  '  DeviceGroup getDeviceGroup(1: common.RequestContext ctx,' \
  '  DeviceGroup createDeviceGroup(1: common.RequestContext ctx,' \
  '  DeviceGroup updateDeviceGroup(1: common.RequestContext ctx,' \
  '  void deleteDeviceGroup(1: common.RequestContext ctx,' \
  'service DeviceProfileService {' \
  '  DeviceProfilePage listDeviceProfiles(1: common.RequestContext ctx,' \
  '  DeviceProfile getDeviceProfile(1: common.RequestContext ctx,' \
  '  DeviceProfile createDeviceProfile(1: common.RequestContext ctx,' \
  '  void deleteDeviceProfile(1: common.RequestContext ctx,' \
  '  14: optional common.Timestamp published_at' \
  'service DeviceService {' \
  '  DevicePage listDevices(1: common.RequestContext ctx,' \
  '  Device getDevice(1: common.RequestContext ctx, 2: common.Eui64 dev_eui)' \
  '  Device createDevice(1: common.RequestContext ctx, 2: DeviceCreate device)' \
  '  Device updateDevice(1: common.RequestContext ctx,' \
  '  void deleteDevice(1: common.RequestContext ctx, 2: common.Eui64 dev_eui)' \
  '  DeviceSession getDeviceSession(1: common.RequestContext ctx,' \
  'struct DeviceCreate {' \
  '  6: required binary app_key' \
  '  8: required bool app_key_configured' \
  'struct DeviceSession {' \
  '  4: required common.DevAddr dev_addr' \
  '  5: required i64 fcnt_up' \
  '  6: required i64 n_fcnt_down' \
  '  7: required i64 a_fcnt_down' \
  '  8: required i64 conf_fcnt' \
  '  9: optional common.Timestamp last_seen_at'

# Published device-profile revisions are immutable: no update method.
if grep -E '^ +[A-Za-z.]+ updateDeviceProfile\(' "$devices" >/dev/null; then
  fail "$devices: DeviceProfileService must not have updateDeviceProfile"
else
  pass
fi

# Secrets and LoRaWAN state across every public (v1) file:
#   - `app_key` only as the write-only input DeviceCreate.app_key;
#   - no session key, nonce or join-credential field anywhere;
#   - counters and observed gateway status never in input structs
#     (names ending in Create, Update or Write).
v1_files=$(find "$root/v1" -name '*.thrift' | LC_ALL=C sort)
# shellcheck disable=SC2086 # word splitting of the file list is intended
state_leaks=$(awk '
  /^(struct|exception) [A-Za-z_]+ \{$/ { block = $2; next }
  /^\}$/ { block = ""; next }
  block != "" && /^ *[0-9]+: (required|optional) / {
    field = $NF
    if (field ~ /app_key$/ && field != "app_key_configured" &&
        block != "DeviceCreate")
      print FILENAME ": " block "." field " (AppKey outside DeviceCreate)"
    if (field ~ /(s_key|session_key|s_int_key|s_enc_key|nonce|credential_ref)$/)
      print FILENAME ": " block "." field " (session key, nonce or credential)"
    if (block ~ /(Create|Update|Write)$/ &&
        field ~ /^(fcnt_up|n_fcnt_down|a_fcnt_down|conf_fcnt|version|status|activation_id|dev_addr|packets_received|packets_transmitted|tx_failures|last_seen_at|remote_endpoint)$/)
      print FILENAME ": " block "." field " (read-only state in an input)"
  }
' $v1_files)
if [ -z "$state_leaks" ]; then
  pass
else
  fail "secret or read-only state exposed:"
  printf '%s\n' "$state_leaks"
fi

require_row() {
  if grep -F -- "$1" "$mapping" >/dev/null; then
    pass
  else
    fail "$mapping lacks the row starting '$1'"
  fi
}

require_row '| `GET /system/status` | `SystemService.status` |'
require_row '| `GET /tenants` | `TenantService.listTenants` |'
require_row '| `POST /tenants` | `TenantService.bootstrap` |'
require_row '| `POST /v1/internal/tenants/provision` | `TenantService.bootstrap` |'
require_row '| `GET /tenants/{tenantId}` | `TenantService.getTenant` |'
require_row '| `PUT /tenants/{tenantId}` | `TenantService.updateTenant` |'
require_row '| `DELETE /tenants/{tenantId}` | `TenantService.deleteTenant` |'
require_row '| `GET /users` | `UserService.listUsers` |'
require_row '| `POST /users` | `UserService.createUser` |'
require_row '| `GET /users/{id}` | `UserService.getUser` |'
require_row '| `PUT /users/{id}` | `UserService.updateUser` |'
require_row '| `DELETE /users/{id}` | `UserService.deleteUser` |'
require_row '| `GET /api-keys` | `ApiKeyService.listApiKeys` |'
require_row '| `POST /api-keys` | `ApiKeyService.createApiKey` |'
require_row '| `GET /api-keys/{id}` | `ApiKeyService.getApiKey` |'
require_row '| `DELETE /api-keys/{id}` | `ApiKeyService.revokeApiKey` |'
require_row '| `GET /network-policies` | `NetworkPolicyService.listNetworkPolicies` |'
require_row '| `POST /network-policies` | `NetworkPolicyService.createNetworkPolicy` |'
require_row '| `GET /network-policies/{id}` | `NetworkPolicyService.getNetworkPolicy` |'
require_row '| `PUT /network-policies/{id}` | `NetworkPolicyService.updateNetworkPolicy` |'
require_row '| `DELETE /network-policies/{id}` | `NetworkPolicyService.deleteNetworkPolicy` |'
require_row '| `GET /areas` | `AreaService.listAreas` |'
require_row '| `POST /areas` | `AreaService.createArea` |'
require_row '| `GET /areas/{id}` | `AreaService.getArea` |'
require_row '| `PUT /areas/{id}` | `AreaService.updateArea` |'
require_row '| `DELETE /areas/{id}` | `AreaService.deleteArea` |'
require_row '| `GET /gateways` | `GatewayService.listGateways` |'
require_row '| `POST /gateways` | `GatewayService.createGateway` |'
require_row '| `GET /gateways/{gatewayEui}` | `GatewayService.getGateway` |'
require_row '| `PUT /gateways/{gatewayEui}` | `GatewayService.updateGateway` |'
require_row '| `DELETE /gateways/{gatewayEui}` | `GatewayService.deleteGateway` |'
require_row '| `GET /device-groups` | `DeviceGroupService.listDeviceGroups` |'
require_row '| `POST /device-groups` | `DeviceGroupService.createDeviceGroup` |'
require_row '| `GET /device-groups/{id}` | `DeviceGroupService.getDeviceGroup` |'
require_row '| `PUT /device-groups/{id}` | `DeviceGroupService.updateDeviceGroup` |'
require_row '| `DELETE /device-groups/{id}` | `DeviceGroupService.deleteDeviceGroup` |'
require_row '| `GET /device-profiles` | `DeviceProfileService.listDeviceProfiles` |'
require_row '| `POST /device-profiles` | `DeviceProfileService.createDeviceProfile` |'
require_row '| `GET /device-profiles/{id}` | `DeviceProfileService.getDeviceProfile` |'
require_row '| `DELETE /device-profiles/{id}` | `DeviceProfileService.deleteDeviceProfile` |'
require_row '| `GET /devices` | `DeviceService.listDevices` |'
require_row '| `POST /devices` | `DeviceService.createDevice` |'
require_row '| `GET /devices/{devEui}` | `DeviceService.getDevice` |'
require_row '| `PUT /devices/{devEui}` | `DeviceService.updateDevice` |'
require_row '| `DELETE /devices/{devEui}` | `DeviceService.deleteDevice` |'
require_row '| `GET /devices/{devEui}/session` | `DeviceService.getDeviceSession` |'

applications="$root/v1/applications.thrift"
traffic="$root/v1/traffic.thrift"

require "$applications" \
  'namespace py tagline.rpc.v1' \
  'include "common.thrift"' \
  'service ApplicationService {' \
  '  ApplicationPage listApplications(1: common.RequestContext ctx,' \
  '  Application getApplication(1: common.RequestContext ctx,' \
  '  Application createApplication(1: common.RequestContext ctx,' \
  '  Application updateApplication(1: common.RequestContext ctx,' \
  '  void deleteApplication(1: common.RequestContext ctx,'

require "$traffic" \
  'namespace py tagline.rpc.v1' \
  'include "common.thrift"' \
  'service UplinkService {' \
  '  UplinkPage listUplinks(1: common.RequestContext ctx,' \
  '  Uplink getUplink(1: common.RequestContext ctx, 2: common.Id uplink_id)' \
  '  14: required list<UplinkReception> receptions' \
  'service DownlinkService {' \
  '  Downlink enqueueDownlink(1: common.RequestContext ctx,' \
  '  DownlinkPage listDownlinks(1: common.RequestContext ctx,' \
  '  Downlink getDownlink(1: common.RequestContext ctx,' \
  '  Downlink cancelDownlink(1: common.RequestContext ctx,' \
  '  14: required list<DownlinkAttempt> attempts' \
  'service EventService {' \
  '  EventBatch poll(1: common.RequestContext ctx,' \
  '                  2: string after_cursor,' \
  '                  3: i32 max_events,' \
  '                  4: i32 wait_ms)' \
  '  AuditEventPage listEvents(1: common.RequestContext ctx,' \
  'struct Event {' \
  '  3: required EventType event_type' \
  '  APPLICATION_UPLINK = 1' \
  '  20: optional UplinkEventData uplink'

# Enums mirror Pigeon's CHECK constraints value for value (in order).
require_enum() {
  file=$1
  enum=$2
  expected=$3
  got=$(awk -v e="enum $enum {" '
    $0 == e { inside = 1; next }
    inside && /^\}$/ { exit }
    inside && /^ *[A-Z][A-Z0-9_]* = [0-9]+$/ {
      sub(/^ */, ""); sub(/ = .*/, "")
      if ($0 != "UNKNOWN") { printf "%s%s", sep, $0; sep = " " }
    }
  ' "$file")
  if [ "$got" = "$expected" ]; then
    pass
  else
    fail "$file: enum $enum is '$got', expected '$expected'"
  fi
}

require_enum "$traffic" DownlinkStatus \
  'QUEUED CLAIMED SCHEDULED SENT ACKNOWLEDGED FAILED EXPIRED CANCELLED'
require_enum "$traffic" DownlinkAttemptStatus \
  'PLANNED SUBMITTED ACCEPTED REJECTED TIMEOUT'
require_enum "$traffic" DownlinkPriority 'NORMAL HIGH'
require_enum "$traffic" AuditResult 'SUCCESS DENIED INVALID CONFLICT FAILED'
require_enum "$traffic" AuditCategory 'AUDIT'

# Fields of a struct (block NAME), one "N: required|optional TYPE name" per
# line, as a space-separated list of names.
struct_fields() {
  awk -v s="struct $2 {" '
    $0 == s { inside = 1; next }
    inside && /^\}$/ { exit }
    inside && /^ *[0-9]+: (required|optional) / { printf "%s%s", sep, $NF; sep = " " }
  ' "$1"
}

# Slice 5 contract: join RPCs and tenant-scoped inputs, plus the exact
# placement and binary types of root and session keys.
join="$root/internal/join.thrift"
require "$join" \
  'namespace py tagline.rpc.internal' \
  'service JoinService {' \
  '  JoinAccepted handleJoinRequest(1: RequestContext ctx,' \
  '                                 2: JoinRequest request)' \
  '  Credential prepareCredential(1: RequestContext ctx,' \
  '                               2: CredentialPrepare credential)' \
  '  Credential activateCredential(1: RequestContext ctx,' \
  '                                2: Id tenant_id,' \
  '  void deleteCredential(1: RequestContext ctx,' \
  '                        2: Id tenant_id,' \
  '  HandoffState recordHandoffOutcome(1: RequestContext ctx,' \
  '                                    2: HandoffOutcome outcome)' \
  '  PendingHandoffPage listPendingHandoffs(1: RequestContext ctx,' \
  '                                         2: PageRequest page)' \
  '  JoinHealth health(1: RequestContext ctx)'
require_enum "$join" HandoffStatus 'PLANNED SUBMITTED ACCEPTED REJECTED TIMEOUT'

require_fields() {
  actual=$(struct_fields "$1" "$2")
  if [ "$actual" = "$3" ]; then pass; else
    fail "$1: $2 fields '$actual', expected '$3'"
  fi
}

require_fields "$join" RequestContext 'request_id traceparent tracestate'
require_fields "$join" JoinRequest \
  'tenant_id dev_eui join_eui credential_ref phy_payload rx1_plan allocation correlation_id'
require_fields "$join" JoinAccepted \
  'phy_payload activation_id dev_addr nwk_s_key app_s_key handoff_id next_nwk_addr replayed'
require_fields "$join" CredentialPrepare 'tenant_id dev_eui join_eui app_key'
require_fields "$join" HandoffOutcome 'tenant_id handoff_id status tx_ack_code'
require_fields "$join" HandoffState 'handoff_id status applied'
require_fields "$join" PendingHandoffPage 'handoffs next_cursor'

keys=$(awk '
  /^(struct|exception) [A-Za-z_]+ \{$/ { block = $2 }
  /^\}$/ { block = "" }
  !/^ *\/\// && / (app_key|nwk_s_key|app_s_key|api_key)([ ,)]|$)/ {
    sub(/^ +/, "")
    print block " " $0
  }
' "$join")
expected_keys='JoinAccepted 4: required binary nwk_s_key
JoinAccepted 5: required binary app_s_key
CredentialPrepare 4: required binary app_key'
if [ "$keys" = "$expected_keys" ]; then pass; else
  fail "$join: unexpected key declarations: $keys"
fi
if grep -E '^(include |[^/]*Unauthenticated)' "$join" >/dev/null; then
  fail "$join: unexpected include or API-key authentication exception"
else
  pass
fi

# Pigeon downlink_attempts fields exposed by DownlinkAttempt (migrations 001
# and 007, without phy_payload and deadline_monotonic_ms), plus Station, GPS
# and immediate timing.
got=$(struct_fields "$traffic" DownlinkAttempt)
want='attempt gateway_eui rx_window concentrator_tmst frequency_hz data_rate coding_rate power_dbm status tx_ack_code created_at completed_at station_xtime station_rctx rx_delay_s gps_time_us immediate'
if [ "$got" = "$want" ]; then pass; else
  fail "$traffic: DownlinkAttempt fields '$got', expected '$want'"
fi

# application.uplink v1 (Pigeon LID-008): every field is carried by Event
# or UplinkEventData (payload_base64 -> payload, device_id = dev_eui).
lid008=$(struct_fields "$traffic" Event; echo; struct_fields "$traffic" UplinkEventData; echo; struct_fields "$traffic" ReceptionSummary)
for f in version event_type event_id correlation_id tenant_id application_id \
  dev_eui activation_id dev_addr fcnt_up fport payload received_at \
  best_reception gateway_eui rssi snr frequency_hz data_rate; do
  if printf ' %s ' $lid008 | grep -F -- " $f " >/dev/null; then pass; else
    fail "$traffic: LID-008 field $f missing from Event/UplinkEventData"
  fi
done

# Only CreatedApiKey may expose a secret. Internal references and hashes
# must stay out of v1.
# shellcheck disable=SC2086 # word splitting of the file list is intended
secret_leaks=$(awk '
  /^(struct|exception) [A-Za-z_]+ \{$/ { block = $2; next }
  /^\}$/ { block = ""; next }
  block != "" && /^ *[0-9]+: (required|optional) / {
    f = $NF
    if (f == "secret_ref" || f == "secret_hash")
      print FILENAME ": " block "." f
    if (f == "secret" && block != "CreatedApiKey")
      print FILENAME ": " block "." f
  }
' $v1_files)
if [ -z "$secret_leaks" ]; then
  pass
else
  fail "write-only secret exposed:"
  printf '%s\n' "$secret_leaks"
fi

# Slice 4 rows, listed explicitly so the intended method is checked too.
require_row '| `GET /applications` | `ApplicationService.listApplications` |'
require_row '| `POST /applications` | `ApplicationService.createApplication` |'
require_row '| `GET /applications/{id}` | `ApplicationService.getApplication` |'
require_row '| `PUT /applications/{id}` | `ApplicationService.updateApplication` |'
require_row '| `DELETE /applications/{id}` | `ApplicationService.deleteApplication` |'
require_row '| `GET /integrations` | not mapped (ADR-0009) |'
require_row '| `POST /integrations` | not mapped (ADR-0009) |'
require_row '| `GET /integrations/{id}` | not mapped (ADR-0009) |'
require_row '| `PUT /integrations/{id}` | not mapped (ADR-0009) |'
require_row '| `DELETE /integrations/{id}` | not mapped (ADR-0009) |'
require_row '| `GET /uplinks` | `UplinkService.listUplinks` |'
require_row '| `GET /uplinks/{id}` | `UplinkService.getUplink` |'
require_row '| `GET /downlinks` | `DownlinkService.listDownlinks` |'
require_row '| `POST /downlinks` | `DownlinkService.enqueueDownlink` |'
require_row '| `POST /tenants/{tenantId}/devices/{devEui}/downlinks` | `DownlinkService.enqueueDownlink` |'
require_row '| `GET /downlinks/{id}` | `DownlinkService.getDownlink` |'
require_row '| `DELETE /downlinks/{id}` | `DownlinkService.cancelDownlink` |'
require_row '| `GET /events` | `EventService.listEvents` |'
require_row '| — (new) | `EventService.poll` |'

# Completeness: every path + verb of the Pigeon openapi.yaml snapshot
# (read-only reference material) needs a row. Its target may be a method
# or a documented omission such as "not mapped (ADR-0009)".
if [ -f "$openapi" ]; then
  ops=$(awk '
    /^paths:/ { inside = 1; next }
    /^components:/ { inside = 0 }
    inside && /^  \/[^:]*:/ { p = $1; sub(/:$/, "", p); next }
    inside && /^    (get|post|put|delete|patch):/ {
      v = $1; sub(/:$/, "", v); print toupper(v) " " p
    }
  ' "$openapi")
  n_ops=0
  while IFS= read -r op; do
    [ -n "$op" ] || continue
    n_ops=$((n_ops + 1))
    if grep -F -- "| \`$op\` |" "$mapping" >/dev/null; then pass; else
      fail "$mapping has no row for OpenAPI operation $op"
    fi
  done <<EOF
$ops
EOF
  if [ "$n_ops" -lt 50 ]; then
    fail "found only $n_ops OpenAPI operations in $openapi"
  fi
else
  fail "Pigeon OpenAPI snapshot not found at $openapi"
fi

# Silent on success, like the other test suites; summarize on failure.
if [ "$status" -ne 0 ]; then
  echo "$passes IDL checks passed, some failed (see FAIL lines)"
fi
exit $status
