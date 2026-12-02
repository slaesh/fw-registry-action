#!/usr/bin/env bash
set -euo pipefail

: "${INPUT_FILE:?Missing required input: file}"
: "${INPUT_DEVICE_CLASS:?Missing required input: device-class}"
: "${INPUT_VERSION:?Missing required input: version}"
: "${INPUT_TOKEN:?Missing required input: token}"

SERVER_URL="${INPUT_URL:-http://srv.slae.sh:35982}"
SERVER_URL="${SERVER_URL%/}"
DRY_RUN="${INPUT_DRY_RUN:-false}"
FORCE_SKIP="${INPUT_FORCE_SKIP_VALIDATION:-false}"
RETRIES="${INPUT_RETRIES:-2}"

if [ ! -f "$INPUT_FILE" ]; then
  echo "::error::Firmware file not found: $INPUT_FILE"
  exit 1
fi

FILE_SIZE=$(stat -c%s "$INPUT_FILE" 2>/dev/null || stat -f%z "$INPUT_FILE")
SHA256_LOCAL=$(sha256sum "$INPUT_FILE" 2>/dev/null | awk '{print $1}' || shasum -a 256 "$INPUT_FILE" | awk '{print $1}')

CURL_ARGS=(
  -sS
  -H "Authorization: Bearer ${INPUT_TOKEN}"
  -F "file=@${INPUT_FILE}"
  -F "deviceClass=${INPUT_DEVICE_CLASS}"
)

if [ "$DRY_RUN" = "true" ]; then
  ENDPOINT="${SERVER_URL}/api/v1/releases/inspect"
  if [ -n "${INPUT_HARDWARE_REVISION:-}" ]; then
    CURL_ARGS+=(-F "hardwareRevision=${INPUT_HARDWARE_REVISION}")
  fi
else
  ENDPOINT="${SERVER_URL}/api/v1/releases/upload"
  if [ "$FORCE_SKIP" = "true" ]; then
    ENDPOINT="${ENDPOINT}?forceSkipValidation=true"
  fi

  CURL_ARGS+=(
    -F "version=${INPUT_VERSION}"
  )

  if [ -n "${INPUT_HARDWARE_REVISION:-}" ]; then CURL_ARGS+=(-F "hardwareRevision=${INPUT_HARDWARE_REVISION}"); fi
  if [ -n "${INPUT_CHANNELS:-}" ]; then CURL_ARGS+=(-F "channels=${INPUT_CHANNELS}"); fi
  if [ -n "${INPUT_FORMAT:-}" ]; then CURL_ARGS+=(-F "format=${INPUT_FORMAT}"); fi
  if [ -n "${INPUT_VERSION_CODE:-}" ]; then CURL_ARGS+=(-F "versionCode=${INPUT_VERSION_CODE}"); fi
  if [ -n "${INPUT_RELEASE_URL:-}" ]; then CURL_ARGS+=(-F "releaseUrl=${INPUT_RELEASE_URL}"); fi
  if [ -n "${INPUT_IS_MANDATORY:-}" ]; then CURL_ARGS+=(-F "isMandatory=${INPUT_IS_MANDATORY}"); fi
  if [ -n "${INPUT_MIN_REQUIRED_VERSION:-}" ]; then CURL_ARGS+=(-F "minRequiredVersion=${INPUT_MIN_REQUIRED_VERSION}"); fi

  if [ -n "${INPUT_NOTES:-}" ]; then
    NOTES_FILE="$(mktemp)"
    printf '%s' "$INPUT_NOTES" > "$NOTES_FILE"
    CURL_ARGS+=(-F "notes=<${NOTES_FILE}")
  fi
fi

RESP_FILE="$(mktemp)"
cleanup() {
  rm -f "$RESP_FILE" "${NOTES_FILE:-}"
}
trap cleanup EXIT

HTTP_CODE="000"
ATTEMPT=0
MAX_ATTEMPTS=$((RETRIES + 1))

while [ "$ATTEMPT" -lt "$MAX_ATTEMPTS" ]; do
  ATTEMPT=$((ATTEMPT + 1))
  HTTP_CODE=$(curl -o "$RESP_FILE" -w "%{http_code}" "${CURL_ARGS[@]}" "$ENDPOINT" || echo "000")

  if [ "$HTTP_CODE" -eq 200 ] || [ "$HTTP_CODE" -eq 201 ]; then
    break
  fi

  # Do not retry client errors (4xx)
  if [ "$HTTP_CODE" -ge 400 ] && [ "$HTTP_CODE" -lt 500 ]; then
    break
  fi

  if [ "$ATTEMPT" -lt "$MAX_ATTEMPTS" ]; then
    echo "Upload attempt ${ATTEMPT}/${MAX_ATTEMPTS} failed (HTTP ${HTTP_CODE}), retrying in 2s..."
    sleep 2
  fi
done

echo "fw-registry response (HTTP ${HTTP_CODE}):"
cat "$RESP_FILE" 2>/dev/null || true
echo ""

if [ "$HTTP_CODE" -ne 200 ] && [ "$HTTP_CODE" -ne 201 ]; then
  echo "::error::fw-registry request failed with HTTP ${HTTP_CODE}"
  exit 1
fi

RELEASE_ID=""
ARTIFACT_ID=""
SHA256_RESP="$SHA256_LOCAL"

if command -v jq >/dev/null 2>&1; then
  RELEASE_ID=$(jq -r '.id // empty' "$RESP_FILE" 2>/dev/null || true)
  ARTIFACT_ID=$(jq -r '.artifacts[0].id // empty' "$RESP_FILE" 2>/dev/null || true)
  SHA256_JSON=$(jq -r '.artifacts[0].sha256 // empty' "$RESP_FILE" 2>/dev/null || true)
  if [ -n "$SHA256_JSON" ]; then SHA256_RESP="$SHA256_JSON"; fi
elif command -v python3 >/dev/null 2>&1; then
  eval "$(python3 -c '
import json, shlex, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(0)
a = (d.get("artifacts") or [{}])[0]
print("RELEASE_ID=" + shlex.quote(str(d.get("id") or "")))
print("ARTIFACT_ID=" + shlex.quote(str(a.get("id") or "")))
if a.get("sha256"):
    print("SHA256_RESP=" + shlex.quote(str(a["sha256"])))
' "$RESP_FILE")"
fi

if [ -n "${GITHUB_OUTPUT:-}" ]; then
  {
    echo "release-id=${RELEASE_ID}"
    echo "artifact-id=${ARTIFACT_ID}"
    echo "sha256=${SHA256_RESP}"
    echo "http-code=${HTTP_CODE}"
  } >> "$GITHUB_OUTPUT"
fi

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "### fw-registry: \`${INPUT_DEVICE_CLASS}\` \`${INPUT_VERSION}\`"
    echo "| Field | Value |"
    echo "| :--- | :--- |"
    echo "| Mode | $([ "$DRY_RUN" = "true" ] && echo "inspect (dry-run)" || echo "upload") |"
    echo "| Hardware Revision | \`${INPUT_HARDWARE_REVISION:-all}\` |"
    echo "| Channels | \`${INPUT_CHANNELS:-default}\` |"
    echo "| Size | ${FILE_SIZE} bytes |"
    echo "| SHA256 | \`${SHA256_RESP}\` |"
    if [ -n "${INPUT_RELEASE_URL:-}" ]; then echo "| Release URL | ${INPUT_RELEASE_URL} |"; fi
    if [ -n "${RELEASE_ID}" ]; then echo "| Release ID | \`${RELEASE_ID}\` |"; fi
  } >> "$GITHUB_STEP_SUMMARY"
fi
