{{/* Compare storage intent without Kubernetes-generated status and defaults. */}}
{{- define "milvus.pulsar.storage" -}}
{{- $claims := dict -}}
{{- range .spec.volumeClaimTemplates -}}
  {{- $_ := set $claims .metadata.name (dict "size" .spec.resources.requests.storage "class" .spec.storageClassName "access" .spec.accessModes "mode" (default "Filesystem" .spec.volumeMode)) -}}
{{- end -}}
{{- $mounts := dict -}}
{{- range .spec.template.spec.containers -}}
  {{- range .volumeMounts -}}
    {{- if hasKey $claims .name }}{{ $_ := set $mounts .name (pick . "mountPath" "subPath" "subPathExpr") }}{{ end -}}
  {{- end -}}
{{- end -}}
{{- dict "claims" $claims "mounts" $mounts | toJson -}}
{{- end -}}

{{/* Validate what Helm will apply, including subchart conditions and image helpers. */}}
{{- define "milvus.pulsar.validate" -}}
{{- $objects := dict -}}
{{- range regexSplit "(?m)^---[ \\t]*$" .manifest -1 -}}
  {{- $obj := fromYaml . -}}
  {{- if $obj.kind -}}
    {{- $namespace := default $.namespace $obj.metadata.namespace -}}
    {{- $_ := set $objects (printf "%s/%s/%s" $obj.kind $namespace $obj.metadata.name) $obj -}}
  {{- end -}}
{{- end -}}
{{- range $role, $state := .live -}}
  {{- $name := $state.name -}}
  {{- $key := printf "%s/%s" $state.namespace $name -}}
  {{- $sts := index $objects (printf "StatefulSet/%s" $key) -}}
  {{- if or (not $sts) (not (hasKey $objects (printf "ConfigMap/%s" $key))) (and $state.service (not (hasKey $objects (printf "Service/%s" $key)))) -}}
    {{- fail (printf "Cannot remove existing Pulsar resources for %s" $name) -}}
  {{- end -}}
  {{- if ne $sts.spec.serviceName $state.serviceName }}{{ fail (printf "Cannot change governing Service for %s" $name) }}{{ end -}}
  {{- $part := dig "rollingUpdate" "partition" 0 (default dict $sts.spec.updateStrategy) | int -}}
  {{- if ne $part (int $state.partition) }}{{ fail (printf "Unexpected partition for %s" $name) }}{{ end -}}
  {{- $image := "" -}}
  {{- range $sts.spec.template.spec.containers }}{{ if eq .name $name }}{{ $image = .image }}{{ end }}{{ end -}}
  {{- if ne $image $state.image }}{{ fail (printf "Unexpected rendered image for %s" $role) }}{{ end -}}
  {{- $paused := and (eq $role "autorecovery") (has $.step (list "prepare" "bookies")) -}}
  {{- if and (not $paused) (lt (int $sts.spec.replicas) 1) }}{{ fail (printf "Expected a positive replica count for %s" $role) }}{{ end -}}
  {{- if and (ne $.step "hold") (ne (int $sts.spec.replicas) (int $state.count)) }}{{ fail (printf "Unexpected replicas for %s" $role) }}{{ end -}}
  {{- if ne (include "milvus.pulsar.storage" $sts) $state.storage }}{{ fail (printf "Cannot change storage layout for %s" $role) }}{{ end -}}
{{- end -}}
{{- end -}}
