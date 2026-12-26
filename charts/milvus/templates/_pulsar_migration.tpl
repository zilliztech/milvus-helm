{{/* A hop changes one role at a time. ZooKeeper always retains its existing image. */}}
{{- define "milvus.pulsar.plan" -}}
{{- $s := .live -}}
{{- $v4 := include "milvus.pulsar.image4" . -}}
{{- $source := "apachepulsar/pulsar:3.0.7" -}}
{{- $legacy := eq .layout "pulsar" -}}
{{- $step := .step -}}
{{- $hop := default "auto" .upgrade.hop -}}
{{- $p := int (default 0 .upgrade.partition) -}}
{{- $roles := list "bookie" "autorecovery" "broker" "proxy" -}}
{{- if and $legacy (eq .want "pulsarv4") }}{{ fail "Use the existing offline 2.x to 3.x procedure before rolling 3.x to 4.x" }}{{ end -}}
{{- if and (ne $step "hold") (ne .layout "pulsarv3") }}{{ fail "Only a pulsarv3 layout supports staged migration" }}{{ end -}}
{{- if and (eq $step "hold") (eq $s.broker.migrationPhase "rolling") -}}
  {{- fail "Finish the Pulsar migration after all roles are ready before running hold or an ordinary upgrade" -}}
{{- end -}}
{{- if or (eq $step "hold") (eq $step "finish") -}}
  {{- $major := .layout -}}
  {{- if and (not $legacy) (eq $s.broker.image $v4) }}{{ $major = "pulsarv4" }}{{ end -}}
  {{- if and (eq $step "finish") (or (ne $major "pulsarv4") (ne $hop "4.0.15")) }}{{ fail "Finish requires the completed 4.0.15 hop" }}{{ end -}}
  {{- if and .want (ne .want $major) }}{{ fail "Major changes require pulsarv4.upgrade.step=prepare and an explicit hop" }}{{ end -}}
  {{- if or (ne $p 0) (and (eq $step "hold") (ne $hop "auto")) }}{{ fail "Reset hop to auto and partition to zero" }}{{ end -}}
  {{- range $role, $state := $s -}}
    {{- $cfg := index $.values.images $role -}}
    {{- $expected := printf "%s:%s" $cfg.repository $cfg.tag -}}
    {{- if and (eq $major "pulsarv4") (or (ne $role "zookeeper") (eq $state.image $v4)) -}}
      {{- $expected = $v4 -}}
    {{- else if not (hasPrefix (ternary "2." "3." $legacy) $cfg.tag) }}{{ fail "Invalid source image major" }}{{ end -}}
    {{- $restoreBroker := and (eq $step "hold") (eq $role "broker") -}}
    {{- if or (ne $state.image $expected) $state.partition (and (not $state.count) (not $restoreBroker)) }}{{ fail (printf "Incomplete migration or unexpected image for %s" $role) }}{{ end -}}
    {{- if and (eq $step "finish") (not $state.ready) }}{{ fail "Wait for rollout before finish" }}{{ end -}}
  {{- end -}}
{{- else -}}
  {{- range $role, $state := $s -}}
    {{- $cfg := index $.values.images $role -}}
    {{- if ne (printf "%s:%s" $cfg.repository $cfg.tag) $source }}{{ fail (printf "Conflicting migration image override for %s" $role) }}{{ end -}}
    {{- $component := index $.values (ternary "bookkeeper" $role (eq $role "bookie")) -}}
    {{- if or (not $state.originalCount) (ne (int $component.replicaCount) $state.originalCount) }}{{ fail (printf "Cannot change replicas for %s during migration" $role) }}{{ end -}}
  {{- end -}}
  {{- if ne $hop "4.0.15" }}{{ fail "Expected hop 4.0.15 from 3.0.7" }}{{ end -}}
  {{- $steps := list "prepare" "bookies" "recovery" "brokers" "proxies" -}}
  {{- if not (has $step $steps) }}{{ fail "Unknown Pulsar migration step" }}{{ end -}}
  {{- $index := 0 -}}
  {{- range $i, $name := $steps }}{{ if eq $step $name }}{{ $index = $i }}{{ end }}{{ end -}}
  {{- $paused := eq $s.autorecovery.count 0 -}}
  {{- if or (not $s.zookeeper.ready) (ne $s.zookeeper.image $source) }}{{ fail "Check the ZooKeeper rollout and source version" }}{{ end -}}
  {{- if or (and (eq $index 1) (not $paused)) (and (gt $index 2) $paused) }}{{ fail "Check autorecovery before advancing" }}{{ end -}}
  {{- if and (has $step (list "prepare" "recovery")) $p }}{{ fail "Partition must be zero for this step" }}{{ end -}}
  {{- range $i, $role := $roles -}}
    {{- $state := index $s $role -}}
    {{- $pos := int (add1 $i) -}}
    {{- if not $state.ready }}{{ fail (printf "Wait for %s rollout" $role) }}{{ end -}}
    {{- if lt $pos $index -}}
      {{- if or (ne $state.image $v4) $state.partition }}{{ fail (printf "Complete %s first" $role) }}{{ end -}}
    {{- else if gt $pos $index -}}
      {{- if or (ne $state.image $source) $state.partition }}{{ fail (printf "Unexpected source for %s" $role) }}{{ end -}}
    {{- else -}}
      {{- if and (eq $role "autorecovery") (not $paused) (ne $state.image $v4) }}{{ fail "Pause autorecovery first" }}{{ end -}}
      {{- $start := eq $state.image $source -}}
      {{- if and (not $start) (ne $state.image $v4) }}{{ fail "Unsupported source image" }}{{ end -}}
      {{- $old := ternary $state.count $state.partition $start -}}
      {{- if and (ne $role "autorecovery") (or (lt $p 0) (and (ne $p (int (sub $old 1))) (or $start (ne $p $old)))) }}{{ fail "Decrease partition one ordinal at a time" }}{{ end -}}
      {{- $_ := set $state "image" $v4 -}}
      {{- $_ := set $state "partition" $p -}}
    {{- end -}}
  {{- end -}}
  {{- $_ := set $s.autorecovery "count" (ternary 0 $s.autorecovery.originalCount (lt $index 2)) -}}
{{- end -}}
{{- end -}}
