#!/bin/bash
# For the laptop: turns a release spec (images by tag, Nextcloud apps by version) into an unsigned
# manifest (DESIGN.md §4): every image pinned by digest, every Nextcloud app with its download URL and
# sha256. Sign the result with tools/sign.sh (or minisign -S) before publishing it.
#
#   tools/make-manifest.sh <spec.json> > channels/canary.json
#
# The spec is a manifest without digests, plus "expires_days" instead of "released" and "expires":
#   {"schema": 1, "channel": "canary", "serial": 8, "expires_days": 180, "notes": "…",
#    "apps": {"nextcloud": {"version": "35.0.4", "template": "nextcloud/v35",
#             "images": {"app": "docker.io/library/nextcloud:35.0.4-apache", …},
#             "upgrade_from": ["34.*", "35.*"], "nc_apps": {"calendar": "6.7.1"}}, …}}
# Needs curl, jq and sha256sum. Talks to the image registries and apps.nextcloud.com only.
set -euo pipefail

ACCEPT='application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.v2+json'
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

die() { echo "make-manifest: $*" >&2; exit 1; }

# digest_of <registry/repo:tag>: the digest the registry serves for the tag (the multi-arch index if
# there is one, which is what Docker pulls when an image is pinned by digest).
digest_of() {
  local ref=$1 reg rest repo tag auth realm service token
  [[ $ref != *@* ]] || die "$ref already has a digest; give tags only"
  tag=${ref##*:}
  rest=${ref%:*}
  [[ $tag != "$ref" && $tag != */* ]] || die "$ref has no tag"
  [[ ! $tag =~ ^(latest|stable|release|main|nightly)$ ]] || die "$ref: floating tag '$tag' is not allowed"
  reg=${rest%%/*}
  repo=${rest#*/}
  [[ $reg == docker.io ]] && reg=registry-1.docker.io
  [[ $repo == */* ]] || repo=library/$repo

  # Anonymous pull token, from wherever the registry's challenge points.
  auth=$(curl -fsS -o /dev/null -D - "https://$reg/v2/" 2>/dev/null | tr -d '\r' |
         grep -i '^www-authenticate: bearer' || true)
  token=
  if [[ -n $auth ]]; then
    realm=$(sed -E 's/.*realm="([^"]+)".*/\1/' <<<"$auth")
    service=$(sed -nE 's/.*service="([^"]+)".*/\1/p' <<<"$auth")
    token=$(curl -fsS -G "$realm" ${service:+--data-urlencode "service=$service"} \
              --data-urlencode "scope=repository:$repo:pull" | jq -r '.token // .access_token')
  fi
  curl -fsS -I -H "Accept: $ACCEPT" ${token:+-H "Authorization: Bearer $token"} \
       "https://$reg/v2/$repo/manifests/$tag" | tr -d '\r' |
    sed -nE 's/^docker-content-digest: *(sha256:[0-9a-f]{64})$/\1/Ip' | grep . ||
    die "no digest for $ref"
}

# nc_app <id> <version> <nextcloud-version>: {"version", "url", "sha256"} for a Nextcloud app release
# that the app store lists as compatible with that Nextcloud version.
nc_app() {
  local id=$1 version=$2 nc=$3 url
  [[ -f $TMP/apps-$nc.json ]] ||
    curl -fsSL "https://apps.nextcloud.com/api/v1/platform/$nc/apps.json" -o "$TMP/apps-$nc.json"
  url=$(jq -r --arg id "$id" --arg v "$version" \
          '.[] | select(.id == $id) | .releases[] | select(.version == $v) | .download' "$TMP/apps-$nc.json")
  [[ $url == https://* ]] || die "$id $version isn't listed as compatible with Nextcloud $nc"
  curl -fsSL "$url" -o "$TMP/app.tar.gz"
  [[ $(tar -tzf "$TMP/app.tar.gz" | sed -n 1p) == "$id/"* ]] || die "$url doesn't unpack to $id/"
  jq -n --arg v "$version" --arg u "$url" --arg s "$(sha256sum "$TMP/app.tar.gz" | cut -d' ' -f1)" \
    '{version: $v, url: $u, sha256: $s}'
}

main() {
  local spec=$1 out app key ref digest days ncv id
  [[ -f $spec ]] || die "usage: $0 <spec.json>"
  out=$TMP/out.json
  days=$(jq -r '.expires_days // 180' "$spec")
  jq --arg r "$(date -u +%FT%TZ)" --arg e "$(date -u -d "+$days days" +%FT%TZ)" \
     'del(.expires_days) | .released = $r | .expires = $e' "$spec" > "$out"

  for app in $(jq -r '.apps | keys[]' "$out"); do
    for key in $(jq -r --arg a "$app" '.apps[$a].images | keys[]' "$out"); do
      ref=$(jq -r --arg a "$app" --arg k "$key" '.apps[$a].images[$k]' "$out")
      digest=$(digest_of "$ref")
      echo "  $app.$key  $ref@$digest" >&2
      jq --arg a "$app" --arg k "$key" --arg v "$ref@$digest" '.apps[$a].images[$k] = $v' "$out" > "$out.new"
      mv "$out.new" "$out"
    done
    if jq -e --arg a "$app" '.apps[$a].nc_apps' "$out" >/dev/null; then
      ncv=$(jq -r --arg a "$app" '.apps[$a].version' "$out")
      for id in $(jq -r --arg a "$app" '.apps[$a].nc_apps | keys[]' "$out"); do
        jq --arg a "$app" --arg i "$id" \
           --argjson v "$(nc_app "$id" "$(jq -r --arg a "$app" --arg i "$id" '.apps[$a].nc_apps[$i]' "$out")" "$ncv")" \
           '.apps[$a].nc_apps[$i] = $v' "$out" > "$out.new"
        mv "$out.new" "$out"
        echo "  $app nc_app $id" >&2
      done
    fi
  done
  jq . "$out"
}

main "$@"
