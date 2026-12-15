# syntax=docker/dockerfile:1

# Single source of truth for the base image. Both the builder and the runner
# stages MUST resolve to the same image: OpenResty/LuaJIT is compiled against
# the builder's libc and then executed on the runner's. Letting the two drift
# apart previously produced a glibc malloc abort in LuaJIT at deploy time.
ARG BASE_IMAGE=ubuntu:26.04

FROM ${BASE_IMAGE} AS builder

ARG OPENRESTY_DEBUG=""

ENV OPENRESTY_VERSION="1.27.1.2"
ENV OPENRESTY_NGINX_CORE_VERSION="1.27.1"
ENV OPENRESTY_NGX_CONNECT_PATCH_VERSION="102101"
ENV OPENRESTY_DIST_SUFFIX="harness"

# setup build capabilities & enable source package retrieval
RUN apt update -y
RUN apt full-upgrade -y
RUN DEBIAN_FRONTEND=noninteractive apt install \
    build-essential \
    ca-certificates \
    tzdata \
    cmake \
    wget \
    git \
    libpcre2-8-0 \
    libpcre2-dev \
    zlib1g \
    zlib1g-dev \
    libjansson-dev \
    libssl-dev \
    gawk \
    -y
RUN DEBIAN_FRONTEND=noninteractive apt remove --purge --auto-remove -y

RUN mkdir -p /tmp/openresty
WORKDIR /tmp/openresty

# prepare sources:
# ----------------
# 1.nginx
RUN wget https://openresty.org/download/openresty-${OPENRESTY_VERSION}.tar.gz
RUN tar xvzf openresty-${OPENRESTY_VERSION}.tar.gz

# 2.connect module
RUN git clone https://github.com/chobits/ngx_http_proxy_connect_module.git
RUN cd ngx_http_proxy_connect_module && git checkout v0.0.7

# 3.jwt module
# Pinned (= upstream release 0.15.0): this was the only module tracking a
# default branch, and it is cloned with submodules, so any push to
# kjdev/nginx-auth-jwt or to nxe-jwx/nxe-json/nxe-phase silently changed the
# C we compile. Two builds of the same fme-proxy commit were not reproducible.
RUN git clone --recurse-submodules https://github.com/kjdev/nginx-auth-jwt
RUN cd nginx-auth-jwt \
    && git checkout --detach 76e0be21811332e3d49c81ec72900b38a9661732 \
    && git submodule update --init --recursive

# 4. digest auth module
RUN git clone https://github.com/mredolatti/nginx-http-auth-digest
RUN cd nginx-http-auth-digest && git checkout e6e0fe8

# 5. proxy-thru module (Harness Code; CI GitClone / make docker-build put this in the build context)
# Tags were not imported in the Harness Code migration. GitHub's v1.1.0 was the
# merge commit 2de9b4a; 355a611 is its second parent and has a byte-identical
# tree (25b7e40), so the module source compiled here still matches v1.1.0.
COPY ngx_http_proxy_thru_module /tmp/openresty/ngx_http_proxy_thru_module

# build openresty with support for modules above
WORKDIR /tmp/openresty/openresty-${OPENRESTY_VERSION}
RUN ./configure \
    ${OPENRESTY_DEBUG} \
    --with-http_stub_status_module \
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

RUN make
RUN make install
RUN make DESTDIR=/tmp/openresty-bin install

# generate distributable package
WORKDIR /tmp/openresty-bin
RUN find . -type f -print > ../dist.lst
RUN tar zcvf /tmp/openresty-${OPENRESTY_VERSION}-${OPENRESTY_DIST_SUFFIX}.tar.gz $(cat ../dist.lst)


# ------------


FROM ${BASE_IMAGE} AS runner-rootfs


ENV OPENRESTY_VERSION="1.27.1.2"
ENV OPENRESTY_DIST_SUFFIX="harness"

# update + upgrade + install share one RUN on purpose: with a separate
# `RUN apt update`, a cached layer keeps a stale package index, so later layers
# silently skip security updates published after that layer was first built.
# Runtime stage needs the shared library, not the headers: libjansson-dev pulled
# a compiler-time package (and its dependencies) into the shipped image.
RUN apt-get update -y \
    && DEBIAN_FRONTEND=noninteractive apt-get full-upgrade -y \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        ca-certificates \
        tzdata \
        libjansson4 \
        libpcre2-8-0 \
        zlib1g \
        gawk \
    && apt-get autoremove -y \
    && rm -rf /var/lib/apt/lists/*

# The base image ships Canonical's pebble service manager (/usr/bin/pebble),
# a Go binary that is not owned by any deb package and is never run by this
# image. Its embedded Go stdlib is what image scanners flag, and apt cannot
# update it. Removing it here is not enough on its own, because the file
# stays in the base layer: see the flattened final stage below.
RUN rm -f /usr/bin/pebble

COPY --from=builder /tmp/openresty-${OPENRESTY_VERSION}-${OPENRESTY_DIST_SUFFIX}.tar.gz /
RUN tar xvzf openresty-${OPENRESTY_VERSION}-${OPENRESTY_DIST_SUFFIX}.tar.gz

RUN ln -s /usr/local/openresty/luajit/lib/libluajit-5.1.so.2.1.ROLLING /usr/local/lib/libluajit-5.1.so.2

RUN bash -c 'mkdir -p /var/{run,log/nginx}'
RUN ln -s /dev/stdout /var/log/nginx/access.log
RUN ln -s /dev/stderr /var/log/nginx/error.log

RUN mkdir -p /var/run/nginx
RUN mkdir -p /etc/nginx/lua

RUN bash -c 'mkdir -p /etc/nginx/{conf,credentials}'
COPY rplocations /opt/openresty/rppresets
COPY conf /opt/openresty/conf
COPY lua /opt/openresty/lua
COPY scripts /opt/openresty/scripts

# setup version
COPY VERSION /.version

# setup empty document root
RUN mkdir -p /var/www
RUN touch /var/www/index.html
RUN touch /var/www/error.html

# setup running user
RUN groupadd --system --gid 101 nginx
RUN useradd --system --gid nginx --no-create-home --home /nonexistent --comment "nginx user" --shell /bin/false --uid 101 nginx
RUN chown -R :nginx /var/log/nginx
RUN chown -R :nginx /opt/openresty
RUN chown -R :nginx /etc/nginx
RUN chown -R :nginx /var/run/nginx
RUN chown -R :nginx /var/www
RUN chmod -R g+rwx /etc/nginx
RUN chmod g+x /opt/openresty/scripts/entrypoint.sh
RUN chmod g+x /opt/openresty/sbin/nginx
RUN chmod g+rw /var/run/nginx
RUN chmod -R 555 /var/www
USER nginx

ENTRYPOINT ["/opt/openresty/scripts/entrypoint.sh"]


# ------------
# Final image: the runner-rootfs filesystem flattened into a single layer so the
# pebble binary deleted above is not carried by the base image layer. The
# runtime configuration of runner-rootfs must be re-declared here, since
# FROM scratch does not inherit it.
FROM scratch AS runner

COPY --from=runner-rootfs / /

ENV PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
ENV OPENRESTY_VERSION="1.27.1.2"
ENV OPENRESTY_DIST_SUFFIX="harness"

USER nginx

ENTRYPOINT ["/opt/openresty/scripts/entrypoint.sh"]
