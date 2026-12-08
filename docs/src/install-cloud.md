# On AWS or Azure

No spare machine? Rent the host. [Install on bare metal](install.md) runs unchanged on a cloud
host: the cloud provides the machine and its way out to the internet, and nothing else. The k0s
node, the sandboxes and the gateways are Cloud Hypervisor VMs on that one host, exactly as on
your own hardware. With [Tailscale](#tailscale-recommended), nothing on the host is reachable
from the internet at all; without it, only SSH, from your address.

Two scripts make the host, copy the installer onto it, and delete everything when you are done:

| | AWS: `install/cloud/aws.sh` | Azure: `install/cloud/azure.sh` |
|---|---|---|
| Host | a `.metal` instance: bare metal | a VM with nested virtualisation |
| Default size | `c7i.metal-24xl` (96 vCPUs, 192 GiB) | `Standard_D16s_v5` (16 vCPUs, 64 GiB) |
| banlieue's view | a bare-metal host, as supported | a lab on a VM (`ALLOW_VIRTUALIZED_HOST=true`), unsupported |
| Speed | as your own machine | slower: every VM runs one level deeper |
| Cleanup | `aws.sh down`: instance, security group, key pair | `azure.sh down`: the resource group |

Prefer AWS when you can: a `.metal` instance is the host banlieue is built for. Azure rents no
general-purpose bare metal, so its lab runs nested, which works and is slower.

!!! note "This is not banlieue's EC2 or Azure provider"
    Here the cloud is only where the one host lives. banlieue can also create VMs in the cloud
    directly, one EC2 instance or Azure VM per `VirtualMachine`, through its
    [EC2](https://firestoned.github.io/banlieue/providers/ec2/) and
    [Azure](https://firestoned.github.io/banlieue/providers/azure/) providers. That is a
    different shape (a cluster whose issuer the cloud trusts, IAM or Entra roles, cloud images)
    and is not what these scripts set up.

## What you need

- The cloud's CLI, signed in: the [AWS CLI v2](https://docs.aws.amazon.com/cli/) (`aws sts
  get-caller-identity` answers) or the [Azure CLI](https://learn.microsoft.com/cli/azure/)
  (`az account show` names the subscription to bill).
- **Quota** for the size in the region. On AWS, "Running On-Demand Standard instances" counts
  vCPUs: a `c7i.metal-24xl` needs 96. On Azure, 16 vCPUs of the DSv5 family.
- An SSH key at `~/.ssh/id_ed25519.pub` (or `SSH_PUBKEY=<file>`).
- Optionally your own `~/.config/recess/recess.env`: `up` copies it onto the host, and adds the
  lines the cloud needs.

- Recommended: a [Tailscale](https://tailscale.com) account, Tailscale on this machine, and an
  auth key ([below](#tailscale-recommended)).

## Tailscale (recommended)

With `TAILSCALE_AUTHKEY` set, the host joins your tailnet as it first boots, and the scripts
open **no inbound port**: the security group (AWS) or network security group (Azure) has no
rule at all, and `ssh`, the sign-in tunnel and `down` reach the host over the tailnet. The host
keeps a public address for its outbound traffic only (releases, images, charts). It is the same
Tailscale banlieue's host bootstrap installs (`INSTALL_TAILSCALE`, `TAILSCALE_AUTHKEY`), from
Tailscale's own Debian repository.

**1. An account.** Sign up at [login.tailscale.com/start](https://login.tailscale.com/start)
with Google, Microsoft, GitHub, Apple or an OIDC provider. The free Personal plan is enough for
a lab. Your account gets a *tailnet*, the private network your machines join.

**2. Tailscale on this machine**, signed in to that tailnet: install it from
[tailscale.com/download](https://tailscale.com/download), sign in, and check that
`tailscale status` lists this machine. The scripts use its CLI to find the host on the tailnet
(on macOS they also look inside `Tailscale.app`).

**3. An auth key.** In the [admin console](https://login.tailscale.com/admin), open
**Settings**, then **Keys** ([direct link](https://login.tailscale.com/admin/settings/keys)),
and choose **Generate auth key**:

| Option | Set it to | Why |
|---|---|---|
| Description | `recess-lab` | to recognise it later |
| Reusable | **off** | a one-off key is spent by the host's first boot, so the copy left in the cloud's user data is worthless |
| Expiration | **1 day** | the shortest that covers `up`; an unused key dies on its own |
| Ephemeral | **off** | an ephemeral machine is removed when it goes offline, and a host reboot would drop it; `down` removes the host itself |
| Pre-approved | **on**, if your tailnet requires device approval | the host has no one to approve it |
| Tags | optional, e.g. `tag:recess-lab` | lets your access policy treat lab hosts apart; the tag must be in `tagOwners` first |

The console shows the key once: `tskey-auth-` followed by the secret. Copy it into your shell,
not into a file in a repository:

```sh
read -rs TAILSCALE_AUTHKEY && export TAILSCALE_AUTHKEY    # paste, then Enter
install/cloud/aws.sh up                                    # or azure.sh up
```

!!! note "An auth key, not an API access token"
    The same Keys page also makes **API access tokens** (`tskey-api-...`), which manage a
    tailnet through Tailscale's API. The scripts need none: a machine joins with an auth key,
    and `down` removes the host by logging it out (`tailscale logout` on the host). The scripts
    refuse a key that does not start with `tskey-auth-`.

`up` waits until the host is online in your tailnet (as `recess-lab`, or `LAB_NAME`), then goes
on over its tailnet address. With MagicDNS on (the default), `ssh admin@recess-lab` works from
any machine in your tailnet, and `aws.sh ssh` or `azure.sh ssh` opens the sign-in tunnel through
it.

**Where the key goes.** It travels in the instance's user data (AWS) or custom data (Azure),
which `cloud-init` reads at first boot. On AWS the user data stays readable through the
metadata service from the host; the lab's VMs cannot reach that service (see [What changes on a
cloud host](#what-changes-on-a-cloud-host)), and a one-off key has been spent by then anyway.

**Without Tailscale**, the scripts open port 22 to your address as the internet sees it, found
through `checkip.amazonaws.com`. Set `SSH_CIDR` to choose the range yourself (an office range,
a VPN's exit).

## AWS

```sh
install/cloud/aws.sh up              # ca-central-1 unless AWS_REGION says otherwise
```

`up` creates, all tagged `recess-lab=recess-lab`:

- a key pair from your public key, and a security group in the default VPC with no inbound
  rule (with Tailscale) or SSH from your address only;
- one `c7i.metal-24xl` on Debian's own Debian 13 AMI, with a 300 GB gp3 root volume (the lab's
  storage; Debian grows the filesystem at first boot), **no IAM role**, and the metadata service
  on IMDSv2 only with a hop limit of 1.

A metal instance takes 5 to 15 minutes to boot; `up` waits for SSH, installs `tmux`, and copies
`recess-up.sh` and your settings to the host. Then:

```sh
install/cloud/aws.sh ssh
# on the host:
tmux new -A -s recess ~/recess/install/recess-up.sh all
```

The `host` stage adds you to the `libvirt` group and asks you to sign in again: `exit`, run
`aws.sh ssh` again, and the same `tmux` line continues where it stopped. `aws.sh ssh` is also
the tunnel of [Signing in from your laptop](install.md#signing-in-from-your-laptop) (`-D 1080
-L 8000:localhost:8000`), so the browser part works as on your own host.

| Setting | Default | |
|---|---|---|
| `AWS_REGION` | `ca-central-1` | |
| `INSTANCE_TYPE` | `c7i.metal-24xl` | any x86_64 `.metal` type with 64 GiB or more |
| `SUBNET_ID` | the default VPC's choice | pin an availability zone that has the type, or use a VPC of your own |
| `DISK_GB` | `300` | |
| `LAB_NAME` | `recess-lab` | the tag, the key pair, the security group, the Provider's name |

Which metal types a region has:

```sh
aws ec2 describe-instance-type-offerings --location-type availability-zone \
  --filters Name=instance-type,Values='*.metal*' --query 'InstanceTypeOfferings[].[InstanceType,Location]' --output text
```

**If `up` fails with `InsufficientInstanceCapacity`**, the zone it picked has no metal free: set
`SUBNET_ID` to a subnet in another zone, or try another type.

**If `preflight` finds no `/dev/kvm`**, the kernel lacks the module: Debian's cloud kernel is
built for VMs. Install the generic one and reboot, then run the installer again:

```sh
sudo apt-get install -y linux-image-amd64 && sudo reboot
```

On a `.metal` instance `systemd-detect-virt --vm` answers `none`, so `preflight` treats it as
bare metal, which it is. `ALLOW_VIRTUALIZED_HOST` stays `false`.

## Azure

```sh
install/cloud/azure.sh up            # canadacentral unless LOCATION says otherwise
```

`up` creates a resource group named for the lab, tagged `recess-lab=recess-lab`, holding:

- one `Standard_D16s_v5` VM on `Debian:debian-13:13-gen2:latest`, with a 300 GB Premium SSD,
  security type `Standard`, **no managed identity**, and a public address;
- a network security group with no inbound rule (with Tailscale) or SSH from your address
  only.

`up` then checks that the VM has VT-x (a size without nested virtualisation fails here, not an
hour later), and copies the installer with `ALLOW_VIRTUALIZED_HOST=true` added to the settings.
Then, as on AWS:

```sh
install/cloud/azure.sh ssh
# on the host:
tmux new -A -s recess ~/recess/install/recess-up.sh all
```

| Setting | Default | |
|---|---|---|
| `LOCATION` | `canadacentral` | |
| `VM_SIZE` | `Standard_D16s_v5` | a Dv5 or Ev5 size (Intel, nested virtualisation); `Standard_E16s_v5` doubles the memory |
| `RESOURCE_GROUP` | `recess-lab` | `down` deletes it only when it carries the script's tag |
| `DISK_GB` | `300` | |
| `ADMIN_USER` | `recess` | |
| `LAB_NAME` | `recess-lab` | the VM, the tag, the Provider's name |

**What nesting costs.** The host is a VM, so the k0s node and every sandbox and gateway run one
level deeper than on metal. Sandboxes and gateways are fine. The `images` stage is the slow one:
when banlieue's imagebuilder boots an image under KVM to pre-lay it, that boot runs inside the
k0s node, two levels down. Expect it to take several times as long as on metal; if it times
out, run `install/recess-up.sh images` again: it applies the same objects and waits on the
build again.

**Security type `Standard`, not Trusted Launch.** Trusted Launch protects the host VM's own boot
chain, which the lab does not rely on (its VMs get their vTPMs from banlieue's swtpm), and not
every size offers it with nested virtualisation. If a policy on your subscription requires
Trusted Launch, use a subscription without it for the lab.

## What changes on a cloud host

`recess-up.sh` notices the cloud from the DMI (`preflight` prints `cloud: aws` or
`cloud: azure`) and changes one thing: the `host` stage installs `recess-cloud-guard.service`.
Its rules sit in the `raw` table, ahead of every other rule, and drop what the lab's VMs (on
`virbr0` and `br-up`) send to:

- `169.254.0.0/16`: the instance metadata service, which holds the instance's identity and, with
  a role, its credentials;
- on Azure, the WireServer's TCP ports 80 and 32526 at `168.63.129.16`, which provisions the
  host VM. Its port 53 stays open: on Azure that is the resolver the gateways use.

Sandboxes have no route anywhere already; the guard is for the k0s node and the gateways, whose
traffic leaves through the host's NAT. The scripts add two more layers: the host has no IAM role
or managed identity to steal, and on AWS a hop limit of 1 means a token request that crossed
the host's NAT is refused even if a rule were missing.

The gateways' resolver is the host's own upstream as before, skipping link-local addresses:
the VPC's resolver at the subnet's base plus two on AWS, `168.63.129.16` on Azure.

## Cost and cleanup

Both hosts bill by the second (AWS) or minute (Azure) while they run, the AWS metal instance
much more than the Azure VM; check the region's prices before `up`. Nothing the lab makes lives
outside the host, so stopping is deleting:

```sh
install/cloud/aws.sh down      # terminates the instance, deletes the security group and key pair
install/cloud/azure.sh down    # deletes the resource group and everything in it
```

`status` shows what exists. Every resource carries the tag `recess-lab=<LAB_NAME>`, so two labs
with different `LAB_NAME`s live side by side and come down separately.
