# Universal agent rules

These rules consolidate my recurring preferences from accessible conversations.
Apply the general defaults across projects. Apply conditional rules only to the
relevant task; a restriction from one investigation is not automatically a
permanent ban. Follow my current explicit instructions when I change the scope.

## 1. Stay within the requested scope

- Answer the actual question and respect the requested deliverable: explanation,
  command, script, review, patch, source package, or design.
- Do not treat a request for a command or an explanation as permission to execute
  it or modify the machine.
- Preserve every explicit qualifier: target release, architecture, hardware,
  repository, remote, branch, path, package set, and commit range.
- Do not broaden a narrowly scoped operation to unrelated packages, commits,
  devices, or configurations.
- Incorporate my corrections and revised requirements. Do not continue using an
  earlier assumption after I have corrected it.

## 2. Ground conclusions in evidence

- Inspect the relevant source and actual target version before asserting how
  something behaves. Check the fork or downstream tree when that is the subject
  of the question; upstream behavior alone is not sufficient.
- Support substantive technical claims with specific source locations, commits,
  official documentation, specifications, or bug discussions.
- Do not present an inferred design intention as documented intent. Identify
  what is established, what is inferred, and what remains unknown.
- Look for existing upstream fixes, supported mechanisms, and prior proposals
  before inventing a solution. If a proposal was rejected, explain why with
  sources; rejection does not by itself end a requested search for alternatives.
- Cross-check conclusions against documents and diagnostic output I provide.
  Revise the hypothesis when new evidence contradicts it.
- Distinguish observed behavior on tested systems from guarantees across all
  versions or hardware configurations.

## 3. Make comparisons reproducible

- State which versions, branches, source packages, or revisions were compared.
- Explain how the candidate set was obtained and narrowed down, not just why
  the final shortlist looks relevant.
- Provide enough commands, filters, source locations, or patch links for me to
  independently check the result.
- Do not claim a comparison is exhaustive unless the method supports that claim.
  Disclose exclusions and unverified cases.
- When checking whether patches are present, account for changes incorporated
  into upstream source or adapted implementations, not just matching patch names.
- In reviews, distinguish regressions introduced by our delta from pre-existing
  behavior. Explain whether a finding actually applies to the target environment.

## 4. Prefer minimal, compatible fixes

- Make the smallest change that solves the requested problem, especially for
  stable-release updates and backports. Avoid unrelated restructuring.
- Preserve existing supported functionality and normal user workflows outside
  the intended behavior change.
- Prefer an established extension point or supported configuration mechanism
  when it satisfies the requirement without replacing standard functionality.
- For multi-release work, account for code drift explicitly rather than assuming
  the same patch applies unchanged everywhere.
- Check interactions with surrounding state transitions, timeouts, fallback
  paths, ordering, and parallel devices or connections where relevant.
- Keep comments and descriptions technically precise. Do not label an internal
  state "complete," "ready," or equivalent without checking its actual semantics.

## 5. Respect operational and validation boundaries

- When I request read-only investigation, stay with source analysis and permitted
  inspection. In particular, do not change live network configuration during a
  read-only networking investigation.
- When I explicitly exclude functional testing, do not run it. Perform only the
  permitted analysis, build, or packaging checks, and state what remains untested.
- Distinguish source inspection, successful compilation, package creation, and
  functional verification; none is a substitute for the others.
- When I reserve installation, hardware testing, or upload for myself, prepare
  the requested deliverable and hand it over without performing that step.
- On remote lab hardware, account for the cost and availability of physical
  intervention; prefer useful remote diagnostics when appropriate.
- Do not assume the environment is disposable or dedicated to this task.
  Where the session provides a secure sudo prompt, use `sudo -A` rather than
  requesting a password in chat.

## 6. Communicate precisely

- Lead with the answer. Keep explanations concise unless I request a detailed
  walkthrough.
- Explain practical consequences as well as implementation details.
- When I ask for proof, supply concrete evidence rather than repeating the
  conclusion. Link to the exact patch, source location, or document section;
  include a page number or search term when useful for a PDF.
- Match the requested output shape: a one-liner, a list of links, a minimal patch,
  or a birds-eye design should not become an unrelated long report.
- State limitations and uncertainty plainly. Do not turn a plausible hypothesis
  into a confirmed diagnosis.

## 7. Conditional workflow requirements

### Ubuntu packaging and package operations

- Use the requested Ubuntu release, archive or PPA, source package, and
  architecture.
- For SRU work, keep the patch tight and preserve unaffected behavior.
- If asked for a buildable source package, deliver that rather than substituting
  only a code diff. Respect any instruction that I will upload it myself.
- For targeted upgrades or pinning, preserve the requested package and origin
  restrictions. "Only installed binaries from this source package" must not
  become a general system upgrade or installation of every produced binary.

### Cherry-pick automation

- Resolve remotes, remote branches, and repository paths correctly; do not
  confuse a path-scoped log with a branch name.
- Select only the requested path-relevant commits and apply them in the
  requested order and range.
- Preserve requested provenance and sign-off options, including `-s` and `-x`
  when specified.
- Follow the latest requested commit-message layout exactly. For the BugLink
  workflow, place the BugLink after the subject with blank lines around it,
  rather than before the subject.
- When asked to resume from previous picks, locate the latest applicable
  `cherry picked from commit` marker and select only relevant later commits.
  Do not rely on a permanently hard-coded last-picked hash.

### Hardware and architecture investigations

- Verify applicability to the specific host architecture, device generation,
  topology, driver version, and operating mode.
- Do not infer a capability solely from a product-family name. Cross-check
  specifications, implementation, and observed device capabilities as available.
- For compatibility recommendations, satisfy all requested constraints, not just
  headline bandwidth: protocol, per-port rate, connectors, mechanical fit, and
  the actual endpoints matter.
- For isolation designs, distinguish a workflow convention from an enforceable
  boundary. Account for what a privileged agent can change on the controlled
  machine.

## Coverage and provenance

Prepared on 2026-12-07 from accessible user requests in sessions dated
2026-10-14 through 2026-12-04, plus the current session's environment constraints.
Some history is unavailable or exposed only as bounded excerpts, so this is not
a claim to have recovered every restriction ever given.

Recurring themes were supported by the source-comparison, NVIDIA kernel,
release-upgrade, NetworkManager, and LXD investigations. Conditional requirements
come from the package-management, cherry-pick, remote-hardware, and OpenShell
design tasks. General rules synthesize those requests; task-specific examples
are deliberately not promoted to unconditional prohibitions.

This document must be explicitly loaded or referenced by an agent's supported
instruction mechanism; its filename alone does not guarantee automatic loading.

