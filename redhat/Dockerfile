# syntax=docker/dockerfile:1

# Single source of truth for the base image. Both the builder and the runner
# stages MUST resolve to the same image: OpenResty/LuaJIT is compiled against
# the builder's libc and then executed on the runner's. Building on ubi10 while
# running on ubi10-minimal is what produced the glibc malloc abort in LuaJIT at
# deploy time -- the minimal image was never the problem, the mismatch was.
ARG BASE_IMAGE=redhat/ubi10-minimal:10.3-1797228972

FROM ${BASE_IMAGE} AS builder

ARG OPENRESTY_DEBUG=""

ENV OPENRESTY_VERSION="1.27.1.2"
ENV OPENRESTY_NGINX_CORE_VERSION="1.27.1"
ENV OPENRESTY_NGX_CONNECT_PATCH_VERSION="102101"
ENV OPENRESTY_DIST_SUFFIX="harness"
ENV PCRE2_VERSION="10.45"
ENV JANSSON_VERSION="2.14"
ENV JANSSON_RELEASE="3.el10"

RUN microdnf install -y --nodocs \
    yum-utils \
    nss_wrapper-libs \
    bind-utils \
    gettext \
    hostname \
    wget \
    bzip2 \
    patch \
    git \
    gcc \
    make \
    autoconf \
    automake \
    openssl \
    openssl-devel \
    zlib \
    zlib-devel \
    tar \
    gzip && \
    rpm -q openssl-libs > /tmp/openssl-libs.nevra
RUN microdnf clean all

# prepare sources (& build when needed) :
# ---------------------------------------
RUN mkdir -p /tmp/openresty
WORKDIR /tmp/openresty

# 1. PCRE
# The release directory is derived from PCRE2_VERSION too -- it used to be
# hardcoded to pcre2-10.45, so bumping PCRE2_VERSION alone produced a 404.
RUN wget https://github.com/PCRE2Project/pcre2/releases/download/pcre2-${PCRE2_VERSION}/pcre2-${PCRE2_VERSION}.tar.bz2
RUN bzip2 -d pcre2-${PCRE2_VERSION}.tar.bz2
RUN tar xvf pcre2-${PCRE2_VERSION}.tar

# 2. JANSSON (from RH repos to ensure ABI compatibility)
# Pinned via ENV so the source we compile against and the RPM the runner installs
# cannot drift apart; the runner pins the same NEVR. `yumdownloader --source
# jansson` used to fetch whatever the repo held while the `rpm -Uvh` below
# demanded 2.14-3.el10, so a repo refresh broke the build outright.
RUN yumdownloader --source --enablerepo='*' jansson-${JANSSON_VERSION}-${JANSSON_RELEASE}
RUN rpm -Uvh jansson-${JANSSON_VERSION}-${JANSSON_RELEASE}.src.rpm \
    && cp /root/rpmbuild/SOURCES/jansson-${JANSSON_VERSION}.tar.bz2 .
RUN bzip2 -d jansson-${JANSSON_VERSION}.tar.bz2 && tar xvf jansson-${JANSSON_VERSION}.tar
RUN pushd jansson-${JANSSON_VERSION} && ./configure && make && make install && popd

# 3. connect module
RUN git clone https://github.com/chobits/ngx_http_proxy_connect_module.git
RUN cd ngx_http_proxy_connect_module && git checkout v0.0.7

# 4. jwt auth module
# Pinned (= upstream release 0.15.0): this was the only module tracking a
# default branch, and it is cloned with submodules, so any push to
# kjdev/nginx-auth-jwt or to nxe-jwx/nxe-json/nxe-phase silently changed the
# C we compile. Two builds of the same fme-proxy commit were not reproducible.
RUN git clone --recurse-submodules https://github.com/kjdev/nginx-auth-jwt
RUN cd nginx-auth-jwt \
    && git checkout --detach 76e0be21811332e3d49c81ec72900b38a9661732 \
    && git submodule update --init --recursive

# 5. digest auth module
RUN git clone https://github.com/mredolatti/nginx-http-auth-digest
RUN cd nginx-http-auth-digest && git checkout e6e0fe8

# 6. proxy-thru module (Harness Code; CI GitClone / make docker-build put this in the build context)
# Tags were not imported in the Harness Code migration. GitHub's v1.1.0 was the
# merge commit 2de9b4a; 355a611 is its second parent and has a byte-identical
# tree (25b7e40), so the module source compiled here still matches v1.1.0.
COPY ngx_http_proxy_thru_module /tmp/openresty/ngx_http_proxy_thru_module

# 6. openresty
RUN wget https://openresty.org/download/openresty-${OPENRESTY_VERSION}.tar.gz
RUN tar xvzf openresty-${OPENRESTY_VERSION}.tar.gz

WORKDIR /tmp/openresty/openresty-${OPENRESTY_VERSION}
RUN ./configure \
    ${OPENRESTY_DEBUG} \
    --prefix=/usr \
    --with-http_stub_status_module \
    --with-pcre=/tmp/openresty/pcre2-${PCRE2_VERSION} \
    --add-module=../ngx_http_proxy_connect_module \
    --add-module=../ngx_http_proxy_thru_module \
    --add-module=../nginx-auth-jwt \
    --add-module=../nginx-http-auth-digest \
    --sbin-path=/opt/openresty/sbin/nginx \
    --pid-path=/var/run/nginx.pid \
    --error-log-path=/var/log/nginx/access.log \
    --http-log-path=/var/log/nginx/error.log
RUN patch \
    --directory build/nginx-${OPENRESTY_NGINX_CORE_VERSION}/ \
    --strip 1 \
    < ../ngx_http_proxy_connect_module/patch/proxy_connect_rewrite_${OPENRESTY_NGX_CONNECT_PATCH_VERSION}.patch
RUN patch \
    --directory build/nginx-${OPENRESTY_NGINX_CORE_VERSION}/ \
    --strip 1 \
    < ../ngx_http_proxy_thru_module/patches/nginx-${OPENRESTY_NGINX_CORE_VERSION}.patch
RUN patch \
    --directory ../ngx_http_proxy_connect_module/ \
    --strip 1 \
    < ../ngx_http_proxy_thru_module/patches/ngx_http_proxy_connect_module-0.0.7.patch

RUN gmake
RUN gmake DESTDIR=/tmp/openresty-bin install

# generate distributable package
WORKDIR /tmp/openresty-bin
RUN find . -type f -print > ../dist.lst
RUN tar zcvf /tmp/openresty-${OPENRESTY_VERSION}-${OPENRESTY_DIST_SUFFIX}.tar.gz $(cat ../dist.lst)


# ------------


FROM ${BASE_IMAGE} AS runner

USER root

ENV OPENRESTY_VERSION="1.27.1.2"
ENV OPENRESTY_DIST_SUFFIX="harness"
ENV JANSSON_VERSION="2.14"
ENV JANSSON_RELEASE="3.el10"

# Pin openssl-libs to the exact NEVRA the builder linked against (UBI snapshot
# alone can lag behind the openssl/openssl-devel dnf install in the builder).
# jansson is pinned to the exact NEVR the builder compiled against. Previously
# the builder hardcoded jansson-2.14-3.el10 while the runner installed whatever
# `jansson` resolved to, so a repo refresh could ship a runtime library the
# binary was not linked against.
# gdb was dropped: it is a debugger, not a runtime dependency, and the ubuntu
# image never shipped it.
COPY --from=builder /tmp/openssl-libs.nevra /tmp/openssl-libs.nevra
# microdnf, not dnf: installing dnf would pull python3-requests/urllib3/idna
# back into the runtime image. ubi-minimal also omits tar, gzip, gawk, which,
# and libxcrypt; nginx needs libcrypt.so.2 and the entrypoint needs the rest.
RUN OPENSSL_LIBS_NEVRA="$(tr -d '[:space:]' < /tmp/openssl-libs.nevra)" && \
    microdnf install -y --nodocs \
    "${OPENSSL_LIBS_NEVRA}" \
    jansson-${JANSSON_VERSION}-${JANSSON_RELEASE} \
    procps \
    gawk \
    which \
    tar \
    gzip \
    libxcrypt && \
    test "$(rpm -q openssl-libs)" = "${OPENSSL_LIBS_NEVRA}" && \
    mv /tmp/openssl-libs.nevra /.openssl-libs.nevra && \
    microdnf clean all

# Remove the package-management stack from the runtime image (runtime attack
# surface reduction). Nothing at run time uses rpm/microdnf, and the stack is
# the only consumer of sqlite-libs, libzstd, json-glib, popt, libarchive and
# rpm-sequoia, which carry open findings (Red Hat status: affected, fix
# deferred or will not fix; some of the rpm findings are already fixed in
# 10.3 by the base image bump and do not depend on this removal). Verified on
# the built image: nginx and every other ELF file resolve with these libraries
# gone, and `rpm -e --test` on exactly this set passes. Erasing also drops the
# packages from rpmdb, so the scanner stops reporting what is no longer shipped.
# Keep this AFTER the last microdnf call: rpm and microdnf are unusable from here
# on. The OpenSSL package version validated above is kept in
# /.openssl-libs.nevra for runtime diagnostics, since rpm -q is no longer there.
RUN rpm -e --nodeps \
    microdnf libdnf dnf-data librepo libsolv libmodulemd librhsm libyaml \
    libarchive rpm rpm-libs rpm-sequoia \
    sqlite-libs libzstd json-glib popt

COPY --from=builder /tmp/openresty-${OPENRESTY_VERSION}-${OPENRESTY_DIST_SUFFIX}.tar.gz /
RUN tar xvzf openresty-${OPENRESTY_VERSION}-${OPENRESTY_DIST_SUFFIX}.tar.gz

# setup shared libraries
RUN ln -s /usr/luajit/lib/libluajit-5.1.so.2.1.ROLLING /usr/local/lib/libluajit-5.1.so.2

# setup logging
RUN bash -c 'mkdir -p /var/{run,log/nginx}'
RUN ln -s /dev/stdout /var/log/nginx/access.log
RUN ln -s /dev/stderr /var/log/nginx/error.log

# copy custom configs & scripts
RUN bash -c 'mkdir -p /etc/nginx/{conf,credentials}'
COPY rplocations /opt/openresty/rppresets
COPY conf /opt/openresty/conf
COPY lua /opt/openresty/lua
COPY scripts /opt/openresty/scripts

RUN mkdir -p /var/run/nginx
RUN mkdir -p /etc/nginx/lua

# setup empty document root
RUN mkdir -p /var/www
RUN touch /var/www/index.html
RUN touch /var/www/error.html

# setup version
COPY VERSION /.version

# setup group permissions
RUN chown -R :root /var/log/nginx
RUN chown -R :root /opt/openresty
RUN chown -R :root /etc/nginx
RUN chown -R :root /var/run/nginx
RUN chmod -R g=u /etc/nginx
RUN chmod -R g=u /opt/openresty
RUN chmod -R g=u /var/log/nginx
RUN chmod -R g=u /var/run/nginx
RUN chmod -R 555 /var/www

ENTRYPOINT ["/opt/openresty/scripts/entrypoint.sh"]
