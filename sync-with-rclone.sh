#!/bin/bash
#
# sync-with-rclone.sh
#   One command sync/copy between local and remote directories,
#   using rclone. Made for simplicity most and also for efficiency by excluding some files.
#     Meaning:
#       1. Built-in ignore list for common "no need to backup" files
#       2. Only record git commit hash for git repositories, without syncing .git directories
#       3. Supports both pull and push operations
#       4. Configure once, use forever
#     Will **not** implement for a reason:
#       1. Create remote subdirectory if it does not exist. User should have a clear idea of what they want to sync.
#       2. Let user choose to include .git directories or not. Git repositories are usually tracked by itself, if not,
#          this script will prompt user to sync them to a proper location. Syncing the small files in .git directories
#          will be a heavy burden for cloud servers using WebDAV.
# Author: Chao Du
# Version: 4.2 (2026-12-23)
# Created: 2024-02-11
# Repository: https://github.com/IBL-bioinfo/sync-with-rclone

# Load project-specific variables from config file
CONFIG_FILE="$(dirname "$0")/sync-with-rclone.config"
if [[ ! -f "$CONFIG_FILE" ]]; then
    echo "Error: Config file '$CONFIG_FILE' not found. Please copy a template from"
    echo "       repository and modify it to set your parameters."
    exit 1
fi
# shellcheck source=sync-with-rclone.config
. "$CONFIG_FILE"

# Default to "copy"; use --sync flag at runtime to switch to "sync" operation
PREV_OPERATION="$OPERATION"
OPERATION="copy"
if [[ "$PREV_OPERATION" == "sync" ]]; then
    echo "Warning: OPERATION=sync from config/environment is ignored. Use the --sync flag to enable sync mode." >&2
fi

# Config excludes are all listed up to MAX_LISTED_EXCLUDES, above it only the first SHORT_LISTED_EXCLUDES are
readonly MAX_LISTED_EXCLUDES=5
readonly SHORT_LISTED_EXCLUDES=3
# Number of rclone error messages shown if the dry-run fails
readonly MAX_LISTED_ERRORS=10

readonly LOCAL_PATH="$(pwd -P)" # Local project path (current directory, symlinks resolved)

# Store script name as a relative path
SCRIPT_NAME="$0"

# Function to display usage
usage() {
    echo "Usage: modify the variables in the script and run
    $SCRIPT_NAME pull|push [additional rclone parameters]"
    cat <<EOF

sync-with-rclone.sh
Version: 4.2 (2026-12-23)
Author: Chao Du
Repository: https://github.com/IBL-bioinfo/sync-with-rclone

Description:
  One command sync/copy between local and remote directories using rclone.
  Made for simplicity and efficiency (reduces unnecessary transfer of useless small files).
  
  Features:
  - Built-in ignore list for common "no need to backup" files
  - Records git commit hash for git repositories, without syncing .git directories
  - Supports both pull and push operations
  - Configure once, use forever
  
  Choose "pull" to download from the remote to the local path, or "push" to upload
  from the local path to the remote. If git repositories are found in the local path,
  the latest commit hash is recorded in a git repository info file for each repository.
  The .git directories are excluded from syncing by default.
  
Options:
  -h, --help
      Show this help message and exit.
  -y
      Skip confirmation prompts and run non-interactively (no user confirmation needed).
  --sync
      Use rclone sync instead of the default copy operation.
      WARNING: sync DELETES files in the destination that are absent from the source.
      When used without -y or --dry-run, a preview of files to be deleted is shown
      and a separate confirmation is required before proceeding.
  
  --exclude [pattern]
      Exclude files matching the given pattern. Can be specified multiple times.
        Note: always add quoted patterns to avoid shell expansion.
            For example: --exclude "data/**" --exclude "*.log"
  --include [pattern]
      Include files matching the given pattern. Can be specified multiple times.
        Note: always add quoted patterns to avoid shell expansion.
              For example: --include "data/**" --include "*.txt"
        Note: If any --include is specified, all other files not explicitly included
              will be excluded.
  [additional rclone parameters]
      Any extra parameters you want to pass to rclone (e.g., --dry-run).
  
Notes:
  1. The options --progress and --links are always included. On "pull," the script adds
     "--exclude \$SCRIPT_NAME" to avoid deleting itself.
  2. Setting ALLOW_PULL=false or ALLOW_PUSH=false disables that specific direction.
  
Examples:
  $SCRIPT_NAME pull
  $SCRIPT_NAME push --dry-run
  $SCRIPT_NAME push --include "src/**" --dry-run

EOF
    exit 1
}

# Show help
if [[ $# -lt 1 || "$1" == "-h" || "$1" == "--help" ]]; then
    usage
fi

# Parse -y and --dry-run arguments for no confirmation
NO_CONFIRM=false
NEW_ARGS=()
has_dry_run=false
for arg in "$@"; do
    if [[ "$arg" == "-y" ]]; then
        NO_CONFIRM=true
        continue
    fi
    if [[ "$arg" == "--dry-run" ]]; then
        NO_CONFIRM=true
        has_dry_run=true
        continue
    fi
    if [[ "$arg" == "--sync" ]]; then
        OPERATION="sync"
        continue
    fi
    NEW_ARGS+=("$arg")
    # skip empty args
done
set -- "${NEW_ARGS[@]}" # Update positional parameters with filtered arguments

if [[ "$REMOTE_PATH" == "" ]]; then
    echo "Error: Please set the REMOTE_PATH variable in the script."
    usage
    exit 1
fi

if [[ ! -d "$LOCAL_PATH" ]]; then
    echo "Error: LOCAL_PATH '$LOCAL_PATH' is not a directory."
    exit 1
fi

# Get sync direction first
SYNC_DIRECTION="$1"
shift
if [[ "$SYNC_DIRECTION" == "pull" ]]; then
    if [[ "$ALLOW_PULL" != true ]]; then
        echo "Pulling is disabled."
        exit 1
    fi
elif [[ "$SYNC_DIRECTION" == "push" ]]; then
    if [[ "$ALLOW_PUSH" != true ]]; then
        echo "Pushing is disabled."
        exit 1
    fi
else
    echo "Error: SYNC_DIRECTION (first argument) can only be 'pull' or 'push'."
    exit 1
fi

# Capture any additional rclone parameters
# Use array instead of $@ for easier manipulation
EXTRA_PARAMS=("$@")

# Ensure rclone is installed
if ! command -v rclone &>/dev/null; then
    echo "Error: rclone is not installed. Please install rclone first."
    exit 1
fi

# Print rclone version
echo "Using rclone version: $(rclone version | awk 'NR==1{print $2}')"

# Check if the remote directory exists
if [[ "$REMOTE_PATH" == "__test" ]]; then
    echo "Warning: The remote path is set to '__test'. Please change it to the actual path."
    echo "Skipping remote path existence check."
else
    if ! rclone config show "$REMOTE_NAME" &>/dev/null; then
        echo "Error: Rclone remote '$REMOTE_NAME' does not exist."
        exit 1
    fi
    if ! rclone lsjson "$REMOTE_NAME:$REMOTE_PATH" &>/dev/null; then
        echo "Error: Remote directory $REMOTE_NAME:$REMOTE_PATH does not exist."
        exit 1
    fi
fi

if [[ "$SYNC_DIRECTION" == "pull" ]]; then
    echo "Source -> Destination:"
    echo "    $REMOTE_NAME:$REMOTE_PATH (remote) -> $LOCAL_PATH (local)"
else
    echo "Source -> Destination:"
    echo "    $LOCAL_PATH (local) -> $REMOTE_NAME:$REMOTE_PATH (remote)"
fi
echo
echo "Existing files in the destination will be updated if they differ from the source."
if [[ $OPERATION == "sync" ]]; then
    echo "WARNING: Sync mode is enabled:"
    echo "    This will DELETE files in the destination that are absent from the source."
else
    echo "No files will be deleted."
fi
echo

# Construct the rclone command
cmd=("rclone" "$OPERATION")
rclone_paras=("--links" "--use-cookies" "--transfers" "4" "--timeout" "60m")
# Check if EXTRA_PARAMS contains --transfers and --timeout, if so,
# remove them from rclone_paras, they will be added later with EXTRA_PARAMS.
for ((i = 0; i < ${#EXTRA_PARAMS[@]}; i++)); do
    case "${EXTRA_PARAMS[i]}" in
    # Check from back to front to avoid index issues
    --timeout)
        rclone_paras=("${rclone_paras[@]:0:4}" "${rclone_paras[@]:6}")
        ((i++)) # Skip the next value as it is the associated value
        ;;
    --transfers)
        rclone_paras=("${rclone_paras[@]:0:2}" "${rclone_paras[@]:4}")
        ((i++))
        ;;
    esac
done

if [[ "$SYNC_DIRECTION" == "pull" ]]; then
    src="${REMOTE_NAME}:${REMOTE_PATH}"
    dest="${LOCAL_PATH}"
    # Add script and config file to exclude array for pull operations
    global_exclude+=("$(basename -- "$SCRIPT_NAME")")
    global_exclude+=("$(basename -- "$CONFIG_FILE")")
elif [[ "$SYNC_DIRECTION" == "push" ]]; then
    src="${LOCAL_PATH}"
    dest="${REMOTE_NAME}:${REMOTE_PATH}"
else
    : # Do nothing, already checked above
fi

# Create temporary filter file for exclude patterns
FILTER="$(mktemp)" || { echo "Error: Failed to create temporary filter file"; exit 1; }
cleanup_filter() {
    rm -f "$FILTER"
}
trap cleanup_filter EXIT
# Exit explicitly, otherwise the script would continue after an interrupted step
trap 'exit 130' INT
trap 'exit 143' TERM

# Extract --include and --exclude arguments from EXTRA_PARAMS
# These will be added to the filter file in order
filter_params=()
filtered_extra_params=()
skip_next=false
has_includes=false
for param in "${EXTRA_PARAMS[@]}"; do
    if [[ "$skip_next" == true ]]; then
        filter_params+=("$param")
        skip_next=false
        continue
    fi
    if [[ "$param" == "--include" ]]; then
        filter_params+=("include")
        skip_next=true
        has_includes=true
        continue
    fi
    if [[ "$param" == "--exclude" ]]; then
        filter_params+=("exclude")
        skip_next=true
        continue
    fi
    filtered_extra_params+=("$param")
done

# Validate that every --include/--exclude has a corresponding pattern
if [[ "$skip_next" == true ]]; then
    echo "Error: --include or --exclude requires a pattern argument"
    exit 1
fi
EXTRA_PARAMS=("${filtered_extra_params[@]}")

# Build filter file with structure:
# 1. Global excludes from config, add script and config file for pull
# 2. Includes/excludes from EXTRA_PARAMS (in order)
# 3. Excludes from config
#
# RATIONALE: Global excludes are enforced FIRST to prevent accidental syncing of
# system artifacts like .git/, __pycache__/, and editor temp files. This design
# ensures that global excludes take precedence over any --include flags, protecting
# critical system files even if the user explicitly tries to include them.
# This is a deliberate security decision: some exclusions are non-negotiable.

echo "# ---- global excludes ----" >"$FILTER"
for pattern in "${global_exclude[@]}"; do
    echo "- $pattern" >>"$FILTER"
done

# Add includes/excludes from command line in order
if [[ ${#filter_params[@]} -gt 0 ]]; then
    echo "" >>"$FILTER"
    echo "# ---- includes/excludes from command line ----" >>"$FILTER"
    i=0
    while [[ $i -lt ${#filter_params[@]} ]]; do
        type="${filter_params[$i]}"
        ((i++))
        pattern="${filter_params[$i]}"
        ((i++))
        if [[ "$type" == "include" ]]; then
            echo "+ $pattern" >>"$FILTER"
        else
            echo "- $pattern" >>"$FILTER"
        fi
    done
fi

# Add specific excludes from config
if [[ ${#exclude[@]} -gt 0 ]]; then
    echo "" >>"$FILTER"
    echo "# ---- excludes from config ----" >>"$FILTER"
    for pattern in "${exclude[@]}"; do
        echo "- $pattern" >>"$FILTER"
    done
fi

# If includes are specified, add final catch-all to exclude everything else
if [[ "$has_includes" == true ]]; then
    echo "" >>"$FILTER"
    echo "# ---- include detected: exclude everything else ----" >>"$FILTER"
    echo "- **" >>"$FILTER"
fi

# Print a compact overview of the filters. Global excludes are only counted, long config excludes are
# shortened, filters given on the command line are always shown in full.
config_name="$(basename -- "$CONFIG_FILE")"
echo "======== Filters: ========"
if [[ "$SYNC_DIRECTION" == "pull" ]]; then
    echo "Global excludes: ${#global_exclude[@]} patterns (global_exclude in $config_name, plus this script and its config)"
else
    echo "Global excludes: ${#global_exclude[@]} patterns (global_exclude in $config_name)"
fi
if [[ ${#filter_params[@]} -gt 0 ]]; then
    echo "From command line:"
    for ((i = 0; i < ${#filter_params[@]}; i += 2)); do
        if [[ "${filter_params[i]}" == "include" ]]; then
            echo "  + ${filter_params[i + 1]}"
        else
            echo "  - ${filter_params[i + 1]}"
        fi
    done
fi
if [[ ${#exclude[@]} -gt $MAX_LISTED_EXCLUDES ]]; then
    echo "Config excludes: ${#exclude[@]} patterns (exclude in $config_name)"
    printf '  - %s\n' "${exclude[@]:0:SHORT_LISTED_EXCLUDES}"
    echo "  ... and $((${#exclude[@]} - SHORT_LISTED_EXCLUDES)) more"
elif [[ ${#exclude[@]} -gt 0 ]]; then
    echo "Config excludes:"
    printf '  - %s\n' "${exclude[@]}"
fi
if [[ "$has_includes" == true ]]; then
    echo "Everything not explicitly included is excluded."
fi
echo "=========================="

# Add filter file to rclone parameters
rclone_paras+=("--filter-from" "$FILTER")

# Set by list_changing_files_by_dry_run:
# true if any file-level change is detected, false otherwise.
DRY_RUN_HAS_CHANGES=false

# Print "N file(s), SIZE" for items formatted as "path | size", with sizes as printed by rclone (e.g. 4.511Ki).
# rclone rounds the size of each file, so the total is approximate for large lists.
summarize_items() {
    printf '%s\n' "$@" | LC_ALL=C awk '
        {
            size = $0
            if (!sub(/^.* \| /, "", size)) size = 0
            unit = index("KMGTPE", substr(size, length(size) - 1, 1))
            if (size !~ /i$/) unit = 0
            total += size * 1024 ^ unit
        }
        END {
            split("B KiB MiB GiB TiB PiB EiB", units, " ")
            u = 1
            while (total >= 1024 && u < 7) { total /= 1024; u++ }
            printf "%d %s, %s %s\n", NR, (NR == 1 ? "file" : "files"), \
                (u == 1 ? sprintf("%d", total) : sprintf("%.2f", total)), units[u]
        }'
}

list_changing_files_by_dry_run() {
    local dry_run_cmd=("$@")
    local -a filtered_params=()
    # Make sure to remove any existing --progress and existing --dry-run from the command to avoid duplicate outputs and conflicts
    for p in "${dry_run_cmd[@]}"; do
        [[ "$p" != "--progress" && "$p" != "--dry-run" ]] && filtered_params+=("$p")
    done
    # The list is read from rclone's log, so the log settings are fixed for the dry-run. The last flag wins and flags
    # win over RCLONE_* variables, so options like -q or --use-json-log cannot hide pending changes.
    dry_run_cmd=("${filtered_params[@]}" "--dry-run" "--quiet=false" "--verbose=0" "--log-level" "NOTICE"
        "--log-file=" "--log-format" "date,time" "--use-json-log=false" "--syslog=false" "--progress=false")
    local line
    local after_notice path remainder action tail size
    local -a delete_items=()
    local -a copy_items=()
    local -a mtime_items=()
    local -a other_items=()
    local -a error_lines=()
    local status_marker="__dry_run_exit_status__"
    local dry_run_status=1 # Stays 1 (failed) if the dry-run ends without reporting its status

    # Extract changed files from dry-run output (lines starting with "NOTICE: ") while it is running.
    # Files to copy are printed as soon as rclone reports them, all other changes are grouped below.
    # The exit status of the dry-run is passed on as the last line of its output.
    while IFS= read -r line; do
        if [[ "$line" == "$status_marker "* ]]; then
            dry_run_status="${line#"$status_marker "}"
            continue
        fi
        # After an error rclone may retry the whole dry-run and report every file again, so start over
        if [[ "$line" =~ " ERROR : Attempt "([0-9]+)/([0-9]+)" failed" && ${BASH_REMATCH[1]} -lt ${BASH_REMATCH[2]} ]]; then
            delete_items=()
            copy_items=()
            mtime_items=()
            other_items=()
            error_lines=()
            echo "rclone reported an error and checks again (attempt ${BASH_REMATCH[1]}/${BASH_REMATCH[2]} failed). Starting a new list:"
            continue
        fi
        if [[ "$line" == *" ERROR : "* || "$line" == *" CRITICAL: "* || "$line" == *" NOTICE: Failed to "* || "$line" == *" NOTICE: Fatal error: "* ]]; then
            error_lines+=("$line")
            continue
        fi
        [[ "$line" != *" NOTICE: "* ]] && continue
        [[ "$line" != *": Skipped "* ]] && continue
        [[ "$line" != *" as --dry-run is set"* ]] && continue

        after_notice="${line#* NOTICE: }"
        path="${after_notice%%: Skipped *}"
        remainder="${after_notice#"$path: Skipped "}"
        action="${remainder%% as --dry-run is set*}"
        tail="${remainder#"$action as --dry-run is set"}"

        size=""
        if [[ "$tail" =~ \(size[[:space:]]+([^\)]+)\) ]]; then
            size="${BASH_REMATCH[1]}"
        fi

        case "$action" in
        delete)
            delete_items+=("$path${size:+ | $size}")
            ;;
        copy)
            if [[ ${#copy_items[@]} -eq 0 ]]; then
                if [[ "$SYNC_DIRECTION" == "pull" ]]; then
                    echo "Will DOWNLOAD from remote to local:"
                else
                    echo "Will UPLOAD from local to remote:"
                fi
            fi
            copy_items+=("$path${size:+ | $size}")
            echo "  $path${size:+ | $size}"
            ;;
        "set directory modification time"|"set modification time"|"update modification time")
            mtime_items+=("$path${size:+ | $size}")
            ;;
        *)
            other_items+=("${action^}: $path${size:+ | $size}")
            ;;
        esac
    done < <("${dry_run_cmd[@]}" 2>&1; printf '\n%s %d\n' "$status_marker" "$?")

    if [[ ${#mtime_items[@]} -gt 0 ]]; then
        echo "Will update modification time:"
        for item in "${mtime_items[@]}"; do
            echo "  $item"
        done
    fi
    if [[ ${#other_items[@]} -gt 0 ]]; then
        echo "Other changes to be done:"
        for item in "${other_items[@]}"; do
            echo "  $item"
        done
    fi
    if [[ ${#delete_items[@]} -gt 0 ]]; then
        if [[ "$SYNC_DIRECTION" == "pull" ]]; then
            echo "Will DELETE from local:"
        else
            echo "Will DELETE from remote:"
        fi
        for item in "${delete_items[@]}"; do
            echo "  $item"
        done
    fi

    # Totals go last, so they stay visible below a long file list.
    if [[ $((${#delete_items[@]} + ${#copy_items[@]})) -gt 0 ]]; then
        echo
        if [[ ${#delete_items[@]} -gt 0 ]]; then
            echo "Total to DELETE: $(summarize_items "${delete_items[@]}")"
        fi
        if [[ ${#copy_items[@]} -gt 0 ]]; then
            if [[ "$SYNC_DIRECTION" == "pull" ]]; then
                echo "Total to DOWNLOAD: $(summarize_items "${copy_items[@]}")"
            else
                echo "Total to UPLOAD: $(summarize_items "${copy_items[@]}")"
            fi
        fi
    fi

    # rclone dry-run summary can report checks only and no file-level changes.
    # In that case, surface a clear message instead of printing nothing.
    local total_changes=$(( ${#delete_items[@]} + ${#copy_items[@]} + ${#mtime_items[@]} + ${#other_items[@]} ))
    DRY_RUN_HAS_CHANGES=false
    if [[ $total_changes -gt 0 ]]; then
        DRY_RUN_HAS_CHANGES=true
    fi
    if [[ $dry_run_status -eq 0 && $total_changes -eq 0 ]]; then
        echo "Nothing will change."
    fi

    if [[ $dry_run_status -ne 0 && ${#error_lines[@]} -gt 0 ]]; then
        echo
        echo "Errors reported by rclone:" >&2
        printf '  %s\n' "${error_lines[@]:0:MAX_LISTED_ERRORS}" >&2
        if [[ ${#error_lines[@]} -gt $MAX_LISTED_ERRORS ]]; then
            echo "  ... and $((${#error_lines[@]} - MAX_LISTED_ERRORS)) more" >&2
        fi
    fi

    return $dry_run_status
}



# Function to scan directories and subdirectories for .git directories and record the latest commit hash
scan_and_record_git_commit() {
    local dir="$1"
    local header="============ git repository information ============"
    header="${header//\//}" # Header cannot contain slashes, remove them
    # Check if the directory exists
    if [[ ! -d "$dir" ]]; then
        echo "Directory $dir does not exist, skip git repository scan."
        return 1
    fi
    # Check if the directory is empty
    if ! find "$dir" -mindepth 1 -maxdepth 1 | read -r; then
        return 1
    fi
    local found_repos=1 # 1 indicates no repos found initially (false)
    for subdir in "$dir"/*; do
        if [[ ! -d "$subdir" ]]; then
            continue
        elif [[ -d "$subdir/.git" ]]; then
            local repo_label="${subdir#"$LOCAL_PATH"/}" repo_note=""
            if commit_hash=$(git -C "$subdir" rev-parse HEAD); then
                found_repos=0 # 0 indicates repos found (true)

                # Get all remotes (could be none, one, or multiple)
                remote_info=""
                if remotes=$(git -C "$subdir" remote 2>/dev/null) && [[ -n "$remotes" ]]; then
                    # Has remotes - get URLs for all of them, one per line
                    while IFS= read -r remote_name; do
                        if [[ -n "$remote_name" ]]; then
                            remote_url=$(git -C "$subdir" config --get "remote.${remote_name}.url" 2>/dev/null)
                            if [[ -n "$remote_url" ]]; then
                                if [[ -n "$remote_info" ]]; then
                                    remote_info="${remote_info}$'\n'${remote_name}: ${remote_url}"
                                else
                                    remote_info="${remote_name}: ${remote_url}"
                                fi
                            fi
                        fi
                    done <<< "$remotes"
                else
                    # No remotes
                    remote_info="No remotes configured, only current status will be backed up."
                    repo_note=" (no remote configured!)"
                    GIT_REPOS_WITHOUT_REMOTE=$((GIT_REPOS_WITHOUT_REMOTE + 1))
                fi

                git_status=$(git -C "$subdir" status --porcelain)
                git_status_line=""
                if [[ -n "$git_status" ]]; then
                    # Clean up git status by removing empty lines and normalizing line endings
                    git_status_line=$(echo "$git_status" | sed 's/\r$//' | sed '/^$/d')
                else
                    git_status_line="Working directory clean"
                fi
                # Record git repository information
                subdir_name=$(basename "$subdir")
                git_info_file="$(dirname "$subdir")/${subdir_name}_git_repository.txt"

                # Check if the current repository state is already recorded
                # Normalize line endings in the git info file for comparison (convert CRLF to LF)
                local normalized_previous_records=""
                if [[ -f "$git_info_file" ]]; then
                    normalized_previous_records=$(sed 's/\r$//' "$git_info_file")
                    normalized_previous_records=$(echo "$normalized_previous_records" | tac | sed "/${header}/q" | tac | tr -d '[:space:]')
                fi
                local current_entry=$(cat <<EOF
Commit Hash: $commit_hash
Remote(s):
$remote_info
Git Status:
$git_status_line
EOF
                )
                local current_entry_oneline=$(echo "$current_entry" | tr -d '[:space:]')
                if [[ -n "$normalized_previous_records" ]] && echo "$normalized_previous_records" | grep -qF "$current_entry_oneline"; then
                    echo "  $repo_label: ${commit_hash:0:7}, already recorded$repo_note"
                else
                    # Write new git repository information by appending
                    echo "$header" >>"$git_info_file"
                    echo "Date: $(date)" >>"$git_info_file"
                    echo -e "$current_entry" >>"$git_info_file"

                    echo "  $repo_label: ${commit_hash:0:7}, recorded$repo_note"
                fi
            else
                echo "  $repo_label: Warning: failed to record commit hash"
            fi
        else
            scan_and_record_git_commit "$subdir"
            local subdir_found_repos=$?
            # Update found_repos if subdir found any repos (0 indicates found)
            if [[ $subdir_found_repos -eq 0 ]]; then
                found_repos=0
            fi
        fi
    done
    return $found_repos # Return 0 if any repos found, else 1
}

if [[ "$RECORD_GIT_COMMIT" == true && "$SYNC_DIRECTION" == "push" ]]; then
    echo "Searching git repositories..."
    GIT_REPOS_WITHOUT_REMOTE=0
    if scan_and_record_git_commit "$LOCAL_PATH"; then
        if [[ $GIT_REPOS_WITHOUT_REMOTE -gt 0 ]]; then
            echo "Warning: Without a remote, only the current state of a repository is backed up, not its history."
            echo "         Please use a dedicated remote (GitLab or GitHub etc.) to track changes!"
        fi
    else
        echo "No git repositories found in '$LOCAL_PATH'"
    fi
fi

# Use array expansion to preserve quoted arguments
cmd+=("$src" "$dest" "${rclone_paras[@]}" "${EXTRA_PARAMS[@]}")

# Print out what will be changed by the operation using a dry-run
echo
if [[ $has_dry_run == true ]]; then
    echo "Dry-run mode enabled. The command will not be executed."
    echo "Potential changes identified by rclone dry-run:"
    echo
    list_changing_files_by_dry_run "${cmd[@]}" || {
        status=$?
        echo "Error: rclone dry-run failed. Aborting." >&2
        exit "$status"
    }
    exit 0
else
    echo "Checking for changes (rclone dry-run)..."
    list_changing_files_by_dry_run "${cmd[@]}" || {
        status=$?
        echo "Error: rclone dry-run (pre-check) failed. Aborting before executing real command." >&2
        exit "$status"
    }
    if [[ "$DRY_RUN_HAS_CHANGES" != true ]]; then
        exit 0
    fi
    echo
    cmd+=("--progress")
    echo "Final rclone command:"
    printf "%q " "${cmd[@]}"
    echo
fi

if [[ "$NO_CONFIRM" == true ]]; then
    confirm="y"
    if [[ $OPERATION == "copy" ]]; then
        no_confirm_wait=5
    else
        no_confirm_wait=10
    fi
    echo "Waiting for $no_confirm_wait seconds before auto-confirming..."
    sleep "$no_confirm_wait"
else
    echo -n "Confirm? (y/n) "
    read confirm
fi
if [[ "$confirm" != "y" ]]; then
    echo "Aborting operation."
    exit 1
fi

# Extra safety confirmation for potentially destructive sync operations
if [[ "$OPERATION" == "sync" && "$NO_CONFIRM" != true ]]; then
    echo
    echo "WARNING: You are about to run an rclone sync operation."
    echo "This may DELETE files at the destination to match the source."
    echo -n "Type 'delete' to confirm you understand deletions may occur (or anything else to abort): "
    read delete_confirm
    if [[ "$delete_confirm" != "delete" ]]; then
        echo "Aborting sync operation due to missing deletion confirmation."
        exit 1
    fi
fi

if [[ "$REMOTE_PATH" == "__test" ]]; then
    echo "Warning: Test mode is enabled. The command will not be executed."
else
    # Execute the command using array expansion
    "${cmd[@]}"
fi
