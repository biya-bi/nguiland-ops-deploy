#!/usr/bin/env bash

cluster_provider::get_provider() {
  local environment="${1:-}"
  local normalized_environment

  normalized_environment=$(printf '%s\n' "${environment}" | tr '[:upper:]' '[:lower:]' | xargs)

  if [[ "${normalized_environment}" != "local" ]]; then
    return
  fi

  printf '%s\n' "${NGUILAND_LOCAL_CLUSTER_PROVIDER:-docker_desktop}" |
    tr '[:upper:]' '[:lower:]' |
    xargs
}

cluster_provider::configure() {
  local provider
  provider=$(cluster_provider::get_provider "${1:-}")

  if [[ -z "${provider}" ]]; then
    return 0
  fi

  case "${provider}" in
    docker_desktop)
      local scripts_dir
      scripts_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
      . "${scripts_dir}/docker-desktop.sh"
      docker_desktop::configure
      ;;
  esac
}

cluster_provider::configure_registry_auth() {
  local provider
  provider=$(cluster_provider::get_provider "${1:-}")

  if [[ -z "${provider}" ]]; then
    return 0
  fi

  case "${provider}" in
    docker_desktop)
      local scripts_dir
      scripts_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
      . "${scripts_dir}/docker-desktop.sh"
      docker_desktop::configure_registry_auth
      ;;
  esac
}
