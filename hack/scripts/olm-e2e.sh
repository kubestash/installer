#!/bin/bash

# Copyright AppsCode Inc. and Contributors
#
# Licensed under the AppsCode Community License 1.0.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     https://github.com/appscode/licenses/raw/1.0.0/AppsCode-Community-1.0.0.md
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Runs the OLM bundle of this checkout on a kind cluster and takes the sample
# CR through install, upgrade and uninstall with the RBAC the bundle ships.
#
#   kind create cluster --name kubestash-olm
#   KIND_CLUSTER=kubestash-olm OPERATOR_SDK=/path/to/operator-sdk ./hack/scripts/olm-e2e.sh
#
# With BYTEBUILDERS_LICENSE_TOKEN set, a license is put into the CR and the
# KubeStash operator and webhook server must become Available too. The license
# ends up in the CR, the Helm release and the manifest diffs logged by
# helm-operator: do not dump any of those.

set -eou pipefail

KIND_CLUSTER=${KIND_CLUSTER:-kubestash-olm}
OPERATOR_SDK=${OPERATOR_SDK:-operator-sdk}
OPERATOR_NS=kubestash-installer-system
APP_NS=kubestash-e2e
CR=kubestash-sample
REGISTRY=$KIND_CLUSTER-registry
OPERATOR_IMG=localhost/kubestash-installer:e2e

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
WORKDIR=$(mktemp -d)
export KUBECONFIG=$WORKDIR/kubeconfig

# only the JSON and klog lines, without anything that looks like key material.
# client-go reports denied list and watch calls in klog lines.
operator_logs() {
    kubectl logs -n $OPERATOR_NS deployment/kubestash-installer-manager -c manager |
        { grep -E '^([{]|[IWEF][0-9]{4} )' || true; } | sed -E 's#[A-Za-z0-9+/=]{64,}#<redacted>#g'
}

cleanup() {
    rc=$?
    if [ $rc -ne 0 ] && [ -s "$KUBECONFIG" ]; then
        set +e
        kubectl get kubestashs $CR -n $APP_NS -o jsonpath='{.status.conditions}{"\n"}'
        kubectl get csv,installplan -n $OPERATOR_NS
        kubectl get pods -A
        kubectl get events -n $APP_NS --sort-by=.lastTimestamp
        operator_logs | tail -n 100
    fi
    docker rm -f "$REGISTRY" >/dev/null 2>&1
    rm -rf "$WORKDIR"
    exit $rc
}
trap cleanup EXIT

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

condition() {
    kubectl get kubestashs $CR -n $APP_NS -o jsonpath="{.status.conditions[?(@.type=='$1')].$2}"
}

# waits for the Deployed condition to get the given reason, stops on RBAC errors
wait_release() {
    for _ in $(seq 120); do
        [ "$(condition Deployed reason)" != "$1" ] || return 0
        if condition ReleaseFailed message | grep forbidden; then
            break
        fi
        sleep 5
    done
    fail "release did not reach $1"
}

wait_available() {
    kubectl wait -n $APP_NS deployment --for=condition=Available --timeout=5m \
        -l "app.kubernetes.io/instance=$CR,app.kubernetes.io/name=kubestash-operator,component=$1"
}

check_forbidden() {
    # not a pipeline into grep -m: with pipefail a SIGPIPE would hide the match
    found=$(operator_logs | { grep forbidden || true; })
    [ -z "$found" ] || fail "forbidden errors in the operator log: $(head -n5 <<<"$found")"
}

kind get kubeconfig --name "$KIND_CLUSTER" >"$KUBECONFIG"

LICENSE_FILE=$WORKDIR/license.txt
if [ -n "${BYTEBUILDERS_LICENSE_TOKEN:-}" ]; then
    cluster=$(kubectl get ns kube-system -o=jsonpath='{.metadata.uid}')
    # passed on stdin to keep the token out of the process list
    printf 'name=1gtm&email=1gtm@appscode.com&product=stash-enterprise&cluster=%s&tos=true&token=%s' \
        "$cluster" "$BYTEBUILDERS_LICENSE_TOKEN" |
        curl -fsS --max-time 60 --data-binary @- -o "$LICENSE_FILE" https://license-issuer.appscode.com/issue-license
    grep -q 'BEGIN CERTIFICATE' "$LICENSE_FILE" || fail "no license was issued"
    [ -z "${GITHUB_ACTIONS:-}" ] || sed '/^$/d; s/^/::add-mask::/' "$LICENSE_FILE"
else
    echo "BYTEBUILDERS_LICENSE_TOKEN is not set: skipping the check that needs a license (operator and webhook server Available)"
fi

# watches.yaml renders the chart for OpenShift. A schemaless stand-in for the
# SecurityContextConstraints API lets kind store those objects, so the operator
# RBAC for them is exercised. Nothing enforces them.
kubectl apply -f - <<EOF
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: securitycontextconstraints.security.openshift.io
spec:
  group: security.openshift.io
  scope: Cluster
  names:
    kind: SecurityContextConstraints
    plural: securitycontextconstraints
    singular: securitycontextconstraints
  versions:
    - name: v1
      served: true
      storage: true
      schema:
        openAPIV3Schema:
          type: object
          x-kubernetes-preserve-unknown-fields: true
EOF
kubectl wait --for=condition=Established crd/securitycontextconstraints.security.openshift.io --timeout=1m

# the operator image, built from this checkout
helm dependency update charts/kubestash
docker build -t $OPERATOR_IMG .
kind load docker-image $OPERATOR_IMG --name "$KIND_CLUSTER"

# a throwaway registry for the bundle image
docker run -d --name "$REGISTRY" --network kind -p 127.0.0.1::5000 registry:2.8.3 >/dev/null
addr=$(docker inspect -f '{{.NetworkSettings.Networks.kind.IPAddress}}' "$REGISTRY"):5000
push_addr=$(docker port "$REGISTRY" 5000/tcp)
for node in $(kind get nodes --name "$KIND_CLUSTER"); do
    docker exec "$node" mkdir -p "/etc/containerd/certs.d/$addr"
    echo "[host.\"http://$addr\"]" | docker exec -i "$node" cp /dev/stdin "/etc/containerd/certs.d/$addr/hosts.toml"
done

# the checked in bundle, pointed at the image built above
cp -r bundle bundle.Dockerfile "$WORKDIR"
csv=$WORKDIR/bundle/manifests/kubestash-installer.clusterserviceversion.yaml
sed -i "s#image: ghcr.io/kubestash/kubestash-installer:.*#image: $OPERATOR_IMG#" "$csv"
grep -q "image: $OPERATOR_IMG" "$csv" || fail "operator image not found in the CSV"
docker build -q -f "$WORKDIR/bundle.Dockerfile" -t "$push_addr/bundle:e2e" "$WORKDIR"
docker push -q "$push_addr/bundle:e2e"

# OLM also installs cert-manager, a dependency of the bundle
"$OPERATOR_SDK" olm install --version v0.46.0 --timeout 5m
kubectl create namespace $OPERATOR_NS
"$OPERATOR_SDK" run bundle "$addr/bundle:e2e" --use-http -n $OPERATOR_NS --timeout 10m
kubectl wait -n $OPERATOR_NS deployment --all --for=condition=Available --timeout=5m

kubectl create namespace $APP_NS
kubectl create -n $APP_NS --dry-run=client -o json -f config/samples/installer_v1_kubestash.yaml >"$WORKDIR/cr.json"
if [ -s "$LICENSE_FILE" ]; then
    jq --rawfile license "$LICENSE_FILE" '.spec.global.license = $license' "$WORKDIR/cr.json" >"$WORKDIR/licensed.json"
    mv "$WORKDIR/licensed.json" "$WORKDIR/cr.json"
fi
kubectl apply -n $APP_NS --dry-run=server -f "$WORKDIR/cr.json"
kubectl apply -n $APP_NS -f "$WORKDIR/cr.json"

available() {
    [ ! -s "$LICENSE_FILE" ] || {
        wait_available operator
        wait_available webhook-server
    }
}

vault_addon() {
    kubectl get addons.addons.kubestash.com -o name --field-selector metadata.name=vault-addon
}

echo "install"
wait_release InstallSuccessful
available
# the catalog is created by the release
[ -n "$(vault_addon)" ] || fail "vault addon was not installed"
check_forbidden

echo "upgrade: removes the vault addon from the catalog"
kubectl patch kubestashs $CR -n $APP_NS --type=merge \
    -p '{"spec":{"kubestash-catalog":{"vault":{"enabled":false}}}}'
wait_release UpgradeSuccessful
available
check_forbidden
[ -z "$(vault_addon)" ] || fail "vault addon was not removed"

echo "uninstall: runs the pre-delete cleanup hook"
kubectl delete kubestashs $CR -n $APP_NS --timeout=5m
check_forbidden
# Not checked: the chart creates its webhook configurations (and the shared user
# ClusterRoles) as Helm hooks, which an uninstall does not delete.
left=$(kubectl get deployments,services,secrets,clusterroles,clusterrolebindings,securitycontextconstraints,addons.addons.kubestash.com,functions.addons.kubestash.com -A -o name \
    -l app.kubernetes.io/instance=$CR)
[ -z "$left" ] || fail "left after uninstall: $left"

echo "PASS"
