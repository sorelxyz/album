# Shared by make-test-card.sh and eject-test-card.sh. Source it; do not run it.
# A test card is a disk image named roll-test-card.dmg (in any checkout) with the volume name LUMIX.

TEST_CARD_IMAGE_NAME="roll-test-card.dmg"

# Prints the /dev/diskN entry of every attached Roll test card image, one per line. With a path: only of that image.
test_card_devices() {
  hdiutil info -plist | plutil -convert json -o - - | jq -r --arg name "${1:-/$TEST_CARD_IMAGE_NAME}" '
    .images[]?
    | select((.["image-path"] // "") | endswith($name))
    | [.["system-entities"][]?["dev-entry"]] | sort | first // empty'
}

# Detaches every attached Roll test card image, or the one with this path. Prints one line per image.
detach_test_cards() {
  local device
  for device in $(test_card_devices "$@"); do
    echo "Detaching the test card at $device"
    hdiutil detach "$device" -quiet || hdiutil detach "$device" -force -quiet
  done
}
