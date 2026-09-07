#!/usr/bin/env bash
# Bring images uploaded through the page (o botão "enviar") down into this checkout.
#
#   scripts/pull_uploads.sh
#
# RUN THIS BEFORE EVERY DEPLOY RSYNC. The deploy overwrites the bucket's
# site/ilhasdepedra/data/media.json with the local one, so without a pull first it
# would erase every uploaded image from the live site while their files sit orphaned
# in the bucket. build_data.py refuses to rebuild if any entry has lost its source,
# which is the backstop for exactly that mistake.
#
# The originals live in the bucket only: images/zine/up-* is git-ignored.
set -euo pipefail
cd "$(dirname "$0")/.."

BUCKET="${ECOTONO_BUCKET:-gs://ecotono-data}"

if ! git diff --quiet HEAD -- site/data/media.json; then
  echo "!! site/data/media.json has uncommitted edits — commit or stash them first." >&2
  exit 1
fi

if gcloud storage ls "$BUCKET/raw/ilhasdepedra" >/dev/null 2>&1; then
  echo "↓ $BUCKET/raw/ilhasdepedra  ->  images/zine/"
  gcloud storage rsync "$BUCKET/raw/ilhasdepedra" images/zine     # fatal on error, deliberately
else
  echo "(no uploads in the bucket yet)"
fi

echo "↓ $BUCKET/site/ilhasdepedra/data/"
gcloud storage cp "$BUCKET/site/ilhasdepedra/data/media.json" site/data/media.json
gcloud storage cp "$BUCKET/site/ilhasdepedra/data/removed.json" site/data/removed.json 2>/dev/null || true

python3 scripts/build_data.py media

echo
echo "Now: fill in title/place/text, commit, then deploy with"
echo "  gcloud storage rsync --recursive site $BUCKET/site/ilhasdepedra"
git status --short images/zine site/data site/media
