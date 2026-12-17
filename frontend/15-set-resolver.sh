#!/bin/sh
set -eu

RESOLVER_FILE="/etc/nginx/resolver.conf"

NAMESERVERS=$(awk '/^nameserver[[:space:]]+/ {
    addr = $2
    if (addr ~ /:/) {
        printf "[%s] ", addr
    } else {
        printf "%s ", addr
    }
}' /etc/resolv.conf | sed 's/[[:space:]]*$//')

if [ -z "$NAMESERVERS" ]; then
    echo "ERROR: No nameserver found in /etc/resolv.conf" >&2
    exit 1
fi

echo "resolver ${NAMESERVERS} valid=10s ipv6=off;" > "$RESOLVER_FILE"

