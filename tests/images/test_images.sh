#!/bin/bash
set -eo pipefail

BASE_IMAGE="ghcr.io/ervinpopescu/arc-custom-runner:ubuntu-26.04"
QTILE_IMAGE="ghcr.io/ervinpopescu/qtile-custom-runner:fedora-44"

test_image() {
    local image=$1
    local name=$2
    echo " Testing image: $name ($image)"

    # Check for basic binaries
    docker run --rm "$image" git --version >/dev/null
    docker run --rm "$image" curl --version >/dev/null
    docker run --rm "$image" sudo --version >/dev/null
    docker run --rm "$image" jq --version >/dev/null

    # Check runner user
    local uid
    uid=$(docker run --rm "$image" id -u)
    if [ "$uid" != "1001" ]; then
        echo " User ID is not 1001 (found $uid)"
        exit 1
    fi

    # Check sudo access
    docker run --rm "$image" sudo whoami >/dev/null

    echo " Image $name passed basic checks."
}

test_base_specifics() {
    echo " Testing base runner image dependencies..."
    docker run --rm "$BASE_IMAGE" unzip -v >/dev/null
    docker run --rm "$BASE_IMAGE" rsync --version >/dev/null

    echo " Base image passed dependency checks."
}

test_qtile_specifics() {
    echo " Testing Qtile specific image features..."
    docker run --rm "$QTILE_IMAGE" gcc --version >/dev/null
    docker run --rm "$QTILE_IMAGE" python3.13 --version >/dev/null
    docker run --rm "$QTILE_IMAGE" python3.14 --version >/dev/null
    docker run --rm "$QTILE_IMAGE" python3.15 --version >/dev/null
    docker run --rm "$QTILE_IMAGE" uv --version >/dev/null
    docker run --rm "$QTILE_IMAGE" pkg-config --modversion wlroots-0.20 >/dev/null
    # libqtile's CFFI build.py reads $QTILE_WLROOTS_PATH/wlr/config.h
    # (default /usr/include/wlroots-0.20) to detect XWayland support;
    # verify the wlroots-devel package ships that header.
    docker run --rm "$QTILE_IMAGE" bash -c \
        'inc=$(pkg-config --cflags-only-I wlroots-0.20 | tr " " "\n" | grep -m1 wlroots-0.20 | sed "s/^-I//"); \
         f="$inc/wlr/config.h"; [ -f "$f" ] && grep -q WLR_HAS_XWAYLAND "$f"'

    echo " Qtile image passed specific checks."
}

# Run tests
missing_images=0

if docker image inspect "$BASE_IMAGE" >/dev/null 2>&1; then
    test_image "$BASE_IMAGE" "Base Runner"
    test_base_specifics
else
    echo "  Required base image not found locally. Run 'make build' first."
    missing_images=$((missing_images + 1))
fi

if docker image inspect "$QTILE_IMAGE" >/dev/null 2>&1; then
    test_image "$QTILE_IMAGE" "Qtile Runner"
    test_qtile_specifics
else
    echo "  Required Qtile image not found locally. Run 'make build' first."
    missing_images=$((missing_images + 1))
fi

if [ "$missing_images" -gt 0 ]; then
    echo " Image tests failed: $missing_images required image(s) are missing."
    exit 1
fi
