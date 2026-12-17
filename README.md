# rhoai-deploy

GitOps automation for deploying Red Hat OpenShift AI and its supporting platform services on OpenShift, using Helm and Argo CD.

## What gets deployed

| Component | Chart | Namespace | Optional |
|-----------|-------|-----------|----------|
| OpenShift AI operator | `openshift-ai-operator` | `redhat-ods-operator` | |
| OpenShift AI: DataScienceCluster, dashboard settings, Models-as-a-Service and its database | `openshift-ai` | `redhat-ods-operator`, `redhat-ods-applications` | |
| Red Hat Connectivity Link (Kuadrant and Authorino): the gateway and authorization layer for Models-as-a-Service | `kuadrant` | `kuadrant-system` | |
| MLflow tracking server | `mlflow` | `mlflow` | |
| User workload monitoring, Cluster Observability Operator and the monitoring UI plugin with Perses dashboards | `cluster-monitoring` | `openshift-monitoring` and others | |
| LokiStack logging | `logging` | `openshift-logging`, `redhat-ods-monitoring` | |
| SeaweedFS: S3-compatible storage for every bucket in this project | `seaweedfs` | `seaweedfs` | |
| OpenShift MCP server, registered in the GenAI Studio MCP catalog | `mcp-server` | `models-as-a-service` | |
| OGX server for RAG, with pgvector and an optional in-cluster embedding model | `ogx` | `ogx` | `ogx.enabled` |
| TrustyAI EvalHub for model evaluation | `evalhub` | `evalhub` | `evalhub.enabled` |
| OpenShell prerequisites: PostgreSQL database and Red Hat build of Keycloak with the OpenShell realm | `openshell` | `openshell` | `openshell.enabled` |
| AutoML and AutoRAG: the `auto` project with a pipeline server | `auto` | `auto` | `auto.enabled` |
| Cluster administrators: groups, cluster-admin and Argo CD admin rights | `users` | cluster-wide | |

The bootstrap chart also installs operators the charts depend on (cert-manager, the logging and Loki operators, and for OpenShell the Agent Sandbox and Red Hat build of Keycloak operators), plus the namespaces, RBAC and secrets that Argo CD needs. These are in `bootstrap/templates/extra-resources/`. The OpenTelemetry and Tempo operators are installed by the `cluster-monitoring` chart, and the StackGres operator by the `openshift-ai` chart.

## Architecture

This repo implements an **app-of-apps** pattern: a single bootstrap Helm chart generates Argo CD Applications, one per chart in `deployments/`, that deploy the full stack.

```
prerequisites/                     # Installed before the bootstrap chart
├── prerequisites.sh               # Prepares the cluster, see Prepare the cluster
└── chart/                         # OpenShift GitOps and ClusterResourceOverride Operator

bootstrap/                         # ArgoCD app-of-apps parent chart
├── values.yaml                    # Cluster domain, repo URL, admin users
├── values.secret.yaml.example     # Keys for values.secret.yaml (gitignored)
└── templates/
    ├── _helpers.tpl               # CPU overcommit namespace label
    ├── mlflow.yaml                # MLflow tracking server
    ├── openshift-ai-operator.yaml # RHOAI operator
    ├── openshift-ai.yaml          # RHOAI instance
    ├── cluster-monitoring.yaml    # User workload monitoring
    ├── kuadrant.yaml              # Connectivity Link gateway and auth for MaaS
    ├── logging.yaml               # Cluster logging
    ├── users.yaml                 # Cluster administrators
    ├── mcp-server.yaml            # OpenShift MCP server
    ├── ogx.yaml                   # OGX server for RAG (optional)
    ├── evalhub.yaml               # TrustyAI EvalHub for model evaluation (optional)
    ├── openshell.yaml             # OpenShell prerequisites (optional)
    ├── auto.yaml                  # AutoML and AutoRAG project and pipeline server (optional)
    ├── seaweedfs.yaml             # SeaweedFS S3-compatible storage for all buckets
    └── extra-resources/           # Namespaces, operators, RBAC

deployments/                       # Individual Helm charts
├── auto/                          # Pipeline server for AutoML and AutoRAG
├── cluster-monitoring/            # OpenShift monitoring config
├── evalhub/                       # TrustyAI EvalHub and its PostgreSQL database
├── kuadrant/                      # Connectivity Link operator, Kuadrant and Authorino
├── logging/                       # Cluster logging stack
├── mcp-server/                    # OpenShift MCP server and catalog entry
├── ogx/                           # OGX server, pgvector and optional e5 embedding model
├── openshell/                     # OpenShell PostgreSQL database and Keycloak
├── mlflow/                        # MLflow tracking server
├── openshift-ai/                  # RHOAI DataScienceCluster
├── openshift-ai-operator/         # RHOAI operator subscription
├── seaweedfs/                     # SeaweedFS storage and bucket creation
└── users/                         # Admin groups and RBAC
```

## Prerequisites

- `oc` and `helm`, and an `oc login` session on the cluster with cluster-admin rights
- Red Hat OpenShift GitOps installed on the cluster (`prerequisites/prerequisites.sh` installs it if it's missing, see [Prepare the cluster](#prepare-the-cluster))
- Every user listed in `users.clusterAdmins` must already exist on the cluster (defaults to `dieter` and `cluster-admin`). See [Cluster administrators](#cluster-administrators).

S3 storage doesn't need to be provisioned up front: the `seaweedfs` chart deploys [SeaweedFS](https://github.com/seaweedfs/seaweedfs), an S3-compatible storage server, in the `seaweedfs` namespace and creates every bucket used in this project (LokiStack logs and, when `auto.enabled` is true, the AutoML/AutoRAG pipeline artifacts). Apps that use a bucket wait until SeaweedFS is up and their bucket exists.

## Configuration

Sensitive values (SeaweedFS credentials, API keys) are kept in a separate file that is not checked into git. Copy the example and fill in your values:

```bash
cp bootstrap/values.secret.yaml.example bootstrap/values.secret.yaml
# Edit bootstrap/values.secret.yaml with your SeaweedFS credentials and other secrets
```

### Prepare the cluster

Log in to the cluster with `oc login` and run the prerequisites script:

```bash
./prerequisites/prerequisites.sh
```

The script:

1. Updates `bootstrap/values.yaml` for the cluster:
   - `seaweedfs.storageClassName` and `logging.storageClassName`: kept if the storage class exists on the cluster, otherwise set to the cluster's default storage class. See [Storage class](#storage-class).
   - `openshiftai.clusterDomain`: the cluster's ingress domain, from `oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}'`.
   - `openshiftai.cert`: the default ingress certificate, from `oc get ingresscontroller default -n openshift-ingress-operator -o jsonpath='{.spec.defaultCertificate.name}'`. If the cluster has no custom certificate, it uses `router-certs-default`.
2. If `cpuOvercommit.enabled` is `true` in `prerequisites/chart/values.yaml` (the default), installs the ClusterResourceOverride Operator, waits until its admission webhook is available, and labels the namespaces outside the bootstrap chart. This runs before OpenShift GitOps is installed, so Argo CD gets lower CPU requests too. See [CPU overcommit](#cpu-overcommit-optional).
3. Installs Red Hat OpenShift GitOps (channel `latest`) if it isn't installed yet, and waits for the `openshift-gitops` Argo CD instance.
4. Lets the Helm release adopt namespaces from the bootstrap chart that already exist on the cluster. ROSA, for example, creates `openshift-logging` and `openshift-operators-redhat` itself, and without this step `helm install` fails with `invalid ownership metadata`. The script adds the `app.kubernetes.io/managed-by: Helm` label and the `meta.helm.sh/release-name` and `meta.helm.sh/release-namespace` annotations to them.

Steps 2 and 3 install the chart in `prerequisites/chart` as its own Helm release, `prerequisites`, separate from the bootstrap release. If OpenShift GitOps was already installed some other way, the script leaves its Subscription alone.

Run it after creating `bootstrap/values.secret.yaml`, because the script renders the chart with it. Set `cpuOvercommit` in `prerequisites/chart/values.yaml` before you run it, and run it again before `helm upgrade` when you change `cpuOvercommit`. Review the changes with `git diff bootstrap/values.yaml` before you install. The script assumes the release is named `bootstrap` in the `default` namespace, as in [Deployment](#deployment). Set `RELEASE_NAME`, `RELEASE_NAMESPACE` or `GITOPS_CHANNEL` to change that.

### OpenShift AI release channel

`openshiftai.channel` in `bootstrap/values.yaml` sets the subscription channel of the OpenShift AI operator, and with it the OpenShift AI version that gets installed:

- `beta` (the default): Early Access (EA) releases.
- `stable-x.y`, for example `stable-3.5`: recent stable releases.

Choose the channel before you install. OLM can't downgrade the operator, so switching to a channel with an older version doesn't work on a cluster that's already deployed.

The charts follow the release in the `beta` channel. Older releases can miss features they configure: for example, RHOAI 3.3 doesn't have the `aigateway` component that sets up Models-as-a-Service.

The `openshift-ai` chart creates the DataScienceCluster with the v3 API (`datasciencecluster.opendatahub.io/v3`), which RHOAI 3.6 introduced, so it needs RHOAI 3.6 or later. In RHOAI 3.6, v3 is the storage version, v2 is deprecated but still served through a conversion webhook, and v1 is no longer served. The v3 API moves these components (see the [RHOAI 3.6 release notes](https://docs.redhat.com/en/documentation/red_hat_openshift_ai/3.6/whats_new-red_hat_openshift_ai_3_6_release_notes)):

| v2 (RHOAI 3.5) | v3 (RHOAI 3.6) |
|---|---|
| `dashboard.managementState` | `dashboard.standard.managementState` |
| `dashboard.maasConsumerPortal` | `dashboard.maasPortal` |
| `modelregistry`, `modelregistry.registriesNamespace` | `aiHub`, `aiHub.instancesNamespace` |
| `feastoperator` | `data.featureStore` |
| `feastoperator.dataRegistry` | `data.dataRegistry` |
| `kserve.modelsAsService` | `aigateway.modelsAsAService` (the chart already uses this) |
| `trainingoperator` | removed, use `trainer` |
| `llamastackoperator` | removed, use `ogx` |
| `kserve.wva` | removed |

The status conditions are renamed too, for example `ModelRegistryReady` becomes `AIHubReady` and `FeastOperatorReady` becomes `DataReady`.

To deploy an older release, set `dataScienceCluster.version: v2` in `deployments/openshift-ai/values.yaml` and rewrite `dataScienceCluster.components` in the v2 layout. `aiHub.instancesNamespace` can't be changed while AI Hub is `Managed`; set it to `Removed` first.

### Cluster administrators

The `users` chart grants administrative access to the users listed in `users.clusterAdmins` in `bootstrap/values.yaml`:

```yaml
users:
  clusterAdmins:
    - dieter
```

Each listed user is added to the `cluster-admins` and `rhods-admins` groups, bound to the `cluster-admin` ClusterRole, and given the `role:admin` policy in OpenShift GitOps. The users are not created by this chart, so they must already exist on the cluster.

#### Hosted control plane (HCP) clusters on OpenShift Virtualization

On a hosted cluster, the user must be created through the `HostedCluster` resource on the infra (hosting) cluster. Replace `<username>` with the user to create and `<cluster-name>` with the name of the hosted cluster.

1. Create an htpasswd file:

   ```bash
   htpasswd -c -B ./htpasswd-file <username>
   ```

2. Create the secret in the `clusters` namespace on the infra cluster:

   ```bash
   oc create secret generic htpasswd-secret --from-file=htpasswd=./htpasswd-file -n clusters
   ```

3. **Important:** adding an identity provider removes the `kubeadmin` login on the hosted cluster. Before patching, log in to the hosted cluster as `kubeadmin` and give the user cluster-admin rights:

   ```bash
   oc adm policy add-cluster-role-to-user cluster-admin <username>
   ```

4. Patch the hosted cluster on the infra cluster to add the htpasswd identity provider:

   ```bash
   oc patch hostedcluster <cluster-name> -n clusters --type=merge --patch='{
     "spec": {
       "configuration": {
         "oauth": {
           "identityProviders": [
             {
               "name": "htpasswd-provider",
               "mappingMethod": "claim",
               "type": "HTPasswd",
               "htpasswd": {
                 "fileData": {
                   "name": "htpasswd-secret"
                 }
               }
             }
           ]
         }
       }
     }
   }'
   ```

### Storage class

Two settings in `bootstrap/values.yaml` choose the storage class for persistent volumes. Both default to `gp3-csi`:

- `logging.storageClassName`: the LokiStack PVCs.
- `seaweedfs.storageClassName`: the SeaweedFS data volume. Its size is set by `seaweedfs.storageSize` (default `50Gi`).

`prerequisites/prerequisites.sh` replaces a storage class that doesn't exist on the cluster with the cluster's default one. To choose another, list the available storage classes and set both by hand:

```bash
oc get storageclass
```

### External model provider (optional)

If your cluster does not have GPU access, you can configure MaaS to use an external model provider instead. Set `maas_external_provider.enabled: true` in `bootstrap/values.yaml` and provide the API key and endpoint in `bootstrap/values.secret.yaml`.

You can create an external model on the Red Hat MaaS platform at https://maas-rhdp-frontend.apps.maas.redhatworkshops.io/

### OGX RAG server (optional)

The `ogx` chart deploys an OGX server with a pgvector database in the `ogx` namespace. It is enabled by default. To skip it, set `ogx.enabled: false` in `bootstrap/values.yaml`; the `rag` section in `bootstrap/values.secret.yaml` is then not needed.

When enabled, set the LLM and embedding endpoints in the `rag` section of `bootstrap/values.secret.yaml` (see `bootstrap/values.secret.yaml.example`). By default, OGX uses an external OpenAI-compatible embedding endpoint: set `embedding_endpoint`, `embedding_model` and `embedding_api_key`, and set `ogx.embeddingDimension` in `bootstrap/values.yaml` to the output size of that model (default `1024`).

To serve the `multilingual-e5-large` embedding model in the cluster instead, set `ogx.embeddingModel.enabled: true`, and point `embedding_endpoint` and `embedding_model` at it (see `bootstrap/values.secret.yaml.example`). The model runs on CPU with vLLM and requests 4 CPUs and 7Gi of memory, so it only fits on a node with more than 4 allocatable CPUs. For example, an m6a.xlarge has only 3.5.

### EvalHub (optional)

The `evalhub` chart deploys TrustyAI EvalHub with a PostgreSQL database in the `evalhub` namespace, for running evaluations such as `lm-evaluation-harness`, `garak` and `guidellm` against models. It is enabled by default. To skip it, set `evalhub.enabled: false` in `bootstrap/values.yaml`.

The providers, benchmark collections, MLflow tracking URI and database settings are in `deployments/evalhub/values.yaml`. EvalHub runs single-tenant: it serves only the `evalhub` namespace, where evaluation jobs run.

### OpenShell prerequisites (optional)

[OpenShell](https://docs.redhat.com/en/documentation/red_hat_openshift_ai/3.6/install-install_and_enable_openshell) (Technology Preview) runs AI agent workloads in sandboxes. Its installer doesn't provision its dependencies, so this repo deploys them. OpenShell itself is not deployed yet: install it with its installer afterwards. It is enabled by default. To skip it, set `openshell.enabled: false` in `bootstrap/values.yaml`.

- The bootstrap chart installs the Red Hat build of Agent Sandbox Operator in `agent-sandbox-system` (all namespaces, as documented), and the Red Hat build of Keycloak operator in `openshell`. The channels are `openshell.agentSandboxChannel` and `openshell.keycloakChannel`.
- The `openshell` chart deploys, in the `openshell` namespace:
  - A PostgreSQL database for the OpenShell gateway. The `openshell-db-uri` Secret holds the connection URI for the installer's `gateway.database.uri_file`: `oc get secret openshell-db-uri -n openshell -o jsonpath='{.data.uri}' | base64 -d`.
  - Red Hat build of Keycloak with its own PostgreSQL database, at `https://keycloak-openshell.<clusterDomain>`. The initial admin credentials are in the `keycloak-initial-admin` Secret.
  - The `openshell` Keycloak realm, which the OpenShell docs require before installing ([Configure OIDC for OpenShell](https://docs.redhat.com/en/documentation/red_hat_openshift_ai/3.6/install-configure_oidc_for_openshell)). A `KeycloakRealmImport` creates the gateway API, dashboard and CLI clients as the docs describe, the `openshell-admin` and `openshell-user` roles, and two demo users, `openshell-demo-admin` and `openshell-demo-user`.

The database credentials, the dashboard client secret and the demo user passwords are demo values in `deployments/openshell/values.yaml`. The Keycloak operator only imports the realm when it doesn't exist yet, so later changes to `keycloak.realm` don't update it: delete the realm in Keycloak to re-import it, or change it in the admin console. Sandbox workspaces use the default storage class.

Use these values for the `oidc` section of the OpenShell installer configuration:

| Installer setting | Value |
|---|---|
| `oidc.provider` | `keycloak-oidc` |
| `oidc.issuer` | `https://keycloak-openshell.<clusterDomain>/realms/openshell` |
| `oidc.client_id` | `openshell-dashboard-openshell` |
| `oidc.client_secret_file` | A file with the `dashboard-client-secret` key of the `openshell-keycloak-realm` Secret |
| `oidc.audience` | `openshell-api-openshell` |
| `oidc.cli_client_id` | `openshell-cli-openshell` (the installer's default for the `openshell` namespace) |
| `oidc.roles_claim` | `realm_access.roles` |
| `oidc.admin_role` / `oidc.user_role` | `openshell-admin` / `openshell-user` |
| `oidc.allowed_roles` | `["openshell-admin", "openshell-user"]` |

The clients assume the installer's default hostnames for the `openshell` namespace: `gateway-openshell.<clusterDomain>` and `dashboard-openshell.<clusterDomain>`.

### SeaweedFS storage

The `seaweedfs` chart is always deployed. It runs [SeaweedFS](https://github.com/seaweedfs/seaweedfs) as a single pod on a single volume (50Gi by default) in the `seaweedfs` namespace: the master, volume server, filer and S3 gateway run in one process, and object data and metadata share the volume. It creates every bucket used in this project, both set in `bootstrap/values.yaml`: the LokiStack bucket (`logging.bucket`) and, when `auto.enabled` is true, the AutoML/AutoRAG pipeline bucket (`auto.bucket`). The S3 API is only reachable inside the cluster, at `http://seaweedfs.seaweedfs.svc.cluster.local:8333`.

The endpoint, region, volume size and storage class are in the `seaweedfs` section of `bootstrap/values.yaml`.

SeaweedFS also has an admin web UI for browsing buckets and files, checking volume and cluster status, and managing S3 users. To open it, get the URL of its route:

```bash
echo https://$(oc get route seaweedfs -n seaweedfs -o jsonpath='{.spec.host}')
```

Log in with the `ui_username` and `ui_password` from the `seaweedfs` section of `bootstrap/values.secret.yaml`. The same section holds the S3 access key (`access_key_id`) and secret key (`access_key_secret`) for S3 clients. All four values are also stored in the `seaweedfs-s3-config` secret in the `seaweedfs` namespace:

```bash
oc extract secret/seaweedfs-s3-config -n seaweedfs --keys=UI_USERNAME,UI_PASSWORD,AWS_ACCESS_KEY_ID,AWS_SECRET_ACCESS_KEY --to=-
```

#### How buckets are created and used

- **Credentials:** SeaweedFS has a single S3 admin identity, created from the `seaweedfs` section of `bootstrap/values.secret.yaml`. The bootstrap chart stores it in the `seaweedfs-s3-config` secret, so the keys never end up in git or in an Argo CD Application.
- **Bucket creation:** after every sync of the `seaweedfs` app, once SeaweedFS is healthy, a `create-buckets` Job creates the buckets that don't exist yet. Existing buckets and their data are left alone.
- **Deployment order:** Argo CD doesn't wait for one Application to be healthy before starting another. So the `logging` and `auto` charts each run a `wait-for-s3-bucket` Job that blocks until their bucket exists. LokiStack and the pipeline server are in a later sync wave, so they're only created once SeaweedFS is up and the bucket is there.
- **Consumers:**
  - LokiStack gets the endpoint and credentials in its `loki-s3-secret`, with path-style addressing.
  - The bootstrap chart creates the `auto-pipelines` connection secret in the `auto` project. The pipeline server uses it for its artifacts, and the dashboard shows it as a connection for AutoML and AutoRAG.
- **Dashboard access:** the OpenShift AI operator only lets the AutoML and AutoRAG dashboard pods connect out on ports 80, 443, 8443 and 9000. The `seaweedfs` chart adds an `allow-egress-to-seaweedfs` NetworkPolicy in `redhat-ods-applications` so they can also reach the S3 API on port 8333. Without it, uploading files through the `auto-pipelines` connection fails with "Unable to connect to the S3 storage endpoint".

To add a bucket for another app, add its name to the `buckets` list in `bootstrap/templates/seaweedfs.yaml`. Then pass the SeaweedFS endpoint and credentials to that app the same way `bootstrap/templates/logging.yaml` does, and give the app a wait Job like the one in `deployments/logging/templates/wait-for-s3-bucket.yaml`.

#### Upgrading from S4

This project used [S4](https://github.com/rh-aiservices-bu/s4) before. It was replaced because S4 can't store multipart uploads with long object keys: AutoML model files have keys of about 240 characters, and S4 fails those uploads with HTTP 500.

On a cluster that still runs S4, `helm upgrade bootstrap` removes the `s4` Application. Argo CD then deletes S4 with its volume and the `s4` namespace, so the data in S4's buckets is lost. LokiStack and the pipeline server start again with empty buckets in SeaweedFS. Upload your AutoML and AutoRAG data again through the `auto-pipelines` connection. Remove the `s4` section from your `bootstrap/values.secret.yaml`, because it's no longer used.

### CPU overcommit (optional)

On a demo cluster, most CPU that pods reserve (their CPU *request*) is never used, but the scheduler places pods by requests, so nodes fill up long before they're busy. CPU overcommit lowers the requests so the stack fits on fewer nodes. When pods do compete for CPU, they're slowed down, not killed. Memory isn't overcommitted.

#### Configure it

CPU overcommit is configured in the `cpuOvercommit` section of `prerequisites/chart/values.yaml`, and it's on by default:

```yaml
cpuOvercommit:
  enabled: true
  # CPU request as a percentage of the CPU limit
  cpuRequestToLimitPercent: 10
```

- `enabled`: set to `false` to turn CPU overcommit off.
- `cpuRequestToLimitPercent`: the CPU request each container gets, as a percentage of its CPU limit. This doesn't divide the request: a container with a 2-core limit gets a 200m request at 10%. A higher percentage can *raise* requests of containers with a high limit: at 50%, the namespaces in this project reserve more CPU than without overcommit.

`prerequisites/prerequisites.sh` reads this section, so set it before you run the script. The bootstrap chart doesn't have this setting: it checks on the cluster whether CPU overcommit is set up. After changing it, run `./prerequisites/prerequisites.sh` and then `helm upgrade` for the bootstrap chart (see [Deployment](#deployment)).

#### How it works

- **ClusterResourceOverride Operator:** its admission webhook sets the CPU request of every new pod to `cpuRequestToLimitPercent` of the container's CPU limit. Containers without a CPU limit keep their request.
- **Install order:** the webhook only changes pods when they're created, so it has to run before anything else. `prerequisites/prerequisites.sh` installs the operator (in `openshift-cluster-resource-override`) and its `ClusterResourceOverride` CR, and waits until the webhook is available, before it installs OpenShift GitOps and before you run `helm install`. The webhook runs on worker nodes, because hosted control plane clusters such as ROSA HCP have no control plane nodes. The operator Subscription and the CR are in the chart in `prerequisites/chart`, which the script installs as its own Helm release, `prerequisites`. The bootstrap chart doesn't manage them.
- **Namespace label:** the webhook only changes pods in namespaces with the `clusterresourceoverrides.admission.autoscaling.openshift.io/enabled: "true"` label:
  - `prerequisites/prerequisites.sh` labels the namespaces outside the bootstrap chart, and creates them if they don't exist yet: `openshift-gitops-operator` and `openshift-gitops`, `openshift-operators`, `redhat-ods-operator`, and `cert-manager`, `rhoai-model-registries` and `rhods-notebooks`, which operators create and start pods in right away.
  - The bootstrap chart always adds the label to every namespace it creates and to the namespaces Argo CD creates for the Applications. Without the webhook, the label has no effect.
- **Operators without CPU limits:** when the bootstrap chart finds the `ClusterResourceOverride` CR on the cluster, the `cluster-monitoring` chart sets lower requests for the OpenTelemetry and Tempo operators through their Subscriptions.

Platform pods that Red Hat manages on ROSA, such as monitoring, networking and the router, aren't changed.

When you turn CPU overcommit on for a cluster that's already deployed, pods that were already running keep their CPU requests until they're restarted. To restart them, run `oc rollout restart deployment,statefulset -n <namespace>` in each labeled namespace (`oc get namespaces -l clusterresourceoverrides.admission.autoscaling.openshift.io/enabled=true`). That doesn't work for everything:
- **Operators installed by OLM:** OLM reverts the restart. Delete their pods instead, for example `oc delete pods -n redhat-ods-operator -l name=rhods-operator`.
- **Statefulsets with the `OnDelete` update strategy,** such as the StackGres database `simple-db`: delete the pod.

To turn it off, set `enabled: false` and run `./prerequisites/prerequisites.sh` and `helm upgrade`. The script removes the ClusterResourceOverride CR, and with it the webhook, and the operator Subscription. Pods keep their lowered requests until they're restarted. OLM doesn't remove an operator when its Subscription is deleted, so remove the ClusterResourceOverride Operator in the console (**Operators** > **Installed Operators**) if you don't want it anymore.

### AutoML and AutoRAG (optional)

AutoML and AutoRAG are OpenShift AI dashboard features that run automated experiments as pipelines:

- **AutoML** trains and compares several machine learning models on a tabular dataset and ranks them, so you can pick the best one to deploy.
- **AutoRAG** tries out different retrieval-augmented generation (RAG) configurations (for example chunking, embedding and retrieval settings) on your documents and ranks them on answer quality.

The `auto` chart turns both features on in the dashboard and creates an `auto` data science project to run them in. The project has a pipeline server (`DataSciencePipelinesApplication`) that stores its artifacts in the `auto-pipelines` bucket in SeaweedFS. The project also gets an `auto-pipelines` S3 connection to that bucket, which you can select in AutoML and AutoRAG to upload your data. It is disabled by default. To deploy it, set `auto.enabled: true` in `bootstrap/values.yaml`. When it's disabled, AutoML and AutoRAG are hidden in the dashboard.

To try them out, open the `auto` project in the OpenShift AI dashboard. Sample data and example notebooks are available in the [red-hat-ai-examples](https://github.com/red-hat-data-services/red-hat-ai-examples/tree/main/examples) repository.

## Known issues

### MaaS models missing from the gen AI playground (RHOAI 3.6 EA2)

Tracked in [RHAI-49413](https://redhat.atlassian.net/browse/RHAI-49413).

MaaS models such as `gpt-oss-20b` didn't show up in the gen AI playground. We traced this to a CA trust mismatch. The cluster uses a custom default ingress certificate, signed by the cluster's self-signed root CA (`OU=openshift, CN=root-ca`). The playground's OGX server trusts the certificates in the `ogx-router-ca-bundle` ConfigMap, but the OGX operator puts only the router CA in that bundle. The router CA didn't sign the certificate served by the dashboard route, so OGX couldn't verify it.

Adding the root CA from `models-as-a-service/kube-root-ca.crt` to `ogx-router-ca-bundle` and restarting the OGX deployment made the model appear in the playground.

The `openshift-ai` chart automates this with a temporary workaround, [playground-ca-bundle-workaround.yaml](deployments/openshift-ai/templates/playground-ca-bundle-workaround.yaml). A CronJob in `models-as-a-service` checks every 5 minutes whether `ogx-router-ca-bundle` contains the root CA. If it doesn't, the CronJob adds it and restarts the playground's OGX deployment. It does nothing until a playground has been created.

The workaround is controlled by `playgroundCaBundleWorkaround` in `deployments/openshift-ai/values.yaml`. Set `enabled: false`, or remove the template and the values block, once RHAI-49413 is fixed.

### MaaS API key creation fails with "unexpected end of JSON input" (RHOAI 3.6 EA2, RHCL 1.4.3)

Tracked in [RHAI-152360](https://redhat.atlassian.net/browse/RHAI-152360).

Creating an API key in the MaaS UI fails with `unknown error when invoking maas-api (unmarshall): unexpected end of JSON input`. maas-api itself is healthy: the MaaS gateway (`maas-default-gateway` in `openshift-ingress`) rejects every request with an empty HTTP 503 before it reaches maas-api.

The gateway downloads the Kuadrant wasm plugin, which handles authorization and rate limiting, from the Kuadrant operator pod when the gateway pod starts. If the gateway pods start before the Kuadrant operator is Ready, for example after a cluster or node restart, the download fails and Envoy never tries again. The plugin fails closed, so the gateway rejects all MaaS traffic until it is restarted. The gateway pods still report Ready, so nothing restarts them automatically.

To check, look for the failed plugin load in the gateway logs:

```bash
oc logs -n openshift-ingress -l gateway.networking.k8s.io/gateway-name=maas-default-gateway --tail=-1 | grep 'kuadrant-wasm-shim failed to load'
```

To fix it, restart the gateway after the Kuadrant operator is Ready:

```bash
oc rollout restart -n openshift-ingress deploy/maas-default-gateway-data-science-gateway-class
```

## Deployment

Create `bootstrap/values.secret.yaml` (see [Configuration](#configuration)) and run `./prerequisites/prerequisites.sh` (see [Prepare the cluster](#prepare-the-cluster)) first. Then deploy the bootstrap Helm chart to kick off the app-of-apps:

```bash
oc project default
helm install bootstrap ./bootstrap -f ./bootstrap/values.yaml -f ./bootstrap/values.secret.yaml
```

To apply changes after modifying values or templates, run `helm upgrade`. If you changed `prerequisites/chart/values.yaml`, run `./prerequisites/prerequisites.sh` again first:

```bash
helm upgrade bootstrap ./bootstrap -f ./bootstrap/values.yaml -f ./bootstrap/values.secret.yaml
```
