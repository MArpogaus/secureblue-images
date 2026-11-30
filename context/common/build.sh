#!/bin/bash
set -ouex pipefail

### Notes
# https://blue-build.org/blog/preferring-system-etc
# /etc/ files in the image are copied to /usr/etc/ during deployment.
# At run-time the /usr/etc/ directory then contains the original configuration of the image.

### Install packages
# tailscaled is deliberately not enabled; opt in per host with: systemctl enable --now tailscaled
curl -fLsS -o /etc/yum.repos.d/tailscale.repo https://pkgs.tailscale.com/stable/fedora/tailscale.repo

PACKAGES="${EXTRA_PACKAGES:-} zsh tmux tailscale"
# shellcheck disable=2086
dnf5 install -y ${PACKAGES}

# Clean dnf caches
dnf clean all

### Add public cosign key
cd /tmp

# Create a registry configuration file:
cat >/usr/share/containers/registries.d/ghcr.io-marpogaus.yaml <<EOF
docker:
  ghcr.io/marpogaus:
    use-sigstore-attachments: true
EOF

# Download and install the public key:
USER_KEY_URL="https://raw.githubusercontent.com/MArpogaus/secureblue-images/refs/heads/main/cosign.pub"
USER_KEY_HASH="c2afac974df3bc064dc7a58125ee8247c4057ac620a9b01d57450c58d81c7dfd"

# Verify and install the key
curl -fLsS -o marpogaus.pub "${USER_KEY_URL}"
echo "${USER_KEY_HASH}  marpogaus.pub" | sha256sum -c -
mkdir -p /usr/share/pki/containers
mv marpogaus.pub /usr/share/pki/containers/marpogaus-cosign.pub

# Update container policy to allow signed images from this repository
POLICY_FILE="/usr/share/containers/policy.json"

jq --arg image_registry "ghcr.io/marpogaus" \
    --arg image_registry_key "marpogaus-cosign" \
    '.transports.docker |=
    { $image_registry: [
        {
            "type": "sigstoreSigned",
            "keyPaths": [
                ("/usr/share/pki/containers/" + $image_registry_key + ".pub")
            ],
            "signedIdentity": {
                "type": "matchRepository"
            }
        }
    ] } + .' "${POLICY_FILE}" >POLICY.tmp

cp POLICY.tmp "${POLICY_FILE}"
rm POLICY.tmp

### Add custom distrobox config
# Assemble profiles are generated from the image matrix in MArpogaus/distrobox-images,
# so this list cannot go stale the way the previous hand-written one did. The
# generated file already carries pull=true/replace=true.
DISTROBOX_INI_URL="https://raw.githubusercontent.com/MArpogaus/distrobox-images/refs/heads/main/distrobox.ini"

mkdir -p /etc/distrobox
{
    echo
    echo "# My custom images, generated from ${DISTROBOX_INI_URL}"
    curl -fLsS "${DISTROBOX_INI_URL}" | sed '/^#/d'
} >>/etc/distrobox/distrobox.ini

### Patch verification script
# Each replacement must match, so a change upstream stops the build.
VERIFY_SCRIPT=/usr/libexec/secureblue/verify-provenance
verify_script=$(<"${VERIFY_SCRIPT}")
replace_in_verify_script() {
    [[ ${verify_script} == *"$1"* ]] || {
        echo "${VERIFY_SCRIPT}: '$1' not found" >&2
        exit 1
    }
    verify_script=${verify_script//"$1"/"$2"}
}
replace_in_verify_script 'ghcr.io/secureblue/*)' 'ghcr.io/marpogaus/*)'
replace_in_verify_script 'https://github.com/secureblue/secureblue' 'https://github.com/MArpogaus/secureblue-images'
replace_in_verify_script "branch='live'" "branch='main'"
replace_in_verify_script '/build-all.yml@' '/build-and-publish.yml@'
printf '%s\n' "${verify_script}" >"${VERIFY_SCRIPT}"

### Enable systemd-homed
authselect enable-feature with-systemd-homed
systemctl enable systemd-homed

### Copy additional system files
rsync -rzP --chown=root:root --chmod=D700,F600 /ctx/sysroot/ /
chmod 760 /etc/NetworkManager/dispatcher.d/50-wifi-wired-exclusive.sh
chmod 644 /usr/lib/tmpfiles.d/*
chmod -R u=rwX,og=rX /usr/share/factory

### Add additional policy for usbguard and relabel system
semodule --install=/ctx/usbguard-daemon.pp
restorecon \
    -e /dev \
    -e /mnt \
    -e /proc \
    -e /run \
    -e /sys \
    -e /tmp \
    -vRF /

### Regenerate initramfs
sh -c "$(curl -fsSL https://raw.githubusercontent.com/secureblue/secureblue/refs/heads/live/files/scripts/regenerateinitramfs.sh)"
lsinitrd
