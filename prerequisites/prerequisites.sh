#!/usr/bin/env bash
# Prepares the cluster you're logged in to (oc login) for the bootstrap chart:
#   1. Sets the storage classes, cluster domain and ingress certificate in
#      bootstrap/values.yaml to match the cluster.
#   2. With cpuOvercommit.enabled in prerequisites/chart/values.yaml, installs the
#      ClusterResourceOverride Operator and its ClusterResourceOverride CR, and
#      waits for its admission webhook, so every pod of this project, including
#      OpenShift GitOps, is created with the lower CPU requests.
#   3. Installs Red Hat OpenShift GitOps if it isn't installed yet.
#
# Steps 2 and 3 install the chart in prerequisites/chart as the Helm release
# "prerequisites" (in RELEASE_NAMESPACE), separate from the bootstrap release.
#   4. Lets Helm adopt namespaces from the bootstrap chart that already exist on
#      the cluster (for example openshift-logging on ROSA), so helm install
#      doesn't fail with "invalid ownership metadata".
#
# Run it from anywhere, before helm install or upgrade:
#   ./prerequisites/prerequisites.sh
#
# Environment variables:
#   RELEASE_NAME       Helm release name (default: bootstrap)
#   RELEASE_NAMESPACE  Namespace of the Helm release (default: default)
#   GITOPS_CHANNEL     OpenShift GitOps subscription channel (default: latest)
set -euo pipefail

RELEASE_NAME="${RELEASE_NAME:-bootstrap}"
RELEASE_NAMESPACE="${RELEASE_NAMESPACE:-default}"
GITOPS_CHANNEL="${GITOPS_CHANNEL:-latest}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"
PREREQ_CHART_DIR="$SCRIPT_DIR/chart"
PREREQ_VALUES_FILE="$PREREQ_CHART_DIR/values.yaml"
PREREQ_RELEASE_NAME=prerequisites
CHART_DIR="$REPO_DIR/bootstrap"
VALUES_FILE="$CHART_DIR/values.yaml"
SECRET_VALUES_FILE="$CHART_DIR/values.secret.yaml"

info() { echo "==> $*"; }
warn() { echo "WARNING: $*" >&2; }
die() { echo "ERROR: $*" >&2; exit 1; }

# Waits up to $1 seconds until the command in the remaining arguments succeeds.
wait_for() {
  local timeout="$1"; shift
  local waited=0
  until "$@" >/dev/null 2>&1; do
    (( waited >= timeout )) && return 1
    sleep 5
    waited=$(( waited + 5 ))
  done
}

# Sets <key> inside the top-level <section> of values.yaml, keeping the
# indentation and the rest of the file as it is.
set_value() {
  local section="$1" key="$2" value="$3" tmp
  grep -q "^${section}:" "$VALUES_FILE" || die "Section '$section' not found in $VALUES_FILE"
  tmp="$(mktemp)"
  awk -v section="$section" -v key="$key" -v value="$value" '
    /^[^[:space:]#][^:]*:/ { split($0, parts, ":"); current = parts[1] }
    current == section && $0 ~ "^[[:space:]]+" key ":" {
      match($0, /^[[:space:]]+/)
      print substr($0, 1, RLENGTH) key ": " value
      found = 1
      next
    }
    { print }
    END { if (!found) exit 1 }
  ' "$VALUES_FILE" > "$tmp" || { rm -f "$tmp"; die "Key '$section.$key' not found in $VALUES_FILE"; }
  mv "$tmp" "$VALUES_FILE"
  info "Set $section.$key to $value"
}

# Prints the value of <key> inside the top-level <section> of values.yaml, or of
# the file given as $3.
get_value() {
  awk -v section="$1" -v key="$2" '
    /^[^[:space:]#][^:]*:/ { split($0, parts, ":"); current = parts[1] }
    current == section && $0 ~ "^[[:space:]]+" key ":" {
      sub("^[[:space:]]+" key ":[[:space:]]*", ""); sub(/[[:space:]]+$/, ""); print; exit
    }
  ' "${3:-$VALUES_FILE}"
}

# --- Checks -------------------------------------------------------------------

command -v oc >/dev/null || die "oc is not installed"
command -v helm >/dev/null || die "helm is not installed"
oc whoami >/dev/null 2>&1 || die "Not logged in to a cluster. Run oc login first."
info "Connected to $(oc whoami --show-server) as $(oc whoami)"

# --- 1. values.yaml -------------------------------------------------------------

# Storage class: keep the configured one if it exists on the cluster, otherwise
# use the cluster's default storage class.
default_sc="$(oc get storageclass -o jsonpath='{range .items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")]}{.metadata.name}{"\n"}{end}' | head -n1)"
for section in seaweedfs logging; do
  current_sc="$(get_value "$section" storageClassName)"
  if [[ -n "$current_sc" ]] && oc get storageclass "$current_sc" >/dev/null 2>&1; then
    info "$section.storageClassName $current_sc exists on the cluster"
  else
    [[ -n "$default_sc" ]] || die "Storage class '$current_sc' doesn't exist and the cluster has no default storage class. Set $section.storageClassName in $VALUES_FILE (see oc get storageclass)."
    set_value "$section" storageClassName "$default_sc"
  fi
done

cluster_domain="$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}')"
[[ -n "$cluster_domain" ]] || die "Could not read the cluster domain"
set_value openshiftai clusterDomain "$cluster_domain"

# Without a custom default certificate, the ingress controller uses router-certs-default.
cert_name="$(oc get ingresscontroller default -n openshift-ingress-operator -o jsonpath='{.spec.defaultCertificate.name}' 2>/dev/null || true)"
cert_name="${cert_name:-router-certs-default}"
oc get secret "$cert_name" -n openshift-ingress >/dev/null 2>&1 \
  || warn "Certificate secret $cert_name not found in openshift-ingress"
set_value openshiftai cert "$cert_name"

# Arguments to render the bootstrap chart with the updated values
template_args=(-f "$VALUES_FILE")
if [[ -f "$SECRET_VALUES_FILE" ]]; then
  template_args+=(-f "$SECRET_VALUES_FILE")
else
  warn "$SECRET_VALUES_FILE not found, rendering the chart without it"
fi

# --- 2. CPU overcommit and 3. OpenShift GitOps ----------------------------------

# Installs or upgrades the prerequisites release with the settings in
# prerequisites/chart/values.yaml. Pass gitops.install as $1.
prereq_upgrade() {
  helm upgrade --install "$PREREQ_RELEASE_NAME" "$PREREQ_CHART_DIR" \
    --namespace "$RELEASE_NAMESPACE" \
    --set gitops.install="$1" --set gitops.channel="$GITOPS_CHANNEL" >/dev/null
}

# Install GitOps from this release, unless it was installed some other way.
# An existing Subscription that this release created stays managed by it.
gitops_owner="$(oc get subscriptions.operators.coreos.com -A \
  -o jsonpath='{range .items[?(@.spec.name=="openshift-gitops-operator")]}{.metadata.annotations.meta\.helm\.sh/release-name}{"|"}{end}')"
# gitops_managed: this release already manages GitOps (keep it on every upgrade)
# gitops_install: this release should manage GitOps after the last upgrade
if [[ -z "$gitops_owner" ]]; then
  gitops_managed=false; gitops_install=true
elif [[ "$gitops_owner" == "$PREREQ_RELEASE_NAME|" ]]; then
  gitops_managed=true; gitops_install=true
else
  gitops_managed=false; gitops_install=false
  info "OpenShift GitOps was installed outside this script, leaving its Subscription alone"
fi

if [[ "$(get_value cpuOvercommit enabled "$PREREQ_VALUES_FILE")" == "true" ]]; then
  # The webhook only changes pods when they're created, so it has to be running
  # before OpenShift GitOps is installed and before helm install creates the
  # operator Subscriptions and Argo CD starts the Applications.
  info "Installing the ClusterResourceOverride Operator"
  oc get namespace openshift-cluster-resource-override >/dev/null 2>&1 \
    || oc create namespace openshift-cluster-resource-override >/dev/null
  # Keep a GitOps Subscription this release already manages, but don't install
  # GitOps yet.
  prereq_upgrade "$gitops_managed"

  info "Waiting for the ClusterResourceOverride CRD"
  wait_for 600 oc get crd clusterresourceoverrides.operator.autoscaling.openshift.io \
    || die "Timed out waiting for the ClusterResourceOverride Operator"
  # Now that the CRD exists, the chart also renders the ClusterResourceOverride CR.
  prereq_upgrade "$gitops_managed"

  info "Waiting for the ClusterResourceOverride admission webhook"
  cro_available() {
    [[ "$(oc get clusterresourceoverride cluster \
      -o jsonpath='{.status.conditions[?(@.type=="Available")].status}')" == "True" ]]
  }
  wait_for 600 cro_available || die "Timed out waiting for the ClusterResourceOverride webhook"

  # Label the namespaces outside the bootstrap chart, creating them if needed:
  # - openshift-gitops-operator and openshift-gitops, so OpenShift GitOps
  #   starts with the override
  # - openshift-operators, where operators with the global OperatorGroup run
  # - redhat-ods-operator, which the RHOAI operator Subscription may have
  #   created before Argo CD: Argo CD only labels namespaces it creates
  # - namespaces that operators create and start pods in right away:
  #   cert-manager, and rhoai-model-registries and rhods-notebooks
  #   (aiHub.instancesNamespace and workbenches.workbenchNamespace in the
  #   openshift-ai chart's DataScienceCluster)
  for ns in openshift-gitops-operator openshift-gitops openshift-operators \
            redhat-ods-operator cert-manager rhoai-model-registries rhods-notebooks; do
    oc get namespace "$ns" >/dev/null 2>&1 || oc create namespace "$ns" >/dev/null
    oc label namespace "$ns" \
      clusterresourceoverrides.admission.autoscaling.openshift.io/enabled=true --overwrite >/dev/null
  done
  info "CPU overcommit is ready. Pods that were already running keep their CPU requests until they're restarted."
else
  info "CPU overcommit is off"
fi

if [[ "$gitops_install" == "true" ]]; then
  [[ "$gitops_managed" == "true" ]] || info "Installing OpenShift GitOps (channel $GITOPS_CHANNEL)"
  oc get namespace openshift-gitops-operator >/dev/null 2>&1 \
    || oc create namespace openshift-gitops-operator >/dev/null
fi
# Also removes the ClusterResourceOverride Operator Subscription and CR when
# CPU overcommit is turned off.
prereq_upgrade "$gitops_install"

# The bootstrap chart creates Applications in openshift-gitops, so wait until
# the operator has created the Application CRD and the default Argo CD instance.
info "Waiting for the openshift-gitops Argo CD instance"
wait_for 600 oc get crd applications.argoproj.io \
  || die "Timed out waiting for the Application CRD"
wait_for 600 oc get argocd openshift-gitops -n openshift-gitops \
  || die "Timed out waiting for the openshift-gitops Argo CD instance"
info "OpenShift GitOps is ready"

# --- 4. Existing namespaces -----------------------------------------------------

# Find the namespaces the chart creates.
namespaces="$(helm template "$RELEASE_NAME" "$CHART_DIR" "${template_args[@]}" | awk '
  /^---/ { is_ns = 0; in_meta = 0 }
  /^kind: Namespace[[:space:]]*$/ { is_ns = 1 }
  /^metadata:/ { in_meta = 1 }
  is_ns && in_meta && /^  name:/ { print $2; is_ns = 0 }
' | tr -d '"' | sort -u)"

for ns in $namespaces; do
  oc get namespace "$ns" >/dev/null 2>&1 || continue
  owner="$(oc get namespace "$ns" -o jsonpath='{.metadata.annotations.meta\.helm\.sh/release-name}')"
  if [[ "$owner" == "$RELEASE_NAME" ]]; then
    info "Namespace $ns is already managed by release $RELEASE_NAME"
  elif [[ -n "$owner" ]]; then
    warn "Namespace $ns belongs to Helm release '$owner', leaving it alone"
  else
    info "Letting release $RELEASE_NAME adopt existing namespace $ns"
    oc label namespace "$ns" app.kubernetes.io/managed-by=Helm --overwrite >/dev/null
    oc annotate namespace "$ns" \
      meta.helm.sh/release-name="$RELEASE_NAME" \
      meta.helm.sh/release-namespace="$RELEASE_NAMESPACE" --overwrite >/dev/null
  fi
done

info "Done. Review the changes with: git diff bootstrap/values.yaml"
