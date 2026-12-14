#!/bin/bash
# Entrypoint for the E2E test container image.
# Used by the RHOAI shift-left Jenkins pipeline via `podman run`.
#
# Environment variables:
#   KUBECONFIG               - Path to kubeconfig file (mounted by Jenkins)
#   E2E_LABEL_FILTER         - Ginkgo label filter (e.g. "smoke", "tier1", "tier1 || tier2")
#   E2E_JUNIT_REPORT         - JUnit report path (default: /results/results_e2e_xunit.xml)
#   E2E_NS                   - Test namespace (default: bbr-e2e)
#   E2E_GATEWAY_NAMESPACE    - Gateway namespace (default: default)
#   E2E_GATEWAY_NAME         - Gateway name (default: e2e-gateway)
#   E2E_SIMULATOR_ENDPOINT   - Simulator IP/host (set by setup-kind.sh; no default)
#   E2E_GATEWAY_SVC_NAME     - Gateway k8s service name (default: <gateway-name>-istio)
#   E2E_SIMULATOR_VALIDATE_KEYS - Enable key validation tests (true/false)

set -euo pipefail

REPORT_PATH="${E2E_JUNIT_REPORT:-/results/results_e2e_xunit.xml}"

# Ensure the report directory exists.
mkdir -p "$(dirname "$REPORT_PATH")"

# Validate kubeconfig.
if [[ -z "${KUBECONFIG:-}" ]]; then
    echo "ERROR: KUBECONFIG environment variable is not set."
    echo "Mount a kubeconfig file and set KUBECONFIG to its path."
    exit 1
fi

if [[ ! -f "$KUBECONFIG" ]]; then
    echo "ERROR: KUBECONFIG file not found at: $KUBECONFIG"
    exit 1
fi

echo "Verifying cluster connectivity..."
if ! oc cluster-info --request-timeout=10s >/dev/null 2>&1; then
    echo "ERROR: Cannot connect to the cluster. Check KUBECONFIG."
    exit 1
fi
echo "Cluster connectivity OK."

# Set KUBECTL_BIN so Go tests use oc consistently with this script.
export KUBECTL_BIN=oc

# Ensure ExternalModel CRD is installed (required for E2E tests).
if ! oc get crd externalmodels.maas.opendatahub.io >/dev/null 2>&1; then
    echo "ExternalModel CRD not found, installing..."
    oc apply -f https://raw.githubusercontent.com/opendatahub-io/models-as-a-service/refs/heads/main/deployment/base/maas-controller/crd/bases/maas.opendatahub.io_externalmodels.yaml
    echo "ExternalModel CRD installed."
else
    echo "ExternalModel CRD already installed."
fi

# Ensure inference.opendatahub.io CRDs are installed.
if ! oc get crd externalproviders.inference.opendatahub.io >/dev/null 2>&1; then
    echo "Installing inference.opendatahub.io CRDs..."
    oc apply -f /e2e/crds/
    echo "inference.opendatahub.io CRDs installed."
else
    echo "inference.opendatahub.io CRDs already installed."
fi

# ─── Simulator ───────────────────────────────────────────────────────────────
# If E2E_SIMULATOR_ENDPOINT is not set, deploy llm-katan in echo mode as a
# pod inside the cluster with a TLS frontend on port 8443. The Kind CI path
# starts the simulator as a Docker container instead (see setup-kind.sh).
#
# TLS is required because the ExternalProvider controller rejects plaintext
# transport with any auth type (CWE-319).
SIMULATOR_DEPLOYED=false
SIMULATOR_NS="${E2E_GATEWAY_NAMESPACE:-default}"
GATEWAY_NAMESPACE="${E2E_GATEWAY_NAMESPACE:-default}"
GATEWAY_NAME="${E2E_GATEWAY_NAME:-e2e-gateway}"
SIMULATOR_CA_CONFIGMAP="e2e-simulator-ca"
SIMULATOR_GATEWAY_PARAMS="e2e-simulator-gw-params"

generate_simulator_certs() {
    local cert_dir="$1"
    mkdir -p "$cert_dir"
    echo "Generating self-signed TLS certificates for simulator..."
    openssl req -x509 -newkey rsa:2048 -nodes -days 7 -subj "/CN=ipp-e2e-ca" \
        -keyout "$cert_dir/ca.key" -out "$cert_dir/ca.crt" 2>/dev/null
    openssl req -newkey rsa:2048 -nodes -subj "/CN=ipp-e2e-simulator" \
        -addext "subjectAltName=DNS:*.sslip.io" \
        -keyout "$cert_dir/server.key" -out "$cert_dir/server.csr" 2>/dev/null
    openssl x509 -req -days 7 -in "$cert_dir/server.csr" \
        -CA "$cert_dir/ca.crt" -CAkey "$cert_dir/ca.key" -CAcreateserial \
        -copy_extensions copy -out "$cert_dir/server.crt" 2>/dev/null
}

if [[ -z "${E2E_SIMULATOR_ENDPOINT:-}" ]]; then
    CERT_DIR=$(mktemp -d)
    generate_simulator_certs "$CERT_DIR"

    echo "Creating TLS secret and CA trust material..."
    oc create secret generic simulator-tls -n "$SIMULATOR_NS" \
        --from-file=server.crt="$CERT_DIR/server.crt" \
        --from-file=server.key="$CERT_DIR/server.key" \
        --dry-run=client -o yaml | oc apply -f -

    # Install CA into the gateway proxy's trust store so Istio can verify
    # the simulator's self-signed certificate during TLS origination.
    oc create configmap "$SIMULATOR_CA_CONFIGMAP" -n "$GATEWAY_NAMESPACE" \
        --from-file=ca-certificates.crt="$CERT_DIR/ca.crt" \
        --dry-run=client -o yaml | oc apply -f -
    oc apply -f - <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: ${SIMULATOR_GATEWAY_PARAMS}
  namespace: ${GATEWAY_NAMESPACE}
data:
  deployment: |
    spec:
      template:
        spec:
          volumes:
          - name: e2e-simulator-ca
            configMap:
              name: ${SIMULATOR_CA_CONFIGMAP}
          containers:
          - name: istio-proxy
            volumeMounts:
            - name: e2e-simulator-ca
              mountPath: /etc/ssl/certs/ca-certificates.crt
              subPath: ca-certificates.crt
EOF
    # Update the Gateway to reference the params ConfigMap (best-effort;
    # may not apply if the Gateway is managed by an operator).
    oc patch gateway "$GATEWAY_NAME" -n "$GATEWAY_NAMESPACE" --type=merge \
        -p "{\"spec\":{\"infrastructure\":{\"parametersRef\":{\"group\":\"\",\"kind\":\"ConfigMap\",\"name\":\"$SIMULATOR_GATEWAY_PARAMS\"}}}}" 2>/dev/null || true

    rm -rf "$CERT_DIR"

    echo "Deploying llm-katan simulator to namespace ${SIMULATOR_NS}..."
    oc apply -n "$SIMULATOR_NS" -f /e2e/manifests/simulator.yaml
    echo "Waiting for simulator to be ready..."
    oc rollout status deployment/llm-katan-simulator -n "$SIMULATOR_NS" --timeout=180s
    SIMULATOR_IP="$(oc get svc llm-katan-simulator -n "$SIMULATOR_NS" -o jsonpath='{.spec.clusterIP}')"
    export E2E_SIMULATOR_ENDPOINT="$SIMULATOR_IP"
    echo "Simulator ready at ${SIMULATOR_IP}:8443 (TLS)"
    SIMULATOR_DEPLOYED=true
fi

cleanup_simulator() {
    if [[ "$SIMULATOR_DEPLOYED" == "true" ]]; then
        echo "Cleaning up llm-katan simulator..."
        oc delete -n "$SIMULATOR_NS" -f /e2e/manifests/simulator.yaml --ignore-not-found --timeout=30s || true
        oc delete secret simulator-tls -n "$SIMULATOR_NS" --ignore-not-found || true
        oc delete configmap "$SIMULATOR_CA_CONFIGMAP" "$SIMULATOR_GATEWAY_PARAMS" \
            -n "$GATEWAY_NAMESPACE" --ignore-not-found || true
    fi
}
trap cleanup_simulator EXIT

# Build test arguments.
TEST_ARGS=(
    -test.v
    -ginkgo.v
    -test.count=1
    -test.timeout=10m
    "-ginkgo.junit-report=$REPORT_PATH"
)

if [[ -n "${E2E_LABEL_FILTER:-}" ]]; then
    TEST_ARGS+=("-ginkgo.label-filter=$E2E_LABEL_FILTER")
    echo "Label filter: $E2E_LABEL_FILTER"
fi

echo "Running E2E tests..."
echo "Report: $REPORT_PATH"
echo ""

# Run the compiled test binary.
# Not using exec so the EXIT trap can clean up the simulator.
/e2e/e2e-tests.test "${TEST_ARGS[@]}"
