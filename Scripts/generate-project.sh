#!/usr/bin/env bash
# Regenerate Carnelian.xcodeproj from project.yml (brew install xcodegen).
# Settings changed in the Xcode UI are lost here, change project.yml instead.
set -euo pipefail
cd "$(dirname "$0")/.."

xcodegen generate --spec project.yml
