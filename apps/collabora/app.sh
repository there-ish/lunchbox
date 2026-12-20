# shellcheck shell=bash
# Lunchbox app: Collabora Online (documents inside Nextcloud). Sourced by bin/lunchbox.

collabora_env() {
  cat <<EOF
IMG_CODE=$(manifest_image collabora code)
DOMAIN=$LB_DOMAIN
COLLABORA_ADMIN_PASSWORD=$(secret collabora-admin)
DICTIONARIES=$DICTIONARIES
EOF
}

collabora_prepare() { :; }
collabora_configure() { :; }

collabora_health() {
  curl -fsS -m 10 -o /dev/null http://127.0.0.1:9980/hosting/discovery
}

# collabora_admin_password: the admin console's login (lunchbox admin-login). Collabora reads it from its
# environment, so it's kept as a root-only secret on the box.
collabora_admin_password() { printf 'admin %s\n' "$(secret collabora-admin)"; }
