# banlieue

*The VMs.* Documentation: <https://firestoned.github.io/banlieue/> ·
Source: <https://github.com/firestoned/banlieue>

banlieue is a Kubernetes-native, provider-agnostic virtualization API. You declare a
`VirtualMachine` the way you declare a `Deployment`, and banlieue schedules it onto whatever
hypervisor you run: Cloud Hypervisor on your own KVM hosts (the reference backend), vSphere,
libvirt or Proxmox VE. The manifest does not change when the backend does.

## Its role in Recess

banlieue is the substrate. It keeps sandbox VMs warm, hands each one to one subject once, and
destroys it when the claim ends. It knows nothing about agents: the claim is the top of its API
(banlieue ADR-0097), and the agent layer, `AgentSandbox`, lives in mediatore.

What banlieue gives the rest of the platform:

- **Warm VMs.** A sandbox VM's disk is sealed to its own vTPM on its own first boot, which takes
  tens of seconds to minutes. A pool boots them ahead.
- **Exactly-once hand-out.** A claim binds one Ready member, re-parents it so deleting the pool
  cannot destroy a sandbox in use, and never offers it again.
- **Attribution.** `spec.subject` records who the VM is for. An admission policy binds it to the
  caller, unless the caller is a listed broker (mediatore), and freezes it after creation.
- **Hardware identity.** Each VM can have its own vTPM; banlieue publishes the EK certificate on
  the VM and the trust anchors on the `Provider`, which is what SPIRE attests against.
- **Release is deletion.** Deleting a claim blocks until the backend VM is really gone.
- **The sandbox network.** An isolated segment with no route, egress only through proxy VMs
  (banlieue ADR-0109); the proxies are mediatore's gateways.

What it never does: carry or validate a token, deliver anything into a guest, evaluate policy,
or render in-guest firewall rules.

## Its main objects

| Kind | Group | In Recess |
| --- | --- | --- |
| `VirtualMachine` | `banlieue.io/v1alpha1` | a sandbox VM, or an egress gateway VM |
| `VirtualMachinePool` | `banlieue.io/v1alpha1` | the warm set sandboxes are claimed from (`readiness: GuestReady`) |
| `VirtualMachineClaim` | `banlieue.io/v1alpha1` | one sandbox's hold on one VM; created and owned by mediatore's `AgentSandbox` |
| `VMClass`, `VMImage` | `banlieue.io/v1alpha1` | the hardware shape and the OS image (mediatore's sandbox and gateway images) |
| `Provider`, `ProviderClass` | `banlieue.io/v1alpha1` | one registered backend (a Cloud Hypervisor host, a vCenter, ...) and its attestation trust anchors |
| `CloudHypervisorMachine`, `LibvirtMachine`, `VSphereMachine`, `ProxmoxMachine` | `infrastructure.banlieue.io/v1alpha1` | the backend-specific CR a provider reconciles; Cluster API InfraMachine contract |

The ConfigMap `banlieue-claim-subject-policy` in `banlieue-system` is where mediatore is listed
as a broker and the trusted issuers are listed.

## Where it runs

The controller, operator and the vSphere, libvirt and Proxmox providers run in the management
cluster. The Cloud Hypervisor provider runs on the KVM host itself as a systemd service, holding a
self-renewing ServiceAccount token and no hypervisor credential; each guest is one VMM in its own
systemd unit, under its own uid.

## Read next in banlieue's docs

| Topic | Page |
| --- | --- |
| What it is, in one page | [Overview](https://firestoned.github.io/banlieue/overview/) |
| The wiring | [Architecture](https://firestoned.github.io/banlieue/concepts/architecture/) |
| The claim path, in diagrams, from login to destruction | [How a claim works](https://firestoned.github.io/banlieue/concepts/virtualmachine-claim-flow/) |
| Warm pools | [VirtualMachine Pools](https://firestoned.github.io/banlieue/guides/virtualmachine-pools/) |
| Claims, field by field | [VirtualMachine Claims](https://firestoned.github.io/banlieue/guides/virtualmachine-claims/) |
| How mediatore picks up from the claim | [Sandbox identity with mediatore](https://firestoned.github.io/banlieue/guides/sandbox-identity-mediatore/) |
| The sandbox network | [Isolated sandbox segment](https://firestoned.github.io/banlieue/guides/isolated-sandbox-segment/) |
| Installing | [Host bootstrap](https://firestoned.github.io/banlieue/guides/host-bootstrap/), [End-to-end setup](https://firestoned.github.io/banlieue/guides/end-to-end-setup/) |
| The reference backend | [Cloud Hypervisor provider](https://firestoned.github.io/banlieue/providers/cloud-hypervisor/) |
| Choosing a backend | [Provider comparison](https://firestoned.github.io/banlieue/providers/comparison/) |
| Security | [Security boundary](https://firestoned.github.io/banlieue/security/sandbox-boundary/), [Threat model](https://firestoned.github.io/banlieue/security/threat-model/) |
| Every field | [API reference](https://firestoned.github.io/banlieue/reference/api/) |

## Status

banlieue runs real VMs on all four backends; pools are validated end to end on Cloud Hypervisor,
libvirt and vSphere hosts, and claims on Cloud Hypervisor and libvirt. The CRDs are `v1alpha1`
and will break before `v1`. See its [project status](https://firestoned.github.io/banlieue/#project-status).

<!-- TODO: banlieue's claim-flow page still marks the broker and the in-guest agent as "not
built" in its cast table; mediatore has since built both. Worth fixing in banlieue's docs. -->
