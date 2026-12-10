#!/usr/bin/env bash
#
# install.sh — download and install a prebuilt atago release binary.
#
# Runs as a composite-action step on GitHub-hosted runners (Linux, macOS,
# Windows). On Windows it executes under Git Bash, so it relies only on tools
# that ship with every runner (bash, curl, tar, and either unzip or PowerShell).
#
# Release artifacts are produced by atago's goreleaser config, e.g.:
#   atago_0.1.0_linux_amd64.tar.gz
#   atago_0.1.0_darwin_arm64.tar.gz
#   atago_0.1.0_windows_amd64.zip
#   checksums.txt
set -euo pipefail

readonly OWNER="nao1215"
readonly REPO="atago"
readonly BINARY="atago"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
log() { printf '%s\n' "==> $*"; }
die() { printf '%s\n' "ERROR: $*" >&2; exit 1; }

# Emit a GitHub Actions step output when running in Actions; harmless locally.
set_output() {
  local name="$1" value="$2"
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    printf '%s=%s\n' "$name" "$value" >>"$GITHUB_OUTPUT"
  fi
}

# Convert a path to the runner's native form before handing it to Windows
# programs: $GITHUB_PATH and PowerShell's Expand-Archive. On Windows the script
# runs under Git Bash, so a POSIX path like /c/foo would not resolve outside
# it; cygpath rewrites it to C:\foo.
to_github_path() {
  local dir="$1"
  if [ "${OS:-}" = "windows" ] && command -v cygpath >/dev/null 2>&1; then
    cygpath -w "$dir"
  else
    printf '%s' "$dir"
  fi
}

# curl wrapper that adds the GitHub token when available. Branching avoids
# expanding a possibly-empty array under `set -u` on older bash (macOS 3.2).
# Five retries without --retry-delay back off 1, 2, 4, 8 and 16 seconds: the
# release asset host has returned 504 for longer than the earlier three tries
# two seconds apart, failing a job on a download that worked a minute later.
gh_curl() {
  if [ -n "${INPUT_GITHUB_TOKEN:-}" ]; then
    curl --fail --silent --show-error --location --retry 5 \
      -H "X-GitHub-Api-Version: 2022-11-28" \
      -H "Authorization: Bearer ${INPUT_GITHUB_TOKEN}" "$@"
  else
    curl --fail --silent --show-error --location --retry 5 \
      -H "X-GitHub-Api-Version: 2022-11-28" "$@"
  fi
}

extract_tag_name() {
  local body="$1" after
  case "$body" in
    *'"tag_name"'*)
      after="${body#*\"tag_name\"}"
      after="${after#*:}"
      after="${after#*\"}"
      printf '%s' "${after%%\"*}"
      ;;
    *)
      printf ''
      ;;
  esac
}

# ---------------------------------------------------------------------------
# Resolve OS / architecture into goreleaser's naming.
# ---------------------------------------------------------------------------
detect_platform() {
  case "${RUNNER_OS:-}" in
    Linux)   OS="linux"   ; EXT="tar.gz" ; BIN_SUFFIX=""     ;;
    macOS)   OS="darwin"  ; EXT="tar.gz" ; BIN_SUFFIX=""     ;;
    Windows) OS="windows" ; EXT="zip"    ; BIN_SUFFIX=".exe" ;;
    *) die "unsupported runner OS: '${RUNNER_OS:-}' (expected Linux, macOS, or Windows)" ;;
  esac

  case "${RUNNER_ARCH:-}" in
    X64|x86_64|amd64) ARCH="amd64" ;;
    ARM64|aarch64)    ARCH="arm64" ;;
    *) die "unsupported runner architecture: '${RUNNER_ARCH:-}' (expected X64 or ARM64)" ;;
  esac
}

# ---------------------------------------------------------------------------
# Resolve the release tag (handles "latest", "v0.1.0" and "0.1.0").
# Sets TAG (with leading v) and NUM_VERSION (without leading v).
# ---------------------------------------------------------------------------
resolve_version() {
  local requested="${INPUT_VERSION:-latest}"
  requested="$(printf '%s' "$requested" | tr -d '[:space:]')"

  if [ -z "$requested" ] || [ "$requested" = "latest" ]; then
    log "Resolving latest atago release..."
    local body tag
    body="$(gh_curl "https://api.github.com/repos/${OWNER}/${REPO}/releases/latest")" \
      || die "failed to query the latest release from the GitHub API"
    # Extract tag_name without depending on jq.
    tag="$(extract_tag_name "$body")"
    [ -n "$tag" ] || die "could not determine the latest release tag (has atago been released yet?)"
    requested="$tag"
  fi

  # Normalize: TAG keeps the leading v, NUM_VERSION drops it.
  local num="${requested#v}"

  # atago tags are vMAJOR.MINOR.PATCH with an optional pre-release or build
  # suffix. Anything else (vv0.1.0, V0.1.0, Latest, 0.1) would otherwise be
  # turned into a tag that only fails later as a 404 for an asset nobody asked
  # for, and must not put arbitrary text into the download URL.
  local semver='^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$'
  [[ "$num" =~ $semver ]] \
    || die "invalid version '${INPUT_VERSION:-}': expected \"latest\", vX.Y.Z or X.Y.Z (for example v0.1.0)"

  TAG="v${num}"
  NUM_VERSION="$num"
}

# ---------------------------------------------------------------------------
# Verify the archive against checksums.txt (SHA-256).
# ---------------------------------------------------------------------------
sha256_of() {
  local file="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$file" | awk '{print $1}'
  elif command -v certutil >/dev/null 2>&1; then
    # Windows fallback: certutil prints the hash on the second line.
    certutil -hashfile "$file" SHA256 | sed -n '2p' | tr -d '[:space:]'
  else
    return 1
  fi
}

verify_checksum() {
  local archive="$1" checksums="$2" name="$3"
  local expected actual
  expected="$(grep -E "[[:space:]]\*?${name//./\\.}$" "$checksums" | awk '{print $1}' | head -n1)"
  [ -n "$expected" ] || die "checksum for ${name} not found in checksums.txt"

  actual="$(sha256_of "$archive")" \
    || die "no SHA-256 tool (sha256sum/shasum/certutil) available to verify ${name}"

  # Normalize to lowercase for comparison.
  expected="$(printf '%s' "$expected" | tr '[:upper:]' '[:lower:]')"
  actual="$(printf '%s' "$actual" | tr '[:upper:]' '[:lower:]')"

  if [ "$expected" != "$actual" ]; then
    die "checksum mismatch for ${name}: expected ${expected}, got ${actual}"
  fi
  log "Checksum OK (${name})"
}

# ---------------------------------------------------------------------------
# Verify build provenance with the gh CLI (opt-in).
# ---------------------------------------------------------------------------
verify_attestation() {
  local archive="$1"
  command -v gh >/dev/null 2>&1 \
    || die "verify-attestation is enabled but the gh CLI is not available on this runner"
  if [ -z "${GH_TOKEN:-}" ] && [ -z "${GITHUB_TOKEN:-}" ]; then
    die "verify-attestation is enabled but neither GH_TOKEN nor GITHUB_TOKEN is set"
  fi
  log "Verifying build provenance with gh attestation verify..."
  gh attestation verify "$archive" --repo "${OWNER}/${REPO}" \
    || die "build provenance verification failed for $(basename "$archive")"
  log "Attestation OK"
}

# ---------------------------------------------------------------------------
# Extract the archive into a directory.
# ---------------------------------------------------------------------------
extract_archive() {
  local archive="$1" dest="$2"
  mkdir -p "$dest"
  case "$archive" in
    *.tar.gz|*.tgz)
      tar -xzf "$archive" -C "$dest"
      ;;
    *.zip)
      if command -v unzip >/dev/null 2>&1; then
        unzip -oq "$archive" -d "$dest"
      elif command -v pwsh >/dev/null 2>&1 || command -v powershell >/dev/null 2>&1; then
        local ps
        ps="$(command -v pwsh || command -v powershell)"
        # PowerShell cannot open Git Bash paths such as /tmp/x, so pass the
        # native form; images without unzip reach this branch.
        "$ps" -NoProfile -NonInteractive -Command \
          "Expand-Archive -Path '$(to_github_path "$archive")' -DestinationPath '$(to_github_path "$dest")' -Force"
      else
        die "cannot extract ${archive}: neither unzip nor PowerShell is available"
      fi
      ;;
    *)
      die "unsupported archive format: ${archive}"
      ;;
  esac
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
  detect_platform
  resolve_version

  local archive_name="${BINARY}_${NUM_VERSION}_${OS}_${ARCH}.${EXT}"
  local base_url="https://github.com/${OWNER}/${REPO}/releases/download/${TAG}"

  log "Installing ${BINARY} ${TAG} (${OS}/${ARCH})"

  # NOT `local`: the EXIT trap fires after main() returns, when a local would
  # already be out of scope — under `set -u` that made the trap itself fail,
  # turning every successful install into a nonzero exit. ${workdir:-} keeps
  # the trap safe even if mktemp itself failed.
  workdir="$(mktemp -d)"
  trap 'rm -rf "${workdir:-}"' EXIT

  local archive_path="${workdir}/${archive_name}"
  local checksums_path="${workdir}/checksums.txt"
  # checksums.txt is fetched while the archive downloads rather than after it:
  # each download is a request and a redirect to the asset host, and waiting
  # for one before starting the other added those round trips to every job.
  local checksums_pid=""
  if [ "${INPUT_VERIFY_CHECKSUM:-true}" = "true" ]; then
    gh_curl -o "$checksums_path" "${base_url}/checksums.txt" &
    checksums_pid=$!
  fi
  log "Downloading ${base_url}/${archive_name}"
  gh_curl -o "$archive_path" "${base_url}/${archive_name}" \
    || die "failed to download ${archive_name}. Does release ${TAG} exist with this OS/arch?"

  if [ -n "$checksums_pid" ]; then
    wait "$checksums_pid" \
      || die "verify-checksum is enabled but checksums.txt could not be downloaded for ${TAG}"
    verify_checksum "$archive_path" "$checksums_path" "$archive_name"
  else
    log "Checksum verification disabled by input (verify-checksum: false)"
  fi

  if [ "${INPUT_VERIFY_ATTESTATION:-false}" = "true" ]; then
    verify_attestation "$archive_path"
  fi

  local extract_dir="${workdir}/extracted"
  extract_archive "$archive_path" "$extract_dir"

  local bin_name="${BINARY}${BIN_SUFFIX}"
  local src_bin
  src_bin="$(find "$extract_dir" -type f -name "$bin_name" | head -n1)"
  [ -n "$src_bin" ] || die "binary '${bin_name}' not found inside ${archive_name}"

  # Determine install directory.
  local install_dir="${INPUT_INSTALL_DIR:-}"
  if [ -z "$install_dir" ]; then
    install_dir="${HOME}/.atago/bin"
  fi
  mkdir -p "$install_dir"

  local dest_bin="${install_dir}/${bin_name}"
  cp "$src_bin" "$dest_bin"
  chmod +x "$dest_bin" 2>/dev/null || true

  # Add to PATH for subsequent steps, in the runner's native path format so it
  # resolves in both bash and PowerShell steps.
  if [ "${INPUT_ADD_TO_PATH:-true}" = "true" ] && [ -n "${GITHUB_PATH:-}" ]; then
    printf '%s\n' "$(to_github_path "$install_dir")" >>"$GITHUB_PATH"
  fi

  log "Installed ${bin_name} -> ${dest_bin}"

  set_output "version" "$TAG"
  set_output "bin-path" "$dest_bin"
  set_output "install-dir" "$install_dir"
}

# Only run when executed directly, so tests can source the functions above.
if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  main "$@"
fi
