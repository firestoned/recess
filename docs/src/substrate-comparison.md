# Agent Substrate and Recess: a source-level security comparison

Dec 9, 2026 · @wintermute

## Executive summary

Agent Substrate and Recess solve the same problem with opposite trade-offs. Substrate optimises for density and resume speed inside Kubernetes. Recess optimises for a hard isolation unit, attested identity and delegated user authority outside Kubernetes.

Substrate's "SPIFFE X.509 per actor" is a certificate in SPIFFE format issued by a CA built into its own API server. There is no SPIRE, no Workload API and no hardware root. The attesting parties are the kubelet, the Kubernetes API server and Substrate's scheduling database.

Six findings matter most for a regulated deployment.

1. **Substrate's CA keys are software keys in Kubernetes Secrets.** The actor identity root is a self-signed ECDSA P-256 certificate valid 365 days, with no intermediate, no HSM or KMS signer and a hardcoded trust domain. Recess roots SPIRE in an OpenBao PKI key that cannot be exported, with a 24-hour intermediate.
2. **Substrate attests placement, Recess attests a machine.** Substrate proves that the control plane scheduled actor X onto worker Y. Recess proves possession of a vTPM endorsement key that a named hypervisor signed. Neither measures software state.
3. **Substrate keeps keys further from the workload.** The actor's private key lives in a proxy outside the sandbox. In Recess the claim's key lives inside the VM, in a process that shares a uid with the workload. This is Substrate's strongest point and Recess's accepted risk R-16.
4. **Recess binds a sandbox to a person, Substrate does not.** A Substrate actor is named by atespace and name. On-behalf-of delegation is listed as being designed. Recess issues 15-minute, single-audience tokens derived from the requester's own login.
5. **The isolation unit differs by a kernel.** Substrate packs many sandboxes into one root worker Pod on a shared node kernel. Recess gives each identity its own VM, with a jail inside it as a second layer.
6. **Maturity cuts both ways.** Substrate declares 1.0, has 19 maintainers at two companies and published scale targets. Recess has one maintainer, a far more detailed threat model, and several paths not yet proven on real hosts.

The recommendation for a tier 1 bank: treat Substrate as a strong density and lifecycle engine whose identity plane needs replacing before it carries regulated credentials. Treat Recess as the stronger identity and governance design that still has to prove scale and close the key-placement gap.

## Scope and method

Every claim in this paper comes from reading source and project documents at the commits below. Nothing was deployed or run.

| Repository | Commit | Committed | Role |
| --- | --- | --- | --- |
| [agent-substrate/substrate](https://github.com/agent-substrate/substrate) | `b5bb6d3` | 2026-12-09 | Agent Substrate |
| [firestoned/banlieue](https://github.com/firestoned/banlieue) | `cdd26f5` | 2026-12-08 | Recess: VM API, pools, claims, host providers |
| [firestoned/mediatore](https://github.com/firestoned/mediatore) | `629182c` | 2026-12-08 | Recess: identity broker, in-guest agent, egress gateway |
| [firestoned/notaio](https://github.com/firestoned/notaio) | `9780d97` | 2026-12-08 | Recess: signed sandbox policy |

Three limits apply.

- **Depth is uneven.** Substrate's identity path was traced function by function. Its sandbox runtimes, snapshot code and Envoy configuration were read at the level of documentation and manifests. For Recess, the threat models, architecture records and selected source files were read, not every crate.
- **Each project's own status claims are taken as stated.** Where a project says a path is implemented but not proven live, this paper repeats that. It does not independently confirm test results.
- **Performance numbers are the projects' own.** No benchmark was reproduced.

## The two architectures in brief

Substrate runs sandboxes inside Kubernetes Pods and keeps its own state store beside the cluster. Recess uses Kubernetes only to orchestrate virtual machines that run outside any cluster.

### Agent Substrate

An *actor* is a stateful sandbox, grouped into an *atespace*. Actors are mostly suspended. A request resumes one from a snapshot onto a warm worker Pod, and it is checkpointed again when idle.

| Component | Where it runs | What it does |
| --- | --- | --- |
| `ate-api-server` | Control plane Pod | Actor lifecycle, scheduling, OpenFGA authorization, and signing of actor certificates and JWTs |
| PostgreSQL | Bundled or managed | The actor and worker state store; Kubernetes is not the store for actors |
| `podcertcontroller` | Its own namespace | A signer for Kubernetes `PodCertificateRequest`, giving every component Pod an mTLS certificate |
| `atelet` | DaemonSet, one per node | Supervises sandboxes, moves snapshots, brokers credentials for actors on its node |
| `ateworker` and `atunnel` | Worker Pod, many actors each | Runs gVisor or Kata on Cloud Hypervisor sandboxes; `atunnel` carries each actor's traffic |
| `atenet-router` | Envoy Pod | Authenticated ingress; triggers resume |
| `atenet-egress` | Envoy Pod, shared by all actors | Egress policy, TLS interception, credential injection |
| `ate-idp-server` | Pod | OIDC discovery and JWKS for actor JWTs |

### Recess

Recess is three projects with one boundary each. A person asks for a sandbox, receives one whole VM from a warm pool, and that VM is destroyed when the claim ends.

| Component | Where it runs | What it does |
| --- | --- | --- |
| banlieue controller and operator | Management cluster | One `VirtualMachine` API over Cloud Hypervisor, vSphere, libvirt and Proxmox; `VirtualMachinePool` and single-use `VirtualMachineClaim` |
| banlieue host provider | On each KVM host, as a systemd service | Starts each guest as its own systemd unit under its own uid; holds no hypervisor credential and no Secret |
| mediatore broker | Management cluster | Validates the login, creates the claim, declares the SPIFFE entry, mints delegated tokens, cuts off on release |
| SPIRE server | Management or identity cluster | Issues SVIDs; its CA is an intermediate under OpenBao PKI |
| mediatore guest agent | Root in each sandbox VM | Registers the node, creates the per-subject user, builds the jail and the nftables ruleset |
| Egress proxy | In each VM, as the sandbox user, outside the jail | Holds the claim's SVID and tokens; the jailed workload reaches it over loopback |
| Egress gateway | Dedicated VMs on the sandbox segment | Envoy with its own SVID; authorises each tunnel on the caller's claim identity; can place credentials |
| notaio | Management cluster | Compiles `SandboxPolicy` into a signed, versioned, expiring bundle that the broker, guest and gateway verify |
| OpenBao | Outside the sandbox path | PKI root for SPIRE, transit keys for sealing and for notaio's signatures |

banlieue states the design rule in one line: Kubernetes orchestrates VMs, and never runs agent code as Pods.
