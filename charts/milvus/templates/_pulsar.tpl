{{- define "milvus.pulsar.selection" -}}
{{- if not (hasKey . "_milvusPulsar") -}}
{{- if or (not (kindIs "bool" .Values.renderRawPulsarCharts)) .Values.renderRawPulsarCharts }}{{ fail "Raw Pulsar templates cannot be enabled" }}{{ end -}}
{{- range $alias, $version := dict "pulsar" "2.7.8" "pulsarv3" "3.3.0" -}}
  {{- $defaults := $.Files.Get (printf "%s-defaults.yaml" $alias) | fromYaml -}}
  {{- $values := mergeOverwrite $defaults (index $.Values $alias) -}}
  {{- $_ := set $.Values $alias $values -}}
  {{- $_ := set $.Subcharts $alias (dict "Chart" (dict "Name" $alias "Version" $version "AppVersion" (ternary "2.7.4" "3.0.2" (eq $alias "pulsar"))) "Values" $values "Release" $.Release "Capabilities" $.Capabilities "Template" $.Template "Files" $.Files) -}}
{{- end -}}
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
{{- $otherMQ := or $v.externalKafka.enabled $v.kafka.enabled $v.woodpecker.enabled (and (not $v.cluster.enabled) (has $v.standalone.messageQueue (list "woodpecker" "rocksmq" "natsmq"))) -}}
{{- $other := or $v.externalPulsar.enabled $otherMQ -}}
{{- $layout := "" -}}
{{- $live := dict -}}
{{- $upgrade := default dict $v.pulsarv4.upgrade -}}
{{- $step := default "hold" $upgrade.step -}}
{{- if and (hasKey $upgrade "partition") (not (regexMatch "^(0|[1-9][0-9]*)$" (toString $upgrade.partition))) }}{{ fail "partition must be a non-negative integer" }}{{ end -}}
{{- if and (not (empty $upgrade)) (or (ne $want "pulsarv4") (not .Release.IsUpgrade)) }}{{ fail "Migration options require an upgrade with only pulsarv4.enabled=true" }}{{ end -}}
{{- if and (ne $step "hold") (or $otherMQ $v.customConfigMap) }}{{ fail "Migration requires chart-managed Pulsar configuration" }}{{ end -}}
{{- $version := "" -}}
{{- if not .Release.IsUpgrade -}}
  {{- if and $other $want }}{{ fail "Cannot install embedded Pulsar with another MQ" }}{{ end -}}
  {{- if and (not $other) (not $want) (not (hasKey $v.pulsarv3 "enabled")) (not (hasKey $v.pulsarv4 "enabled")) -}}
    {{- $want = "pulsarv3" -}}
  {{- end -}}
  {{- $version = $want -}}
  {{- $layout = $want -}}
{{- else -}}
  {{- $v4 := include "milvus.pulsar.image4" $ -}}
  {{- $digests := include "milvus.pulsar.imageDigests" $ | fromJson -}}
  {{- $namespaces := list $.Release.Namespace -}}
  {{- range $key := list "pulsar" "pulsarv3" "pulsarv4" -}}
    {{- $ctx := index $.Subcharts $key -}}
    {{- $base := include (printf "embedded.%s.fullname" $key) $ctx -}}
    {{- $namespace := include (printf "embedded.%s.namespace" $key) $ctx -}}
    {{- $namespaces = append $namespaces $namespace -}}
    {{- $found := 0 -}}
    {{- $verifyPods := and (ne $step "hold") (eq $key "pulsarv3") -}}
    {{- range $role := list "broker" "proxy" "bookkeeper" "zookeeper" "autorecovery" -}}
      {{- $name := printf "%s-%s" $base (index $ctx.Values $role).component -}}
      {{- $sts := lookup "apps/v1" "StatefulSet" $namespace $name -}}
      {{- $svc := lookup "v1" "Service" $namespace $name -}}
      {{- $cm := lookup "v1" "ConfigMap" $namespace $name -}}
      {{- if and (not $sts) (or $svc $cm) }}{{ fail (printf "Incomplete Pulsar resources for %s" $name) }}{{ end -}}
      {{- if $sts -}}
        {{- if or (not $cm) (and (ne $role "autorecovery") (not $svc)) }}{{ fail (printf "Missing Pulsar configuration or service for %s" $name) }}{{ end -}}
        {{- range $obj := list $svc $cm -}}
          {{- if and $obj (or (ne (index $obj.metadata.annotations "meta.helm.sh/release-name") $.Release.Name) (ne (index $obj.metadata.annotations "meta.helm.sh/release-namespace") $.Release.Namespace)) }}{{ fail (printf "Conflicting Pulsar resource for %s" $name) }}{{ end -}}
        {{- end -}}
        {{- $chart := default "" (default dict $sts.metadata.labels).chart -}}
        {{- if and (regexMatch "^pulsar(v[234])?-" $chart) (not (hasPrefix (printf "%s-" $key) $chart)) -}}
          {{- continue -}}
        {{- end -}}
        {{- $ann := $sts.metadata.annotations -}}
        {{- if or (ne (index $ann "meta.helm.sh/release-name") $.Release.Name) (ne (index $ann "meta.helm.sh/release-namespace") $.Release.Namespace) }}{{ fail (printf "Unexpected owner for %s" $name) }}{{ end -}}
        {{- $serviceName := $name -}}
        {{- if and (eq $key "pulsarv4") (has $role (list "broker" "zookeeper")) }}{{ $serviceName = printf "%s-headless" $name }}{{ end -}}
        {{- if ne $sts.spec.serviceName $serviceName }}{{ fail (printf "Unexpected governing service for %s" $name) }}{{ end -}}
        {{- if and $sts.spec.selector (ne (index $sts.spec.selector.matchLabels "component") (index $ctx.Values $role).component) }}{{ fail (printf "Unexpected selector for %s" $name) }}{{ end -}}
        {{- $found = add1 $found -}}
        {{- $img := "" -}}
        {{- range $sts.spec.template.spec.containers }}{{ if eq .name $name }}{{ $img = .image }}{{ end }}{{ end -}}
        {{- $phase := default "" (index $ann "milvus.io/pulsar-migration") -}}
        {{/* Verify already-migrated layouts without a marker once before adopting them. */}}
        {{- if and (eq $role "broker") (eq $key "pulsarv3") (eq $img $v4) (not $phase) -}}
          {{- $verifyPods = true -}}
        {{- end -}}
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
        {{- if $verifyPods -}}
          {{- if not $ready }}{{ fail (printf "Wait for %s rollout" $name) }}{{ end -}}
          {{- range $i := until $n -}}
            {{- $podName := printf "%s-%d" $name $i -}}
            {{- $pod := lookup "v1" "Pod" $namespace $podName -}}
            {{- $updated := ge $i $part -}}
            {{- $revision := ternary $status.updateRevision $status.currentRevision $updated -}}
            {{- $allowed := ternary $digests.v4 $digests.v3 (and $updated (eq $img $v4)) -}}
            {{- $verified := false -}}
            {{- if and $pod (not $pod.metadata.deletionTimestamp) $revision (eq (index (default dict $pod.metadata.labels) "controller-revision-hash") $revision) -}}
              {{- range $owner := $pod.metadata.ownerReferences -}}
                {{- if and $owner.controller (eq $owner.uid $sts.metadata.uid) -}}
                  {{- range $pod.status.containerStatuses -}}
                    {{- if and .ready (eq .name $name) (has (regexFind "sha256:[a-f0-9]{64}$" .imageID) $allowed) }}{{ $verified = true }}{{ end -}}
                  {{- end -}}
                {{- end -}}
              {{- end -}}
            {{- end -}}
            {{- if not $verified }}{{ fail (printf "Verify owner, readiness, revision and image digest for %s before advancing" $podName) }}{{ end -}}
          {{- end -}}
        {{- end -}}
        {{- $storage := include "milvus.pulsar.storage" $sts -}}
        {{- $_ := set $live $imageKey (dict "name" $name "namespace" $namespace "serviceName" $serviceName "originalCount" $originalCount "service" (not (empty $svc)) "storage" $storage "image" $img "partition" $part "count" $n "ready" $ready) -}}
        {{- if and (eq $key "pulsarv3") (eq $img $v4) -}}
          {{- $data := default dict $cm.data -}}
          {{- $usesV4SharedConfig := or (eq (get $data "statusFilePath") "/pulsar/logs/status") (eq (get $data "statsProviderClass") "org.apache.pulsar.metrics.prometheus.bookkeeper.PrometheusMetricsProvider") -}}
          {{- $_ := set (index $live $imageKey) "usesV4SharedConfig" $usesV4SharedConfig -}}
        {{- end -}}
        {{- if eq $role "broker" -}}
          {{- $version = $key -}}
          {{- $_ := set $live.broker "settingsHash" (default "" (index $ann "milvus.io/pulsar-settings")) -}}
          {{- $_ := set $live.broker "migrationPhase" $phase -}}
        {{- end -}}
      {{- end -}}
    {{- end -}}
    {{- if $found -}}
      {{- $withoutRecovery := and (not $ctx.Values.components.autorecovery) (not (hasKey $live "autorecovery")) -}}
      {{- if or $layout (ne (int $found) (ternary 4 5 $withoutRecovery)) }}{{ fail "Ambiguous or incomplete Pulsar layout" }}{{ end -}}
      {{- if and $withoutRecovery (ne $step "hold") }}{{ fail "Migration requires AutoRecovery" }}{{ end -}}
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
    {{- range $namespace := uniq $namespaces -}}
      {{- $sets := lookup "apps/v1" "StatefulSet" $namespace "" -}}
      {{- if not (hasKey $sets "items") }}{{ fail "Cannot confirm absence of embedded Pulsar. Use --dry-run=server" }}{{ end -}}
      {{- range $sets.items -}}
        {{- $labels := default dict .metadata.labels -}}
        {{- $annotations := default dict .metadata.annotations -}}
        {{- $owner := index $annotations "meta.helm.sh/release-name" -}}
        {{- $ownerNamespace := index $annotations "meta.helm.sh/release-namespace" -}}
        {{- $owned := and (eq $owner $.Release.Name) (eq $ownerNamespace $.Release.Namespace) -}}
        {{- $legacy := and (not $ownerNamespace) (eq $namespace $.Release.Namespace) (or (eq $owner $.Release.Name) (eq $labels.release $.Release.Name)) -}}
        {{- if or $owned $legacy -}}
          {{- if or (regexMatch "^pulsar(v[234])?-" (default "" $labels.chart)) (has (default "" $labels.app) (list "pulsar" "pulsarv3" "pulsarv4")) -}}
            {{- fail "Cannot discard existing Pulsar StatefulSets. Restore the original resource names and values" -}}
          {{- end -}}
        {{- end -}}
      {{- end -}}
    {{- end -}}
  {{- end -}}
{{- end -}}
{{- dict "live" $live "layout" $layout "version" $version "route" (ternary "" $layout $other) | toJson -}}
{{- end -}}

{{- define "milvus.pulsar.proxyAddress" -}}
{{- $namespace := include (printf "embedded.%s.namespace" .layout) .chart -}}
{{- $name := include (printf "embedded.%s.fullname" .layout) .chart -}}
{{- printf "%s-%s" $name .chart.Values.proxy.component -}}
{{- if ne $namespace .chart.Release.Namespace -}}
  {{- printf ".%s" $namespace -}}
{{- end -}}
{{- end -}}

{{- define "milvus.pulsar.image4" -}}
apachepulsar/pulsar:4.0.15@sha256:114e7dce01eddd86dd0bbff3f6cabda729be804bbe72952a0aa9458388c6c048
{{- end -}}

{{/* Each list contains the pinned index, linux/amd64 and linux/arm64 manifests, and
     their OCI config digests. Runtimes can report any of these as the image ID. */}}
{{- define "milvus.pulsar.imageDigests" -}}
{{- dict
  "v3" (list
    "sha256:9c9947de139d4dd6c39fab55fac441ba431fc9d742eadc7833d5dcd6d1291720"
    "sha256:7d4ced7f28aba691f986a4ac24e82b6d32345735dda1a90b8962f01314ef757e"
    "sha256:bd73c343df790d3d6c33c39d3aa89b6f6f9337247189783299df2effe883da45"
    "sha256:a8e8ebdf8cc4da6673821e8d04a45c7050a35fe56a873018c64c5368a51495f6"
    "sha256:ead9ed839acea090fa06961d333fd60434e36e9644aaed5b1e8c227ad91cd22b")
  "v4" (list
    (last (splitList "@" (include "milvus.pulsar.image4" .)))
    "sha256:7913a9372615251c29856dd141026c3481c78c8d11ef2836ed113c8baa16ed2e"
    "sha256:26f7789c3328adc4db25d72cc8693d4d0ecef01ed0324b96dda803b11efa59b0"
    "sha256:f8ba1840ab3e9a42d2a107f1c1614bf4a6f9fe6cb133f146869b21346e032d44"
    "sha256:b5a68451d9dc4fdf16e3401da08d95813a2aa2215880d3f5e4fb4ced8c738991") | toJson -}}
{{- end -}}
