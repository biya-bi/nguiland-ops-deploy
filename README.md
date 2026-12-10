# Contents

- [Prepare secret encryption](#prepare-secret-encryption)
- [Bootstrap a cluster](#bootstrap-a-cluster)
- [On-premises setup](#on-premises-setup)
- [Docker Desktop local cluster](#docker-desktop-local-cluster)
- [Forgejo registry](#forgejo-registry)
- [Run pipelines manually](#run-pipelines-manually)
- [Kubernetes Dashboard](#kubernetes-dashboard)
- [Flux UI](#flux-ui)
- [Clean up PipelineRuns](#clean-up-pipelineruns)
- [Clean up Docker resources](#clean-up-docker-resources)
- [Tekton](#tekton)
- [GitHub Container Registry](#github-container-registry)
- [Let's Encrypt certificates](#lets-encrypt-certificates)
- [Scripts](#scripts)

## Prepare secret encryption

Before bootstrapping a cluster, create an age key for SOPS and point `SOPS_AGE_KEY_FILE` to it. Use a separate directory for each environment:

```bash
ENVIRONMENT=local
SOPS_AGE_DIR="${HOME}/.nguiland/${ENVIRONMENT}/sops/age"
mkdir -p "${SOPS_AGE_DIR}"
KEYS_FILE="${SOPS_AGE_DIR}/keys.txt"
age-keygen -o "$KEYS_FILE"
chmod 600 "$KEYS_FILE"
export SOPS_AGE_KEY_FILE="${KEYS_FILE}"
```

## Bootstrap a cluster

Run the bootstrap script with the environment name and the branch Flux should use. It bootstraps Flux and starts deployment:

```bash
./scripts/run.sh local develop
```

Replace `local` and `develop` with the environment and branch you want to use.

## On-premises setup

An on-premises deployment needs a WireGuard VPN, a reverse proxy, local host entries, and a Kubernetes cluster.

### WireGuard VPN

Sample client and server configurations are in `on-premises/wireguard`. The [WireGuard setup guide](https://docs.vultr.com/how-to-install-wireguard-vpn-on-debian-12) is one reference for installing WireGuard on Debian.

### Nginx reverse proxy

Install Nginx on the cloud VM and use `on-premises/nginx/nguiland.org` as a starting point. The example redirects HTTP traffic to HTTPS and assumes the WireGuard client address is `10.0.0.2`.

### Host entries

Add these entries to `/etc/hosts` on the on-premises machine:
```
127.0.0.1 keycloak.${ENVIRONMENT}
127.0.0.1 angular-frontend.ostock
127.0.0.1 gateway-service.ostock
```
### Kubernetes cluster

Clone this repository on the on-premises machine. From its root, bootstrap the integration environment with:

```bash
./scripts/run.sh int develop
```

After deployment, you can reach Forgejo through the `forgejo-http` service. Forward the service to the WireGuard client address and verify the connection:

```bash
kubectl port-forward svc/forgejo-http 9002:3000 -n platform --address=10.0.0.2
curl http://10.0.0.2:9002
```
## Docker Desktop local cluster

The local setup currently supports Docker Desktop's kind-based Kubernetes cluster. It configures the cluster node to pull images from the local Forgejo registry. The helper expects the node container to be named `desktop-control-plane`; set `NGUILAND_DOCKER_DESKTOP_NODE` to use a different name.

The deployment script configures this route automatically. If Docker Desktop recreates the cluster, run the helper again:

```bash
./scripts/docker-desktop.sh
```

The node-level setting is lost when Docker Desktop recreates the cluster.

`NGUILAND_LOCAL_CLUSTER_PROVIDER` defaults to `docker_desktop` for the local environment. If you use another provider, set this variable to its name and configure that provider to pull from the registry.

## Forgejo registry

Forgejo stores the container images and Helm charts used by deployment pipelines. `IMAGE_REGISTRY_HOST` and `IMAGE_REGISTRY_PORT` together set the HTTPS registry address. Registry certificates are trusted through the CA bundle distributed to tenant pods and configured for Docker Desktop's container runtime.

Before running the requested pipelines, the deployment script publishes the images and charts needed to bring up the registry.

Image and chart publishing runs use generated names and remain in the `platform` namespace after completion. Each deployment creates new runs, so failed runs can be retried without deleting earlier ones.

## Run pipelines manually

PipelineRun manifests are in `kubernetes/pipelines`. Create one with `kubectl create -f <manifest_path>`. Before running it, check that its namespace and environment settings match your cluster.

For a full build, run the pipelines in this order:

```bash
kubectl create -f kubernetes/pipelines/infra/maven/dependencies.yaml
kubectl create -f kubernetes/pipelines/infra/maven/ms-parent.yaml
kubectl create -f kubernetes/pipelines/infra/maven/io-utils.yaml
kubectl create -f kubernetes/pipelines/infra/maven/web-oauth2.yaml
kubectl create -f kubernetes/pipelines/infra/maven/orm.yaml
kubectl create -f kubernetes/pipelines/infra/maven/dto.yaml
kubectl create -f kubernetes/pipelines/infra/maven/rest.yaml
kubectl create -f kubernetes/pipelines/ostock/maven/dto.yaml
kubectl create -f kubernetes/pipelines/ostock/maven/orm.yaml
kubectl create -f kubernetes/pipelines/ostock/maven/cross-cutting-concerns.yaml
kubectl create -f kubernetes/pipelines/ostock/maven/ms-parent.yaml
kubectl create -f kubernetes/pipelines/ostock/maven/config-service.yaml
kubectl create -f kubernetes/pipelines/ostock/maven/eureka-service.yaml
kubectl create -f kubernetes/pipelines/ostock/maven/gateway-service.yaml
kubectl create -f kubernetes/pipelines/ostock/maven/license-service.yaml
kubectl create -f kubernetes/pipelines/ostock/maven/organization-service.yaml
kubectl create -f kubernetes/pipelines/ostock/node/angular-frontend.yaml
```
View PipelineRun logs with:

```bash
tkn pipelinerun logs -n infra -f
```
## Kubernetes Dashboard

To install and access the Kubernetes Dashboard:
```
# Install the Kubernetes Dashboard
kubectl apply -f https://raw.githubusercontent.com/kubernetes/dashboard/v2.7.0/aio/deploy/recommended.yaml
# Create the Kubernetes admin user
kubectl apply -f kubernetes/dashboards/kubernetes-dashboard-admin-user.yaml
# Create the Kubernetes admin user token
kubectl -n kubernetes-dashboard create token admin-user
# Expose the kubernetes-dashboard service
kubectl -n kubernetes-dashboard port-forward svc/kubernetes-dashboard 8443:443
```
## Flux UI

To access Flux resources in a browser, install Capacitor and forward its service:
```
# Install Capacitor
kubectl apply -f kubernetes/dashboards/capacitor.yaml
# Expose the capacitor service
kubectl -n flux-system port-forward svc/capacitor 9000
```
## Clean up PipelineRuns

Use these commands to delete completed PipelineRuns or runs with the listed name prefixes:
```
# Delete non-running pipeline runs
tkn pipelinerun ls -n infra --no-headers=true -o json | jq -r '.items[] | select(.status.conditions[].reason!="Running") | .metadata.name' | awk '{print $1}' | xargs tkn pipelinerun -n infra delete --force
# Delete each node-helm pipeline run whose name starts with node-helm-run
tkn pipelinerun list -n infra --no-headers=true | awk '/node-helm-run/{print $1}' | xargs tkn pipelinerun -n infra delete --force
# Delete each node-helm pipeline run whose name starts with maven-helm-run
tkn pipelinerun list -n infra --no-headers=true | awk '/maven-helm-run/{print $1}' | xargs tkn pipelinerun -n infra delete --force
# Delete each node-helm pipeline run whose name starts with maven-lib-run
tkn pipelinerun list -n infra --no-headers=true | awk '/maven-lib-run/{print $1}' | xargs tkn pipelinerun -n infra delete --force
```
## Clean up Docker resources

These commands remove containers, images, or other unused Docker resources. Use them only on a development machine; pruning can delete volumes that are not currently attached to a container.
```
# Remove all containers
docker rm -f $(docker ps -a -q)
# Remove all images
docker rmi -f $(docker images -a -q)
# Remove all resources (unused containers, volumes, and networks in addition to images)
docker system prune -a -f
```
## Tekton

List Tekton services with:
```
# Get Tekton pipeline services
kubectl get svc -n tekton-pipelines
```
## GitHub Container Registry

Log in with a GitHub personal access token that can access the required images:
```
echo "$GITHUB_PERSONAL_ACCESS_TOKEN" | docker login ghcr.io -u <GITHUB_USERNAME> --password-stdin
```

## Let's Encrypt certificates

Run certificate commands on the cloud VM that receives application traffic.

### Manual issuance

This command requests a wildcard certificate and prompts you to add a DNS TXT record for `_acme-challenge.nguiland.org`:
```
sudo certbot certonly --server https://acme-v02.api.letsencrypt.org/directory --manual --preferred-challenges dns -d *.nguiland.org
```
### Automatic renewal

The `certificates/namecheap/auto_renew.sh` script demonstrates automatic renewal for a domain hosted by Namecheap. It requires a Namecheap account with API access enabled. See the [acme.sh documentation](https://github.com/acmesh-official/acme.sh) for details.

## Scripts
The `scripts/` directory contains commands for bootstrapping, deploying, and maintaining a cluster.

### deploy.sh
Coordinates a deployment by reconciling infrastructure and starting the required pipelines.
- **Usage**: `./scripts/deploy.sh <environment> <namespace>`

### port-forward.sh
Keeps port forwards to services such as Keycloak and Forgejo running in the background.
- **Key Variables**:
    - `NGUILAND_ENABLE_PORT_FORWARD`: Set to `true` or `false` to explicitly control behavior.
    - `NGUILAND_PORT_FORWARD_ADDRESS`: The bind address (defaults to `localhost`).
    - `NGUILAND_BOOTSTRAP_NAMESPACE`: Namespace containing Keycloak and Forgejo (defaults to `platform` for the installed service).

#### Persistence (Linux Systemd)
To restart port forwarding automatically after a Linux system reboot, install the systemd service:

Run the installation script:
```bash
./scripts/install.sh
```

### teardown.sh
Interactively removes Flux, its CRDs, and the namespaces managed by this setup. It asks for confirmation before proceeding.

### run.sh
Before changing the cluster, `run.sh` requires `SOPS_AGE_KEY_FILE` to point to a file containing an age private key and asks whether to use it. Answer `y` to continue; answer `n` to cancel installation. Any other response prompts again. After bootstrapping Flux, the script creates or updates the `sops-age-keys` Secret in the `flux-system` namespace before waiting for the environment namespace Kustomization. Flux creates `flux-system`; the script does not create it directly. The Flux kustomize-controller uses this Secret for SOPS decryption across the cluster, including the `sops-age` Kustomization that installs encrypted Git credentials. After the environment namespace is ready, the script removes the old environment-scoped `sops-age` key Secret.

### logger.sh
Provides consistent, color-coded log messages for the scripts.

### Utility Scripts
- `helm.sh`: Manages HelmRelease suspension and resumption logic.
- `pipelines.sh`: Handles interactions with Tekton pipelines.
- `wait-k8s-resource.sh`: Helper functions for monitoring Kubernetes resource readiness.
