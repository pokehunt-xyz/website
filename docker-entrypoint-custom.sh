#!/bin/sh
set -eu

if [ -z "${TRUSTED_IPS:-}" ]; then
    echo "No TRUSTED_IPS provided, skipping real IP configuration."
    export REAL_IP_CONFIG=""
else
    echo "Configuring trusted TRUSTED_IPS..."

    REAL_IP_CONFIG=""
    remaining="$TRUSTED_IPS"

    # Keep looping until there are no more IPs/CIDRs to process
    while [ -n "$remaining" ]; do
        # Extract the next IP/CIDR.
        ip="${remaining%%,*}"

        # Remove the processed IP from the remaining list.
        if [ "$remaining" = "$ip" ]; then
            remaining=""
        else
            remaining="${remaining#*,}"
        fi

        # Remove surrounding whitespace and add config line
        ip=$(echo "$ip" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
        [ -z "$ip" ] && continue
        REAL_IP_CONFIG="${REAL_IP_CONFIG}set_real_ip_from ${ip};
"
    done


    if [ "${TRUSTED_CLOUDFLARE:-false}" = "true" ]; then
        echo "Using Cloudflare CF-Connecting-IP header..."
        REAL_IP_CONFIG="${REAL_IP_CONFIG}real_ip_header CF-Connecting-IP;
"
    else
        echo "Using X-Forwarded-For header..."
        REAL_IP_CONFIG="${REAL_IP_CONFIG}real_ip_header X-Forwarded-For;
"
    fi

    REAL_IP_CONFIG="${REAL_IP_CONFIG}real_ip_recursive on;"

    export REAL_IP_CONFIG
fi

# CrowdSec bouncer
# - CROWDSEC_BOUNCER_API_KEY set: generate the bouncer config from env
# - else, config mounted at $CS_CONF: use it as-is
# - else: bouncer disabled
CS_CONF=/etc/crowdsec/bouncers/crowdsec-nginx-bouncer.conf
CS_NGINX_CONF=/etc/nginx/conf.d/crowdsec_nginx.conf

if [ -n "${CROWDSEC_BOUNCER_API_KEY:-}" ]; then
    echo "Configuring CrowdSec bouncer for ${CROWDSEC_LAPI_URL:=http://crowdsec:8080}..."
    mkdir -p "$(dirname "$CS_CONF")"
    API_KEY="$CROWDSEC_BOUNCER_API_KEY" CROWDSEC_LAPI_URL="$CROWDSEC_LAPI_URL" \
        envsubst '$API_KEY $CROWDSEC_LAPI_URL' < /etc/crowdsec/config_example.conf > "$CS_CONF"
    chmod 600 "$CS_CONF"
fi

if [ -f "$CS_CONF" ]; then
    echo "Enabling CrowdSec bouncer..."
    cp /etc/nginx/crowdsec/crowdsec_nginx.conf "$CS_NGINX_CONF"

    # Lua cosockets need an explicit resolver to resolve the LAPI hostname (e.g. Docker's 127.0.0.11)
    resolver="${CROWDSEC_RESOLVER:-$(awk '/^nameserver/ { print $2; exit }' /etc/resolv.conf)}"
    case "$resolver" in
        *:*) resolver="[$resolver]" ;;
    esac
    if [ -n "$resolver" ]; then
        echo "resolver ${resolver} valid=30s;" >> "$CS_NGINX_CONF"
    fi
else
    echo "No CROWDSEC_BOUNCER_API_KEY or $CS_CONF provided, CrowdSec bouncer disabled."
    rm -f "$CS_NGINX_CONF"
fi

exec /docker-entrypoint.sh "$@"
