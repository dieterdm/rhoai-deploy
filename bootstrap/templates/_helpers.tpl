{{/*
Label that makes the ClusterResourceOverride webhook lower the CPU requests of
pods in a namespace. prerequisites/prerequisites.sh installs the webhook when
CPU overcommit is on (prerequisites/chart/values.yaml). Without the webhook, the
label has no effect.
*/}}
{{- define "cpuOvercommit.namespaceLabel" -}}
clusterresourceoverrides.admission.autoscaling.openshift.io/enabled: "true"
{{- end -}}
