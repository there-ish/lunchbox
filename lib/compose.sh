# shellcheck shell=bash
# Lunchbox: rendering and running each app's Docker Compose project. An app's project lives in
# $LUNCHBOX_STATE/apps/<app>/ (inside @state, so a snapshot holds its compose file, .env and databases
# together): compose.yml is the release's template unchanged, and .env holds the values, including the
# image digests from the manifest.

[[ -n ${_LUNCHBOX_COMPOSE:-} ]] && return 0
_LUNCHBOX_COMPOSE=1
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

: "${LUNCHBOX_HOME:=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
# The manifest the box is running (set by bin/lunchbox).
: "${LUNCHBOX_MANIFEST:=$LUNCHBOX_VAR/manifest.json}"

app_dir() { echo "$LUNCHBOX_STATE/apps/$1"; }

# app_manifest <app>: the manifest the app runs. Usually the box's applied one; after an update that
# finished some apps and rolled back another, each app keeps its own (installed.json records the
# serial, $LUNCHBOX_VAR/manifests/ keeps the files). During an update, the app being updated uses the
# new manifest (LB_TARGET_APP and LB_TARGET_MANIFEST).
app_manifest() {
  local app=$1 s
  if [[ -n ${LB_TARGET_MANIFEST:-} && ${LB_TARGET_APP:-} == "$app" ]]; then echo "$LB_TARGET_MANIFEST"; return; fi
  s=$(jq -r --arg a "$app" '.apps[$a].serial // empty' "$LUNCHBOX_VAR/installed.json" 2>/dev/null || true)
  if [[ -n $s && -f $LUNCHBOX_VAR/manifests/$s.json ]]; then echo "$LUNCHBOX_VAR/manifests/$s.json"
  else echo "$LUNCHBOX_MANIFEST"; fi
}

# manifest_image <app> <key>: the pinned image reference.
manifest_image() {
  jq -er --arg a "$1" --arg k "$2" '.apps[$a].images[$k]' "$(app_manifest "$1")"
}
manifest_app() { # <app> <field>
  jq -er --arg a "$1" --arg f "$2" '.apps[$a][$f]' "$(app_manifest "$1")"
}

# compose_render <app> <env-content>: puts the manifest's template in place as compose.yml, and the
# given .env. Hardware-specific additions go in compose.override.yml (Compose reads it automatically).
compose_render() {
  local app=$1 env=$2 dir template src
  dir=$(app_dir "$app")
  template=$(manifest_app "$app" template) || { warn "the manifest has no template for $app"; return 1; }
  src=$LUNCHBOX_HOME/apps/${template%%/*}/compose/${template#*/}.yml
  [[ -f $src ]] || { warn "this Lunchbox release has no template $template"; return 1; }
  ensure_dir "$dir" 0750
  ensure_file "$dir/compose.yml" 0644 < "$src"
  ensure_file "$dir/.env" 0600 <<<"$env"
}

compose() { # <app> <compose args…>
  local app=$1
  shift
  (cd "$(app_dir "$app")" && docker compose "$@")
}

# compose_pull <app>: downloads the app's images one at a time, retrying: registries rate-limit and
# time out now and then (the guides hit both).
compose_pull() {
  local app=$1 try out img absent=0
  for img in $(compose "$app" config --images 2>/dev/null); do
    docker image inspect "$img" >/dev/null 2>&1 || absent=1
  done
  (( absent )) || return 0
  for try in 1 2 3 4 5; do
    out=$(COMPOSE_PARALLEL_LIMIT=1 compose "$app" pull --quiet 2>&1) && return 0
    warn "$app: image download failed (try $try of 5), retrying in $((try * 20)) s"
    sleep $((try * 20))
  done
  printf '%s\n' "$out" >&2
  return 1
}

# compose_up <app>: starts or updates the app's containers; counts a change if any were (re)created.
compose_up() {
  local app=$1 out
  compose_pull "$app" || return 1
  out=$(compose "$app" up -d --remove-orphans --quiet-pull 2>&1) || { printf '%s\n' "$out" >&2; return 1; }
  if grep -qE ' (Created|Recreated)$' <<<"$out"; then changed "$app: containers started"; fi
}

# compose_healthy <app>: every container of the app is running, and healthy if it has a health check.
compose_healthy() {
  local app=$1 ps
  ps=$(compose "$app" ps -a --format json 2>/dev/null) || return 1
  [[ -n $ps ]] || return 1
  jq -se 'if type == "array" and (.[0] | type) == "array" then .[0] else . end
          | length > 0 and all(.[]; .State == "running" and (.Health == "" or .Health == "healthy"))' \
     <<<"$ps" >/dev/null
}

# compose_wait <app> <seconds>
compose_wait() {
  wait_for "$2" compose_healthy "$1" || { warn "$1 isn't healthy after $2 s"; compose "$1" ps -a >&2; return 1; }
}

# compose_image_is <app> <container> <manifest image key>: the container runs the manifest's image.
compose_image_is() {
  [[ $(docker inspect -f '{{.Config.Image}}' "$2" 2>/dev/null) == "$(manifest_image "$1" "$3")" ]]
}
