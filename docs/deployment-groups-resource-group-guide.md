# Deployment Groups and Resource Group Guide

## Overview

Milvus Helm supports deployment groups for splitting selected Milvus components into multiple Kubernetes Deployments. A deployment group is a Kubernetes deployment unit. It can carry its own replica count, labels, annotations, environment variables, and scheduling rules.

Deployment groups are conceptually independent from Milvus resource groups. If a group should join a Milvus resource group, inject the corresponding Milvus environment variable in that group and configure Milvus load settings explicitly. The legacy `replicaResourceGroups` value has additional compatibility behavior described below.

## Relationship with `replicaResourceGroups`

`replicaResourceGroups` is a backward-compatible convenience setting for QueryNode and StreamingNode resource group isolation. Deployment groups are a more general Kubernetes deployment mechanism. The table describes cluster mode with the chart-generated Milvus ConfigMap. If you set `customConfigMap`, configure the serving policy in that ConfigMap.

| Values | QueryNode and StreamingNode Deployments | Milvus serving configuration |
| --- | --- | --- |
| Only `replicaResourceGroups` | One Deployment per listed resource group. Helm injects `MILVUS_SERVER_LABEL_RESOURCE_GROUP`. | Helm sets the cluster-level replica count and target resource groups, selects the first resource group as the StreamingNode primary resource group, and enables strict resource group isolation. |
| Only component `groups` | One Deployment per group. Set `MILVUS_SERVER_LABEL_RESOURCE_GROUP` in `group.extraEnv` for per-group membership or in the component’s `extraEnv` to share a value across its groups. | Helm does not derive replica placement or target resource groups from component groups. Configure the serving policy explicitly. |
| Both settings | `queryNode.groups` takes precedence for QueryNode Deployment and HPA rendering. `streamingNode.groups` takes precedence for StreamingNode Deployment rendering. Precedence is evaluated independently for each component. | `replicaResourceGroups` still configures the cluster-level replica and resource group serving policy. |

`proxy.groups` and `dataNode.groups` do not interact with `replicaResourceGroups`.

When both settings are present, make sure the resource groups injected by `queryNode.groups` and `streamingNode.groups` match the resource groups targeted by the Milvus serving configuration. Otherwise, Milvus can target resource groups that have no corresponding QueryNode or StreamingNode capacity. With strict resource group isolation enabled, the cluster may remain non-compliant or replicas may not become serviceable.

## Migrating Existing `replicaResourceGroups` Configurations

Existing users do not need to migrate. A configuration that only uses `replicaResourceGroups` keeps its existing rendering and Milvus configuration behavior.

Migrate to component groups only when you need group-specific replica counts, labels, annotations, environment variables, or scheduling rules. Use the following procedure:

1. Record the current resource group list and effective values of `queryCoord.clusterLevelLoadReplicaNumber`, `queryCoord.clusterLevelLoadResourceGroups`, `streaming.primaryResourceGroup`, and `streaming.strictResourceGroupIsolation.enabled`.
2. Add matching `queryNode.groups` and `streamingNode.groups`. Set `MILVUS_SERVER_LABEL_RESOURCE_GROUP` in every resource-group-aware group. You can temporarily keep `replicaResourceGroups` so the existing Milvus serving policy remains configured, but the component groups will immediately take precedence for Deployment rendering.
3. Use group names that differ from the old resource group suffixes, for example `dg-rg-a` instead of `rg-a`. Reusing the old suffix gives the new group the same Deployment name while changing its immutable Kubernetes Deployment selector from `milvus.io/resource-group` to `milvus.io/deployment-group`, which causes the Helm upgrade to fail.
4. Apply the Helm upgrade and wait until the replacement QueryNode and StreamingNode capacity has registered in the expected resource groups. Check load-config compliance before proceeding.
5. Move the serving policy to explicit Milvus configuration management or `extraConfigFiles`, then remove `replicaResourceGroups` in a later Helm upgrade.

For example, the group name is a Kubernetes deployment identifier and does not need to equal its Milvus resource group:

```yaml
replicaResourceGroups:
  - rg-a
  - rg-b

queryNode:
  groups:
    - name: dg-rg-a
      replicas: 1
      extraEnv:
        - name: MILVUS_SERVER_LABEL_RESOURCE_GROUP
          value: rg-a
    - name: dg-rg-b
      replicas: 1
      extraEnv:
        - name: MILVUS_SERVER_LABEL_RESOURCE_GROUP
          value: rg-b

streamingNode:
  groups:
    - name: dg-rg-a
      replicas: 1
      extraEnv:
        - name: MILVUS_SERVER_LABEL_RESOURCE_GROUP
          value: rg-a
    - name: dg-rg-b
      replicas: 1
      extraEnv:
        - name: MILVUS_SERVER_LABEL_RESOURCE_GROUP
          value: rg-b
```

The current chart does not render the legacy per-resource-group Deployments and the replacement component-group Deployments for the same component at the same time. Switching to groups therefore replaces that component's Deployments. Plan a maintenance window. A zero-interruption migration requires a separate capacity-staging mechanism outside this chart or a future chart compatibility feature.

## Supported Components

The following components support multiple deployment groups:

- `proxy.groups`
- `dataNode.groups`
- `queryNode.groups`
- `streamingNode.groups`

`mixCoordinator` always renders a single Deployment. Use `mixCoordinator.labels`, `mixCoordinator.annotations`, and the normal scheduling fields to customize that Deployment.

When groups are configured, each group renders one Deployment named with the group suffix, for example `my-release-milvus-proxy-az1`. Each group also gets the reserved selector label `milvus.io/deployment-group: <group-name>` so Deployment selectors do not overlap. Global and group labels must preserve all Deployment selector values. Component Services keep selecting all pods for the component.

## Group Fields

Each group can use these fields for `proxy`, `dataNode`, `queryNode`, and `streamingNode`:

```yaml
name: az1
replicas: 1
labels: {}
annotations: {}
extraEnv: []
nodeSelector: {}
affinity: {}
tolerations: []
topologySpreadConstraints: []
```

`name` is required and must be unique within the component. Use up to 63 lowercase letters, digits, and hyphens, starting and ending with a letter or digit. Group labels are added to the Deployment and pod template. Scheduling fields in a group override the component-level scheduling fields for that group. Omit a scheduling field to inherit the component or global setting. Set `nodeSelector: {}`, `affinity: {}`, `tolerations: []`, or `topologySpreadConstraints: []` to clear the inherited setting.

For `proxy`, `dataNode`, and `queryNode`, enabling HPA renders one HPA per group. Each HPA targets the Deployment for that group.

## Split Components by AZ

This example splits Proxy and DataNode by availability zone. Labels are user-defined and can follow your own naming scheme.

```yaml
proxy:
  groups:
    - name: az1
      replicas: 1
      labels:
        topology.milvus.io/az: az1
      nodeSelector:
        topology.kubernetes.io/zone: us-east-1a
    - name: az2
      replicas: 1
      labels:
        topology.milvus.io/az: az2
      nodeSelector:
        topology.kubernetes.io/zone: us-east-1b

dataNode:
  groups:
    - name: az1
      replicas: 1
      labels:
        topology.milvus.io/az: az1
      nodeSelector:
        topology.kubernetes.io/zone: us-east-1a
    - name: az2
      replicas: 1
      labels:
        topology.milvus.io/az: az2
      nodeSelector:
        topology.kubernetes.io/zone: us-east-1b
```

## Split QueryNode and StreamingNode by Milvus Resource Group

Milvus resource group membership is controlled by the `MILVUS_SERVER_LABEL_RESOURCE_GROUP` environment variable. The Helm group itself does not imply a Milvus resource group, and the group `replicas` value is only the Kubernetes pod count for that Deployment.

```yaml
queryNode:
  groups:
    - name: rg-a-az1
      replicas: 1
      labels:
        topology.milvus.io/az: az1
      nodeSelector:
        topology.kubernetes.io/zone: us-east-1a
      extraEnv:
        - name: MILVUS_SERVER_LABEL_RESOURCE_GROUP
          value: rg-a
    - name: rg-b-az2
      replicas: 1
      labels:
        topology.milvus.io/az: az2
      nodeSelector:
        topology.kubernetes.io/zone: us-east-1b
      extraEnv:
        - name: MILVUS_SERVER_LABEL_RESOURCE_GROUP
          value: rg-b

streamingNode:
  groups:
    - name: rg-a-az1
      replicas: 1
      labels:
        topology.milvus.io/az: az1
      nodeSelector:
        topology.kubernetes.io/zone: us-east-1a
      extraEnv:
        - name: MILVUS_SERVER_LABEL_RESOURCE_GROUP
          value: rg-a
    - name: rg-b-az2
      replicas: 1
      labels:
        topology.milvus.io/az: az2
      nodeSelector:
        topology.kubernetes.io/zone: us-east-1b
      extraEnv:
        - name: MILVUS_SERVER_LABEL_RESOURCE_GROUP
          value: rg-b
```

## Configure Multi-Replica Serving

Deployment groups and Milvus resource groups solve different parts of the serving plan.

- AZ isolation is a Kubernetes scheduling concern. Use deployment groups, labels, and node selectors to place pods in different availability zones.
- Resource group isolation is a Milvus serving concern. Use `MILVUS_SERVER_LABEL_RESOURCE_GROUP` to let QueryNode and StreamingNode join specific Milvus resource groups.
- Replica management is a Milvus load concern. Use global Milvus load config to decide how many query replicas should exist and which resource groups should serve them.

Do not use the Helm group `replicas` field as the Milvus query replica count. The Helm value only controls Kubernetes pod count for that Deployment.

### Milvus Load Configs

The procedures below use these Milvus configuration keys:

| Key | Meaning |
| --- | --- |
| `queryCoord.clusterLevelLoadReplicaNumber` | Global query replica count. For example, `2` means Milvus should keep two query replicas by default at the cluster level. |
| `queryCoord.clusterLevelLoadResourceGroups` | Comma-separated target Milvus resource groups for cluster-level load placement. The number of resource groups should be at least the configured replica count. |
| `queryCoord.clusterLevelLoadForceOverrideUserReplicaMode` | When `true`, Milvus uses the global replica count and resource-group list as the cluster-level serving policy. Use this when the operator wants the global policy to be enforced consistently. |
| `streaming.primaryResourceGroup` | Target resource group for WAL primary placement. When set, WAL operations use StreamingNodes in that resource group. |
| `streaming.strictResourceGroupIsolation.enabled` | When `true`, StreamingNode assignment follows resource-group isolation strictly. If a replica resource group has no matching StreamingNode resource group, that replica will not receive a streaming query node assignment. |

You can update these configs through the Milvus configuration management API. The management API is served from the MixCoord management port, usually `<mixcoord-host>:9091`. Use direct `etcdctl` writes only when the management endpoint is unavailable or your operation runbook already manages Milvus dynamic config through etcd.

```bash
curl -X POST http://<mixcoord-host>:9091/management/config/alter \
  -H 'Content-Type: application/json' \
  -d '{
    "configs": [
      {"key": "queryCoord.clusterLevelLoadReplicaNumber", "value": "2"},
      {"key": "queryCoord.clusterLevelLoadResourceGroups", "value": "rg-a,rg-b"},
      {"key": "queryCoord.clusterLevelLoadForceOverrideUserReplicaMode", "value": "true"},
      {"key": "streaming.primaryResourceGroup", "value": "rg-a"},
      {"key": "streaming.strictResourceGroupIsolation.enabled", "value": "true"}
    ]
  }'
```

To inspect the current values:

```bash
curl 'http://<mixcoord-host>:9091/management/config/get?keys=queryCoord.clusterLevelLoadReplicaNumber,queryCoord.clusterLevelLoadResourceGroups,streaming.primaryResourceGroup'
```

Equivalent etcd writes:

```bash
ETCDCTL_API=3 etcdctl --endpoints=http://<etcd-endpoint>:2379 put \
  by-dev/config/queryCoord.clusterLevelLoadReplicaNumber 2
ETCDCTL_API=3 etcdctl --endpoints=http://<etcd-endpoint>:2379 put \
  by-dev/config/queryCoord.clusterLevelLoadResourceGroups rg-a,rg-b
ETCDCTL_API=3 etcdctl --endpoints=http://<etcd-endpoint>:2379 put \
  by-dev/config/queryCoord.clusterLevelLoadForceOverrideUserReplicaMode true
ETCDCTL_API=3 etcdctl --endpoints=http://<etcd-endpoint>:2379 put \
  by-dev/config/streaming.primaryResourceGroup rg-a
ETCDCTL_API=3 etcdctl --endpoints=http://<etcd-endpoint>:2379 put \
  by-dev/config/streaming.strictResourceGroupIsolation.enabled true
```

### Step 1: Create AZ-Isolated Capacity

Add deployment groups for the AZs that should host serving capacity.

What happens: Helm renders separate Kubernetes Deployments. Each Deployment has its own scheduling rules, so Kubernetes can place the pods in the intended AZ. The global Milvus replica placement does not change yet.

```yaml
queryNode:
  groups:
    - name: rg-a-az1
      replicas: 1
      nodeSelector:
        topology.kubernetes.io/zone: us-east-1a
      extraEnv:
        - name: MILVUS_SERVER_LABEL_RESOURCE_GROUP
          value: rg-a
    - name: rg-b-az2
      replicas: 1
      nodeSelector:
        topology.kubernetes.io/zone: us-east-1b
      extraEnv:
        - name: MILVUS_SERVER_LABEL_RESOURCE_GROUP
          value: rg-b
```

Configure `streamingNode.groups` with the same resource-group and AZ plan when StreamingNode also needs RG isolation.

### Step 2: Apply the Helm Upgrade

Apply the chart change that creates the deployment groups.

What happens: Kubernetes creates or updates the component Deployments. QueryNode and StreamingNode pods start and register into the Milvus resource group declared by `MILVUS_SERVER_LABEL_RESOURCE_GROUP`. The current global Milvus load config remains unchanged until you update it.

```bash
helm upgrade <release> <chart> -n <namespace> -f user.yaml
```

### Step 3: Set the Default Multi-Replica Policy

Set the desired global query replica count and the resource groups that should host those replicas.

What happens: QueryCoord starts converging the global serving plan to the configured replica count and target resource groups. Streaming uses the configured primary resource group when strict RG isolation is enabled.

```bash
curl -X POST http://<mixcoord-host>:9091/management/config/alter \
  -H 'Content-Type: application/json' \
  -d '{
    "configs": [
      {"key": "queryCoord.clusterLevelLoadReplicaNumber", "value": "2"},
      {"key": "queryCoord.clusterLevelLoadResourceGroups", "value": "rg-a,rg-b"},
      {"key": "queryCoord.clusterLevelLoadForceOverrideUserReplicaMode", "value": "true"},
      {"key": "streaming.primaryResourceGroup", "value": "rg-a"},
      {"key": "streaming.strictResourceGroupIsolation.enabled", "value": "true"}
    ]
  }'
```

### Step 4: Wait for Load-Config Compliance

Check the compliance endpoint before treating the new serving plan as ready.

What happens: Milvus reports whether the expected replica count, target resource groups, query visibility, shard serviceability, old-resource cleanup, and primary RG placement have converged.

```bash
curl http://<mixcoord-host>:9091/management/replica/loadconfig/compliance
```

### Step 5: Keep Replica Placement in Milvus

Manage replica count and resource-group placement through Milvus load config instead of adding or removing Helm deployment groups.

What happens: Helm continues to describe available Kubernetes capacity. Milvus remains responsible for the global replica count and target resource-group placement.

## Per-Replica Upgrading

Use this procedure when global multi-replica serving should move from old resource groups to new resource groups one replica at a time. The example starts with two serving replicas on `old_rg_a` and `old_rg_b`, then moves them to `new_rg_a` and `new_rg_b`.

Check whether each loaded collection uses the cluster-level replica policy before starting. If a collection has a user-specified replica policy, migrate it separately or explicitly enable `queryCoord.clusterLevelLoadForceOverrideUserReplicaMode` to adopt the cluster-level policy. Adoption can overwrite user-set replica counts and resource groups. Disabling the setting later does not restore the previous policy.

- Expansion phase for one replica: prepare the new node resource with Helm, then increase the Milvus replica config by one, then wait for compliance.
- Shrink phase for the same replica: decrease the Milvus replica config by one, then wait for compliance, then remove the old node resource with Helm.

Repeat the expansion and shrink sequence for each replica pair.

### Step 1: Confirm the Current State

```bash
curl 'http://<mixcoord-host>:9091/management/config/get?keys=queryCoord.clusterLevelLoadReplicaNumber,queryCoord.clusterLevelLoadResourceGroups,queryCoord.clusterLevelLoadForceOverrideUserReplicaMode,streaming.primaryResourceGroup'
```

Expected state:

- `queryCoord.clusterLevelLoadReplicaNumber` is `2`.
- `queryCoord.clusterLevelLoadResourceGroups` is `old_rg_a,old_rg_b`.
- `streaming.primaryResourceGroup` points to the old primary group, for example `old_rg_a`.

What happens: no serving state changes. This step only confirms the starting point before the upgrade.

### Step 2: Add Capacity for `new_rg_a`

Add the new QueryNode and StreamingNode deployment groups for `new_rg_a` in `user.yaml`, then apply the Helm upgrade.

What happens: Kubernetes creates the new pods. The new pods register into `new_rg_a`, but Milvus does not place a serving replica there until the global load config includes `new_rg_a`.

```bash
helm upgrade <release> <chart> -n <namespace> -f user.yaml
```

### Step 3: Expand Milvus Replicas for `new_rg_a`

Increase the global replica count from `2` to `3` and add `new_rg_a` to the target resource-group list.

```bash
curl -X POST http://<mixcoord-host>:9091/management/config/alter \
  -H 'Content-Type: application/json' \
  -d '{
    "configs": [
      {"key": "queryCoord.clusterLevelLoadReplicaNumber", "value": "3"},
      {"key": "queryCoord.clusterLevelLoadResourceGroups", "value": "old_rg_a,old_rg_b,new_rg_a"}
    ]
  }'
```

What happens: QueryCoord starts creating one additional serving replica on `new_rg_a`. The existing replicas on `old_rg_a` and `old_rg_b` remain available while the new replica is being prepared.

### Step 4: Wait Until the Expanded State Is Ready

```bash
curl http://<mixcoord-host>:9091/management/replica/loadconfig/compliance
```

What happens: Milvus may report `NotReady` while the new replica is still loading or becoming serviceable. Continue polling this endpoint until it reports `Ready`. At this point `old_rg_a`, `old_rg_b`, and `new_rg_a` are serving according to the expanded config.

### Step 5: Shrink Milvus Replicas Away from `old_rg_a`

Reduce the global replica count back to `2` and remove `old_rg_a` from the target resource-group list.

If `old_rg_a` is the current primary streaming group, update `streaming.primaryResourceGroup` in the same operation window.

```bash
curl -X POST http://<mixcoord-host>:9091/management/config/alter \
  -H 'Content-Type: application/json' \
  -d '{
    "configs": [
      {"key": "streaming.primaryResourceGroup", "value": "new_rg_a"},
      {"key": "queryCoord.clusterLevelLoadReplicaNumber", "value": "2"},
      {"key": "queryCoord.clusterLevelLoadResourceGroups", "value": "old_rg_b,new_rg_a"}
    ]
  }'
```

What happens: Milvus starts releasing the serving replica on `old_rg_a` and converging to the `old_rg_b,new_rg_a` target. Kubernetes resources for `old_rg_a` are still present during this step.

### Step 6: Wait Until the Shrunk State Is Ready

```bash
curl http://<mixcoord-host>:9091/management/replica/loadconfig/compliance
```

Wait for `Ready` to confirm convergence for collections governed by the cluster-level policy and the configured primary WAL placement. With force override disabled, the compliance check can report `Ready` while a collection with a user-specified policy still has a healthy replica in `old_rg_a`. Before removing capacity, inspect the actual replica placement of every loaded collection across all databases, for example with PyMilvus `Collection.get_replicas()`. Confirm the expected replacement replicas are serving and no replica remains in `old_rg_a`.

### Step 7: Remove `old_rg_a` Capacity

After confirming the old group is drained in Step 6, remove its QueryNode and StreamingNode deployment groups from `user.yaml` and apply the Helm upgrade.

```bash
helm upgrade <release> <chart> -n <namespace> -f user.yaml
```

What happens: Kubernetes removes the old pods for `old_rg_a`. The serving plan already excludes `old_rg_a`, so removing the old Deployments should not change Milvus replica placement.

### Step 8: Repeat for `old_rg_b` and `new_rg_b`

Use the same sequence to move the remaining replica from `old_rg_b` to `new_rg_b`: add `new_rg_b` capacity with Helm, expand the Milvus replica config by one and wait for compliance, shrink the config away from `old_rg_b` and wait for compliance, then remove `old_rg_b` capacity with Helm.

What happens: only one replica pair is changed in each round. Existing serving replicas stay in place while the new replica becomes ready, and old node resources are removed only after Milvus no longer targets that old resource group.
