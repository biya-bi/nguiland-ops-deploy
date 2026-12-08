#!/usr/bin/env bash

# -----------------------------------------------------------------------------
# Environment Variables (Optional Overrides)
# -----------------------------------------------------------------------------
# NGUILAND_PORT_FORWARD_ADDRESS  : The IP or hostname to bind the tunnels to.
#                                  Defaults to 'localhost'.
#                                  Example: export NGUILAND_PORT_FORWARD_ADDRESS="10.0.0.2"
# -----------------------------------------------------------------------------

set -euo pipefail

scripts_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

. "${scripts_dir}/yq.sh"
. "${scripts_dir}/pipelines.sh"
. "${scripts_dir}/port-forward.sh"
. "${scripts_dir}/flux.sh"
. "${scripts_dir}/logger.sh"
. "${scripts_dir}/cluster-provider.sh"
. "${scripts_dir}/forgejo.sh"

forgejo_dependent_releases=()
bootstrap_forgejo_dependent_releases=()
deployment_namespace=""
bootstrap_namespace="platform"
bootstrap_organization="platform"

deploy::cleanup_terminal() {
  printf '\033[?25h'
}

deploy::cleanup_on_exit() {
  local exit_status=$?

  forgejo::cleanup_temporary_registry_credentials "${bootstrap_namespace}"
  deploy::resume_forgejo_dependent_releases
  deploy::cleanup_terminal
  return "${exit_status}"
}

deploy::resume_forgejo_dependent_releases() {
  if [[ -n "${deployment_namespace}" && ${#forgejo_dependent_releases[@]} -gt 0 ]]; then
    flux::resume_helmreleases "${deployment_namespace}" "${forgejo_dependent_releases[@]}" || true
  fi
  if [[ -n "${bootstrap_namespace}" && ${#bootstrap_forgejo_dependent_releases[@]} -gt 0 ]]; then
    flux::resume_helmreleases "${bootstrap_namespace}" "${bootstrap_forgejo_dependent_releases[@]}" || true
  fi
}
trap deploy::cleanup_on_exit EXIT
trap 'exit 130' INT

deploy::wait_for_registry_credentials_handoff() {
  local bootstrap_namespace="${1}"

  if [[ " ${bootstrap_forgejo_dependent_releases[*]} " == *" forgejo-registry-provisioner "* ]]; then
    flux::resume_helmreleases "${bootstrap_namespace}" "forgejo-registry-provisioner"
  fi
  flux::ensure_helm_release_ready "${bootstrap_namespace}" "forgejo-registry-provisioner" "15m"
  wait_k8s_resource::wait_for_resource "${bootstrap_namespace}" "forgejoregistrycredentials" "registry" "condition=Ready" "10m"
  forgejo::verify_registry_credentials_handoff "${bootstrap_namespace}"
}

deploy::bootstrap_registry_provisioner() {
  local namespace="${1}"
  local bootstrap_namespace="${2}"
  local bootstrap_organization="${3}"

  deploy::publish_registry_provisioner_image "${namespace}" "${bootstrap_namespace}" "${bootstrap_organization}"
  deploy::publish_registry_provisioner_chart "${namespace}" "${bootstrap_namespace}" "${bootstrap_organization}"
  deploy::wait_for_registry_credentials_handoff "${bootstrap_namespace}"
}

deploy::reconcile_git_event_listener_chart() {
  local release_namespace="${1}"
  local release_name="git-event-listener"

  if ! kubectl get helmrelease "${release_name}" -n "${release_namespace}" >/dev/null 2>&1; then
    return 0
  fi

  local chart_name="${release_namespace}-${release_name}"
  flux::wait_for_helmchart_exists "${release_namespace}" "${chart_name}" "1m"
  flux::reconcile_helm_chart "${release_namespace}" "${chart_name}"
}

deploy::wait_for_pipelinerun_dependencies() {
  local bootstrap_namespace="${1}"
  local git_repository_name="${2}"

  flux::ensure_git_repository_ready "${bootstrap_namespace}" "${git_repository_name}" "10m"
  wait_k8s_resource::wait_for_resource "${bootstrap_namespace}" "secret" "forgejo-docker-config" "exists" "10m"
  wait_k8s_resource::wait_for_resource "${bootstrap_namespace}" "secret" "ssh-credentials" "exists" "10m"
  wait_k8s_resource::wait_for_resource "${bootstrap_namespace}" "serviceaccount" "tekton-pipeline-runner" "exists" "10m"
}

deploy::publish_git_event_listener_image() {
  local namespace="${1}"
  local bootstrap_namespace="${2}"
  local bootstrap_organization="${3}"
  local manifest_path="infra/go/git-event-listener.yaml"

  deploy::wait_for_pipelinerun_dependencies "${bootstrap_namespace}" "apps-git-event-listener"
  pipelines::run_pipeline "${namespace}" "${bootstrap_namespace}" "${manifest_path}" "" "${bootstrap_organization}"
}

deploy::publish_git_event_listener_chart() {
  local namespace="${1}"
  local bootstrap_namespace="${2}"
  local bootstrap_organization="${3}"
  local manifest_path="infra/helm/git-event-listener.yaml"

  deploy::wait_for_pipelinerun_dependencies "${bootstrap_namespace}" "charts-git-event-listener"
  pipelines::run_pipeline "${namespace}" "${bootstrap_namespace}" "${manifest_path}" "" "${bootstrap_organization}"
}

deploy::publish_registry_provisioner_image() {
  local namespace="${1}"
  local bootstrap_namespace="${2}"
  local bootstrap_organization="${3}"
  local manifest_path="infra/go/forgejo-registry-provisioner.yaml"

  deploy::wait_for_pipelinerun_dependencies "${bootstrap_namespace}" "apps-forgejo-registry-provisioner"
  pipelines::run_pipeline "${namespace}" "${bootstrap_namespace}" "${manifest_path}" "" "${bootstrap_organization}"
}

deploy::publish_registry_provisioner_chart() {
  local namespace="${1}"
  local bootstrap_namespace="${2}"
  local bootstrap_organization="${3}"
  local manifest_path="infra/helm/forgejo-registry-provisioner.yaml"

  deploy::wait_for_pipelinerun_dependencies "${bootstrap_namespace}" "charts-forgejo-registry-provisioner"
  pipelines::run_pipeline "${namespace}" "${bootstrap_namespace}" "${manifest_path}" "" "${bootstrap_organization}"
}

deploy::run() {
  local environment="${1:-}"
  local namespace="${2:-}"
  if [ -z "$environment" ]; then
    logger::error "environment is required"
    exit 1
  fi
  if [ -z "$namespace" ]; then
    logger::error "namespace is required"
    exit 1
  fi

  # Flux creates the environment namespace; wait before querying resources in it.
  flux::wait_for_kustomization "flux-system" "namespace" "15m"

  cluster_provider::configure "$environment"

  local port_forward_enabled=false
  if port_forward::enable "$environment"; then
    port_forward_enabled=true
  fi

  local forgejo_release_name="forgejo"
  local ingress_ip_discoverer_release_name="ingress-ip-discoverer"
  local postgres_kustomization_name="postgres"
  local chart_git_repo_name="nguiland-ops-helm"
  local cicd_namespace="cicd"
  local tekton_catalog_namespace="tekton-catalog"

  # The local ingress IP is consumed by other common resources, so ensure the
  # discoverer has populated it before proceeding with the rest of the deploy.
  flux::ensure_kustomization_ready "${namespace}" "common" "15m"
  # Local Forgejo and Keycloak releases depend on certificates issued in platform.
  flux::ensure_kustomization_ready "${namespace}" "platform-certificates" "15m" "true"
  flux::ensure_helm_release_ready "${namespace}" "${ingress_ip_discoverer_release_name}" "15m" "true"

  # The projects Kustomization brings in project related resources,
  # so wait for it before proceeding.
  flux::ensure_kustomization_ready "${namespace}" "projects" "15m"

  # The cicd Kustomization creates the nguiland-ops-helm GitRepository,
  # so wait for it before waiting for that repository to become Ready.
  flux::ensure_kustomization_ready "${namespace}" "cicd" "15m"

  # Wait for the primary chart Git repository to be ready. This prevents
  # race conditions where HelmReleases are reconciled before Flux has
  # materialized the internal HelmChart proxy objects.
  flux::ensure_git_repository_ready "${cicd_namespace}" "${chart_git_repo_name}" "10m"

  deployment_namespace="${namespace}"
  forgejo_dependent_releases=()
  bootstrap_forgejo_dependent_releases=()
  local line
  while IFS= read -r line || [[ -n "$line" ]]; do
    forgejo_dependent_releases+=("$line")
  done < <(flux::get_dependent_helmreleases "${namespace}" "${bootstrap_namespace}" "${forgejo_release_name}")

  while IFS= read -r line || [[ -n "$line" ]]; do
    bootstrap_forgejo_dependent_releases+=("$line")
  done < <(flux::get_dependent_helmreleases "${bootstrap_namespace}" "${bootstrap_namespace}" "${forgejo_release_name}")

  if [[ ${#forgejo_dependent_releases[@]} -gt 0 ]]; then
    flux::suspend_helmreleases "${namespace}" "${forgejo_dependent_releases[@]}"
  fi
  if [[ ${#bootstrap_forgejo_dependent_releases[@]} -gt 0 ]]; then
    flux::suspend_helmreleases "${bootstrap_namespace}" "${bootstrap_forgejo_dependent_releases[@]}"
  fi

  # Wait for the PostgreSQL Cluster Kustomization where this environment manages the database.
  flux::ensure_kustomization_ready "${namespace}" "${postgres_kustomization_name}" "10m" "true"

  flux::ensure_helm_release_ready "${bootstrap_namespace}" "${forgejo_release_name}" "15m"

  local forgejo_api_url
  forgejo_api_url=$(forgejo::get_api_url "${namespace}")

  forgejo::ensure_organization "${namespace}" "${bootstrap_namespace}" "${forgejo_api_url}" "${bootstrap_organization}"
  forgejo::ensure_bootstrap_registry_credentials "${namespace}" "${bootstrap_namespace}"

  # Kubelet image pulls happen on the node before a pod can use hostAliases.
  cluster_provider::configure_registry_auth "${environment}"

  # The tekton-catalog Kustomization creates the Tekton resources,
  # so wait for it before working with Tekton pipelines.
  flux::ensure_kustomization_ready "${namespace}" "tekton-catalog" "15m" "true"

  flux::wait_for_helmrepository_exists "${bootstrap_namespace}" "oci-registry" "10m"
  forgejo::remove_obsolete_registry_credentials "${namespace}" "${bootstrap_namespace}"
  pipelines::wait_for_pipeline_exists "${tekton_catalog_namespace}" "go-docker" "15m"
  pipelines::wait_for_pipeline_exists "${tekton_catalog_namespace}" "docker-build" "15m"
  pipelines::wait_for_pipeline_exists "${tekton_catalog_namespace}" "helm-chart-oci-publish" "15m"
  pipelines::wait_for_pipeline_exists "${tekton_catalog_namespace}" "helm-publish" "15m"

  deploy::bootstrap_registry_provisioner "${namespace}" "${bootstrap_namespace}" "${bootstrap_organization}"

  deploy::publish_git_event_listener_image "${namespace}" "${bootstrap_namespace}" "${bootstrap_organization}"
  deploy::publish_git_event_listener_chart "${namespace}" "${bootstrap_namespace}" "${bootstrap_organization}"

  local docker_build_manifest_path="infra/docker/build.yaml"
  local oci_publish_manifest_path="infra/oci/publish.yaml"

  pipelines::run_docker_build_pipeline "${namespace}" "${bootstrap_namespace}" "${docker_build_manifest_path}" "${bootstrap_organization}"
  pipelines::run_oci_publish_pipeline "${namespace}" "${bootstrap_namespace}" "${oci_publish_manifest_path}" "${bootstrap_organization}"

  deploy::reconcile_git_event_listener_chart "${bootstrap_namespace}"

  # Resume chart consumers after the OCI publish pipeline has completed.
  if [[ ${#forgejo_dependent_releases[@]} -gt 0 ]]; then
    flux::resume_helmreleases "${namespace}" "${forgejo_dependent_releases[@]}"
  fi
  if [[ ${#bootstrap_forgejo_dependent_releases[@]} -gt 0 ]]; then
    flux::resume_helmreleases "${bootstrap_namespace}" "${bootstrap_forgejo_dependent_releases[@]}"
  fi

  flux::ensure_helm_release_ready "${bootstrap_namespace}" "git-event-listener" "15m" "true"

  # Ensure the common kustomization is ready.
  flux::ensure_kustomization_ready "${namespace}" "common"

  if [[ "$port_forward_enabled" == "true" ]]; then
    "${scripts_dir}/port-forward.sh" "${bootstrap_namespace}"
  fi
}

# Direct-execution guard: only invoke deploy when this script is executed directly,
# not when it is sourced into another shell.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  deploy::run "$@"
fi
