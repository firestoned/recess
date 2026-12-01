<!--
Copyright (c) 2026 Erick Bourgeois, Recess
SPDX-License-Identifier: Apache-2.0
-->
# Security policy

## Where to report

Recess is documentation; the software it describes lives in its projects, and each takes
vulnerability reports privately through GitHub's private vulnerability reporting:

| Affected part | Report to |
| ------------- | --------- |
| VMs, pools, providers, hypervisor backends | [banlieue](https://github.com/firestoned/banlieue/security/advisories/new) |
| identity and tokens, the broker, claims, gateways, sealed credentials | [mediatore](https://github.com/firestoned/mediatore/security/advisories/new) |
| policies, their signed bundles and the checks against them | [notaio](https://github.com/firestoned/notaio/security/advisories/new) |
| the web UI and TUI | [Theatre](https://github.com/firestoned/theatre/security/advisories/new) |
| this guide (a page that would lead someone to deploy insecurely) | [Recess](https://github.com/firestoned/recess/security/advisories/new) |

When you cannot tell which project a problem belongs to, report it to Recess and the
maintainers will move it.

## Reporting a vulnerability

**Do not open a public issue for a suspected vulnerability.**

Report it privately to the project it affects, as above ("Report a vulnerability" on the
repository's Security tab).

Include, where possible, the affected project and version or commit, steps to reproduce or a
proof of concept, and the impact you believe it has.

Expect an acknowledgement within **3 business days** and a triage decision (accepted, needs
more information, or not a vulnerability) within **7**. Accepted reports get a fix or a
mitigation plan, and credit in the release notes unless you ask otherwise.

## Scope

For this repository: a page whose instructions, followed as written, would leave a deployment
open (a permission granted too widely, a credential exposed, a check skipped) is in scope.
Everything about the software itself belongs to its project.
