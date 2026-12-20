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
- Admin:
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

homepage_configure() { :; }

homepage_health() {
  curl -fsS -m 10 -o /dev/null -H 'Host: 127.0.0.1:3000' http://127.0.0.1:3000/
}
