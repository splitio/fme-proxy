#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" &> /dev/null && pwd)
PROJECT_DIR=$(cd "${SCRIPT_DIR}/../.." &> /dev/null && pwd)
VERSION=$(head -n1 "${PROJECT_DIR}/VERSION")

source "${SCRIPT_DIR}/assert.sh"

cd "${PROJECT_DIR}"

for dockerfile in redhat/Dockerfile ubuntu/Dockerfile; do
    contents=$(cat "${dockerfile}")
    assert_contain "${contents}" 'ARG OPENRESTY_DEBUG=""' "missing debug build argument in ${dockerfile}"
    assert_contain "${contents}" '${OPENRESTY_DEBUG}' "debug build argument is not passed to configure in ${dockerfile}"
done

redhat_default=$(make -n --no-print-directory docker-build OS=redhat | tail -n1)
assert_contain "${redhat_default}" '--build-arg OPENRESTY_DEBUG=""' "default Red Hat build must not enable debug logging"
assert_contain "${redhat_default}" "fme-proxy:redhat-${VERSION} " "default Red Hat tag changed"
assert_not_contain "${redhat_default}" "fme-proxy:redhat-${VERSION}-debug" "default Red Hat build must not use a debug tag"

for debug_value in true yes; do
    standard_build=$(make -n --no-print-directory docker-build OS=redhat DEBUG="${debug_value}" | tail -n1)
    assert_contain "${standard_build}" '--build-arg OPENRESTY_DEBUG=""' "DEBUG=${debug_value} must not enable the debug image variant"
    assert_not_contain "${standard_build}" "fme-proxy:redhat-${VERSION}-debug" "DEBUG=${debug_value} must not use a debug tag"
done

for os in redhat ubuntu; do
    debug_build=$(make -n --no-print-directory docker-build OS="${os}" DEBUG=1 | tail -n1)
    assert_contain "${debug_build}" '--build-arg OPENRESTY_DEBUG="--with-debug"' "${os} debug build does not enable nginx debug logging"
    assert_contain "${debug_build}" "fme-proxy:${os}-${VERSION}-debug" "${os} debug build has the wrong tag"
done

debug_release=$(make -n --no-print-directory images_release DEBUG=1)
assert_contain "${debug_release}" "splitsoftware/fme-proxy:redhat-${VERSION}-debug" "missing Red Hat debug release tag"
assert_contain "${debug_release}" "splitsoftware/fme-proxy:ubuntu-${VERSION}-debug" "missing Ubuntu debug release tag"
assert_not_contain "${debug_release}" "latest" "debug release must not publish floating latest tags"

standard_release=$(make -n --no-print-directory images_release)
assert_contain "${standard_release}" "-t splitsoftware/fme-proxy:latest " "standard release lost the latest tag"
assert_contain "${standard_release}" "-t splitsoftware/fme-proxy:redhat-latest " "standard release lost the redhat-latest tag"
