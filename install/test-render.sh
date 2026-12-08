#!/usr/bin/env bash
# Copyright (c) 2026 Erick Bourgeois, Recess
# SPDX-License-Identifier: Apache-2.0
#
# Render everything recess-up.sh would apply, without a cluster or a host to change: the
# stages run against stubs for kubectl, sudo, bao and banlieue, and every manifest they would
# apply is parsed as YAML and kept for reading. Downloads the pinned releases, charts and
# sources, so it needs the network. Needs bash 4+, python3 with PyYAML, kubectl, jq, openssl.
#
# usage: install/test-render.sh [out dir]
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
OUT=${1:-$(mktemp -d)}
export RECESS_ENV=/dev/null RECESS_STATE=$OUT/state PROVIDER_NAME=lab-host GATEWAYS=2
# shellcheck source=install/recess-up.sh
. "$here/recess-up.sh"
mkdir -p "$GEN" "$BIN" "$SRC" "$SECRETS" "$OUT/applied"
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

# --- stubs ---------------------------------------------------------------------------------
# Whatever would be applied: parsed, and kept as applied/NN.yaml.
kapply() {
  local f; f=$(mktemp --suffix=.yaml -p "$OUT/applied")
  if [[ "${1:--}" == - ]]; then cat > "$f"; else
    case "$1" in http*) curl -fsSL -o "$f" "$1" ;; *) cp "$1" "$f" ;; esac
  fi
  python3 -c 'import sys, yaml; list(yaml.safe_load_all(open(sys.argv[1])))' "$f" || fail "not YAML: $f"
}
k() {
  case "$*" in
    "version -o json") echo '{"serverVersion":{"gitVersion":"v1.35.5+k0s"}}' ;;
    kustomize*) kubectl "$@" ;;
    "auth whoami"*) echo admin ;;
    *"-o json"*) echo '{}' ;;
    *"--dry-run=client -o yaml"*) printf 'apiVersion: v1\nkind: Placeholder\nmetadata: { name: stub }\n' ;;
    *"bundle show"*) cat "$GEN/fake-ca.pem" ;;
    *) : ;;
  esac
}
sudo() { :; }
bao() { :; }
banlieue() { :; }
await() { :; }
htpasswd() { echo "user:\$2y\$10\$stubstubstubstubstubstuOstubstubstubstubstubstubstubstu"; }
done_mark() { :; }
id() { echo "user libvirt"; }

# --- inputs a real run would have made by now -----------------------------------------------
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 -subj /CN=fake \
  -keyout "$GEN/fake-ca.key" -out "$GEN/fake-ca.pem" 2>/dev/null
cp "$GEN/fake-ca.pem" "$GEN/ek-ca.pem"; cp "$GEN/fake-ca.pem" "$GEN/openbao-ca.pem"
cp "$GEN/fake-ca.pem" "$GEN/spire-bundle.pem"
printf 'notaio:v1 AAAA\nnotaio-mldsa:v1 BBBB\n' > "$GEN/notaio-keys.txt"
if ! command -v helm >/dev/null; then
  curl -fsSL "https://get.helm.sh/helm-$HELM_VERSION-linux-amd64.tar.gz" | tar -xz -C "$GEN" linux-amd64/helm
  install -m 0755 "$GEN/linux-amd64/helm" "$BIN/helm"
fi
lab_pki

# --- the stages that render ---------------------------------------------------------------
bl=$(checkout banlieue "v$BANLIEUE_VERSION")
checkout mediatore "v$MEDIATORE_VERSION" >/dev/null
checkout notaio "v$NOTAIO_VERSION" >/dev/null

say "host rules, read from banlieue's documentation"
segment_rules "$bl"
grep -q 'BANLIEUE_SBX_NAT' "$GEN/banlieue-sandbox-segment" || fail "host rules incomplete"
bash -n "$GEN/banlieue-sandbox-segment" || fail "host rules do not parse"

say "Traefik"
traefik_render
grep -q 'name: tlsstores.traefik.io' "$GEN/traefik-crds.yaml" || fail "Traefik's CRDs"
python3 - "$GEN/traefik.yaml" <<'PY' || fail "Traefik render"
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
dep = next(d for d in docs if d["kind"] == "Deployment")
args = dep["spec"]["template"]["spec"]["containers"][0]["args"]
assert "--entryPoints.web.http.redirections.entryPoint.to=:443" in args, args
store = next(d for d in docs if d["kind"] == "TLSStore")
assert store["spec"]["defaultCertificate"]["secretName"] == "lab-tls"
svc = next(d for d in docs if d["kind"] == "Service")
assert svc["metadata"]["annotations"]["metallb.io/loadBalancerIPs"] == "192.168.122.240"
print("    traefik: http to https, the lab certificate by default, the LB address")
PY

say "SPIRE"
stage_spire
python3 - "$GEN/spire/rendered.yaml" <<'PY' || fail "SPIRE server.conf"
import json, sys, yaml
cm = next(d for d in yaml.safe_load_all(open(sys.argv[1]))
          if d and d.get("kind") == "ConfigMap" and d["metadata"]["name"] == "spire-server")
conf = json.loads(cm["data"]["server.conf"])
na = {k for p in conf["plugins"]["NodeAttestor"] for k in p}
assert {"k8s_psat", "tpm"} <= na, na
assert "vault" in conf["plugins"]["UpstreamAuthority"][0]
sts = next(d for d in yaml.safe_load_all(open(sys.argv[1])) if d and d.get("kind") == "StatefulSet")
vols = {v["name"] for v in sts["spec"]["template"]["spec"]["volumes"]}
assert {"upstream-ca", "upstream-token"} <= vols, vols
svc = next(d for d in yaml.safe_load_all(open(sys.argv[1]))
           if d and d.get("kind") == "Service" and d["metadata"]["name"] == "spire-server")
assert svc["spec"]["type"] == "LoadBalancer" and [p["port"] for p in svc["spec"]["ports"]] == [8081], svc["spec"]
print("    server.conf: NodeAttestor", sorted(na), "+ UpstreamAuthority vault; volumes ok")
PY

say "banlieue: the Provider"
stage_banlieue
grep -q 'BEGIN CERTIFICATE' "$GEN/provider.yaml" || fail "the Provider has no EK CA"

say "mediatore and Dex"
stage_mediatore
python3 - "$GEN/mediatore/rendered.yaml" <<'PY' || fail "mediatore render"
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
dep = next(d for d in docs if d["kind"] == "Deployment")
spec = dep["spec"]["template"]["spec"]
assert spec["hostAliases"][0]["hostnames"] == ["dex.recess.internal"], spec.get("hostAliases")
assert dep["spec"]["replicas"] == 1
cfg = next(d for d in docs if d["kind"] == "ConfigMap" and d["metadata"]["name"] == "mediatore-config")
conf = yaml.safe_load(cfg["data"]["mediatore.yaml"])
assert conf["gateways"] == ["10.240.0.2:8443", "10.240.0.3:8443"], conf["gateways"]
assert conf["issuers"][0]["allow_any_authenticated"] is True
assert conf["sandboxes"]["namespace"] == "banlieue-system", conf["sandboxes"]
assert conf["policy"]["sources"] == {"banlieue-system": {"namespaces": ["sandboxes"]}}, conf["policy"]
assert len(conf["policy"]["trusted_keys"]) == 2
ir = next(d for d in docs if d["kind"] == "IngressRoute")
assert "mediatore.recess.internal" in ir["spec"]["routes"][0]["match"]
svc = next(d for d in docs if d["kind"] == "Service" and d["metadata"]["name"] == "mediatore-sandbox")
assert svc["metadata"]["annotations"]["metallb.io/loadBalancerIPs"] == "192.168.122.241"
print("    broker: 1 replica, hostAliases, 2 gateways, 2 trusted keys, IngressRoute, LB address")
PY
grep -q 'staticPasswords' "$GEN/dex/values.yaml" || fail "Dex has no local user"

say "images, classes, gateways, pool"
stage_images
for r in guest gateway; do
  python3 -c 'import sys, yaml; d = yaml.safe_load(open(sys.argv[1])); assert d["stages"]["initramfs"]' \
    "$GEN/images/$r-deployment.yaml" || fail "$r deployment layer"
  grep -q 'providerClass: cloud-hypervisor' "$GEN/images/$r-vmimage.yaml" || fail "$r VMImage not for cloud-hypervisor"
done
gateway_vm gateway-01 10.240.0.2 10.241.0.11 | kapply
gateway_entries gateway-01 "$(printf '%064d' 1)" | kapply
stage_pool
python3 - "$OUT/applied" <<'PY' || fail "gateway user-data"
import glob, sys, yaml
seen = False
for f in sorted(glob.glob(sys.argv[1] + "/*.yaml")):
    for d in yaml.safe_load_all(open(f)):
        if d and d.get("kind") == "ConfigMap" and d["metadata"]["name"] == "gateway-01-vm-env":
            ud = yaml.safe_load(d["data"]["user-data"])
            files = {f["path"]: f["content"] for st in ud["stages"]["initramfs"] for f in st["files"]}
            script = files["/usr/local/libexec/recess-gateway-nics"]
            assert "${IP}/${PREFIX}" in script and "$(for n in" in script, script
            for unit in ("mediatore-gateway-nft", "mediatore-gateway-network"):
                assert "Requires=recess-gateway-nics.service" in files[f"/etc/systemd/system/{unit}.service.d/10-recess-nics.conf"]
            assert "Before=mediatore-gateway-nft.service" in files["/etc/systemd/system/recess-gateway-nics.service"]
            import subprocess
            subprocess.run(["sh", "-n"], input=script.replace("${", "X{"), text=True, check=True)
            print("    gateway user-data: NICs named by a unit mediatore's table and network require; placeholders kept")
            seen = True
assert seen, "no gateway-01-vm-env ConfigMap was applied"
PY

say "the cloud guard, on Azure"
sudo() { if [[ "$*" == "tee /usr/local/sbin/recess-cloud-guard" ]]; then cat > "$OUT/recess-cloud-guard"; fi; }
cloud() { echo azure; }
cloud_guard
sudo() { :; }
sh -n "$OUT/recess-cloud-guard" || fail "the cloud guard does not parse"
mkdir -p "$OUT/stub"
# A fake iptables: -C finds nothing, -I is recorded word by word.
# shellcheck disable=SC2016 # the fake's own $3 and $*
printf '#!/bin/sh\n[ "$3" = -C ] && exit 1\necho "$*" >> "%s"\n' "$OUT/iptables.log" > "$OUT/stub/iptables"
chmod +x "$OUT/stub/iptables"
PATH=$OUT/stub:$PATH sh "$OUT/recess-cloud-guard"
python3 - "$OUT/iptables.log" <<'PY2' || fail "cloud guard rules"
import sys
rules = [l.split() for l in open(sys.argv[1])]
assert len(rules) == 4, rules
assert all(r[:4] == ["-t", "raw", "-I", "PREROUTING"] and r[-2:] == ["-j", "DROP"] for r in rules), rules
assert sum("169.254.0.0/16" in r for r in rules) == 2 and sum("32526" in " ".join(r) for r in rules) == 2
print("    4 raw PREROUTING drops: link-local from virbr0 and br-up, the WireServer's TCP ports")
PY2

say "all rendered into $OUT (applied/ holds every manifest a run would apply)"
