# mediatore

*Identity, tokens and the way out.* Documentation: <https://firestoned.github.io/mediatore/> ·
Source: <https://github.com/firestoned/mediatore>

mediatore (Italian for *broker*, *go-between*) takes a person's login at the front and an
attested VM at the back, and makes sure the two are bound to each other before anything inside the
VM can act on that person's behalf.

## Its role in Recess

banlieue hands out a VM through a claim and stops there: a claim records who a sandbox is for and
carries no credential. mediatore finishes the story.

- **Front door.** Accepts a token from an issuer it trusts (Entra ID; Google, Auth0 or a
  Dex-bridged GitHub login), validates it, and creates an `AgentSandbox` with the subject taken
  from the token. Its reconciler creates the banlieue `VirtualMachineClaim`.
- **Binding.** When the claim binds to a pool member that has attested its vTPM to SPIRE,
  mediatore registers a SPIFFE identity for that claim, scoped to that VM and to a per-claim Linux
  user.
- **Delegation.** The egress proxy beside the jail presents the claim's SVID and asks for a
  credential for one audience; the jail only ever holds a phantom. The credential is short-lived
  and audience-scoped: minted by mediatore's STS or via Entra On-Behalf-Of, or an operator-held
  key, or the person's own delegated session, placed on the request by the proxy or by a gateway.
- **Cut-off.** When the claim expires or is deleted, mediatore removes the SPIFFE entry and the
  tokens stop.
- **Policy, verified.** It reads notaio's signed bundles, verifies them under its own configured
  keys, keeps a version floor, and compares or enforces them behind per-feature switches.

It also builds everything that runs on the VMs: the sandbox VM image, the guest agent, the egress
proxy, the jail, and the egress gateway image.

## Its parts

One binary, its roles as subcommands (mediatore ADR-0014):

| Role | Runs where |
| --- | --- |
| `serve`: the broker (user API, sandbox API, reconcilers, store) | the management cluster |
| `guest` | each pool VM, as root |
| `egress-proxy` | each claimed VM, as the sandbox user, outside the jail |
| `jail-exec` | inside the jail, before the workload |
| `gateway`: the authorizer | each egress gateway VM |
| `login`, `logout`, `sandbox`, `session` | a person's machine |

## Its main objects

| Object | Kind | Meaning |
| --- | --- | --- |
| `AgentSandbox` | `mediatore.io/v1beta1` (`v1alpha1` still served, deprecated) | the request: subject, pool, TTL, audiences, workload, policy; its status holds the claim record |
| `SandboxNode` | mediatore CRD | an attested pool member, named by its node key |
| `PolicyFloor` | mediatore CRD | the highest notaio bundle version accepted for a policy |
| `VirtualMachineClaim` | banlieue's | created and owned by an `AgentSandbox` |
| `ClusterStaticEntry` | SPIRE Controller Manager's | the node and claim registration entries mediatore declares |
| Secrets `mediatore-session-*`, `mediatore-logs-*` | core | sealed sessions, delegations and output |

## Read next in mediatore's docs

| Topic | Page |
| --- | --- |
| The claim from login to release, through the code's parts | [Design overview](https://firestoned.github.io/mediatore/design/) |
| Asking for a sandbox, by API or declaratively | [Requesting a sandbox](https://firestoned.github.io/mediatore/guides/requesting-a-sandbox/) |
| The user, OBO-agent and app-only paths | [Running workloads on a claimed VM](https://firestoned.github.io/mediatore/guides/running-workloads/) |
| The whole stack, from an empty cluster | [Homelab walkthrough](https://firestoned.github.io/mediatore/guides/homelab-walkthrough/) |
| Installing the broker, the attestation and the gateways | [Deploying](https://firestoned.github.io/mediatore/guides/deploying/) |
| One agent from image to report, under a notaio policy | [The research agent, front to back](https://firestoned.github.io/mediatore/guides/research-agent-walkthrough/) |
| Claude from inside the sandbox | [Claude from the sandbox, end to end](https://firestoned.github.io/mediatore/guides/claude-end-to-end/) |
| The VM's network | [Locking down a sandbox VM's network](https://firestoned.github.io/mediatore/guides/sandbox-network-lockdown/) |
| notaio's bundles in the broker | [The policy bundle, in shadow](https://firestoned.github.io/mediatore/guides/the-policy-bundle/), [Policy](https://firestoned.github.io/mediatore/design/policy/) |
| Identity | [Identity and mTLS](https://firestoned.github.io/mediatore/design/identity-and-mtls/) |
| The VM side | [The guest](https://firestoned.github.io/mediatore/design/guest/), [The egress proxy](https://firestoned.github.io/mediatore/design/egress-proxy/) |
| The gateways | [The gateway](https://firestoned.github.io/mediatore/design/gateway/) |
| Where secrets live | [The store and the sealing](https://firestoned.github.io/mediatore/design/store-and-sealing/) |
| Decoys that end a sandbox | [Tripwires](https://firestoned.github.io/mediatore/guides/tripwires/) |
| Issuers | [Issuers](https://firestoned.github.io/mediatore/guides/issuers/), [The Entra path](https://firestoned.github.io/mediatore/guides/the-entra-path/) |
| The user API | [OpenAPI](https://firestoned.github.io/mediatore/api/) |
| Security | [Threat model](https://firestoned.github.io/mediatore/security/threat-model/) |

## Status

The status table in mediatore's [README](https://github.com/firestoned/mediatore#status) says,
for each piece, whether it is implemented, tested in kind, or proven live. Several pieces
(policy enforcement, eligibility by group, tripwires) are built behind switches that default to
shadow or off.
