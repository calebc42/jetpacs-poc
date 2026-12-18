#!/usr/bin/env bash
# Jetpacs cloud environment setup script.
#
# Maintained source for the "Setup script" field of the cloud environment at
# claude.ai/code; paste this file whole into that field.  See
# docs/CLOUD-ENVIRONMENT.md for the surrounding configuration and the sources
# of every constraint named below.
#
# Contract imposed by the platform:
#   - runs as root on Ubuntu 24.04 x86_64 after the session's repositories are
#     cloned and before Claude Code starts;
#   - a non-zero exit fails session startup, so every install tolerates failure
#     and the script ends with an unconditional `exit 0';
#   - only a run under roughly 300s is snapshotted and reused, so the two large
#     installs run concurrently and the Gradle pre-warm is bounded;
#   - the dialog's environment variables are NOT visible here; they reach the
#     commands Claude runs, not this script, which is why /opt/android-sdk is
#     written literally in both places.
set -u

sdk_root=/opt/android-sdk
state_dir=/opt/jetpacs-cloud
report="$state_dir/report.txt"
snapshot_budget=300

# Emacs: the suites declare `Package-Requires: ((emacs "30.1"))' and ebp-sync
# requires built-in track-changes.el, which only exists from 30 onward.  Noble
# ships 29.3, so the PPA is load-bearing.
emacs_ppa=ubuntuhandbook1/emacs
emacs_ppa_key=F4E48910A020E77056748B745738AE8480447DDF
emacs_keyring=/usr/share/keyrings/ubuntuhandbook1-emacs.gpg

mkdir -p "$state_dir"

# ---------------------------------------------------------------------------
# Android SDK
#
# companion/ builds with AGP 9.2.1 against compileSdk 37 and local.properties
# is gitignored, so the build finds the SDK through ANDROID_HOME alone.  When
# sdkmanager is not already in the base image, bootstrap command-line tools
# first and let the current sdkmanager install platform-tools, android-37.0,
# and build-tools 37.0.0.  No emulator or system images (no KVM in cloud VMs).
install_android_sdk() {
  local sdkmanager=""
  if [ -x "$sdk_root/cmdline-tools/latest/bin/sdkmanager" ]; then
    sdkmanager="$sdk_root/cmdline-tools/latest/bin/sdkmanager"
    if [ -d "$sdk_root/platforms/android-37.0" ] && [ -d "$sdk_root/build-tools/37.0.0" ]; then
      echo "android: already present (reused snapshot)"
      return 0
    fi
  elif command -v sdkmanager >/dev/null 2>&1; then
    sdkmanager=$(command -v sdkmanager)
  else
    mkdir -p "$sdk_root/cmdline-tools"
    curl -fsSL --retry 3 -o /tmp/cmdline-tools.zip \
      https://dl.google.com/android/repository/commandlinetools-linux-13114758_latest.zip || {
        echo "android: bootstrap download failed; is dl.google.com in Allowed domains?"
        return 1
      }
    unzip -q -o /tmp/cmdline-tools.zip -d "$sdk_root/cmdline-tools" || return 1
    rm -rf "$sdk_root/cmdline-tools/bootstrap"
    mv "$sdk_root/cmdline-tools/cmdline-tools" "$sdk_root/cmdline-tools/bootstrap"

    sdkmanager="$sdk_root/cmdline-tools/bootstrap/bin/sdkmanager"
    yes 2>/dev/null | "$sdkmanager" --sdk_root="$sdk_root" --licenses >/dev/null 2>&1
    "$sdkmanager" --sdk_root="$sdk_root" "cmdline-tools;latest" >/dev/null 2>&1
    [ -x "$sdk_root/cmdline-tools/latest/bin/sdkmanager" ] \
      && sdkmanager="$sdk_root/cmdline-tools/latest/bin/sdkmanager"
  fi

  yes 2>/dev/null | "$sdkmanager" --sdk_root="$sdk_root" --licenses >/dev/null 2>&1
  "$sdkmanager" --sdk_root="$sdk_root" \
    "platform-tools" "platforms;android-37.0" "build-tools;37.0.0" >/dev/null 2>&1 || {
      echo "android: a component failed; check sdkmanager --list_installed in session"
      return 1
    }
  return 0
}

# ---------------------------------------------------------------------------
# Emacs 30
#
# `add-apt-repository' is unusable in this image for two independent reasons:
#   1. its /usr/bin/python3 shebang points at Python 3.13, while python3-apt
#      only ships apt_pkg for cpython-312 (ModuleNotFoundError);
#   2. it resolves `ppa:' shortcuts through api.launchpad.net, which is not in
#      the default allowlist.
# Writing the deb822 stanza and keyring directly needs only
# ppa.launchpadcontent.net (added to Allowed domains) and keyserver.ubuntu.com
# (already in the default `*.ubuntu.com' list).
install_emacs() {
  if command -v emacs >/dev/null 2>&1 \
     && emacs --version | head -1 | grep -qE 'Emacs (30\.[1-9]|3[1-9])'; then
    echo "emacs: $(emacs --version | head -1) already present"
    return 0
  fi

  local url="https://ppa.launchpadcontent.net/${emacs_ppa}/ubuntu/"
  curl -fsS --max-time 60 \
    "https://keyserver.ubuntu.com/pks/lookup?op=get&options=mr&search=0x${emacs_ppa_key}" \
    | gpg --dearmor >"$emacs_keyring" 2>/dev/null
  if [ ! -s "$emacs_keyring" ]; then
    echo "emacs: could not fetch PPA key ${emacs_ppa_key} from keyserver.ubuntu.com"
    return 1
  fi

  cat >/etc/apt/sources.list.d/ubuntuhandbook1-emacs.sources <<EOF
Types: deb
URIs: ${url}
Suites: noble
Components: main
Signed-By: ${emacs_keyring}
EOF

  if ! apt-get update -o Dir::Etc::sourceparts=- \
       -o APT::Get::List-Cleanup=0 \
       -o Dir::Etc::sourcelist=/etc/apt/sources.list.d/ubuntuhandbook1-emacs.sources \
       >/dev/null 2>&1; then
    echo "emacs: apt-get update failed for ${url} (is ppa.launchpadcontent.net in Allowed domains?)"
    return 1
  fi

  # Guard the 30.1 floor explicitly so a moved PPA reports itself instead of
  # leaving Ubuntu's 29.3 installed unexplained.
  local candidate
  candidate=$(apt-cache policy emacs-nox 2>/dev/null | awk '/Candidate:/ {print $2}')
  case "$candidate" in
    *:30.*|*:31.*|30.*|31.*) ;;
    *) echo "emacs: PPA candidate is ${candidate:-none}, below the 30.1 floor; keeping distro Emacs"
       return 1 ;;
  esac

  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    emacs-nox >/dev/null 2>&1 || {
      echo "emacs: apt-get install emacs-nox failed"
      return 1
    }
  return 0
}

# Resolve the checkout collection the way tools/repositories-root.sh does,
# including /home/user (the multi-repository clone root on claude.ai/code).
cloud_root() {
  local candidate found
  for candidate in "${JETPACS_REPOSITORIES_ROOT:-}" /home/user "$HOME" \
                   "$HOME/repos" "$HOME/workspace" /workspace /repos /repo; do
    [ -n "$candidate" ] || continue
    [ -d "$candidate/jetpacs-poc" ] && { printf '%s\n' "$candidate"; return 0; }
  done
  found=$(find / -maxdepth 4 -type d -name jetpacs-poc -not -path '*/.*/*' 2>/dev/null | head -1)
  [ -n "$found" ] && dirname "$found"
}

# ---------------------------------------------------------------------------
# Gradle pre-warm
#
# Seeds ~/.gradle with the wrapper distribution, AGP plugin markers (by
# configuring companion/ via `help'), and platform-tools dependencies so the
# first in-session build is not a cold download.  Bounded so a slow registry
# never costs the ~300s snapshot budget; delete this function first if needed.
prewarm_gradle() {
  local root="$1"
  [ -n "$root" ] || return 0
  local status=0
  if [ -d "$root/jetpacs-poc/companion" ]; then
    (
      cd "$root/jetpacs-poc/companion" || exit 0
      export JETPACS_REPOSITORIES_ROOT="$root"
      export ANDROID_HOME="$sdk_root" ANDROID_SDK_ROOT="$sdk_root"
      timeout 120 ./gradlew --no-daemon --console=plain help >/dev/null 2>&1
    ) || status=$?
  fi
  if [ -d "$root/jetpacs-poc/jetpacs-platform-tools" ]; then
    (
      cd "$root/jetpacs-poc/jetpacs-platform-tools" || exit 0
      timeout 90 ./gradlew --no-daemon --console=plain installDist >/dev/null 2>&1
    ) || status=$?
  fi
  return "$status"
}

export DEBIAN_FRONTEND=noninteractive
started=$(date +%s)
apt-get update -qq >/dev/null 2>&1
apt-get install -y --no-install-recommends curl unzip ca-certificates gnupg >/dev/null 2>&1

install_start=$(date +%s)
install_android_sdk > "$state_dir/android.log" 2>&1 &
android_pid=$!
install_emacs > "$state_dir/emacs.log" 2>&1 &
emacs_pid=$!
wait "$android_pid"; android_rc=$?
wait "$emacs_pid"; emacs_rc=$?
install_elapsed=$(( $(date +%s) - install_start ))

# Shell environment.  Prepended to .bashrc because the distribution .bashrc
# returns early for non-interactive shells, which is what the Bash tool opens.
cat > "$state_dir/env.sh" <<'FRAGMENT'
# Jetpacs cloud session environment; installed by jetpacs-poc/tools/cloud-setup.sh.
jetpacs_cloud_root() {
  for candidate in /home/user "$HOME" "$HOME/repos" "$HOME/workspace" /workspace /repos /repo; do
    [ -d "$candidate/jetpacs-poc" ] && { printf '%s\n' "$candidate"; return 0; }
  done
  found=$(find / -maxdepth 4 -type d -name jetpacs-poc -not -path '*/.*/*' 2>/dev/null | head -1)
  [ -n "$found" ] && dirname "$found"
}

# JETPACS_REPOSITORIES_ROOT is pinned in the environment's variables; keep the
# discovery fallback for sessions that clone elsewhere before it is updated.
if [ -z "${JETPACS_REPOSITORIES_ROOT:-}" ]; then
  jetpacs_cloud_resolved=$(jetpacs_cloud_root)
  [ -n "$jetpacs_cloud_resolved" ] \
    && export JETPACS_REPOSITORIES_ROOT="$jetpacs_cloud_resolved"
  unset jetpacs_cloud_resolved
fi

if [ -n "${JETPACS_REPOSITORIES_ROOT:-}" ]; then
  # Every suite and companion/settings.gradle.kts resolves `ebp/'; GitHub
  # serves the checkout as `ebp-poc'.
  [ -e "$JETPACS_REPOSITORIES_ROOT/ebp" ] \
    || [ ! -d "$JETPACS_REPOSITORIES_ROOT/ebp-poc" ] \
    || ln -s ebp-poc "$JETPACS_REPOSITORIES_ROOT/ebp" 2>/dev/null
  # test/run-tests.sh resolves `bloom-native/'; GitHub serves `grove-native'.
  [ -e "$JETPACS_REPOSITORIES_ROOT/bloom-native" ] \
    || [ ! -d "$JETPACS_REPOSITORIES_ROOT/grove-native" ] \
    || ln -s grove-native "$JETPACS_REPOSITORIES_ROOT/bloom-native" 2>/dev/null
  # The absolute paths in AGENTS.md and docs/ resolve through this link.
  [ -e /home/calebc42/workspace ] \
    || { mkdir -p /home/calebc42 2>/dev/null \
         && ln -s "$JETPACS_REPOSITORIES_ROOT" /home/calebc42/workspace 2>/dev/null; }
fi

export ANDROID_HOME="${ANDROID_HOME:-/opt/android-sdk}"
export ANDROID_SDK_ROOT="$ANDROID_HOME"
case ":$PATH:" in
  *":$ANDROID_HOME/platform-tools:"*) ;;
  *) PATH="$ANDROID_HOME/platform-tools:$ANDROID_HOME/cmdline-tools/latest/bin:$PATH"
     export PATH ;;
esac
FRAGMENT

source_line='[ -r /opt/jetpacs-cloud/env.sh ] && . /opt/jetpacs-cloud/env.sh'
printf '%s\n' "$source_line" > /etc/profile.d/jetpacs-cloud.sh
rc="${HOME:-/root}/.bashrc"
touch "$rc"
grep -qxF "$source_line" "$rc" \
  || { printf '%s\n' "$source_line" | cat - "$rc" > "$rc.jetpacs" && mv "$rc.jetpacs" "$rc"; }

# Ensure directory aliases exist before pre-warming companion/settings.gradle.kts.
root=$(cloud_root || true)
if [ -n "$root" ]; then
  [ ! -e "$root/ebp" ] && [ -d "$root/ebp-poc" ] && ln -s ebp-poc "$root/ebp" 2>/dev/null
  [ ! -e "$root/bloom-native" ] && [ -d "$root/grove-native" ] && ln -s grove-native "$root/bloom-native" 2>/dev/null
fi

# shellcheck source=/dev/null
. "$state_dir/env.sh"
gradle_rc=0
if [ -n "$root" ]; then
  prewarm_gradle "$root" > "$state_dir/gradle.log" 2>&1 || gradle_rc=$?
fi

total=$(( $(date +%s) - started ))
{
  printf 'Jetpacs cloud setup — %s\n' "$(date -u '+%Y-%m-%d %H:%M UTC')"
  printf 'installs %ss, total %ss (snapshot budget is ~%ss)\n' \
    "$install_elapsed" "$total" "$snapshot_budget"
  [ "$total" -gt "$snapshot_budget" ] && printf \
    'WARNING: over budget, this run is not snapshotted; drop prewarm_gradle\n'
  printf 'collection root: %s\n' "${root:-unresolved at setup time}"
  [ -n "$root" ] && printf 'checkouts: %s\n' "$(ls "$root" 2>/dev/null | tr '\n' ' ')"
  printf 'java: %s\n' "$(java -version 2>&1 | head -1)"

  if [ "$android_rc" -eq 0 ]; then
    printf 'android: platforms [%s] build-tools [%s]\n' \
      "$(ls "$sdk_root/platforms" 2>/dev/null | tr '\n' ' ')" \
      "$(ls "$sdk_root/build-tools" 2>/dev/null | tr '\n' ' ')"
  else
    cat "$state_dir/android.log" 2>/dev/null
  fi

  [ "$emacs_rc" -eq 0 ] || cat "$state_dir/emacs.log" 2>/dev/null
  printf 'emacs: %s\n' "$(emacs --version 2>/dev/null | head -1 || echo 'not installed')"
  printf 'emacs: sqlite backend %s\n' \
    "$(emacs -Q --batch --eval '(princ (if (and (fboundp (quote sqlite-available-p)) (sqlite-available-p)) "yes" "no"))' 2>/dev/null || echo unknown)"
  printf 'emacs: track-changes %s (ebp-sync needs it; Emacs 30+)\n' \
    "$(emacs -Q --batch --eval '(princ (if (locate-library "track-changes") "yes" "no"))' 2>/dev/null || echo unknown)"

  printf 'gradle: pre-warm exit %s, cache %s\n' \
    "$gradle_rc" "$(du -sh "${GRADLE_USER_HOME:-/root/.gradle}" 2>/dev/null | cut -f1)"
  [ "$gradle_rc" -eq 0 ] || cat "$state_dir/gradle.log" 2>/dev/null
  printf 'not installed here: emulator, system images, adb-attached devices —\n'
  printf '  the managed-device and local tablet gates stay on local hardware.\n'
} > "$report" 2>&1

cat "$report"
exit 0
