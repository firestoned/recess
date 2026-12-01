<!--
Copyright (c) 2026 Erick Bourgeois, Recess
SPDX-License-Identifier: Apache-2.0
-->
# Contributing to Recess

Thank you for helping. This page covers what every contribution needs, how a change gets in,
and how to build and preview the site.

By taking part you agree to follow the [Code of Conduct](CODE_OF_CONDUCT.md). Security issues
do **not** go in public issues or pull requests: report them privately as described in
[SECURITY.md](SECURITY.md).

## Every commit: sign-off (DCO) and signature

Recess uses the [Developer Certificate of Origin](https://developercertificate.org/) (DCO)
instead of a CLA. A sign-off certifies that you wrote the change, or otherwise have the right
to submit it under the project's [Apache-2.0 licence](LICENSE).

**Every commit needs both:**

1. **A `Signed-off-by:` trailer** matching the commit author (`git commit -s`).
2. **A cryptographic signature**, GPG or SSH (`git commit -S`). CI verifies signatures on
   every pull request, and a pull request with an unsigned commit cannot merge.

```sh
git commit -s -S -m "docs(request-flow): describe the change"
```

To fix commits that are missing either, rewrite your branch before pushing again:

```sh
git rebase --signoff -S origin/main
git push --force-with-lease
```

## Pull requests

- One logical change per pull request.
- [Conventional Commits](https://www.conventionalcommits.org/) for subjects
  (`docs(scope): …`, `fix(scope): …`), kept short, with the detail in the body.
- Say what changed and why, and which project's docs or source back it.
- Every file carries an SPDX header (`SPDX-License-Identifier: Apache-2.0`); CI enforces it.

## What belongs here, and what does not

Recess is the guide to the platform as a whole: how banlieue, mediatore and notaio fit
together, how one agent's run passes through them, and what each is trusted with. It
summarises and links; it does not copy.

- **Detail belongs to its project.** A CRD's fields, a controller's flags, an install guide:
  link to [banlieue](https://github.com/firestoned/banlieue),
  [mediatore](https://github.com/firestoned/mediatore),
  [notaio](https://github.com/firestoned/notaio) or
  [Theatre](https://github.com/firestoned/theatre), and fix the detail there.
- **Every claim has a source.** When a page says how a project behaves, the project's own docs
  or an ADR say so too; cite the ADR (`ADR-NNNN`) where one decides it. When the projects
  disagree, open an issue rather than picking one.
- **Never commit real infrastructure identifiers.** No real hostnames, IP addresses, user
  names or account IDs in pages, diagrams or commit messages: use placeholders (`example.com`,
  the RFC 5737 addresses).
- **No em-dashes in prose.** Use a colon, a comma, parentheses or a new sentence.

## Building and previewing

```sh
make docs        # build the site into docs/site (MkDocs Material, strict: a broken link fails)
make docs-serve  # the same, served with live reload at http://127.0.0.1:8000
make docs-media  # copy Theatre's demo recordings in, from a ../theatre checkout
```

CI (`.github/workflows/docs.yaml`) runs `make docs` on every pull request and publishes the
site to GitHub Pages on each merge to `main`.

## Getting help

Open a [GitHub issue](https://github.com/firestoned/recess/issues) for a page that is wrong,
unclear or missing, or a draft pull request to discuss a change. How decisions are made, and
how to become a maintainer, is in [GOVERNANCE.md](GOVERNANCE.md).
