#!/usr/bin/env bash

# shellcheck disable=SC2034
FAILURE=1
# shellcheck disable=SC2034
SUCCESS=0

# Check if Linux
case "${OSTYPE}" in
  linux*) ;;
  *)
    echo "Error: This script only supports linux. You have: $OSTYPE."
    exit $FAILURE
    ;;
esac

# Fail if any command fails
set -e
set -o pipefail

CONFIG_COMMON="conf_common.yaml"
CONFIG_LINUX="conf_linux.yaml"
DOTBOT_DIR="dotbot"

DOTBOT_BIN="bin/dotbot"
BASEDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

OS="$(uname -o)"

# This script should work no matter where you call it from.
cd "${BASEDIR}"

if [[ $OS == "GNU/Linux" ]]; then
  # shellcheck disable=SC1091
  . "${BASEDIR}/linux/_distro.sh"
  echo "Detected: ${DISTRO_ID} ${DISTRO_VERSION} (${DISTRO_CODENAME})"
fi

pipx_ensure() {
  local pkg="$1"
  if pipx list --short 2>/dev/null | awk '{print $1}' | grep -qx "$pkg"; then
    pipx upgrade "$pkg"
  else
    pipx install "$pkg"
  fi
}

export PATH="${HOME}/.local/bin:${PATH}"

read -rp "Sync submodules? " answer
case ${answer:0:1} in
  y | Y)
    git submodule update --init --recursive
    ;;
  *) ;;
esac

# The private submodule holds tokens and passwords, and rc.bash sources
# private_profile.sh straight out of it on every login. Git records only the
# executable bit, so a fresh clone lands these files at whatever the umask
# gives -- world-readable under the common 002. There is nothing to commit that
# would fix that, so reassert the mode here, unconditionally and idempotently.
if [[ -d "${BASEDIR}/private" ]]; then
  chmod -R go-rwx "${BASEDIR}/private"
fi

if [[ $OS == "GNU/Linux" ]]; then
  read -rp "[Linux] Install base packages (apt + flatpak + pipx)? " answer
  case ${answer:0:1} in
    y | Y)
      sudo apt --yes install aptitude snapd pipx flatpak keychain sysstat
      sudo apt -y purge parole
      flatpak remote-add --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo

      pipx_ensure poetry
      pipx_ensure pre-commit
      pipx_ensure compiledb
      pipx_ensure uv
      pre-commit install

      "$BASEDIR/linux/setup-sysstat.sh"
      ;;
    *) ;;
  esac

  read -rp "[Linux] Run superpack? " answer
  case ${answer:0:1} in
    y | Y)
      pushd superpack
      uv sync
      uv run python ./superpack/superpack.py ../linux/packages.yml
      popd
      ;;
    *) ;;
  esac

  read -rp "[Linux] Apply desktop config (xfce + guake)? " answer
  case ${answer:0:1} in
    y | Y)
      echo "Left win key as toggle"
      grep -qxF -- '-option altwin:meta_win' ~/.Xkbmap 2>/dev/null || echo -option altwin:meta_win >>~/.Xkbmap
      echo "Setting xfce dark theme"
      xfconf-query -c xsettings -p /Net/ThemeName -s "Greybird-dark"
      gsettings set org.gnome.desktop.interface color-scheme prefer-dark
      # On XFCE the desktop portal's color-scheme answer comes from the xapp backend, which has its
      # own key. Snaps and flatpaks read the portal, not the settings above.
      if grep -qxF org.x.apps.portal <<<"$(gsettings list-schemas)"; then
        gsettings set org.x.apps.portal color-scheme prefer-dark
      fi
      gsettings set org.xfce.mousepad.preferences.view color-scheme 'xubuntu_dark'
      echo "Applying xfce settings"
      "$BASEDIR/linux/xfconf.py" pull
      # here-string, not a pipe: under pipefail, grep -q exiting early SIGPIPEs gsettings (rc 141)
      if grep -qE "^(org\.)?guake$" <<<"$(gsettings list-schemas)"; then
        echo "Enforcing guake settings"
        dconf load /org/guake/ <linux/dconf-guake-dump.txt
      fi
      ;;
    *) ;;
  esac
fi

read -rp "Link dotfiles (dotbot)? " answer
case ${answer:0:1} in
  y | Y)
    echo "Linking dotfiles for general bash use"
    "${BASEDIR}/${DOTBOT_DIR}/${DOTBOT_BIN}" -d "${BASEDIR}" -c "${CONFIG_COMMON}" -v

    if [[ $OS == "GNU/Linux" ]]; then
      echo "Linking Linux-specific dotfiles"
      "${BASEDIR}/${DOTBOT_DIR}/${DOTBOT_BIN}" -d "${BASEDIR}" -c "${CONFIG_LINUX}" -v
    fi
    ;;
  *) ;;
esac
