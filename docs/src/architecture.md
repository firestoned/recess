# Architecture

The components of Recess, where each one runs, and where one project's responsibility ends and
the next one's begins. For the order in which they act on one request, see
[The request flow](request-flow.md).

## Where things run

Recess spans four places. Untrusted code runs only in the last two, and neither of those has a
route to a Kubernetes API server.

| Place | What runs there | Whose |
| --- | --- | --- |
| **A person's machine** | the `mediatore` CLI (`login`, `sandbox create`, `sandbox logs`), its session file; Theatre | mediatore, Theatre |
| **The management cluster** | the banlieue controller and operator, and its provider controllers (vSphere, libvirt, Proxmox VE); the mediatore broker; the notaio controller; SPIRE (server, controller manager, agents, CSI driver); the OIDC issuer (Dex in a homelab); the GitOps reconciler | banlieue, mediatore, notaio, and the platform |
| **Hypervisor hosts** | the hypervisor (Cloud Hypervisor, libvirt/KVM, vCenter, Proxmox VE); for Cloud Hypervisor, banlieue's provider itself, as a systemd service on the host | banlieue |
| **The sandbox segment** | pool VMs (the sandbox VMs), and the egress gateway VMs that are the segment's only way out | banlieue creates both; mediatore's images run on them |

OpenBao sits beside the cluster: mediatore uses its transit engine to seal secrets, notaio to
sign bundles, and SPIRE may use its PKI engine as an upstream authority.

The management cluster is a trusted control plane. notaio's install guide says never to install
it in a general-purpose cluster that runs other workloads.

## The components

### banlieue: the VMs

banlieue makes a VM a declarative Kubernetes object and schedules it onto whatever hypervisor you
run. The main controller never speaks to a provider: both watch the Kubernetes API server, which
is the only bus between them. The controller resolves a `VirtualMachine` to a backend-specific
infrastructure CR (`CloudHypervisorMachine`, `LibvirtMachine`, `VSphereMachine`,
`ProxmoxMachine`), the provider turns that into a real VM, and the controller mirrors the status
back.

For Recess two of its kinds matter most:

- a **`VirtualMachinePool`** keeps a warm set of already-booted VMs, refills as members leave,
  and rolls the set when the image is rebuilt. Sandbox VMs need to be booted ahead: a disk sealed
  to a per-VM vTPM is produced on the VM's own first boot, which costs tens of seconds to minutes;
- a **`VirtualMachineClaim`** hands one member to one subject, once. There is no unbind and no
  return to the pool: release is deletion, and deleting a claim blocks until the backend VM is
  gone. `ttlSeconds` is mandatory.

The claim is the top of banlieue's API (banlieue ADR-0097). It records *who* a sandbox is for
(`spec.subject`) and publishes the bound member's vTPM endorsement-key certificate; it never
carries or validates a credential.

### mediatore: identity, tokens and the way out

mediatore is one static binary whose roles are subcommands (mediatore ADR-0014):

| Role | Runs | Does |
| --- | --- | --- |
| `serve` (the broker) | the management cluster, in its own namespace | the user API (bearer token, port 8080 in the reference deployment) and the sandbox API (SPIFFE mutual TLS, port 8443); the `AgentSandbox` reconciler and the claim watcher; the store; token minting |
| `guest` | each pool VM, as root | attests, registers the node, waits for a claim, builds the sandbox, supervises the workload, tears it down |
| `egress-proxy` | each claimed VM, as the sandbox user, outside the jail | the jail's only way out: swaps the phantom token for a real credential and tunnels through a gateway |
| `jail-exec` | inside the jail, before the workload | applies Landlock and a seccomp filter to itself, then runs the workload |
| `gateway` | each gateway VM | the authorizer Envoy asks about every tunnel and placed credential |
| `login`, `sandbox`, `session`, `logout` | a person's machine | the CLI |

Its own kinds are `AgentSandbox` (the request, `mediatore.io/v1beta1`), `SandboxNode` (an
attested pool member) and `PolicyFloor` (the highest notaio bundle version seen per policy). Its
store is the Kubernetes API: the claim record lives on the `AgentSandbox`'s status, and sealed
secrets live in Secrets in the broker's namespace (mediatore ADR-0034).

The egress gateways are banlieue `VirtualMachine`s running mediatore's gateway image. Each has
two network interfaces, one on the sandbox segment and one routable, with nothing routed between
them. On each run an Envoy data plane (claim tunnels), the authorizer, a control relay (the only
path from the segment to SPIRE and the broker) and, where an audience asks for it, an inject
Envoy that places a credential on a request.

### notaio: policy, signed

notaio's controller watches five kinds in `sandbox.firestoned.io/v1alpha2`: `SandboxProfile`,
`SandboxPolicy`, `KnobGrant`, `ExposureCeiling` and `SandboxAudience`. For each Ready policy it
lints, applies grants, compiles, checks the result against the policy's `ExposureCeiling`, and
signs it with a key held in OpenBao transit. The result is a DSSE envelope in a ConfigMap
`<policy>-bundle` beside the policy. It writes status and bundles, and nothing else; only the
GitOps reconciler may create or change the five kinds (an admission policy enforces it).

notaio does not run sandboxes, mint tokens or filter traffic. It decides and signs, and leaves
enforcement to the components on each path.

### Identity: SPIRE

Every mediatore component proves who it is with a SPIFFE identity in the deployment's trust
domain:

| Identity | SPIFFE ID | Held by |
| --- | --- | --- |
| the broker | `spiffe://<td>/mediatore` | the broker pod, over the SPIFFE CSI driver |
| a node | `spiffe://<td>/banlieue/node/<node key>` | the guest agent on a pool VM, as root |
| a claim | `spiffe://<td>/banlieue/claim/<uid>` | the egress proxy of a claimed VM, as the sandbox user |
| a gateway | `spiffe://<td>/gateway` (the authorizer: `.../gateway/authorizer`) | the gateway VM's processes |

The node key is the hash of the VM's vTPM endorsement key, or, for a guest without a vTPM, a
hash of an agent ID anchored in a certificate the VM's host signed. mediatore holds no SPIRE
admin identity: it declares node and claim entries as `ClusterStaticEntry` resources, the SPIRE
Controller Manager renders them, and an admission policy bounds what they may say.

### Theatre: the window

Theatre is a web page (and a terminal UI) that drives mediatore's client for one run and watches
the Kubernetes API for everything else. It holds no access of its own. See
[Theatre](projects/theatre.md).

## The boundaries between projects

Each project stops at a line, on purpose. The contracts that cross those lines are Kubernetes
objects and one signed file.

```mermaid
flowchart LR
    subgraph N["notaio"]
        pol[SandboxPolicy<br/>ExposureCeiling]
        b[("&lt;policy&gt;-bundle<br/>ConfigMap")]
    end
    subgraph M["mediatore"]
        as[AgentSandbox]
        rec[reconciler<br/>and watcher]
        cse[ClusterStaticEntry]
    end
    subgraph B["banlieue"]
        claim[VirtualMachineClaim]
        pool[VirtualMachinePool]
        vm[VirtualMachine]
    end
    pol --> b
    b -. "read and verified" .-> rec
    as --> rec
    rec -- "creates, owns" --> claim
    claim -- "binds a member of" --> pool
    pool -- "owns until claimed" --> vm
    rec -- "declares" --> cse
```

| Boundary | What crosses it | What does not |
| --- | --- | --- |
| mediatore to banlieue | a `VirtualMachineClaim` that mediatore creates and owns, with `spec.subject` from the validated token; banlieue's claim-subject admission policy admits it because mediatore's ServiceAccount is listed as a broker. Back: the bound VM, its addresses and its EK certificate | no credential, ever. banlieue never sees a token and never reaches into the guest |
| notaio to mediatore | the signed bundle, read from its ConfigMap and verified under keys from the broker's own configuration | no policy object: mediatore never reads `SandboxPolicy` itself, and notaio never sees a sandbox |
| mediatore to SPIRE | `ClusterStaticEntry` resources for nodes and claims | no admin identity |
| the cluster to the sandbox VM | nothing inbound. The guest dials out, through a gateway's relay, over SPIFFE mutual TLS | no route from the segment to any Kubernetes API server |
| Theatre to everything | reads, made with the reader's own kubeconfig or ID token | no grant of its own, and no Secret data in the agent views |

Why the lines are where they are:

- **banlieue knows nothing about agents.** `AgentSandbox` was first proposed in banlieue
  (banlieue ADR-0055) and moved out: the claim is the top of banlieue's API, and anything
  agent-shaped lives in mediatore (banlieue ADR-0097, mediatore ADR-0008).
- **mediatore is a separate project** (mediatore ADR-0002), the most trusted runtime component,
  kept small.
- **notaio sits apart from both** (notaio ADR-0001). banlieue holds the hypervisor credentials,
  and the threat model says whoever holds the keys to the VMs must not also sign the policy.
  Adding a signing key and a policy client to mediatore would only widen it.

## Read more in each project

- banlieue: [Architecture](https://firestoned.github.io/banlieue/concepts/architecture/),
  [The claim flow, end to end](https://firestoned.github.io/banlieue/concepts/virtualmachine-claim-flow/),
  [Security boundary](https://firestoned.github.io/banlieue/security/sandbox-boundary/)
- mediatore: [Design overview](https://firestoned.github.io/mediatore/design/),
  [System architecture](https://firestoned.github.io/mediatore/architecture/diagrams/system/),
  [Identity and mTLS](https://firestoned.github.io/mediatore/design/identity-and-mtls/),
  [The gateway](https://firestoned.github.io/mediatore/design/gateway/)
- notaio: [Architecture](https://firestoned.github.io/notaio/architecture/),
  [Concepts](https://firestoned.github.io/notaio/concepts/)
