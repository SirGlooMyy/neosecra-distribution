#!/usr/bin/env bash
if [[ -n "$RELEASE_PROVENANCE" ]]; then
  python3 "${SCRIPT_DIR}/lib/release_provenance.py" "$RELEASE_PROVENANCE" "$RELEASE_EXTRA"
fi
