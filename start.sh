#!/usr/bin/env bash
set -euo pipefail

SOURCE_DIR="/mnt/c/Users/Ranjith/Downloads/photos-dump/takeout"
DEST_DIR="/mnt/c/Users/Ranjith/Downloads/photos-dump/nextcloud"

# Ensure deps
for cmd in exiftool jq file; do
  command -v $cmd >/dev/null || { echo "Install $cmd"; exit 1; }
done

set_exif_date_all() {
  local f="$1" date="$2"
  exiftool -overwrite_original \
    "-DateTimeOriginal=${date}" \
    "-CreateDate=${date}" \
    "-ModifyDate=${date}" \
    "-MediaCreateDate=${date}" \
    "-TrackCreateDate=${date}" \
    "$f" >/dev/null
}

extract_date_from_filename() {
  local name="$1"
  # YYYY-MM-DD
  if [[ "$name" =~ ^(20[0-2][0-9])\-([0-1][0-9])\-([0-3][0-9]) ]]; then
    echo "${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]} 00:00:00"; return
  fi
  # YYYYMMDD_hhmmss
  if [[ "$name" =~ ^(20[0-2][0-9])([0-1][0-9])([0-3][0-9])[_-]?([0-2][0-9][0-5][0-9][0-5][0-9]) ]]; then
    echo "${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]} ${BASH_REMATCH[4]:0:2}:${BASH_REMATCH[4]:2:2}:${BASH_REMATCH[4]:4:2}"; return
  fi
  # YYYYMMDD
  if [[ "$name" =~ ^(20[0-2][0-9])([0-1][0-9])([0-3][0-9]) ]]; then
    echo "${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]} 00:00:00"; return
  fi
  echo ""
}

fix_extension_if_needed() {
  local f="$1"
  local mime expected ext newext
  ext="${f##*.}"
  mime=$(file --mime-type -b "$f")

  case "$mime" in
    image/jpeg) expected="jpg" ;;
    image/png) expected="png" ;;
    image/gif) expected="gif" ;;
    image/tiff) expected="tif" ;;
    image/heic|image/heif) expected="heic" ;;
    video/mp4) expected="mp4" ;;
    video/quicktime) expected="mov" ;;
    video/x-msvideo) expected="avi" ;;
    video/mpeg) expected="mpg" ;;
    video/3gpp) expected="3gp" ;;
    *) expected="$ext" ;; # unknown, leave it
  esac

  newext="$expected"
  if [[ "$expected" != "$ext" ]]; then
    local newf="${f%.*}.$newext"
    mv -- "$f" "$newf"
    echo "Renamed extension: $f -> $newf"
    echo "$newf"
    return
  fi
  echo "$f"
}

move_file() {
  local src="$1" dest_dir="$2"
  local ext="${src##*.}"
  local base="$(basename "$src")"
  local dest="${dest_dir%/}/$base"

  mkdir -p "$dest_dir"
  if [[ -e "$dest" ]]; then
    local src_size dest_size suffix=1
    src_size=$(stat -c %s "$src")
    dest_size=$(stat -c %s "$dest")
    if [[ "$src_size" -ne "$dest_size" ]]; then
      while [[ -e "${dest_dir%/}/${base%.*}-$suffix.${ext}" ]]; do ((suffix++)); done
      dest="${dest_dir%/}/${base%.*}-$suffix.${ext}"
    fi
  fi
  mv -- "$src" "$dest"
  echo "Moved: $src -> $dest"
}

export IFS=
find "$SOURCE_DIR" -type f \( \
  -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.png' -o -iname '*.gif' -o \
  -iname '*.tif' -o -iname '*.tiff' -o -iname '*.heic' -o \
  -iname '*.mp4' -o -iname '*.mov' -o -iname '*.m4v' -o -iname '*.avi' -o -iname '*.mpg' -o -iname '*.3gp' \
\) -print0 |
while IFS= read -r -d '' FILE; do
  echo "Processing: $FILE"

  # Fix wrong extension if needed
  FILE=$(fix_extension_if_needed "$FILE")

  # 1) Try EXIF → YEAR/MONTH
  YEAR=$(exiftool -s3 -d '%Y' -DateTimeOriginal "$FILE")
  [[ -z "$YEAR" || "$YEAR" == 00* || "$YEAR" -lt 2000 || "$YEAR" -gt 2025 ]] && YEAR=$(exiftool -s3 -d '%Y' -CreateDate "$FILE")
  MONTH=$(exiftool -s3 -d '%m' -DateTimeOriginal "$FILE")
  [[ -z "$MONTH" || "$MONTH" == 00* ]] && MONTH=$(exiftool -s3 -d '%m' -CreateDate "$FILE")

  # 2) If missing, parse from filename and write back
  if [[ -z "$YEAR" || -z "$MONTH" || "$YEAR" == 00* || "$MONTH" == 00* || "$YEAR" -lt 2000 || "$YEAR" -gt 2025 ]]; then
    if date_from_name=$(extract_date_from_filename "$(basename "$FILE")"); [[ -n "$date_from_name" ]]; then
      set_exif_date_all "$FILE" "$date_from_name"
      YEAR="${date_from_name:0:4}"; MONTH="${date_from_name:5:2}"
    fi
  fi

  # 3) If still missing, check JSON sidecar
  if [[ -z "$YEAR" || -z "$MONTH" || "$YEAR" -lt 2000 || "$YEAR" -gt 2025 || "$MONTH" == 00* ]]; then
    filename="$(basename "$FILE")"
    dir="$(dirname "$FILE")"
    json_file="$(find "$dir" -maxdepth 1 -type f -name "${filename}*.json" -print -quit)"
    if [[ -n "$json_file" ]]; then
      ts=$(jq -r '.photoTakenTime.timestamp // empty' "$json_file")
      if [[ -n "$ts" && "$ts" != "null" ]]; then
        date=$(date -u -d "@$ts" '+%Y-%m-%d %H:%M:%S')
      else
        date=$(jq -r '.photoTakenTime.formatted // empty' "$json_file")
        [[ -n "$date" ]] && date=$(date -u -d "$date" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || true)
      fi
      if [[ -n "$date" ]]; then
        set_exif_date_all "$FILE" "$date"
        YEAR="${date:0:4}"; MONTH="${date:5:2}"
      fi
    fi
  fi

  # 4) Skip if still unknown
  if [[ -z "$YEAR" || -z "$MONTH" || "$YEAR" -lt 2000 || "$YEAR" -gt 2025 || "$MONTH" == 00* ]]; then
    echo "Skipping (no reliable date): $FILE"
    continue
  fi

  # 5) Move to DEST/YYYY/MM
  DEST="$DEST_DIR/$YEAR/$MONTH"
  move_file "$FILE" "$DEST"
done
