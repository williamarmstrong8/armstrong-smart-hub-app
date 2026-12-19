#!/usr/bin/env bash
# Compiles every face and glance for the Forerunner 965 and, with --publish, uploads the
# .prg files to the hub so the app's "Install to watch" screen lists them.
#
#   watch/build.sh             build into watch/build/
#   watch/build.sh --publish   build, then upload to the hub (HUB_URL)
#   watch/build.sh --publish-pi  build, then copy changed faces into the Pi hub's store
#                                (~/armstrong-hub/data on PI_HOST, default "pi"); the app
#                                downloads faces from there, and the Pi has no WATCH_TOKEN
#
# Needs: a JDK, the Connect IQ SDK with the fr965 device (SDK Manager), and for
# --publish the hub's WATCH_TOKEN, from the environment or HUB_ENV_FILE
# (defaults to ../Armstrong-Smart-Hub/.env.local next to this repo).
set -euo pipefail

cd "$(dirname "$0")"

DEVICE="${DEVICE:-fr965}"
HUB_URL="${HUB_URL:-https://armstrong-smart-hub.vercel.app}"
HUB_ENV_FILE="${HUB_ENV_FILE:-../../Armstrong-Smart-Hub/.env.local}"
KEY="${GARMIN_DEV_KEY:-$HOME/.garmin/developer_key.der}"

# id | project folder | name shown in the app. Faces, then the glances for the swipe-up loop.
FACES=(
  "armstrong-minimal|ArmstrongFace|Armstrong Minimal"
  "armstrong-data|ArmstrongData|Armstrong Data"
  "glance-heart|glances/Heart|Glance: Heart"
  "glance-energy|glances/Energy|Glance: Body Battery"
  "glance-stress|glances/Stress|Glance: Stress"
  "glance-night|glances/Night|Glance: Last Night"
  "glance-training|glances/Training|Glance: Training"
  "glance-today|glances/Today|Glance: Today"
  "glance-lights|glances/Lights|Glance: Lights"
)

# The SDK Manager records the active SDK in current-sdk.cfg.
SDK="${CIQ_SDK:-}"
CFG="$HOME/Library/Application Support/Garmin/ConnectIQ/current-sdk.cfg"
if [[ -z "$SDK" && -f "$CFG" ]]; then SDK="$(tr -d '\n' < "$CFG")"; fi
MONKEYC="${SDK%/}/bin/monkeyc"
if [[ ! -x "$MONKEYC" ]]; then
  echo "Connect IQ SDK not found. Install the SDK Manager (developer.garmin.com/connect-iq/sdk), download an SDK and the fr965 device, or set CIQ_SDK." >&2
  exit 1
fi
# Homebrew's JDK is keg-only, so it isn't on PATH by default.
for jdk in /opt/homebrew/opt/openjdk@17/bin /opt/homebrew/opt/openjdk/bin; do
  if ! java -version >/dev/null 2>&1 && [[ -x "$jdk/java" ]]; then PATH="$jdk:$PATH"; fi
done
if ! java -version >/dev/null 2>&1; then
  echo "No Java runtime. Install one: brew install openjdk@17" >&2
  exit 1
fi

# Any 4096-bit RSA key works for sideloading; keep it, since the watch ties an installed app to the key that signed it.
if [[ ! -f "$KEY" ]]; then
  echo "Creating a developer key at $KEY"
  mkdir -p "$(dirname "$KEY")"
  openssl genrsa -out "${KEY%.der}.pem" 4096 2>/dev/null
  openssl pkcs8 -topk8 -inform PEM -outform DER -in "${KEY%.der}.pem" -out "$KEY" -nocrypt
  chmod 600 "$KEY" "${KEY%.der}.pem"
fi

mkdir -p build
for face in "${FACES[@]}"; do
  IFS="|" read -r id dir name <<< "$face"
  echo "Building $name"
  "$MONKEYC" -f "$dir/monkey.jungle" -d "$DEVICE" -o "build/$id.prg" -y "$KEY" -r -w
done

if [[ "${1:-}" == "--publish-pi" ]]; then
  PI_HOST="${PI_HOST:-pi}"
  STORE="armstrong-hub/data"
  CATALOG="$(mktemp)"
  ssh "$PI_HOST" "cat $STORE/watch-faces.json 2>/dev/null || echo '{\"faces\":[]}'" > "$CATALOG"
  for face in "${FACES[@]}"; do
    IFS="|" read -r id dir name <<< "$face"
    sha="$(shasum -a 256 "build/$id.prg" | cut -d' ' -f1)"
    size="$(stat -f%z "build/$id.prg")"
    if python3 -c 'import json,sys; c=json.load(open(sys.argv[1])); sys.exit(0 if any(f["id"]==sys.argv[2] and f["sha256"]==sys.argv[3] for f in c["faces"]) else 1)' "$CATALOG" "$id" "$sha"; then
      echo "$name unchanged"; continue
    fi
    echo "Publishing $name to $PI_HOST"
    scp -q "build/$id.prg" "$PI_HOST:$STORE/watch-faces/$id.prg"
    python3 - "$CATALOG" "$id" "$name" "$sha" "$size" <<'PY'
import json, sys, datetime
path, id_, name, sha, size = sys.argv[1:]
c = json.load(open(path))
prev = next((f for f in c["faces"] if f["id"] == id_), None)
info = {"id": id_, "name": name, "version": (prev["version"] if prev else 0) + 1, "size": int(size), "sha256": sha,
        "updatedAt": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")}
c["faces"] = [f for f in c["faces"] if f["id"] != id_] + [info]
json.dump(c, open(path, "w"))
PY
  done
  scp -q "$CATALOG" "$PI_HOST:$STORE/watch-faces.json.tmp"
  ssh "$PI_HOST" "chmod 600 $STORE/watch-faces.json.tmp $STORE/watch-faces/*.prg && mv $STORE/watch-faces.json.tmp $STORE/watch-faces.json"
  rm -f "$CATALOG"
  exit 0
fi

if [[ "${1:-}" != "--publish" ]]; then
  echo "Built into watch/build/. Run with --publish to upload to the hub."
  exit 0
fi

TOKEN="${WATCH_TOKEN:-}"
if [[ -z "$TOKEN" && -f "$HUB_ENV_FILE" ]]; then
  TOKEN="$(grep '^WATCH_TOKEN=' "$HUB_ENV_FILE" | tail -1 | cut -d= -f2-)"
fi
if [[ -z "$TOKEN" ]]; then
  echo "No WATCH_TOKEN in the environment or $HUB_ENV_FILE." >&2
  exit 1
fi

for face in "${FACES[@]}"; do
  IFS="|" read -r id dir name <<< "$face"
  echo "Publishing $name"
  curl -sS --fail-with-body -X PUT \
    -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/octet-stream" \
    --data-binary "@build/$id.prg" \
    "$HUB_URL/api/watch/faces/$id?name=$(printf %s "$name" | sed 's/ /%20/g; s/:/%3A/g')"
  echo
done
