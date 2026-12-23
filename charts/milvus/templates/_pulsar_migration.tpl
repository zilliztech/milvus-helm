{{/* A hop changes one role at a time. ZooKeeper always retains its existing image. */}}
{{- define "milvus.pulsar.plan" -}}
{{- $s := .live -}}
{{- $v4 := include "milvus.pulsar.image4" . -}}
{{- $v3 := include "milvus.pulsar.image3" . -}}
{{- $legacy := eq .layout "pulsar" -}}
{{- $step := .step -}}
{{- $hop := default "auto" .upgrade.hop -}}
{{- $p := int (default 0 .upgrade.partition) -}}
{{- $roles := list "bookie" "autorecovery" "broker" "proxy" -}}
{{- if or (eq $step "hold") (eq $step "finish") -}}
  {{- $major := .layout -}}
  {{- if eq $s.broker.image $v4 }}{{ $major = "pulsarv4" }}{{ end -}}
  {{- if and $legacy (eq $s.broker.image $v3) }}{{ $major = "pulsarv3" }}{{ end -}}
  {{- if and (eq $step "finish") (or (ne $major "pulsarv4") (ne $hop "4.0.15")) }}{{ fail "Finish requires the completed 4.0.15 hop" }}{{ end -}}
  {{- if and .want (ne .want $major) }}{{ fail "Major changes require pulsarv4.upgrade.step=prepare and an explicit hop" }}{{ end -}}
  {{- if or (ne $p 0) (and (eq $step "hold") (ne $hop "auto")) }}{{ fail "Reset hop to auto and partition to zero" }}{{ end -}}
  {{- range $role, $state := $s -}}
    {{- $cfg := index $.values.images $role -}}
    {{- $expected := printf "%s:%s" $cfg.repository $cfg.tag -}}
    {{- if and (eq $major "pulsarv4") (or (ne $role "zookeeper") (eq $state.image $v4)) -}}
      {{- $expected = $v4 -}}
    {{- else if and $legacy (eq $major "pulsarv3") (ne $role "zookeeper") -}}
      {{- $expected = $v3 -}}
    {{- else if not (hasPrefix (ternary "2." "3." $legacy) $cfg.tag) }}{{ fail "Invalid source image major" }}{{ end -}}
    {{- $restoreBroker := and (eq $step "hold") (eq $role "broker") -}}
    {{- if or (ne $state.image $expected) $state.partition (and (not $state.count) (not $restoreBroker)) }}{{ fail (printf "Incomplete migration or unexpected image for %s" $role) }}{{ end -}}
    {{- if and (eq $step "finish") (not $state.ready) }}{{ fail "Wait for rollout before finish" }}{{ end -}}
  {{- end -}}
{{- else -}}
  {{- range $role, $state := $s -}}
    {{- $cfg := index $.values.images $role -}}
    {{- $original := ternary "apachepulsar/pulsar:2.9.5" "apachepulsar/pulsar:3.0.7" $legacy -}}
    {{- if ne (printf "%s:%s" $cfg.repository $cfg.tag) $original }}{{ fail (printf "Conflicting migration image override for %s" $role) }}{{ end -}}
    {{- $component := index $.values (ternary "bookkeeper" $role (eq $role "bookie")) -}}
    {{- if or (not $state.originalCount) (ne (int $component.replicaCount) $state.originalCount) }}{{ fail (printf "Cannot change replicas for %s during migration" $role) }}{{ end -}}
  {{- end -}}
  {{- $to3 := eq $hop "3.0.7" -}}
  {{- if not (or (and $legacy $to3) (eq $hop "4.0.15")) }}{{ fail "Choose 3.0.7 on the 2.x layout or 4.0.15 from 3.0.7" }}{{ end -}}
  {{- $source := ternary "apachepulsar/pulsar:2.9.5" (ternary $v3 "apachepulsar/pulsar:3.0.7" $legacy) $to3 -}}
  {{- $target := ternary $v3 $v4 $to3 -}}
  {{- $steps := list "prepare" "bookies" "recovery" "brokers" "proxies" -}}
  {{- if not (has $step $steps) }}{{ fail "Unknown Pulsar migration step" }}{{ end -}}
  {{- $index := 0 -}}
  {{- range $i, $name := $steps }}{{ if eq $step $name }}{{ $index = $i }}{{ end }}{{ end -}}
  {{- $paused := eq $s.autorecovery.count 0 -}}
  {{- if or (not $s.zookeeper.ready) (ne $s.zookeeper.image (ternary "apachepulsar/pulsar:2.9.5" "apachepulsar/pulsar:3.0.7" $legacy)) }}{{ fail "Check the ZooKeeper rollout and source version" }}{{ end -}}
  {{- if or (and (eq $index 1) (not $paused)) (and (gt $index 2) $paused) }}{{ fail "Check autorecovery before advancing" }}{{ end -}}
  {{- if and (has $step (list "prepare" "recovery")) $p }}{{ fail "Partition must be zero for this step" }}{{ end -}}
  {{- range $i, $role := $roles -}}
    {{- $state := index $s $role -}}
    {{- $pos := int (add1 $i) -}}
    {{- if not $state.ready }}{{ fail (printf "Wait for %s rollout" $role) }}{{ end -}}
    {{- if lt $pos $index -}}
      {{- if or (ne $state.image $target) $state.partition }}{{ fail (printf "Complete %s first" $role) }}{{ end -}}
    {{- else if gt $pos $index -}}
      {{- if or (ne $state.image $source) $state.partition }}{{ fail (printf "Unexpected source for %s" $role) }}{{ end -}}
    {{- else -}}
      {{- if and (eq $role "autorecovery") (not $paused) (ne $state.image $target) }}{{ fail "Pause autorecovery first" }}{{ end -}}
      {{- $start := eq $state.image $source -}}
      {{- if and (not $start) (ne $state.image $target) }}{{ fail "Unsupported source image" }}{{ end -}}
      {{- $old := ternary $state.count $state.partition $start -}}
      {{- if and (ne $role "autorecovery") (or (lt $p 0) (and (ne $p (int (sub $old 1))) (or $start (ne $p $old)))) }}{{ fail "Decrease partition one ordinal at a time" }}{{ end -}}
      {{- $_ := set $state "image" $target -}}
      {{- $_ := set $state "partition" $p -}}
    {{- end -}}
  {{- end -}}
  {{- $_ := set $s.autorecovery "count" (ternary 0 $s.autorecovery.originalCount (lt $index 2)) -}}
{{- end -}}
{{- end -}}
