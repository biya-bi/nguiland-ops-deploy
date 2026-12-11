#!/usr/bin/env bash

set -euo pipefail

FORGEJO_CURL_CONNECT_TIMEOUT_SECONDS=5
FORGEJO_CURL_MAX_TIME_SECONDS=20
FORGEJO_ORGANIZATION_MAX_ATTEMPTS=10
FORGEJO_ORGANIZATION_RETRY_INTERVAL_SECONDS=2

forgejo::curl() {
  local ca_file="${1}"
  shift

  if [[ -s "${ca_file}" ]]; then
    curl --cacert "${ca_file}" "$@"
  else
    curl "$@"
  fi
}

forgejo::prepare_ca() {
  local namespace="${1}"
  local ca_file="${2}"
  local ca_cert

  # Some environments use a cluster-local CA for Forgejo. Wait for its
  # certificate resources when that flow is installed.
  if kubectl get kustomization root-ca -n "${namespace}" >/dev/null 2>&1; then
    flux::ensure_kustomization_ready "${namespace}" "root-ca" "10m" "true"
  fi
  if kubectl get kustomization root-ca-public -n "${namespace}" >/dev/null 2>&1; then
    flux::ensure_kustomization_ready "${namespace}" "root-ca-public" "10m" "true"
  fi
  if ca_cert=$(kubectl get secret root-ca-public -n cert-manager -o jsonpath='{.data.ca\.crt}' 2>/dev/null); then
    if [[ -z "${ca_cert}" ]] || ! printf '%s' "${ca_cert}" | base64 --decode >"${ca_file}"; then
      logger::error "Secret cert-manager/root-ca-public does not contain a valid ca.crt"
      return 1
    fi
    logger::info "Using the cert-manager/root-ca-public certificate for Forgejo API requests"
  else
    logger::info "No cert-manager/root-ca-public Secret is available; using the machine's default CA trust store for Forgejo API requests"
  fi
}

forgejo::write_admin_auth_config() {
  local namespace="${1}"
  local auth_file="${2}"

  if ! kubectl get secret forgejo-admin -n "${namespace}" -o json |
    jq -er '
      ((.data.username // "") | @base64d) as $username |
      ((.data.password // "") | @base64d) as $password |
      if ($username | length) == 0 or ($password | length) == 0 then
        error("administrator credentials are missing")
      else
        "header = \"Authorization: Basic " + (($username + ":" + $password) | @base64) + "\""
      end
    ' >"${auth_file}"; then
    logger::error "Could not read the Forgejo administrator credentials from ${namespace}/forgejo-admin"
    return 1
  fi
}

forgejo::send_request() {
  local ca_file="${1}"
  local auth_file="${2}"
  local response_file="${3}"
  shift 3

  forgejo::curl "${ca_file}" --silent --show-error \
    --connect-timeout "${FORGEJO_CURL_CONNECT_TIMEOUT_SECONDS}" \
    --max-time "${FORGEJO_CURL_MAX_TIME_SECONDS}" \
    --config "${auth_file}" \
    --output "${response_file}" --write-out '%{http_code}' \
    "$@"
}

forgejo::get_organization() {
  local url="${1%/}"
  local organization="${2}"
  local ca_file="${3}"
  local auth_file="${4}"
  local response_file="${5}"
  local attempt=1
  local status

  while ((attempt <= FORGEJO_ORGANIZATION_MAX_ATTEMPTS)); do
    if status=$(forgejo::send_request "${ca_file}" "${auth_file}" "${response_file}" \
      "${url}/api/v1/orgs/${organization}"); then
      case "${status}" in
        502|503|504)
          if ((attempt == FORGEJO_ORGANIZATION_MAX_ATTEMPTS)); then
            printf '%s' "${status}"
            return 0
          fi
          logger::warn "Forgejo API returned HTTP ${status} while inspecting organization ${organization} (attempt ${attempt}/${FORGEJO_ORGANIZATION_MAX_ATTEMPTS}); retrying in ${FORGEJO_ORGANIZATION_RETRY_INTERVAL_SECONDS}s"
          ;;
        *)
          printf '%s' "${status}"
          return 0
          ;;
      esac
    else
      if ((attempt == FORGEJO_ORGANIZATION_MAX_ATTEMPTS)); then
        return 1
      fi
      logger::warn "Forgejo API request failed while inspecting organization ${organization} (attempt ${attempt}/${FORGEJO_ORGANIZATION_MAX_ATTEMPTS}); retrying in ${FORGEJO_ORGANIZATION_RETRY_INTERVAL_SECONDS}s"
    fi

    sleep "${FORGEJO_ORGANIZATION_RETRY_INTERVAL_SECONDS}"
    ((attempt += 1))
  done
}

forgejo::create_organization() {
  local url="${1%/}"
  local organization="${2}"
  local ca_file="${3}"
  local auth_file="${4}"
  local response_file="${5}"
  local body

  body=$(jq -cn --arg username "${organization}" '{username:$username, visibility:"private"}')
  forgejo::send_request "${ca_file}" "${auth_file}" "${response_file}" \
    --request POST --header 'Content-Type: application/json' --data "${body}" \
    "${url}/api/v1/orgs"
}

forgejo::organization_is_private() {
  local response_file="${1}"
  [[ "$(jq -r '.visibility // ""' "${response_file}")" == "private" ]]
}

forgejo::ensure_organization() (
  local namespace="${1}"
  local credentials_namespace="${2}"
  local url="${3%/}"
  local organization="${4}"
  local auth_file response_file ca_file status visibility

  auth_file=$(mktemp)
  response_file=$(mktemp)
  ca_file=$(mktemp)
  chmod 600 "${auth_file}" "${response_file}" "${ca_file}"
  trap 'rm -f -- "${auth_file}" "${response_file}" "${ca_file}"' EXIT

  forgejo::prepare_ca "${namespace}" "${ca_file}"
  forgejo::write_admin_auth_config "${credentials_namespace}" "${auth_file}"

  if ! status=$(forgejo::get_organization "${url}" "${organization}" "${ca_file}" "${auth_file}" "${response_file}"); then
    logger::error "Could not inspect the Forgejo ${organization} organization"
    return 1
  fi

  if [[ "${status}" == "200" ]]; then
    if ! forgejo::organization_is_private "${response_file}"; then
      visibility=$(jq -r '.visibility // "unknown"' "${response_file}")
      logger::error "Forgejo organization ${organization} exists with visibility ${visibility}; expected private"
      return 1
    fi
    logger::info "Forgejo organization ${organization} already exists and is private"
    return 0
  fi

  if [[ "${status}" != "404" ]]; then
    logger::error "Could not inspect the Forgejo ${organization} organization (HTTP ${status})"
    return 1
  fi

  if ! status=$(forgejo::create_organization "${url}" "${organization}" "${ca_file}" "${auth_file}" "${response_file}"); then
    logger::error "Could not create the Forgejo ${organization} organization"
    return 1
  fi

  if [[ "${status}" == "409" ]]; then
    if ! status=$(forgejo::get_organization "${url}" "${organization}" "${ca_file}" "${auth_file}" "${response_file}"); then
      logger::error "Could not verify the concurrently created Forgejo ${organization} organization"
      return 1
    fi
    if [[ "${status}" == "200" ]] && forgejo::organization_is_private "${response_file}"; then
      logger::info "Forgejo organization ${organization} was created by another process"
      return 0
    fi
  fi

  if [[ "${status}" != "201" && "${status}" != "200" ]]; then
    logger::error "Could not create the Forgejo ${organization} organization (HTTP ${status})"
    return 1
  fi

  logger::info "Created the private Forgejo ${organization} organization"
)

forgejo::registry_secret_is_controller_managed() {
  jq -e '
    any(.metadata.ownerReferences[]?;
      .kind == "ForgejoRegistryCredentials" and .name == "registry" and .controller == true)
  ' <<<"${1}" >/dev/null
}

forgejo::registry_secret_is_bootstrap_marked() {
  local secret_json="${1}"
  local bootstrap_namespace="${2}"

  jq -e --arg namespace "${bootstrap_namespace}" \
    '.metadata.annotations["registry.nguiland.org/bootstrap-namespace"] == $namespace' \
    <<<"${secret_json}" >/dev/null
}

forgejo::get_api_url() {
  local namespace="${1}"
  local scheme host

  scheme=$(kubectl get configmap env-settings -n "${namespace}" -o jsonpath='{.data.FORGEJO_SCHEME}')
  host=$(kubectl get configmap env-settings -n "${namespace}" -o jsonpath='{.data.FORGEJO_HOST}')
  if [[ -z "${scheme}" || -z "${host}" ]]; then
    logger::error "FORGEJO_SCHEME and FORGEJO_HOST must be set in ${namespace}/env-settings"
    return 1
  fi

  printf '%s://%s' "${scheme}" "${host}"
}

forgejo::get_image_registry_host() {
  local namespace="${1}"
  local registry_host
  local registry_port

  registry_host=$(kubectl get configmap env-settings -n "${namespace}" -o jsonpath='{.data.IMAGE_REGISTRY_HOST}')
  registry_port=$(kubectl get configmap env-settings -n "${namespace}" -o jsonpath='{.data.IMAGE_REGISTRY_PORT}')
  if [[ -z "${registry_host}" || -z "${registry_port}" ]]; then
    logger::error "IMAGE_REGISTRY_HOST and IMAGE_REGISTRY_PORT must be set in ${namespace}/env-settings"
    return 1
  fi
  printf '%s:%s' "${registry_host}" "${registry_port}"
}

forgejo::apply_bootstrap_registry_credentials() {
  local bootstrap_namespace="${1}"
  local registry_host="${2}"

  if ! kubectl get secret forgejo-admin -n "${bootstrap_namespace}" -o json |
    jq -e --arg registry "${registry_host}" --arg namespace "${bootstrap_namespace}" '
      ((.data.username // "") | @base64d) as $username |
      ((.data.password // "") | @base64d) as $password |
      if ($username | length) == 0 or ($password | length) == 0 then
        error("administrator credentials are missing")
      else
        ((($username + ":" + $password) | @base64) as $auth |
          {
            apiVersion: "v1",
            kind: "Secret",
            metadata: {
              name: "forgejo-docker-config",
              namespace: $namespace,
              annotations: {"registry.nguiland.org/bootstrap-namespace": $namespace}
            },
            type: "kubernetes.io/dockerconfigjson",
            data: {
              ".dockerconfigjson": ({auths: {($registry): {auth: $auth}}} | tojson | @base64)
            }
          })
      end
    ' | kubectl apply -f - >/dev/null; then
    logger::error "Could not create the temporary ${bootstrap_namespace}/forgejo-docker-config from Forgejo administrator credentials"
    return 1
  fi

  logger::info "Created temporary ${bootstrap_namespace}/forgejo-docker-config for the bootstrap PipelineRuns"
}

forgejo::ensure_bootstrap_registry_credentials() {
  local namespace="${1}"
  local bootstrap_namespace="${2}"
  local registry_host existing_secret

  if existing_secret=$(kubectl get secret forgejo-docker-config -n "${bootstrap_namespace}" -o json 2>/dev/null); then
    if forgejo::registry_secret_is_controller_managed "${existing_secret}"; then
      logger::info "Using the Forgejo Docker credentials already managed by ForgejoRegistryCredentials"
      return 0
    fi
    if forgejo::registry_secret_is_bootstrap_marked "${existing_secret}" "${bootstrap_namespace}"; then
      logger::info "Refreshing the bootstrap-marked Forgejo Docker credentials from the administrator Secret"
    else
      logger::error "Secret ${bootstrap_namespace}/forgejo-docker-config exists but is neither controller-managed nor marked for bootstrap adoption"
      return 1
    fi
  fi

  registry_host=$(forgejo::get_image_registry_host "${namespace}")
  forgejo::apply_bootstrap_registry_credentials "${bootstrap_namespace}" "${registry_host}"
}

forgejo::verify_registry_credentials_handoff() {
  local bootstrap_namespace="${1}"
  local secret_json
  secret_json=$(kubectl get secret forgejo-docker-config -n "${bootstrap_namespace}" -o json)
  if ! jq -e '
    (.metadata.annotations["registry.nguiland.org/bootstrap-namespace"] == null) and
    any(.metadata.ownerReferences[]?;
      .kind == "ForgejoRegistryCredentials" and .name == "registry" and .controller == true)
  ' <<<"${secret_json}" >/dev/null; then
    logger::error "ForgejoRegistryCredentials became Ready without taking ownership of ${bootstrap_namespace}/forgejo-docker-config"
    return 1
  fi

  logger::info "ForgejoRegistryCredentials replaced the bootstrap credentials with its managed Docker credentials"
}

forgejo::cleanup_temporary_registry_credentials() {
  local bootstrap_namespace="${1}"
  local secret

  if secret=$(kubectl get secret forgejo-docker-config -n "${bootstrap_namespace}" -o json 2>/dev/null) &&
    ! forgejo::registry_secret_is_controller_managed "${secret}" &&
    forgejo::registry_secret_is_bootstrap_marked "${secret}" "${bootstrap_namespace}"; then
    kubectl delete secret forgejo-docker-config -n "${bootstrap_namespace}" --ignore-not-found >/dev/null 2>&1 || true
    logger::warn "Removed the temporary Forgejo bootstrap Docker credentials"
  fi
}

forgejo::remove_obsolete_registry_credentials() {
  local namespace="${1}"
  local bootstrap_namespace="${2}"

  if [[ "${namespace}" != "${bootstrap_namespace}" ]]; then
    kubectl delete secret forgejo-docker-config -n "${namespace}" --ignore-not-found >/dev/null
    logger::info "Removed the obsolete Forgejo Docker credentials from ${namespace}"
  fi
}
