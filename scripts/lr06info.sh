#!/bin/bash
cd /home/user/go-course/au_guard || exit 1
go run ./cmd/artifact-demo >/dev/null 2>&1
R=$(ls -d /tmp/auguard-artifacts-* 2>/dev/null | tail -1)
echo "ROOT_PATH=$R"
stat -c 'REPORT_MODE=%a' "$R/report.json" 2>/dev/null
echo INFO_DONE
