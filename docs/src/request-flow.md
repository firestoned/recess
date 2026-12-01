# The request flow

One agent's run, from the person's login to the VM's destruction. At each step: which project
acts, and which Kubernetes object or credential changes hands.

The example is the Dex path (an issuer that returns a refresh token, mediatore's own STS minting
tokens), a pool on a hypervisor with vTPMs, and a policy notaio has published. Entra ID
(On-Behalf-Of) changes step 1 and the minting in step 9; a guest without a vTPM changes how the
node attests in step 0. The [mediatore design overview](https://firestoned.github.io/mediatore/design/)
walks the same path from the code's side.

Theatre draws this flow live. Its AgentSandbox view follows the request as a sheet of paper that
becomes a sealed envelope; its Classic view shows each stage as a card.

## The run at a glance

```mermaid
sequenceDiagram
    autonumber
    actor P as Person (mediatore CLI)
    participant I as OIDC issuer
    participant BR as mediatore broker
    participant K as Kubernetes API
    participant BL as banlieue controller
    participant SP as SPIRE
    participant G as guest (sandbox VM)
    participant X as egress proxy (sandbox VM)
    participant GW as egress gateway
    participant A as audience

    Note over G,SP: before any claim: the pool member boots, attests,<br/>registers its node and announces GuestReady
    P->>I: login (OIDC, PKCE)
    I-->>P: ID token, refresh token
    P->>BR: POST /v1/claims (bearer ID token, refresh token)
    BR->>K: Secrets: sealed session, sealed delegations
    BR->>K: create AgentSandbox (subject from the token)
    BR->>K: reconciler creates VirtualMachineClaim
    BL->>K: bind a Ready pool member to the claim
    BR->>K: ClusterStaticEntry for the claim's SPIFFE ID
    K-->>SP: controller manager renders the entry
    G->>BR: GET /v1/me (node SVID)
    BR-->>G: workload, routes, gateways
    G->>G: user, tmpfs, image, nftables, proxy, jail
    X->>BR: POST /v1/token (claim SVID)
    BR->>I: refresh the session
    BR-->>X: short-lived token for one audience
    X->>GW: CONNECT host:port (claim SVID)
    GW->>BR: GET /v1/gateway/claims/{uid}
    GW->>A: the request, tunnelled
    G->>BR: POST /v1/me/exit
    BR->>K: release; banlieue deletes the VM
```

## Step 0: before anyone asks (banlieue, mediatore, SPIRE)

A sandbox VM is booted before any claim exists, because a disk sealed to a per-VM vTPM is
produced on the VM's own first boot.

1. **banlieue** keeps a `VirtualMachinePool` of `VirtualMachine`s from mediatore's sandbox VM
   image (a Kairos Debian derivative carrying `mediatore`, the SPIRE agent and the TPM attestor
   plugin). Each member gets its own vTPM; the provider reads its endorsement-key (EK)
   certificate on the host and publishes it on the VM's status.
2. **The guest attests.** The SPIRE agent on the VM attests to the SPIRE server with the TPM
   node attestor: the EK certificate must chain to the hypervisor's swtpm local CA, and a
   credential-activation challenge sealed to the EK proves this vTPM holds it (mediatore
   ADR-0018). The VM reaches SPIRE through a gateway's control relay; the sandbox segment has no
   other route.
3. **The node registers.** `mediatore guest` calls `POST /v1/nodes` on the broker's sandbox API
   with its node SVID, `spiffe://<td>/banlieue/node/<EK hash>`. The broker stores a `SandboxNode`.
   An EK already registered for another VM (a cloned TPM) is refused with `409` and the guest
   stops.
4. **The guest announces `GuestReady`** on the channel the hypervisor reads, only after
   attesting and registering (mediatore ADR-0019). The pool's `readiness: GuestReady` then counts
   the member as one a claim can bind.

What changed hands: nothing of any person's. The VM holds its own node identity and nothing else.

## Step 1: login (mediatore CLI, the issuer)

`mediatore login --issuer <issuer>` runs OIDC with PKCE as mediatore's public client, through a
loopback redirect. The session file (`~/.config/mediatore/session.json` by default) keeps the
ID token and the refresh token on the person's machine.

What changed hands: the issuer gave the person an ID token and a refresh token.

## Step 2: the request (mediatore broker)

`mediatore sandbox create` sends `POST /v1/claims` to the broker's user API with the ID token
as the bearer. The body names the pool (`pool_ref` or `pool_selector`), `ttl_seconds`, the
audiences, the workload image and arguments, an optional `policy_ref`, the refresh token, and any
credential the person delegates for an audience (`--delegate`).

The broker:

1. validates the token against the issuer's keys, and checks the caller's groups against the
   issuer's gate and the namespace's groups (mediatore ADR-0046);
2. checks the body against its configuration (TTL within `sandboxes.max_ttl_seconds`, known
   audiences, a registry an audience serves);
3. **seals** the refresh token and each delegated credential with OpenBao transit, the new
   sandbox's UID as the derivation context, and writes each as a Secret in the broker's
   namespace, labelled `parked`;
4. creates an **`AgentSandbox`** whose `spec.subject` is taken from the token, marked
   `mediatore.io/front-door: api`.

What changed hands: the refresh token and any delegated credential, from the person's machine to
sealed Secrets (`mediatore-session-<sandbox uid>` and one per delegated audience). The person
needs no Kubernetes RBAC; the broker writes the objects.

## Step 3: the claim (mediatore reconciler, banlieue admission)

The `AgentSandbox` reconciler refuses what the configuration cannot serve (an unknown audience,
an untrusted issuer, an image that does not parse or whose registry is not granted), with a
reason on the sandbox's status and no claim created. Otherwise it creates one banlieue
**`VirtualMachineClaim`**, owned by the `AgentSandbox`, with the subject, pool, TTL and selection
strategy copied across, and a claim record on `status.record`. It takes the parked envelopes onto
the record and relabels them `claimed`.

banlieue's **claim-subject admission policy** (a `ValidatingAdmissionPolicy`) admits the claim
because mediatore's ServiceAccount is listed under `brokers` in the
`banlieue-claim-subject-policy` ConfigMap, and the subject's issuer is on the allowlist. An
ordinary user could create a claim only for themself.

If the sandbox names a policy, the broker looks up notaio's verified bundle for it and records
the policy and bundle version on the claim record; see step 8.

What changed hands: a `VirtualMachineClaim` from mediatore to banlieue. It carries who the VM is
for, and no credential.

## Step 4: bind (banlieue)

banlieue's claim controller picks a Ready member of the matched pools (current image revision
first, then a healthy host, then the strategy: `LongestReady` by default, `MostAvailable` or
`Spread`) and patches it with a `resourceVersion` precondition, so two claims cannot take the
same member. The member is re-parented to the claim, stamped with the subject as annotations,
and the claim goes `Bound` with `expiresAt` = bind time + `ttlSeconds`. The pool, short a member,
creates a replacement.

What changed hands: one `VirtualMachine`, from the pool to the claim. It will never return to the
pool.

## Step 5: the claim's identity (mediatore watcher, SPIRE)

The broker's claim watcher sees the claim bound. It resolves the VM's node by the EK hash banlieue
mirrors onto the claim, and declares the claim's registration entry as a **`ClusterStaticEntry`**:
`spiffe://<td>/banlieue/claim/<claim uid>`, parented to that node's agent, selecting the
per-claim Linux user, with an SVID lifetime of at most 15 minutes. The SPIRE Controller Manager
renders it into the server. When the entry is set the `AgentSandbox` goes `Bound` with `ready:
true`.

What changed hands: a SPIFFE identity, scoped to this claim, this VM and one Linux user.

## Step 6: the guest builds the sandbox (mediatore guest)

The guest polls `GET /v1/me` with its node SVID until a claim is bound to it. The answer carries
the subject, the deadline, the workload, the routes (audiences and their rules), the gateways and
any registry credential. Then, in order, and with no partial-trust mode (anything that fails ends
the claim):

1. creates the **sandbox user** (`sb-` and twelve hex characters, derived from the subject): the
   user the claim's entry selects;
2. mounts a fresh **tmpfs** for this claim;
3. **pulls the workload image** into it, every blob verified against its digest, setuid bits
   dropped;
4. loads an **nftables** table keyed by the sandbox uid: with gateways, it admits only the
   gateways' sandbox addresses, the relay and the proxy on loopback, and drops everything else;
5. starts the **egress proxy** as the sandbox user, outside the jail. The proxy, as that user,
   is what holds the claim SVID;
6. reports to the broker what it built (image digest, ruleset hash, host table);
7. starts the **jail**: `nsjail` as the outer layer, then `jail-exec`, which applies Landlock
   (TCP connect only to the proxy's port) and a seccomp filter to itself, then execs the
   workload.

<!-- TODO: mediatore's design page on the guest still gives the pull before the ruleset and the
proxy for most claims, while its README and ADR-0063 say every pull now goes through the claim's
proxy and a gateway. Confirm the current order of steps 3 to 5. -->

The workload's environment carries `MEDIATORE_EGRESS_PROXY` and `MEDIATORE_TOKEN`, a **phantom
token**: 256 random bits that mean nothing anywhere but at this proxy during this claim.

What changed hands: the workload got a phantom. No credential entered the jail.

## Step 7: the workload reaches an audience (egress proxy, broker, gateway)

The workload calls `http://127.0.0.1:3128/<host>/<path>` with the phantom. The proxy:

1. checks the request against the audience's rules (method and path);
2. asks the broker for a credential for that audience, `POST /v1/token`, over mutual TLS with the
   claim SVID. On the Dex path the broker first refreshes the sealed session at the issuer (fresh
   groups, so a person removed from a group loses access on the next mint; `invalid_grant`
   releases the claim), then mints a short-lived, single-audience token with its STS. Other
   backends: Entra On-Behalf-Of, an operator-held key (`via: secret`), the person's own delegated
   credential (`via: delegated`);
3. swaps the phantom for that credential, held in the proxy's memory alone;
4. opens a `CONNECT host:port` tunnel to a gateway (random start, failover), over TLS 1.3 with the
   claim SVID.

At the gateway, Envoy requires and verifies the client certificate, then asks the authorizer. The
authorizer allows only a claim identity of this trust domain, a `CONNECT` to `host:port`, and an
authority on that claim's allowlist, which it gets from the broker's gateway-only route
`GET /v1/gateway/claims/{uid}` and caches per claim. Anything it cannot decide is a refusal.

For an audience marked `inject: gateway`, the proxy sends the request with no credential to the
gateway's inject listener instead. The authorizer fetches the credential from the broker
(`POST /v1/gateway/claims/{uid}/credential`) and the inject Envoy writes it into the request. The
pool VM never holds it (mediatore ADR-0040).

The authorizer reports each decision to the broker (`POST /v1/gateway/decisions`), which writes
one log line for each.

What changed hands: a short-lived credential for one audience, from the broker to the proxy's
memory (or to the gateway's, for a placed one). The person's original token stayed at the broker,
sealed.

## Step 8: the policy (notaio, mediatore)

Out of band, notaio has compiled the sandbox's `SandboxPolicy`, checked it against its
`ExposureCeiling`, signed it with its OpenBao transit key and published the bundle as the
ConfigMap `<policy>-bundle`. Bundles expire (15 minutes by default) and notaio re-signs them at
half their lifetime.

The broker reads each bundle, verifies it under keys from its own configuration, and keeps a
version floor (`PolicyFloor`) so an older bundle cannot be replayed. What it then does depends on
its switches:

- **in shadow** (the default), it compares its own configuration with the bundle and writes a
  `PolicyConformant` condition on the `AgentSandbox`, with a code per gap. Nothing is refused;
- under `policy.egress: enforce`, the bundle's direct egress entries are added to the claim's
  routes and the gateway's allowlist, and a gateway-placed credential requires a policy whose
  bundle lists the audience;
- `policy.audiences`, `policy.follow` and `policy.eligibility` bring further parts of the bundle
  in, each with its own shadow and enforce (eligibility by group is built in shadow only).

notaio's documents describe the guest rendering the jail from the bundle and the gateway taking
its allowlist from it; those are planned. Today the guest and the gateway get what they enforce
from the broker.

What changed hands: a signed bundle, from notaio to the broker, through a ConfigMap. No policy
object crossed.

## Step 9: output (guest, broker)

When the request opted in (`--logs`) and the broker has `logs.enabled`, the guest tees the jail's
stdout and stderr, redacts each line in the VM (the phantom, secret-bearing environment values,
JWTs, `Authorization` values, private keys; best effort), and ships batches to
`POST /v1/me/logs`. The broker seals each batch with the transit key and keeps a bounded ring of
Secrets per claim. The owner reads it with `mediatore sandbox logs -f`.

## Step 10: the end (guest, broker, banlieue, SPIRE)

A run ends at the claim's deadline, on a delete, or when the workload exits under its restart
policy (`--restart never` ends the claim at the first exit, which the guest reports with
`POST /v1/me/exit`). Then:

1. the broker revokes the record; tokens stop at once;
2. the watcher retracts the claim's `ClusterStaticEntry`;
3. the sealed envelopes' Secrets are deleted;
4. the `VirtualMachineClaim` goes: banlieue releases it itself at its deadline, and on a delete
   or an exit the `AgentSandbox`'s finalizer deletes it. banlieue deletes the member, and the
   provider destroys the backend VM before its finalizer lets the object go. "Claim gone" means
   "VM gone";
5. the pool creates a replacement member, which starts again at step 0.

The ended `AgentSandbox` stays for the store's retention (an hour by default) so what happened
can be read, then the sweep removes it with an audit line.

A sandbox is never given a second VM: if its claim fails, the sandbox fails and stays failed.

## The same run in Theatre

Theatre's stages map onto these steps:

| Theatre stage | Steps here |
| --- | --- |
| `mediatore login` | 1 |
| `mediatore sandbox create` | 2, 3 |
| Seal credentials | 2 (the sealing), 3 (parked to claimed) |
| Run in the sandbox: claim a VM, bound, claim identity registered, guest attested, sandbox built, nsjail enter, `jail-exec`, exec, running, exit reported, released | 4 to 7, 10 |
| Output | 9 |
| Exit code | 10 |

<!-- TODO: Theatre lists "guest attested" after "claim identity registered". In mediatore the
node attests to SPIRE before the member is GuestReady (step 0); Theatre's sub-step may mean the
guest's first authenticated GET /v1/me for the claim. Confirm what Theatre's "guest attested"
observes. -->

## Read more

- banlieue: [How a claim works, in diagrams](https://firestoned.github.io/banlieue/concepts/virtualmachine-claim-flow/),
  [VirtualMachine claims](https://firestoned.github.io/banlieue/guides/virtualmachine-claims/)
- mediatore: [Requesting a sandbox](https://firestoned.github.io/mediatore/guides/requesting-a-sandbox/),
  [Running workloads on a claimed VM](https://firestoned.github.io/mediatore/guides/running-workloads/),
  [The guest](https://firestoned.github.io/mediatore/design/guest/),
  [The egress proxy](https://firestoned.github.io/mediatore/design/egress-proxy/),
  [The gateway](https://firestoned.github.io/mediatore/design/gateway/)
- notaio: [The life of a change](https://firestoned.github.io/notaio/concepts/life-of-a-change/),
  [The bundle](https://firestoned.github.io/notaio/concepts/bundle/)
