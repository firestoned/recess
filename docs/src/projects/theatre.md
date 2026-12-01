# Theatre

*The window onto the platform.* Documentation: <https://firestoned.github.io/theatre/> ·
Source: <https://github.com/firestoned/theatre>

Theatre walks one workload through mediatore and shows each stage happen, in a browser or a
terminal. It also shows every live agent in a cluster, and the cluster itself, as the viewer's
RBAC allows. It is the only one of the four projects that enforces nothing: it watches.

## Its role in Recess

Theatre makes the platform's flow visible:

- it drives mediatore's own client crate for the login, the claim and the output, so a run in
  Theatre is the same run the `mediatore` CLI makes, with the exact equivalent command shown as
  you fill in the form;
- it watches the Kubernetes API for the `AgentSandbox`, its Events, the VMs, the pools, the
  policies and ceilings, the SPIRE entries and the Secrets' metadata, and draws where each
  object and each secret is;
- every fact it shows is tagged with how it is known: **seen** (its own TLS handshake, the
  objects it watches), **reported** (by mediatore or the guest), **derived** (built with
  mediatore's naming rules), **by design** (what mediatore's code at the pinned version does) or
  **demo**.

## The views

| View | Shows |
| --- | --- |
| **Classic** | your run as stage cards: `mediatore login`, `mediatore sandbox create`, sealing the credentials, the run inside the sandbox, the output, the exit code |
| **AgentSandbox** | your run as a wireframe 3D journey: the request as a sheet, sealed into an envelope, carried through the broker, the Kubernetes API and the sandbox VM, into the nsjail cage |
| **AgentSandbox Admin** | every live agent the viewer may see: namespaces as plots, sandboxes as cages, gateways, audiences, each `SandboxPolicy` under its `ExposureCeiling`, pools as racks, SPIRE and OpenBao |
| **Kubernetes** | the whole cluster as the viewer's RBAC shows it: namespaces as rooms, pods, custom resources, Secrets (metadata until you open one), ConfigMaps, admission policies and their hits |
| **TUI** | the login and create forms, and the stages, in a terminal |

![Theatre, AgentSandbox Admin view: every live agent in its namespace, one followed to its gateway and its output, then its policy, a pool of VMs and the host under them](../media/admin.gif)

*AgentSandbox Admin (`--view admin --demo`).*

![Theatre, Kubernetes view: the cluster's namespaces as rooms, a pod risen on its containers, a Secret's drawer and a ConfigMap's note read, then the admission policies beside the API](../media/kubernetes.gif)

*Kubernetes (`--view kubernetes --demo`).*

## Run it without a cluster

```sh
theatre web --demo                       # the scripted run, placeholder values only
theatre web --view agentsandbox --demo   # the same, as the 3D journey
theatre web --view admin --demo          # every live agent, scripted
theatre tui --demo                       # in a terminal
```

The demo needs no issuer, no broker and no cluster. It is the quickest way to see the whole
platform move.

Against a real deployment it takes the `mediatore` CLI's own settings (`MEDIATORE_ISSUER`,
`MEDIATORE_URL`, `MEDIATORE_NAMESPACE`) and a kubeconfig.

## Its trust model

Theatre must never be given any Kubernetes access of its own. Every read is the viewer's: their
kubeconfig on their machine, or, when Theatre is shared behind an issuer, their own ID token, so
the API server applies their RBAC. A Theatre with a grant of its own is a misconfiguration,
whatever the grant.

- It never sends a token to the browser or the terminal: it shows the session file's path, mode,
  expiry and a fingerprint, and the decoded claims.
- In the agent views it reads Secrets as metadata only. In the Kubernetes view a Secret's value is
  read with the viewer's credentials only when they press Show, and is not cached.
- It never claims a secret is somewhere it cannot see: what lives in a process's memory is shown
  as *possible*.
- Run locally, it listens on loopback, checks the `Host` header and requires the key from the
  link it prints. A shared Theatre starts no runs.

## Limits

The steps inside the VM between "sandbox built" and the first output have no events of their own
today; Theatre marks them *inferred*. Which gateway carried a claim's tunnel is not observable
from Kubernetes today, so in a live run every gateway is drawn as a candidate.

<!-- TODO: Theatre's README says egress before mediatore writes status.egress (mediatore
ADR-0064) is read from the broker pods' logs, and that the gateway is not reported; mediatore
ADR-0062 now reports gateway decisions to the broker's log. Check whether Theatre's "not
observable" still holds. -->

## Read next

- [The request flow](../request-flow.md), which maps Theatre's stages onto the platform's steps.
- Theatre's README in [firestoned/theatre](https://github.com/firestoned/theatre): every option,
  the views in detail, sharing it in a cluster.
