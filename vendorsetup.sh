enable_gms() {
    local enable_gms_flag=${1:-true}
    if [[ "${enable_gms_flag}" == "true" && -f vendor/gapps/arm64/arm64-vendor.mk ]]; then
        export WITH_GMS=true
        export GMS_MAKEFILE=gms.mk
        export TARGET_UNOFFICIAL_BUILD_ID="gms"
        echo -e "\e[32m[INFO]\e[0m gms found. Enabling GMS build."
    else
        export WITH_GMS=false
        export GMS_MAKEFILE=
        unset TARGET_UNOFFICIAL_BUILD_ID
        echo -e "\e[33m[WARN]\e[0m gms not found or disabling GMS. Proceeding with vanilla build."
    fi
}

tg() {
    local action="$1"
    local chat="${TELEGRAM_CHAT:-}"

    if [ -z "${TELEGRAM_TOKEN}" ] || [ -z "${chat}" ]; then
        return 0
    fi

    local api="https://api.telegram.org/bot${TELEGRAM_TOKEN}"

    case "${action}" in
        escape)
            printf '%s' "$2" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g'
            ;;
        send)
            # $2 = text, $3 = optional parse mode (html default)
            local mode="${3:-html}"
            curl -s -o /dev/null "${api}/sendMessage" \
                --data-urlencode "chat_id=${chat}" \
                --data-urlencode "text=${2}" \
                --data-urlencode "parse_mode=${mode}" \
                --data-urlencode "disable_web_page_preview=true"
            ;;
        warn)
            tg send "<b>Warning:</b> $(tg escape "$2")"
            ;;
        error)
            tg send "<b>Error:</b> $(tg escape "$2")"
            ;;
        code)
            tg send "$(tg escape "$2")"$'\n'"<pre>$(tg escape "$3")</pre>"
            ;;
        status)
            tg send "<b>Status:</b> $(tg escape "$2")"
            ;;
        status-reset)
            TELEGRAM_PROGRESS_ID=""
            ;;
        *)
            echo "tg: unknown action '${action}'" >&2
            return 1
            ;;
    esac
}

# Usage: release <device> [--no-build] [--draft]
#   --no-build: release the package that is already in $OUT
#   --draft:    upload a draft release and leave the OTA JSON alone
release() {
    local device="" no_build="" draft="" arg
    for arg in "$@"; do
        case "${arg}" in
            --no-build) no_build=1 ;;
            --draft) draft=1 ;;
            -*)
                echo -e "\e[31m[ERROR]\e[0m Unknown option: ${arg}"
                return 1
                ;;
            *) device="${arg}" ;;
        esac
    done

    if [ -z "${device}" ]; then
        echo "Usage: release <device> [--no-build] [--draft]"
        return 1
    fi

    local gh_repo="${GH_REPO:-Six-Labs/ota}"
    local ota_repo="${OTA_REPO:-git@github.com:Six-Labs/ota.git}"
    local ota_branch="lineage-24.0"
    local keep_releases="${KEEP_RELEASES:-5}"
    local -a extraimages=()

    if [[ "${device}" == "X1" ]]; then
        extraimages=(bootimage dtboimage vendorbootimage)
    fi

    if ! breakfast "${device}"; then
        echo -e "\e[31m[ERROR]\e[0m breakfast ${device} failed."
        tg error "breakfast ${device} failed."
        return 1
    fi

    if [ -z "${no_build}" ]; then
        echo -e "\e[32m[INFO]\e[0m Building ${device} with: ${extraimages[*]:-no extra images}"
        tg send "<b>Release started</b>
<b>Device:</b> $(tg escape "${device}")
<b>Repo:</b> $(tg escape "${gh_repo}")
<b>Extra images:</b> $(tg escape "${extraimages[*]:-none}")"
        tg status "Building"

        if ! m installclean || ! m "${extraimages[@]}" bacon; then
            echo -e "\e[31m[ERROR]\e[0m Build failed for ${device}."
            tg error "Build failed for ${device}. Check the build log."
            return 1
        fi
    fi

    get_prop() {
        grep -h "^${1}=" "${OUT}/system/build.prop" "${OUT}/product/etc/build.prop" 2>/dev/null | \
            head -1 | cut -d= -f2- | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
    }

    local filename type device_variant build_date
    filename="lineage-$(get_prop 'ro.lineage.version').zip"

    if [ ! -f "${OUT}/${filename}" ] || [ ! -f "${OUT}/${filename}.sha256sum" ]; then
        echo -e "\e[31m[ERROR]\e[0m ${OUT}/${filename} or its sha256sum is missing."
        tg error "No package for ${device}: ${filename} is missing."
        return 1
    fi

    # Take the variant from the package, the environment may have changed since
    if [[ "${filename}" == *-gms-* ]]; then
        type="GMS"
        device_variant="${device}_gms"
    else
        type="VANILLA"
        device_variant="${device}"
    fi

    build_date=$(grep -oP '\d{8}(?=-)' <<< "${filename}" | head -1)
    if [ -z "${build_date}" ]; then
        echo -e "\e[31m[ERROR]\e[0m Failed to extract the build date from ${filename}"
        tg error "Failed to extract the build date from ${filename}"
        return 1
    fi
    # Both variants can be released on the same day
    local tag_name="${build_date}-${device_variant}"

    local metadata
    metadata=$(unzip -p "${OUT}/${filename}" META-INF/com/android/metadata 2>/dev/null)

    get_meta() {
        grep -m1 "^${1}=" <<< "${metadata}" | cut -d= -f2- | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
    }

    local sha256 romtype size version datetime os_patch_level os_sdk_level ota_property_files
    sha256=$(awk '{print $1}' "${OUT}/${filename}.sha256sum")
    romtype=$(get_prop 'ro.lineage.releasetype')
    size=$(stat -c%s "${OUT}/${filename}")
    version=$(get_prop 'ro.lineage.build.version')
    datetime=$(get_prop 'ro.build.date.utc')
    os_patch_level=$(get_meta 'post-security-patch-level')
    os_sdk_level=$(get_meta 'post-sdk-level')
    ota_property_files=$(get_meta 'ota-property-files')

    if [ -z "${os_sdk_level}" ]; then
        echo -e "\e[31m[ERROR]\e[0m Failed to read post-sdk-level from ${filename} metadata."
        tg error "Failed to read post-sdk-level from ${filename} metadata."
        return 1
    fi

    if [ -z "${ota_property_files}" ]; then
        echo -e "\e[33m[WARN]\e[0m ota-property-files missing from ${filename} metadata. Streaming updates will be unavailable."
        tg warn "ota-property-files missing from ${filename} metadata. Streaming updates will be unavailable."
    fi

    local release_url="https://github.com/${gh_repo}/releases/download/${tag_name}/${filename}"
    local folder_url="https://github.com/${gh_repo}/releases/tag/${tag_name}"
    local ota_entry
    ota_entry=$(jq -n \
        --argjson datetime "${datetime}" \
        --arg filename "${filename}" \
        --arg os_patch_level "${os_patch_level}" \
        --argjson os_sdk_level "${os_sdk_level}" \
        --arg ota_property_files "${ota_property_files}" \
        --arg sha256 "${sha256}" \
        --argjson size "${size}" \
        --arg romtype "${romtype}" \
        --arg version "${version}" \
        --arg release_url "${release_url}" \
        '[
            {
                datetime: $datetime,
                files: [
                    {
                        filename: $filename,
                        os_patch_level: $os_patch_level,
                        os_sdk_level: $os_sdk_level,
                        ota_property_files: $ota_property_files,
                        sha256: $sha256,
                        size: $size,
                        url: $release_url
                    } | with_entries(select(.value != ""))
                ],
                type: $romtype,
                version: $version
            }
        ]')

    if [ -z "${ota_entry}" ]; then
        echo -e "\e[31m[ERROR]\e[0m Failed to generate the OTA JSON for ${filename}."
        tg error "Failed to generate the OTA JSON for ${filename}."
        return 1
    fi

    echo -e "\e[32m[INFO]\e[0m Generated OTA JSON entry:"
    echo "${ota_entry}"

    local -A image_map=(
        ["bootimage"]="boot.img"
        ["dtboimage"]="dtbo.img"
        ["initbootimage"]="init_boot.img"
        ["vendorbootimage"]="vendor_boot.img"
        ["recoveryimage"]="recovery.img"
    )
    local -a assets=("${OUT}/${filename}" "${OUT}/${filename}.sha256sum")
    local image

    for image in "${extraimages[@]}"; do
        if [ -f "${OUT}/${image_map[${image}]}" ]; then
            assets+=("${OUT}/${image_map[${image}]}")
        else
            echo -e "\e[31m[ERROR]\e[0m ${image_map[${image}]} not found in ${OUT}"
            tg error "${image_map[${image}]} not found in ${OUT}"
            return 1
        fi
    done

    echo -e "\e[32m[INFO]\e[0m Uploading ${#assets[@]} files to ${gh_repo} as ${tag_name}"
    tg status "Uploading ${filename}"
    if ! gh release create "${tag_name}" "${assets[@]}" \
        --repo "${gh_repo}" \
        --title "${device_variant} ${build_date}" \
        --notes "Build ${device_variant} (${type}), ${version}, patch level ${os_patch_level:-unknown}." \
        ${draft:+--draft}; then
        echo -e "\e[31m[ERROR]\e[0m Upload failed, the OTA JSON was not changed."
        tg error "Upload failed for ${filename}"
        return 1
    fi

    if [ -n "${draft}" ]; then
        echo -e "\e[32m[INFO]\e[0m Draft release created, the OTA JSON was not changed."
        return 0
    fi

    # Push the JSON last, so that it never points to a missing package
    local ota_dir
    ota_dir=$(mktemp -d) || return 1
    if ! git clone -q "${ota_repo}" "${ota_dir}"; then
        echo -e "\e[31m[ERROR]\e[0m Failed to clone ${ota_repo}."
        tg error "Failed to clone the OTA repo. ${tag_name} is released without an OTA update."
        rm -rf "${ota_dir}"
        return 1
    fi

    # Keep the JSON files of the other variants
    if git -C "${ota_dir}" rev-parse -q --verify "origin/${ota_branch}" > /dev/null; then
        git -C "${ota_dir}" checkout -q -B "${ota_branch}" "origin/${ota_branch}"
    else
        git -C "${ota_dir}" checkout -q -B "${ota_branch}"
    fi

    echo "${ota_entry}" > "${ota_dir}/${device_variant}.json"
    git -C "${ota_dir}" add "${device_variant}.json"
    if git -C "${ota_dir}" diff --cached --quiet; then
        echo -e "\e[32m[INFO]\e[0m The OTA JSON is already up to date."
    elif ! git -C "${ota_dir}" commit -q -m "${device_variant}: OTA update $(date +%F)" || \
        ! git -C "${ota_dir}" push -q origin "${ota_branch}"; then
        echo -e "\e[31m[ERROR]\e[0m Failed to push the OTA JSON."
        tg error "Failed to push the OTA JSON for ${tag_name}."
        rm -rf "${ota_dir}"
        return 1
    fi
    rm -rf "${ota_dir}"
    echo -e "\e[32m[INFO]\e[0m OTA JSON on ${ota_branch} is ready."

    # Keep only the newest releases of this variant
    local -a old_releases
    local old_tag
    mapfile -t old_releases < <(gh release list --repo "${gh_repo}" --limit 100 --json tagName --jq '.[].tagName' 2>/dev/null | \
        grep -E "^[0-9]{8}-${device_variant}$" | sort -r | tail -n "+$((keep_releases + 1))")
    for old_tag in "${old_releases[@]}"; do
        echo "[INFO] Pruning old release ${old_tag}"
        gh release delete "${old_tag}" --repo "${gh_repo}" --yes --cleanup-tag || true
    done

    echo -e "\e[32m[INFO]\e[0m Release created successfully!"
    tg send "<b>Release complete: ${device} (${type})</b>
<b>Build:</b> <code>$(tg escape "${filename}")</code>
<b>Version:</b> $(tg escape "${version}")
<b>Patch level:</b> $(tg escape "${os_patch_level:-unknown}")
<b>Size:</b> $(( size / 1024 / 1024 )) MiB

<a href=\"$(tg escape "${folder_url}")\">Download</a>"
}

apply_patches() {
    local top="${ANDROID_BUILD_TOP}"
    local patches="${top}/vendor/extra/patches"
    local dir name project projects

    projects=$(cd "${top}" && repo list -p) || return 1

    for dir in "${patches}"/*/; do
        name=$(basename "${dir}")
        project=$(awk -v n="${name}" '{k=$0; gsub("/","_",k)} k==n {print; exit}' <<< "${projects}")

        if [[ -z "${project}" ]]; then
            echo "[WARN] Project for ${name} not found, skip"
            continue
        fi

        echo "Applying patches for project: ${project}"
        if ! git -C "${top}/${project}" am -3 --no-gpg-sign "${dir}"*.patch; then
            echo "Failed to apply patches for project: ${project}"
            git -C "${top}/${project}" am --abort &> /dev/null
        fi
    done
}

sync_extra() {
    local top="${ANDROID_BUILD_TOP:-$PWD}"
    local src="${top}/vendor/extra/extra.xml"
    local dst="${top}/.repo/local_manifests/extra.xml"

    if [[ ! -d "${top}/.repo" || ! -f "${src}" ]]; then
        echo "[ERROR] .repo atau ${src} nggak ketemu"
        return 1
    fi

    mkdir -p "${dst%/*}"
    cp "${src}" "${dst}"

    if ! (cd "${top}" && repo manifest > /dev/null); then
        echo "[ERROR] Manifest invalid, ${dst} dihapus lagi"
        rm -f "${dst}"
        return 1
    fi

    local -a paths
    mapfile -t paths < <(python3 -c '
import sys, xml.etree.ElementTree as ET
for p in ET.parse(sys.argv[1]).getroot().findall("project"):
    print(p.get("path") or p.get("name"))
' "${src}")

    (cd "${top}" && repo sync -c --no-tags --no-clone-bundle -j"$(nproc)" "$@" "${paths[@]}")
}
