#!/bin/bash
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=l

apt_retry() {
    local attempt
    for attempt in 1 2 3; do
        if apt-get -o DPkg::Lock::Timeout=120 -o Acquire::Retries=3 "$@"; then
            return 0
        fi
        if [ "$attempt" -lt 3 ]; then sleep 10; fi
    done
    return 1
}

if ! dpkg-query -W -f='${Status}' nginx 2>/dev/null | grep -qx 'install ok installed'; then
    apt_retry -o APT::Update::Error-Mode=any update
    apt_retry install -y --no-install-recommends nginx
fi
nginx -t
systemctl enable --now nginx
printf '%s\n' 'ASB_PACKAGE_RESULT:{"rebootRequired":false,"message":"Nginx is installed and running; sites, TLS and network access require configuration."}'
