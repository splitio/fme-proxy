DOCKER ?= docker
CURL ?= curl
OS ?= ubuntu
DEBUG ?= false
DEBUG_ENABLED = $(filter 1,$(DEBUG))
OPENRESTY_DEBUG = $(if $(DEBUG_ENABLED),--with-debug,)
IMAGE_SUFFIX = $(if $(DEBUG_ENABLED),-debug,)
# debug images get versioned tags only, never a floating "latest"
latest_tag = $(if $(DEBUG_ENABLED),,-t splitsoftware/fme-proxy:$(1))
PLATFORM ?= linux/arm64/v8,linux/amd64
LOCAL_PLAIN_PORT ?= 3127
LOCAL_TLS_PORT ?= 3128
LOCAL_MTLS_PORT ?= 3129
LOCAL_BASIC_PORT ?= 3130
LOCAL_BEARER_PORT ?= 3131
LOCAL_DIGEST_PORT ?= 3132
LOCAL_REVERSE_PORT ?= 8000
TARGET ?= "https://sdk.split.io/version"

VERSION := $(shell head -n1 VERSION)
PROXY_THRU_REPO ?= https://git0.harness.io/l7B_kbSEQD2wjrM7PShm5w/PROD/Harness_Split/ngx_http_proxy_thru_module.git
PROXY_THRU_REF ?= 67c12b1ed3f9325b80619d6924965372c9525905

default: help

## Clone Split-owned proxy-thru module from Harness Code into the Docker build context
proxy-thru:
	@if [ ! -d ngx_http_proxy_thru_module/.git ]; then git clone $(PROXY_THRU_REPO) ngx_http_proxy_thru_module; fi
	git -C ngx_http_proxy_thru_module fetch origin
	git -C ngx_http_proxy_thru_module checkout --detach $(PROXY_THRU_REF)

## Build docker image (accepts OS=[ubuntu|redhat] and DEBUG=1)
docker-build: proxy-thru
	$(DOCKER) build --build-arg OPENRESTY_DEBUG="$(OPENRESTY_DEBUG)" -t fme-proxy:$(OS)-$(VERSION)$(IMAGE_SUFFIX) -f $(OS)/Dockerfile .

## Run previously built docker image (accepts LOCAL_<server>_PORT to change the local binding)
docker-run:
	$(DOCKER) run \
		--rm \
		--name fme-proxy-$(OS)-$(VERSION) \
		-p "8080:80" \
		-p "$(LOCAL_PLAIN_PORT):3127" \
		-p "$(LOCAL_TLS_PORT):3128" \
		-p "$(LOCAL_MTLS_PORT):3129" \
		-p "$(LOCAL_BASIC_PORT):3130" \
		-p "$(LOCAL_BEARER_PORT):3131" \
		-p "$(LOCAL_DIGEST_PORT):3132" \
		-p "$(LOCAL_REVERSE_PORT):8000" \
		-e TZ="UTC" \
		-e HP_PROXIES=plain,tls,mtls,basic,digest,bearer \
		-e HP_DEBUG_CONF="true" \
		-e HP_plain_PORT=3127 \
		-e HP_tls_PORT=3128 \
		-e HP_tls_SSL="true" \
		-e HP_tls_SSL_CERTIFICATE=/etc/ssl/proxy/proxy.crt \
		-e HP_tls_SSL_PRIVATE_KEY=/etc/ssl/proxy/proxy.key \
		-e HP_mtls_PORT=3129 \
		-e HP_mtls_SSL="true" \
		-e HP_mtls_SSL_CERTIFICATE=/etc/ssl/proxy/proxy.crt \
		-e HP_mtls_SSL_PRIVATE_KEY=/etc/ssl/proxy/proxy.key \
		-e HP_mtls_SSL_CLIENT_CERTIFICATE=/etc/ssl/proxy/ca.crt \
		-e HP_basic_PORT=3130 \
		-e HP_basic_SSL="true" \
		-e HP_basic_SSL_CERTIFICATE=/etc/ssl/proxy/proxy.crt \
		-e HP_basic_SSL_PRIVATE_KEY=/etc/ssl/proxy/proxy.key \
		-e HP_basic_AUTH=basic \
		-e HP_basic_AUTH_BASIC_PASSWD=/etc/nginx/passwd/basic.passwd \
		-e HP_bearer_PORT=3131 \
		-e HP_bearer_SSL="true" \
		-e HP_bearer_SSL_CERTIFICATE=/etc/ssl/proxy/proxy.crt \
		-e HP_bearer_SSL_PRIVATE_KEY=/etc/ssl/proxy/proxy.key \
		-e HP_bearer_AUTH=bearer \
		-e HP_bearer_AUTH_BEARER_JWKS=/etc/nginx/keys/keys.jwks \
		-e HP_digest_PORT=3132 \
		-e HP_digest_AUTH=digest \
		-e HP_digest_AUTH_DIGEST_PASSWD=/etc/nginx/passwd/digest.passwd \
		-e HP_PROXIES=reverse \
		-e HP_DEBUG_CONF="true" \
		-e HP_reverse_PORT=8000 \
		-e HP_reverse_TYPE=REVERSE \
		-e HP_reverse_LOCATIONS=PRESET:fme-stage \
		--volume "${PWD}/certs/proxy/:/etc/ssl/proxy" \
		--volume "${PWD}/passwd:/etc/nginx/passwd" \
		--volume "${PWD}/keys:/etc/nginx/keys" \
		fme-proxy:$(OS)-$(VERSION)$(IMAGE_SUFFIX)

## Starts a shell in a local container (accepts OS=xxx)
shell:
	$(DOCKER) exec -it fme-proxy-$(OS)-$(VERSION) bash

## Make a proxied request using a TLS endpoint with no auth (accepts TARGET=xxx)
req_noauth_tls:
	$(CURL) \
		-v \
		--proxy https://harness-fproxy:$(LOCAL_TLS_PORT) \
		--proxy-cacert certs/client/ca.crt \
		-XGET $(TARGET)

## Make a proxied request using an mTLS endpoint with no auth (accepts TARGET=xxx)
req_noauth_mtls:
	$(CURL) \
		-v \
		--proxy https://harness-fproxy:$(LOCAL_MTLS_PORT) \
		--proxy-cacert certs/client/ca.crt \
		--proxy-cert certs/client/client.crt \
		--proxy-key certs/client/client.key \
		-XGET $(TARGET)

## Make a proxied request using a TLS endpoint with basic auth (accepts TARGET=xxx)
req_basic_tls:
	$(CURL) \
		-v \
		--proxy https://harness-fproxy:$(LOCAL_BASIC_PORT) \
		--proxy-basic \
		--proxy-user "doc:lleguevolando" \
		--proxy-cacert certs/client/ca.crt \
		-XGET $(TARGET)

## Make a proxied request using a TLS endpoint with bearer auth (accepts TARGET=xxx)
req_bearer_tls:
	$(CURL) \
		-v \
		--proxy https://harness-fproxy:$(LOCAL_BEARER_PORT) \
		--proxy-cacert certs/client/ca.crt \
		--proxy-header 'Proxy-Authorization: Bearer $(TOKEN)' \
		-XGET $(TARGET)

## Make a proxied request using a plain/text endpoint with digest auth (accepts TARGET=xxx)
req_digest_plain:
	$(CURL) \
		-v \
		--proxy http://harness-fproxy:$(LOCAL_DIGEST_PORT) \
		--proxy-digest \
		--proxy-user "doc:lleguevolando" \
		-XFGET $(TARGET)

## Build multi-platform images for release and push them to dockerhub (accepts DEBUG=1)
images_release: proxy-thru
	@docker buildx version &> /dev/null|| (echo "docker buildx plugin is required to build multi-platform images" && exit 1)
	@docker buildx ls | awk 'BEGIN { RET=1 } /^xbuilder/  { RET = !($$2 == "docker-container")} END { exit RET }' || \
		(echo "to build cross platforms a builder instance of type 'docker-container' named 'xbuilder' is required" && exit 1)
	$(DOCKER) buildx build  \
		--builder xbuilder \
		--pull \
		--platform $(PLATFORM) \
		--build-arg OPENRESTY_DEBUG="$(OPENRESTY_DEBUG)" \
		$(call latest_tag,latest) \
		$(call latest_tag,ubuntu-latest) \
		-t splitsoftware/fme-proxy:$(VERSION)$(IMAGE_SUFFIX) \
		-t splitsoftware/fme-proxy:ubuntu-$(VERSION)$(IMAGE_SUFFIX) \
		--push \
		-f ubuntu/Dockerfile .
	$(DOCKER) buildx build  \
		--builder xbuilder \
		--pull \
		--platform $(PLATFORM) \
		--build-arg OPENRESTY_DEBUG="$(OPENRESTY_DEBUG)" \
		$(call latest_tag,redhat-latest) \
		-t splitsoftware/fme-proxy:redhat-$(VERSION)$(IMAGE_SUFFIX) \
		--push \
		-f redhat/Dockerfile .
	@echo "Images created. Make sure everything works ok, and then run the following commands to push them."
	@echo "$(DOCKER) push splitsoftware/fme-proxy:$(VERSION)$(IMAGE_SUFFIX)"
	@echo "$(DOCKER) push splitsoftware/fme-proxy:ubuntu-$(VERSION)$(IMAGE_SUFFIX)"
	@echo "$(DOCKER) push splitsoftware/fme-proxy:redhat-$(VERSION)$(IMAGE_SUFFIX)"
	$(if $(DEBUG_ENABLED),,@echo "$(DOCKER) push splitsoftware/fme-proxy:latest")
	$(if $(DEBUG_ENABLED),,@echo "$(DOCKER) push splitsoftware/fme-proxy:ubuntu-latest")
	$(if $(DEBUG_ENABLED),,@echo "$(DOCKER) push splitsoftware/fme-proxy:redhat-latest")

# -----------------

## test scripts
test-scripts:
	bash tests/scripts/test_genconf.sh
	bash tests/scripts/test_debug_build.sh

## Smoke-test the production proxy topology against a built Red Hat image
redhat-startup-smoke:
	bash tests/scripts/test_redhat_startup.sh $(or $(IMAGE),fme-proxy:redhat-$(VERSION)$(IMAGE_SUFFIX))

# internal use macros
platform_str		= $(if $(PLATFORM),--platform $(PLATFORM),)

# Help target borrowed from: https://docs.cloudposse.com/reference/best-practices/make-best-practices/
## This help screen
help:
	@printf "Available targets:\n\n"
	@awk '/^[a-zA-Z\-\_0-9%:\\]+/ { \
	    helpMessage = match(lastLine, /^## (.*)/); \
		if (helpMessage) { \
		    helpCommand = $$1; \
		    helpMessage = substr(lastLine, RSTART + 3, RLENGTH); \
		    gsub("\\\\", "", helpCommand); \
		    gsub(":+$$", "", helpCommand); \
		    printf "  \x1b[32;01m%-35s\x1b[0m %s\n", helpCommand, helpMessage; \
		} \
	    } \
	    { lastLine = $$0 }' $(MAKEFILE_LIST) | sort -u
	@printf "\n"
