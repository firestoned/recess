# Glossary

Terms used across Recess, each with the project that owns it and a link to where it is defined.
Each project keeps its own glossary or reference for the full detail; notaio's
[Glossary](https://firestoned.github.io/notaio/glossary/) has every knob, lint and threat-model
code.

**AgentSandbox** (mediatore). The request for a sandbox: who it is for, which pool, how long,
which audiences, what to run, under which policy. A CRD, `mediatore.io/v1beta1`; its status holds
the claim record. Created by `POST /v1/claims` or applied declaratively; it creates and owns one
`VirtualMachineClaim`. Phases `Pending`, `Bound`, `Releasing`, `Failed`. notaio's documents also
use "AgentSandbox" as the platform's former name.
[Requesting a sandbox](https://firestoned.github.io/mediatore/guides/requesting-a-sandbox/),
[Claims and reconcilers](https://firestoned.github.io/mediatore/design/claims-and-reconcilers/)

**Attestation** (SPIRE, mediatore, banlieue). How a sandbox VM proves to SPIRE which VM it is:
TPM node attestation against its vTPM's EK certificate, or x509pop with a certificate its host
signed. [Identity and mTLS](https://firestoned.github.io/mediatore/design/identity-and-mtls/)

**Audience** (mediatore, notaio). A downstream service a sandbox may reach and get a credential
for: its endpoints (`host:port`), its rules (method and path), how the credential is obtained
(`sts`, `entra-obo`, `secret`, `delegated`, `none`) and where it is placed (by the proxy, or at
the gateway). A registry the image is pulled from is an audience with `role: registry`.
[Issuers and audiences](https://firestoned.github.io/mediatore/design/issuers-and-audiences/),
[SandboxAudience](https://firestoned.github.io/notaio/concepts/audiences/)

**Broker** (mediatore, banlieue). In mediatore, the broker is `mediatore serve`: the user API,
the sandbox API, the reconcilers and the store. In banlieue, a *broker* is any caller listed
under `brokers` in the claim-subject policy, allowed to create claims for subjects other than
itself; mediatore's ServiceAccount is the one listed.
[Broker API](https://firestoned.github.io/mediatore/design/broker-api/),
[How a claim works](https://firestoned.github.io/banlieue/concepts/virtualmachine-claim-flow/)

**Bundle** (notaio). The signed, complete, effective policy notaio publishes for one
`SandboxPolicy`: a DSSE envelope over RFC 8785 canonical JSON, in the ConfigMap `<policy>-bundle`,
versioned and expiring (15 minutes by default). An *audience bundle* is the same for one
`SandboxAudience`. [The bundle](https://firestoned.github.io/notaio/concepts/bundle/)

**Claim** (banlieue). A `VirtualMachineClaim`: one subject's exclusive, time-boxed hold on one
pool member. Bound once, never rebound; release is deletion; `ttlSeconds` is mandatory and counts
from the bind. [VirtualMachine Claims](https://firestoned.github.io/banlieue/guides/virtualmachine-claims/)

**Claim identity** (mediatore). The SPIFFE ID `spiffe://<td>/banlieue/claim/<uid>`, held by the
egress proxy of a claimed VM as the sandbox user, with an SVID lifetime of at most 15 minutes.
[Identity and mTLS](https://firestoned.github.io/mediatore/design/identity-and-mtls/)

**ClusterStaticEntry** (SPIRE Controller Manager). A SPIRE registration entry declared as a
Kubernetes object. mediatore declares node and claim entries this way and holds no SPIRE admin
identity; admission policy bounds what they may say. mediatore ADR-0006.

**Delegation** (mediatore). A credential of the person's own, handed over with the claim
(`--delegate`) for a `delegated` audience, sealed into a Secret of its own and never held longer
than the claim's TTL. [Requesting a sandbox](https://firestoned.github.io/mediatore/guides/requesting-a-sandbox/)

**EK, EK certificate** (banlieue, SPIRE). A vTPM's endorsement key and its certificate, issued by
the hypervisor's swtpm local CA. banlieue publishes it; SPIRE attests against it; its hash is a
TPM node's node key. banlieue ADR-0045.

**Egress gateway** (mediatore, banlieue). A VM with one interface on the sandbox segment and one
routable, the segment's only way out. It runs an Envoy data plane for claim tunnels, mediatore's
authorizer, a control relay to SPIRE and the broker, and optionally an inject Envoy. A banlieue
`VirtualMachine` running mediatore's gateway image.
[The gateway](https://firestoned.github.io/mediatore/design/gateway/)

**Egress proxy** (mediatore). `mediatore egress-proxy`, run per claim as the sandbox user outside
the jail, on loopback port 3128: the jail's only way out. It swaps the phantom token for a real
credential and tunnels to a gateway.
[The egress proxy](https://firestoned.github.io/mediatore/design/egress-proxy/)

**ExposureCeiling** (notaio). The approved maximum exposure of one policy (audiences, hosts,
tools, longest lease), approved by the `Security` role. Same name and namespace as its policy. A
policy without an approved ceiling, or above it, is not published.
[ExposureCeiling](https://firestoned.github.io/notaio/concepts/ceilings/)

**Guest** (mediatore). `mediatore guest`, root on each pool VM: attests, registers the node,
announces `GuestReady`, waits for a claim, builds the sandbox, supervises the workload, tears it
down. [The guest](https://firestoned.github.io/mediatore/design/guest/)

**GuestReady** (banlieue, mediatore). The signal a guest announces when it has booted from its
installed disk; mediatore's guest announces it only after attesting and registering, so a pool
with `readiness: GuestReady` offers only members a claim can use. banlieue ADR-0043, mediatore
ADR-0019.

**Jail** (mediatore). Where the workload runs: `nsjail` as the outer layer, then `jail-exec`,
which applies Landlock (connect only to the proxy's port) and a seccomp filter before the
workload's command. [The guest](https://firestoned.github.io/mediatore/design/guest/#what-the-jail-is)

**Knob, step** (notaio). One adjustable control from the threat model (`K1.1` to `K8.4`, 34 in
all) and its setting (`R0`, locked, to `R3`).
[Knobs and steps](https://firestoned.github.io/notaio/concepts/knobs/)

**KnobGrant** (notaio). A time-boxed, approved, one-step loosening of one knob for one policy.
[KnobGrant](https://firestoned.github.io/notaio/concepts/grants/)

**Node, node key** (mediatore). An attested pool member, recorded as a `SandboxNode`; its SPIFFE
ID is `spiffe://<td>/banlieue/node/<node key>`, the key being the EK hash (or, for x509pop, a hash
of the agent ID). [Identity and mTLS](https://firestoned.github.io/mediatore/design/identity-and-mtls/)

**Phantom token** (mediatore). `MEDIATORE_TOKEN` in the jail: 256 random bits that mean nothing
anywhere but at this claim's egress proxy, during this claim. mediatore ADR-0025.

**Policy floor, version floor** (notaio, mediatore). The highest bundle version a consumer has
accepted per policy, persisted before it acts, so an older bundle is refused. mediatore keeps it
as a `PolicyFloor` object. notaio ADR-0008.

**PolicyConformant** (mediatore). A condition on an `AgentSandbox` reporting every way the
broker's configuration allows more than the policy's signed bundle, with a code per gap (`P001`
and up). Shadow: it refuses nothing.
[The policy bundle, in shadow](https://firestoned.github.io/mediatore/guides/the-policy-bundle/)

**Pool** (banlieue). A `VirtualMachinePool`: a self-refilling set of warm, already-provisioned
`VirtualMachine`s. It refills as members are claimed, reaps members poisoned mid-install, and
rolls the set when the image is rebuilt.
[VirtualMachine Pools](https://firestoned.github.io/banlieue/guides/virtualmachine-pools/)

**Profile** (notaio). A `SandboxProfile`: a named set of knob steps. Four are built in:
Fortress, Hardened, Standard, Lab. [SandboxProfile](https://firestoned.github.io/notaio/concepts/profiles/)

**Provider** (banlieue). One registered backend: a Cloud Hypervisor host, a vCenter, a libvirt
host, a Proxmox node. It carries the attestation trust anchors for its VMs' vTPMs.
[Provider model](https://firestoned.github.io/banlieue/concepts/providers/)

**Sandbox segment** (banlieue, mediatore). The isolated network the sandbox VMs sit on: no route,
no resolver, no inbound; egress only through the gateways. banlieue ADR-0109.
[Isolated sandbox segment](https://firestoned.github.io/banlieue/guides/isolated-sandbox-segment/)

**Sandbox user** (mediatore). The per-claim Linux user on the VM (`sb-` and twelve hex
characters) that the claim's SPIFFE entry selects and the workload runs as.

**SandboxAudience** (notaio). The signed definition of one audience, a platform audience or a
team's. [SandboxAudience](https://firestoned.github.io/notaio/concepts/audiences/)

**SandboxPolicy** (notaio). Who may claim a sandbox (identity-provider groups), under which
profile, with which audiences, egress, tools and lease. Named on an `AgentSandbox` by
`policyRef`. [SandboxPolicy](https://firestoned.github.io/notaio/concepts/policies/)

**Sealing** (mediatore). Encrypting a secret before it reaches the store, bound to one sandbox's
UID: with an OpenBao transit key that never leaves OpenBao, or a local key file in the homelab
shape. [The store and the sealing](https://firestoned.github.io/mediatore/design/store-and-sealing/)

**Shadow, enforce** (mediatore). The two modes of each policy switch in the broker's
configuration (`policy.egress`, `policy.audiences`, `policy.follow`, `policy.eligibility`,
`policy.traps`). Shadow records and refuses nothing; enforce acts.

**STS** (mediatore). mediatore's own token service: short-lived ES256 tokens for one audience,
with its public keys at `/.well-known/jwks.json`. mediatore ADR-0003.

**Subject** (banlieue, mediatore). Who a sandbox is for: `spec.subject` (issuer and id) on the
claim and the `AgentSandbox`, taken from the validated token. Immutable on the claim once it is
created (banlieue's claim-subject admission policy).

**SVID** (SPIFFE). A SPIFFE Verifiable Identity Document: here, an X.509 certificate carrying a
SPIFFE ID, issued by SPIRE and used for mutual TLS between the broker, the guest, the proxy and
the gateways.

**Theatre** (Theatre). The web page and terminal UI that shows a run, every live agent, or the
cluster, with the viewer's own credentials. [Theatre](projects/theatre.md)

**Tripwire** (mediatore). A decoy (a port, a route, a bait credential) that only a misbehaving
workload would use; using it ends the sandbox. Off by default.
[Tripwires](https://firestoned.github.io/mediatore/guides/tripwires/)

**Trust domain** (SPIFFE). The `<td>` in every SPIFFE ID: one per deployment.

**vTPM** (banlieue). A virtual TPM per VM; its EK anchors the VM's identity, and a disk sealed to
it is why sandbox VMs are booted ahead in a pool.
[vTPM per provider](https://firestoned.github.io/banlieue/security/vtpm-per-provider/)

**Workload** (mediatore). What runs in the jail: an image and its arguments, with a restart
policy (`always`, `on-failure`, `never`).
