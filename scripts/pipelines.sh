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
  local namespace="${1:-}"
  local bootstrap_namespace="${2:-}"
  local relative_path="${3:-}"
  local param_setter_func="${4:-}"
  local bootstrap_organization="${5:-}"

  if [[ -z "${namespace}" || -z "${bootstrap_namespace}" || -z "${relative_path}" || -z "${bootstrap_organization}" ]]; then
    logger::error "Environment namespace, bootstrap namespace, PipelineRun manifest path, and bootstrap organization are required"
    return 1
  fi

  local manifest_path
  manifest_path=$(pipelines::copy_pipelinerun_manifest "${relative_path}")
  # File created; ensure it is cleaned up even if subsequent steps fail
  trap "rm -f -- '${manifest_path}'" RETURN

  if [[ -n "${param_setter_func}" ]]; then
    "${param_setter_func}" "${namespace}" "${manifest_path}"
  fi

  logger::info "Applying PipelineRun manifest: ${manifest_path}"

  text::replace_placeholder -n "ENVIRONMENT" -v "${namespace}" -p "${manifest_path}" -i
  text::replace_placeholder -n "BOOTSTRAP_NAMESPACE" -v "${bootstrap_namespace}" -p "${manifest_path}" -i
  text::replace_placeholder -n "BOOTSTRAP_ORGANIZATION" -v "${bootstrap_organization}" -p "${manifest_path}" -i

  local pipelinerun_name
  pipelinerun_name=$(kubectl create -f "${manifest_path}" -o jsonpath='{.metadata.name}')
  logger::info "Triggered PipelineRun ${pipelinerun_name}"

  pipelines::wait_for_pipelinerun_completion "${bootstrap_namespace}" "${pipelinerun_name}" "1h"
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
