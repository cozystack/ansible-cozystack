#!/usr/bin/env bash
# Tests for hack/check-examples-k3s.sh.
#
# Copies the repo tree to a tmpdir and runs the guard against it: the clean
# tree and valid spellings of the flags must pass, and each broken invariant
# must fail with its own FAIL line. Ensures a future refactor of the guard
# does not silently stop detecting a broken split-invocation contract.

set -euo pipefail
# A failed yq edit inside guard_with must fail the case, not test an
# unchanged tree.
shopt -s inherit_errexit

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

tmpdir=$(mktemp -d)
trap 'rm -rf "$tmpdir"' EXIT

rsync --archive --exclude='.git' --exclude='*.bak' "$REPO_ROOT"/ "$tmpdir"/

fail() {
  echo "TEST FAIL: $*" >&2
  exit 1
}

# Positive: clean tree reports no violation.
echo "-- positive: clean tree must exit 0 --"
if ! (cd "$tmpdir" && ./hack/check-examples-k3s.sh) >/dev/null; then
  fail "clean tree unexpectedly reported a contract violation"
fi

inventories=(
  examples/ubuntu/inventory.yml
  examples/rhel/inventory.yml
  examples/suse/inventory.yml
  tests/ci-inventory.yml
)

# Run the guard on the copy after applying a yq expression to each named file,
# then restore the files. Prints the guard's exit status, then its output.
guard_with() {
  local yq_expr="$1" file rc=0 out
  shift
  for file in "$@"; do
    cp "$tmpdir/$file" "$tmpdir/$file.bak"
    yq --inplace "$yq_expr" "$tmpdir/$file"
  done
  out=$(cd "$tmpdir" && ./hack/check-examples-k3s.sh 2>&1) || rc=$?
  for file in "$@"; do
    mv "$tmpdir/$file.bak" "$tmpdir/$file"
  done
  printf '%s\n%s\n' "$rc" "$out"
}

# Negative helper: the guard must exit nonzero and print the expected FAIL
# line, so a case cannot pass on some other violation.
run_negative() {
  local label="$1" expected="$2" yq_expr="$3" result
  shift 3
  echo "-- negative: ${label} (${*}) --"
  result=$(guard_with "$yq_expr" "$@")
  if [ "${result%%$'\n'*}" -eq 0 ]; then
    fail "${label}: guard returned 0 (expected nonzero)"
  fi
  if ! grep --quiet --fixed-strings -- "FAIL $expected" <<<"$result"; then
    fail "${label}: guard did not report: FAIL $expected"
  fi
}

run_positive() {
  local label="$1" yq_expr="$2" result
  shift 2
  echo "-- positive: ${label} (${*}) --"
  result=$(guard_with "$yq_expr" "$@")
  if [ "${result%%$'\n'*}" -ne 0 ]; then
    fail "${label}: guard rejected a valid tree: ${result#*$'\n'}"
  fi
}

# Static group dropped — split invocation would hit the empty-group crash.
run_negative "k3s_cluster group removed" \
  "examples/suse/inventory.yml: k3s_cluster must be declared statically" \
  'del(.k3s_cluster)' examples/suse/inventory.yml

# Inventory-scope variable deleted — a fresh process / imported play cannot
# resolve it.
run_negative "extra_server_args missing from inventory vars" \
  "examples/ubuntu/inventory.yml: missing inventory-scope variable 'cluster.vars.extra_server_args'" \
  'del(.cluster.vars.extra_server_args)' examples/ubuntu/inventory.yml

# Variable present but garbled — structural check passes, the import-boundary
# behavioural check must catch the dropped flags.
run_negative "extra_server_args garbled (flags dropped)" \
  "examples/rhel/inventory.yml: extra_server_args does not resolve '--disable=traefik'" \
  '.cluster.vars.extra_server_args = "nonsense"' examples/rhel/inventory.yml

# CIDR config blanked — behavioural check must catch the dropped CIDRs.
run_negative "server_config_yaml blanked" \
  "examples/ubuntu/inventory.yml: server_config_yaml does not resolve 'cluster-cidr'" \
  '.cluster.vars.server_config_yaml = ""' examples/ubuntu/inventory.yml

# Tuned constant drifted in one inventory while still carrying the required
# flags — the cross-inventory consistency check must catch it even though the
# behavioural check still passes for that file.
run_negative "cozystack_k3s_server_args drifted in one inventory" \
  "tests/ci-inventory.yml: cozystack_k3s_server_args drifted from the other inventories" \
  '.cluster.vars.cozystack_k3s_server_args = "--disable=traefik --disable=servicelb --disable=local-storage --disable=metrics-server --disable=gateway-api-crd --disable-network-policy --disable-kube-proxy --flannel-backend=none --cluster-domain=cozy.local --kubelet-arg=max-pods=999"' \
  tests/ci-inventory.yml

# The same --disable value changed or dropped in all four inventories, so the
# drift check stays quiet and only the resolved-flag check can catch it. k3s
# ignores a --disable value that names no packaged component.
run_negative "gateway-api-crd misspelled in every inventory" \
  "examples/ubuntu/inventory.yml: extra_server_args does not resolve '--disable=gateway-api-crd'" \
  '.cluster.vars.cozystack_k3s_server_args |= sub("--disable=gateway-api-crd", "--disable=gateway-api-crds")' \
  "${inventories[@]}"
run_negative "gateway-api-crd dropped from every inventory" \
  "examples/ubuntu/inventory.yml: extra_server_args does not resolve '--disable=gateway-api-crd'" \
  '.cluster.vars.cozystack_k3s_server_args |= sub(" --disable=gateway-api-crd", "")' \
  "${inventories[@]}"
run_negative "required flag present only in server_config_yaml" \
  "examples/ubuntu/inventory.yml: extra_server_args does not resolve '--disable=gateway-api-crd'" \
  '(.cluster.vars.cozystack_k3s_server_args |= sub(" --disable=gateway-api-crd", "")) | (.cluster.vars.cozystack_k3s_server_config_yaml += "disable: --disable=gateway-api-crd x\n")' \
  "${inventories[@]}"
# The other required flags are whole tokens of extra_server_args too, and the
# CIDR keys are read from server_config_yaml alone.
run_negative "a required flag with a value appended in every inventory" \
  "examples/ubuntu/inventory.yml: extra_server_args does not resolve '--disable-kube-proxy'" \
  '.cluster.vars.cozystack_k3s_server_args |= sub("--disable-kube-proxy", "--disable-kube-proxy=false")' \
  "${inventories[@]}"
run_negative "a required flag present only in server_config_yaml" \
  "examples/ubuntu/inventory.yml: extra_server_args does not resolve '--flannel-backend=none'" \
  '(.cluster.vars.cozystack_k3s_server_args |= sub(" --flannel-backend=none", "")) | (.cluster.vars.cozystack_k3s_server_config_yaml += "x: --flannel-backend=none x\n")' \
  "${inventories[@]}"
run_negative "a CIDR key present only in extra_server_args" \
  "examples/ubuntu/inventory.yml: server_config_yaml does not resolve 'cluster-cidr'" \
  '(.cluster.vars.server_config_yaml = "") | (.cluster.vars.cozystack_k3s_extra_args = "--cluster-cidr=10.42.0.0/16")' \
  examples/ubuntu/inventory.yml
run_positive "--disable values as separate arguments" \
  '.cluster.vars.cozystack_k3s_server_args = "--disable traefik --disable servicelb --disable local-storage --disable metrics-server --disable gateway-api-crd --disable-network-policy --disable-kube-proxy --flannel-backend=none --cluster-domain=cozy.local --kubelet-arg=max-pods=220"' \
  "${inventories[@]}"
run_positive "--disable values as one comma-separated list" \
  '.cluster.vars.cozystack_k3s_server_args = "--disable=traefik,servicelb,local-storage,metrics-server,gateway-api-crd --disable-network-policy --disable-kube-proxy --flannel-backend=none --cluster-domain=cozy.local --kubelet-arg=max-pods=220"' \
  "${inventories[@]}"

# Variable re-introduced into a prepare playbook (set_fact / play-vars
# regression) — must be rejected even while the inventory stays correct.
echo "-- negative: extra_server_args reintroduced in a prepare playbook --"
pp="$tmpdir/examples/ubuntu/prepare-ubuntu.yml"
cp "$pp" "$pp.bak"
printf '\n# regression: extra_server_args reintroduced at play scope\n' >>"$pp"
rc=0
out=$(cd "$tmpdir" && ./hack/check-examples-k3s.sh 2>&1) || rc=$?
mv "$pp.bak" "$pp"
if [ "$rc" -eq 0 ]; then
  fail "reintroduced extra_server_args in a prepare playbook but guard returned 0"
fi
if ! grep --quiet --fixed-strings -- "FAIL examples/ubuntu/prepare-ubuntu.yml: must not reference" <<<"$out"; then
  fail "reintroduced extra_server_args in a prepare playbook: guard did not report it"
fi

echo "OK: all check-examples-k3s tests passed"
