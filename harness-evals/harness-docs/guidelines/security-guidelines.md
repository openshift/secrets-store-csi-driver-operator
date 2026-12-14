# Security Guidelines

## RBAC Principles

- Follow least-privilege: each component gets its own `ClusterRole` scoped to exactly the verbs and resources it needs.
- The operator defines two ClusterRoles in `assets/rbac/`:
  - **`privileged_role.yaml`** — grants `use` on the `privileged` SecurityContextConstraint (SCC). Only the node plugin DaemonSet ServiceAccount binds this (via `node_privileged_binding.yaml`).
  - **`secretproviderclasses_role.yaml`** — node-plugin permissions: `get`/`list`/`watch` on `secrets`, `pods`, `secretproviderclasses`, `csidrivers`; full CRUD on `secrets` (for the sync-as-Kubernetes-secret feature) and `secretproviderclasspodstatuses`; `create`/`patch` on `events`. Bound via `secretproviderclasses_binding.yaml`.
- Prefer keeping per-component RBAC separation so a compromised component cannot escalate.
- When adding a new resource permission, add it to the correct component role, not a shared one.

### Accepted residual: cluster-scoped Secret verbs on the node SA

The node plugin ClusterRole (`assets/rbac/secretproviderclasses_role.yaml`) grants cluster-scoped CRUD on `secrets` for the sync-as-Kubernetes-secret feature. Kubernetes RBAC cannot express “Secrets only in the mounting pod’s namespace” for a node DaemonSet that serves every namespace, so the Role stays cluster-scoped.

**Accepted control:** namespace confinement is enforced in the operand driver (`openshift/secrets-store-csi-driver`): SecretProviderClass lookup uses the pod namespace, and synced Secrets are written only to that namespace (`secretObjects` has no target-namespace field). Broad Secret RBAC alone is not a tenant privilege-escalation path.

**Do not** copy these Secret sync verbs onto the operator ServiceAccount in the CSV (`clusterPermissions`). They belong only on the node SA via the operand role/binding assets.

## SecurityContextConstraints (SCC)

- The node plugin DaemonSet runs under the `privileged` SCC because CSI node drivers require host-level access (mount propagation, `/var/lib/kubelet` access).
- The `privileged_role.yaml` + `node_privileged_binding.yaml` pair grants this — avoid adding `privileged` SCC access to other components without justification.
- Prefer `readOnlyRootFilesystem: true` on all containers. The node-registrar sidecar already sets this.

## Container Security Contexts

- The `csi-driver` container in the DaemonSet (`assets/node.yaml`) runs with `privileged: true`, required for CSI mount operations.
- The `csi-node-driver-registrar` sidecar runs with `privileged: true` and `readOnlyRootFilesystem: true`.
- The `csi-liveness-probe` sidecar runs non-privileged with `readOnlyRootFilesystem: true`.
- When adding new containers, default to non-privileged with `readOnlyRootFilesystem: true`. Only escalate with a documented justification.

## Service Account Token Handling

- Pod service account tokens for workload identity federation (WIF) are requested via `CSIDriver.spec.tokenRequests` (configured dynamically from `ClusterCSIDriver.spec.driverConfig.secretsStore.tokenRequests`, see `pkg/operator/csidriver_asset.go`). Kubelet mints these tokens using its own node identity and passes them to the driver in the `NodePublishVolume` request context — the node plugin's ServiceAccount does not need `serviceaccounts/token` create permission for this.
- Projected service account tokens should be mounted via `serviceAccountToken` volume projections with explicit `expirationSeconds` and `audience` when applicable.

## TLS and Certificate Management

- The operator creates a `Service` for metrics/healthz endpoints with `service.beta.openshift.io/serving-cert-secret-name` annotation — OpenShift's service-ca-operator auto-generates and rotates the TLS certificate.
- Operator metrics are served over HTTPS on `:8443` via Controllercmd. Cipher suites and minimum TLS version come from `apiserver.config.openshift.io/cluster` when `spec.tlsAdherence` requires honoring the cluster profile (`StrictAllComponents`, or any unknown value). Empty / `LegacyAdheringComponentsOnly` keeps Controllercmd defaults for upgrade compatibility. See `pkg/tls/`.
- Startup resolves the cluster TLS profile with retry/backoff (`ResolveFromCluster`) and, when honoring, writes a temp `GenericOperatorConfig` and points Controllercmd `--config` at it (stock `StartController`, no custom Run path). If every configured cipher is dropped by Go's crypto/tls mapping, a warning is logged.
- A `SecurityProfileWatcher` watches both `tlsSecurityProfile` and `tlsAdherence` and restarts the operator at most once via `RequestShutdown` when either changes, or when live TLS settings become unresolvable.
- Do not check the `TLSAdherence` feature gate in operator code — an unset `tlsAdherence` field unmarshals as empty and is treated as Legacy.
- CA bundles are injected via ConfigMaps annotated with `config.openshift.io/inject-trusted-cabundle: "true"` (see `assets/cabundle_cm.yaml`).
- Prefer annotation-based auto-provisioning over hard-coding certificates or keys in manifests.
- The operator mounts the CA bundle into the operand as a volume — see `assets/node.yaml` for the volume/volumeMount pattern.

## Image References

- Container images use variable substitution (`${NODE_DRIVER_REGISTRAR_IMAGE}`, `${LIVENESS_PROBE_IMAGE}`, etc.) for deploy-time image injection.
- Prefer the substitution pattern so the operator can pin images from the cluster's release payload rather than hard-coding image tags or digests.

## Secrets Handling in Code

- The operator reads ClusterCSIDriver and related config objects to determine desired state — it does not directly handle user secrets.
- The CSI driver itself (upstream, not this operator) handles secret volume mounts. This operator only manages the lifecycle of the driver deployment.
- Avoid logging secret values. The operator uses `klog` — ensure no secret content reaches log statements.

## Host Path Security

- The DaemonSet mounts several host paths: `/var/lib/kubelet/pods` (for CSI), `/var/lib/kubelet/plugins`, `/run/secrets-store-csi`.
- Host path mounts should use explicit `type: DirectoryOrCreate` or `type: Directory`.
- `mountPropagation: Bidirectional` is set on the kubelet pods mount so CSI-mounted volumes are visible to the host. Do not use Bidirectional propagation on other mounts without justification.

## Network and Port Security

- Operator metrics are served on container port 8443 over HTTPS (service-CA cert + cluster TLS profile when adherence requires it).
- Operand (CSI driver) metrics are served on container port 8095 over plaintext HTTP; the CSI gRPC endpoint listens on a Unix socket at `/csi/csi.sock`. Prefer Unix sockets for driver endpoints to avoid network exposure.
- Liveness probes use HTTP on port 9808, served by the `csi-liveness-probe` sidecar container.

## References

- [Component Architecture](../architecture/components.md)
- [Platform Security Practices](https://github.com/openshift/enhancements/tree/master/ai-docs/) — Cross-repo RBAC, SCC, and TLS patterns
