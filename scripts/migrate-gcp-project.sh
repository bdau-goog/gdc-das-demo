#!/bin/bash
# ==================================================================================
# GCP Project Migration Script
# ==================================================================================
# Finds and replaces the hardcoded GCP Project ID across all Kustomize, Docker,
# Python, Go, and Shell scripts in the repository.
#
# Usage: ./scripts/migrate-gcp-project.sh <OLD_PROJECT_ID> <NEW_PROJECT_ID>
# Example: ./scripts/migrate-gcp-project.sh ceraweek-03363036-project-3 my-new-project-123
# ==================================================================================

set -e

if [ "$#" -ne 2 ]; then
    echo "Usage: $0 <OLD_PROJECT_ID> <NEW_PROJECT_ID>"
    echo "Example: $0 ceraweek-03363036-project-3 my-new-project-123"
    exit 1
fi

OLD_PROJECT="$1"
NEW_PROJECT="$2"

echo "================================================================================"
echo "🔄 Migrating GCP Project References"
echo "From: $OLD_PROJECT"
echo "To:   $NEW_PROJECT"
echo "================================================================================"

# Directories to search (skipping .git and other non-code dirs)
SEARCH_DIRS="gdc gke scripts docs system-tests core"
FILES_MODIFIED=0

# Use 'find' and 'sed' to perform the replacement in-place
# Filtering to regular files, excluding binary/unwanted extensions if necessary
while IFS= read -r file; do
    # Only process if file contains the OLD_PROJECT string
    if grep -q "$OLD_PROJECT" "$file"; then
        # Check if macOS (requires '' for sed -i) or Linux
        if sed --version 2>/dev/null | grep -q GNU; then
            sed -i "s/$OLD_PROJECT/$NEW_PROJECT/g" "$file"
        else
            sed -i '' "s/$OLD_PROJECT/$NEW_PROJECT/g" "$file"
        fi
        echo "✅ Updated: $file"
        FILES_MODIFIED=$((FILES_MODIFIED + 1))
    fi
done < <(find $SEARCH_DIRS -type f -not -path "*/\.*" -not -name "*.pdf" -not -name "*.png")

# Also update START_HERE.md and .clinerules if they contain it
for file in START_HERE.md .clinerules/*.md; do
    if [ -f "$file" ] && grep -q "$OLD_PROJECT" "$file"; then
        if sed --version 2>/dev/null | grep -q GNU; then
            sed -i "s/$OLD_PROJECT/$NEW_PROJECT/g" "$file"
        else
            sed -i '' "s/$OLD_PROJECT/$NEW_PROJECT/g" "$file"
        fi
        echo "✅ Updated: $file"
        FILES_MODIFIED=$((FILES_MODIFIED + 1))
    fi
done

echo "================================================================================"
echo "🎉 Migration Complete! Modified $FILES_MODIFIED files."
echo "You can verify changes using: git diff"
echo "================================================================================"
