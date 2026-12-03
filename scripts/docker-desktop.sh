#!/usr/bin/env bash

set -euo pipefail

scripts_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "${scripts_dir}/logger.sh"

docker_desktop::require_node_container() {
  local node_container="${1}"

  if ! kubectl get node "${node_container}" >/dev/null 2>&1; then
    logger::error "Docker Desktop node '${node_container}' is not available in the current Kubernetes context."
    return 1
  fi

  if ! docker container inspect "${node_container}" >/dev/null 2>&1; then
    logger::error "Docker Desktop node container '${node_container}' is not available."
    return 1
  fi
}

docker_desktop::registry_auth_hosts_toml() {
  cat <<'HOSTS_TOML'
server = "https://forgejo.127.0.0.1.nip.io"

[host."https://forgejo.127.0.0.1.nip.io"]
  capabilities = ["pull", "resolve"]
  ca = "/etc/containerd/certs.d/host.docker.internal:80/forgejo-root-ca.crt"
HOSTS_TOML
}

docker_desktop::configure_registry() {
  local node_container="${NGUILAND_DOCKER_DESKTOP_NODE:-desktop-control-plane}"
  local registry_auth_config

  if ! docker_desktop::require_node_container "${node_container}"; then
    return 1
  fi
  registry_auth_config=$(docker_desktop::registry_auth_hosts_toml)

  if ! docker exec "${node_container}" sh -ec '
    config_path="/etc/containerd/certs.d/host.docker.internal:80/hosts.toml"
    expected="server = \"http://host.docker.internal:80\""
    expected_auth_config="$1"

    if [ -f "$config_path" ]; then
      current=$(cat "$config_path")
      if [ "$current" != "$expected" ] && [ "$current" != "$expected_auth_config" ]; then
        printf "Unexpected existing config at %s; refusing to overwrite it.\\n" "$config_path" >&2
        exit 1
      fi
    else
      mkdir -p "$(dirname "$config_path")"
      printf "%s\\n" "$expected" > "$config_path"
    fi
  ' sh "${registry_auth_config}"; then
    logger::error "Failed to configure the Docker Desktop containerd registry route."
    return 1
  fi

  logger::info "Configured Docker Desktop containerd to use the local Forgejo registry endpoint."
}

docker_desktop::configure_registry_auth() {
  local node_container="${NGUILAND_DOCKER_DESKTOP_NODE:-desktop-control-plane}"
  local token_realm_host="forgejo.127.0.0.1.nip.io"
  local ingress_controller_ip
  local root_ca_base64

  if ! docker_desktop::require_node_container "${node_container}"; then
    return 1
  fi

  if ! kubectl wait --for=create configmap/ingress-controller-vars -n local --timeout=10m >/dev/null; then
    logger::error "Timed out waiting for ConfigMap local/ingress-controller-vars."
    return 1
  fi
  if ! kubectl wait --for=create secret/root-ca -n local --timeout=10m >/dev/null; then
    logger::error "Timed out waiting for Secret local/root-ca."
    return 1
  fi

  ingress_controller_ip=$(kubectl get configmap ingress-controller-vars -n local -o jsonpath='{.data.INGRESS_CONTROLLER_IP}')
  if [[ ! "${ingress_controller_ip}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    logger::error "ConfigMap local/ingress-controller-vars has an invalid INGRESS_CONTROLLER_IP."
    return 1
  fi

  if ! docker exec -i "${node_container}" sh -s -- "${ingress_controller_ip}" "${token_realm_host}" <<'NODE_SCRIPT'
set -eu

ingress_ip="$1"
token_realm_host="$2"
tmp_file=$(mktemp)
trap 'rm -f "$tmp_file"' EXIT

awk -v hostname="$token_realm_host" '
  {
    found = 0
    for (i = 2; i <= NF; i++) {
      if ($i == hostname) found = 1
    }
    if (!found) print
  }
' /etc/hosts > "$tmp_file"
printf "%s\t%s\n" "$ingress_ip" "$token_realm_host" >> "$tmp_file"
cat "$tmp_file" > /etc/hosts
NODE_SCRIPT
  then
    logger::error "Failed to configure the Docker Desktop node's Forgejo token-realm host mapping."
    return 1
  fi

  root_ca_base64=$(kubectl get secret root-ca -n local -o jsonpath='{.data.ca\.crt}')
  if [[ -z "${root_ca_base64}" ]]; then
    logger::error "Secret local/root-ca does not contain ca.crt."
    return 1
  fi

  if ! printf '%s' "${root_ca_base64}" | base64 --decode | docker exec -i "${node_container}" sh -ec 'mkdir -p /etc/containerd/certs.d/host.docker.internal:80 && cat > /etc/containerd/certs.d/host.docker.internal:80/forgejo-root-ca.crt'; then
    logger::error "Failed to install the local Root CA for the Docker Desktop containerd registry."
    return 1
  fi

  if ! docker_desktop::registry_auth_hosts_toml | docker exec -i "${node_container}" sh -ec 'cat > /etc/containerd/certs.d/host.docker.internal:80/hosts.toml'; then
    logger::error "Failed to configure the Docker Desktop containerd TLS route for Forgejo."
    return 1
  fi

  logger::info "Configured Docker Desktop containerd DNS and CA trust for Forgejo image pulls."
}

docker_desktop::configure() {
  docker_desktop::configure_registry
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  docker_desktop::configure
fi
