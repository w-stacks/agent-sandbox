#!/bin/sh
# Normalize ownership of image-installed files to root (0:0) in :rootless images.
#
# Why: installers that run as root and extract release tarballs (tar preserves archive owners when
# run as root) leave files owned by arbitrary UIDs such as 1001:1001 (observed: /usr/local/bin/multica).
# In :rootless images UID 0 runs with cap_drop: ALL (no CAP_CHOWN / CAP_DAC_OVERRIDE / CAP_FOWNER),
# so such files would not be updatable or removable by the container user.
#
# Call it at the end of the SAME RUN instruction that performs an install, so only files created in
# that layer are touched (no overlay copy-up of earlier layers).
#
# Runs only when the build step is root AND the image's runtime user (APP_USER) is root, i.e. in the
# :rootless variant. It is a no-op for rootful images: their install steps run as UID 1000, and steps
# that temporarily switch to USER root (e.g. Dockerfile.orca) keep APP_USER=agent and must not hand
# /home/agent or /opt/orca-server over to root. In base-common (APP_USER not yet set) it only touches
# root-owned system paths, which is correct for both variants.
set -eu

[ "$(id -u)" = "0" ] || exit 0
[ "${APP_USER:-root}" = "root" ] || exit 0

for dir in "${APP_HOME:-/root}" /usr/local /opt; do
    [ -d "${dir}" ] || continue
    # -h: change symlinks themselves, never their targets
    find "${dir}" -xdev \( ! -user 0 -o ! -group 0 \) -exec chown -h 0:0 {} +
done
