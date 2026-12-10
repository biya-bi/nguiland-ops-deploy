#!/usr/bin/env bash

set -euo pipefail

run::yes_or_no() {
  local question="${1}"

  while true; do
    read -p "${question} [y/n] " response
    case "${response}" in
      [yY] ) return 0;;
      [nN] ) return 1;;
    esac
  done
}

run::get_sops_age_private_key() {
  local sops_age_key_file="${1}"

  awk '/^AGE-SECRET-KEY-/ { print; exit }' "${sops_age_key_file}"
}

run::confirm_sops_age_key() {
  local sops_age_key_file="${1}"

  if [[ -z "${sops_age_key_file}" || ! -f "${sops_age_key_file}" ]]; then
    printf "SOPS_AGE_KEY_FILE must point to an existing age private key file.\n" >&2
    return 1
  fi

  local private_key
  private_key=$(run::get_sops_age_private_key "${sops_age_key_file}")
  if [[ "${private_key}" != AGE-SECRET-KEY-* ]]; then
    printf "No age private key was found in '%s'.\n" "${sops_age_key_file}" >&2
    return 1
  fi

  local question
  question=$(printf "The '%s' variable points to '%s'. Use this key for the deployment?\n" "SOPS_AGE_KEY_FILE" "${sops_age_key_file}")
  run::yes_or_no "${question}"
}

run::create_sops_age_key_secret() (
  local namespace="${1}"
  local sops_age_key_file="${2}"
  local key_file

  key_file=$(mktemp)
  trap 'rm -f -- "${key_file}"' EXIT
  chmod 600 "${key_file}"
  run::get_sops_age_private_key "${sops_age_key_file}" > "${key_file}"

  kubectl create secret generic "sops-age-keys" --namespace="${namespace}" --from-file="identity.agekey=${key_file}" --dry-run=client -o yaml | kubectl apply -f -
)

run::bootstrap_flux() {
  local namespace="${1}"
  local owner="${2}"
  local repository="${3}"
  local branch="${4}"
  local cluster="${5}"

  flux bootstrap github \
    --namespace="${namespace}" \
    --components-extra=image-reflector-controller,image-automation-controller \
    --token-auth \
    --owner="${owner}" \
    --repository="${repository}" \
    --branch="${branch}" \
    --path=clusters/"${cluster}" \
    --personal
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  scripts_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  . "${scripts_dir}/cluster-provider.sh"
  . "${scripts_dir}/flux.sh"

  cluster="${1}"
  branch="${2}"

  flux_namespace="flux-system"
  target_namespace="${cluster}"
  owner="biya-bi"
  repository="nguiland-ops-flux"

  sops_age_key_file="${SOPS_AGE_KEY_FILE:-}"

  if ! run::confirm_sops_age_key "${sops_age_key_file}"; then
    printf "Installation cancelled.\n" >&2
    exit 1
  fi

  cluster_provider::configure "${cluster}"

  run::bootstrap_flux "${flux_namespace}" "${owner}" "${repository}" "${branch}" "${cluster}"
  run::create_sops_age_key_secret "${flux_namespace}" "${sops_age_key_file}"
  flux::ensure_kustomization_ready "${flux_namespace}" "namespace" "15m"

  # Invoke deploy.sh after run::bootstrap_flux completes.
  # The deploy.sh script is expected to live alongside this start script.
  "${scripts_dir}/deploy.sh" "${cluster}" "${target_namespace}"
fi
