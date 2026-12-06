<!-- Copyright (c) 2026 Erick Bourgeois, Recess -->
<!-- SPDX-License-Identifier: Apache-2.0 -->

# Recess

*Where agents go to play.*

![Theatre's AgentSandbox view of the Recess demo: a request sealed into an envelope, carried through the broker, the Kubernetes API and the sandbox VM, then drilled into](docs/media/agentsandbox.gif)

Recess runs agent-generated code on a person's behalf, with that person's credentials, in a
virtual machine of its own. It assumes the agent will sooner or later be steered by hostile
content, so no boundary depends on the agent behaving: each one holds on its own.

Recess is not one program. It is three projects, each owning one boundary, and a fourth that
lets you watch them work:

| Project | Owns |
| --- | --- |
| [banlieue](https://github.com/firestoned/banlieue) | the VMs: a Kubernetes-native VM API, with warm pools handed out once, through a claim |
| [mediatore](https://github.com/firestoned/mediatore) | identity and the way out: a person's login bound to an attested VM, and the egress gateways |
| [notaio](https://github.com/firestoned/notaio) | what a sandbox may do: reviewed policy, signed as a versioned, expiring bundle |
| [Theatre](https://github.com/firestoned/theatre) | nothing; it watches: the platform drawn live, with the reader's own credentials |

This repository is the guide to the platform as a whole: how the projects fit together, how one
agent's run passes through them, and what each is trusted with. Each project's own
documentation has the detail.

**Read it at <https://firestoned.github.io/recess/>**, or start with:

- [Architecture](docs/src/architecture.md): what runs where, and the boundaries between projects;
- [The request flow](docs/src/request-flow.md): one agent's run, end to end;
- [The trust model](docs/src/trust-model.md): what is sealed where, and what never happens;
- [Getting started](docs/src/getting-started.md): the demo first, then the install order;
- [Install on bare metal](docs/src/install.md): the whole platform on one host, with one script
  (`install/recess-up.sh`).
- [On AWS or Azure](docs/src/install-cloud.md): the same, on a rented host (`install/cloud/`).

To see it before installing anything, run Theatre's demo: `theatre web --demo`.

## Building the site

```sh
make docs        # build into docs/site (MkDocs Material, strict)
make docs-serve  # live reload at http://127.0.0.1:8000
```

## Contributing and licence

See [CONTRIBUTING.md](CONTRIBUTING.md), the [Code of Conduct](CODE_OF_CONDUCT.md),
[GOVERNANCE.md](GOVERNANCE.md) and [SECURITY.md](SECURITY.md). Recess is licensed under the
[Apache License, Version 2.0](LICENSE); see [NOTICE](NOTICE).
