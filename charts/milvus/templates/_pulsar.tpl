{{- define "milvus.pulsar.selection" -}}
{{- if not (hasKey . "_milvusPulsar") -}}
{{- $_ := set . "_milvusPulsar" (include "milvus.pulsar.resolve" .) -}}
{{- end -}}
{{- index . "_milvusPulsar" -}}
{{- end -}}

{{- define "milvus.pulsar.resolve" -}}
{{- $v := .Values -}}
{{- $want := "" -}}
{{- range $key := list "pulsar" "pulsarv3" "pulsarv4" -}}
  {{- $cfg := index $v $key -}}
  {{- if hasKey $cfg "enabled" -}}
    {{- if not (kindIs "bool" $cfg.enabled) }}{{ fail (printf "%s.enabled must be boolean" $key) }}{{ end -}}
    {{- if $cfg.enabled -}}
      {{- if $want }}{{ fail "Select only one Pulsar version. For v4 set pulsar.enabled=false,pulsarv3.enabled=false,pulsarv4.enabled=true" }}{{ end -}}
      {{- $want = $key -}}
    {{- end -}}
  {{- end -}}
{{- end -}}
{{- $other := or $v.externalPulsar.enabled $v.externalKafka.enabled $v.kafka.enabled $v.woodpecker.enabled (and (not $v.cluster.enabled) (has $v.standalone.messageQueue (list "woodpecker" "rocksmq" "natsmq"))) -}}
{{- $layout := "" -}}
{{- $live := dict -}}
{{- $upgrade := default dict $v.pulsarv4.upgrade -}}
{{- $step := default "hold" $upgrade.step -}}
{{- if and (hasKey $upgrade "partition") (not (regexMatch "^(0|[1-9][0-9]*)$" (toString $upgrade.partition))) }}{{ fail "partition must be a non-negative integer" }}{{ end -}}
{{- if and (not (empty $upgrade)) (or (ne $want "pulsarv4") (not .Release.IsUpgrade)) }}{{ fail "Migration options require an upgrade with only pulsarv4.enabled=true" }}{{ end -}}
{{- if and (ne $step "hold") (or $other $v.customConfigMap) }}{{ fail "Migration requires a chart-managed embedded Pulsar route" }}{{ end -}}
{{- $version := "" -}}
{{- if not .Release.IsUpgrade -}}
  {{- if and $other $want }}{{ fail "Cannot install embedded Pulsar with another MQ" }}{{ end -}}
  {{- if and (not $other) (not $want) (not (hasKey $v.pulsarv3 "enabled")) (not (hasKey $v.pulsarv4 "enabled")) -}}
    {{- $want = "pulsarv4" -}}
  {{- end -}}
  {{- $version = $want -}}
  {{- $layout = ternary "pulsarv3" $want (eq $want "pulsarv4") -}}
{{- else -}}
  {{- $layouts := list "pulsar" "pulsarv3" -}}
  {{- $base2 := include "embedded.pulsar.fullname" .Subcharts.pulsar -}}
  {{- $base3 := include "embedded.pulsarv3.fullname" .Subcharts.pulsarv3 -}}
  {{- if eq $base2 $base3 -}}
    {{/* Both aliases can resolve to the release name. ZooKeeper keeps the
         original major even after the broker has migrated. */}}
    {{- range $key := $layouts -}}
      {{- $name := printf "%s-%s" $base2 (index $.Subcharts $key).Values.zookeeper.component -}}
      {{- $zk := lookup "apps/v1" "StatefulSet" $.Release.Namespace $name -}}
      {{- if $zk -}}
        {{- $chart := default "" (default dict $zk.metadata.labels).chart -}}
        {{- if hasPrefix "pulsarv3-" $chart }}{{ $layouts = list "pulsarv3" -}}
        {{- else if hasPrefix "pulsar-" $chart }}{{ $layouts = list "pulsar" -}}
        {{- else -}}
          {{- range $zk.spec.template.spec.containers -}}
            {{- if and (eq .name $name) (regexMatch ":[234][.]" .image) -}}
              {{- $layouts = list (ternary "pulsar" "pulsarv3" (contains ":2." .image)) -}}
            {{- end -}}
          {{- end -}}
        {{- end -}}
      {{- end -}}
    {{- end -}}
  {{- end -}}
  {{- range $key := $layouts -}}
    {{- $ctx := index $.Subcharts $key -}}
    {{- $base := include (printf "embedded.%s.fullname" $key) $ctx -}}
    {{- $found := 0 -}}
    {{- range $role := list "broker" "proxy" "bookkeeper" "zookeeper" "autorecovery" -}}
      {{- $name := printf "%s-%s" $base (index $ctx.Values $role).component -}}
      {{- $sts := lookup "apps/v1" "StatefulSet" $.Release.Namespace $name -}}
      {{- $svc := lookup "v1" "Service" $.Release.Namespace $name -}}
      {{- $cm := lookup "v1" "ConfigMap" $.Release.Namespace $name -}}
      {{- if and (not $sts) (or $svc $cm) }}{{ fail (printf "Incomplete Pulsar resources for %s" $name) }}{{ end -}}
      {{- if $sts -}}
        {{- if or (not $cm) (and (ne $role "autorecovery") (not $svc)) }}{{ fail (printf "Missing Pulsar configuration or service for %s" $name) }}{{ end -}}
        {{- range $obj := list $svc $cm -}}
          {{- if and $obj (or (ne (index $obj.metadata.annotations "meta.helm.sh/release-name") $.Release.Name) (ne (index $obj.metadata.annotations "meta.helm.sh/release-namespace") $.Release.Namespace)) }}{{ fail (printf "Conflicting Pulsar resource for %s" $name) }}{{ end -}}
        {{- end -}}
        {{- $chart := default "" (default dict $sts.metadata.labels).chart -}}
        {{- if and (regexMatch "^pulsar(v[23])?-" $chart) (ne (hasPrefix "pulsarv3-" $chart) (eq $key "pulsarv3")) -}}
          {{- fail "Cannot discard the original Pulsar layout. Restore the original resource names" -}}
        {{- end -}}
        {{- $ann := $sts.metadata.annotations -}}
        {{- if or (ne (index $ann "meta.helm.sh/release-name") $.Release.Name) (ne (index $ann "meta.helm.sh/release-namespace") $.Release.Namespace) }}{{ fail (printf "Unexpected owner for %s" $name) }}{{ end -}}
        {{- if ne $sts.spec.serviceName $name }}{{ fail (printf "Unexpected governing service for %s" $name) }}{{ end -}}
        {{- if and $sts.spec.selector (ne (index $sts.spec.selector.matchLabels "component") (index $ctx.Values $role).component) }}{{ fail (printf "Unexpected selector for %s" $name) }}{{ end -}}
        {{- $found = add1 $found -}}
        {{- $img := "" -}}
        {{- range $sts.spec.template.spec.containers }}{{ if eq .name $name }}{{ $img = .image }}{{ end }}{{ end -}}
        {{- $imageKey := ternary "bookie" $role (eq $role "bookkeeper") -}}
        {{- $part := dig "rollingUpdate" "partition" 0 (default dict $sts.spec.updateStrategy) | int -}}
        {{- $n := int $sts.spec.replicas -}}
        {{- $originalCount := $n -}}
        {{- if and (eq $role "autorecovery") (eq $n 0) -}}
          {{- $annotations := (default dict $sts.spec.template.metadata).annotations | default dict -}}
          {{- $originalCount = int (index $annotations "milvus.io/pulsar-recovery-replicas") -}}
        {{- end -}}
        {{- $status := default dict $sts.status -}}
        {{- $ready := and (eq (int $status.observedGeneration) (int $sts.metadata.generation)) (eq (int $status.readyReplicas) $n) (eq (int $status.replicas) $n) (eq (int $status.updatedReplicas) (int (sub $n $part))) -}}
        {{- if and (eq $step "prepare") (ne $role "zookeeper") -}}
          {{- $digest := ternary "9bcbad78a65a09b3fe5d3acd158574ad0eda4531cc8c49db16760a2ed1364070" "9c9947de139d4dd6c39fab55fac441ba431fc9d742eadc7833d5dcd6d1291720" (eq $upgrade.hop "3.0.7") -}}
          {{- range $i := until $n -}}
            {{- $podName := printf "%s-%d" $name $i -}}
            {{- $pod := lookup "v1" "Pod" $.Release.Namespace $podName -}}
            {{- $verified := false -}}
            {{- if and $pod $pod.metadata.ownerReferences (eq (first $pod.metadata.ownerReferences).uid $sts.metadata.uid) -}}
              {{- range $pod.status.containerStatuses -}}
                {{- if and .ready (eq .name $name) (hasSuffix (printf "sha256:%s" $digest) .imageID) }}{{ $verified = true }}{{ end -}}
              {{- end -}}
            {{- end -}}
            {{- if not $verified }}{{ fail (printf "Verify owner, readiness and source digest for %s before migration" $podName) }}{{ end -}}
          {{- end -}}
        {{- end -}}
        {{- $storage := include "milvus.pulsar.storage" $sts -}}
        {{- $_ := set $live $imageKey (dict "name" $name "originalCount" $originalCount "service" (not (empty $svc)) "storage" $storage "image" $img "partition" $part "count" $n "ready" $ready) -}}
        {{- if eq $role "broker" }}{{ $version = $key }}{{ end -}}
      {{- end -}}
    {{- end -}}
    {{- if $found -}}
      {{- if or $layout (ne (int $found) 5) }}{{ fail "Ambiguous or incomplete Pulsar layout" }}{{ end -}}
      {{- $layout = $key -}}
    {{- end -}}
  {{- end -}}
  {{- if $layout -}}
    {{- include "milvus.pulsar.plan" (dict "live" $live "layout" $layout "values" (index $v $layout) "want" $want "upgrade" $upgrade "step" $step) -}}
  {{- else if $want }}{{ fail "Cannot install embedded Pulsar during upgrade" }}{{ end -}}
  {{- $disabled := and (not $want) (or (hasKey $v.pulsarv3 "enabled") (hasKey $v.pulsarv4 "enabled")) -}}
  {{- if not $layout -}}
    {{- if not (or $other $disabled) }}{{ fail "Cannot confirm existing Pulsar layout. Use --dry-run=server with original values" }}{{ end -}}
    {{/* A renamed release resource cannot be discovered by its new name.
         Only consult ownership metadata on this no-layout fallback. */}}
    {{- $sets := lookup "apps/v1" "StatefulSet" $.Release.Namespace "" -}}
    {{- if not (hasKey $sets "items") }}{{ fail "Cannot confirm absence of embedded Pulsar. Use --dry-run=server" }}{{ end -}}
    {{- range $sets.items -}}
      {{- $labels := default dict .metadata.labels -}}
      {{- $annotations := default dict .metadata.annotations -}}
      {{- $owner := index $annotations "meta.helm.sh/release-name" -}}
      {{- if or (eq $owner $.Release.Name) (eq $labels.release $.Release.Name) -}}
        {{- if or (regexMatch "^pulsar(v[23])?-" (default "" $labels.chart)) (has (default "" $labels.app) (list "pulsar" "pulsarv3")) -}}
          {{- fail "Cannot discard existing Pulsar StatefulSets. Restore the original resource names and values" -}}
        {{- end -}}
      {{- end -}}
    {{- end -}}
  {{- end -}}
{{- end -}}
{{- dict "live" $live "layout" $layout "version" $version "route" (ternary "" $layout $other) | toJson -}}
{{- end -}}

{{- define "milvus.pulsar.image4" -}}
apachepulsar/pulsar:4.0.15@sha256:114e7dce01eddd86dd0bbff3f6cabda729be804bbe72952a0aa9458388c6c048
{{- end -}}

{{- define "milvus.pulsar.image3" -}}
apachepulsar/pulsar:3.0.7@sha256:9c9947de139d4dd6c39fab55fac441ba431fc9d742eadc7833d5dcd6d1291720
{{- end -}}
