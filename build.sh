#!/bin/bash

target_server='repo-dev.litespeedtech.com'
prod_server='rpms.litespeedtech.com'
EPACE='        '
PHP_V=81

PUSH_FLAG='OFF'
lsapi_version=8.6
main_lsapi_version=$(curl -fsSL --connect-timeout 5 --max-time 10 \
    https://raw.githubusercontent.com/litespeedrepo/debian-lsphp/refs/heads/main/lsapi_version 2>/dev/null | tr -d '[:space:]')

if [[ "$main_lsapi_version" =~ ^[0-9]+(\.[0-9]+)*$ ]]; then
    lsapi_version=$main_lsapi_version
fi
version=""
revision=""

source ./functions.sh #2>/dev/null

if [ "$(id -u)" != "0" ]; then
    echo "Error: The user is not root"
    echo "Please run this script as root"
    exit 1
fi

echow(){
    FLAG=${1}
    shift
    echo -e "\033[1m${EPACE}${FLAG}\033[0m${@}"
}

show_help()
{
    echo -e "\033[1mExamples\033[0m"
    echo "${EPACE} ./build.sh [apcu|igbinary|imagick|...|memcached] [noble|bookworm|...|buster] [amd64|arm64]"
    echo "${EPACE} ./build.sh ioncube bookworm amd64"
    echo -e "\033[1mOPTIONS\033[0m"
    echow '--version [NUMBER]'
    echo "${EPACE}${EPACE}Specify package version number"
    echo "${EPACE}${EPACE}Example: ./build.sh apcu noble amd64 --version 5.1.24"
    echow '--revision [NUMBER]'
    echo "${EPACE}${EPACE}Specify package revision number"
    echo "${EPACE}${EPACE}Example: ./build.sh apcu noble amd64 --version 5.1.24 --revision 5"
    echow '--push-flag'
    echo "${EPACE}${EPACE}push packages to dev server."
    echo "${EPACE}${EPACE}Example: ./build.sh apcu noble amd64 --push-flag"
    echow '-H, --help'
    echo "${EPACE}${EPACE}Display help and exit."
    exit 0
}

POSITIONAL_ARGS=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help)
            show_help
            ;;
        --version)
            shift
            version="$1"
            ;;
        --revision)
            shift
            revision="$1"
            ;;
        --push|--push-flag)
            PUSH_FLAG='ON'
            ;;
        *)
            POSITIONAL_ARGS+=("$1")
            ;;
    esac
    shift
done

set -- "${POSITIONAL_ARGS[@]}"
product="$1"
dists="$2"
input_archs="$3"

if [ -z "$product" ]; then
    show_help
fi

if [ -z "${version}" ]; then
    if [ "${product}" == 'lsphp' ]; then
        version=$(curl -fsSL --retry 3 --connect-timeout 5 --max-time 10 \
            https://raw.githubusercontent.com/litespeedrepo/debian-lsphp/refs/heads/main/lsphp_versions \
            | sed -n "s/^php${PHP_V}=//p" | tr -d '[:space:]')
    else
        version="$(grep "${product}=" VERSION.txt | awk -F '=' '{print $2}')"
    fi
    if [ -z "${version}" ]; then
        echo "ERROR: no version found for ${product}, pass --version NUMBER"
        exit 1
    fi
fi

if [ "$product" == 'lsphp' ]; then
    product="${product}${PHP_V}"
else
    product="lsphp${PHP_V}-${product}"
fi

if [ "$dists" = "all" ]; then
    dists="noble jammy focal bookworm bullseye buster resolute"
    echo "The new value for dists is $dists"
fi

if [ -z "$revision" ]; then
    echo "No revision given, checking repo for latest ${product}_${version} release"
    esc_version=${version//./\.}
    esc_version=${esc_version//+/\\+}
    latest=0
    for dist in $dists; do
        repo_url="https://${prod_server}/debian/pool/main/${dist}/"
        repo_list=$(curl -skf --max-time 30 "${repo_url}" 2>/dev/null)
        if [ $? != 0 ] || [ -z "${repo_list}" ]; then
            echo "ERROR: could not fetch ${repo_url}, pass --revision N explicitly."
            exit 1
        fi
        if ! echo "${repo_list}" | grep -q "\.deb"; then
            echo "ERROR: ${repo_url} does not look like a package listing, pass --revision N explicitly."
            exit 1
        fi
        found=$(echo "${repo_list}" | grep -oE "[\"/]${product}_${esc_version}-[0-9]+" | grep -oE "[0-9]+$" | sort -nr | head -n1)
        if [[ "${found}" =~ ^[0-9]+$ ]] && [ "${found}" -gt "${latest}" ]; then
            latest=${found}
        fi
    done
    if [ "${latest}" -eq 0 ]; then
        echo "No prior release of ${product}_${version} found, starting at revision 1"
        revision=1
    else
        revision=$((10#${latest}+1))
        echo "Latest published release is ${latest}, building revision ${revision}"
    fi
fi

if [ -z "$input_archs" ]; then
    echo 'input_archs is not found, use default value amd64'
    archs='amd64'
else
    archs="$input_archs"
fi

list_packages()
{
    echo "##################################################"
    echo " The package building process has finished ! "
    echo "##################################################"
    echo "########### Build Result Content #################"

    for dist in $dists; do
        ls -lR "$BUILD_RESULT_DIR/$dist"
    done

    echo " ################# End of Result #################"

    for dist in $dists; do
        ls -lR "$BUILD_RESULT_DIR/$dist" | grep "${product}_${version}-${revision}+${dist}_.*.deb" >/dev/null
        if [ $? != 0 ]; then
            echo "${product}_${version}-${revision}+${dist}_.*.deb is not found!"
            exit 1
        fi
    done
}

check_input
set_paras
set_build_dir
prepare_source
pbuild_packages
list_packages

if [ "$PUSH_FLAG" = 'ON' ]; then
    upload_to_server
    gen_dev_release
fi
