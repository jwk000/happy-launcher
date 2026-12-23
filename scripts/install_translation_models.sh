#!/usr/bin/env bash
set -euo pipefail
installer="$(cd "$(dirname "$0")/.." && pwd)/Sources/HappyLauncher/InstallTranslation.sh"
root="$HOME/Library/Application Support/HappyLauncher/Translation/argos-1.9"
if [[ $# == 0 ]]; then set -- zh_en en_zh; fi
for pair in "$@"; do /bin/bash "$installer" "$root" "$pair"; done
