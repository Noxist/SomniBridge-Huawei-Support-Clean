#!/bin/sh
# Protect tracked DevEco build profiles and reject force-added local artifacts.
set -eu
if git grep --cached -q -Ei '"?(storePassword|keyPassword|storeFile|certpath|profile)"?[[:space:]]*:' -- ':(glob)**/build-profile.json5'; then
    printf '%s\n' 'Remove local signing settings from the staged DevEco build profiles.' >&2
    exit 1
fi
if git diff --cached --name-only --diff-filter=ACMR | git check-ignore --no-index --stdin >/dev/null; then
    printf '%s\n' 'A staged file matches an ignore rule. Review staged local files before committing.' >&2
    exit 1
fi
