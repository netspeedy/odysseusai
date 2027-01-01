#!/usr/bin/env bash

set -euo pipefail

upstream_dir="${1:-upstream}"
target_dir="${2:-.}"
scripts_dir="$(dirname "${BASH_SOURCE[0]}")"

# shellcheck source=SCRIPTDIR/lib/bundle.sh
source "${scripts_dir}/lib/bundle.sh"

for relative_path in "${bundle_files[@]}"; do
  if [ ! -f "${upstream_dir}/${relative_path}" ]; then
    echo "Missing upstream runtime file: ${relative_path}" >&2
    exit 1
  fi
done

mkdir -p "${target_dir}/config/searxng" "${target_dir}/docker" "${target_dir}/scripts"

cp "${upstream_dir}/LICENSE" "${target_dir}/LICENSE"
cp "${upstream_dir}/docker/gpu.amd.yml" "${target_dir}/docker/gpu.amd.yml"
cp "${upstream_dir}/docker/gpu.nvidia.yml" "${target_dir}/docker/gpu.nvidia.yml"
cp "${upstream_dir}/docker/host-docker.yml" "${target_dir}/docker/host-docker.yml"
cp "${upstream_dir}/docker/host-network.yml" "${target_dir}/docker/host-network.yml"
cp "${upstream_dir}/docker/host-workspace.yml" "${target_dir}/docker/host-workspace.yml"
cp "${upstream_dir}/scripts/migrate_searxng_settings.py" \
  "${target_dir}/scripts/migrate_searxng_settings.py"

compose_tmp="$(mktemp "${TMPDIR:-/tmp}/odysseus-compose.XXXXXX")"
env_tmp="$(mktemp "${TMPDIR:-/tmp}/odysseus-env.XXXXXX")"
settings_tmp="$(mktemp "${TMPDIR:-/tmp}/odysseus-searxng-settings.XXXXXX")"
# mktemp makes files only their owner can read, and SearXNG reads its settings
# template as its own user, so give them the mode a checkout has.
chmod 0644 "${compose_tmp}" "${env_tmp}" "${settings_tmp}"
trap 'rm -f "${compose_tmp}" "${env_tmp}" "${settings_tmp}"' EXIT

awk '
  BEGIN {
    print "# odysseusai-searxng-profile-v3"
  }

  # The Compose entrypoint drops the tagged engines when SEARXNG_CONTACT_URL is set.
  $0 == "use_default_settings: true" {
    print "use_default_settings:"
    print "  engines:"
    print "    remove:"
    print "      - ahmia"
    print "      - radio browser"
    print "      - torch"
    print "      - wikidata"
    print "      - openstreetmap  # needs SEARXNG_CONTACT_URL"
    print "      - wikipedia  # needs SEARXNG_CONTACT_URL"
    defaults_replacements++
    next
  }

  $0 == "server:" {
    print
    print "  limiter: false"
    server_replacements++
    next
  }

  { print }

  END {
    if (defaults_replacements != 1 || server_replacements != 1) {
      print "Unable to apply the SearXNG settings profile cleanly" > "/dev/stderr"
      exit 1
    }
  }
' "${upstream_dir}/config/searxng/settings.yml" > "${settings_tmp}"

mv "${settings_tmp}" "${target_dir}/config/searxng/settings.yml"

awk '
  function print_odysseus_image() {
    print "    # Prebuilt by netspeedy/odysseusai from upstream Odysseus and smoke-tested"
    print "    # with this Compose file before it is tagged. Choose a channel, release or"
    print "    # commit pin with ODYSSEUS_IMAGE_TAG in .env, using upstream'"'"'s tag names."
    print "    image: ghcr.io/netspeedy/odysseusai:${ODYSSEUS_IMAGE_TAG:-latest}"
    odysseus_replacements++
  }

  function print_settings_check() {
    print "        profile_marker=\"# odysseusai-searxng-profile-v3\""
    print "        if [ -n \"$${SEARXNG_CONTACT_URL:-}\" ]; then"
    print "          profile_marker=\"$$profile_marker+contact\""
    print "        fi"
    print "        if [ ! -s /etc/searxng/settings.yml ] || ! grep -Fqx \"$$profile_marker\" /etc/searxng/settings.yml; then"
  }

  function print_secret_reuse() {
    print "          if [ -z \"$$secret\" ] && [ -s /etc/searxng/settings.yml ]; then"
    print "            secret=\"$$(grep -m 1 secret_key: /etc/searxng/settings.yml | cut -d\\\" -f 2)\""
    print "          fi"
  }

  function print_settings_render(target) {
    print "          if [ -n \"$${SEARXNG_CONTACT_URL:-}\" ]; then"
    print "            sed -e \"1s|.*|$$profile_marker|\" -e '"'"'/# needs SEARXNG_CONTACT_URL$$/d'"'"' /tmp/searxng-settings.yml.template"
    print "          else"
    print "            cat /tmp/searxng-settings.yml.template"
    print "          fi | sed \"s|__SEARXNG_SECRET__|$$secret|g\" > " target
  }

  # Newer upstream Compose files run docker/searxng/bootstrap.py as the service
  # user instead of a shell wrapper. The bundle swaps it for its own wrapper,
  # so the profile, secret and contact handling stay the same and no file is
  # added.
  function print_searxng_wrapper() {
    print "    entrypoint:"
    print "      - /bin/sh"
    print "      - -c"
    print "      - |"
    print "        set -eu"
    print "        # Files are replaced rather than overwritten, since earlier versions wrote them as root."
    print_settings_check()
    print "          secret=\"$${SEARXNG_SECRET:-}\""
    print_secret_reuse()
    print "          if [ -z \"$$secret\" ]; then"
    print "            secret=\"$$(python -c '"'"'import secrets; print(secrets.token_urlsafe(48))'"'"')\""
    print "          fi"
    print_settings_render("/etc/searxng/settings.yml.new")
    print "          mv -f /etc/searxng/settings.yml.new /etc/searxng/settings.yml"
    print "        fi"
    print "        # Advisory: SearXNG reports anything the migration leaves wrong."
    print "        /usr/local/searxng/.venv/bin/python -I /tmp/migrate-searxng-settings.py /etc/searxng/settings.yml || true"
    print "        cp /tmp/searxng-limiter.toml.template /etc/searxng/limiter.toml.new"
    print "        mv -f /etc/searxng/limiter.toml.new /etc/searxng/limiter.toml"
    print "        exec /usr/local/searxng/entrypoint.sh"
    searxng_wrapper_replacements++
  }

  /^  odysseus:$/ {
    in_odysseus = 1
    print
    next
  }

  in_odysseus && /^  [[:alnum:]_.-]+:$/ {
    in_odysseus = 0
    printf "%s", odysseus_comment
    odysseus_comment = ""
  }

  # Service-level comments are held back until the next key. The block above
  # the upstream image line describes upstream images, so it goes with it.
  in_odysseus && /^    #/ {
    odysseus_comment = odysseus_comment $0 "\n"
    next
  }

  in_odysseus && /^    image: / {
    odysseus_comment = ""
    print_odysseus_image()
    next
  }

  in_odysseus && /^    build: \.$/ {
    printf "%s", odysseus_comment
    odysseus_comment = ""
    if (!odysseus_replacements) {
      print_odysseus_image()
    }
    next
  }

  in_odysseus && odysseus_comment != "" {
    printf "%s", odysseus_comment
    odysseus_comment = ""
  }

  /^  searxng:$/ {
    in_searxng = 1
    print
    next
  }

  in_searxng && /^  [[:alnum:]_.-]+:$/ {
    in_searxng = 0
  }

  in_odysseus && /^      - SEARXNG_INSTANCE=/ {
    print
    print "      - SEARXNG_GENERAL_ENGINES=${SEARXNG_GENERAL_ENGINES:-bing,duckduckgo}"
    searxng_engines_replacements++
    next
  }

  in_searxng && /^    # Pinned, not :latest/ {
    skip_upstream_searxng_comment = 1
    next
  }

  in_searxng && skip_upstream_searxng_comment && /^    #/ {
    next
  }

  in_searxng && skip_upstream_searxng_comment {
    skip_upstream_searxng_comment = 0
  }

  in_searxng && /^    image: (docker\.io\/)?searxng\/searxng:/ {
    print "    # Pinned by tag and digest: odysseus waits on this healthcheck, so a broken"
    print "    # SearXNG release stops the whole app. The nightly bundle sync proposes new"
    print "    # releases, and the full stack boots for a real search before one merges."
    print
    searxng_image_replacements++
    next
  }

  in_searxng && $0 == "    entrypoint: [\"/usr/local/searxng/.venv/bin/python\", \"-I\", \"/tmp/searxng-bootstrap.py\"]" {
    print_searxng_wrapper()
    next
  }

  in_searxng && $0 == "      - ./docker/searxng/bootstrap.py:/tmp/searxng-bootstrap.py:ro,z" {
    bootstrap_mount_removals++
    next
  }

  in_searxng && /^        if \[ ! -s \/etc\/searxng\/settings\.yml \] \|\| grep -q .* \/etc\/searxng\/settings\.yml; then$/ {
    print_settings_check()
    settings_init_replacements++
    next
  }

  in_searxng && $0 == "          sed \"s|__SEARXNG_SECRET__|$$secret|g\" /tmp/searxng-settings.yml.template > /etc/searxng/settings.yml" {
    print_settings_render("/etc/searxng/settings.yml")
    settings_render_replacements++
    next
  }

  in_searxng && /^          secret="\$\$\{SEARXNG_SECRET:-\}"$/ {
    print
    print_secret_reuse()
    secret_preserve_replacements++
    next
  }

  in_searxng && /^        exec \/usr\/local\/searxng\/entrypoint\.sh$/ {
    print "        cp /tmp/searxng-limiter.toml.template /etc/searxng/limiter.toml"
    limiter_init_replacements++
  }

  in_searxng && /^      - \.\/config\/searxng\/settings\.yml:\/tmp\/searxng-settings\.yml\.template:ro,z$/ {
    print
    print "      - ./config/searxng/limiter.toml:/tmp/searxng-limiter.toml.template:ro,z"
    limiter_mount_replacements++
    next
  }

  in_searxng && /^      - SEARXNG_SECRET=\$\{SEARXNG_SECRET:-\}$/ {
    print
    print "      - SEARXNG_CONTACT_URL=${SEARXNG_CONTACT_URL:-}"
    contact_env_replacements++
    next
  }

  in_searxng && /^      test: \["CMD-SHELL", "[^"]*python -c .*(localhost|127\.0\.0\.1):8080.*"\]$/ {
    print "      test: [\"CMD-SHELL\", \"wget --quiet --spider --header=X-Real-IP:127.0.0.1 http://localhost:8080/\"]"
    healthcheck_replacements++
    next
  }

  { print }

  END {
    shell_wrapper = settings_init_replacements == 1 \
      && settings_render_replacements == 1 \
      && secret_preserve_replacements == 1 \
      && limiter_init_replacements == 1 \
      && !searxng_wrapper_replacements \
      && !bootstrap_mount_removals
    bootstrap = searxng_wrapper_replacements == 1 \
      && bootstrap_mount_removals == 1 \
      && !settings_init_replacements \
      && !settings_render_replacements \
      && !secret_preserve_replacements \
      && !limiter_init_replacements
    if (odysseus_replacements != 1 \
        || searxng_image_replacements != 1 \
        || searxng_engines_replacements != 1 \
        || !(shell_wrapper || bootstrap) \
        || limiter_mount_replacements != 1 \
        || contact_env_replacements != 1 \
        || healthcheck_replacements != 1) {
      print "Unable to apply the Compose packaging overrides cleanly" > "/dev/stderr"
      exit 1
    }
  }
' "${upstream_dir}/docker-compose.yml" > "${compose_tmp}"

# Upstream doesn't keep its Compose pins current and we keep ours, so
# a pin of ours that is at least as new as upstream's survives the sync.
if [ -f "${target_dir}/docker-compose.yml" ]; then
  python3 "${scripts_dir}/compose_pins.py" \
    --previous "${target_dir}/docker-compose.yml" --generated "${compose_tmp}"
fi

mv "${compose_tmp}" "${target_dir}/docker-compose.yml"

{
  echo "# Image channel from ghcr.io/netspeedy/odysseusai."
  echo "# latest for stable, dev for development, X.Y.Z for a release, or upstream's"
  echo "# X.Y.Z-<sha> to pin a commit."
  echo "ODYSSEUS_IMAGE_TAG=latest"
  echo
  echo "# Reliable engines for the bundled SearXNG release."
  echo "SEARXNG_GENERAL_ENGINES=bing,duckduckgo"
  echo
  echo "# Your contact as SearXNG's operator, a URL or mailto: address. SearXNG adds it"
  echo "# to the User-Agent it sends to Wikipedia and some other sites, and its Wikipedia"
  echo "# and OpenStreetMap engines stay off until you set it."
  echo "# SEARXNG_CONTACT_URL=mailto:you@example.com"
  echo
  cat "${upstream_dir}/.env.example"
} > "${env_tmp}"

mv "${env_tmp}" "${target_dir}/.env.example"
