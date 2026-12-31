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

# --- the Music tile's figures (DESIGN.md §12) ---

navidrome_db() { # <songs> <missing songs> <people besides support>
  mkdir -p "$LUNCHBOX_STATE/apps/navidrome/data" "$LUNCHBOX_DATA/music"
  python3 - "$LUNCHBOX_STATE/apps/navidrome/data/navidrome.db" "$@" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1]); songs, missing, people = map(int, sys.argv[2:])
c.execute("create table media_file (id text, missing bool)"); c.execute("create table user (user_name text)")
c.executemany("insert into media_file values (?, ?)", [(str(i), 0) for i in range(songs)] + [("m%d" % i, 1) for i in range(missing)])
c.executemany("insert into user values (?)", [("support",)] + [("u%d" % i,) for i in range(people)])
c.commit()
PY
}

@test "the Music tile: songs (not missing ones), family members (not support), the music's size" {
  export LUNCHBOX_DATA=$LUNCHBOX_ROOT/data
  source "$REPO/lib/compose.sh"
  source "$REPO/apps/navidrome/app.sh"
  source "$REPO/apps/homepage/app.sh"
  extras_init navidrome
  [[ $(homepage_music_description) == Navidrome ]]
  navidrome_db 1234 5 3
  head -c 1572864 /dev/zero > "$LUNCHBOX_DATA/music/a.mp3"
  read -r songs people bytes <<<"$(navidrome_stats)"
  [[ $songs == 1234 && $people == 3 && $bytes -ge 1572864 ]]
  homepage_prepare() { echo prepared >> "$BATS_TEST_TMPDIR/prep"; }
  mkdir -p "$LUNCHBOX_STATE/apps/homepage/config"
  homepage_refresh_stats
  homepage_refresh_stats
  [[ $(wc -l < "$BATS_TEST_TMPDIR/prep") == 1 ]]   # only when the figures change
  homepage_music_description | grep -Eq '^Navidrome · 1,?234 songs · 3 people · 1\.[0-9] MB$'
}
