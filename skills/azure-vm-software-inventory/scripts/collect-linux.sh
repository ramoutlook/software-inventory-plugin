#!/usr/bin/env sh
set -u

AZURE_RESOURCE_ID=${AZURE_RESOURCE_ID-}

clean() {
    printf '%s' "${1-}" | tr '\t\r\n' '   ' | sed 's/[[:space:]][[:space:]]*/ /g; s/^ //; s/ $//'
}

emit() {
    category=$(clean "${1-}"); name=$(clean "${2-}"); version=$(clean "${3-}")
    vendor=$(clean "${4-}"); architecture=$(clean "${5-}"); state=$(clean "${6-}")
    evidence=$(clean "${7-}"); path=$(clean "${8-}"); port=$(clean "${9-}")
    protocol=$(clean "${10-}"); details=$(clean "${11-}")
    resource_id=$(clean "$AZURE_RESOURCE_ID")
    printf 'SI\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$category" "$name" "$version" "$vendor" "$architecture" "$state" \
        "$evidence" "$path" "$port" "$protocol" "$details" "$resource_id"
}

if [ -r /etc/os-release ]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    os_name=${PRETTY_NAME-${NAME-Unknown Linux}}
    os_version=${VERSION_ID-}
else
    os_name=$(uname -s 2>/dev/null || printf 'Unknown')
    os_version=$(uname -r 2>/dev/null || true)
fi
emit operating-system "$os_name" "$os_version" '' "$(uname -m 2>/dev/null || true)" Active \
    '/etc/os-release+uname' '' '' '' "Kernel=$(uname -r 2>/dev/null || true); Host=$(hostname 2>/dev/null || true)"

package_manager=''
if command -v rpm >/dev/null 2>&1; then
    package_manager=rpm
    rpm -qa --qf '%{NAME}\t%{VERSION}-%{RELEASE}\t%{VENDOR}\t%{ARCH}\n' 2>/dev/null |
    while IFS="$(printf '\t')" read -r name version vendor architecture; do
        emit software "$name" "$version" "$vendor" "$architecture" Installed 'rpm database' '' '' '' ''
    done
elif command -v dpkg-query >/dev/null 2>&1; then
    package_manager=dpkg
    dpkg-query -W -f='${binary:Package}\t${Version}\t${Architecture}\n' 2>/dev/null |
    while IFS="$(printf '\t')" read -r name version architecture; do
        emit software "$name" "$version" '' "$architecture" Installed 'dpkg database' '' '' '' ''
    done
elif command -v apk >/dev/null 2>&1; then
    package_manager=apk
    apk info 2>/dev/null | while IFS= read -r name; do
        line=$(apk info -v "$name" 2>/dev/null | head -n 1)
        version=${line#"$name"-}
        emit software "$name" "$version" '' '' Installed 'apk database' '' '' '' "$line"
    done
elif command -v pkg >/dev/null 2>&1; then
    package_manager=freebsd-pkg
    pkg query '%n\t%v\t%q\t%o' 2>/dev/null |
    while IFS="$(printf '\t')" read -r name version architecture origin; do
        emit software "$name" "$version" '' "$architecture" Installed 'FreeBSD pkg database' "$origin" '' '' ''
    done
else
    emit collection-gap 'Native package inventory' '' '' '' Unknown 'Collector limitation' '' '' '' \
        'No supported rpm, dpkg-query, apk or FreeBSD pkg command was found.'
fi

emit runtime 'Package manager' "$package_manager" '' '' Installed 'command discovery' '' '' '' ''

if command -v dotnet >/dev/null 2>&1; then
    dotnet --list-runtimes 2>/dev/null | while IFS= read -r line; do
        name=$(printf '%s\n' "$line" | awk '{print $1}')
        version=$(printf '%s\n' "$line" | awk '{print $2}')
        path=$(printf '%s\n' "$line" | sed -n 's/.*\[\(.*\)\]$/\1/p')
        emit runtime "$name" "$version" Microsoft '' Installed 'dotnet --list-runtimes' "$path" '' '' "$line"
    done
    dotnet --list-sdks 2>/dev/null | while IFS= read -r line; do
        version=$(printf '%s\n' "$line" | awk '{print $1}')
        path=$(printf '%s\n' "$line" | sed -n 's/.*\[\(.*\)\]$/\1/p')
        emit runtime '.NET SDK' "$version" Microsoft '' Installed 'dotnet --list-sdks' "$path" '' '' "$line"
    done
fi

command_version() {
    cmd=$1; display=$2; shift 2
    if ! command -v "$cmd" >/dev/null 2>&1; then return; fi
    path=$(command -v "$cmd")
    version=$($cmd "$@" 2>&1 | head -n 1)
    emit runtime "$display" "$version" '' '' Installed "$cmd $*" "$path" '' '' ''
}

command_version java Java -version
command_version dotnet '.NET' --version
command_version openssl OpenSSL version
command_version python Python --version
command_version python3 'Python 3' --version
command_version node 'Node.js' --version
command_version npm npm --version
command_version php PHP --version
command_version httpd 'Apache HTTP Server' -v
command_version apache2 'Apache HTTP Server' -v
command_version nginx nginx -v
command_version docker Docker --version
command_version podman Podman --version

if command -v systemctl >/dev/null 2>&1; then
    systemctl list-units --type=service --state=running --no-legend --no-pager 2>/dev/null |
    while IFS= read -r line; do
        name=$(printf '%s\n' "$line" | awk '{print $1}')
        [ -n "$name" ] && emit service "$name" '' '' '' Active 'systemctl' '' '' '' "$line"
    done
elif command -v service >/dev/null 2>&1; then
    service --status-all 2>&1 | while IFS= read -r line; do
        case "$line" in
            *'+'*) emit service "$(printf '%s' "$line" | awk '{print $NF}')" '' '' '' Active 'service --status-all' '' '' '' "$line" ;;
        esac
    done
fi

if command -v ss >/dev/null 2>&1; then
    ss -lntupH 2>/dev/null | while IFS= read -r line; do
        protocol=$(printf '%s\n' "$line" | awk '{print $1}')
        local_address=$(printf '%s\n' "$line" | awk '{print $5}')
        port=${local_address##*:}
        process=$(printf '%s\n' "$line" | sed -n 's/.*users:(("\([^"]*\)".*/\1/p')
        emit listener "$process" '' '' '' 'Exposed locally' 'ss' '' "$port" "$protocol" "$line"
    done
elif command -v netstat >/dev/null 2>&1; then
    netstat -lntup 2>/dev/null | while IFS= read -r line; do
        case "$line" in
            tcp*|udp*)
                protocol=$(printf '%s\n' "$line" | awk '{print $1}')
                local_address=$(printf '%s\n' "$line" | awk '{print $4}')
                port=${local_address##*:}
                process=$(printf '%s\n' "$line" | awk '{print $7}' | sed 's#^[0-9]*/##')
                emit listener "$process" '' '' '' 'Exposed locally' 'netstat' '' "$port" "$protocol" "$line"
                ;;
        esac
    done
fi

for runtime in docker podman; do
    if ! command -v "$runtime" >/dev/null 2>&1; then continue; fi
    version=$($runtime --version 2>&1 | head -n 1)
    emit container-runtime "$runtime" "$version" '' '' Installed "$runtime --version" "$(command -v "$runtime")" '' '' ''
    $runtime ps --format '{{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}' 2>/dev/null |
    while IFS="$(printf '\t')" read -r container image status ports; do
        [ -n "$image" ] && emit container-image "$image" '' '' '' Active "$runtime ps" '' '' '' \
            "Container=$container; Status=$status; Ports=$ports"
    done
done

emit collection-gap 'Manually installed Linux software' '' '' '' Unknown 'Collector limitation' '' '' '' \
    'Unpacked binaries, JARs, application-owned runtimes and container contents require targeted file or application discovery.'
printf 'SI_END\t1\n'
