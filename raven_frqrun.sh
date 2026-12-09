#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat >&2 <<'EOF'
Usage:
  ./run-fpga.sh RQ_BASE TARGET REMOTE_BITFILE_DIR REMOTE_ELF ZIP_NAME CONSOLE_UART [TIMEOUT_S] [PIPELINE]

Example:
  ./run-fpga.sh \
    http://<backend-host>:8000 \
    <target-from-RQ> \
    /mips/sw_platform/raven/work_share/bitfiles/CL5140072_m8500 \
    mbadve@de02arcdev2.pyrenees.internal:/SCRATCH/mbadve/swp-sdk-raven/applications/dhrystone/build/dhrystone.elf \
    CL5140072_m8500_1corvi_1Core_4VC_32K_25MHz_1x1_vu9p.zip \
    /dev/<console-port> \
    30 \
    raven_4H_00_NEW
EOF
  exit 2
}

(( $# >= 6 && $# <= 8 )) || usage
RQ_BASE=${1%/}
TARGET=$2
BIT_SOURCE=${3%/}
ELF_SOURCE=$4
ZIP_NAME=$5
CONSOLE_UART=$6
TIMEOUT_S=${7:-120}
PIPELINE_NAME=${8:-raven_4H_00_NEW}
RQ_USER=$(whoami)

[[ $RQ_BASE == http://* || $RQ_BASE == https://* ]] ||
  { echo "Give the backend URL, including http:// or https://." >&2; exit 2; }
[[ $ZIP_NAME == *.zip && $ZIP_NAME != */* ]] ||
  { echo "ZIP_NAME must be a .zip filename, not a path." >&2; exit 2; }
[[ $TIMEOUT_S =~ ^[0-9]+$ ]] || { echo "TIMEOUT_S must be an integer." >&2; exit 2; }
(( ${#RQ_USER} >= 1 && ${#RQ_USER} <= 64 )) ||
  { echo "Login name must be 1–64 characters." >&2; exit 2; }

for cmd in curl jq scp zip sha256sum; do
  command -v "$cmd" >/dev/null || { echo "Missing: $cmd" >&2; exit 2; }
done

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
auth=(-H "X-FPGA-User: $RQ_USER")

get() {
  curl --fail --silent --show-error --max-time 30 \
    "${auth[@]}" "$RQ_BASE$1"
}
post_json() {
  curl --fail --silent --show-error --max-time "${3:-60}" \
    "${auth[@]}" -H 'Content-Type: application/json' \
    -d "$2" "$RQ_BASE$1"
}

echo "Checking RQ backend: $RQ_BASE"
get /healthz >"$work/health.json" ||
  { echo "Backend unavailable. Check the URL or arrange an SSH tunnel; do not guess another server." >&2; exit 1; }
get /api/targets >"$work/targets.json"
get /api/agents >"$work/agents.json"
get /api/fpgas >"$work/fpgas.json"
get /api/queue >"$work/queue.json"
get /api/bitstreams >"$work/bitstreams-before.json"
get /api/designs >"$work/designs.json"
get /api/pipelines >"$work/pipelines.json"
get /api/uart/ports >"$work/ports.json"
get "/api/targets/$(jq -rn --arg x "$TARGET" '$x|@uri')/descriptor" >"$work/descriptor.json"

target_info=$(jq -cer --arg t "$TARGET" '.[] | select(.target == $t)' "$work/targets.json") ||
  { echo "Target not found. Available targets:" >&2; jq -r '.[].target' "$work/targets.json" >&2; exit 1; }
agent=$(jq -r '.agent' <<<"$target_info")
[[ $(jq -r '.agent_connected' <<<"$target_info") == true ]] ||
  { echo "Target agent is disconnected; do not submit another job." >&2; exit 1; }
[[ $(jq -r --arg a "$agent" '.[] | select(.id == $a) | .offline' "$work/agents.json") != true ]] ||
  { echo "This is a dry/simulated target, not real hardware." >&2; exit 1; }

fpga=$(jq -cer --arg t "$TARGET" '.[] | select(.target == $t)' "$work/fpgas.json") ||
  { echo "Target is not an FPGA in /api/fpgas." >&2; exit 1; }
[[ $(jq -r '.connected' <<<"$fpga") == true ]] ||
  { echo "FPGA is disconnected." >&2; exit 1; }
if jq -e '.unhealthy == true or .external_lock == true' "$work/health.json" >/dev/null; then
  echo "Backend reports unhealthy or externally locked hardware; stopping." >&2
  exit 1
fi

# Check the selected target's worker when per-target health is present.
if jq -e --arg t "$TARGET" \
  '[.workers // {} | .. | objects |
    select(.target? == $t or .name? == $t) |
    select(.unhealthy == true or .externally_locked == true or .connected == false)] |
   length > 0' "$work/health.json" >/dev/null; then
  echo "Target is unhealthy, locked, or disconnected; stopping." >&2
  exit 1
fi

fpga_info=$(get "/api/fpga?target=$(jq -rn --arg x "$TARGET" '$x|@uri')")
if jq -e '.design_sync == false' <<<"$fpga" >/dev/null; then
  echo "Live FPGA design does not match the stored design; stopping." >&2
  exit 1
fi
if [[ $(jq -r '.control_action // empty' <<<"$fpga_info") != "" ]]; then
  echo "A target control action is already underway; stopping." >&2
  exit 1
fi

jq -e --arg a "$agent" --arg p "$CONSOLE_UART" \
  'any(.[]; .agent == $a and .device == $p)' "$work/ports.json" >/dev/null ||
  { echo "Console UART $CONSOLE_UART is not reported by target agent $agent." >&2; exit 1; }

echo "Target: $TARGET (agent: $agent)"
echo "Console UART: $CONSOLE_UART"
echo "Current FPGA and queue:"
jq '{target, programmed, bitfile, busy, active_job, queued, design_sync, design_sync_reason}' <<<"$fpga"
cat "$work/queue.json" | jq '{actives, queued}'

read -r -p "Is '$RQ_USER' your RQ identity, and is this the correct target/UART? [y/N] " answer
[[ $answer == [yY] ]] || exit 1

echo "Copying bitfile directory and ELF..."
scp -r "$BIT_SOURCE" "$work/"
scp "$ELF_SOURCE" "$work/benchmark.elf"
bitdir=$(basename "$BIT_SOURCE")
[[ -d $work/$bitdir ]] || { echo "Copied bitfile directory not found." >&2; exit 1; }
(cd "$work" && zip -qr "$ZIP_NAME" "$bitdir")

echo "Uploading bitstream ZIP..."
curl --fail --silent --show-error --max-time 300 \
  "${auth[@]}" -F "file=@$work/$ZIP_NAME" \
  "$RQ_BASE/api/bitstreams" >"$work/bitstream-upload.json"
get /api/bitstreams >"$work/bitstreams-after.json"

# Resolve the uploaded ZIP to the server's own bit_path/ltx_path.
# Stop rather than picking arbitrarily if the catalog has ambiguous matches.
matches=$(jq --arg name "$ZIP_NAME" \
  '[.[] | select((.bit_path // "" | split("/")[-1]) == $name)]' \
  "$work/bitstreams-after.json")
if [[ $(jq 'length' <<<"$matches") != 1 ]]; then
  echo "Cannot uniquely identify uploaded bitstream by ZIP filename." >&2
  echo "Upload response:" >&2
  cat "$work/bitstream-upload.json" >&2
  echo >&2
  echo "Check /api/bitstreams; no job has been submitted." >&2
  exit 1
fi
bitfile=$(jq -r '.[0].bit_path' <<<"$matches")
probefile=$(jq -r '.[0].ltx_path // empty' <<<"$matches")

if [[ $(jq -r '.programmed' <<<"$fpga") != true ||
      $(jq -r '.bitfile // empty' <<<"$fpga") != "$bitfile" ]]; then
  echo "Programming $TARGET will replace its current design with:"
  echo "  $bitfile"
  if jq -e '.busy == true or (.active_job != null) or
             (if (.queued | type) == "array" then (.queued | length) > 0
              elif (.queued | type) == "number" then .queued > 0
              else false end)' <<<"$fpga" >/dev/null; then
    echo "WARNING: This target reports an active or queued job. Programming may affect another user's work."
  fi
  read -r -p "Do you approve programming this shared FPGA? [y/N] " answer
  [[ $answer == [yY] ]] || { echo "Stopped before programming or submitting."; exit 0; }

  program_body=$(jq -nc \
    --arg bit "$bitfile" --arg ltx "$probefile" --arg target "$TARGET" \
    '{bitfile:$bit, probefile:$ltx, target:$target}')
  post_json /api/fpga/program "$program_body" 3900 >"$work/program-result.json"

  fpga=$(get /api/fpgas | jq -cer --arg t "$TARGET" '.[] | select(.target == $t)')
  [[ $(jq -r '.programmed' <<<"$fpga") == true &&
     $(jq -r '.bitfile' <<<"$fpga") == "$bitfile" ]] ||
    { echo "Programming did not verify. Check /api/fpga before doing anything else." >&2; exit 1; }
  get "/api/activity?target=$(jq -rn --arg x "$TARGET" '$x|@uri')" >"$work/activity.json"
  echo "Programming completed; check activity if you need its audit record."
fi

# Use the named saved pipeline or design, but never silently choose between both.
pipeline=$(jq -nc --slurpfile saved "$work/pipelines.json" \
  --slurpfile designs "$work/designs.json" --arg n "$PIPELINE_NAME" \
  '[$saved[0][] | select(.name == $n)] +
   [$designs[0][] | select(.name == $n and .backend != "zebu")]')
[[ $(jq 'length' <<<"$pipeline") == 1 ]] ||
  { echo "Pipeline/design '$PIPELINE_NAME' must match exactly one server entry." >&2; exit 1; }
pipeline=$(jq '.[0]' <<<"$pipeline")
load_count=$(jq '[.steps[] | select(.op == "load_elf" or .op == "load_bin")] | length' <<<"$pipeline")
[[ $load_count == 1 ]] ||
  { echo "Pipeline has $load_count image-load steps; this script requires exactly one ELF load." >&2; exit 1; }

fpga_info=$(get "/api/fpga?target=$(jq -rn --arg x "$TARGET" '$x|@uri')")
missing=$(jq -nc --argjson p "$pipeline" --argjson f "$fpga_info" '
  [($p.steps[]?, $p.reset_assert_steps[]?, $p.reset_release_steps[]?) |
   if .op == "vio_set" and ((.probe as $x | $f.vio_probes | index($x)) == null)
     then .probe
   elif .axi_port? != null and ((.axi_port as $x | $f.axi_ports | index($x)) == null)
     then .axi_port
   else empty end] | unique')
[[ $(jq 'length' <<<"$missing") == 0 ]] ||
  { echo "Pipeline probes/AXI ports do not match the live design: $missing" >&2; exit 1; }

read -r -p "Confirm '$PIPELINE_NAME' is correct for '$bitfile'. Submit run? [y/N] " answer
[[ $answer == [yY] ]] || exit 0

size=$(wc -c <"$work/benchmark.elf" | tr -d ' ')
sha=$(sha256sum "$work/benchmark.elf" | cut -d' ' -f1)
ticket_body=$(jq -nc --arg name "benchmark.elf" --arg sha "$sha" \
  --argjson size "$size" '{name:$name,size:$size,sha256:$sha}')
ticket=$(post_json /api/uploads "$ticket_body")
key=$(jq -er '.key' <<<"$ticket")
if [[ $(jq -r '.exists' <<<"$ticket") != true ]]; then
  upload_url=$(jq -er '.upload_url' <<<"$ticket")
  # The presigned S3 URL must NOT receive RQ headers.
  curl --fail --silent --show-error --max-time 300 \
    -X PUT --upload-file "$work/benchmark.elf" "$upload_url"
fi
post_json /api/uploads/complete \
  "$(jq -nc --arg key "$key" --argjson size "$size" '{key:$key,size:$size}')" >/dev/null

steps=$(jq --arg key "$key" \
  '[.steps[] | if .op == "load_elf" or .op == "load_bin"
              then .path = $key else . end]' <<<"$pipeline")
is_design=$(jq -e --arg n "$PIPELINE_NAME" \
  'any(.[]; .name == $n and .backend != "zebu")' "$work/designs.json" >/dev/null &&
  echo true || echo false)
device=$(jq -r '.device' <<<"$fpga")

job_body=$(jq -nc \
  --arg user "$RQ_USER" --arg elf "$key" --arg target "$TARGET" \
  --arg device "$device" --arg bit "$bitfile" --arg ltx "$probefile" \
  --arg name "$PIPELINE_NAME" --arg uart "$CONSOLE_UART" \
  --argjson timeout "$TIMEOUT_S" --argjson steps "$steps" \
  --argjson p "$pipeline" --argjson is_design "$is_design" \
  '{
    user:$user, elf:$elf, program:false, trace:false,
    fpga_target:$target, fpga_device:$device,
    bitfile:$bit, probefile:$ltx,
    design:(if $is_design then $name else null end),
    pipeline_name:$name, pipeline:$steps,
    reset_assert_steps:($p.reset_assert_steps // null),
    reset_release_steps:($p.reset_release_steps // null),
    params:($p.params // null), timeout_s:$timeout,
    uarts:[{device:$uart,baud:115200,label:"console"}]
  }')

echo "Submitting job..."
if ! post_json /api/jobs "$job_body" >"$work/job.json"; then
  echo "Submission failed or timed out. Check GET /api/jobs?limit=20 before retrying; do not submit twice." >&2
  exit 1
fi
job_id=$(jq -er '.id' "$work/job.json")
actual_target=$(jq -r '.fpga_target // empty' "$work/job.json")
[[ $actual_target == "$TARGET" ]] ||
  { echo "WARNING: Submitted job reports unexpected target: $actual_target" >&2; exit 1; }
echo "Job: $job_id (target: $actual_target, ELF key: $key)"

while :; do
  detail=$(get "/api/jobs/$job_id")
  status=$(jq -r '.status' <<<"$detail")
  printf 'Status: %s\r' "$status"
  case "$status" in done|failed|killed) break;; esac
  sleep 5
done
printf '\n'
echo "Stop reason: $(jq -r '.stop_reason // "none"' <<<"$detail")"
echo "Attempts:"
jq '.attempts' <<<"$detail"

# An ended job can still be publishing its output.
for ((i=0; i<90; i++)); do
  output_state=$(jq -r '.output_state // "unknown"' <<<"$detail")
  [[ $output_state == final || $output_state == partial || $output_state == unknown ]] && break
  sleep 10
  detail=$(get "/api/jobs/$job_id")
done
echo "Output state: $(jq -r '.output_state // "unknown"' <<<"$detail")"
if [[ $(jq -r '.output_state // empty' <<<"$detail") == partial ]]; then
  jq '{output_reason,output_manifest}' <<<"$detail"
fi

echo "----- UART console (attempt: latest, index 0) -----"
curl -L --fail --silent --show-error "${auth[@]}" \
  "$RQ_BASE/api/jobs/$job_id/uart/0.log" || true
echo
if [[ $status == failed ]]; then
  echo "----- Pipeline commands -----"
  curl -L --fail --silent --show-error "${auth[@]}" \
    "$RQ_BASE/api/jobs/$job_id/commands.log" || true
fi
echo
echo "Review the UART output to determine whether the benchmark passed."
