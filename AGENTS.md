## Repository purpose
`rhoai-deploy` deploys Red Hat OpenShift AI and its supporting platform services on a single OpenShift cluster with Helm and Argo CD. It deploys one shared stack, not a stack per user.

## Architecture
This repo implements an **app-of-apps** pattern:
- The `bootstrap/` Helm chart is installed manually with `helm install`/`helm upgrade` (see README.md). For each chart in `deployments/`, it creates one Argo CD Application in the `openshift-gitops` namespace.
- `bootstrap/templates/` has one Application template per chart in `deployments/`. Optional components are wrapped in `{{- if .Values.<component>.enabled }}`.
- `bootstrap/templates/extra-resources/` holds what must exist before or outside the Applications: operator subscriptions (cert-manager, logging, Loki, and for OpenShell Agent Sandbox and Red Hat build of Keycloak; the OpenTelemetry and Tempo subscriptions are in the cluster-monitoring chart), namespaces, the RoleBindings that give the Argo CD application controller rights in each namespace, and Secrets built from `bootstrap/values.secret.yaml`.
- Secrets come from `bootstrap/values.secret.yaml`, which is gitignored; `bootstrap/values.secret.yaml.example` documents its keys. Credentials are created as Secrets by the bootstrap chart, so they never end up in git or in an Application.

## Prerequisites
`prerequisites/prerequisites.sh` runs before the bootstrap chart is installed. Everything it needs lives in `prerequisites/`, not in `bootstrap/` or `deployments/`. It installs `prerequisites/chart` as a separate Helm release, `prerequisites`, which contains the OpenShift GitOps and ClusterResourceOverride Operator Subscriptions and the ClusterResourceOverride CR. The `cpuOvercommit` setting is in `prerequisites/chart/values.yaml`; the bootstrap chart has no setting for it.

CPU overcommit (`cpuOvercommit.enabled`, on by default): the operator's webhook sets the CPU request of new pods to a percentage of their CPU limit in namespaces with the `clusterresourceoverrides.admission.autoscaling.openshift.io/enabled` label. The script installs it before OpenShift GitOps and `helm install`, so the webhook is up before any pod is created, and labels the namespaces outside the bootstrap chart. Bootstrap Namespace templates and `managedNamespaceMetadata` always add the label through the `cpuOvercommit.namespaceLabel` helper in `bootstrap/templates/_helpers.tpl` (without the webhook it has no effect); use it for every new namespace. The bootstrap chart uses `lookup` to check whether the ClusterResourceOverride CR exists, and if so, lowers the OpenTelemetry and Tempo operator requests (cluster-monitoring chart).

## Deployments structure
Each subfolder in `deployments/` is a Helm chart containing:
- `Chart.yaml`: metadata about the chart
- `values.yaml`: default configuration values (the bootstrap Application overrides some of them through `helm.valuesObject`)
- `templates/`: the Kubernetes manifests

## What gets deployed
- **openshift-ai-operator**: the OpenShift AI operator subscription.
- **openshift-ai**: the DataScienceCluster, dashboard configuration, Models-as-a-Service (MaaS) with its StackGres PostgreSQL database, and a temporary CA bundle workaround for the gen AI playground (RHAI-49413).
- **kuadrant**: Red Hat Connectivity Link (Kuadrant and Authorino), the gateway and authorization layer used by MaaS.
- **mlflow**: the MLflow tracking server.
- **cluster-monitoring**: user workload monitoring, the Cluster Observability Operator and the monitoring UI plugin with Perses dashboards.
- **logging**: LokiStack logging, storing logs in SeaweedFS.
- **seaweedfs**: SeaweedFS, the S3-compatible storage that serves every bucket in this project (a single pod on a single volume), plus its admin UI route.
- **mcp-server**: the OpenShift MCP server, registered in the GenAI Studio MCP catalog.
- **ogx** (optional, `ogx.enabled`): an OGX server for RAG with pgvector and an external embedding endpoint, or optionally a CPU embedding model in the cluster (`ogx.embeddingModel.enabled`, off by default).
- **evalhub** (optional, `evalhub.enabled`): TrustyAI EvalHub with a PostgreSQL database.
- **openshell** (optional, `openshell.enabled`): the prerequisites for OpenShell, not OpenShell itself: a PostgreSQL database for the gateway and Red Hat build of Keycloak with its own PostgreSQL database. The Agent Sandbox and Keycloak operator subscriptions are in `bootstrap/templates/extra-resources/openshell-operators.yaml`.
- **auto** (optional, `auto.enabled`): the `auto` project for AutoML and AutoRAG, with a pipeline server that uses the SeaweedFS `auto-pipelines` bucket.
- **users**: cluster administrator groups and RBAC, including Argo CD admin rights.

## Conventions
- Deployment order inside a chart uses `argocd.argoproj.io/sync-wave` annotations. Argo CD doesn't wait for one Application to be healthy before starting another, so cross-Application dependencies use wait Jobs (for example `wait-for-s3-bucket.yaml` and `wait-for-openshift-ai.yaml`).
- Resources whose CRD is installed by an operator in the same sync use `argocd.argoproj.io/sync-options: SkipDryRunOnMissingResource=true`.
- Update README.md when adding, removing or changing a component.
