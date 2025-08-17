#!/usr/bin/env bash
set -euo pipefail

SOURCE_DIR="/mnt/c/Users/Ranjith/Downloads/photos-dump/takeout"
DEST_DIR="/mnt/c/Users/Ranjith/Downloads/photos-dump/nextcloud"

# Ensure deps
for cmd in exiftool jq file stat find basename dirname date; do
  command -v "$cmd" >/dev/null || { echo "Install $cmd" >&2; exit 1; }
done

###############################################################################
# EXIF helpers
###############################################################################

# Set all relevant date tags; for videos, avoid TZ shifts in QuickTime atoms.
set_exif_date_all() {
  local f="$1" date="$2" mime
  mime="$(file --mime-type -b "$f" 2>/dev/null || echo "")"

  if [[ "$mime" == video/* ]]; then
    exiftool -overwrite_original -api QuickTimeUTC=1 \
      "-DateTimeOriginal=${date}" \
      "-CreateDate=${date}" \
      "-ModifyDate=${date}" \
      "-MediaCreateDate=${date}" \
      "-TrackCreateDate=${date}" \
      "$f" >/dev/null
  else
    exiftool -overwrite_original \
      "-DateTimeOriginal=${date}" \
      "-CreateDate=${date}" \
      "-ModifyDate=${date}" \
      "-MediaCreateDate=${date}" \
      "-TrackCreateDate=${date}" \
      "$f" >/dev/null
  fi
}

# Try to pull a date from the filename; returns "YYYY-MM-DD HH:MM:SS" or "".
extract_date_from_filename() {
  local name="$1"

  # 1) YYYY-MM-DD at start
  if [[ "$name" =~ ^(19[9][0-9]|20[0-3][0-9])-([0-1][0-9])-([0-3][0-9]) ]]; then
    echo "${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]} 00:00:00"; return
  fi

  # 2) IMG_/VID_/PXL_YYYYMMDD_HHMMSS...
  if [[ "$name" =~ ^(IMG|VID|PXL)_(19[9][0-9]|20[0-3][0-9])([0-1][0-9])([0-3][0-9])[_-]?([0-2][0-9][0-5][0-9][0-5][0-9]) ]]; then
    echo "${BASH_REMATCH[2]}-${BASH_REMATCH[3]}-${BASH_REMATCH[4]} ${BASH_REMATCH[5]:0:2}:${BASH_REMATCH[5]:2:2}:${BASH_REMATCH[5]:4:2}"; return
  fi

  # 3) Generic YYYYMMDD_HHMMSS at start
  if [[ "$name" =~ ^(19[9][0-9]|20[0-3][0-9])([0-1][0-9])([0-3][0-9])[_-]?([0-2][0-9][0-5][0-9][0-5][0-9]) ]]; then
    echo "${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]} ${BASH_REMATCH[4]:0:2}:${BASH_REMATCH[4]:2:2}:${BASH_REMATCH[4]:4:2}"; return
  fi

  # 4) Bare YYYYMMDD at start
  if [[ "$name" =~ ^(19[9][0-9]|20[0-3][0-9])([0-1][0-9])([0-3][0-9]) ]]; then
    echo "${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]} 00:00:00"; return
  fi

  # 5) Anywhere in the name
  if [[ "$name" =~ (19[9][0-9]|20[0-3][0-9])([0-1][0-9])([0-3][0-9])[_-]?([0-2][0-9][0-5][0-9][0-5][0-9]) ]]; then
    echo "${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]} ${BASH_REMATCH[4]:0:2}:${BASH_REMATCH[4]:2:2}:${BASH_REMATCH[4]:4:2}"; return
  fi

  echo ""
}

# Get best available date (YYYY, MM) from EXIF-like tags; returns two lines:
# first line: YYYY or "", second line: MM or "".
get_year_month_from_metadata() {
  local f="$1"
  local year month

  # Try common date tags in order
  for tag in DateTimeOriginal CreateDate MediaCreateDate TrackCreateDate ModifyDate; do
    year="$(exiftool -s3 -d '%Y' "-$tag" "$f" 2>/dev/null || true)"
    month="$(exiftool -s3 -d '%m' "-$tag" "$f" 2>/dev/null || true)"
    if [[ -n "${year:-}" && -n "${month:-}" && "$year" != 00* && "$month" != 00* ]]; then
      echo "$year"; echo "$month"; return
    fi
  done

  echo ""; echo ""
}

###############################################################################
# Extension fixer (NTFS-safe)
###############################################################################
# Echoes ONLY the resulting path to stdout; status is printed to stderr.
fix_extension_if_needed() {
  local f="$1"
  local mime expected ext newext newf tmp
  ext="${f##*.}"

  mime=$(file --mime-type -b "$f" 2>/dev/null || echo "")

  case "$mime" in
    image/jpeg)                         expected="jpg" ;;
    image/png)                          expected="png" ;;
    image/gif)                          expected="gif" ;;
    image/tiff)                         expected="tif" ;;
    image/heic|image/heif)              expected="heic" ;;
    image/webp)                         expected="webp" ;;
    video/mp4)                          expected="mp4" ;;
    video/quicktime)                    expected="mov" ;;
    video/x-msvideo)                    expected="avi" ;;
    video/mpeg)                         expected="mpg" ;;
    video/3gpp)                         expected="3gp" ;;
    video/x-matroska)                   expected="mkv" ;;
    application/octet-stream)
      if [[ "${ext,,}" == "mkv" ]]; then expected="mkv"; else expected="$ext"; fi
      ;;
    *)                                  expected="$ext" ;;
  esac

  newext="$expected"
  newf="${f%.*}.$newext"

  # Already matches extension (case-insensitive)
  if [[ "${ext,,}" == "${newext,,}" ]]; then
    echo "$f"
    return
  fi

  # Case-only change (NTFS case-insensitive) → two-step
  if [[ "${f,,}" == "${newf,,}" ]]; then
    tmp="${f%.*}.__tmp__$$"
    mv -- "$f" "$tmp"
    mv -- "$tmp" "$newf"
    echo "Renamed extension (two-step): $f -> $newf" >&2
    echo "$newf"
    return
  fi

  # Normal rename
  mv -- "$f" "$newf"
  echo "Renamed extension: $f -> $newf" >&2
  echo "$newf"
}

###############################################################################
# Move with de-duplication by size
###############################################################################
move_file() {
  local src="$1" dest_dir="$2"
  local ext base dest src_size dest_size suffix=1

  ext="${src##*.}"
  base="$(basename "$src")"
  dest="${dest_dir%/}/$base"

  mkdir -p "$dest_dir"

  if [[ -e "$dest" ]]; then
    src_size=$(stat -c %s "$src")
    dest_size=$(stat -c %s "$dest")
    if [[ "$src_size" -ne "$dest_size" ]]; then
      while [[ -e "${dest_dir%/}/${base%.*}-$suffix.${ext}" ]]; do ((suffix++)); done
      dest="${dest_dir%/}/${base%.*}-$suffix.${ext}"
    fi
  fi

  mv -- "$src" "$dest"
  echo "Moved: $src -> $dest" >&2
}

###############################################################################
# Main
###############################################################################

export IFS=
find "$SOURCE_DIR" -type f \( \
  -iname '*.jpg'  -o -iname '*.jpeg' -o -iname '*.png'  -o -iname '*.gif'  -o \
  -iname '*.tif'  -o -iname '*.tiff' -o -iname '*.heic' -o -iname '*.webp' -o \
  -iname '*.mp4'  -o -iname '*.mov'  -o -iname '*.m4v'  -o -iname '*.avi'  -o \
  -iname '*.mpg'  -o -iname '*.3gp'  -o -iname '*.mkv' \
\) -not -name '._*' -not -size 0c -print0 |
while IFS= read -r -d '' FILE; do
  echo "Processing: $FILE" >&2

  # 0) Skip if file disappeared mid-run
  [[ -e "$FILE" ]] || { echo "Skipping (missing): $FILE" >&2; continue; }

  # Keep original base (for logging only)
  orig_file="$FILE"

  # 1) Fix wrong extension if needed (NTFS-safe)
  FILE="$(fix_extension_if_needed "$FILE")"

  # 2) Try EXIF/QuickTime tags for year/month
  read -r YEAR MONTH < <(get_year_month_from_metadata "$FILE")

  # 3) If missing/invalid, parse from filename and write back
  if [[ -z "${YEAR:-}" || -z "${MONTH:-}" || "$YEAR" == 00* || "$MONTH" == 00* || "$YEAR" -lt 1990 || "$YEAR" -gt 2035 ]]; then
    fname="$(basename "$FILE")"
    if date_from_name="$(extract_date_from_filename "$fname")"; [[ -n "$date_from_name" ]]; then
      set_exif_date_all "$FILE" "$date_from_name"
      YEAR="${date_from_name:0:4}"
      MONTH="${date_from_name:5:2}"
    fi
  fi

  # 4) If still missing, check JSON sidecar (Google Takeout).
  #    Use STEM (name without extension) so it matches even if the sidecar used the old ext.
  if [[ -z "${YEAR:-}" || -z "${MONTH:-}" || "$YEAR" -lt 1990 || "$YEAR" -gt 2035 || "$MONTH" == 00* ]]; then
    filename="$(basename "$FILE")"
    dir="$(dirname "$FILE")"
    stem="${filename%.*}"
    json_file="$(find "$dir" -maxdepth 1 -type f -name "${stem}*.json" -print -quit 2>/dev/null || true)"
    if [[ -n "${json_file:-}" ]]; then
      ts="$(jq -r '.photoTakenTime.timestamp // empty' "$json_file" 2>/dev/null || echo "")"
      if [[ -n "$ts" && "$ts" != "null" ]]; then
        date="$(date -u -d "@$ts" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "")"
      else
        date="$(jq -r '.photoTakenTime.formatted // empty' "$json_file" 2>/dev/null || echo "")"
        [[ -n "$date" && "$date" != "null" ]] && \
          date="$(date -u -d "$date" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "")"
      fi
      if [[ -n "${date:-}" ]]; then
        set_exif_date_all "$FILE" "$date"
        YEAR="${date:0:4}"
        MONTH="${date:5:2}"
      fi
    fi
  fi

  # 5) If STILL missing, fall back to filesystem times
  if [[ -z "${YEAR:-}" || -z "${MONTH:-}" || "$YEAR" -lt 1990 || "$YEAR" -gt 2035 || "$MONTH" == 00* ]]; then
    # Prefer FileCreateDate; if absent, use FileModifyDate
    fs_date="$(exiftool -s3 -d '%Y-%m-%d %H:%M:%S' -FileCreateDate "$FILE" 2>/dev/null || true)"
    [[ -z "$fs_date" ]] && fs_date="$(exiftool -s3 -d '%Y-%m-%d %H:%M:%S' -FileModifyDate "$FILE" 2>/dev/null || true)"
    if [[ -n "$fs_date" ]]; then
      set_exif_date_all "$FILE" "$fs_date"
      YEAR="${fs_date:0:4}"
      MONTH="${fs_date:5:2}"
    fi
  fi

  # 6) Skip if still unknown/unreliable
  if [[ -z "${YEAR:-}" || -z "${MONTH:-}" || "$YEAR" -lt 1990 || "$YEAR" -gt 2035 || "$MONTH" == 00* ]]; then
    echo "Skipping (no reliable date): $FILE" >&2
    continue
  fi

  # 7) Move to DEST/YYYY/MM
  DEST="$DEST_DIR/$YEAR/$MONTH"
  move_file "$FILE" "$DEST"
done
