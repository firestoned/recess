# Getting started

## Without a cluster

Theatre's demo shows the whole platform with no cluster, no issuer and no hypervisor:

```sh
theatre web --demo
```

It opens a browser on a scripted run: the login, the request, the sealing of credentials, the
sandbox being built, the output and the exit, all with placeholder values. `--view agentsandbox`
shows the same run as a 3D journey, and `--view admin` every agent in a scripted cluster. See
[Theatre](projects/theatre.md).

## On one host, with one script

[Install on bare metal](install.md) builds the whole platform on one bare-metal host with
Cloud Hypervisor: `install/recess-up.sh` runs the steps below in order, with a lab's values.
No machine to spare: [On AWS or Azure](install-cloud.md) rents one. Start there for a lab;
read on for what each step is and the guide it comes from.

## A real deployment, in order

Recess is assembled from its projects' own install guides. This page says which guide to follow
next and why that order; it does not repeat them. mediatore's
[homelab walkthrough](https://firestoned.github.io/mediatore/guides/homelab-walkthrough/) is the
record of one complete stack built in this order, with every command.

Every name in these guides is a placeholder. Keep your real hostnames, addresses and keys in
files outside any repository.

```mermaid
flowchart LR
    A["1. Management cluster"] --> B["2. SPIRE"]
    A --> C["3. OIDC issuer"]
    A --> O["OpenBao"]
    B --> D["4. banlieue<br/>and its hosts"]
    C --> D
    D --> E["5. mediatore<br/>broker"]
    O --> E
    E --> F["6. Images, pools,<br/>attestation"]
    F --> G["7. Egress gateways"]
    O --> H["8. notaio"]
    G --> I["9. First run"]
    H --> I
```

### 1. The management cluster

A Kubernetes cluster that runs the control plane and nothing else. notaio requires Kubernetes 1.30
or later (its GitOps-only admission is a `ValidatingAdmissionPolicy`) and a network plugin that
enforces NetworkPolicy. banlieue's [Host bootstrap](https://firestoned.github.io/banlieue/guides/host-bootstrap/)
goes from bare metal to a k0s cluster; any conformant cluster will do.

You will also need **OpenBao**, reachable from the cluster over TLS: mediatore seals secrets with
its transit engine in the work shape (a local key file is the homelab shape), and notaio signs
with it.

### 2. SPIRE

The server, the controller manager, the agents and the SPIFFE CSI driver. The broker gets its
SVID through the CSI driver, and the controller manager renders the entries mediatore declares.
Follow mediatore's walkthrough, [step 2](https://firestoned.github.io/mediatore/guides/homelab-walkthrough/#2-spire-from-its-distribution-rendered-once).
For anything beyond a single-operator lab, put the root SPIRE server on its own identity tier:
[Enterprise SPIRE topology](https://firestoned.github.io/mediatore/guides/enterprise-spire-topology/).

### 3. The OIDC issuer

Any issuer mediatore can validate: Dex (over GitHub, in a homelab), Google, Auth0 or Entra ID,
with a public client for mediatore. See mediatore's
[Issuers](https://firestoned.github.io/mediatore/guides/issuers/).

### 4. banlieue and its hypervisor hosts

Install banlieue's CRDs, controller, operator and one provider per backend, and register your
hosts as `Provider`s. Start with the
[Cloud Hypervisor provider](https://firestoned.github.io/banlieue/providers/cloud-hypervisor/)
(the reference backend) and [End-to-end setup](https://firestoned.github.io/banlieue/guides/end-to-end-setup/).

Two banlieue objects are mediatore's concern:

- the ConfigMap `banlieue-claim-subject-policy`: list mediatore's ServiceAccount under `brokers`
  and every issuer your users come from under `issuers`;
- the sandbox network: an isolated segment with no route, egress only through gateways
  ([Isolated sandbox segment](https://firestoned.github.io/banlieue/guides/isolated-sandbox-segment/)).

### 5. mediatore's broker

Apply mediatore's cluster-side objects (its namespace, CRDs, ServiceAccount, RBAC,
`ClusterSPIFFEID` and admission policies), create its Secrets (the STS signing key, the sealing
key or the OpenBao settings), and apply your overlay. Follow
[Deploying](https://firestoned.github.io/mediatore/guides/deploying/), steps 1 to 4.

The broker runs in `mediatore-system`, apart from banlieue's `banlieue-system`: its sealed
Secrets, its `SandboxNode`s and `PolicyFloor`s live there. Theatre looks there by default
(`--broker-namespace`).

### 6. The VM images, the pool and attestation

Build or pull mediatore's sandbox VM image, describe it to banlieue as a `VMImage` and `VMClass`,
and create a `VirtualMachinePool` with `readiness: GuestReady`. Give the SPIRE server the
hypervisors' swtpm local CAs as its EK trust bundle (or the host CAs, for x509pop guests) so pool
members can attest. Follow [Deploying, step 6](https://firestoned.github.io/mediatore/guides/deploying/#6-let-the-vms-attest)
and [The VM images](https://firestoned.github.io/mediatore/guides/vm-images/).

### 7. The egress gateways

Gateway VMs are ordinary banlieue `VirtualMachine`s on mediatore's gateway image, with one
interface on the sandbox segment and one routable. Each needs SPIRE entries per Linux user.
Follow [Deploying, step 7](https://firestoned.github.io/mediatore/guides/deploying/#7-the-egress-gateways)
and [Locking down a sandbox VM's network](https://firestoned.github.io/mediatore/guides/sandbox-network-lockdown/).

### 8. notaio

Set up the OpenBao signer, install notaio, point your GitOps reconciler at a policy repository,
and give the broker notaio's public key in `policy.trusted_keys`. Write a `SandboxPolicy` and have
Security approve its `ExposureCeiling`.

- notaio: [Set up the OpenBao signer](https://firestoned.github.io/notaio/guides/openbao-signer/),
  [Install notaio](https://firestoned.github.io/notaio/guides/install/),
  [Write a policy](https://firestoned.github.io/notaio/guides/write-a-policy/),
  [Approve an exposure ceiling](https://firestoned.github.io/notaio/guides/approve-a-ceiling/)
- mediatore: [The policy bundle, in shadow](https://firestoned.github.io/mediatore/guides/the-policy-bundle/)

The broker starts in shadow: it verifies bundles and reports gaps, and refuses nothing on their
account until you switch a part to `enforce`.

<!-- TODO: notaio can be installed at any point after OpenBao and the cluster; this page places it
after the gateways only because a sandbox can run without a policy. Confirm the order Erick
prefers. -->

### 9. The first run

```sh
mediatore login --issuer https://issuer.example.com
mediatore sandbox create --mediatore https://mediatore.example.com --pool pool-a \
  --audience api.example.com --image registry.example.com/sandbox:latest --logs
mediatore sandbox get --mediatore https://mediatore.example.com <name>
mediatore sandbox logs -f --mediatore https://mediatore.example.com <name>
```

Then watch the same run in Theatre, pointed at the same issuer and broker:

```sh
MEDIATORE_ISSUER=https://issuer.example.com MEDIATORE_URL=https://mediatore.example.com \
  theatre web --view agentsandbox --namespace sandboxes
```

[The request flow](request-flow.md) explains what you are looking at, step by step.

<!-- TODO: the exact flags of `mediatore sandbox create` (`--image` versus a workload argument,
`--logs`) are taken from mediatore's walkthrough and Theatre's README; check them against
`mediatore sandbox create --help` at the current release. -->
