#!/bin/sh
# Copies the sources to a Linux computer and runs cargo there, in a container.
# Usage: ./dev.sh test | ./dev.sh build --release
# BUBBLE_LINUX is the ssh name of that computer, which needs podman.
set -e
cd "$(dirname "$0")/../.."
SSH="ssh -o BatchMode=yes -o StrictHostKeyChecking=yes ${BUBBLE_LINUX:?set it to the ssh name of a Linux computer}"
COPYFILE_DISABLE=1 tar cf - --no-xattrs --exclude target docs/vectors.json hosts/linux |
    $SSH 'mkdir -p ~/bubble-build/src && tar xf - -C ~/bubble-build/src'
$SSH "podman image exists bubble-app || { podman build -q --target service -t bubble-build ~/bubble-build/src/hosts/linux && podman build -q -t bubble-app ~/bubble-build/src/hosts/linux; }" >&2
$SSH "podman run --rm -v ~/bubble-build/src:/src -v bubble-cargo:/root/.cargo/registry -w /src/hosts/linux ${IMAGE:-bubble-build} cargo $*"
