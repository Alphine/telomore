#!/usr/bin/env bash
# Deploy studylab.id to the VPS. Run from Git Bash on the laptop, with the WireGuard tunnel up and the
# SSH alias "basyid" configured:      bash deploy/vps/deploy_vps.sh
# No keys or passwords live in this repo.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HOST="${STUDYLAB_HOST:-basyid}"
PY=""; for c in "$ROOT/.venv/Scripts/python" python python3 py; do "$c" -c pass >/dev/null 2>&1 && { PY="$c"; break; }; done
[ -n "$PY" ] || { echo "no working python found"; exit 1; }
cd "$ROOT"

ssh -o BatchMode=yes -o ConnectTimeout=15 "$HOST" true || { echo "cannot reach $HOST (WireGuard up?)"; exit 1; }

echo "=== 1/4 build frontend (API same origin)"
(cd frontend && { [ -d node_modules ] || npm ci; } &&
  MSYS2_ENV_CONV_EXCL='VITE_BASE;VITE_API_BASE' VITE_API_BASE=/api VITE_BASE=/telomore/ npm run build)

echo "=== 2/4 pack"
STAGE="$(mktemp -d)"; trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/site/telomore" "$STAGE/site/foci" "$STAGE/up"
cp -r deploy/landing/. "$STAGE/site/"
cp -r frontend/dist/. "$STAGE/site/telomore/"
[ -f "$STAGE/site/telomore/demo-cache/index.json" ] || { echo "demo-cache/index.json missing from the build"; exit 1; }
cp -r foci/web/. "$STAGE/site/foci/"
"$PY" scripts/stamp_foci_assets.py "$STAGE/site/foci"
tar -czf "$STAGE/up/site.tar.gz" -C "$STAGE/site" .
# the same file set the Dockerfile copies into its runtime image
tar -czf "$STAGE/up/app.tar.gz" --exclude=__pycache__ --exclude='*.egg-info' \
  requirements.txt pyproject.toml README.md src backend configs foci/web/data/well_index.json docs/SCIENTIFIC_SCOPE.md
for f in install_remote.sh studylab.id.nginx.conf studylab-pool.conf telomore.service; do
  tr -d '\r' < "deploy/vps/$f" > "$STAGE/up/$f"
done

echo "=== 3/4 upload"
REMOTE="$(ssh -o BatchMode=yes "$HOST" mktemp -d /tmp/studylab.XXXXXX)"
scp -q -o BatchMode=yes "$STAGE"/up/* "$HOST:$REMOTE/"

echo "=== 4/4 install"
ssh -o BatchMode=yes "$HOST" "sudo -n bash $REMOTE/install_remote.sh $REMOTE; rc=\$?; rm -rf $REMOTE; exit \$rc"
echo "done"
