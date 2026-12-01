# notaio

*What a sandbox may do.* Documentation: <https://firestoned.github.io/notaio/> ·
Source: <https://github.com/firestoned/notaio>

notaio (Italian for *notary*) reads what an agent sandbox is allowed to do, refuses anything the
threat model forbids, and certifies the rest as a signed, versioned bundle that every enforcing
component checks before it acts.

## Its role in Recess

notaio owns the boundary that says what a sandbox may do. It does not run sandboxes, mint tokens
or filter traffic. It decides, signs, and leaves enforcement to the components on each path. None
of them ever reads a policy object directly; they read the bundle.

It is a separate project on purpose (notaio ADR-0001). banlieue holds the hypervisor credentials,
and the threat model says whoever holds the keys to the VMs must not also sign the policy.
mediatore is the most trusted runtime component, and a signing key and a policy client would only
widen it.

The model:

- **Knobs.** 34 adjustable controls from the AgentSandbox threat model (`K1.1` to `K8.4`),
  each with steps `R0` (locked) to `R3`.
- **Profiles** (Fortress, Hardened, Standard, Lab) set a step for every knob.
- **A policy** binds identity-provider groups to a profile and adds audiences, egress and tools.
  It can only narrow its profile.
- **A grant** loosens one knob by one step, for a bounded time, with named approvals.
- **A ceiling**, approved by Security, caps everything the policy may expose.

## Its main objects

All in `sandbox.firestoned.io/v1alpha2`, written only by the GitOps reconciler:

| Kind | Scope | Is |
| --- | --- | --- |
| `SandboxProfile` | cluster, platform-owned | knob steps for one profile |
| `SandboxPolicy` | namespaced | who may claim a sandbox, under which profile, with which audiences, egress, tools and lease |
| `KnobGrant` | namespaced | a time-boxed, approved, one-step relaxation of one knob |
| `ExposureCeiling` | namespaced, same name as its policy | the approved maximum exposure of one policy |
| `SandboxAudience` | namespaced | the signed definition of one audience, the platform's or a team's |

What notaio writes:

- the **bundle**: a DSSE envelope in the ConfigMap `<policy>-bundle` beside the policy, schema
  `bundle/v4`, expiring after 15 minutes by default and re-signed at half its lifetime;
- an **audience bundle** per `SandboxAudience`, in the ConfigMap `<audience>-audience`;
- each policy's **status**: `Ready` with a reason, version, digest, `maxExposure`.

The signing key is an OpenBao transit key notaio can ask to sign with and never export.
`notaio lint` runs the same rules on the policy repository's pull requests.

## How the rest of Recess uses it

| Consumer | Today |
| --- | --- |
| mediatore's broker | verifies every bundle under its configured keys, keeps a `PolicyFloor`, reports gaps as `PolicyConformant` (shadow); enforces direct egress, audiences and policy-follow behind switches; reads audience definitions from signed audience bundles |
| the guest | planned: verify the bundle and render the jail, the ruleset and the agent's settings from it |
| the gateway | planned: take its allowlist from the bundle; today it asks the broker, which builds the allowlist |
| Theatre | draws each `SandboxPolicy` under its `ExposureCeiling`, dashed red when there is none (so notaio does not publish it) |

## Read next in notaio's docs

| Topic | Page |
| --- | --- |
| Where notaio sits, the contracts | [Architecture](https://firestoned.github.io/notaio/architecture/) |
| The model, from the smallest piece up | [Concepts](https://firestoned.github.io/notaio/concepts/) |
| One change from pull request to enforcement | [The life of a change](https://firestoned.github.io/notaio/concepts/life-of-a-change/) |
| The bundle and how a consumer trusts it | [The bundle](https://firestoned.github.io/notaio/concepts/bundle/) |
| Ceilings | [ExposureCeiling](https://firestoned.github.io/notaio/concepts/ceilings/), [Approve an exposure ceiling](https://firestoned.github.io/notaio/guides/approve-a-ceiling/) |
| Installing | [Install notaio](https://firestoned.github.io/notaio/guides/install/), [Set up the OpenBao signer](https://firestoned.github.io/notaio/guides/openbao-signer/) |
| Writing policy | [Write a policy](https://firestoned.github.io/notaio/guides/write-a-policy/), [Lint a policy repository](https://firestoned.github.io/notaio/guides/lint-in-ci/) |
| For a consumer | [Consume a bundle](https://firestoned.github.io/notaio/guides/consume-a-bundle/) |
| Terms and codes | [Glossary](https://firestoned.github.io/notaio/glossary/) |

## Status

notaio is a v0 scaffold: the registry, lint, compiler, and bundle signing and verification are
implemented and tested; the controller, its RBAC and the GitOps-only admission run end to end on
kind (and on k0s for e2e), not yet on a production cluster.

<!-- TODO: notaio's docs call the platform "AgentSandbox". With the platform now named Recess,
notaio's README and architecture page may want a line saying so. -->
