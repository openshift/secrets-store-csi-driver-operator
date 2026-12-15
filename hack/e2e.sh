#!/bin/bash

set -o xtrace
set -o nounset
set -o pipefail

# The operator, driver, and e2e-provider pods must already be deployed on the cluster
# before running this test script.
export KUBECONFIG=${KUBECONFIG:-$HOME/.kube/config}
export E2E_PROVIDER_NAMESPACE=${E2E_PROVIDER_NAMESPACE:-openshift-cluster-csi-drivers}
export E2E_PROVIDER_APP_LABEL=${E2E_PROVIDER_APP_LABEL:-csi-secrets-store-e2e-provider}
export E2E_PROVIDER_SELECTOR="app=${E2E_PROVIDER_APP_LABEL}"
export PROVISIONER_NAME="secrets-store.csi.k8s.io"

# The test namespace is created with a "random" postfix
POSTFIX_CHARS=$(echo $RANDOM | md5sum | head -c5)
export E2E_TEST_NAMESPACE=secrets-store-test-ns-${POSTFIX_CHARS}
export E2E_TEST_SERVICEACCOUNT_NAME=default
export E2E_TEST_SERVICEACCOUNT=system:serviceaccount:${E2E_TEST_NAMESPACE}:${E2E_TEST_SERVICEACCOUNT_NAME}
export E2E_TEST_PROVIDER=e2e-provider
export E2E_TEST_IMAGE=quay.io/openshifttest/busybox:multiarch
export E2E_TEST_POD_TIMEOUT=120 # seconds
export E2E_TEST_CONTAINER_NAME=test-container

# Require OLMConfig roleAggregation.disable=true for e2e, verify owned-CRD
# admin/edit/view ClusterRoles (SPC + SPCPodStatus) no longer carry aggregation
# labels, and verify default admin/edit/view no longer grant those CR verbs.
# crdview roles are excluded (CRD get into view, not CR verbs).
SPC_API_GROUP="secrets-store.csi.x-k8s.io"

clusterrole_has_no_spc_rules() {
	local clusterrole=$1
	local matched
	matched=$(oc get clusterrole "${clusterrole}" -o jsonpath='{range .rules[*]}{.apiGroups}{"|"}{.resources}{"\n"}{end}' \
		| grep -F "${SPC_API_GROUP}" || true)
	if [[ -n "${matched}" ]]; then
		echo "  FAIL ClusterRole/${clusterrole}: still has ${SPC_API_GROUP} rules:"
		echo "${matched}" | sed 's/^/    /'
		return 1
	fi
	echo "  OK   ClusterRole/${clusterrole}: no ${SPC_API_GROUP} rules"
	return 0
}

verify_default_roles_deny_spc_access() {
	local check_ns="sscsi-olm-agg-check"
	local sa_edit="tenant-edit"
	local sa_view="tenant-view"
	local as_edit="system:serviceaccount:${check_ns}:${sa_edit}"
	local as_view="system:serviceaccount:${check_ns}:${sa_view}"

	echo "Verifying default admin/edit/view ClusterRoles no longer include owned-CR rules"
	local aggregated
	for aggregated in admin edit view; do
		if ! clusterrole_has_no_spc_rules "${aggregated}"; then
			return 1
		fi
	done

	echo "Creating temporary namespace ${check_ns} for can-i checks"
	oc delete namespace "${check_ns}" --ignore-not-found=true --wait=false >/dev/null 2>&1 || true
	local waited=0
	while oc get namespace "${check_ns}" >/dev/null 2>&1; do
		if [[ "${waited}" -ge 60 ]]; then
			echo "ERROR: namespace ${check_ns} still exists after delete wait"
			return 1
		fi
		sleep 2
		waited=$((waited + 2))
	done
	oc create namespace "${check_ns}" || return 1
	oc create serviceaccount "${sa_edit}" -n "${check_ns}" || return 1
	oc create serviceaccount "${sa_view}" -n "${check_ns}" || return 1
	oc adm policy add-role-to-user edit -z "${sa_edit}" -n "${check_ns}" || return 1
	oc adm policy add-role-to-user view -z "${sa_view}" -n "${check_ns}" || return 1

	echo "Waiting for edit/view bindings to deny SecretProviderClass and SecretProviderClassPodStatus access"
	# Use '|' separators: system:serviceaccount:... contains colons.
	local i remaining resource verb result as_user role_name entry
	local -a checks=(
		"edit|${as_edit}|create|secretproviderclasses"
		"edit|${as_edit}|get|secretproviderclasses"
		"edit|${as_edit}|create|secretproviderclasspodstatuses"
		"edit|${as_edit}|get|secretproviderclasspodstatuses"
		"view|${as_view}|get|secretproviderclasses"
		"view|${as_view}|list|secretproviderclasses"
		"view|${as_view}|get|secretproviderclasspodstatuses"
		"view|${as_view}|list|secretproviderclasspodstatuses"
	)
	for i in $(seq 1 30); do
		remaining=0
		echo "--- can-i attempt ${i}/30 ---"
		for entry in "${checks[@]}"; do
			IFS='|' read -r role_name as_user verb resource <<<"${entry}"
			# oc auth can-i prints "no" and exits 1 when denied; do not append another "no".
			result=$(oc auth can-i "${verb}" "${resource}.${SPC_API_GROUP}" --as="${as_user}" -n "${check_ns}" 2>/dev/null || true)
			result=$(echo -n "${result}" | tr -d '[:space:]')
			if [[ -z "${result}" ]]; then
				result="no"
			fi
			if [[ "${result}" != "no" ]]; then
				echo "  FAIL role=${role_name} as=${as_user} can-i ${verb} ${resource}: got '${result}', expected 'no'"
				remaining=$((remaining + 1))
			else
				echo "  OK   role=${role_name} as=${as_user} can-i ${verb} ${resource}: no"
			fi
		done
		if [[ "${remaining}" -eq 0 ]]; then
			echo "Default edit/view bindings deny owned-CR access"
			oc delete namespace "${check_ns}" --ignore-not-found=true --wait=false >/dev/null 2>&1 || true
			return 0
		fi
		echo "${remaining} can-i check(s) still allowed; retrying in 2s (aggregation reconcile may lag)"
		sleep 2
		for aggregated in admin edit view; do
			clusterrole_has_no_spc_rules "${aggregated}" || true
		done
	done

	echo "ERROR: default edit/view still allow owned-CR access after roleAggregation.disable"
	for aggregated in admin edit view; do
		echo "--- ClusterRole/${aggregated} ---"
		oc get clusterrole "${aggregated}" -o jsonpath='{range .rules[*]}{.apiGroups}{"|"}{.resources}{"|"}{.verbs}{"\n"}{end}' \
			| grep -F "${SPC_API_GROUP}" || echo "(no ${SPC_API_GROUP} rules in dump)"
	done
	oc delete namespace "${check_ns}" --ignore-not-found=true --wait=false >/dev/null 2>&1 || true
	return 1
}

disable_olm_role_aggregation() {
	echo "=== OLM role aggregation disable (required) ==="
	echo "Requiring OLMConfig.spec.features.roleAggregation.disable=true"
	oc get olmconfig cluster || return 1
	oc explain olmconfig.spec.features.roleAggregation.disable >/dev/null || return 1
	oc patch olmconfig cluster --type=merge -p '{"spec":{"features":{"roleAggregation":{"disable":true}}}}' || return 1

	local disabled
	disabled=$(oc get olmconfig cluster -o jsonpath='{.spec.features.roleAggregation.disable}')
	echo "OLMConfig.spec.features.roleAggregation=$(oc get olmconfig cluster -o jsonpath='{.spec.features.roleAggregation}')"
	if [[ "${disabled}" != "true" ]]; then
		echo "ERROR: OLMConfig.spec.features.roleAggregation.disable is '${disabled}', expected 'true'"
		return 1
	fi
	echo "OLMConfig roleAggregation.disable verified=true"

	local -a roles=(
		"secretproviderclasses.secrets-store.csi.x-k8s.io-v1-admin:aggregate-to-admin"
		"secretproviderclasses.secrets-store.csi.x-k8s.io-v1-edit:aggregate-to-edit"
		"secretproviderclasses.secrets-store.csi.x-k8s.io-v1-view:aggregate-to-view"
		"secretproviderclasspodstatuses.secrets-store.csi.x-k8s.io-v1-admin:aggregate-to-admin"
		"secretproviderclasspodstatuses.secrets-store.csi.x-k8s.io-v1-edit:aggregate-to-edit"
		"secretproviderclasspodstatuses.secrets-store.csi.x-k8s.io-v1-view:aggregate-to-view"
	)

	echo "Checking that OLM owned-CRD admin/edit/view ClusterRoles exist and have no aggregation labels"
	local entry role label_key
	for entry in "${roles[@]}"; do
		role="${entry%%:*}"
		if ! oc get clusterrole "${role}" >/dev/null 2>&1; then
			echo "ERROR: expected ClusterRole ${role} not found (operator CSV owned-CRD roles should exist)"
			return 1
		fi
		echo "  found ClusterRole/${role}"
	done

	echo "Waiting for olm.opgroup.permissions/aggregate-to-* labels to be removed"
	local i remaining label labels
	for i in $(seq 1 30); do
		remaining=0
		echo "--- label attempt ${i}/30 ---"
		for entry in "${roles[@]}"; do
			role="${entry%%:*}"
			label_key="${entry##*:}"
			label=$(oc get clusterrole "${role}" -o jsonpath="{.metadata.labels.olm\.opgroup\.permissions/${label_key}}" 2>/dev/null || true)
			labels=$(oc get clusterrole "${role}" -o jsonpath='{.metadata.labels}' 2>/dev/null || true)
			if [[ -n "${label}" ]]; then
				echo "  FAIL ClusterRole/${role}: still has olm.opgroup.permissions/${label_key}=${label} labels=${labels}"
				remaining=$((remaining + 1))
			else
				echo "  OK   ClusterRole/${role}: olm.opgroup.permissions/${label_key} absent labels=${labels}"
			fi
		done
		if [[ "${remaining}" -eq 0 ]]; then
			echo "All owned-CRD admin/edit/view aggregation labels cleared"
			if ! verify_default_roles_deny_spc_access; then
				return 1
			fi
			echo "=== OLM role aggregation disable PASSED ==="
			return 0
		fi
		echo "${remaining} ClusterRole(s) still carry aggregation labels; retrying in 2s"
		sleep 2
	done

	echo "ERROR: aggregation labels still present on one or more owned-CRD ClusterRoles after disable"
	for entry in "${roles[@]}"; do
		role="${entry%%:*}"
		echo "--- ClusterRole/${role} ---"
		oc get clusterrole "${role}" -o yaml
	done
	return 1
}

# Check that CSI Driver and E2E Provider pods exist
test_prechecks() {
	echo "Running test prechecks"
	disable_olm_role_aggregation || return 1
	oc get csidriver ${PROVISIONER_NAME} || return 1
	oc wait pod -n ${E2E_PROVIDER_NAMESPACE} --selector=${E2E_PROVIDER_SELECTOR} --for=condition=Ready --timeout=30s || return 1
	echo "test_prechecks PASSED"
	return 0
}

test_setup() {
	echo "Creating test namespace"
	oc new-project ${E2E_TEST_NAMESPACE} || return 1

	# Allow creation of privileged pods for this test. The e2e-provider must be
	# privileged to bind to a unix domain socket on the host, and the test pod
	# must be privileged to read files created by the e2e-provider.
	oc adm policy add-scc-to-user privileged ${E2E_TEST_SERVICEACCOUNT} || return 1
	oc label ns ${E2E_TEST_NAMESPACE} security.openshift.io/scc.podSecurityLabelSync=false pod-security.kubernetes.io/enforce=privileged pod-security.kubernetes.io/audit=privileged pod-security.kubernetes.io/warn=privileged --overwrite || return 1

	echo "Creating SecretProviderClass"
	oc apply -f - <<EOF
apiVersion: secrets-store.csi.x-k8s.io/v1
kind: SecretProviderClass
metadata:
  name: ${E2E_TEST_PROVIDER}
  namespace: ${E2E_TEST_NAMESPACE}
spec:
  provider: ${E2E_TEST_PROVIDER}
  parameters:
    objects: |
      array:
        - |
          objectName: foo
          objectVersion: v1
        - |
          objectName: fookey
          objectVersion: v1
EOF
	return $?
}

test_teardown() {
	echo "Deleting test namespace"
	oc delete project ${E2E_TEST_NAMESPACE}
	return $?
}

test_pods_dump() {
	echo "Describing pods in namespace ${E2E_TEST_NAMESPACE}"
	oc describe pods -n ${E2E_TEST_NAMESPACE}
	oc get pods -n ${E2E_TEST_NAMESPACE} -o yaml
	return 0
}

test_pod_create() {
	local TEST_POD_NAME=$1
	echo "Creating test pod ${TEST_POD_NAME}"
	oc apply -f - <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: ${TEST_POD_NAME}
  namespace: ${E2E_TEST_NAMESPACE}
  labels:
    name: ${TEST_POD_NAME}
spec:
  serviceAccountName: ${E2E_TEST_SERVICEACCOUNT_NAME}
  containers:
  - name: ${E2E_TEST_CONTAINER_NAME}
    image: ${E2E_TEST_IMAGE}
    command:
    - sh
    - -c
    - cat /mnt/test-vol/foo && sleep ${E2E_TEST_POD_TIMEOUT}
    securityContext:
      privileged: true
    volumeMounts:
    - mountPath: /mnt/test-vol
      name: test-vol
      readOnly: true
    terminationMessagePolicy: FallbackToLogsOnError
  volumes:
  - csi:
      driver: ${PROVISIONER_NAME}
      readOnly: true
      volumeAttributes:
        secretProviderClass: ${E2E_TEST_PROVIDER}
    name: test-vol
EOF
	return $?
}

test_pod_delete() {
	local TEST_POD_NAME=$1
	echo "Deleting test pod ${TEST_POD_NAME}"
	oc delete pod/${TEST_POD_NAME} -n ${E2E_TEST_NAMESPACE}
	return $?
}

test_pod_wait() {
	local TEST_POD_NAME=$1
	echo "Waiting for pod ${TEST_POD_NAME} to be ready"
	oc wait pod -n ${E2E_TEST_NAMESPACE} --selector=name=${TEST_POD_NAME} --for=condition=Ready --timeout=${E2E_TEST_POD_TIMEOUT}s
	return $?
}

test_pod_log_check() {
	local TEST_POD_NAME=$1
	echo "Checking logs of pod ${TEST_POD_NAME} for secret value"
	LOG_CONTENTS=$(oc logs pod/${TEST_POD_NAME} -n ${E2E_TEST_NAMESPACE} -c ${E2E_TEST_CONTAINER_NAME})
	EXPECTED_VALUE=secret
	if [ "${LOG_CONTENTS}" != "${EXPECTED_VALUE}" ]; then
		echo "Log contents do not match expected value: ${EXPECTED_VALUE}"
		return 1
	fi
	return 0
}

test_pod_with_secret() {
	local TEST_POD_NAME=test-pod-with-secret
	test_pod_create ${TEST_POD_NAME} || return 1
	test_pod_wait ${TEST_POD_NAME} || return 1
	test_pods_dump
	test_pod_log_check ${TEST_POD_NAME} || return 1
	test_pod_delete ${TEST_POD_NAME} || return 1
	echo "test_pod_with_secret PASSED"
	return 0
}

test_prechecks
if [ $? -ne 0 ]; then
	echo "test_prechecks FAILED"
	exit 1
fi

test_setup
if [ $? -ne 0 ]; then
	echo "test_setup FAILED"
	test_teardown
	exit 1
fi

test_pod_with_secret
if [ $? -ne 0 ]; then
	echo "test_pod_with_secret FAILED"
	test_pods_dump
	test_teardown
	exit 1
fi

test_teardown
if [ $? -ne 0 ]; then
	echo "test_teardown FAILED"
	exit 1
fi

echo "All tests PASSED"
exit 0
