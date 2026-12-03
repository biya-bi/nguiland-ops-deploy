#!/usr/bin/env bash

set -euo pipefail

scripts_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pipelines_manifest_dir="${scripts_dir}/../kubernetes/pipelines"

. "${scripts_dir}/logger.sh"
. "${scripts_dir}/yq.sh"
. "${scripts_dir}/wait-k8s-resource.sh"
. "${scripts_dir}/text.sh"

pipelines::wait_for_pipeline_exists() {
  wait_k8s_resource::wait_for_resource "${1}" "pipeline" "${2}" "exists" "${3:-10m}"
}

pipelines::copy_pipelinerun_manifest() {
  local relative_path="${1}"

  if [[ -z "${relative_path}" ]]; then
    logger::error "Relative PipelineRun manifest path must be provided"
    return 1
  fi

  local manifest_path="${pipelines_manifest_dir}/${relative_path}"

  if [[ ! -f "${manifest_path}" ]]; then
    logger::error "PipelineRun manifest not found: ${manifest_path}"
    return 1
  fi

  local tmp_file
  tmp_file=$(mktemp)
  cp "${manifest_path}" "${tmp_file}"

  echo "${tmp_file}"
}

pipelines::set_pipeline_param() {
  local name="${1}"
  local value="${2}"
  local manifest_path="${3}"

  logger::info "Setting ${name} to ${value} in manifest ${manifest_path}"
  yq::edit ".spec.params |= (map(select(.name != \"${name}\")) + [{\"name\": \"${name}\", \"value\": \"${value}\"}])" "${manifest_path}"
}

pipelines::get_registry_host() {
  local namespace="${1}"
  local registry_host

  registry_host=$(kubectl get configmap env-settings -n "${namespace}" -o jsonpath='{.data.INTERNAL_IMAGE_REGISTRY_HOST}' 2>/dev/null || echo "")
  if [[ -z "${registry_host}" ]]; then
    logger::error "Failed to retrieve INTERNAL_IMAGE_REGISTRY_HOST from env-settings ConfigMap in namespace ${namespace}"
    return 1
  fi

  printf '%s' "${registry_host}"
}

pipelines::get_registry_insecure() {
  local namespace="${1}"
  local registry_insecure

  registry_insecure=$(kubectl get configmap env-settings -n "${namespace}" -o jsonpath='{.data.INTERNAL_IMAGE_REGISTRY_INSECURE}' 2>/dev/null || echo "")
  if [[ "${registry_insecure}" != "true" && "${registry_insecure}" != "false" ]]; then
    logger::error "INTERNAL_IMAGE_REGISTRY_INSECURE in env-settings must be true or false for namespace ${namespace}"
    return 1
  fi

  printf '%s' "${registry_insecure}"
}

pipelines::set_local_forgejo_host_alias() {
  local namespace="${1}"
  local manifest_path="${2}"

  if [[ -z "${namespace}" || -z "${manifest_path}" ]]; then
    logger::error "Namespace and PipelineRun manifest path must be provided"
    return 1
  fi

  if [[ "${namespace}" != "local" ]]; then
    return 0
  fi

  local forgejo_host
  forgejo_host=$(kubectl get configmap env-settings -n "${namespace}" -o jsonpath='{.data.FORGEJO_HOST}' 2>/dev/null || echo "")
  if [[ -z "${forgejo_host}" ]]; then
    logger::error "Failed to retrieve FORGEJO_HOST from env-settings ConfigMap in namespace ${namespace}"
    return 1
  fi

  if [[ "${forgejo_host}" != *".127.0.0.1.nip.io" ]]; then
    return 0
  fi

  local ingress_ip
  ingress_ip=$(kubectl get service ingress-nginx-controller -n "${namespace}" -o jsonpath='{.spec.clusterIP}' 2>/dev/null || echo "")
  if [[ -z "${ingress_ip}" || "${ingress_ip}" == "None" ]]; then
    logger::error "Failed to retrieve the ingress-nginx-controller ClusterIP in namespace ${namespace}"
    return 1
  fi

  logger::info "Routing ${forgejo_host} to in-cluster ingress ${ingress_ip} for the PipelineRun"
  yq::edit ".spec.taskRunTemplate.podTemplate.hostAliases = ((.spec.taskRunTemplate.podTemplate.hostAliases // []) + [{\"ip\": \"${ingress_ip}\", \"hostnames\": [\"${forgejo_host}\"]}])" "${manifest_path}"
}

pipelines::set_registry_host_param() {
  local namespace="${1}"
  local manifest_path="${2}"

  if [[ -z "${namespace}" || -z "${manifest_path}" ]]; then
    logger::error "Namespace and PipelineRun manifest path must be provided"
    return 1
  fi

  local registry_host
  registry_host=$(pipelines::get_registry_host "${namespace}")
  pipelines::set_pipeline_param "registry-host" "${registry_host}" "${manifest_path}"
  pipelines::set_local_forgejo_host_alias "${namespace}" "${manifest_path}"
}

pipelines::set_docker_build_pipeline_params() {
  local namespace="${1}"
  local manifest_path="${2}"

  if [[ -z "${namespace}" || -z "${manifest_path}" ]]; then
    logger::error "Namespace and PipelineRun manifest path must be provided"
    return 1
  fi

  pipelines::set_registry_host_param "${namespace}" "${manifest_path}"
  pipelines::set_pipeline_param "always-build" "true" "${manifest_path}"

  local registry_insecure
  registry_insecure=$(pipelines::get_registry_insecure "${namespace}")

  pipelines::set_pipeline_param "registry-insecure" "${registry_insecure}" "${manifest_path}"
}

pipelines::get_registry_ca_secret_name() {
  local namespace="${1}"
  local registry_ca_secret

  if ! registry_ca_secret=$(kubectl get configmap env-settings -n "${namespace}" -o jsonpath='{.data.INTERNAL_IMAGE_REGISTRY_CA_SECRET}'); then
    logger::error "Failed to retrieve INTERNAL_IMAGE_REGISTRY_CA_SECRET from env-settings ConfigMap in namespace ${namespace}"
    return 1
  fi

  printf '%s' "${registry_ca_secret}"
}

pipelines::get_registry_ca_bundle() {
  local namespace="${1}"
  local secret_name="${2}"
  local registry_ca_bundle

  if ! registry_ca_bundle=$(kubectl get secret "${secret_name}" -n "${namespace}" -o jsonpath='{.data.ca\.crt}'); then
    logger::error "Failed to retrieve CA certificate from Secret ${secret_name} in namespace ${namespace}"
    return 1
  fi
  if [[ -z "${registry_ca_bundle}" ]]; then
    logger::error "CA certificate is missing from Secret ${secret_name} in namespace ${namespace}"
    return 1
  fi

  printf '%s' "${registry_ca_bundle}"
}

pipelines::set_registry_ca_bundle_param() {
  local namespace="${1}"
  local manifest_path="${2}"

  if [[ -z "${namespace}" || -z "${manifest_path}" ]]; then
    logger::error "Namespace and PipelineRun manifest path must be provided"
    return 1
  fi

  local registry_ca_secret
  if ! registry_ca_secret=$(pipelines::get_registry_ca_secret_name "${namespace}"); then
    return 1
  fi
  if [[ -z "${registry_ca_secret}" ]]; then
    logger::info "No additional registry CA configured for namespace ${namespace}; using the system trust store"
    return 0
  fi

  local registry_ca_bundle
  if ! registry_ca_bundle=$(pipelines::get_registry_ca_bundle "${namespace}" "${registry_ca_secret}"); then
    return 1
  fi

  logger::info "Adding CA certificate from Secret ${registry_ca_secret} in namespace ${namespace} to the PipelineRun"
  yq::edit ".spec.params |= (map(select(.name != \"registry-ca-bundle\")) + [{\"name\": \"registry-ca-bundle\", \"value\": \"${registry_ca_bundle}\"}])" "${manifest_path}"
}

pipelines::set_oci_publish_pipeline_params() {
  local namespace="${1}"
  local manifest_path="${2}"

  if [[ -z "${namespace}" || -z "${manifest_path}" ]]; then
    logger::error "Namespace and PipelineRun manifest path must be provided"
    return 1
  fi

  local registry_insecure
  registry_insecure=$(pipelines::get_registry_insecure "${namespace}")
  pipelines::set_registry_host_param "${namespace}" "${manifest_path}"
  pipelines::set_pipeline_param "registry-insecure" "${registry_insecure}" "${manifest_path}"
  pipelines::set_registry_ca_bundle_param "${namespace}" "${manifest_path}"
}

pipelines::wait_for_pipelinerun_completion() {
  local namespace="${1}"
  local pipelinerun_name="${2}"
  local timeout="${3:-1h}"

  if wait_k8s_resource::wait_for_resource "${namespace}" "pipelinerun" "${pipelinerun_name}" "condition=Succeeded" "condition=Succeeded=False" "${timeout}"; then
    logger::info "PipelineRun ${pipelinerun_name} succeeded"
    return 0
  fi

  logger::error "PipelineRun ${pipelinerun_name} failed or timed out"
  kubectl describe pipelinerun "${pipelinerun_name}" -n "${namespace}" || true
  return 1
}

pipelines::run_pipeline() {
  local namespace="${1}"
  local pipeline_namespace="${2}"
  local relative_path="${3}"
  local param_setter_func="${4:-}"

  local manifest_path
  manifest_path=$(pipelines::copy_pipelinerun_manifest "${relative_path}")
  # File created; ensure it is cleaned up even if subsequent steps fail
  trap "rm -f -- '${manifest_path}'" RETURN

  if [[ -n "${param_setter_func}" ]]; then
    "${param_setter_func}" "${namespace}" "${manifest_path}"
  fi

  logger::info "Applying PipelineRun manifest: ${manifest_path}"

  text::replace_placeholder -n "ENVIRONMENT" -v "${namespace}" -p "${manifest_path}" -i

  local pipelinerun_name
  pipelinerun_name=$(kubectl create -f "${manifest_path}" -o jsonpath='{.metadata.name}')
  logger::info "Triggered PipelineRun ${pipelinerun_name}"

  pipelines::wait_for_pipelinerun_completion "${pipeline_namespace}" "${pipelinerun_name}" "1h"
}

pipelines::run_docker_build_pipeline() {
  local namespace="${1}"
  local pipeline_namespace="${2}"
  local relative_path="${3}"
  pipelines::run_pipeline "${namespace}" "${pipeline_namespace}" "${relative_path}" "pipelines::set_docker_build_pipeline_params"
}

pipelines::run_oci_publish_pipeline() {
  local namespace="${1}"
  local pipeline_namespace="${2}"
  local relative_path="${3}"
  pipelines::run_pipeline "${namespace}" "${pipeline_namespace}" "${relative_path}" "pipelines::set_oci_publish_pipeline_params"
}

pipelines::get_pipeline_name() {
  local relative_path="${1}"
  local manifest_path="${pipelines_manifest_dir}/${relative_path}"

  if [[ ! -f "${manifest_path}" ]]; then
    logger::error "Pipeline manifest not found: ${manifest_path}"
    return 1
  fi

  yq::read ".spec.pipelineRef.name" "${manifest_path}"
}
