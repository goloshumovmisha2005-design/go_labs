#!/bin/bash
set -eu
tag=$1
cd "$(dirname "$0")/.."
mkdir -p "labs/$tag/snapshot"
git archive "$tag" | tar -x -C "labs/$tag/snapshot" \
  --exclude='labs' --exclude='vendor' --exclude='bin' \
  --exclude='dist' --exclude='evidence'