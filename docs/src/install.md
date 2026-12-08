# Install on bare metal

One bare-metal host, one script, the whole platform: banlieue on Cloud Hypervisor, SPIRE,
OpenBao, Dex, mediatore with its egress gateways, and notaio. At the end you sign in, ask for a
sandbox, and watch an agent's command run in a VM of its own.

```sh
git clone https://github.com/firestoned/recess && cd recess
install/recess-up.sh
```

This is a **lab**: one host, one Kubernetes node, a private CA, a local user for sign-in. It is
built from each project's own install guide, with the lab's values filled in, so it is also the
shortest path through those guides. [From lab to production](#from-lab-to-production) lists
what to change before anyone else's work runs on it.

!!! warning "Read the known gaps first"
    Every stage renders and is checked without a host (`make install-check`), and every value
    comes from the projects' release manifests and guides. A complete run on a fresh host
    has not been recorded yet. [Known gaps](#known-gaps) lists the assumptions a first run will
    test; each stage stops with a message at the first thing that does not hold.

## What you get

```mermaid
flowchart TB
    subgraph host["The host (bare metal, Debian 13)"]
        direction TB
        prov["banlieue provider<br/>(systemd, user banlieue)"]
        subgraph virbr["virbr0: libvirt NAT, 192.168.122.0/24"]
            node["k0s node VM<br/>(controller + worker)"]
            lb["MetalLB addresses<br/>.240 Traefik · .241 broker · .242 SPIRE · .243 registry"]
        end
        subgraph up["br-up: the gateways' uplink, 10.241.0.0/24"]
            gw["gateway VM(s)<br/>.11, .12, .13"]
        end
        subgraph sbx["br-sbx: the sandbox segment, 10.240.0.0/24, no route"]
            pool["sandbox VMs (pool-a)<br/>.10 to .99"]
            gwleg["gateways' second leg<br/>.2, .3, .4"]
        end
    end
    pool -- "only to" --> gwleg
    gw -- "NAT through the host" --> lb
    prov -- "creates" --> pool
    prov -- "creates" --> gw
```

In the cluster:

| Namespace | What runs there | From |
| --- | --- | --- |
| `banlieue-system` | controller, operator, imagebuilder, this host's `Provider`, the gateway VMs, the pool and its sandboxes (`AgentSandbox`es too) | banlieue's release |
| `mediatore-system` | the broker | mediatore's release |
| `notaio-system` | the policy controller | notaio's release |
| `spire-server`, `spire-system` | SPIRE server, controller manager, agents, CSI driver | the hardened SPIRE chart, rendered |
| `openbao` | OpenBao on PostgreSQL, unsealing itself | notaio's lab OpenBao |
| `dex` | the issuer | the Dex chart |
| `sandboxes` | the policy bundles (notaio's `SandboxPolicy` and `ExposureCeiling`) | this script |
| `traefik`, `metallb-system`, `cert-manager`, `local-path-storage`, `registry` | the lab's plumbing | upstream manifests and charts |

On the host: the Cloud Hypervisor VMM and firmware, swtpm and its EK CA, the banlieue
provider's unit, the two segment bridges and banlieue's host rules for them.

## What you need

- **A bare-metal x86_64 host** with hardware virtualisation and nested virtualisation on (the
  image builds run inside the k0s VM). banlieue refuses a host that is itself a VM unless told
  it is a lab (`ALLOW_VIRTUALIZED_HOST=true`). No machine of your own: [On AWS or
  Azure](install-cloud.md) rents one, with a script for each.
- **Debian 13** (tested by banlieue) or Ubuntu 24.04 (the script adds banlieue's AppArmor rule
  for swtpm).
- **48 GiB of memory** at least, 64 GiB to be comfortable: the k0s node takes 24 GiB, each
  sandbox 4 GiB, each gateway 2 GiB. **250 GB of disk** under one of `/srv`, `/data`, `/home`,
  `/opt` or `/var/lib`.
- **A user with passwordless sudo.** Not root: banlieue's cluster bootstrap refuses it.
- **Internet access** from the host, for the releases (GitHub), the images (ghcr.io, quay.io,
  Docker Hub) and the charts.

You need **no account** anywhere: no DNS name, no public certificate, no cloud. The lab's names
end in `.internal`, which is reserved for private use, and a CA the script makes signs them.

Allow **one to two hours** for a first run, most of it the two VM image builds.

## Quick start

```sh
git clone https://github.com/firestoned/recess && cd recess
install/recess-up.sh            # runs every stage; re-run it after any stop
install/recess-up.sh plan       # what is done, what is left
```

The first run stops once, after the `host` stage, to ask you to log out and back in: libvirt
just added you to its group. Run it again and it carries on from `ch-host`.

The script keeps everything it makes in `~/.local/share/recess` (mode 0700): the kubeconfig,
the lab CA and its key, the passwords, OpenBao's root token and recovery key. Keep that
directory private; it is the keys to the lab.

## Settings

Every setting has a default that works on a host with nothing else on it. To change one, copy
[`install/recess.env.example`](https://github.com/firestoned/recess/blob/main/install/recess.env.example)
to `~/.config/recess/recess.env` and uncomment it. The ones you are most likely to touch:

| Setting | Default | Why change it |
| --- | --- | --- |
| `BANLIEUE_VERSION`, `MEDIATORE_VERSION`, `NOTAIO_VERSION` | the releases the guide was written against | to try a newer release |
| `LAB_DOMAIN` | `recess.internal` | the suffix of `dex.` and `mediatore.` |
| `VIRBR_PREFIX`, `LB_*` | `192.168.122` and `.240` to `.243` | libvirt's default network is already used differently on this host |
| `SBX_PREFIX`, `UP_PREFIX` | `10.240.0`, `10.241.0` | either range is already routed on your network |
| `GATEWAYS` | `1` | up to 3 |
| `POOL_WARM`, `POOL_MAX` | `2`, `4` | memory |
| `GITHUB_CLIENT_ID`, `GITHUB_CLIENT_SECRET`, `REQUIRED_GROUP` | unset | sign in with GitHub, and admit only one team |

## The stages

`install/recess-up.sh` runs these in order. Each one is idempotent: it checks before it acts,
so running it again repairs what is missing and leaves the rest. Run one alone with
`install/recess-up.sh <stage>`, or from one onward with `--from <stage>`.

| Stage | What it does | The guide it follows |
| --- | --- | --- |
| `preflight` | Checks the host: bare metal, KVM, nested virtualisation, cgroup v2, memory, sudo | banlieue: [Cloud Hypervisor](https://firestoned.github.io/banlieue/providers/cloud-hypervisor/) |
| `tools` | Packages, Helm, the `banlieue` and `mediatore` binaries, the three sources at their tags | each project's release |
| `host` | libvirt and its NAT network; the sandbox segment's bridges and host rules | banlieue: [Host bootstrap](https://firestoned.github.io/banlieue/guides/host-bootstrap/), [the sandbox segment](https://firestoned.github.io/banlieue/providers/cloud-hypervisor-sandbox-segment/) |
| `ch-host` | This host as a Cloud Hypervisor host; the lab CA | banlieue: [Cloud Hypervisor](https://firestoned.github.io/banlieue/providers/cloud-hypervisor/) |
| `cluster` | One k0s node, in a Cloud Hypervisor VM on this host | banlieue: [End-to-end setup](https://firestoned.github.io/banlieue/guides/end-to-end-setup/) |
| `addons` | local-path, kairos-operator, cert-manager, MetalLB, Traefik, the lab registry | banlieue: [kairos-operator](https://firestoned.github.io/banlieue/guides/kairos-operator-setup/) |
| `openbao` | OpenBao, and the keys of all three projects in it | notaio: [the OpenBao signer](https://firestoned.github.io/notaio/guides/openbao-signer/); mediatore: [the store](https://firestoned.github.io/mediatore/guides/the-store/) |
| `spire` | SPIRE, with vTPM attestation and OpenBao as its upstream | mediatore: [homelab walkthrough](https://firestoned.github.io/mediatore/guides/homelab-walkthrough/), steps 2 and 8 |
| `banlieue` | banlieue in the cluster, its imagebuilder, this host's `Provider` | banlieue: [End-to-end setup](https://firestoned.github.io/banlieue/guides/end-to-end-setup/) |
| `notaio` | notaio, the GitOps-only admission, a first policy | notaio: [Install](https://firestoned.github.io/notaio/guides/install/) |
| `mediatore` | Dex and the broker | mediatore: [Deploying](https://firestoned.github.io/mediatore/guides/deploying/), steps 1 to 4 |
| `images` | mediatore's guest and gateway images, built for this host | mediatore: [The VM images](https://firestoned.github.io/mediatore/guides/vm-images/) |
| `gateways` | the egress gateways and their SPIRE entries | mediatore: [Deploying](https://firestoned.github.io/mediatore/guides/deploying/), step 7 |
| `pool` | `pool-a`, warm sandboxes on the segment | banlieue: [pools](https://firestoned.github.io/banlieue/guides/virtualmachine-pools/) |
| `summary` | What was built, and the commands for a first run | |

### preflight and tools

`preflight` refuses a host that cannot work rather than failing an hour in: a VM (unless
`ALLOW_VIRTUALIZED_HOST=true`), no
`/dev/kvm`, nested virtualisation off, cgroup v1, less than 46 GiB, or sudo that asks for a
password. It makes `~/.ssh/id_ed25519` if there is none, for the k0s node.

`tools` installs what the stages call, Helm at a pinned version, `banlieue` and `mediatore` from
their releases into `/usr/local/bin` (the provider runs as user `banlieue`, so its binary must
be readable outside your home), and clones banlieue, mediatore and notaio at their release tags
into the state directory. The stages read scripts, kustomize components and examples from those
clones, so there is one copy of each.

### host

libvirt comes from banlieue's `bootstrap-libvirt-host.sh base libvirt pools tools`. Its NAT
network, `virbr0`, gives the k0s node its address; the script ends libvirt's DHCP range at `.199`
so that MetalLB can hand out `.240` to `.250` on the same network.

The **sandbox segment** is two bridges with no physical port, kept up by dummy ports and
persisted with systemd-networkd (which touches no other link):

- `br-sbx` has no address. Sandboxes have one interface on it, and banlieue sets
  `isolated on` on their taps, so a sandbox reaches the gateways and nothing else, not even
  another sandbox.
- `br-up` carries the host's address `10.241.0.1`, the gateways' next hop. The host masquerades
  that range only.

banlieue's **host rules** (the `BANLIEUE_SBX_*` chains: nothing on `br-sbx` reaches the host or
leaves the bridge) are read from banlieue's own page at the release tag and installed as
`banlieue-sandbox-segment.service`, ordered before the provider so no sandbox starts without them.

On a **cloud host** (AWS or Azure, read from the DMI), `recess-cloud-guard.service` also keeps
every VM behind the host's NAT (the k0s node, the gateways) off the cloud's host-local services:
the metadata service and the rest of `169.254.0.0/16`, and on Azure the WireServer's TCP ports.
See [On AWS or Azure](install-cloud.md#what-changes-on-a-cloud-host).

Check: `bridge -d link show master br-sbx` once sandboxes run shows `isolated on` for each
sandbox's tap and not for the gateways'.

### ch-host

```sh
sudo banlieue host cloud-hypervisor install --provider-name <host> \
  --storage-class standard=<roomiest>/banlieue/ch \
  --network-class sandbox=br-sbx --network-class sandbox-gw=br-sbx \
  --network-class uplink=br-up --isolate-ports sandbox \
  --registry-repository 192.168.122.243/banlieue/disks
```

This installs the Cloud Hypervisor VMM and firmware at banlieue's pinned versions, swtpm and its
**EK CA** in `/var/lib/banlieue/swtpm-localca/`, and the provider's unit (enabled later, once it
has a credential). The two classes on `br-sbx` differ by isolation: `sandbox` ports are
isolated, the gateways' `sandbox-gw` ports are not.

The script never passes `--force`: it would rotate the EK CA that every vTPM chains to. On a
host that is already a Cloud Hypervisor host it leaves the install as it is.

This stage also makes the **lab CA** and one certificate for `*.recess.internal` and the
Traefik and registry addresses, adds the CA to the host's trust store (the provider pulls disks
from the lab registry with it), and adds `dex.` and `mediatore.` to `/etc/hosts`.

### cluster

banlieue's `bootstrap-k0s-cluster.sh all` with `VM_COUNT=1 NODE_ROLES=controller+worker` and
`NESTED_VIRT=all` (with no pure worker, banlieue's default would leave the node without
`/dev/kvm` for the imagebuilder's pre-lay boot): one
Kairos VM under Cloud Hypervisor (a `k0s-vm-*` systemd unit; 8 vCPUs, 24 GiB, 150 GB), k0s with
kube-router on it, and the kubeconfig in the state directory. This VM is not a banlieue
`VirtualMachine`; it is the cluster banlieue runs in.

Check: `KUBECONFIG=~/.local/share/recess/kubeconfig kubectl get nodes`.

### addons

- **local-path** (the default StorageClass) and **kairos-operator**, from banlieue's
  `bootstrap-kairos-operator.sh`: banlieue-imagebuilder needs both.
- **cert-manager**: notaio's OpenBao issues its own certificates with it.
- **MetalLB**, layer 2 on `virbr0`, `.240` to `.250`. Every address is fixed by the settings, so
  the gateways' configuration can name them before anything is running.
- **Traefik** on `.240`, the lab certificate as its default: it serves Dex and the broker's
  user API by name.
- **A registry** on `.243` (TLS from the lab CA, one user). banlieue-imagebuilder pushes the
  Cloud Hypervisor disks it builds there, and the provider pulls them from there by digest. It
  has its own address, not a name, so the push Job and the host reach it without DNS.

### openbao

notaio's lab OpenBao (`dev/openbao/setup.sh`): OpenBao 2.7 on PostgreSQL, TLS from a
cert-manager CA, a static seal so it unseals itself after a restart, the audit device on, and
notaio's two transit keys (`notaio`, Ed25519, and `notaio-mldsa`, ML-DSA-65) with a Kubernetes
auth role for notaio. The root token and recovery key go to `secrets/openbao/init.json`.

Then the lab adds, with the commands from each project's guide:

- for **mediatore**: transit key `mediatore` (derived, AES-256-GCM96), policy
  `mediatore-transit`, and a role for `mediatore-system/mediatore`. The broker seals people's
  tokens with it, instead of a key file.
- for **SPIRE**: a PKI mount `spire` with a ten-year EC P-384 root, policy `spire-upstream` and a
  role for `spire-server/spire-server`. SPIRE's CA becomes an intermediate of that root, so the
  trust bundle baked into the VM images stays valid for years and not for the CA's 24 hours.

It also reads notaio's two public keys for the broker's `policy.trusted_keys`.

### spire

The hardened SPIRE chart, rendered once into manifests (no Helm release in the cluster), at the
versions mediatore's Makefile pins, with mediatore's values for k0s (`kubeletPath:
/var/lib/k0s/kubelet`) and one server replica. On top:

- mediatore's **`spire-tpm`** component, with this host's swtpm EK CA in `spire-tpm-ek-cas`:
  VMs attest with their vTPM;
- mediatore's **`spire-upstream`** component: OpenBao signs SPIRE's CA;
- the server on a LoadBalancer address (`.242:8081`), which the gateways' agents dial.

The `tpm` and `vault` blocks of `server.conf` are taken from the components' own fragments, so
paths and checksums are mediatore's. Check:
`kubectl -n spire-server exec spire-server-0 -c spire-server -- spire-server agent list`.

### banlieue

The release's `crds.yaml`, `install.yaml` and `admission-policies.yaml`, then:

- `banlieue-claim-subject-policy`: the broker (`system:serviceaccount:mediatore-system:mediatore`)
  may claim VMs for people signed in at the lab's issuer;
- `banlieue bootstrap imagebuilder`, pointed at the lab registry, its CA and a push credential;
- this host's **`Provider`**: storage class `standard`, network classes `sandbox`, `sandbox-gw`
  and `uplink`, the `vtpm` feature, and the EK CA inline, copied from the host (banlieue never
  takes it from status);
- a credential for the provider (`banlieue bootstrap cloud-hypervisor-host`, a bound
  ServiceAccount token it renews at half its life) in `/etc/banlieue/credentials/`, and the
  provider's unit started.

Check: `kubectl -n banlieue-system get provider` shows it `Ready`.

### notaio

The release's two manifests, the `openbao-ca` ConfigMap, the `notaio-bundles` Role in
`sandboxes`, and the GitOps-only admission policy. That policy lets only the GitOps reconciler
write policies; the lab has no GitOps yet, so the script adds **you** (as `kubectl auth whoami`
names you) to its list. Take yourself off once Flux or Argo CD writes your policies.

A first `SandboxPolicy` and its `ExposureCeiling`, `lab-agent`, give notaio something to sign:
check `kubectl -n sandboxes get configmap lab-agent-bundle`.

### mediatore

**Dex** first: the chart, one local user (`lab@recess.internal`, its password in
`secrets/dex-password`), and the public client `mediatore` with the CLI's loopback redirects. With
`GITHUB_CLIENT_ID` and `GITHUB_CLIENT_SECRET` set, GitHub is offered too.

Then **the broker**: the release manifest with an overlay the script writes into
`generated/mediatore/` (read it: it is the homelab overlay with the lab's values):

- one replica; the STS signing key from a Secret;
- sealing through OpenBao's transit key; people's tokens never sit in the cluster in clear;
- the issuer, with the lab CA; `allow_any_authenticated` unless `REQUIRED_GROUP` is set;
- the gateways' addresses, so all egress goes through them;
- notaio's keys in `policy.trusted_keys`, every part **in shadow**: bundles are read and
  compared, nothing is refused on their account;
- `logs.enabled`, so `mediatore sandbox logs` works;
- its user API behind Traefik at `https://mediatore.recess.internal`, its sandbox listener on
  `.241`, and a NetworkPolicy that admits exactly those.

Check: `curl --cacert ~/.local/share/recess/secrets/lab-ca.crt https://mediatore.recess.internal/healthz`.

### images

mediatore's two images, **guest** and **gateway**, are built in the cluster by
banlieue-imagebuilder from the release's `VMImage`s, with Cloud Hypervisor as the target, then
pushed to the lab registry and imported onto this host. Each image is three cloud-config layers:
mediatore's base, banlieue's EK certificate report, and a deployment layer the script writes into
`generated/images/` with the lab's values: the SPIRE trust bundle, the SPIRE server (through a
gateway for the guest, direct for the gateway), the broker's addresses, and an admin user whose
password is in `secrets/vm-admin-password`.

This is the long stage: each build is a Kairos image build in a VM inside the k0s VM.
Check: `kubectl get vmimage`.

### gateways

`GATEWAYS` gateway VMs, each with one interface on `br-up` (a static address, the host as next
hop) and one on `br-sbx`. Once a gateway's vTPM exists, its EK certificate is on
`status.tpmEndorsementCertificates`; the script hashes it and creates the gateway's three SPIRE
entries (`envoy`, `mediatore-gateway`, `envoy-inject`), parented on that vTPM. A recreated
gateway has a new vTPM: run the stage again.

Check: the gateway appears in `spire-server agent list` as `spiffe://<trust domain>/spire/agent/tpm/<hash>`.

### pool

`pool-a` in `banlieue-system`: `POOL_WARM` warm VMs (up to `POOL_MAX`) of the guest image, addresses
from `10.240.0.10` to `.99`, ready only when the guest says so (`readiness: GuestReady`) and its
vTPM has reported. A claim takes one, and it is never handed out twice.

## Signing in from your laptop

The lab's names resolve on the host only, and the CLI signs in with a browser redirect to
`localhost:8000`. One SSH connection gives your browser both:

```sh
ssh -D 1080 -L 8000:localhost:8000 <you>@<host>
```

Point your browser's SOCKS proxy at `localhost:1080` with **remote DNS** on (Firefox: "Proxy DNS
when using SOCKS v5"). Then, in that SSH session:

```sh
export MEDIATORE_CA_FILE=~/.local/share/recess/secrets/lab-ca.crt
mediatore login --issuer https://dex.recess.internal --no-browser
```

Open the printed URL in that browser, accept the lab CA once (or import it), and sign in as
`lab@recess.internal`. The redirect to `localhost:8000` comes back through the tunnel to the CLI.

## The first run

```sh
mediatore sandbox create --mediatore https://mediatore.recess.internal --pool pool-a \
  --image docker.io/library/busybox:latest --arg echo --arg hello --logs
mediatore sandbox logs -f --mediatore https://mediatore.recess.internal <name>
```

The image is pulled inside the sandbox, through its egress proxy and a gateway. Each new claim
delegates your refresh token, so log in again before the next one.

Watch it in [Theatre](projects/theatre.md), with your own credentials:

```sh
MEDIATORE_ISSUER=https://dex.recess.internal MEDIATORE_URL=https://mediatore.recess.internal \
  theatre web --view agentsandbox --namespace banlieue-system
```

[The request flow](request-flow.md) explains each step you see.

## Starting over

There is no single undo, because banlieue has no uninstall for a host. In order:

```sh
export KUBECONFIG=~/.local/share/recess/kubeconfig
kubectl -n banlieue-system delete virtualmachinepool pool-a
kubectl -n banlieue-system delete virtualmachine -l mediatore.io/role=gateway
# wait for the provider to remove the VMs, then the cluster:
CH_FIRMWARE=$(sudo find /opt/banlieue/firmware -name CLOUDHV.fd | tail -n1) VM_COUNT=1 \
  NODE_ROLES=controller+worker VM_PREFIX=recess \
  ~/.local/share/recess/src/banlieue-v0.7.3/scripts/bootstrap-k0s-cluster.sh destroy
sudo systemctl disable --now banlieue-provider-cloud-hypervisor banlieue-sandbox-segment
rm -rf ~/.local/share/recess
```

The Cloud Hypervisor install, the bridges and libvirt stay; a new run reuses them.

## From lab to production

The lab takes the shortest path in each project. Before the platform holds anyone else's work:

| The lab | In production |
| --- | --- |
| one k0s node in a VM on the hypervisor | a dedicated management cluster, three controllers (banlieue's [Host bootstrap](https://firestoned.github.io/banlieue/guides/host-bootstrap/)) |
| a private CA, names in `/etc/hosts` | your PKI and DNS; real certificates for the issuer and the broker |
| Dex with a local user, anyone signed in admitted | your identity provider, and `required_group` ([Issuers](https://firestoned.github.io/mediatore/guides/issuers/)) |
| one OpenBao on PostgreSQL in the cluster, a static seal | OpenBao run as its own service, an HA seal ([the OpenBao signer](https://firestoned.github.io/notaio/guides/openbao-signer/)) |
| SPIRE with one server, sqlite, in the same cluster | the root SPIRE server on its own tier ([Enterprise SPIRE topology](https://firestoned.github.io/mediatore/guides/enterprise-spire-topology/)) |
| one gateway, one host | three gateways across hosts, a sandbox range carved from your fleet's allocation |
| you may write policies with kubectl | GitOps alone, ceilings approved by Security |
| bundles in shadow | `enforce`, part by part, once shadow reports no gaps ([the policy bundle](https://firestoned.github.io/mediatore/guides/the-policy-bundle/)) |

## Known gaps

These are the assumptions a first complete run tests. If one does not hold, the stage stops, the
state directory keeps what was done, and the fix goes in the script:

- **The gateway's interface names.** Cloud Hypervisor's guest names for the two NICs are not
  fixed by the class. A boot stage on the gateway finds its virtio NICs in PCI order, takes the
  first as the uplink (the class lists it first) and names the second in its env. If the order
  differs, the gateway has no uplink: check with `ip -br addr` on its console.
- **The SPIRE bundle endpoint** is not served: both images carry the trust bundle as a file, and
  OpenBao's ten-year root keeps it valid. The gateway's `SPIRE_BUNDLE_*` settings point at the
  SPIRE server's address and go unused.
- **The broker's NetworkPolicy** admits the gateways by the host's address on `virbr0`, which is
  what their traffic carries after the host's NAT.
- **On Azure**, the host is a VM, so the k0s node runs nested and an image build that boots
  under KVM runs a level deeper again. It works in principle and is slow; it is the part of a
  cloud run most likely to time out. See [On AWS or Azure](install-cloud.md#azure).
- **notaio's newest release** may have no assets for a while after it is tagged; the `notaio`
  stage says so and stops. Set `NOTAIO_VERSION` to the release before.
