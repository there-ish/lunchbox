#!/usr/bin/env bats
# Which optional extras are on, and the order apps install in (DESIGN.md §3).

load helpers

setup() {
  setup_box
  source "$REPO/lib/extras.sh"
}

@test "no extras: the core apps, Homepage last" {
  extras_init ""
  [[ $(enabled_apps | paste -sd' ') == "collabora nextcloud immich homepage" ]]
}

@test "the first install takes box.env's list; unknown extras are refused" {
  extras_init "jellyfin navidrome"
  [[ $(enabled_apps | paste -sd' ') == "collabora nextcloud immich navidrome jellyfin homepage" ]]
  rm "$EXTRAS_FILE"
  refute extras_init "navidrome memos"
  [[ ! -e $EXTRAS_FILE ]]
}

@test "after that, box.env's list is ignored: an extra turned off stays off" {
  extras_init "navidrome"
  extras_remove navidrome
  extras_init "navidrome"
  [[ -z $(extras_enabled) ]]
}

@test "enable and disable" {
  extras_init ""
  extras_add jellyfin
  extras_add jellyfin
  extra_enabled jellyfin
  [[ $(extras_enabled) == jellyfin ]]
  extras_remove jellyfin
  refute extra_enabled jellyfin
  is_extra navidrome
  refute is_extra immich
}
