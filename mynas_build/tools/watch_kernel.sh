#!/bin/bash
# Kernel version watcher - checks kernel.org for new versions matching WATCH_VERSION
# Fixed: removed set -x (causes massive log bloat), added lock mechanism, added timeout

set -o pipefail
# NOTE: intentionally NOT using set -x or set -e
# set -x causes massive output overhead during long builds
# set -e would exit on any non-critical command failure

WATCH_VERSION="${1:-6.18}"
HOOK="${2:-compile_kernel}"
CURDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASEDIR="$(dirname "$CURDIR")"

LOCK_FILE="/tmp/watch_kernel.lock"
TIMEOUT_SECONDS=28800  # 8 hours max for full build cycle

# --- Lock mechanism ---
acquire_lock() {
    if [ -f "$LOCK_FILE" ]; then
        local lock_pid
        lock_pid=$(cat "$LOCK_FILE" 2>/dev/null)
        # Check if the process is still running
        if [ -n "$lock_pid" ] && kill -0 "$lock_pid" 2>/dev/null; then
            echo "⚠️  Another instance is running (PID $lock_pid), exiting."
            echo "$(date '+%Y-%m-%d %H:%M:%S') - Skip: another instance running (PID $lock_pid)" >> "$BASEDIR/watch.log"
            exit 1
        else
            echo "ℹ️  Stale lock file found, removing."
            rm -f "$LOCK_FILE"
        fi
    fi
    echo $$ > "$LOCK_FILE"
    trap 'rm -f "$LOCK_FILE"' EXIT
}

release_lock() {
    rm -f "$LOCK_FILE"
}

# --- Timeout wrapper ---
run_with_timeout() {
    local timeout_val="$1"
    shift
    local func_name="$1"
    shift
    # Export function and required variables for child bash process
    export -f "$func_name"
    export BASEDIR
    local args="$*"
    if ! timeout "$timeout_val" bash -c "$func_name $args"; then
        echo "⏱️  Command timed out after ${timeout_val}s: $*" >> "$BASEDIR/watch.log"
        return 124  # timeout exit code
    fi
    return $?
}

# --- Compile Kernel ---
function compile_kernel() {
    local ver="$1"
    cd "$BASEDIR/kernel" || return 1
    ./build.sh init_source --kernel_version=v$ver && ./build.sh clean && ./build.sh build --kernel_version=v$ver && ./build.sh copy_deb
}

# --- Build ISO ---
function build_iso() {
    local ver="$1"
    cd "$BASEDIR" || return 1
    PATH=$PATH:/usr/sbin make >> "$BASEDIR/${ver}_build_iso.log" 2>&1
    return $?
}

# --- Check for new version ---
function check_ver() {
    acquire_lock
    
    # Fetch kernel.org XML feed with timeout and retry
    local max_retries=3
    local retry=0
    XML_FEED=""
    
    while [ $retry -lt $max_retries ] && [ -z "$XML_FEED" ]; do
        retry=$((retry + 1))
        XML_FEED=$(curl -s --connect-timeout 15 --max-time 60 https://www.kernel.org/feeds/kdist.xml 2>/dev/null)
        if [ -z "$XML_FEED" ]; then
            echo "$(date '+%Y-%m-%d %H:%M:%S') - curl attempt $retry/$max_retries failed, retrying..." >> "$BASEDIR/watch.log"
            sleep 5
        fi
    done
    
    if [ -z "$XML_FEED" ]; then
        echo "$(date '+%Y-%m-%d %H:%M:%S') - ERROR: Failed to fetch kernel.org feed after $max_retries attempts" >> "$BASEDIR/watch.log"
        release_lock
        exit 1
    fi
    
    XML_FEED=$(echo "$XML_FEED" | sed 's/&lt;/</g' | sed 's/&gt;/>/g')
    
    local table
    table=$(echo "$XML_FEED" | xmllint --xpath '//item/description/table' - 2>/dev/null)
    
    local table_array=()
    IFS=$'\t' read -d '' -r -a table_array < <(
        echo "$table" | awk 'BEGIN{RS="</table>"; ORS=""} /<table/{print $0"</table>\t"}'
    )
    
    local updated="false"
    local old
    old=$(cat "$BASEDIR/.kernel_version" 2>/dev/null || echo "")
    
    for one in "${table_array[@]}"; do
        local VER
        VER=$(echo "$one" | xmllint --xpath '//table//tr[1]/td[1]/strong/text()' - 2>/dev/null)
        
        if [[ "$VER" == "$WATCH_VERSION"* ]]; then
            if [[ "$VER" == "$old" ]]; then
                echo "$(date '+%Y-%m-%d %H:%M:%S') - No update, current version is latest: $VER" >> "$BASEDIR/watch.log"
            else
                echo "$(date '+%Y-%m-%d %H:%M:%S') - ✅ New version: $old --> $VER" >> "$BASEDIR/watch.log"
                
                # Run compile_kernel + build_iso within timeout
                #run_with_timeout "$TIMEOUT_SECONDS" $HOOK "$VER"
                $HOOK "$VER"
                local compile_status=$?
                if [ $compile_status -eq 0 ]; then
                    echo "$VER" > "$BASEDIR/.kernel_version"
                    echo "$(date '+%Y-%m-%d %H:%M:%S') - Kernel compiled successfully, starting ISO build..." >> "$BASEDIR/watch.log"
                    #run_with_timeout "$TIMEOUT_SECONDS" build_iso "$VER"
                    if [ ! -f "mynas-$VER-amd64.hybrid.iso" ]; then
                        build_iso "$VER"
                        local iso_status=$?
                        if [ $iso_status -eq 0 ]; then
                            echo "$(date '+%Y-%m-%d %H:%M:%S') - ISO build succeeded: $VER" >> "$BASEDIR/watch.log"
                        else
                            echo "$(date '+%Y-%m-%d %H:%M:%S') - ISO build failed with status $iso_status" >> "$BASEDIR/watch.log"
                        fi
                    else
                        echo "$(date '+%Y-%m-%d %H:%M:%S') - ISO exist : $VER" >> "$BASEDIR/watch.log"
                    fi
                else
                    echo "$(date '+%Y-%m-%d %H:%M:%S') - Kernel build failed with status $compile_status" >> "$BASEDIR/watch.log"
                fi
            fi
        fi
    done
    
    release_lock
}

check_ver
