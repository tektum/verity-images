# Product

<!-- impeccable:product-schema 1 -->

## Platform

web

## Users

Primary: a platform engineer choosing a trusted base image. They need to find an image, judge its evidence, and copy a pinned pull command.

## Product Purpose

Verity publishes minimal Wolfi images and compatible patched upstream images with immutable digests, signatures, SPDX SBOMs, and build provenance. The site succeeds when a visitor finds an image and copies a digest-pinned pull command.

## Positioning

An image is published only with zero fixable vulnerabilities at publish time. A failed gate publishes nothing, known unfixable findings stay visible, and every claim ships with the commands to check it.

## Operating Context

Visitors use the catalog alongside a terminal, Dockerfiles, and deployment manifests. The Trust page explains the policy and verification steps.

## Capabilities and Constraints

- Two static pages with no build step: `site/index.html` and `site/trust.html`.
- Records come from the published `catalog.json`, rendered in the browser.
- Search, track filter, sort, record details, copy, and verification commands must keep working.
- Light and dark themes are required.
- Say `0 fixable at publish time`, never `0 CVE`.
- Say `SLSA Build L3 provenance`, with its existing scope: digests published through `publish.yaml`.
- FIPS flavors are `not CMVP validated`.
- No competitor mentions.

## Brand Commitments

The name is Verity Images. Verity is free, with no account and no paid tier. Tektum appears only as a quiet footer line. The current logo and visual style are not commitments.

## Evidence on Hand

`catalog.json` holds real records, digests, dates, and findings. There are no testimonials, customer logos, or usage figures; do not invent them.

## Product Principles

- Finding and copying a pinned reference comes first.
- Evidence sits next to the claim it supports.
- Limits are stated as plainly as strengths.

## Accessibility & Inclusion

WCAG 2.2 AA. Every task works by keyboard, with reduced motion, at 375px wide, and at 200% zoom.
