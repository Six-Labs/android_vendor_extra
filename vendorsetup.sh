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

release() {
    device=${1}
    project="$(basename ${ANDROID_BUILD_TOP})"
    local gh_repo="${GH_REPO:-}"
    local keep_releases="${KEEP_RELEASES:-5}"
    extraimages=""
    pr_branch="lineage-24.0"

    if [[ "${device}" == "X1" ]]; then
        extraimages="bootimage dtboimage initbootimage recoveryimage vendorbootimage" 
    fi

    if [ -z "${gh_repo}" ]; then
        echo -e "\e[31m[ERROR]\e[0m GH_REPO is not set (owner/repo). Skipping release."
        tg error "GH_REPO is not set. Skipping release."
        exit 1
    fi

    if [[ ${WITH_GMS} == "true" ]]; then
        type="GMS"
        device_variant="${device}_gms"
    else
        type="VANILLA"
        device_variant="${device}"
    fi

    extraimages=$(echo "${extraimages}" | xargs)

    echo -e "\e[32m[INFO]\e[0m Starting release for device: ${device} (${type} variant)"
    tg send "<b>Device:</b> $(tg escape "${device}")
<b>Variant:</b> $(tg escape "${type}")
<b>Repo:</b> $(tg escape "${gh_repo}")
<b>Extra images:</b> $(tg escape "${extraimages:-none}")" "Release started"

    tg status-reset
    tg status "Building"

    [[ -d "${ANDROID_BUILD_TOP}/ota" ]] && rm -rf "${ANDROID_BUILD_TOP}/ota"
    git clone git@github.com:Six-Labs/ota.git "${ANDROID_BUILD_TOP}/ota"
    cd "${ANDROID_BUILD_TOP}/ota"
    git checkout -B "${pr_branch}"

    breakfast "${device}"
    m installclean

    build_failed=""
    if [[ -n "${extraimages}" ]]; then
        echo -e "\e[32m[INFO]\e[0m Running m bacon with extraimages for ${device}"
        m "${extraimages}" bacon || build_failed=1
    else
        echo -e "\e[32m[INFO]\e[0m Running m bacon for ${device}"
        m bacon || build_failed=1
    fi

    if [ -n "${build_failed}" ]; then
        echo -e "\e[31m[ERROR]\e[0m Build failed for ${device_variant}."
        tg status "Build failed"
        tg error "Build failed for ${device_variant}. Check the build log."
        cd "${ANDROID_BUILD_TOP}"
        return 1
    fi

    get_prop() {
        local prop="$1"
        grep -h "^${prop}=" "${OUT}/system/build.prop" "${OUT}/product/etc/build.prop" 2>/dev/null | \
        head -1 | cut -d= -f2- | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
    }

    filename="lineage-$(get_prop 'ro.lineage.version').zip"
    tag_name=$(echo "$filename" | grep -oP '(?<=lineage-\d+\.\d+-)(\d{8})(?=-UNOFFICIAL)')

    if [ -z "$tag_name" ]; then
        tag_name=$(echo "$filename" | grep -oP '\d{8}(?=-UNOFFICIAL)')
    fi

    if [ -z "$tag_name" ]; then
        tag_name=$(echo "$filename" | grep -oP '(?<=lineage-\d+\.\d+-)(\d{8})')
    fi

    if [ -z "$tag_name" ]; then
        echo -e "\e[31m[ERROR]\e[0m Failed to extract tag_name (date) from filename: ${filename}"
        tg error "Failed to extract build date from filename: ${filename}"
        exit 1
    fi

    if [ ! -f "${OUT}/${filename}" ]; then
        echo -e "\e[31m[ERROR]\e[0m Build reported success but ${OUT}/${filename} is missing."
        tg status "Build failed"
        tg error "Build produced no package for ${device_variant}: ${filename} is missing."
        cd "${ANDROID_BUILD_TOP}"
        return 1
    fi

    metadata=$(unzip -p "${OUT}/${filename}" META-INF/com/android/metadata 2>/dev/null)

    get_meta() {
        local key="$1"
        grep -m1 "^${key}=" <<< "${metadata}" | cut -d= -f2- | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
    }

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
        exit 1
    fi

    if [ -z "${ota_property_files}" ]; then
        echo -e "\e[33m[WARN]\e[0m ota-property-files missing from ${filename} metadata. Streaming updates will be unavailable."
        tg warn "ota-property-files missing from ${filename} metadata. Streaming updates will be unavailable."
    fi

    release_url="https://github.com/${gh_repo}/releases/download/${tag_name}/$(basename ${filename})"
    folder_url="https://github.com/${gh_repo}/releases/tag/${tag_name}"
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
        --arg release_url "$release_url" \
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

    echo -e "\e[32m[INFO]\e[0m Generated OTA JSON entry:"
    echo "${ota_entry}"

    rm -f "${device_variant}.json"
    echo "${ota_entry}" > "${device_variant}.json"

    git add "${device_variant}.json"
    git commit -m "${device_variant}: OTA update $(date +%F)"
    git push -f origin "${pr_branch}"
    pr_url="https://github.com/Six-Labs/ota/blob/${pr_branch}/${device_variant}.json"
    echo -e "\e[32m[INFO]\e[0m OTA JSON pushed to branch ${pr_branch}."

    cd ..
    echo -e "\e[32m[INFO]\e[0m Deleting the OTA repo from ${ANDROID_BUILD_TOP}/ota."
    rm -rf "${ANDROID_BUILD_TOP}/ota"

    declare -A image_map=(
        ["bootimage"]="${OUT}/boot.img"
        ["dtboimage"]="${OUT}/dtbo.img"
        ["initbootimage"]="${OUT}/init_boot.img"
        ["vendorbootimage"]="${OUT}/vendor_boot.img"
        ["recoveryimage"]="${OUT}/recovery.img"
    )

    local -a assets=("${OUT}/${filename}" "${OUT}/${filename}.sha256sum")

    if [ -n "${extraimages}" ]; then
        extraimages=$(echo "${extraimages}" | xargs)
        echo "[INFO] Initial extraimages value: ${extraimages}"
        tg status "Uploading extra images"

        images=$(echo "${extraimages}" | grep -oP '\b\w*image\w*\b')

        while IFS= read -r image; do
            if [[ -v "image_map[${image}]" ]]; then
                image_path="${image_map[${image}]}"
                if [ -f "${image_path}" ]; then
                    assets+=("${image_path}")
                    tg status "Uploading extra images — $(basename "${image_path}")"
                else
                    echo "[ERROR] ${image_path} not found in ${OUT}"
                    tg error "${image_path} not found in ${OUT}"
                fi
            else
                echo "[ERROR] Unknown extra image: $image"
                tg error "Unknown extra image: ${image}"
            fi
        done <<< "${images}"
    else
        echo "[INFO] No extra images to process."
    fi

    gh release create "${tag_name}" "${assets[@]}" \
        --repo "${gh_repo}" \
        --title "${device_variant} ${tag_name}" \
        --notes "Build ${device_variant} (${type}), ${version}, patch level ${os_patch_level:-unknown}." \
        || return 1

    # Prune: keep only the newest ${keep_releases} releases.
    local -a all_releases
    mapfile -t all_releases < <(gh release list --repo "${gh_repo}" --limit 100 --json tagName --jq '.[].tagName' 2>/dev/null)
    if [ "${#all_releases[@]}" -gt "${keep_releases}" ]; then
        local old_tag
        for old_tag in "${all_releases[@]:${keep_releases}}"; do
            echo "[INFO] Pruning old release ${old_tag}"
            gh release delete "${old_tag}" --repo "${gh_repo}" --yes --cleanup-tag || true
        done
    fi

    echo -e "\e[32m[INFO]\e[0m Release created successfully!"
    if [ -n "${pr_url}" ]; then
        tg status-html "<b>PR:</b> <a href=\"$(tg escape "${pr_url}")\">view on GitHub</a>"
    fi

    tg send "<b>Build:</b> <code>$(tg escape "${filename}")</code>
<b>Version:</b> $(tg escape "${version}")
<b>Patch level:</b> $(tg escape "${os_patch_level:-unknown}")
<b>Size:</b> $(( size / 1024 / 1024 )) MiB

<a href=\"$(tg escape "${folder_url}")\">Download</a>" "Release complete — ${device} (${type})"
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
