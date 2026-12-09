# Recess

*Where agents go to play.*

Recess runs agent-generated code on a person's behalf, with that person's credentials, in a
virtual machine of its own. It assumes the agent will sooner or later be steered by hostile
content (a poisoned README, a crafted web page, a malicious tool result), so no boundary
depends on the agent behaving. Each one holds on its own.

Recess is not one program. It is three projects, each owning one boundary, and a fourth that
lets you watch them work:

| Project | Owns | In one line |
| --- | --- | --- |
| [banlieue](projects/banlieue.md) | the VMs | A Kubernetes-native VM API. Keeps warm pools of VMs and hands each one out once, through a claim, to one subject. Knows nothing about agents. |
| [mediatore](projects/mediatore.md) | identity and the way out | The trusted go-between. A person's login at the front, an attested VM at the back, bound to each other before anything in the VM can act for that person. |
| [notaio](projects/notaio.md) | what a sandbox may do | The notary. Reads a reviewed policy, refuses what the threat model forbids, and signs the rest as a versioned, expiring bundle. |
| [Theatre](projects/theatre.md) | nothing; it watches | The window onto the platform. Walks one run through every stage, or shows every live agent, with the reader's own credentials. |

This site explains how the four fit together. Each project's own documentation has the detail;
the pages here summarise it and link to it.

![Theatre, AgentSandbox view: a request sealed into an envelope, carried through the broker, the Kubernetes API and the sandbox VM, then drilled into](media/agentsandbox.gif)

*One run, as Theatre's AgentSandbox view draws it (`theatre web --view agentsandbox --demo`).*

## The platform in one picture

```mermaid
flowchart TB
    person(["person<br/>mediatore CLI"])
    theatre["Theatre<br/>reads with the person's own credentials"]

    subgraph git["Policy repository: reviewed changes only"]
        pol["SandboxPolicy · SandboxProfile<br/>KnobGrant · ExposureCeiling · SandboxAudience"]
    end

    subgraph mgmt["Management cluster: orchestration only"]
        issuer["OIDC issuer<br/>(Dex, Entra ID, ...)"]
        broker["mediatore broker<br/>AgentSandbox, tokens, sealing"]
        notaio["notaio controller<br/>lint, compile, sign"]
        bundle[("signed bundle<br/>ConfigMap")]
        banlieue["banlieue controller<br/>VirtualMachinePool, VirtualMachineClaim"]
        spire["SPIRE server"]
    end

    openbao[("OpenBao<br/>transit keys")]

    subgraph seg["Sandbox segment: no route, no resolver, no inbound"]
        vm["sandbox VM (own vTPM)<br/>guest agent, egress proxy,<br/>nsjail cage with the workload"]
        gw["egress gateways<br/>Envoy + authorizer"]
    end

    world(["audiences: the APIs a<br/>workload may reach"])

    person -- "login (OIDC, PKCE)" --> issuer
    person -- "POST /v1/claims" --> broker
    broker -- "creates VirtualMachineClaim" --> banlieue
    banlieue -- "creates and destroys VMs<br/>through a provider" --> vm
    pol -- "GitOps" --> notaio
    notaio -- "signs with" --> openbao
    notaio --> bundle
    bundle -. "verified by" .-> broker
    broker -- "seals with" --> openbao
    broker -- "declares entries" --> spire
    vm -- "attests (TPM)" --> spire
    vm == "outbound mTLS (SPIFFE)" ==> gw
    gw == "relay" ==> broker
    gw --> world
    theatre -. "watches" .-> mgmt
```

Solid arrows are paths that exist on the wire. Dotted ones are reads: the broker verifying a
signed bundle, Theatre watching the cluster. Nothing points into the sandbox VM: it takes no
inbound connection, and everything it reaches goes out through a gateway.

## Three ideas that run through it

- **Kubernetes orchestrates; VMs run agents.** Untrusted code never runs in a cluster. Every
  sandbox is its own VM, with its own vTPM, handed to one subject once and destroyed at the end
  (banlieue ADR-0081, mediatore ADR-0009).
- **The person's token never enters the VM.** The workload holds a phantom token that means
  nothing outside its own VM. A proxy beside it trades the claim's attested identity for a
  short-lived credential for one audience, or a gateway places the credential on the request
  itself.
- **What a sandbox may do is written down once, reviewed, and signed.** notaio signs it; the
  enforcing components verify the signature, the expiry and the version before they act.

## Who it is for

- **People who run agents**: a developer who wants an agent to work on their behalf without
  handing it their credentials, or a team that runs agents unattended.
- **Platform teams** who operate the management cluster, the hypervisor hosts, the issuer and
  the gateways.
- **Security reviewers** who approve what each team's sandboxes may reach (the
  `ExposureCeiling`) and want to see what is sealed where.

## Where to go next

| If you want to | Read |
| --- | --- |
| see where each component runs and where one project ends and the next begins | [Architecture](architecture.md) |
| follow one agent's run, step by step, and see which object or credential changes hands | [The request flow](request-flow.md) |
| know what each party is trusted with, and what never happens | [The trust model](trust-model.md) |
| weigh Recess against Agent Substrate, read from both projects' source | [Compared with Agent Substrate](substrate-comparison.md) |
| install the platform, in order | [Getting started](getting-started.md) |
| look up a term | [Glossary](glossary.md) |
| see it all without a cluster | `theatre web --demo` ([Theatre](projects/theatre.md)) |

## Status

All four projects are in development and their APIs are pre-`v1`. banlieue's CRDs are
`v1alpha1`, mediatore's `AgentSandbox` is `v1beta1`, notaio's kinds are `v1alpha2`. Several
of the mechanisms on these pages are built but run in shadow (they report and refuse nothing)
or are not yet proven on a live cluster; the pages say so where it matters, and each project's
status table is the authority.
