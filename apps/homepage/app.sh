# shellcheck shell=bash
# Lunchbox app: Homepage, the family's start page (guides, Build 11). Its tiles use read-only keys.
# Sourced by bin/lunchbox.

homepage_env() {
  cat <<EOF
IMG_HOMEPAGE=$(manifest_image homepage homepage)
DOMAIN=$LB_DOMAIN
DATA_DIR=$LUNCHBOX_DATA
HOMEPAGE_VAR_IMMICH_KEY=$(cat "$LUNCHBOX_ETC/secrets/immich-api-key" 2>/dev/null)
HOMEPAGE_VAR_NEXTCLOUD_TOKEN=$(secret nextcloud-serverinfo)
EOF
}

homepage_prepare() {
  local dir title
  dir=$(app_dir homepage)/config
  ensure_dir "$dir" 0755
  title="${FAMILY_NAME:+$FAMILY_NAME }Family Cloud"
  ensure_file "$dir/settings.yaml" 0644 <<EOF
title: $title
theme: dark
color: slate
headerStyle: clean
layout:
  Family:
    style: row
    columns: 3
  Admin:
    style: row
    columns: 4
EOF
  ensure_file "$dir/services.yaml" 0644 <<EOF
- Family:
    - Photos:
        icon: immich.png
        description: Immich
        href: https://$LB_DOMAIN:8443
        siteMonitor: http://immich_server:2283
        widget:
          type: immich
          url: http://immich_server:2283
          key: "{{HOMEPAGE_VAR_IMMICH_KEY}}"
          version: 2
    - Files:
        icon: nextcloud.png
        description: Nextcloud
        href: https://$LB_DOMAIN
        siteMonitor: http://nextcloud/status.php
        widget:
          type: nextcloud
          url: http://nextcloud
          key: "{{HOMEPAGE_VAR_NEXTCLOUD_TOKEN}}"
$(homepage_extra_tiles)
- Admin:
    - Box status:
        icon: mdi-server
        description: Lunchbox health, backups, support
        href: https://$LB_DOMAIN:8001
    - Collabora:
        icon: mdi-file-document-edit
        description: Documents admin
        href: https://$LB_DOMAIN:9443/browser/dist/admin/admin.html
        siteMonitor: http://collabora:9980/hosting/discovery
    - Tailscale:
        icon: tailscale.png
        description: Devices and access
        href: https://login.tailscale.com/admin/machines
    - Backblaze:
        icon: backblaze.png
        description: Offsite backup
        href: https://secure.backblaze.com/b2_buckets.htm
EOF
  ensure_file "$dir/widgets.yaml" 0644 <<'EOF'
- resources:
    cpu: true
    memory: true
    disk: /mnt/data
- datetime:
    text_size: md
    format:
      dateStyle: long
      timeStyle: short
EOF
}

# Tiles for the extras that are on (guides, Optional Extras A2 and D8).
homepage_extra_tiles() {
  if extra_enabled navidrome; then
    cat <<EOF
    - Music:
        icon: navidrome.png
        description: $(homepage_music_description)
        href: https://$LB_DOMAIN:8444
        siteMonitor: http://navidrome:4533/ping
EOF
  fi
  if extra_enabled jellyfin; then
    cat <<EOF
    - Films:
        icon: jellyfin.png
        description: Jellyfin
        href: https://$LB_DOMAIN:8447
        siteMonitor: http://jellyfin:8096/health
EOF
  fi
  return 0
}

# The Music tile's description, from the figures homepage_refresh_stats last saved (so a re-install
# writes the same tile, and only the daily refresh changes it).
homepage_music_description() {
  local songs people bytes
  read -r songs people bytes 2>/dev/null < "$LUNCHBOX_VAR/navidrome-stats" || { echo Navidrome; return 0; }
  [[ $songs =~ ^[0-9]+$ && $people =~ ^[0-9]+$ && $bytes =~ ^[0-9]+$ ]] || { echo Navidrome; return 0; }
  printf "Navidrome · %s song%s · %s %s · %s\n" "$(LC_ALL=en_US.UTF-8 printf "%'d" "$songs" 2>/dev/null || echo "$songs")" \
    "$( (( songs == 1 )) || echo s)" "$people" "$( (( people == 1 )) && echo person || echo people)" \
    "$(numfmt --to=iec --suffix=B --format=%.1f "$bytes" | sed -E 's/\.0([A-Z])/\1/; s/([0-9])([KMGT])B$/\1 \2B/')"
}

# homepage_refresh_stats: the Music tile's figures, refreshed (run daily, with the heartbeat). Homepage
# picks the changed services.yaml up by itself.
homepage_refresh_stats() {
  extra_enabled navidrome || return 0
  local now
  now=$(navidrome_stats) || return 0
  [[ $now == "$(cat "$LUNCHBOX_VAR/navidrome-stats" 2>/dev/null)" ]] && return 0
  write_atomic "$LUNCHBOX_VAR/navidrome-stats" <<<"$now"
  [[ -d $(app_dir homepage)/config ]] && homepage_prepare >/dev/null
}

homepage_configure() { homepage_refresh_stats; }

homepage_health() {
  curl -fsS -m 10 -o /dev/null -H 'Host: 127.0.0.1:3000' http://127.0.0.1:3000/
}
