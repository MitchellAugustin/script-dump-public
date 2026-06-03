#!/bin/bash

# Exit on first error, allow specific commands to fail safely
set -e

# 1. Check dependencies
for cmd in nm curl jq apt-cache apt-get dpkg file; do
  if ! command -v $cmd &> /dev/null; then
    echo "Error: '$cmd' is not installed."
    exit 1
  fi
done

# 2. Setup arguments and environment
SO_FILE="$1"

if [ -z "$SO_FILE" ] || [ ! -f "$SO_FILE" ]; then
  echo "Usage: DCS_API_KEY='...' $0 <path_to_so_file>"
  exit 1
fi

if [ -z "$DCS_API_KEY" ]; then
  echo "Error: DCS_API_KEY environment variable is not set."
  exit 1
fi

WORK_DIR=$(mktemp -d)
TARGET_SYMS_FILE="$WORK_DIR/target_syms.txt"

cleanup() {
  echo -e "\nCleaning up temporary workspace ($WORK_DIR)..."
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

echo "Extracting exported functions from $SO_FILE..."

# Extract and sort defined Text (code) symbols
nm -D --defined-only "$SO_FILE" 2>/dev/null | awk '$2 == "T" || $2 == "t" {print $3}' | sort > "$TARGET_SYMS_FILE"

if [ ! -s "$TARGET_SYMS_FILE" ]; then
  echo "No exported functions found in $SO_FILE."
  exit 0
fi

FUNC_COUNT=$(wc -l < "$TARGET_SYMS_FILE")
echo "Found $FUNC_COUNT functions. Querying Debian Code Search..."

# 4. Search Debian Code Search
declare -A package_counts

while read -r func; do
  echo "Searching DCS for function: $func..."
  
  RESPONSE=$(curl -s -f -H "x-dcs-apikey: $DCS_API_KEY" \
    "https://codesearch.debian.net/api/v1/searchperpackage?query=${func}&match_mode=literal") || true
  
  if [ -z "$RESPONSE" ]; then continue; fi

  # FIX: Use cut -d'_' -f1 to strip the version suffixes returned by DCS
  PKGS=$(echo "$RESPONSE" | jq -r '.. | .package? | select(. != null)' 2>/dev/null | cut -d'_' -f1 | sort -u)
  
  for pkg in $PKGS; do
    package_counts["$pkg"]=$((package_counts["$pkg"] + 1))
  done
  
  sleep 1.5
done < "$TARGET_SYMS_FILE"

# 5. Get ALL Source Packages
echo -e "\n========================================"
echo "       IDENTIFIED SOURCE PACKAGES       "
echo "========================================"

ALL_SOURCES=$(for pkg in "${!package_counts[@]}"; do
  echo -e "${package_counts[$pkg]}\t$pkg"
done | sort -rn | awk '{print $2}')

if [ -z "$ALL_SOURCES" ]; then
  echo "No matching source packages found."
  exit 0
fi

for pkg in "${!package_counts[@]}"; do
  echo -e "${package_counts[$pkg]} matches:\t$pkg"
done | sort -rn

# 6. Binary Download & ABI Analysis
echo -e "\n========================================"
echo " DOWNLOADING & ANALYZING COMPILED ABI "
echo "========================================"

for src in $ALL_SOURCES; do
  echo -e "\n>>> Processing Source Package: $src"
  
  # Resolve all binaries associated with this source
  BINARIES=$(apt-cache showsrc "$src" 2>/dev/null | awk '/^Binary:/ { $1=""; print $0; exit }' | tr ',' ' ' | sed 's/^ *//; s/ *$//')
  
  if [ -z "$BINARIES" ]; then
    BINARIES=$(apt-cache search "?source(^$src$)" 2>/dev/null | awk '{print $1}' | tr '\n' ' ')
  fi
  
  if [ -z "$BINARIES" ]; then
    echo "    [!] Could not resolve any installable binaries locally for $src."
    continue
  fi

  for bin in $BINARIES; do
    BIN_DIR="$WORK_DIR/$src/$bin"
    mkdir -p "$BIN_DIR"
    
    # Download the deb (silently)
    if ! (cd "$BIN_DIR" && apt-get download "$bin" >/dev/null 2>&1); then
      continue
    fi
    
    DEB_FILE=$(ls "$BIN_DIR"/*.deb 2>/dev/null | head -n 1)
    if [ -z "$DEB_FILE" ]; then continue; fi
    
    # Extract the deb
    EXTRACT_DIR="$BIN_DIR/extract"
    mkdir -p "$EXTRACT_DIR"
    dpkg -x "$DEB_FILE" "$EXTRACT_DIR" >/dev/null 2>&1
    
    # FIX: Parse ALL compiled files, not just *.so*
    while IFS= read -r bin_file; do
      
      # Quick check to ensure it is actually an ELF binary (executable or library)
      if ! file "$bin_file" | grep -q "ELF"; then continue; fi
      
      # Extract defined symbols from this binary
      EXPORTED_SYMS=$(nm -D --defined-only "$bin_file" 2>/dev/null | awk '$2 == "T" || $2 == "t" {print $3}' || true)
      
      if [ -z "$EXPORTED_SYMS" ]; then continue; fi
      
      # Intersect the symbols
      MATCHES=$(echo "$EXPORTED_SYMS" | grep -x -F -f "$TARGET_SYMS_FILE" || true)
      
      if [ -n "$MATCHES" ]; then
        CLEAN_PATH=$(echo "$bin_file" | sed "s|$EXTRACT_DIR||")
        echo "    [!] MATCH FOUND IN BINARY: $bin"
        echo "        File: $CLEAN_PATH"
        
        echo "$MATCHES" | while IFS= read -r match; do
          echo "        => $match"
        done
        echo ""
      fi
      
    done < <(find "$EXTRACT_DIR" -type f)
    
  done
done
