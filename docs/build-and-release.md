# Build and Release Guide

[简体中文](build-and-release_zh.md) | English

This document targets **maintainers and advanced contributors**. It connects the full Nextalk pipeline from "edit one line of code" to "users can download an installable package": version management → local build → packaging → release → CI/CD.

> Just want to get a local build running? See the [Docker Cross-Distro Build Guide](docker-build-guide.md).
> Just want to install and use? See the [README](../README.md).

---


## v0.4.0 Release Notes for Maintainers

The app version is **0.4.0+1** and the addon version is **0.3.1**. Older numbers below illustrate version bumps; `version.yaml` remains authoritative.

- **Commit feature changes first**: `release.sh` only commits `version.yaml`, `README.md` and `README_zh.md`. Update both READMEs, architecture documentation, `CHANGELOG.md` and the GitHub Release body as part of release preparation.
- **Version synchronization**: the script does not update `pubspec.yaml` directly; CI synchronizes it during the build. Keep the repository copy consistent with the new version too.
- **SDK compatibility**: the release image uses Flutter 3.32.5. The audio dropdown uses `value`; the newer `initialValue` parameter is unavailable in that image.
- **RPM staging**: `build-pkg.sh` stages files under `%{_topdir}/BUILD/staging`. Copy from that fixed path because newer RPM versions rewrite `%{_builddir}`.
- **Completion**: script success means refs were pushed. Wait for Actions and verify both DEB/RPM attachments. Do not move an already published version tag; `current` can retry a failed build when no Release has been created.
- **Validation**: 862 tests passed and 6 were skipped; Docker build and packaging passed. Analysis still reports 88 existing issues, with no new ones, and exits nonzero. Clean-distribution installation testing remains outstanding. See the [changelog (Chinese)](../CHANGELOG.md).


## Pipeline at a Glance

A formal release takes code through the pipeline below. The left half is what maintainers do locally; the right half is what GitHub Actions does automatically after a tag is pushed.

```mermaid
flowchart TD
    subgraph local["Local (manual)"]
        A[Edit version.yaml<br/>or bump via release.sh] --> B[sync-version<br/>syncs version to pubspec.yaml]
        B --> C[flutter build linux<br/>+ cmake/make plugin]
        C --> D[build-pkg.sh<br/>package DEB/RPM]
    end

    subgraph release["release.sh (one command)"]
        E[Update version.yaml] --> F[git commit] --> G[git push main] --> H[git tag v*<br/>git push tag]
    end

    subgraph ci["GitHub Actions (automatic)"]
        I[tag v* triggers release.yml] --> J[Pull builder image<br/>ghcr.io]
        J --> K[Build in container<br/>Flutter + plugin]
        K --> L[build-pkg.sh<br/>--skip-build]
        L --> M[Upload artifacts<br/>install tests per distro]
        I --> N[Desktop compatibility tests]
        M --> O[Create GitHub Release<br/>only if everything passes]
        N --> O
    end

    H -.triggers.-> I
    style local fill:#e3f2fd
    style release fill:#fff3e0
    style ci fill:#e8f5e9
```

**Two paths, one set of scripts:**

- **Local manual** (`build → build-pkg.sh`): for development verification and ad-hoc packages.
- **CI automatic** (`release.sh` tags → `release.yml`): the path for formal releases; artifacts are attached to the GitHub Release directly.

Key design: the `build-pkg.sh` that runs in CI is the *same* script used locally, just with `--skip-build` added (reusing artifacts already built in the container). **Packaging logic lives in one place — there is no separate local vs. CI copy.**

---

## 1. Version Management

### Single Source of Truth: `version.yaml`

All version numbers flow from this one file. The app and plugin versions are **managed independently**:

```yaml
# Nextalk version configuration
app_version: "0.2.8"    # Flutter app version (user-visible, determines package name)
app_build: 1            # Build number (combined into 0.2.8-1 at packaging time)
addon_version: "0.3.0"  # Fcitx5 plugin version (evolves independently)
```

Why split app and plugin versions? The plugin (C++ IPC protocol layer) rarely changes once stable, while the app (Flutter UI + ASR) iterates frequently. Splitting them avoids "bumping the plugin version just because a UI label changed."

### How the Version Propagates

`version.yaml` isn't decorative — `sync-version` injects it into the actual build outputs:

```mermaid
flowchart LR
    V["version.yaml<br/>app_version: 0.2.8<br/>app_build: 1"]
    V -->|sync-version| P["pubspec.yaml<br/>version: 0.2.8+1"]
    V -->|read by build-pkg.sh| PKG["package version<br/>0.2.8-1"]
    P -->|--dart-define| APP["runtime APP_VERSION<br/>(nextalk --version)"]
    PKG --> DEB["nextalk_0.2.8-1_amd64.deb"]
    PKG --> RPM["nextalk-0.2.8-1.x86_64.rpm"]
```

- **`sync-version`** (a Makefile target, run automatically before `build-flutter`): writes `app_version+app_build` into the `version:` field of `voice_capsule/pubspec.yaml`. You **almost never edit pubspec.yaml by hand.**
- **`--dart-define=APP_VERSION`**: `build-pkg.sh` injects the version into the Dart runtime at build time; `nextalk --version` reads exactly this.
- **`build-pkg.sh`** independently reads `app_version`/`app_build` from `version.yaml` and forms the package version `0.2.8-1` (DEB) or splits it into `Version=0.2.8 Release=1` (RPM).

> ⚠️ **Mind the version separator**: Flutter/pubspec uses `+` (`0.2.8+1`); Debian/RPM packages use `-` (`0.2.8-1`). The CI `Extract version` step performs the `+ → -` conversion explicitly.

### View and Bump the Version

```bash
make version                 # print current version
./scripts/release.sh patch   # bump patch 0.2.8 → 0.2.9 (see next section)
```

Bumping follows [Semantic Versioning](https://semver.org/): `major.minor.patch`.

---

## 2. Local Build

Three build methods, choose by scenario:

| Method | Command | When to use |
|--------|---------|-------------|
| Local direct build | `make build` | Daily dev, your machine is the target system |
| Docker build | `make docker-build` | **Before release**, for cross-distro compatibility (see [Docker Guide](docker-build-guide.md)) |
| Packaging build | `make package` | Build + package in one step |

### Local Direct Build

```bash
make build            # build everything (Flutter client + Fcitx5 plugin)
make build-flutter    # Flutter client only (auto-runs sync-version first)
make build-addon      # Fcitx5 plugin only
```

Artifact paths:

| Component | Path |
|-----------|------|
| Flutter app | `voice_capsule/build/linux/x64/release/bundle/` |
| Fcitx5 plugin | `addons/fcitx5/build/libnextalk.so` |

### Why Releases Use the Docker Build

Binaries compiled on newer systems (Ubuntu 24.04, Fedora 40+) depend on newer GLib symbols (e.g. `g_once_init_enter_pointer`) and fail to run on older systems. The Docker build is based on Ubuntu 22.04, so its output is backward-compatible. **Always use the Docker build for formal releases** — that's what CI does. See the [Docker Cross-Distro Build Guide](docker-build-guide.md).

---

## 3. Packaging (DEB / RPM / Arch)

`scripts/build-pkg.sh` turns build artifacts into system installation packages.

### Usage

```bash
./scripts/build-pkg.sh --deb           # DEB only (Debian/Ubuntu)
./scripts/build-pkg.sh --rpm           # RPM only (Fedora/CentOS/RHEL)
./scripts/build-pkg.sh --arch          # Arch only (makepkg; uses the archlinux:base-devel container on non-Arch hosts)
./scripts/build-pkg.sh --all           # all three
./scripts/build-pkg.sh --all --rebuild # force rebuild, then package
```

| Option | Description |
|--------|-------------|
| `--deb` / `--rpm` / `--arch` / `--all` | target package format |
| `--clean` | clean the staging directory and exit |
| `--rebuild` | ignore existing artifacts and force a rebuild |
| `--skip-build` | **skip building**, package existing artifacts directly (used by CI and the "Docker build + local package" combo) |

Artifacts land in `dist/`:

```
dist/nextalk_0.2.8-1_amd64.deb
dist/nextalk-0.2.8-1.x86_64.rpm
dist/nextalk-0.2.8-1-x86_64.pkg.tar.zst
```

### Packaging Templates

Package metadata comes from templates under `packaging/`. `build-pkg.sh` uses `sed` to replace placeholders like `{{VERSION}}` and `{{INSTALLED_SIZE}}` with real values:

```
packaging/
├── deb/
│   ├── control.template   # dependencies, maintainer, description
│   ├── postinst           # post-install script (restarts Fcitx5 to load the plugin)
│   ├── prerm              # pre-removal script
│   └── nextalk.desktop    # desktop entry
├── rpm/
│   └── nextalk.spec.template
└── arch/
    ├── PKGBUILD.template  # release-page Arch package (wraps prebuilt artifacts)
    └── nextalk.install    # pacman install hooks
```

Edit these templates — not the script — when changing dependencies, the description, or install hooks.

### Recommended Release Build Workflow

To produce a distributable, cross-distro-compatible package locally:

```bash
# 0. Before the first build, download llama-server (used by polishing and translation)
./scripts/fetch-llama.sh

# 1. Docker build (guarantees compatibility)
./scripts/docker-build.sh --clean

# 2. Package by reusing artifacts (skip the redundant build)
./scripts/build-pkg.sh --all --skip-build
```

Or do it in one step with Docker:

```bash
make docker-package-all   # build in container + package DEB/RPM
```

---

## 4. Release (release.sh)

`scripts/release.sh` is the **single entry point for triggering a formal release**. It doesn't build anything itself — it "updates the version → commits → tags → pushes", using the tag push as the signal handed off to CI.

### Usage

```bash
./scripts/release.sh [current|patch|minor|major] ["commit message"]
```

| Argument | Behavior |
|----------|----------|
| `current` | release with the current version in `version.yaml`, **no bump** (for re-releases / re-tagging) |
| `patch` | `0.2.8 → 0.2.9` |
| `minor` | `0.2.8 → 0.3.0` |
| `major` | `0.2.8 → 1.0.0` |

Makefile shortcuts:

```bash
make release MSG="release notes"        # = release.sh current
make release-patch MSG="fix cold start" # = release.sh patch
make release-minor MSG="add engine switch"
make release-major MSG="architecture rewrite"
```

### Internal Flow

```mermaid
sequenceDiagram
    participant U as Maintainer
    participant R as release.sh
    participant G as Git/GitHub
    participant CI as GitHub Actions

    U->>R: ./scripts/release.sh patch "fix xxx"
    R->>R: check working tree is clean (ask if dirty)
    R->>U: Confirm release v0.2.9? (y/N)
    U->>R: y
    R->>R: [1/4] update version.yaml (bump mode), sync README install command versions
    R->>G: [2/4] git commit -m "chore: bump version to v0.2.9"
    R->>G: [3/4] git push origin main
    R->>G: [4/4] git tag v0.2.9 + git push tag
    G-->>CI: tag v* triggers release.yml
    CI->>CI: build + package + create Release
```

**Four steps**:
1. **Update the version** (only for `patch/minor/major`; `current` skips this)
2. **Commit changes** — commit message is `chore: bump version to vX.Y.Z`, with your note appended
3. **Push main**
4. **Tag and push** — this step is the signal that triggers CI

> The script only runs on `main`, and refuses if local `main` is behind the remote. Run `git pull` first.

> ⚠️ The script checks whether the working tree is clean before releasing. It prompts for confirmation on uncommitted changes — don't blindly hit enter on a dirty tree.

### A Typical Release

```bash
# ensure you're on main, tree is clean, changes are merged
git checkout main && git pull

# bump patch and release, triggering CI to produce packages
./scripts/release.sh patch "fix model download timeout on weak networks"

# then watch CI in GitHub Actions; artifacts auto-attach to the Release page
```

---

## 5. CI/CD (GitHub Actions)

Three workflows, each with a distinct job:

| Workflow | Trigger | Responsibility |
|----------|---------|----------------|
| `docker.yml` | `docker/**` changes pushed to main | build the builder image and push to `ghcr.io` |
| `release.yml` | push a `v*` tag (or manual) | build and package using the builder image, then publish a Release once all tests pass |
| `compatibility.yml` | PRs, pushes to main, weekly schedule, and called by `release.yml` | Flutter tests (development and release SDK versions), static analysis, script tests and desktop compatibility tests |

### The builder image (docker.yml)

Release builds depend on a **pre-built build-environment image** `ghcr.io/<owner>/nextalk-builder:u22` (Ubuntu 22.04 + Flutter + Fcitx5 dev libraries). It only rebuilds and pushes when the `docker/` directory changes, so at release time CI just pulls the ready-made image, saving the time of reinstalling the toolchain each run.

`release.yml` pulls the image by a pinned digest and does not follow the `u22` tag. After the image is rebuilt, update `BUILDER_IMAGE` in `release.yml` to the new digest, otherwise releases keep using the old image. Actions are pinned to commits too.

```mermaid
flowchart LR
    A[docker/ change push main] --> B[docker.yml triggers]
    B --> C[docker buildx build]
    C --> D["push ghcr.io/.../nextalk-builder:u22"]
    D -.pulled by release.yml.-> E[reused by release build]
```

### The release pipeline (release.yml)

After a `v*` tag is pushed, `release.yml` checks that the tag matches `version.yaml`, then runs the compatibility tests alongside the build below:

```mermaid
flowchart TD
    T[push tag v*] --> V[check tag against version.yaml]
    V --> L1[log in to ghcr.io]
    V --> C[compatibility.yml<br/>full test run]
    L1 --> L2[pull builder image by digest<br/>fail if missing]
    L2 --> L3[in container: sync-version<br/>+ flutter build + cmake/make plugin]
    L3 --> L4[install packaging deps<br/>dpkg-dev rpm imagemagick]
    L4 --> L5[Extract version<br/>pubspec version + → -]
    L5 --> L6["build-pkg.sh --deb/--rpm/--arch --skip-build"]
    L6 --> L7[upload artifacts<br/>deb / rpm / pkg.tar.zst, 30-day retention]
    L7 --> I["install tests<br/>Debian 12/13, Ubuntu 24.04, Fedora 43, Arch"]
    I --> L8["create GitHub Release<br/>generate_release_notes: true"]
    C --> L8
```

Key points:

- **Released only when tests pass**: if the compatibility tests, the build or any install test fails, no Release is created. Install tests install, start and remove the package in a clean container, see `scripts/test/test-package-install.sh`.
- **`--skip-build`**: the container has already built the artifacts, so the packaging step reuses them instead of recompiling.
- **Version injection**: CI runs the `sync-version` logic itself inside the container (syncing `version.yaml` to pubspec), keeping CI and local versions consistent.
- **Pre-release detection**: when a tag contains `-alpha` / `-beta` / `-rc` it's automatically marked as a prerelease. So to ship a preview, just tag `v0.3.0-rc1`.
- **Release notes**: `generate_release_notes: true` auto-generates change notes from the commits/PRs between two tags.
- **Manual dispatch**: `release.yml` supports `workflow_dispatch`, so it can run without a tag to build and test only. To publish a Release, run it on a `v*` tag with `create_release` checked.

### Permission Requirements

- In `release.yml`, only the release job has `contents: write` (create Release); the build job uses `packages: read` (pull image).
- `docker.yml` needs `packages: write` (push image).
- Both use the built-in `GITHUB_TOKEN`; no extra secret configuration required.

---

## 6. Release Checklist

Before shipping a version, confirm each item:

- [ ] Code merged into `main`; `make test` and `make analyze` pass
- [ ] `README` / `CHANGELOG` (if any) updated for user-facing changes
- [ ] `app_version` bump in `version.yaml` matches semantic versioning
- [ ] Working tree is clean (`git status` shows nothing left over)
- [ ] Run `./scripts/release.sh <patch|minor|major> "notes"`
- [ ] Watch `release.yml` pass in [GitHub Actions](https://github.com/gonewx/nextalk/actions)
- [ ] Check the DEB/RPM/Arch artifacts and auto-generated release notes on the Release page
- [ ] Verify installation on a clean target distro: `sudo apt install ./package` / `sudo dnf install ./package` / `sudo pacman -U package`

---

## Appendix: Command Cheat Sheet

| Goal | Command |
|------|---------|
| Show current version | `make version` |
| Local build everything | `make build` |
| Docker build (cross-distro) | `make docker-build` |
| Local package DEB+RPM | `./scripts/build-pkg.sh --all` |
| Docker build + package | `make docker-package-all` |
| Package by reusing artifacts | `./scripts/build-pkg.sh --all --skip-build` |
| Bump patch and release | `./scripts/release.sh patch "notes"` |
| Re-release with current version | `./scripts/release.sh current "notes"` |

---

**Related documents:**

- [Docker Cross-Distro Build Guide](docker-build-guide.md) — build environment details
- [Architecture](architecture.md) — system design
- [Development Pitfalls](development-pitfalls.md) — lessons learned
