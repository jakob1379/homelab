#!/usr/bin/env bash
# Rewrite library files in place to H.264 8-bit SDR + AAC so every Jellyfin client direct plays them.
set -uo pipefail

FFMPEG=${FFMPEG:-/usr/lib/jellyfin-ffmpeg/ffmpeg}
FFPROBE=${FFPROBE:-/usr/lib/jellyfin-ffmpeg/ffprobe}
read -r -a MEDIA_DIRS <<<"${MEDIA_DIRS:-/data/movies /data/tv}"
FAILED_LIST=${FAILED_LIST:-/tmp/auto-transcode-failed.list}
MIN_AGE_MIN=${MIN_AGE_MIN:-60}
SCAN_INTERVAL=${SCAN_INTERVAL:-900}

log() { echo "[auto-transcode] $*"; }

probe() { "$FFPROBE" -v error -show_entries "$2" -of csv=p=0 "${@:3}" "$1"; }

video_ok() { [[ "$(probe "$1" stream=codec_name,pix_fmt -select_streams V:0)" == "h264,yuv420p" ]]; }

audio_ok() { ! probe "$1" stream=codec_name -select_streams a | grep -qvx aac; }

duration() { probe "$1" format=duration | cut -d. -f1; }

transcode() {
    local src=$1 dir base tmp ext i codec ch
    dir=$(dirname "$src") base=$(basename "$src") ext=${src##*.}
    tmp="$dir/.${base%.*}.transcoding.$ext"

    if (($(df --output=avail -B1 "$dir" | tail -1) < 2 * $(stat -c %s "$src"))); then
        log "skip, not enough free space for $src"
        return 2
    fi

    local args=(-hide_banner -nostdin -v error -y -i "$src"
        -map 0:V:0 -map 0:a? -map 0:s? -map 0:t? -map_metadata 0 -map_chapters 0
        -c:s copy -c:t copy)

    if video_ok "$src"; then
        args+=(-c:v copy)
    else
        args+=(-c:v libx264 -preset medium -crf 20 -profile:v high -pix_fmt yuv420p)
        if [[ "$(probe "$src" stream=color_transfer -select_streams V:0)" =~ ^(smpte2084|arib-std-b67)$ ]]; then
            args+=(-vf "tonemapx=tonemap=bt2390:desat=0:peak=100:t=bt709:m=bt709:p=bt709:format=yuv420p"
                -color_primaries bt709 -color_trc bt709 -colorspace bt709)
        fi
    fi

    i=0
    while IFS=, read -r codec ch; do
        if [[ "$codec" == aac ]]; then
            args+=("-c:a:$i" copy)
        else
            ((ch > 6)) && ch=6
            args+=("-c:a:$i" aac "-ac:a:$i" "$ch" "-b:a:$i" "$((ch * 64))k")
        fi
        ((i++))
    done < <(probe "$src" stream=codec_name,channels -select_streams a)

    [[ "${ext,,}" != mkv ]] && args+=(-movflags +faststart)

    log "start $src"
    if nice -n 19 "$FFMPEG" "${args[@]}" "$tmp" &&
        video_ok "$tmp" && audio_ok "$tmp" &&
        (($(duration "$src") - $(duration "$tmp") <= 2 && $(duration "$tmp") - $(duration "$src") <= 2)); then
        mv -f "$tmp" "$src"
        log "done $src"
    else
        rm -f "$tmp"
        log "failed $src"
        return 1
    fi
}

touch "$FAILED_LIST"
find "${MEDIA_DIRS[@]}" -type f -name '.*.transcoding.*' -delete 2>/dev/null

while true; do
    while IFS= read -r -d "" -u 3 f; do
        grep -Fxq "$f" "$FAILED_LIST" && continue
        video_ok "$f" && audio_ok "$f" && continue
        transcode "$f"
        (($? == 1)) && echo "$f" >>"$FAILED_LIST"
    done 3< <(find "${MEDIA_DIRS[@]}" -type f \( -iname '*.mkv' -o -iname '*.mp4' -o -iname '*.m4v' \) \
        ! -name '.*' -mmin "+$MIN_AGE_MIN" -print0 2>/dev/null)
    [[ -n "${RUN_ONCE:-}" ]] && break
    sleep "$SCAN_INTERVAL"
done
