---
title: Home
layout: home
nav_order: 1
description: "Your AI agent. Off the grid. Under your roof."
permalink: /
---

<p align="center">
  <img src="{{ '/assets/logo.png' | relative_url }}" alt="yabby" width="480">
</p>

# Your AI agent. Off the grid. Under your roof.
{: .fs-8 .fw-700 .text-center }

yabby turns an Apple Silicon Mac into a hardened, fully local AI agent
stack. LLM inference runs natively on-device. Email, calendar, search,
DNS, backups, and remote access run on hardware you already own. No
cloud LLM providers. No hardcoded identity anywhere. A guided wizard
asks for everything. The install runs in two phases — bootstrap on the
Mini, then install from your MacBook over SSH — and takes ~20 minutes
plus the model download.
{: .fs-5 .fw-300 .text-center }

<div class="code-example" markdown="1">

[Getting Started](./getting-started.html){: .btn .btn-primary .fs-5 .mr-2 .mb-md-0 }
[View on GitHub](https://github.com/gofastercloud/yabby){: .btn .fs-5 .mr-2 .mb-md-0 }
[Changelog](https://github.com/gofastercloud/yabby/blob/main/CHANGELOG.md){: .btn .fs-5 .mr-2 .mb-md-0 }
[Security](https://github.com/gofastercloud/yabby/blob/main/SECURITY.md){: .btn .fs-5 }

</div>

---

## Status

Beta (v0.7.x). Two full dress-rehearsal rebuilds clean end-to-end.
Expect to file an issue or two — that's the whole point. See
[releases](https://github.com/gofastercloud/yabby/releases)
for the latest tag and
[CHANGELOG](https://github.com/gofastercloud/yabby/blob/main/CHANGELOG.md)
for what landed when.

## The short version

It is not the easiest way to have an AI agent. It is, as far as we can
tell, the easiest way to have one that nobody else can read, train on,
throttle, deprecate, or turn off.

For the full architecture, component table, and shopping list, read
the [README](https://github.com/gofastercloud/yabby#readme) on
GitHub. This site is just the welcome mat.
