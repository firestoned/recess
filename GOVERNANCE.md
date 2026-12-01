<!--
Copyright (c) 2026 Erick Bourgeois, Recess
SPDX-License-Identifier: Apache-2.0
-->
# Governance

How Recess is run today, and how that changes as it grows.

## Mission

Recess is an agent sandbox platform: [banlieue](https://github.com/firestoned/banlieue),
[mediatore](https://github.com/firestoned/mediatore) and
[notaio](https://github.com/firestoned/notaio), with [Theatre](https://github.com/firestoned/theatre)
as the window onto it. This repository is the platform's guide: what each project does, how
they fit together, and what each is trusted with. Each project is governed in its own
repository; this document governs the guide.

## Roles

**Readers** use the guide and shape it through issues and feedback.

**Contributors** submit changes: code, docs, reviews, triage. Anyone can contribute; see
[CONTRIBUTING.md](CONTRIBUTING.md).

**Maintainers** are listed in [MAINTAINERS.md](MAINTAINERS.md). They review and merge pull
requests, cut releases, triage security reports under [SECURITY.md](SECURITY.md), and enforce
the [Code of Conduct](CODE_OF_CONDUCT.md). Review ownership by path is in
[`.github/CODEOWNERS`](.github/CODEOWNERS).

## How decisions are made

- **Day to day: lazy consensus.** A pull request that has passed CI and maintainer review
  merges unless a maintainer objects. Once there are two or more maintainers, a change needs
  approval from a maintainer other than its author.
- **Design: in the projects first.** The guide describes what the projects do. A change to how
  the platform works is proposed in the project concerned, as an ADR there; the guide follows
  once it lands.
- **When consensus fails: a vote.** Any maintainer may call one on the issue or pull request.
  It passes with a simple majority of all maintainers, open for at least five business days.
  With a single maintainer, that maintainer decides and records the reasoning in the pull
  request.
- **Changes to this document** need a two-thirds majority of maintainers.

## Becoming a maintainer

A contributor becomes a maintainer after several months of sustained, careful contributions
and reviews, and of working by the Code of Conduct. Any maintainer may nominate them; the
nomination passes with a two-thirds majority of the existing maintainers, and the new
maintainer is added to [MAINTAINERS.md](MAINTAINERS.md) and `.github/CODEOWNERS` in the same
pull request. A maintainer may step down at any time and becomes emeritus.

## Publishing

The site is published from `main` to GitHub Pages by CI on each merge. There are no releases:
the guide describes the projects' latest releases, and says so where a page depends on a
version.
