#!/usr/bin/env bash
# Render tests for the validators chart: helm template + yq assertions, no cluster needed.
# Usage: charts/validators/tests/render-test.sh   (needs helm and mikefarah yq v4)
set -euo pipefail

CHART="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

cat > "$TMP/base.yaml" <<'EOF'
type: lighthouse
suggestedFeeRecipient: "0x872C7af18F0de7A805C787bc149f3aD6f60499B3"
beaconChainRpcEndpoints: ["http://bn:5052"]
EOF

fails=0
check() { # check <description> <file> <yq expression that must print "true">
  if [ "$(yq "$3" "$2")" = "true" ]; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi
}
sts() { helm template v "$CHART" -f "$TMP/base.yaml" "$@" | yq 'select(.kind == "StatefulSet")'; }
init='.spec.template.spec.initContainers[]'

# Default: init containers run as root, prepare chowns /data (unchanged behaviour).
sts > "$TMP/default.yaml"
check "default: get-configs runAsUser 0" "$TMP/default.yaml" \
  "$init | select(.name == \"get-configs\") | .securityContext | ((.runAsUser == 0) and ((keys | length) == 1))"
check "default: prepare runAsUser 0" "$TMP/default.yaml" \
  "$init | select(.name == \"prepare\") | .securityContext | ((.runAsUser == 0) and ((keys | length) == 1))"
check "default: prepare chowns /data" "$TMP/default.yaml" \
  "$init | select(.name == \"prepare\") | .command[2] | test(\"chown -R 1001:1001 /data\")"
check "default: no /tmp volume" "$TMP/default.yaml" \
  "[.spec.template.spec.volumes[] | select(.name == \"get-configs-tmp\")] | length == 0"

# Opt-in: strict non-root securityContext on both, no chown, /tmp emptyDir for get-configs.
sts --set initContainersNonRoot.enabled=true > "$TMP/nonroot.yaml"
for c in get-configs prepare; do
  sc="$init | select(.name == \"$c\") | .securityContext"
  check "nonroot: $c runAsNonRoot uid/gid 1001" "$TMP/nonroot.yaml" \
    "$sc | ((.runAsNonRoot == true) and (.runAsUser == 1001) and (.runAsGroup == 1001))"
  check "nonroot: $c no privilege escalation, read-only rootfs" "$TMP/nonroot.yaml" \
    "$sc | ((.allowPrivilegeEscalation == false) and (.readOnlyRootFilesystem == true))"
  check "nonroot: $c drops ALL capabilities, seccomp RuntimeDefault" "$TMP/nonroot.yaml" \
    "$sc | ((.capabilities.drop | ((length == 1) and (.[0] == \"ALL\"))) and (.seccompProfile.type == \"RuntimeDefault\"))"
done
check "nonroot: prepare does not chown" "$TMP/nonroot.yaml" \
  "$init | select(.name == \"prepare\") | .command[2] | test(\"chown\") | not"
check "nonroot: prepare still lays out lighthouse files" "$TMP/nonroot.yaml" \
  "$init | select(.name == \"prepare\") | .command[2] | test(\"cp /data/validator_definitions.yml /data/lighthouse/validators/\")"
check "nonroot: get-configs mounts /tmp" "$TMP/nonroot.yaml" \
  "$init | select(.name == \"get-configs\") | .volumeMounts | any_c(.name == \"get-configs-tmp\" and .mountPath == \"/tmp\")"
check "nonroot: /tmp is an in-memory emptyDir" "$TMP/nonroot.yaml" \
  ".spec.template.spec.volumes[] | select(.name == \"get-configs-tmp\") | .emptyDir.medium == \"Memory\""

# Opt-in with a uid that differs from the validator's must fail the render.
if helm template v "$CHART" -f "$TMP/base.yaml" --set initContainersNonRoot.enabled=true \
  --set initContainersNonRoot.securityContext.runAsUser=2000 > /dev/null 2>&1; then
  echo "FAIL nonroot: mismatched runAsUser renders"; fails=$((fails + 1))
else
  echo "ok   nonroot: mismatched runAsUser fails the render"
fi

# builderDefinitions (Lighthouse, Gloas): off by default.
check "default: no builder-definitions ConfigMap" "$TMP/default.yaml" \
  "[.spec.template.spec.volumes[] | select(.name == \"builder-definitions\")] | length == 0"
check "default: prepare does not copy builder_definitions.yml" "$TMP/default.yaml" \
  "$init | select(.name == \"prepare\") | .command[2] | test(\"builder_definitions\") | not"
check "default: no builder-definitions checksum annotation" "$TMP/default.yaml" \
  "(.spec.template.metadata.annotations // {}) | has(\"checksum/builder-definitions\") | not"

cat > "$TMP/bd.yaml" <<'EOF'
builderDefinitions:
  builders:
    - enabled: true
      url: "https://builder.example.com"
      max_execution_payment: 1000000000
      auth_data: "0x8b5602ce59fb113eec6a6d917909b45e10560e69a4caa384d9006ab4fa1616c4883f89b4c731fcc932fac1b3b8bf82d6"
EOF
helm template v "$CHART" -f "$TMP/base.yaml" -f "$TMP/bd.yaml" --set podAnnotations.foo=bar > "$TMP/bd-all.yaml"
yq 'select(.kind == "StatefulSet")' "$TMP/bd-all.yaml" > "$TMP/bd.sts.yaml"
yq 'select(.kind == "ConfigMap" and .metadata.name == "v-validators-builder-definitions") | .data["builder_definitions.yml"]' "$TMP/bd-all.yaml" > "$TMP/bd.file"
check "builderDefinitions: the file equals the value" "$TMP/bd.file" \
  "(. | sort_keys(..) | to_json(0)) == \"$(yq -o json -I0 '.builderDefinitions | sort_keys(..)' "$TMP/bd.yaml" | sed 's/"/\\"/g')\""
if grep -q '"auth_data": "0x8b56' "$TMP/bd.file"; then echo "ok   builderDefinitions: auth_data stays a quoted string"; else echo "FAIL builderDefinitions: auth_data stays a quoted string"; fails=$((fails + 1)); fi
check "builderDefinitions: prepare copies the file (root)" "$TMP/bd.sts.yaml" \
  "$init | select(.name == \"prepare\") | .command[2] | test(\"cp /builder-definitions/builder_definitions.yml /data/lighthouse/validators/builder_definitions.yml;\")"
check "builderDefinitions: prepare mounts it read-only" "$TMP/bd.sts.yaml" \
  "$init | select(.name == \"prepare\") | .volumeMounts | any_c(.name == \"builder-definitions\" and .mountPath == \"/builder-definitions\" and .readOnly == true)"
check "builderDefinitions: volume from the ConfigMap" "$TMP/bd.sts.yaml" \
  ".spec.template.spec.volumes[] | select(.name == \"builder-definitions\") | .configMap.name == \"v-validators-builder-definitions\""
check "builderDefinitions: checksum annotation next to podAnnotations" "$TMP/bd.sts.yaml" \
  ".spec.template.metadata.annotations | ((.foo == \"bar\") and (.\"checksum/builder-definitions\" | length == 64))"
sts -f "$TMP/bd.yaml" --set initContainersNonRoot.enabled=true > "$TMP/bd-nonroot.yaml"
check "builderDefinitions: prepare copies the file (nonroot)" "$TMP/bd-nonroot.yaml" \
  "$init | select(.name == \"prepare\") | .command[2] | test(\"\\ncp /builder-definitions/builder_definitions.yml /data/lighthouse/validators/builder_definitions.yml\\n\")"
a=$(yq '.spec.template.metadata.annotations."checksum/builder-definitions"' "$TMP/bd.sts.yaml")
b=$(sts -f "$TMP/bd.yaml" --set builderDefinitions.min_bid=5 | yq '.spec.template.metadata.annotations."checksum/builder-definitions"')
if [ "$a" != "$b" ]; then echo "ok   builderDefinitions: a change changes the checksum"; else echo "FAIL builderDefinitions: a change changes the checksum"; fails=$((fails + 1)); fi
expect_fail() { # expect_fail <description> <text the error must contain> <helm template args...>
  local d=$1 want=$2 out; shift 2
  if out=$(helm template v "$CHART" -f "$TMP/base.yaml" "$@" 2>&1); then
    echo "FAIL $d: renders"; fails=$((fails + 1))
  elif grep -q "$want" <<< "$out"; then
    echo "ok   $d"
  else
    echo "FAIL $d: wrong error: $(head -1 <<< "$out")"; fails=$((fails + 1))
  fi
}
printf 'builderDefinitions:\n  builders:\n    - enabled: true\n      url: "https://b.example.com"\n' > "$TMP/bd-bad.yaml"
expect_fail "builderDefinitions: another client type fails the render" "for Lighthouse only" -f "$TMP/bd.yaml" --set type=teku
expect_fail "builderDefinitions: a builder without max_execution_payment fails the render" \
  "needs enabled, url and max_execution_payment" -f "$TMP/bd-bad.yaml"

# syncKeys.enabled=false (BCE-14633): no sync-keys init container; the VC starts with an empty key list and
# staking-agent loads its keys through the Keymanager API.
for mode in root nonroot; do
  extra=(); [ "$mode" = nonroot ] && extra=(--set initContainersNonRoot.enabled=true)
  sts --set syncKeys.enabled=false --set keyManagerApi.enabled=true "${extra[@]}" > "$TMP/nosync-$mode.yaml"
  check "syncKeys off ($mode): no get-configs" "$TMP/nosync-$mode.yaml" \
    "[$init | select(.name == \"get-configs\")] | length == 0"
  check "syncKeys off ($mode): prepare writes an empty validator_definitions.yml" "$TMP/nosync-$mode.yaml" \
    "$init | select(.name == \"prepare\") | .command[2] | test(\"echo '\\[\\]' > /data/lighthouse/validators/validator_definitions.yml\")"
  check "syncKeys off ($mode): prepare does not copy a key list" "$TMP/nosync-$mode.yaml" \
    "$init | select(.name == \"prepare\") | .command[2] | test(\"cp /data/validator_definitions.yml\") | not"
done
check "syncKeys on (default): get-configs present" "$TMP/default.yaml" \
  "[$init | select(.name == \"get-configs\")] | length == 1"
expect_fail "syncKeys off needs the keymanager API" "needs keyManagerApi.enabled" --set syncKeys.enabled=false
expect_fail "syncKeys off is Lighthouse only for now" "Lighthouse only" \
  --set syncKeys.enabled=false --set keyManagerApi.enabled=true --set type=teku
expect_fail "syncKeys off without web3signer TLS" "web3signerTls" \
  --set syncKeys.enabled=false --set keyManagerApi.enabled=true --set web3signerTls.enabled=true

[ "$fails" -eq 0 ] && echo "all render tests passed" || { echo "$fails render test(s) failed"; exit 1; }
