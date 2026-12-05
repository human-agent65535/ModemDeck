# 0001 — Installer failure on an existing deployment stops in place

- Status: Accepted
- Date: 2026-12-05

## Context

Through v1.27.1, `install.sh` tried to roll an existing deployment back when a
selective update failed, and treated a partially present deployment as a first
install, whose failure cleanup removes the whole Compose project. Making the
rollback trustworthy required restoring containers, image tags, `.env`, and the
Updater's installed-version record consistently; each attempt added mechanisms
and produced new failure modes.

## Decision

On an existing deployment the installer operates only on the services planned
for this run. If a step fails it stops: no project-level `down`, no automatic
rollback, rebuild, or restart of other services. It reports each service's
state (replaced, still running, stopped, or unknown), the checkout version, the
Updater's installed version, and the `.env` state, and exits non-zero. A
failure before any change reports only its cause.

A deployment counts as existing when the Compose project that the run would
operate on contains any container. Only an empty project takes the first-install
path, which keeps its failure cleanup.

## Consequences

- After a failed update the target service may be down, or old and new
  versions may run side by side, until an operator acts on the report.
- Services the run did not plan to change are never touched, including
  user-added services in the same Compose project.
- Rollback image retention, temporary tags, environment backups, and
  post-rollback verification no longer exist and must not be reintroduced
  piecemeal; a different failure policy needs a new decision record.
