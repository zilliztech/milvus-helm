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
{{- $version := "" -}}
{{- if not .Release.IsUpgrade -}}
  {{- if and $other $want }}{{ fail "Cannot install embedded Pulsar with another MQ" }}{{ end -}}
  {{- if and (not $other) (not $want) (not (hasKey $v.pulsarv3 "enabled")) (not (hasKey $v.pulsarv4 "enabled")) -}}
    {{- $want = "pulsarv4" -}}
  {{- end -}}
  {{- $version = $want -}}
  {{- $layout = ternary "pulsarv3" $want (eq $want "pulsarv4") -}}
{{- else -}}
  {{- range $key := list "pulsar" "pulsarv3" -}}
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
        {{- $ann := $sts.metadata.annotations -}}
        {{- if or (ne (index $ann "meta.helm.sh/release-name") $.Release.Name) (ne (index $ann "meta.helm.sh/release-namespace") $.Release.Namespace) }}{{ fail (printf "Unexpected owner for %s" $name) }}{{ end -}}
        {{- $found = add1 $found -}}
        {{- $img := "" -}}
        {{- range $sts.spec.template.spec.containers }}{{ if eq .name $name }}{{ $img = .image }}{{ end }}{{ end -}}
        {{- $imageKey := ternary "bookie" $role (eq $role "bookkeeper") -}}
        {{- $cfg := index $ctx.Values.images $imageKey -}}
        {{- $current := $key -}}
        {{- if eq $img (include "milvus.pulsar.image4" $) -}}
          {{- $current = "pulsarv4" -}}
        {{- else if or (ne $img (printf "%s:%s" $cfg.repository $cfg.tag)) (not (hasPrefix (ternary "2." "3." (eq $key "pulsar")) $cfg.tag)) -}}
          {{- fail (printf "Cannot verify %s image. Supply original image values" $name) -}}
        {{- end -}}
        {{- if and $version (ne $version $current) }}{{ fail "Mixed Pulsar versions require recovery" }}{{ end -}}
        {{- $version = $current -}}
      {{- end -}}
    {{- end -}}
    {{- if $found -}}
      {{- if or $layout (ne (int $found) 5) }}{{ fail "Ambiguous or incomplete Pulsar layout" }}{{ end -}}
      {{- $layout = $key -}}
    {{- end -}}
  {{- end -}}
  {{- if and $want (ne $want $version) }}{{ fail "Pulsar version change blocked until the migration path is verified" }}{{ end -}}
  {{- if and (not $layout) (not $other) }}{{ fail "Cannot confirm existing Pulsar layout. Use --dry-run=server with original values" }}{{ end -}}
{{- end -}}
{{- dict "layout" $layout "version" $version "route" (ternary "" $layout $other) | toJson -}}
{{- end -}}

{{- define "milvus.pulsar.image4" -}}
apachepulsar/pulsar:4.0.15@sha256:114e7dce01eddd86dd0bbff3f6cabda729be804bbe72952a0aa9458388c6c048
{{- end -}}
