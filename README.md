# mprime image for Kubernetes

Container image for running [mprime](https://www.mersenne.org/download/) (Prime95 for Linux) in a
Kubernetes cluster. The companion `mprime-helmchart` deploys it.

- mprime lives in `/opt/mprime`; the working directory is `/mnt/mprime` (mount a volume there).
- Runs as uid/gid 1000 and works with a read-only root filesystem and all capabilities dropped.
- Extra arguments are passed to mprime. Output goes to stdout (`kubectl logs`).

## What the entrypoint does

On every start `entrypoint.sh` builds `/mnt/mprime/prime.txt` from the config mounted at
`/config/prime.txt` and from what this container can actually use (`autoconfig.sh`):

- **CPUs:** the process's allowed CPUs (cpuset) capped by the cgroup CPU limit. Hyperthreads are not counted.
- **Workers:** one per NUMA node that has usable cores, so a test never spans nodes. If the config sets
  `NumWorkers`, `CoresPerWorker` or `CoresPerTest`, those are used but clamped to what is available.
  Config containing `[Worker #n]` sections is left alone.
- **Memory:** capped at the container memory limit minus 500MB (mprime uses more than its `Memory` setting), but never below half the limit. If no `Memory` is configured, that cap is used.
- **Disk:** `WorkerDiskSpace` (mprime's temporary space for PRP proof residues, 12 GB per worker by default) is
  lowered so all workers fit on the work volume, keeping 600 MB for save files and proofs waiting to upload (`MPRIME_DISK_RESERVE_MB`).
- **Identity:** `ComputerID` comes from `MPRIME_COMPUTER_ID` (`{pod}`, `{node}`; max 20 characters), unless
  the config sets it. `ComputerGUID` and `[Internals]` are kept across restarts.
- **Resource changes:** every `MPRIME_RECHECK_SECONDS` (default 60) the usable CPUs/quota/memory are
  re-checked. If they changed (for example an in-place pod resize), mprime is stopped gracefully, so it
  writes its save files, and restarted with a matching config. The container does not restart.
- **Shutdown:** SIGTERM is forwarded to mprime, which saves and exits in about a second.

Note that mprime pins its threads to the first N cores it is allowed, so two CPU-limited pods
sharing a node would use the same cores. Run one pod per node (the chart does this by default),
or give the pods exclusive CPUs.

Environment: `MPRIME_WORKDIR`, `MPRIME_CONFIG`, `MPRIME_COMPUTER_ID`, `MPRIME_RECHECK_SECONDS`,
`POD_NAME`, `NODE_NAME`.

## Choosing the mprime version and architecture

Build args, per CPU architecture:

| Arg | Meaning |
| --- | --- |
| `MPRIME_SOURCE_AMD64` | http(s) URL, or the path of a `.tar.gz` inside the build context. It must unpack to a directory containing the `mprime` binary. Default: the official build below. |
| `MPRIME_SHA256_AMD64` | SHA-256 of that tarball (empty skips the check). **If you change the source, set this too.** |
| `MPRIME_SOURCE_ARM64`, `MPRIME_SHA256_ARM64` | Same for arm64. There is no official arm64 build, so arm64 builds fail until you give a source (e.g. the generic C implementation). |
| `MPRIME_VERSION`, `MPRIME_BUILD` | Only used to build the default amd64 URL. |

The default is 31.07 build 2 (`p95v3107b02`). Its SHA-256 was computed from the mirror's file;
mersenne.org lists SHA-256 only for its main download page's release (30.19).

An experimental amd64 build:

    tar czf exp.tar.gz -C path/to/build mprime
    docker build -t ghcr.io/<you>/mprime-kubernetes-image:exp \
      --build-arg MPRIME_SOURCE_AMD64=exp.tar.gz --build-arg MPRIME_SHA256_AMD64= .
    docker push ghcr.io/<you>/mprime-kubernetes-image:exp

Then deploy with the chart: `--set image.repository=... --set image.tag=exp`. Use a new tag per build
(or `image.pullPolicy=Always` and restart the pod), since nodes cache tags.

A multi-architecture image:

    docker buildx build --platform linux/amd64,linux/arm64 \
      --build-arg MPRIME_SOURCE_ARM64=https://example.org/mprime-arm64.tar.gz \
      --build-arg MPRIME_SHA256_ARM64=<sha256> -t <image> --push .

The image includes libgmp, libcurl and libhwloc, so dynamically linked source builds work. To support
another architecture, copy the `src-arm64` stage and its `case` branch in the Dockerfile.

## Versions and releases

Image tags are `<mprime version>b<build>-<revision>`: `31.07b02-1` is mprime 31.07 build 2, first image
revision. mprime builds can differ meaningfully even at the patch level, so deployments pin an exact tag;
there is no `:main`; the only floating tag is `latest`, below. A published tag is never rebuilt in place. If the same mprime build needs a
new image (entrypoint fix, base image update), release the next revision (`-2`, `-3`, ...).

The newest release also carries a floating `latest` tag, for people who just want the current mprime. Pin the
exact tag for anything where the build matters. Custom builds never get `latest`.

Keeping up with mprime: `update-mprime.yaml` runs daily and is fully automatic. It fetches two small directory
listings from www.mersenne.org and does nothing unless a newer build of the pinned major version exists (a
new major is a deliberate edit of `MPRIME_MAJOR`). If there is one, it downloads it, checks it against the
listing's file size, computes the SHA-256 pin, commits the new pins to a branch and runs CI on it. Only if CI passes
does it fast-forward the default branch, tag `v<version>b<build>-1` and publish the image (and `:latest`). A
failure anywhere publishes nothing. It needs permission to push to the default branch and push tags (if the
branch is protected, allow GitHub Actions to bypass it). You can also run it by hand under Actions.

Manual release (a plain rebuild such as a base image update, or when you edit the Dockerfile yourself):

1. For a new mprime build, edit the pinned `MPRIME_VERSION`, `MPRIME_BUILD` and `MPRIME_SHA256_AMD64` at the
   top of the `Dockerfile` (compute the checksum from the download), and merge it. For a plain rebuild, skip this.
2. Tag it and push the tag: `git tag v31.07b02-1 && git push origin v31.07b02-1`.

`release.yaml` runs CI, checks that the tag matches the version pinned in the Dockerfile
(`scripts/check-tag.sh`), and publishes exactly that one image tag. Then release a new chart version
that points at it (see the chart repo).

## Tests and CI

- `tests/run.sh`: unit tests for `autoconfig.sh` against fake sysfs/cgroup trees (multi-NUMA, SMT, cpuset,
  quota, memory, disk, identity). Only these can exercise multi-NUMA; development hardware had one node.
- `tests/tag.sh`, `tests/update.sh`: tests for the release-tag logic and for the update scripts, using saved copies
  of the mirror's pages (`tests/fixtures`).
- `tests/smoke.sh <image>`: starts the image as Kubernetes would, checks it runs, honours a CPU limit, and
  stops cleanly on SIGTERM.
- `ci.yaml` (pull requests, and weekly): hadolint, shellcheck, actionlint, unit tests, build without pushing,
  smoke test, Trivy scan. A failing weekly scan means a base image fix is available: release the next revision.
- `release.yaml`: on a `v*` tag, after CI passes, builds and pushes the tag described above. It builds arm64 as
  well when the repository variable `MPRIME_SOURCE_ARM64` (and `MPRIME_SHA256_ARM64`) is set. Run it manually
  (Actions > Run workflow) to build custom tarball URLs; those are pushed only under the tag you give, which
  may not look like a release tag.
- Dependabot updates the GitHub Actions and the base image weekly.
