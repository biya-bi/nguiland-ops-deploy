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
  ca = "/etc/containerd/certs.d/host.docker.internal:443/forgejo-root-ca.crt"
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
    config_path="/etc/containerd/certs.d/host.docker.internal:443/hosts.toml"
    expected="server = \"https://host.docker.internal:443\""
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
  local expected_rewrite="rewrite name exact ${token_realm_host} ingress-nginx-controller.local.svc.cluster.local"
  local upstream_dns_servers
  local expected_forward
  local requested_at
  local reconcile_deadline
  local forward_configured=false
  local cluster_dns_ip
  local corefile
  local root_ca_base64

  if ! docker_desktop::require_node_container "${node_container}"; then
    return 1
  fi

  if ! kubectl wait --for=condition=Ready kustomization/common -n local --timeout=10m >/dev/null; then
    logger::error "Timed out waiting for Kustomization local/common."
    return 1
  fi
  if ! kubectl wait --for=create secret/root-ca -n local --timeout=10m >/dev/null; then
    logger::error "Timed out waiting for Secret local/root-ca."
    return 1
  fi
  if ! kubectl wait --for=create service/kube-dns -n kube-system --timeout=10m >/dev/null; then
    logger::error "Timed out waiting for Service kube-system/kube-dns."
    return 1
  fi

  corefile=$(kubectl get configmap coredns -n kube-system -o jsonpath='{.data.Corefile}')
  if [[ "${corefile}" != *"${expected_rewrite}"* ]]; then
    logger::error "CoreDNS is missing the local Forgejo token-realm rewrite."
    return 1
  fi

  if kubectl get configmap local-dns -n local >/dev/null 2>&1; then
    if ! upstream_dns_servers=$(kubectl get configmap local-dns -n local -o jsonpath='{.data.LOCAL_DNS_SERVER}'); then
      logger::error "Failed to read the local DNS upstream from ConfigMap local/local-dns."
      return 1
    fi
  else
    if ! upstream_dns_servers=$(docker exec -i "${node_container}" sh -s <<'NODE_SCRIPT'
set -eu
awk '$1 == "nameserver" { if (servers != "") servers = servers " "; servers = servers $2 } END { print servers }' /etc/resolv.conf
NODE_SCRIPT
); then
      logger::error "Failed to read the Docker Desktop node's current DNS upstream."
      return 1
    fi
  fi

  upstream_dns_servers=$(printf '%s' "${upstream_dns_servers}" | awk '{$1 = $1; print}')
  if [[ -z "${upstream_dns_servers}" || ! "${upstream_dns_servers}" =~ ^[0-9A-Fa-f:.[:space:]]+$ ]]; then
    logger::error "The Docker Desktop node has no valid DNS upstream in /etc/resolv.conf."
    return 1
  fi

  cluster_dns_ip=$(kubectl get service kube-dns -n kube-system -o jsonpath='{.spec.clusterIP}')
  if [[ ! "${cluster_dns_ip}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    logger::error "Service kube-system/kube-dns has an invalid ClusterIP."
    return 1
  fi
  if [[ " ${upstream_dns_servers} " == *" ${cluster_dns_ip} "* ]]; then
    logger::error "The Docker Desktop node already uses kube-dns as its resolver, but the original DNS upstream is unavailable."
    return 1
  fi

  expected_forward="forward . ${upstream_dns_servers} {"
  if [[ "${corefile}" != *"${expected_forward}"* ]]; then
    if ! kubectl create configmap local-dns -n local --from-literal="LOCAL_DNS_SERVER=${upstream_dns_servers}" --dry-run=client -o yaml | kubectl apply -f - >/dev/null; then
      logger::error "Failed to publish the local DNS upstream to Flux."
      return 1
    fi

    requested_at=$(date +%s)
    if ! kubectl patch kustomization common -n local --type merge -p "{\"metadata\":{\"annotations\":{\"reconcile.toolkit.fluxcd.io/requestedAt\":\"${requested_at}\"}}}" >/dev/null; then
      logger::error "Failed to request reconciliation of Kustomization local/common."
      return 1
    fi

    reconcile_deadline=$((SECONDS + 600))
    while ((SECONDS < reconcile_deadline)); do
      if corefile=$(kubectl get configmap coredns -n kube-system -o jsonpath='{.data.Corefile}') && [[ "${corefile}" == *"${expected_forward}"* ]]; then
        forward_configured=true
        break
      fi
      sleep 2
    done

    if [[ "${forward_configured}" != true ]]; then
      logger::error "Flux did not configure CoreDNS to forward through the Docker Desktop node's DNS upstream."
      return 1
    fi

    if ! kubectl rollout restart deployment/coredns -n kube-system >/dev/null || ! kubectl rollout status deployment/coredns -n kube-system --timeout=5m >/dev/null; then
      logger::error "Failed to restart CoreDNS with the discovered Docker Desktop DNS upstream."
      return 1
    fi
  fi

  if ! docker exec "${node_container}" sh -ec 'printf "nameserver %s\noptions ndots:0\n" "$1" > /etc/resolv.conf' sh "${cluster_dns_ip}"; then
    logger::error "Failed to configure the Docker Desktop node to use cluster DNS."
    return 1
  fi

  root_ca_base64=$(kubectl get secret root-ca -n local -o jsonpath='{.data.ca\.crt}')
  if [[ -z "${root_ca_base64}" ]]; then
    logger::error "Secret local/root-ca does not contain ca.crt."
    return 1
  fi

  if ! printf '%s' "${root_ca_base64}" | base64 --decode | docker exec -i "${node_container}" sh -ec 'mkdir -p /etc/containerd/certs.d/host.docker.internal:443 && cat > /etc/containerd/certs.d/host.docker.internal:443/forgejo-root-ca.crt'; then
    logger::error "Failed to install the local Root CA for the Docker Desktop containerd registry."
    return 1
  fi

  if ! docker_desktop::registry_auth_hosts_toml | docker exec -i "${node_container}" sh -ec 'cat > /etc/containerd/certs.d/host.docker.internal:443/hosts.toml'; then
    logger::error "Failed to configure the Docker Desktop containerd TLS route for Forgejo."
    return 1
  fi

  logger::info "Configured Docker Desktop node DNS and containerd CA trust for Forgejo image pulls."
}

docker_desktop::configure() {
  docker_desktop::configure_registry
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  docker_desktop::configure
fi
