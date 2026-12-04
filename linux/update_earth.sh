#!/usr/bin/env bash

set -Eeuo pipefail

# Live Earth wallpaper - Fedora Rawhide / KDE Plasma / dual monitor
# Lightning McQueen V6
# V6: retains V5's `identify -ping` source geometry/header gate and adds a
# permanent built-in -Profile mode. Profiling is observational only: normal
# execution semantics, validation, rendering, transactions, and publication
# ordering remain unchanged.

# -----------------------------------------------------------------------------
# Configuration
# -----------------------------------------------------------------------------

TARGET_DIR="/mnt/Stuuff/Live Earth"                 # D:\Live Earth on Windows
ALIAS_DIR="$TARGET_DIR/.links/rawhide"
OTHER_ALIAS_DIR="$TARGET_DIR/.links/vibranium"
STATE_DIR="$HOME/.local/state/live-earth"

SOURCE_CANONICAL="$TARGET_DIR/source.jpg"
LEFT_CANONICAL="$TARGET_DIR/left.png"
RIGHT_CANONICAL="$TARGET_DIR/right.png"

NOAA_DIR_URL="https://cdn.star.nesdis.noaa.gov/GOES19/ABI/FD/GEOCOLOR/"

# Plasma screen assignment is determined dynamically each run by sorting
# screenGeometry(i).x from left to right inside the Plasma script.

# Right - 25% of the fetched full-disk image; wide view.
RIGHT_CROP="7232x4068+0+138"

# Left - ~3x centered Texas / Gulf zoom of $RIGHT_CROP.
LEFT_CROP="2400x1350+2416+1497"

OUTPUT_SIZE="1920x1080"
EXPECTED_SOURCE_GEOMETRY="10848x10848"
EXPECTED_OUTPUT_GEOMETRY="$OUTPUT_SIZE"
NOAA_SOURCE_NAME_REGEX="[0-9]{11}_GOES19-ABI-FD-GEOCOLOR-${EXPECTED_SOURCE_GEOMETRY}[.]jpg"
MIN_SOURCE_BYTES=100000

RESIZE_FILTER="Lanczos"
OUTPUT_UNSHARP="0x0.75"
IMAGE_DEPTH=8
PNG_COMPRESSION_LEVEL=0
PNG_COMPRESSION_FILTER=0
IMAGEMAGICK_RENDER_THREAD_LIMIT=8
IMAGEMAGICK_QUALITY_THREAD_LIMIT=4
IMAGEMAGICK_SOURCE_IDENTIFY_THREAD_LIMIT=2
IMAGEMAGICK_RENDERSET_IDENTIFY_THREAD_LIMIT=2
IMAGEMAGICK_REUSE_IDENTIFY_THREAD_LIMIT=1
OPENMP_RENDER_PROC_BIND=close
OPENMP_RENDER_PLACES=cores
OPENMP_RENDER_WAIT_POLICY=passive
QUALITY_SAMPLE_FORMAT=ppm

PLASMA_IMAGE_PLUGIN="org.kde.image"
PLASMA_FILL_MODE=2  # PreserveAspectCrop = Fill

# NOAA/STAR missing-data fill artifact detector.
BAD_FILL_COLOR="#8CBEF9"
QUALITY_SAMPLE_SIZE=256
REJECT_BAD_PIXEL_COUNT=100
BAD_FILL_FUZZ_PERCENT="1%"
REJECT_BAD_COMPONENT_AREA=64
REJECT_BAD_COMPONENT_MIN_WIDTH=8
REJECT_BAD_COMPONENT_MIN_HEIGHT=8
REJECT_BAD_COMPONENT_DENSITY_PERCENT=75

PLM_REFRESH_MARKER="$STATE_DIR/plm-refresh"

# Shared source metadata only: this records which exact NOAA archive filename
# source.jpg/left.png/right.png were built from. Per-OS applied tracking stays
# exclusively in each OS's .last-applied file.
SOURCE_NAME_CANONICAL="$TARGET_DIR/.source-name"
APPLIED_MARKER="$ALIAS_DIR/.last-applied"
OTHER_APPLIED_MARKER="$OTHER_ALIAS_DIR/.last-applied"

TEMP_FILE=""
LEFT_SAMPLE_CANDIDATE=""
RIGHT_SAMPLE_CANDIDATE=""
LEFT_CANDIDATE=""
RIGHT_CANDIDATE=""
SOURCE_NAME_CANDIDATE=""
RUN_DIR=""
CURRENT_SOURCE_NAME=""
LEFT_ALIAS_CREATED=0
RIGHT_ALIAS_CREATED=0
APPLY_STARTED=0
VERBOSE=0
PROFILE=0
PROFILE_TOTAL_START_US=0
PROFILE_SUMMARY_PRINTED=0
declare -a PROFILE_PHASE_NAMES=()
declare -a PROFILE_PHASE_US=()

# -----------------------------------------------------------------------------
# Small helpers
# -----------------------------------------------------------------------------

info()    { printf '[+] %s\n' "$*"; }
verbose() { if (( VERBOSE )); then printf '[v] %s\n' "$*"; fi; }
warn()    { printf '[!] %s\n' "$*" >&2; }
die()     { warn "$*"; exit 1; }

# Built-in production profiler. EPOCHREALTIME is a Bash builtin, so profiling
# does not add an external timing dependency. Durations are stored as integer
# microseconds and printed only when -Profile/-p/--profile is requested.
profile_begin() {
    local __var_name="$1"
    if (( PROFILE )); then
        printf -v "$__var_name" '%s' "${EPOCHREALTIME/.}"
    else
        printf -v "$__var_name" '%s' 0
    fi
}

profile_end() {
    local label="$1"
    local start_us="$2"
    local end_us

    (( PROFILE )) || return 0
    end_us="${EPOCHREALTIME/.}"
    PROFILE_PHASE_NAMES+=("$label")
    PROFILE_PHASE_US+=("$(( end_us - start_us ))")
}

profile_format_seconds() {
    local us="$1"
    printf '%d.%03d' "$(( us / 1000000 ))" "$(( (us % 1000000) / 1000 ))"
}

profile_print_summary() {
    local total_end_us total_us accounted_us=0 unaccounted_us i

    (( PROFILE )) || return 0
    (( PROFILE_SUMMARY_PRINTED == 0 )) || return 0
    PROFILE_SUMMARY_PRINTED=1

    total_end_us="${EPOCHREALTIME/.}"
    total_us="$(( total_end_us - PROFILE_TOTAL_START_US ))"

    for i in "${!PROFILE_PHASE_US[@]}"; do
        accounted_us="$(( accounted_us + PROFILE_PHASE_US[i] ))"
    done

    unaccounted_us="$(( total_us - accounted_us ))"
    (( unaccounted_us >= 0 )) || unaccounted_us=0

    printf '\nProduction profile\n'
    printf '==================\n'
    for i in "${!PROFILE_PHASE_NAMES[@]}"; do
        printf '[PROFILE] %-35s %8s s\n' \
            "${PROFILE_PHASE_NAMES[i]}:" \
            "$(profile_format_seconds "${PROFILE_PHASE_US[i]}")"
    done
    printf '%s\n' '--------------------------------------------------------'
    printf '[PROFILE] %-35s %8s s\n' 'Accounted phases:' "$(profile_format_seconds "$accounted_us")"
    printf '[PROFILE] %-35s %8s s\n' 'Unaccounted/orchestration:' "$(profile_format_seconds "$unaccounted_us")"
    printf '[PROFILE] %-35s %8s s\n' 'TOTAL:' "$(profile_format_seconds "$total_us")"
}

# Diagnostic backstop for failures that are not deliberately handled by the
# script's explicit || / if / rollback logic. It must never perform cleanup,
# rollback, or control-flow decisions; preserve the original failing status.
on_err() {
    local status="$1"
    local line="$2"
    local command="$3"
    local pipeline_statuses="$4"
    local source="${BASH_SOURCE[1]:-${BASH_SOURCE[0]}}"
    local function="${FUNCNAME[1]:-main}"

    if [[ "$pipeline_statuses" == *' '* ]]; then
        warn "Unexpected pipeline failure (exit $status; statuses: $pipeline_statuses) at ${source}:${line} in ${function}(): last command: $command" || :
    else
        warn "Unexpected command failure (exit $status) at ${source}:${line} in ${function}(): $command" || :
    fi

    return "$status"
}

# -E/errtrace propagates ERR into functions, command substitutions, and
# subshells. Expected/tested nonzero statuses remain governed by Bash's normal
# ERR-trap suppression rules and by the script's explicit failure handling.
trap 'on_err "$?" "$LINENO" "$BASH_COMMAND" "${PIPESTATUS[*]}"' ERR

noaa_curl() {
    curl -4 -fLsS \
        --retry 3 \
        --retry-all-errors \
        --connect-timeout 10 \
        --max-time 120 \
        -A "Mozilla/5.0 (X11; Linux x86_64)" \
        "$@"
}

is_regular_nonsymlink_file() {
    [[ -f $1 && ! -L $1 ]]
}

# Failure policy shared with Vibranium:
# - essential state transitions are fatal
# - post-success housekeeping is best-effort/nonfatal
# - unexpected rollback/recovery state is preserved and causes refusal

# -----------------------------------------------------------------------------
# High-level workflow
# -----------------------------------------------------------------------------

prepare_reuse() {
    local rawhide_pair vibranium_pair rawhide_applied vibranium_applied
    local profile_start=0

    profile_begin profile_start
    CURRENT_SOURCE_NAME="$(read_source_name_marker "$SOURCE_NAME_CANONICAL")"
    [ -n "$CURRENT_SOURCE_NAME" ] \
        || die "Shared NOAA source-name state is missing or invalid. Run a normal fetch once to establish filename-based state."

    shared_canonicals_valid "$CURRENT_SOURCE_NAME" \
        || die "Cannot reuse the shared images. Leaving the current desktop unchanged."

    rawhide_pair="$(latest_complete_alias_pair_epoch "$ALIAS_DIR")"
    vibranium_pair="$(latest_complete_alias_pair_epoch "$OTHER_ALIAS_DIR")"
    rawhide_applied="$(read_source_name_marker "$APPLIED_MARKER")"
    vibranium_applied="$(read_source_name_marker "$OTHER_APPLIED_MARKER")"
    profile_end 'Reuse state validation' "$profile_start"

    verbose "Reuse state validated against shared canonical source: $CURRENT_SOURCE_NAME"
    verbose "Rawhide alias directory: $ALIAS_DIR"
    verbose "Vibranium alias directory: $OTHER_ALIAS_DIR"

    printf '[+] %-32s %s\n' 'Shared NOAA source filename:'     "$CURRENT_SOURCE_NAME"
    printf '[+] %-32s %s\n' 'Rawhide complete pair (epoch):'    "${rawhide_pair:-none/incomplete}"
    printf '[+] %-32s %s\n' 'Rawhide last-applied source:'     "${rawhide_applied:-none/unconfirmed}"
    printf '[+] %-32s %s\n' 'Vibranium complete pair (epoch):'  "${vibranium_pair:-none/incomplete}"
    printf '[+] %-32s %s\n' 'Vibranium last-applied source:'   "${vibranium_applied:-none/unconfirmed}"

    if [ "$MODE" = "login" ]; then
        if [ -n "$rawhide_pair" ] \
           && [ -n "$rawhide_applied" ] \
           && [ "$rawhide_applied" = "$CURRENT_SOURCE_NAME" ]; then
            info "Rawhide already has the current shared NOAA frame confirmed as applied. No login refresh needed."
            trap - EXIT
            profile_print_summary
            exit 0
        fi

        if [ -z "$rawhide_pair" ]; then
            info "Rawhide does not have a complete cache-busting alias pair."
            info "Reusing current shared images to self-heal without downloading NOAA."
        elif [ -z "$rawhide_applied" ]; then
            info "Rawhide's last-applied NOAA source filename is not confirmed."
            info "Reusing current shared images to self-heal without downloading NOAA."
        else
            info "Shared NOAA source filename differs from Rawhide's last-applied source."
            info "Reusing current shared images without downloading NOAA."
        fi
    else
        info "Forced reuse-current mode. No NOAA download will be performed."
    fi

    profile_begin profile_start
    create_rawhide_aliases
    profile_end 'Rawhide alias creation' "$profile_start"
}

discover_noaa_source() {
    local previous_source_name previous_key current_key

    info "Discovering latest timestamped GOES-19 GeoColor frame..."
    verbose "NOAA directory: $NOAA_DIR_URL"
    verbose "NOAA archive filename regex: $NOAA_SOURCE_NAME_REGEX"

    # Stream the generated nginx index once and select the greatest timestamped
    # archive filename seen. Do not depend on the server preserving sort order.
    # The href regex itself enforces the fixed 11-digit YYYY+DOY+HHMM key shape.
    CURRENT_SOURCE_NAME="$(
        # -f makes HTTP 4xx/5xx fatal; -sS suppresses progress while preserving
        # curl's detailed error message (including HTTP status) on stderr.
        noaa_curl "$NOAA_DIR_URL" \
        | LC_ALL=C awk -v source_name_regex="$NOAA_SOURCE_NAME_REGEX" '
            match($0, "href=\"" source_name_regex "\"") {
                name = substr($0, RSTART + 6, RLENGTH - 7)
                key = substr(name, 1, 11) + 0

                if (newest == "" || key > newest_key) {
                    newest = name
                    newest_key = key
                }
            }
            END {
                if (newest != "") print newest
            }
        '
    )" || die "Could not read NOAA GeoColor directory. Keeping current wallpapers."

    is_valid_source_name "$CURRENT_SOURCE_NAME" \
        || die "Could not determine a valid timestamped NOAA $EXPECTED_SOURCE_GEOMETRY GeoColor filename. Keeping current wallpapers."

    # The timestamp prefix is YYYY + day-of-year + HHMM. Selection and rollback
    # protection both compare that fixed-width 11-digit value numerically. Refuse
    # an unexpected older archive frame, but do not suppress an equal frame:
    # normal scheduled runs still run normally.
    previous_source_name="$(read_source_name_marker "$SOURCE_NAME_CANONICAL")"
    verbose "Previous shared NOAA frame: ${previous_source_name:-none/unconfirmed}"
    verbose "Discovered NOAA candidate: $CURRENT_SOURCE_NAME"
    if [ -n "$previous_source_name" ]; then
        previous_key="${previous_source_name%%_*}"
        current_key="${CURRENT_SOURCE_NAME%%_*}"
        if (( 10#$current_key < 10#$previous_key )); then
            die "NOAA archive moved backwards from $previous_source_name to $CURRENT_SOURCE_NAME. Keeping current wallpapers."
        fi
    fi

    info "Selected NOAA frame: $CURRENT_SOURCE_NAME"
}

download_source_candidate() {
    local file_size source_url

    [ -n "$TEMP_FILE" ] || die "Internal error: source candidate path was not reserved."
    [ -n "$SOURCE_NAME_CANDIDATE" ] || die "Internal error: source-name candidate path was not reserved."

    source_url="${NOAA_DIR_URL}${CURRENT_SOURCE_NAME}"
    verbose "Downloading NOAA frame: $source_url"
    verbose "Reserved source candidate: $TEMP_FILE"

    local profile_start=0
    profile_begin profile_start
    file_size="$(
        noaa_curl \
            --output "$TEMP_FILE" \
            --write-out '%{size_download}' \
            "$source_url"
    )" || die "Timestamped NOAA frame download failed. Keeping current wallpapers."
    profile_end 'NOAA image download' "$profile_start"

    [[ "$file_size" =~ ^[0-9]+$ ]] \
        || die "Download byte count is invalid. Keeping current wallpapers."
    verbose "Downloaded NOAA source size: $file_size bytes (minimum accepted: > $MIN_SOURCE_BYTES)"
    (( file_size > MIN_SOURCE_BYTES )) || die "Download is unexpectedly small. Keeping current wallpapers."

    # Geometry/header preflight only. The immediately following production render
    # is still the mandatory full-decode gate: if the JPEG cannot be decoded, no
    # generated artifact is accepted and canonical publication never begins.
    profile_begin profile_start
    assert_image_geometries 'NOAA source image' "$IMAGEMAGICK_SOURCE_IDENTIFY_THREAD_LIMIT" --ping \
        "$EXPECTED_SOURCE_GEOMETRY" "$TEMP_FILE" \
        || die "NOAA source image has invalid geometry."
    profile_end 'Source geometry validation (-ping)' "$profile_start"
    verbose "NOAA source geometry validated with identify -ping: $EXPECTED_SOURCE_GEOMETRY"

    printf '%s\n' "$CURRENT_SOURCE_NAME" > "$SOURCE_NAME_CANDIDATE"
    verbose "Staged source-name candidate: $SOURCE_NAME_CANDIDATE"
}

compute_sample_artifact_metrics() {
    local sample_path="$1"

    MAGICK_THREAD_LIMIT="$IMAGEMAGICK_QUALITY_THREAD_LIMIT" magick "$sample_path" \
        -alpha off \
        -fuzz "$BAD_FILL_FUZZ_PERCENT" \
        -fill black +opaque "$BAD_FILL_COLOR" \
        -fill white -opaque "$BAD_FILL_COLOR" \
        -define connected-components:verbose=true \
        -define connected-components:exclude-header=true \
        -connected-components 8 \
        null: 2>&1 \
    | awk \
        -v min_area="$REJECT_BAD_COMPONENT_AREA" \
        -v min_width="$REJECT_BAD_COMPONENT_MIN_WIDTH" \
        -v min_height="$REJECT_BAD_COMPONENT_MIN_HEIGHT" \
        -v min_density="$REJECT_BAD_COMPONENT_DENSITY_PERCENT" '
        # Every data record from `-connected-components ... -verbose` looks like:
        #   <id>: <W>x<H>+<X>+<Y> <cx>,<cy> <area> <mean-color>
        # The mask fed in here is strictly black/white (see -fill above), so
        # every record must be one of those two colors. Anything else -- a
        # record that does not match this shape at all, or a mean-color token
        # we do not recognize as black or white -- means a future ImageMagick
        # changed its verbose text format out from under us. Fail closed
        # (nonzero exit, no metrics line) rather than silently reporting zero
        # bad pixels and letting a real artifact through.
        /^[[:space:]]*[0-9]+:/ {
            objects++

            if ($0 !~ /^[[:space:]]*[0-9]+:[[:space:]]+[0-9]+x[0-9]+\+[0-9]+\+[0-9]+[[:space:]]+[0-9.]+,[0-9.]+[[:space:]]+[0-9]+[[:space:]]+[^[:space:]]+[[:space:]]*$/) {
                format_error = 1
                next
            }

            color = $5

            if (color ~ /^(srgb\(255,255,255\)|gray\(255\)|#FFFFFF)$/) {
                split($2, bbox, /x|\+/)
                width = bbox[1] + 0
                height = bbox[2] + 0
                area = $4 + 0
                total += area

                bbox_area = width * height
                density = (bbox_area > 0) \
                    ? int((area * 100 + bbox_area / 2) / bbox_area) \
                    : 0

                if (area >= min_area \
                    && width >= min_width \
                    && height >= min_height \
                    && density >= min_density \
                    && area > suspicious_area) {
                    suspicious_area = area
                    suspicious_width = width
                    suspicious_height = height
                    suspicious_density = density
                }
            }
            else if (color !~ /^(srgb\(0,0,0\)|gray\(0\)|#000000)$/) {
                format_error = 1
            }
        }
        END {
            if (objects == 0 || format_error) {
                print "compute_sample_artifact_metrics: unrecognized connected-components record format" > "/dev/stderr"
                exit 2
            }

            printf "%d %d %d %d %d\n", \
                total + 0, \
                suspicious_area + 0, suspicious_width + 0, suspicious_height + 0, suspicious_density + 0
        }
    '
}

evaluate_crop_sample_quality() {
    local label="$1"
    local sample_path="$2"
    local total_bad
    local suspicious_area suspicious_width suspicious_height suspicious_density

    local metrics
    if ! metrics="$(compute_sample_artifact_metrics "$sample_path")"; then
        die "Source quality check could not analyze the NOAA $label crop. Keeping current wallpapers, lock screen, and PLM image."
    fi

    read -r \
        total_bad \
        suspicious_area suspicious_width suspicious_height suspicious_density \
        <<<"$metrics"

    verbose "Quality sample [$label]: matching pixels=$total_bad; suspicious component=${suspicious_area}px; bbox=${suspicious_width}x${suspicious_height}; density=${suspicious_density}%"

    if (( total_bad >= REJECT_BAD_PIXEL_COUNT \
          && suspicious_area >= REJECT_BAD_COMPONENT_AREA )); then
        warn "NOAA source failed visual quality check for the $label crop."
        warn "Detected a dense, block-like $BAD_FILL_COLOR-like region in the ${QUALITY_SAMPLE_SIZE}x${QUALITY_SAMPLE_SIZE} sample."
        warn "Total matching pixels: $total_bad; suspicious component: $suspicious_area px; bounding box: ${suspicious_width}x${suspicious_height}; density: ${suspicious_density}%."
        warn "Reject thresholds: total >= $REJECT_BAD_PIXEL_COUNT, component >= $REJECT_BAD_COMPONENT_AREA, width >= $REJECT_BAD_COMPONENT_MIN_WIDTH, height >= $REJECT_BAD_COMPONENT_MIN_HEIGHT, density >= ${REJECT_BAD_COMPONENT_DENSITY_PERCENT}%."
        return 1
    fi

    return 0
}

prepare_candidate_wallpapers() {
    local failed=0
    local sample_geometry="${QUALITY_SAMPLE_SIZE}x${QUALITY_SAMPLE_SIZE}"
    local profile_start=0

    [[ "$BAD_FILL_COLOR" =~ ^#[0-9A-Fa-f]{6}$ ]] \
        || die "BAD_FILL_COLOR must be a 6-digit RGB hex color, for example #8CBEF9."

    info "Creating left close view..."
    info "Creating right wide view..."
    verbose "Render policy: output=$OUTPUT_SIZE; filter=$RESIZE_FILTER; unsharp=$OUTPUT_UNSHARP; depth=$IMAGE_DEPTH; PNG compression=$PNG_COMPRESSION_LEVEL; PNG filter=$PNG_COMPRESSION_FILTER; render thread limit=$IMAGEMAGICK_RENDER_THREAD_LIMIT; OMP_PROC_BIND=$OPENMP_RENDER_PROC_BIND; OMP_PLACES=$OPENMP_RENDER_PLACES; OMP_WAIT_POLICY=$OPENMP_RENDER_WAIT_POLICY; sample format=$QUALITY_SAMPLE_FORMAT"
    verbose "Quality policy: sample=$sample_geometry; format=$QUALITY_SAMPLE_FORMAT; fill=$BAD_FILL_COLOR; fuzz=$BAD_FILL_FUZZ_PERCENT; total threshold=$REJECT_BAD_PIXEL_COUNT; quality-analysis thread limit=$IMAGEMAGICK_QUALITY_THREAD_LIMIT; source-identify-ping=$IMAGEMAGICK_SOURCE_IDENTIFY_THREAD_LIMIT; render-artifact-identify=$IMAGEMAGICK_RENDERSET_IDENTIFY_THREAD_LIMIT; reuse-identify=$IMAGEMAGICK_REUSE_IDENTIFY_THREAD_LIMIT"

    profile_begin profile_start
    OMP_PROC_BIND="$OPENMP_RENDER_PROC_BIND" \
    OMP_PLACES="$OPENMP_RENDER_PLACES" \
    OMP_WAIT_POLICY="$OPENMP_RENDER_WAIT_POLICY" \
    MAGICK_THREAD_LIMIT="$IMAGEMAGICK_RENDER_THREAD_LIMIT" \
    magick "$TEMP_FILE" \
        \( -clone 0 \
            -crop "$LEFT_CROP" \
            +repage \
            -sample "${sample_geometry}!" \
            -depth "$IMAGE_DEPTH" \
            -write "$LEFT_SAMPLE_CANDIDATE" \
            +delete \) \
        \( -clone 0 \
            -crop "$RIGHT_CROP" \
            +repage \
            -sample "${sample_geometry}!" \
            -depth "$IMAGE_DEPTH" \
            -write "$RIGHT_SAMPLE_CANDIDATE" \
            +delete \) \
        \( -clone 0 \
            -crop "$LEFT_CROP" \
            +repage \
            -filter "$RESIZE_FILTER" \
            -resize "$OUTPUT_SIZE" \
            -unsharp "$OUTPUT_UNSHARP" \
            -depth "$IMAGE_DEPTH" \
            -define png:compression-level="$PNG_COMPRESSION_LEVEL" \
            -define png:compression-filter="$PNG_COMPRESSION_FILTER" \
            -write "$LEFT_CANDIDATE" \
            +delete \) \
        \( -clone 0 \
            -crop "$RIGHT_CROP" \
            +repage \
            -filter "$RESIZE_FILTER" \
            -resize "$OUTPUT_SIZE" \
            -unsharp "$OUTPUT_UNSHARP" \
            -depth "$IMAGE_DEPTH" \
            -define png:compression-level="$PNG_COMPRESSION_LEVEL" \
            -define png:compression-filter="$PNG_COMPRESSION_FILTER" \
            -write "$RIGHT_CANDIDATE" \
            +delete \) \
        null: >/dev/null \
        || die "Could not analyze and render NOAA wallpaper candidates. Keeping current wallpapers, lock screen, and PLM image."
    profile_end 'Combined ImageMagick render' "$profile_start"

    profile_begin profile_start
    assert_image_geometries "Generated render artifacts" "$IMAGEMAGICK_RENDERSET_IDENTIFY_THREAD_LIMIT" \
        "$sample_geometry" "$LEFT_SAMPLE_CANDIDATE" \
        "$sample_geometry" "$RIGHT_SAMPLE_CANDIDATE" \
        "$EXPECTED_OUTPUT_GEOMETRY" "$LEFT_CANDIDATE" \
        "$EXPECTED_OUTPUT_GEOMETRY" "$RIGHT_CANDIDATE" \
        || die "Generated render artifacts are invalid."
    profile_end 'Render geometry validation' "$profile_start"
    verbose "Generated sample/output geometry validated in one ImageMagick process."

    profile_begin profile_start
    evaluate_crop_sample_quality "left close view" "$LEFT_SAMPLE_CANDIDATE" || failed=1
    profile_end 'Quality analysis - left' "$profile_start"

    profile_begin profile_start
    evaluate_crop_sample_quality "right wide view" "$RIGHT_SAMPLE_CANDIDATE" || failed=1
    profile_end 'Quality analysis - right' "$profile_start"

    if (( failed )); then
        warn "Rejecting this NOAA frame for both wallpapers."
        warn "Keeping current wallpapers, lock screen, and PLM image."
        exit 0
    fi

    # The quality samples are private scratch files. Once both crops
    # have passed validation they are no longer needed, so remove them before
    # canonical publication rather than relying on the EXIT trap. Successful
    # runs intentionally disable that trap in finalize_success().
    profile_begin profile_start
    rm -f -- "$LEFT_SAMPLE_CANDIDATE" "$RIGHT_SAMPLE_CANDIDATE" \
        || die "Failed to remove temporary quality samples. Keeping current wallpapers, lock screen, and PLM image."
    profile_end 'Quality sample cleanup' "$profile_start"
    LEFT_SAMPLE_CANDIDATE=""
    RIGHT_SAMPLE_CANDIDATE=""

}

publish_fetch() {
    local profile_start=0

    profile_begin profile_start
    install_canonical_set \
        "$TEMP_FILE" \
        "$LEFT_CANDIDATE" \
        "$RIGHT_CANDIDATE" \
        "$SOURCE_NAME_CANDIDATE" \
        "$SOURCE_CANONICAL" \
        "$LEFT_CANONICAL" \
        "$RIGHT_CANONICAL" \
        "$SOURCE_NAME_CANONICAL" \
        || die "Failed to publish canonical image/source-name set."
    profile_end 'Canonical publication' "$profile_start"
    verbose "Published canonical source/image/source-name set successfully."

    TEMP_FILE=""
    LEFT_CANDIDATE=""
    RIGHT_CANDIDATE=""
    SOURCE_NAME_CANDIDATE=""

    if rmdir -- "$RUN_DIR"; then
        verbose "Removed empty fetch staging directory: $RUN_DIR"
        RUN_DIR=""
    else
        warn "Could not remove fetch staging directory; preserving it for inspection: $RUN_DIR"
    fi

    profile_begin profile_start
    create_rawhide_aliases
    profile_end 'Rawhide alias creation' "$profile_start"

    # Windows is offline while Fedora runs; preserve its stored alias paths.
    # Retarget the entire left/right alias set as one rollback transaction.
    profile_begin profile_start
    retarget_hardlink_set \
        "$OTHER_ALIAS_DIR" \
        'left_*.png' "$LEFT_CANONICAL" \
        'right_*.png' "$RIGHT_CANONICAL" \
        || die "Failed to retarget Windows alias set transactionally."
    profile_end 'Vibranium alias retarget' "$profile_start"
    verbose "Retargeted Vibranium stored alias set to the new shared canonicals."

}

reserve_fetch_candidates() {
    # One private staging directory gives the whole fetch a unique namespace with
    # a single mktemp call. Candidate names inside it can therefore be fixed.
    RUN_DIR="$(mktemp -d "$TARGET_DIR/.run_${EPOCH}.XXXXXX")"

    TEMP_FILE="$RUN_DIR/source.candidate.jpg"
    LEFT_SAMPLE_CANDIDATE="$RUN_DIR/left-sample.candidate.$QUALITY_SAMPLE_FORMAT"
    RIGHT_SAMPLE_CANDIDATE="$RUN_DIR/right-sample.candidate.$QUALITY_SAMPLE_FORMAT"
    LEFT_CANDIDATE="$RUN_DIR/left.candidate.png"
    RIGHT_CANDIDATE="$RUN_DIR/right.candidate.png"
    SOURCE_NAME_CANDIDATE="$RUN_DIR/source-name.candidate"

    verbose "Reserved private fetch staging directory: $RUN_DIR"
    verbose "Reserved fetch candidates:"
    verbose "  source: $TEMP_FILE"
    verbose "  left sample: $LEFT_SAMPLE_CANDIDATE"
    verbose "  right sample: $RIGHT_SAMPLE_CANDIDATE"
    verbose "  left output: $LEFT_CANDIDATE"
    verbose "  right output: $RIGHT_CANDIDATE"
    verbose "  source-name: $SOURCE_NAME_CANDIDATE"
}

prepare_fetch() {
    local profile_start=0

    profile_begin profile_start
    reserve_fetch_candidates
    profile_end 'Fetch staging reservation' "$profile_start"

    profile_begin profile_start
    discover_noaa_source
    profile_end 'NOAA directory discovery' "$profile_start"

    download_source_candidate
    prepare_candidate_wallpapers
    publish_fetch
}

apply_plasma_wallpapers() {
    local left_uri="file://${LEFT_WALLPAPER// /%20}"
    local right_uri="file://${RIGHT_WALLPAPER// /%20}"
    local plasma_script
    local profile_start=0

    plasma_script="$(
        cat <<EOF_JS
const leftImage = "${left_uri}";
const rightImage = "${right_uri}";
const imagePlugin = "${PLASMA_IMAGE_PLUGIN}";
const fillMode = ${PLASMA_FILL_MODE};
EOF_JS
        plasma_screen_routing_js
        printf '\n'
        cat <<'EOF_JS'
const leftScreen = screens[0].screen;
const rightScreen = screens[1].screen;

function setWallpaper(screen, image) {
    const desktop = desktopForScreen(screen);
    if (desktop === null || desktop === undefined) {
        throw new Error("No Plasma desktop found for screen " + screen);
    }

    desktop.wallpaperPlugin = imagePlugin;
    desktop.currentConfigGroup = ["Wallpaper", imagePlugin, "General"];
    desktop.writeConfig("Image", image);
    desktop.writeConfig("FillMode", fillMode);
    desktop.reloadConfig();
}

setWallpaper(leftScreen, leftImage);
setWallpaper(rightScreen, rightImage);
EOF_JS
    )"

    info "Applying monitor-specific Plasma wallpapers..."
    APPLY_STARTED=1

    profile_begin profile_start
    plasma_eval_script "$plasma_script" >/dev/null \
        || die "Failed to apply wallpapers to Plasma. Generated files were kept because Plasma may already reference one of them."
    profile_end 'Plasma wallpaper apply' "$profile_start"
    verbose "Plasma wallpaper apply completed for both routed screens."
}

apply_lock_screen() {
    local lockscreen_uri="file://${CANONICAL_WALLPAPER// /%20}"
    local profile_start=0

    info "Updating Plasma lock-screen wallpaper..."

    profile_begin profile_start
    kwriteconfig6 \
        --file kscreenlockerrc \
        --group Greeter \
        --group Wallpaper \
        --group "$PLASMA_IMAGE_PLUGIN" \
        --group General \
        --key Image \
        "$lockscreen_uri" \
        || die "Failed to update Plasma lock-screen wallpaper. Generated files were kept because Plasma may already reference them."
    profile_end 'Plasma lock-screen update' "$profile_start"
    verbose "Plasma lock-screen image committed: $CANONICAL_WALLPAPER"
}

cleanup_old_rawhide_aliases() {
    local stem current file name
    local -a stale_aliases=()

    for stem in left right; do
        if [ "$stem" = left ]; then
            current="$LEFT_WALLPAPER"
        else
            current="$RIGHT_WALLPAPER"
        fi

        # Enumerate only aliases that match the exact generated filename grammar.
        # Anything else in the directory is deliberately left untouched.
        for file in "$ALIAS_DIR"/${stem}_*.png; do
            is_regular_nonsymlink_file "$file" || continue
            name="${file##*/}"
            [[ "$name" =~ ^${stem}_[0-9]+[.]png$ ]] || continue
            [ "$file" = "$current" ] || stale_aliases+=("$file")
        done
    done

    # Old-alias removal is post-success housekeeping. Remove the complete stale
    # set in one command; failure remains nonfatal and leaves diagnostics behind.
    if (( ${#stale_aliases[@]} )) \
       && ! rm -f -- "${stale_aliases[@]}"; then
        warn "Could not remove one or more old Rawhide aliases; continuing."
    fi
}

print_success_summary() {
    local other_applied="$1"

    echo
    if [ "$MODE" = "fetch" ]; then
        info "Success! (timestamped NOAA frame accepted and published)"
    else
        info "Success! (reused current shared images; no NOAA download)"
    fi

    printf '%-19s %s (%s)\n' 'Left monitor:'       "$LEFT_WALLPAPER" "$OUTPUT_SIZE"
    printf '%-19s %s (%s)\n' 'Right monitor:'      "$RIGHT_WALLPAPER" "$OUTPUT_SIZE"
    printf '%-19s %s\n'      'Lock-screen / PLM:' "$CANONICAL_WALLPAPER"
    printf '%-19s %s\n'      'NOAA source:'       "$SOURCE_CANONICAL"
    printf '%-19s %s\n'      'NOAA frame:'        "$CURRENT_SOURCE_NAME"
    printf '%-19s %s\n'      'Vibranium frame:'   "${other_applied:-none/unconfirmed}"
}

finalize_success() {
    local other_applied
    local profile_start=0

    profile_begin profile_start
    cleanup_old_rawhide_aliases
    profile_end 'Old alias cleanup' "$profile_start"

    # Tell the PLM watcher which validated Rawhide right-side hardlink to copy.
    profile_begin profile_start
    write_atomic_line \
        "$PLM_REFRESH_MARKER" \
        "${CANONICAL_WALLPAPER##*/}" \
        || die "Failed to update PLM refresh marker."
    profile_end 'PLM marker commit' "$profile_start"
    verbose "PLM refresh marker committed: $PLM_REFRESH_MARKER -> ${CANONICAL_WALLPAPER##*/}"

    # Commit this OS's applied-source identity only after desktop, lock screen,
    # and PLM marker succeed. Old-alias cleanup is best-effort and has already
    # been attempted. The marker is the exact timestamped NOAA archive filename;
    # local alias epochs remain cache-busting only.
    profile_begin profile_start
    write_applied_source_name "$APPLIED_MARKER" "$CURRENT_SOURCE_NAME"
    profile_end 'Applied marker commit' "$profile_start"
    verbose "Rawhide applied-source marker committed: $APPLIED_MARKER -> $CURRENT_SOURCE_NAME"

    # Show the other OS's last successfully applied NOAA frame in every success
    # summary. Missing/malformed state remains explicitly unconfirmed.
    other_applied="$(read_source_name_marker "$OTHER_APPLIED_MARKER")"

    trap - EXIT
    verbose "Successful run finalized; EXIT cleanup trap disabled."

    print_success_summary "$other_applied"
}

# -----------------------------------------------------------------------------
# Generic / shared helpers
# -----------------------------------------------------------------------------

require_command() {
    command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
}

assert_image_geometries() {
    local description="$1"
    local thread_limit="$2"
    local identify_mode="full"
    shift 2

    # Optional source-preflight mode. Existing callers remain full identify by
    # default; only the freshly downloaded NOAA candidate opts into --ping.
    if [[ ${1:-} == --ping ]]; then
        identify_mode="ping"
        shift
    fi

    (( $# > 0 && $# % 2 == 0 )) || return 1

    local -a expected=()
    local -a paths=()
    local -a identify_args=(identify)
    local output geometry
    local count=0

    [[ $identify_mode != ping ]] || identify_args+=(-ping)

    while (( $# )); do
        expected+=("$1")
        paths+=("$2")
        shift 2
    done

    output="$(MAGICK_THREAD_LIMIT="$thread_limit" magick "${identify_args[@]}" -format '%wx%h\n' "${paths[@]}" 2>/dev/null)" || return 1

    while IFS= read -r geometry; do
        [[ -n $geometry ]] || continue
        (( count < ${#paths[@]} )) || return 1
        [[ $geometry == "${expected[$count]}" ]] \
            || die "$description includes '${paths[$count]}' with geometry $geometry; expected ${expected[$count]}."
        (( ++count ))
    done <<<"$output"

    (( count == ${#paths[@]} ))
}
restore_canonical_from_rollback() {
    local destination="$1"
    local rollback="$2"
    local move_failure_message="$3"

    if [[ -e $destination || -L $destination ]]; then
        warn "Refusing to overwrite unexpected canonical path during restore: $destination"
        return 1
    elif ! is_regular_nonsymlink_file "$rollback"; then
        warn "Expected canonical rollback file is missing or invalid: $rollback"
        return 1
    elif ! mv -- "$rollback" "$destination"; then
        warn "$move_failure_message: $destination"
        return 1
    fi

    return 0
}

install_canonical_set() {
    local candidates=("$1" "$2" "$3" "$4")
    local destinations=("$5" "$6" "$7" "$8")
    local rollbacks=(
        "${5}.rollback.$$"
        "${6}.rollback.$$"
        "${7}.rollback.$$"
        "${8}.rollback.$$"
    )
    local prepared=(0 0 0 0)
    local published=(0 0 0 0)
    local restore_failed=0
    local count="${#candidates[@]}"
    local i j recovery

    # Rollback files are recovery state. Refuse any leftover rollback for these
    # destinations, regardless of which earlier process/PID created it.
    for ((i = 0; i < count; ++i)); do
        for recovery in "${destinations[$i]}.rollback."*; do
            [[ -e $recovery || -L $recovery ]] || continue
            warn "Canonical rollback/recovery path already exists: $recovery"
            return 1
        done
    done

    # Move the previous canonical image/source-name set aside first. If preparation
    # fails, restore everything already moved before returning failure.
    for ((i = 0; i < count; ++i)); do
        if [ -e "${destinations[$i]}" ]; then
            if mv -- "${destinations[$i]}" "${rollbacks[$i]}"; then
                prepared[$i]=1
            else
                for ((j = i - 1; j >= 0; --j)); do
                    if [ "${prepared[$j]}" -ne 0 ]; then
                        restore_canonical_from_rollback \
                            "${destinations[$j]}" \
                            "${rollbacks[$j]}" \
                            "Failed to restore canonical file after preparation failure" \
                            || restore_failed=1
                    fi
                done
                [ "$restore_failed" -eq 0 ] || warn "Canonical rollback was incomplete; preserved recovery state requires attention."
                return 1
            fi
        fi
    done

    # Publish source.jpg, left.png, right.png, and .source-name as one rollback set.
    # Track exactly which destinations changed so rollback never removes an
    # untouched pre-existing file.
    for ((i = 0; i < count; ++i)); do
        if mv -- "${candidates[$i]}" "${destinations[$i]}"; then
            published[$i]=1
        else
            # Publication failed. Restoring the previous canonical set is essential.
            for ((j = 0; j < count; ++j)); do
                if [ "${published[$j]}" -ne 0 ] && [ -e "${destinations[$j]}" ]; then
                    if ! rm -f -- "${destinations[$j]}"; then
                        warn "Failed to remove partially published canonical file: ${destinations[$j]}"
                        restore_failed=1
                    fi
                fi
            done

            for ((j = count - 1; j >= 0; --j)); do
                if [ "${prepared[$j]}" -ne 0 ]; then
                    restore_canonical_from_rollback \
                        "${destinations[$j]}" \
                        "${rollbacks[$j]}" \
                        "Failed to restore canonical file" \
                        || restore_failed=1
                fi
            done

            [ "$restore_failed" -eq 0 ] || warn "Canonical rollback was incomplete; preserved recovery state requires attention."
            return 1
        fi
    done

    # Publication succeeded. Removing old rollback entries is housekeeping:
    # warn if it fails, but do not turn a successful publish into a failure.
    for ((i = 0; i < count; ++i)); do
        if [ -e "${rollbacks[$i]}" ] && ! rm -f -- "${rollbacks[$i]}"; then
            warn "Could not remove completed canonical rollback file; continuing: ${rollbacks[$i]}"
        fi
    done

    verbose "Canonical publication transaction committed $count destination(s)."
}

restore_hardlink_from_rollback() {
    local link="$1"
    local rollback="$2"

    if [[ -e $link || -L $link ]]; then
        warn "Refusing to overwrite unexpected path during hardlink-set restore: $link"
        return 1
    elif ! is_regular_nonsymlink_file "$rollback"; then
        warn "Hardlink-set rollback was incomplete; expected recovery file is missing or invalid: $rollback"
        return 1
    elif ! mv -- "$rollback" "$link"; then
        warn "Failed to restore original hardlink: $link"
        return 1
    fi

    return 0
}

retarget_hardlink_set() {
    local directory="$1"
    local left_pattern="$2"
    local left_target="$3"
    local right_pattern="$4"
    local right_target="$5"

    local -a links=()
    local -a targets=()
    local -a rollbacks=()
    local -a prepared=()
    local -a created=()
    local pattern target link rollback recovery
    local i j
    local rollback_failed

    # Both replacement canonicals are essential inputs. Fail before touching
    # any stored alias if either target is absent.
    for target in "$left_target" "$right_target"; do
        if [ ! -f "$target" ]; then
            warn "Hardlink target does not exist: $target"
            return 1
        fi
    done

    # A previous interrupted retarget can leave the original alias moved aside,
    # so scan for recovery state before enumerating live aliases. This catches
    # rollback files from any earlier PID, including aliases that are now absent.
    for pattern in "$left_pattern" "$right_pattern"; do
        for recovery in "$directory"/${pattern}.retarget.*.rollback; do
            [[ -e $recovery || -L $recovery ]] || continue
            warn "Retarget rollback/recovery path already exists: $recovery"
            return 1
        done
    done

    # Build the complete cross-OS alias transaction first. Left and right
    # aliases are staged together so the offline OS can never be left with a
    # partially retargeted generation after an ordinary runtime failure.
    for pattern in "$left_pattern" "$right_pattern"; do
        if [ "$pattern" = "$left_pattern" ]; then
            target="$left_target"
        else
            target="$right_target"
        fi

        for link in "$directory"/$pattern; do
            is_regular_nonsymlink_file "$link" || continue

            rollback="${link}.retarget.$$.rollback"
            links+=("$link")
            targets+=("$target")
            rollbacks+=("$rollback")
            prepared+=(0)
            created+=(0)
        done
    done

    verbose "Hardlink retarget transaction discovered ${#links[@]} stored alias(es) in: $directory"

    # Stage every old alias aside first. If staging fails, restore everything
    # already staged before returning failure.
    for i in "${!links[@]}"; do
        if mv -- "${links[$i]}" "${rollbacks[$i]}"; then
            prepared[$i]=1
            continue
        fi

        rollback_failed=0
        for ((j=i-1; j>=0; j--)); do
            [ "${prepared[$j]}" -eq 1 ] || continue

            restore_hardlink_from_rollback \
                "${links[$j]}" \
                "${rollbacks[$j]}" \
                || rollback_failed=1
        done

        [ "$rollback_failed" -eq 0 ] || warn "Hardlink-set rollback was incomplete; preserved recovery state requires attention."
        return 1
    done

    # With every old alias safely staged, create the complete replacement set.
    # Any failure rolls back every alias in the transaction, including aliases
    # that were already retargeted successfully earlier in this loop.
    for i in "${!links[@]}"; do
        if ln -- "${targets[$i]}" "${links[$i]}"; then
            created[$i]=1
            continue
        fi

        rollback_failed=0

        # Remove only aliases that this transaction successfully created.
        for j in "${!links[@]}"; do
            [ "${created[$j]}" -eq 1 ] || continue
            if [ -e "${links[$j]}" ] && ! rm -f -- "${links[$j]}"; then
                warn "Failed to remove newly retargeted hardlink during rollback: ${links[$j]}"
                rollback_failed=1
            fi
        done

        # Restore the complete original alias set. Never overwrite an
        # unexpected path, and preserve recovery files when restoration fails.
        for j in "${!links[@]}"; do
            [ "${prepared[$j]}" -eq 1 ] || continue

            restore_hardlink_from_rollback \
                "${links[$j]}" \
                "${rollbacks[$j]}" \
                || rollback_failed=1
        done

        [ "$rollback_failed" -eq 0 ] || warn "Hardlink-set rollback was incomplete; preserved recovery state requires attention."
        return 1
    done

    # The whole alias set is now committed. Rollback-file removal is
    # post-success housekeeping: warn if it fails, but keep the successful set.
    for rollback in "${rollbacks[@]}"; do
        if [ -e "$rollback" ] && ! rm -f -- "$rollback"; then
            warn "Could not remove completed retarget rollback file; continuing: $rollback"
        fi
    done

    verbose "Hardlink retarget transaction committed ${#links[@]} alias(es)."
}

latest_complete_alias_pair_epoch() {
    local directory="$1"
    local left_path right_path name epoch latest=""

    # Missing state is valid. Existing state that cannot be safely enumerated is not.
    [ -e "$directory" ] || return 0
    [ -d "$directory" ] || die "Alias state path is not a directory: $directory"
    [ -r "$directory" ] && [ -x "$directory" ] \
        || die "Failed to enumerate alias state directory: $directory"

    # A complete generation necessarily has a left alias, so scan only left-side
    # candidates, validate the exact generated filename grammar, and confirm the
    # matching right alias. This avoids find + sed + sort entirely.
    for left_path in "$directory"/left_*.png; do
        is_regular_nonsymlink_file "$left_path" || continue
        name="${left_path##*/}"
        [[ "$name" =~ ^left_([0-9]+)[.]png$ ]] || continue
        epoch="${BASH_REMATCH[1]}"
        right_path="$directory/right_${epoch}.png"
        is_regular_nonsymlink_file "$right_path" || continue

        if [ -z "$latest" ] || (( 10#$epoch > 10#$latest )); then
            latest="$epoch"
        fi
    done

    [ -z "$latest" ] || printf '%s\n' "$latest"
}

is_valid_source_name() {
    local value="$1"
    [[ "$value" =~ ^${NOAA_SOURCE_NAME_REGEX}$ ]]
}

read_source_name_marker() {
    local marker="$1"
    local value=""
    local -a lines=()

    # Missing or malformed state is unconfirmed. If a marker exists as a
    # regular file but cannot actually be read, fail rather than hiding I/O damage.
    [ -e "$marker" ] || return 0
    is_regular_nonsymlink_file "$marker" || return 0

    mapfile -t lines < "$marker" || die "Failed to read NOAA source-name marker: $marker"
    [ "${#lines[@]}" -eq 1 ] || return 0

    value="${lines[0]%$'\r'}"
    if is_valid_source_name "$value"; then
        printf '%s\n' "$value"
    fi
    return 0
}

write_atomic_line() {
    local destination="$1"
    local value="$2"
    local temporary

    temporary="$(mktemp "${destination}.tmp.XXXXXX")" || return 1

    if ! printf '%s\n' "$value" > "$temporary"; then
        rm -f -- "$temporary" >/dev/null 2>&1 || :
        return 1
    fi

    if ! mv -f -- "$temporary" "$destination"; then
        rm -f -- "$temporary" >/dev/null 2>&1 || :
        return 1
    fi

    return 0
}

write_applied_source_name() {
    local marker="$1"
    local source_name="$2"

    is_valid_source_name "$source_name" \
        || die "Refusing to write invalid applied NOAA source filename."

    write_atomic_line "$marker" "$source_name" \
        || die "Failed to update applied NOAA source marker: $marker."
}

shared_canonicals_valid() {
    local expected_source_name="$1"
    local stored_source_name output geometry
    local count=0
    local -a files=("$SOURCE_CANONICAL" "$LEFT_CANONICAL" "$RIGHT_CANONICAL")
    local -a expected=("$EXPECTED_SOURCE_GEOMETRY" "$EXPECTED_OUTPUT_GEOMETRY" "$EXPECTED_OUTPUT_GEOMETRY")

    is_valid_source_name "$expected_source_name" || return 1

    stored_source_name="$(read_source_name_marker "$SOURCE_NAME_CANONICAL")"
    if [ "$stored_source_name" != "$expected_source_name" ]; then
        warn "Shared canonical NOAA source-name marker is missing, invalid, or inconsistent."
        return 1
    fi

    if ! is_regular_nonsymlink_file "$SOURCE_CANONICAL"; then
        warn "Required shared canonical source is missing or invalid: $SOURCE_CANONICAL"
        return 1
    fi
    if ! is_regular_nonsymlink_file "$LEFT_CANONICAL"; then
        warn "Required shared canonical image is missing or invalid: $LEFT_CANONICAL"
        return 1
    fi
    if ! is_regular_nonsymlink_file "$RIGHT_CANONICAL"; then
        warn "Required shared canonical image is missing or invalid: $RIGHT_CANONICAL"
        return 1
    fi

    # Decode/identify all three canonicals in one ImageMagick process. Preserve the
    # per-file geometry checks and require exactly one result for every input.
    output="$(MAGICK_THREAD_LIMIT="$IMAGEMAGICK_REUSE_IDENTIFY_THREAD_LIMIT" magick identify -format '%wx%h\n' "${files[@]}" 2>/dev/null)" || output=""

    while IFS= read -r geometry; do
        [ -n "$geometry" ] || continue
        (( count < ${#files[@]} )) || return 1
        if [ "$geometry" != "${expected[$count]}" ]; then
            if (( count == 0 )); then
                warn "Shared canonical source has geometry $geometry; expected ${expected[$count]}."
            else
                warn "Shared canonical image '${files[$count]}' has geometry $geometry; expected ${expected[$count]}."
            fi
            return 1
        fi
        (( ++count ))
    done <<<"$output"

    if (( count != ${#files[@]} )); then
        warn "Shared canonical geometry validation returned $count result(s); expected ${#files[@]}."
        return 1
    fi

    return 0
}

create_rawhide_aliases() {
    # A microsecond alias epoch is expected to be unique. Never delete a path on
    # collision: an existing name is unexpected state and must be preserved.
    if [[ -e $LEFT_WALLPAPER || -L $LEFT_WALLPAPER ]]; then
        die "Refusing to overwrite existing Rawhide alias path: $LEFT_WALLPAPER"
    fi
    if [[ -e $RIGHT_WALLPAPER || -L $RIGHT_WALLPAPER ]]; then
        die "Refusing to overwrite existing Rawhide alias path: $RIGHT_WALLPAPER"
    fi

    ln -- "$LEFT_CANONICAL" "$LEFT_WALLPAPER"
    LEFT_ALIAS_CREATED=1
    ln -- "$RIGHT_CANONICAL" "$RIGHT_WALLPAPER"
    RIGHT_ALIAS_CREATED=1
    verbose "Created Rawhide cache-busting alias pair for epoch $EPOCH."
}

# -----------------------------------------------------------------------------
# Plasma display integration / probe helpers
# -----------------------------------------------------------------------------

plasma_eval_script() {
    qdbus-qt6 \
        org.kde.plasmashell \
        /PlasmaShell \
        org.kde.PlasmaShell.evaluateScript \
        "$1"
}

# Shared left/right screen-routing JS used identically by
# apply_plasma_wallpapers(), probe_plasma_monitors(), and
# assert_plasma_monitor_routing(): discover screens via screenGeometry(),
# require exactly two, and sort them left-to-right by X into `screens[0]`
# (left) and `screens[1]` (right) for the caller's own JS to build on. The
# "exactly two screens, sorted by X, refuse an ambiguous tie" policy now has
# exactly one copy to get right instead of three.
plasma_screen_routing_js() {
    cat <<'EOF_JS'
const screens = [];

for (let i = 0; i < screenCount; ++i) {
    const geometry = screenGeometry(i);
    screens.push({
        screen: i,
        x: geometry.x,
        y: geometry.y,
        width: geometry.width,
        height: geometry.height
    });
}

if (screens.length !== 2) {
    throw new Error("Expected exactly 2 Plasma screens, found " + screens.length);
}

screens.sort((a, b) => a.x - b.x);

if (screens[0].x === screens[1].x) {
    throw new Error("Both Plasma screens have the same X coordinate (" + screens[0].x + "); refusing to guess left/right routing");
}
EOF_JS
}

probe_plasma_monitors() {
    local plasma_script

    plasma_script="$(
        plasma_screen_routing_js
        printf '\n'
        cat <<'EOF_JS'
const left = screens[0];
const right = screens[1];

print(
    "[+] Position-based routing confirmed from Plasma screen geometry:\n" +
    "    Left  -> Plasma screen " + left.screen +
    " -> (" + left.x + "," + left.y + ") -> " + left.width + "x" + left.height + "\n" +
    "    Right -> Plasma screen " + right.screen +
    " -> (" + right.x + "," + right.y + ") -> " + right.width + "x" + right.height
);
EOF_JS
    )"

    plasma_eval_script "$plasma_script" \
        || die "Failed to probe Plasma monitor routing."

    info "Probe complete. No wallpaper, lock screen, shared file, or marker was changed."
}

assert_plasma_monitor_routing() {
    local plasma_script

    plasma_script="$(plasma_screen_routing_js)"

    plasma_eval_script "$plasma_script" >/dev/null \
        || die "Plasma monitor routing validation failed."
}

# -----------------------------------------------------------------------------
# Runtime cleanup
# -----------------------------------------------------------------------------

cleanup_on_exit() {
    local status=$?
    local file
    local profile_start=0

    profile_begin profile_start

    # Cleanup is best-effort and must never replace the real run result. Disable
    # errexit inside the EXIT trap and restore the original status explicitly.
    trap - EXIT
    set +e

    for file in \
        "${TEMP_FILE:-}" \
        "${LEFT_SAMPLE_CANDIDATE:-}" \
        "${RIGHT_SAMPLE_CANDIDATE:-}" \
        "${LEFT_CANDIDATE:-}" \
        "${RIGHT_CANDIDATE:-}" \
        "${SOURCE_NAME_CANDIDATE:-}"; do
        [ -z "$file" ] || rm -f -- "$file" >/dev/null 2>&1
    done

    # Remove only an empty staging directory. Unexpected contents are preserved.
    [ -z "${RUN_DIR:-}" ] || rmdir -- "$RUN_DIR" >/dev/null 2>&1 || :

    if [ "$APPLY_STARTED" -eq 0 ]; then
        (( RIGHT_ALIAS_CREATED == 0 )) || rm -f -- "$RIGHT_WALLPAPER" >/dev/null 2>&1
        (( LEFT_ALIAS_CREATED == 0 )) || rm -f -- "$LEFT_WALLPAPER" >/dev/null 2>&1
    fi

    profile_end 'Runtime cleanup' "$profile_start"
    profile_print_summary
    exit "$status"
}

# -----------------------------------------------------------------------------
# Mode / startup
# -----------------------------------------------------------------------------

usage() {
    cat <<'EOF'
Usage: update_earth.sh [MODE] [-Profile] [-v|--verbose]

Modes:
  no mode           Fetch latest NOAA frame and apply wallpapers
  -Login            Login-time refresh; reuse if already applied
  -ReuseCurrent     Force reuse of current shared images; no NOAA download
  -ProbeMonitors    Print Plasma screen routing and exit

Options:
  -Profile, -p, --profile
                    Time production phases and print a profiling summary
  -v, --verbose     Show additional diagnostic details
  -h, --help        Show this help
EOF
}

MODE="fetch"
mode_option_seen=0

for option in "$@"; do
    case "$option" in
        -Profile|-p|--profile)
            PROFILE=1
            ;;
        -v|--verbose)
            VERBOSE=1
            ;;
        -Login|-ReuseCurrent|-ProbeMonitors)
            if (( mode_option_seen )); then
                warn "Use at most one mode option."
                usage >&2
                exit 2
            fi
            mode_option_seen=1
            case "$option" in
                -Login)         MODE="login" ;;
                -ReuseCurrent)  MODE="reuse" ;;
                -ProbeMonitors) MODE="probe" ;;
            esac
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            warn "Unknown option: $option"
            usage >&2
            exit 2
            ;;
    esac
done

if (( PROFILE )); then
    PROFILE_TOTAL_START_US="${EPOCHREALTIME/.}"
fi

verbose "Mode: $MODE"

# Locking and monitor preflight intentionally happen before shared-directory or
# per-run state initialization, matching Vibranium's startup ordering.
profile_begin profile_start
require_command flock
require_command qdbus-qt6
profile_end 'Startup dependency validation' "$profile_start"
verbose "Startup dependencies available: flock, qdbus-qt6"

LOCK_FILE="${XDG_RUNTIME_DIR:-/tmp}/update-earth.lock"
exec 9>"$LOCK_FILE"
profile_begin profile_start
flock -n 9 || { info "Another Live Earth update is already running. Exiting."; profile_print_summary; exit 0; }
profile_end 'Update lock acquisition' "$profile_start"
verbose "Acquired update lock: $LOCK_FILE"

if [ "$MODE" = "probe" ]; then
    profile_begin profile_start
    probe_plasma_monitors
    profile_end 'Monitor routing probe' "$profile_start"
    profile_print_summary
    exit 0
fi

# Fail before touching shared Live Earth state if the current two-screen layout
# cannot be routed safely. apply_plasma_wallpapers() validates it again later.
profile_begin profile_start
assert_plasma_monitor_routing
profile_end 'Monitor routing preflight' "$profile_start"
verbose "Plasma two-screen routing preflight passed."

profile_begin profile_start
for command in magick kwriteconfig6; do
    require_command "$command"
done
[ "$MODE" != "fetch" ] || require_command curl
profile_end 'Runtime dependency validation' "$profile_start"
verbose "Runtime dependencies validated for mode: $MODE"

profile_begin profile_start
mkdir -p "$TARGET_DIR" "$ALIAS_DIR" "$OTHER_ALIAS_DIR" "$STATE_DIR"
verbose "State directories ready: target=$TARGET_DIR; rawhide aliases=$ALIAS_DIR; vibranium aliases=$OTHER_ALIAS_DIR; state=$STATE_DIR"

EPOCH="${EPOCHREALTIME/.}"

LEFT_WALLPAPER="$ALIAS_DIR/left_${EPOCH}.png"
RIGHT_WALLPAPER="$ALIAS_DIR/right_${EPOCH}.png"
CANONICAL_WALLPAPER="$RIGHT_WALLPAPER"  # Plasma lock screen + PLM source
profile_end 'Per-run state initialization' "$profile_start"
verbose "Microsecond alias epoch: $EPOCH"
verbose "Rawhide aliases: left=$LEFT_WALLPAPER; right=$RIGHT_WALLPAPER"

trap cleanup_on_exit EXIT

# -----------------------------------------------------------------------------
# Main
# -----------------------------------------------------------------------------

if [ "$MODE" = "fetch" ]; then
    prepare_fetch
else
    prepare_reuse
fi

apply_plasma_wallpapers
apply_lock_screen
finalize_success
profile_print_summary
