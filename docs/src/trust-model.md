# The trust model

What each party is trusted with, what is sealed where, how a VM proves what it is, how policy is
signed, how egress is decided, and what never happens. Each project keeps its own threat model;
this page is the map across them, not a replacement for them:

- banlieue: [Threat model](https://firestoned.github.io/banlieue/security/threat-model/),
  [Security boundary](https://firestoned.github.io/banlieue/security/sandbox-boundary/)
- mediatore: [Threat model](https://firestoned.github.io/mediatore/security/threat-model/)
  (trust boundaries TB-*, accepted risks R-*)
- notaio: [Threat model mapping](https://firestoned.github.io/notaio/security/threat-model-mapping/)

## The starting assumption

The agent will be steered by hostile content sooner or later. So the platform never relies on the
workload behaving: it gives the workload nothing worth stealing, and nowhere to go but one
checked path out.

## Who is trusted with what

| Party | Trusted with | Not trusted with |
| --- | --- | --- |
| **The person** | their own login and refresh token, on their own machine; any credential they choose to delegate | anything beyond what their issuer's groups and the namespace map admit |
| **The OIDC issuer** | saying who the person is and which groups they are in | anything in the cluster beyond that |
| **banlieue** | hypervisor and provider credentials; creating, handing out and destroying VMs; recording who a VM is for | any person's credential: it neither carries nor validates a token (banlieue ADR-0047, ADR-0049) |
| **mediatore's broker** | validating logins; holding sealed sessions and delegations; minting short-lived tokens; declaring SPIRE entries within what admission allows | the unsealing key (it stays in OpenBao); a SPIRE admin identity; deciding policy (it verifies notaio's) |
| **notaio** | signing what a sandbox may do, through a key it cannot export | writing the policy objects (GitOps only), running anything, touching a VM |
| **OpenBao** | the transit keys: mediatore's sealing key, notaio's signing key; optionally SPIRE's upstream CA | nothing else on this platform |
| **SPIRE** | the root of workload identity | which workloads exist: entries come from mediatore through admission |
| **The guest agent (root on the VM)** | building the jail, the ruleset and the proxy for one claim | any person's credential: it holds its node identity, and for a claim only what the broker hands it |
| **The egress proxy (sandbox user, outside the jail)** | the claim SVID and, in memory, short-lived credentials for the claim's audiences | anything off the claim's routes |
| **The workload (in the jail)** | a phantom token and the proxy's port | everything else |
| **An egress gateway** | each tunnel decision; for a gateway-placed audience, that credential for one request | a person's session |
| **Theatre** | nothing: it reads with the viewer's own credentials | any Kubernetes access of its own |

## What is sealed where

| Secret | Where it lives | How it is protected | How long |
| --- | --- | --- | --- |
| the person's ID token and refresh token | the session file on their machine | file mode; never sent to Theatre's browser page | until it expires or is spent |
| the refresh token, delegated with the claim | a Secret `mediatore-session-<sandbox uid>` in the broker's namespace | sealed with an OpenBao transit key that never leaves OpenBao, the sandbox UID as derivation context; a local key file in the homelab shape | the claim's life; deleted at release |
| a delegated credential (`--delegate`) | a Secret per audience beside the session | sealed the same way, bound to its slot | at most the claim's TTL, or the credential's own expiry if sooner; swept every 15 seconds |
| the workload's output | Secrets of 64 KiB in the broker's namespace | each batch sealed with the transit key | `logs.retention_secs` after the claim |
| the phantom token | the jail's environment | worthless anywhere but this proxy during this claim | the claim |
| an audience token | the egress proxy's memory | never written to disk, never in the jail | its own short lifetime |
| a gateway-placed credential | the gateway authorizer's cache | the inject Envoy holds it for one request | the least of 60 s, its expiry and the claim's deadline |
| the STS signing key | a Secret in the broker's namespace | the broker alone | operator-managed |
| notaio's signing key | OpenBao transit | non-exportable; notaio may only ask for signatures | rotated by key version |
| a VM's identity | its own vTPM | the EK certificate chains to the hypervisor's local CA | the VM's life |

Two exceptions are named in mediatore's store design: the issuer session is not bounded by the
claim's TTL (it renews the claim's tokens for the claim's whole life), and the ciphertext of a
deleted envelope can remain in the API server's storage history and in backups (mediatore
threat model R-33).

Theatre draws this table live: each secret of a claim in red, where it is, with a lock when it is
sealed at rest and `RAM` when it only lives in memory. It reads Secret names, labels and
annotations, never their data.

## Attestation: how a VM proves what it is

- **Each VM has its own vTPM** and shares no identity or encryption material with any other VM
  (banlieue's security boundary). banlieue publishes the EK certificate and the trust anchors on
  the `Provider` (banlieue ADR-0045, ADR-0049).
- **The SPIRE agent on the VM attests with the TPM node attestor.** The EK certificate must chain
  to a hypervisor's swtpm local CA in the server's trust bundle, and SPIRE issues a fresh
  credential-activation challenge sealed to the EK, which only that vTPM can answer. An answer
  captured from one sandbox proves nothing about another, which is why banlieue publishes no
  nonce (mediatore ADR-0018).
- **A guest without a vTPM** attests with x509pop: it sends a CSR to its host's signer over vsock
  and presents a certificate its host signed (mediatore ADR-0049, the x509pop one).
- **One VM, one node.** An EK already registered for another VM is refused at `POST /v1/nodes`
  (`409 duplicate_ek`): the cloned-TPM case.
- **`GuestReady` comes after attestation**, so the pool never offers a member that has not
  attested and registered.

## Mutual TLS

Every leg between mediatore's parts is SPIFFE mutual TLS, and each side checks the other's exact
SPIFFE ID or prefix, not only that it chains to the bundle. The sandbox leg is pinned: TLS 1.3
only, no resumption, key exchange `X25519MLKEM768` only, AES-256-GCM with SHA-384. The gateway
routes answer one identity alone, `spiffe://<td>/gateway/authorizer`.

## Policy signing

- **Policy is data, reviewed like code.** The five notaio kinds arrive only through review and a
  GitOps reconciler; a `ValidatingAdmissionPolicy` refuses any other writer, cluster-admin
  included.
- **Everything narrows.** A profile sets the loosest each knob may be; a policy can only narrow
  it; a `KnobGrant` loosens one knob by one step, for a bounded time, with named approvals; the
  `ExposureCeiling`, approved by the `Security` role, caps the whole result.
- **Two approvals to widen.** Reaching a new system needs both the policy change and the ceiling
  change. notaio does not publish a policy that has no approved ceiling or exceeds it.
- **Signed, versioned, expiring.** A bundle is a DSSE envelope over RFC 8785 canonical JSON,
  signed by notaio's OpenBao transit key. Its version only rises. It expires (15 minutes by
  default, never past its earliest grant), so a relaxation ends on its own and a tightening
  takes hold within one bundle lifetime with no revocation mechanism.
- **Consumers trust signatures, not paths.** mediatore verifies under keys from its own
  configuration, never from the cluster, and keeps a version floor in its store so an older,
  looser bundle is refused across restarts.

!!! note "Shadow first"
    Today the broker verifies every bundle and reports each gap between its own configuration and
    the bundle as a `PolicyConformant` condition, refusing nothing on the bundle's account. Parts
    of the bundle are enforced behind switches (`policy.egress`, `policy.audiences`,
    `policy.follow`), each rolled out shadow first. The guest rendering the jail from the bundle,
    and the gateway taking its allowlist from it directly, are planned.

<!-- TODO: notaio's README and architecture page describe mediatore as evaluating the bundle "at
every token it mints" and the guest as rendering from it; notaio's own status snippet and
mediatore's README say mediatore reads bundles in shadow and the guest and gateway legs are
planned. This page follows the status snippet. Confirm. -->

## Egress decisions

The sandbox segment has no route and no resolver. A sandbox VM's way out is layered, and each
layer stands on its own:

1. **Landlock** (applied by `jail-exec`): the workload may connect to the proxy's port only. A
   **seccomp** filter refuses every socket family but unix and inet, non-stream inet sockets and
   `io_uring`.
2. **The claim's nftables table**: the sandbox uid may reach the gateways, the relay and the
   proxy on loopback, and nothing else.
3. **The VM's host table**: default-drop output, admitting only the gateways and the relay legs.
4. **The egress proxy**: forwards only to the claim's routes and within each audience's rules
   (method and path).
5. **The gateway's authorizer**: allows a tunnel only for a verified claim identity, to an
   authority on that claim's allowlist as the broker answers it. A revoked or expired claim is
   refused because the broker says so; anything undecidable is a refusal.

Each gateway decision is reported to the broker and logged. Optional tripwires (decoy ports,
chaff ports, bait credentials) end a sandbox whose workload takes the bait (mediatore ADR-0069,
ADR-0077); they are off by default.

<!-- TODO: notaio's diagram says the jailed agent "sits in an empty network namespace"; mediatore
ADR-0020 says nsjail keeps the VM's namespace and an nftables table keyed by the sandbox uid
bounds it. This page follows mediatore. Confirm which is current. -->

## What never happens

- **Untrusted code never runs in a Kubernetes cluster.** It runs in a VM of its own, outside any
  cluster (banlieue ADR-0081, mediatore ADR-0009).
- **Nothing connects into a sandbox.** No inbound connection, no sshd (banlieue ADR-0082,
  mediatore ADR-0010).
- **The person's token never enters the VM.** The jail holds a phantom; a gateway-placed
  credential never reaches the pool VM at all.
- **A VM is never reused.** Release is deletion; a claim is never rebound; a sandbox whose claim
  failed is never given a second VM.
- **No secret is stored longer than its claim's TTL**, with the two named exceptions above.
- **mediatore never trusts a key it was not configured with**, and holds no SPIRE admin identity.
- **notaio never writes a policy object**, and the key that signs bundles never leaves OpenBao.
- **Whoever holds the VM keys does not sign policy.** banlieue and notaio are separate projects
  for this reason.
- **Fail closed.** A path mediatore does not implement answers `501`, never a permissive default.
- **Theatre never holds access of its own.** It reads with the viewer's credentials, shows
  nothing they could not see with `kubectl`, and never sends a token to the browser.

## Accepted risks worth knowing

These are in the projects' own registers; they are listed here because they cross project lines.

- A compromised gateway VM yields the credentials of every live gateway-placed claim for the
  cache's bound, and can ask the broker for any live claim's (mediatore R-27).
- The broker's user listener is plain HTTP behind the ingress, so a claim body is plaintext for
  one hop on the cluster network (mediatore R-32).
- In a homelab, SPIRE and the sandboxes may share one cluster; the enterprise topology puts the
  root SPIRE server on its own identity tier (mediatore ADR-0005, R-7).

## Compared with Agent Substrate

[Compared with Agent Substrate](substrate-comparison.md) reads this trust model against Agent
Substrate's, from both projects' source: where each roots identity, what each attests, where
the keys live, and what each binds a sandbox to.
