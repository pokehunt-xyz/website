ARG NGINX_IMAGE=nginx:stable-alpine
ARG CROWDSEC_BOUNCER_VERSION=v1.2.6
ARG CROWDSEC_BOUNCER_SHA256=17ea1e5a4805dd292263dd62a07409a9dfcbd4e9a4b62beca2c15abcda7227ae

FROM node:lts-alpine AS base


# Install node modules
FROM base AS modules
WORKDIR /app

# Install dependencies
COPY package*.json ./
RUN npm ci --omit=dev


# Compile typescript
FROM base AS compiler
WORKDIR /app

COPY --from=modules /app/node_modules ./node_modules
COPY . .

RUN npm run build


# Build the ndk + lua dynamic modules for the exact nginx version of the final image
# (adapted from https://github.com/nginx/docker-nginx/blob/master/modules/Dockerfile.alpine)
FROM ${NGINX_IMAGE} AS lua-modules

SHELL ["/bin/ash", "-exo", "pipefail", "-c"]

RUN apk add --no-cache linux-headers openssl-dev pcre2-dev zlib-dev openssl abuild \
               musl-dev libxslt libxml2-utils make gcc unzip git \
               xz g++ coreutils curl \
    # allow abuild as a root user
    && printf "#!/bin/sh\\nSETFATTR=true /usr/bin/abuild -F \"\$@\"\\n" > /usr/local/bin/abuild \
    && chmod +x /usr/local/bin/abuild \
    && git clone --depth 1 -b ${NGINX_VERSION}-${PKG_RELEASE} https://github.com/nginx/pkg-oss/ /pkg-oss \
    && mkdir /tmp/packages \
    && cd /pkg-oss/alpine \
    && for module in ndk lua; do \
        make abuild-module-$module BASE_VERSION=$NGINX_VERSION NGINX_VERSION=$NGINX_VERSION; \
        apk add $(. ./abuild-module-$module/APKBUILD; echo $makedepends;); \
        make module-$module BASE_VERSION=$NGINX_VERSION NGINX_VERSION=$NGINX_VERSION; \
        find ~/packages -type f -name "*.apk" -exec mv -v {} /tmp/packages/ \;; \
    done


# Download the CrowdSec nginx bouncer (lua library, templates, nginx config)
FROM alpine:3 AS crowdsec-bouncer
ARG CROWDSEC_BOUNCER_VERSION
ARG CROWDSEC_BOUNCER_SHA256
WORKDIR /bouncer

RUN wget -qO bouncer.tgz "https://github.com/crowdsecurity/cs-nginx-bouncer/releases/download/${CROWDSEC_BOUNCER_VERSION}/crowdsec-nginx-bouncer.tgz" \
    && echo "${CROWDSEC_BOUNCER_SHA256}  bouncer.tgz" | sha256sum -c - \
    && tar xzf bouncer.tgz --strip-components=1 \
    && rm bouncer.tgz

# Custom ban page: allow its inline style block in the CSP (style-src) by its sha256 hash
COPY ./nginx/crowdsec-ban.html ./nginx/security-headers.conf /csp/
RUN apk add --no-cache openssl \
    && hash=$(awk 'BEGIN{RS="\001"} {s=index($0,"<style>")+7; e=index($0,"</style>"); printf "%s", substr($0,s,e-s)}' /csp/crowdsec-ban.html | openssl dgst -sha256 -binary | base64) \
    && echo "Ban page style hash: sha256-${hash}" \
    && sed -i "s|__CROWDSEC_BAN_STYLE_HASH__|${hash}|" /csp/security-headers.conf \
    && grep -qF "'sha256-${hash}'" /csp/security-headers.conf \
    && cp /csp/crowdsec-ban.html lua-mod/templates/ban.html


# Final image
# Non-slim image ships the njs module (needed for the CSP nonce)
FROM ${NGINX_IMAGE}

# Lua module (+ ndk) for the CrowdSec bouncer, cjson is a C dependency of the bouncer
RUN --mount=type=bind,target=/tmp/packages/,source=/tmp/packages/,from=lua-modules \
    apk add --no-cache --allow-untrusted \
        /tmp/packages/nginx-module-ndk-${NGINX_VERSION}*.apk \
        /tmp/packages/nginx-module-lua-${NGINX_VERSION}*.apk \
    && apk add --no-cache lua5.1-cjson ca-certificates

# load_module must be in the main context, so prepend it to nginx.conf
# (each `1i` inserts above the previous one -> ndk, lua, js; ndk must be loaded first)
RUN sed -i '1i load_module modules/ngx_http_js_module.so;' /etc/nginx/nginx.conf \
    && sed -i '1i load_module modules/ngx_http_lua_module.so;' /etc/nginx/nginx.conf \
    && sed -i '1i load_module modules/ndk_http_module.so;' /etc/nginx/nginx.conf

# CrowdSec bouncer: lua lib, ban/captcha templates, config template and nginx config.
# The nginx config is copied into conf.d by the entrypoint only when the bouncer is configured.
COPY --from=crowdsec-bouncer /bouncer/lua-mod/lib/ /usr/local/lua/crowdsec/
COPY --from=crowdsec-bouncer /bouncer/lua-mod/templates/ /var/lib/crowdsec/lua/templates/
COPY --from=crowdsec-bouncer /bouncer/lua-mod/config_example.conf /etc/crowdsec/config_example.conf
COPY --from=crowdsec-bouncer /bouncer/nginx/crowdsec_nginx.conf /etc/nginx/crowdsec/crowdsec_nginx.conf
# Plain nginx (not OpenResty): also point lua at resty.core (from nginx-module-lua) and cjson (from lua5.1-cjson)
RUN sed -i "s|^lua_package_path .*|lua_package_path '/usr/local/lua/crowdsec/?.lua;/usr/share/nginx-luajit-2.1/?.lua;;';|" /etc/nginx/crowdsec/crowdsec_nginx.conf \
    && sed -i "1a lua_package_cpath '/usr/lib/lua/5.1/?.so;;';" /etc/nginx/crowdsec/crowdsec_nginx.conf \
    && grep -q '^lua_package_path .*nginx-luajit' /etc/nginx/crowdsec/crowdsec_nginx.conf

COPY ./nginx/csp.js /etc/nginx/njs/csp.js
COPY ./nginx/template.conf /etc/nginx/templates/default.conf.template
COPY --from=crowdsec-bouncer /csp/security-headers.conf /etc/nginx/snippets/security-headers.conf
COPY --from=compiler /app/dist /var/www/html/

COPY docker-entrypoint-custom.sh /docker-entrypoint-custom.sh
RUN chmod +x /docker-entrypoint-custom.sh

# Remove Docker image default stdout/stderr log symlinks
RUN rm -f /var/log/nginx/access.log /var/log/nginx/error.log \
    && mkdir -p /var/log/nginx

EXPOSE 3000

ENTRYPOINT ["/docker-entrypoint-custom.sh"]
CMD ["nginx", "-g", "daemon off;"]
