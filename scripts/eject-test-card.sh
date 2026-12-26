#!/bin/zsh
# Ejects the fake LUMIX card made by scripts/make-test-card.sh. Safe to run when none is mounted.
# It detaches only Roll test images, never a real card.
set -euo pipefail
ROOT="${0:A:h:h}"
source "$ROOT/scripts/lib/test-card.sh"

if [[ -z "$(test_card_devices)" ]]; then
  echo "No test card is mounted."
  exit 0
fi
detach_test_cards
echo "Test card ejected."
