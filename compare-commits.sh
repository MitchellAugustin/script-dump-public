#!/bin/bash

# Validate arguments
if [ "$#" -ne 2 ]; then
    echo "Usage: $0 <forked-repo-path> <upstream-repo-path>"
    exit 1
fi

# Get absolute paths to safely use git -C
FORK_DIR=$(cd "$1" && pwd)
UPSTREAM_DIR=$(cd "$2" && pwd)

# Ensure directories are actually git repositories
if [ ! -d "$FORK_DIR/.git" ] || [ ! -d "$UPSTREAM_DIR/.git" ]; then
    echo "Error: Both paths must be valid Git repositories."
    exit 1
fi

echo "-> Finding the last common commit between the two repositories..."
COMMON_COMMIT=""

for commit in $(git -C "$FORK_DIR" rev-list HEAD); do
    if git -C "$UPSTREAM_DIR" cat-file -e "$commit^{commit}" 2>/dev/null; then
        COMMON_COMMIT=$commit
        break
    fi
done

if [ -z "$COMMON_COMMIT" ]; then
    echo "Error: No common commit found between the two repositories."
    exit 1
fi

echo "-> Last common commit found: $COMMON_COMMIT"
echo "-> Scanning for cherry-picks and backports..."
echo "-------------------------------------------------------------------------------------------"

FORK_COMMITS=$(git -C "$FORK_DIR" rev-list ${COMMON_COMMIT}..HEAD)

if [ -z "$FORK_COMMITS" ]; then
    echo "No new commits in the forked repository since the common commit."
    exit 0
fi

# Format the output table header
printf "%-12s | %-40s | %-12s | %s\n" "Fork Commit" "Extracted Source Hash" "Checked In" "Found?"
printf "%-12s | %-40s | %-12s | %s\n" "------------" "----------------------------------------" "------------" "------"

# Loop through each commit in the fork (since the diverge point)
for fork_commit in $FORK_COMMITS; do
    
    # Find lines that indicate a cherry-pick or backport (handles hyphen and spaces)
    git -C "$FORK_DIR" log -1 --format="%B" "$fork_commit" | grep -iE '(cherry[- ]picked|backported) from' | while read -r line; do
        
        # Remove parentheses for easier parsing
        clean_line=$(echo "$line" | tr -d '()')
        
        # Extract the first hex string of length 7-40
        orig_hash=$(echo "$clean_line" | grep -oE '[0-9a-f]{7,40}' | head -n 1)
        
        # Skip if no hash was actually found on this line
        [ -z "$orig_hash" ] && continue
        
        # Grab whatever text comes AFTER the hash on this line
        remainder="${clean_line#*$orig_hash}"
        # Trim leading/trailing whitespace using xargs
        remainder=$(echo "$remainder" | xargs)
        
        # Determine which repository to check based on the remainder of the line
        if [[ -n "$remainder" && "$remainder" != http* ]]; then
            # If there is text after the hash AND it's not a URL (e.g. a branch name like 'nvidia_stable-10.1')
            TARGET_DIR="$FORK_DIR"
            TARGET_LABEL="Fork"
        else
            # If there is no text after the hash, or if the text is a URL
            TARGET_DIR="$UPSTREAM_DIR"
            TARGET_LABEL="Upstream"
        fi
        
        # Verify if the hash exists in the target repository
        if git -C "$TARGET_DIR" cat-file -e "$orig_hash^{commit}" 2>/dev/null; then
            printf "%-12s | %-40s | %-12s | \033[32mYES\033[0m\n" "${fork_commit:0:7}" "$orig_hash" "$TARGET_LABEL"
        else
            printf "%-12s | %-40s | %-12s | \033[31mNO\033[0m\n" "${fork_commit:0:7}" "$orig_hash" "$TARGET_LABEL"
        fi
        
    done
done

echo "-------------------------------------------------------------------------------------------"
echo "-> Scan complete."
