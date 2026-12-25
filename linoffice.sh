#!/usr/bin/env bash

### This is a fork of Winapps (https://github.com/winapps-org/winapps/) with some things stripped out that are not required. Focus is only on connecting to a Windows VM running in a Podman container and mainly running (preconfigured) MS Office applications.

### 'WinApps' was renamed to 'LinOffice' to avoid conflicts and confusion if the normal WinApps is also installed.

### GLOBAL CONSTANTS ###
# ERROR CODES
readonly EC_MISSING_CONFIG=1
readonly EC_MISSING_FREERDP=2
readonly EC_FAIL_START=4
readonly EC_RESTART_TIMEOUT=9
readonly EC_UNKNOWN=11
readonly EC_NO_IP=12
readonly EC_UNSUPPORTED_APP=14
readonly EC_INVALID_FLAVOR=15
readonly EC_INVALID_SCALE=16

# PATHS
readonly SCRIPT_DIR_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"
# shellcheck source=lib/paths.sh
source "${SCRIPT_DIR_PATH}/lib/paths.sh" || exit 1
linoffice_ensure_dirs || exit 1
linoffice_seed_config || exit 1
# Locale scripts update compose.yaml and linoffice.conf.
# Run them only when this launch just created both files, not on every start.
if [[ "${LINOFFICE_SEEDED_COMPOSE:-0}" -eq 1 && "${LINOFFICE_SEEDED_CONF:-0}" -eq 1 ]]; then
    bash "$LINOFFICE_PREFIX/config/locale_reg.sh" || echo "LinOffice: locale_reg.sh failed; continuing with default regional settings." >&2
    bash "$LINOFFICE_PREFIX/config/locale_lang.sh" || echo "LinOffice: locale_lang.sh failed; continuing with default language settings." >&2
fi
linoffice_write_paths_env || true
readonly APPDATA_PATH="$LINOFFICE_DATA_DIR" # resolved the same way as setup.sh
readonly LASTRUN_PATH="${APPDATA_PATH}/lastrun"
readonly SLEEP_DETECT_PATH="${APPDATA_PATH}/last_activity"
readonly SLEEP_MARKER="${APPDATA_PATH}/sleep_marker"
readonly LOG_PATH="${APPDATA_PATH}/linoffice.log"
readonly CONFIG_PATH="$LINOFFICE_CONF_FILE"
readonly COMPOSE_PATH="$LINOFFICE_COMPOSE_FILE"
# Extra FreeRDP share. Filled in after linoffice.conf is loaded so RDP_FLAGS cannot drop it.
LINOFFICE_DRIVE_ARGS=()
# Outside Flatpak, FreeRDP runs inside the rootless Podman netns.
# waGetFreeRDPCommand clears this when FLATPAK_ID is set.
LINOFFICE_FREERDP_WRAP=(podman unshare --rootless-netns)

# MULTI-INSTANCE COORDINATION - NEW
readonly INSTANCE_ID="${RANDOM}_$$"
readonly INSTANCES_DIR="${APPDATA_PATH}/instances"
readonly INSTANCE_FILE="${INSTANCES_DIR}/${INSTANCE_ID}"
readonly MASTER_LOCK="${APPDATA_PATH}/cleanup.lock"

# OTHER
readonly CONTAINER_NAME="LinOffice"
readonly RDP_IP="127.0.0.1"
readonly RDP_PORT="3388"
readonly RUNID="${RANDOM}"
readonly WAFLAVOR="podman"
COMPOSE_COMMAND="podman-compose"

### GLOBAL VARIABLES ###
# WINAPPS CONFIGURATION FILE
RDP_USER="MyWindowsUser"
RDP_PASS="MyWindowsPassword"
RDP_FLAGS=""
RDP_KBD=""
FREERDP_COMMAND=""
REMOVABLE_MEDIA=""
RDP_SCALE=100
RDP_DEVICE_SCALE=100
# Full Windows desktop (`linoffice.sh windows`). "inherit" uses RDP_SCALE.
# Older linoffice.conf files omit this key. waLoadConfig keeps that meaning.
RDP_DESKTOP_SCALE="inherit"
RDP_DESKTOP_DEVICE_SCALE=100
AUTOPAUSE="on"
AUTOPAUSE_TIME="300"
HIDEF="on"
DEBUG="true"
CLEANUP_TIME_WINDOW=86400  # Default: 24 hours. Do not delete Office lock files older than 24 hours, to avoid deleting pre-existing files.
XWAYLAND=""

# OTHER
FREERDP_PID=-1
NEEDED_BOOT=false
IS_OFFICE_WXP_APP=false  
SCRIPT_START_TIME=0
SPLASH_PID=""
SPLASH_STATUS_FILE=""
SPLASH_TITLE="Starting LinOffice"
SPLASH_ICON=""

# Virtual environment support
USE_VENV=0
VENV_PATH=""

### TRAPS ###
# Catch SIGINT (CTRL+C) to call 'waCleanUp'.
trap waCleanupInstance SIGINT SIGTERM SIGHUP EXIT

### FUNCTIONS ###

# Name: 'waThrowExit'
# Role: Throw an error message and exit the script.
waThrowExit() {
    # Declare variables.
    local ERR_CODE="$1"
    local INVALID_SCALE_KEY="${2:-RDP_SCALE}"
    local INVALID_SCALE_VALUE="${3-}"

    # Throw error.
    case "$ERR_CODE" in
    "$EC_MISSING_CONFIG")
        # Missing LinOffice configuration file.
        dprint "ERROR: MISSING LINOFFICE CONFIGURATION FILE. EXITING."
        echo -e "The LinOffice configuration file is missing.\nPlease create a LinOffice configuration file at '${CONFIG_PATH}'."
        ;;
    "$EC_MISSING_FREERDP")
        dprint "ERROR: FREERDP VERSION 3 IS NOT INSTALLED. EXITING."
        if [[ -n "${FLATPAK_ID:-}" ]]; then
            echo -e "FreeRDP is missing from this Flatpak.\nReinstall LinOffice. You do not need a separate FreeRDP application."
        else
            echo -e "FreeRDP version 3 is not installed."
        fi
        ;;
    "$EC_FAIL_START")
        dprint "ERROR: WINDOWS FAILED TO START. EXITING."
        echo -e "Windows failed to start."
        ;;
    "$EC_RESTART_TIMEOUT")
        dprint "ERROR: WINDOWS TOOK TOO LONG TO RESTART. EXITING."
        echo -e "Windows took too long to restart."
        ;;
    "$EC_UNKNOWN")
        dprint "ERROR: UNKNOWN CONTAINER ERROR. EXITING."
        echo -e "Unknown Windows container error."
        ;;
    "$EC_NO_IP")
        dprint "ERROR: WINDOWS UNREACHABLE. EXITING."
        echo -e "Windows is unreachable.\nPlease ensure Windows is assigned an IP address."
        ;;
    "$EC_UNSUPPORTED_APP")
        dprint "ERROR: APPLICATION NOT FOUND. EXITING."
        echo -e "Application not found.\nPlease ensure the program is correctly configured as an officially supported application."
        ;;
    "$EC_INVALID_FLAVOR")
        dprint "ERROR: INVALID FLAVOR. EXITING."
        echo -e "Invalid LinOffice flavor.\nPlease ensure 'docker', 'podman' or 'libvirt' are specified as the flavor in the LinOffice configuration file."
        ;;
    "$EC_INVALID_SCALE")
        dprint "ERROR: ${INVALID_SCALE_KEY} MUST BE AN INTEGER. EXITING."
        echo -e "${INVALID_SCALE_KEY} must be an integer from 100 to 500; received '${INVALID_SCALE_VALUE}'.\nRDP_DESKTOP_SCALE may also be 'inherit'."
        ;;
    esac

    # Terminate the script.
    exit "$ERR_CODE"
}

# Name: 'dprint'
# Role: Conditionally print debug messages to a log file, creating it if it does not exist.
function dprint() {
    [ "$DEBUG" = "true" ] && echo "[$(date)-$RUNID] $1" >>"$LOG_PATH"
}
# Name: 'waFixRemovableMedia'
# Role: If user left REMOVABLE_MEDIA config null,fallback to /run/media for udisks defaults ,warning.
function waFixRemovableMedia() {
    if [ -z "$REMOVABLE_MEDIA" ]; then
        REMOVABLE_MEDIA="/run/media"  # Default for udisks
        dprint "NOTICE: Using default REMOVABLE_MEDIA: $REMOVABLE_MEDIA"
        echo -e "Using default removable media path: $REMOVABLE_MEDIA"
    fi
}

# Name: 'waAcquireLock'
# Role: Acquire lock with timeout, used for Office lock file cleanup
waAcquireLock() {
    local lock_file="$1"
    local timeout="${2:-5}"
    local elapsed=0
    
    while [ $elapsed -lt $timeout ]; do
        if (set -C; echo $$ > "$lock_file") 2>/dev/null; then
            return 0
        fi
        
        # Check if lock holder is still alive
        if [ -f "$lock_file" ]; then
            local lock_pid=$(cat "$lock_file" 2>/dev/null)
            if [ -n "$lock_pid" ] && ! kill -0 "$lock_pid" 2>/dev/null; then
                # Stale lock, remove it
                rm -f "$lock_file" 2>/dev/null
                continue
            fi
        fi
        
        sleep 1
        elapsed=$((elapsed + 1))
    done
    
    return 1
}

# Name: 'waReleaseLock'
# Role: Release previously acquired lock, used for Office lock file cleanup
waReleaseLock() {
    local lock_file="$1"
    local lock_pid=$(cat "$lock_file" 2>/dev/null)
    
    # Only remove if we own the lock
    if [ "$lock_pid" = "$$" ]; then
        rm -f "$lock_file" 2>/dev/null
    fi
}

# Name: 'waRegisterInstance'
# Role: Register this script instance, used for Office lock file cleanup
waRegisterInstance() {
    mkdir -p "$INSTANCES_DIR"
    
    # Create instance file with metadata
    cat > "$INSTANCE_FILE" << EOF
PID=$$
START_TIME=$SCRIPT_START_TIME
SCRIPT_ARGS=$*
OFFICE_APP=$IS_OFFICE_WXP_APP
FREERDP_PID=$FREERDP_PID
EOF
    
    dprint "REGISTERED INSTANCE: $INSTANCE_ID"
}

# Name: 'waUnregisterInstance'
# Role: Unregister this script instance, used for Office lock file cleanup
waUnregisterInstance() {
    rm -f "$INSTANCE_FILE" 2>/dev/null
    dprint "UNREGISTERED INSTANCE: $INSTANCE_ID"
}

# Name: 'waCheckMasterCleanup'
# Role: Check if master cleanup should run, used for Office lock file cleanup
waCheckMasterCleanup() {
    local force_cleanup="$1"
    
    if waAcquireLock "$MASTER_LOCK" 10; then
        dprint "ACQUIRED MASTER CLEANUP LOCK"
        
        local active_instances=0
        local office_instances=0
        
        if [ -d "$INSTANCES_DIR" ]; then
            for instance_file in "$INSTANCES_DIR"/*; do
                [ -f "$instance_file" ] || continue
                local instance_pid=$(grep "^PID=" "$instance_file" 2>/dev/null | cut -d= -f2)
                if [ -n "$instance_pid" ] && kill -0 "$instance_pid" 2>/dev/null; then
                    active_instances=$((active_instances + 1))
                    if grep -q "^OFFICE_APP=true" "$instance_file" 2>/dev/null; then
                        office_instances=$((office_instances + 1))
                    fi
                else
                    rm -f "$instance_file" 2>/dev/null
                fi
            done
        fi
        
        dprint "ACTIVE INSTANCES: $active_instances, OFFICE INSTANCES: $office_instances"
        
        # Run master cleanup if no active instances or forced (but only office cleanup if forced)
        if [ "$active_instances" -eq 0 ] || [ "$force_cleanup" = "true" ]; then
            if [ "$force_cleanup" = "true" ]; then
                dprint "FORCED CLEANUP REQUESTED"
                waMasterCleanup "$office_instances" "$force_cleanup"
            else
                waMasterCleanup "$office_instances" "false"
            fi
        fi
        
        waReleaseLock "$MASTER_LOCK"
    else
        dprint "COULD NOT ACQUIRE MASTER CLEANUP LOCK - ANOTHER INSTANCE CLEANING UP"
    fi
}

# Name: 'waMasterCleanup'
# Role: Master cleanup (runs only when needed), used for Office lock file cleanup
waMasterCleanup() {
    local office_instances="$1"
    local force_cleanup="$2"
    
    dprint "RUNNING MASTER CLEANUP (Force: $force_cleanup)"
    
    rm -f "${APPDATA_PATH}"/FreeRDP_Process_*.cproc 2>/dev/null
    
    if [ "$office_instances" -gt 0 ] || [ "$force_cleanup" = "true" ]; then
        dprint "RUNNING OFFICE CLEANUP"
        if [ "$force_cleanup" = "true" ]; then
            waOfficeCleanup 0  # No time restriction for full cleanup
        else
            waOfficeCleanup
        fi
    fi
    
    rmdir "$INSTANCES_DIR" 2>/dev/null
    
    dprint "MASTER CLEANUP COMPLETED"
}

# Name: 'waOfficeCleanup'
# Role: Office cleanup function, used for Office lock file cleanup
waOfficeCleanup() {
    local current_time=$(date +%s)
    local cleanup_start_time
    local LAST_CLEANUP_FILE="${APPDATA_PATH}/last_cleanup"

    if [ "$CLEANUP_TIME_WINDOW" = "unlimited" ]; then
        cleanup_start_time=0  # No time restriction
    elif [ -n "$CLEANUP_TIME_WINDOW" ]; then
        cleanup_start_time=$((current_time - CLEANUP_TIME_WINDOW))
    else
        cleanup_start_time=$(stat -t -c %Y "$LAST_CLEANUP_FILE" 2>/dev/null || echo $SCRIPT_START_TIME)
    fi
    
    dprint "OFFICE CLEANUP STARTED (Using cleanup_start_time: $cleanup_start_time)"
    
    local trash_cmd=""
    if command -v gio &> /dev/null; then
        trash_cmd="gio trash"
    elif command -v trash-put &> /dev/null; then
        trash_cmd="trash-put"
    else
        trash_cmd="rm"
        dprint "WARNING: No trash command found, files will be deleted permanently"
    fi
    
    local files_cleaned=0
    local files_skipped=0
    local find_paths=(~)
    [ -n "$REMOVABLE_MEDIA" ] && [ -d "$REMOVABLE_MEDIA" ] && find_paths+=("$REMOVABLE_MEDIA")
    while IFS= read -r -d '' lockfile; do
        local file_mtime=$(stat -c %Y "$lockfile" 2>/dev/null)
        if [ -n "$file_mtime" ]; then
            if [ "$cleanup_start_time" -eq 0 ] || [ "$file_mtime" -ge "$cleanup_start_time" ]; then
                dprint "CLEANING OFFICE FILE: $lockfile"
                if [ "$trash_cmd" = "rm" ]; then
                    rm "$lockfile" 2>/dev/null
                else
                    $trash_cmd "$lockfile" 2>/dev/null || rm "$lockfile" 2>/dev/null
                fi
                files_cleaned=$((files_cleaned + 1))
            else
                dprint "SKIPPING OLD OFFICE FILE: $lockfile (mtime: $file_mtime < $cleanup_start_time)"
                files_skipped=$((files_skipped + 1))
            fi
        fi
    done < <(find "${find_paths[@]}" -type f \( -name '~$*.xlsx' -o -name '~$*.docx' -o -name '~$*.pptx' -o -name '~$*.xlsm' -o -name '~$*.docm' -o -name '~$*.pptm' \) -not -path '*/.*' -print0 2>/dev/null)
    
    dprint "OFFICE CLEANUP COMPLETED - $files_cleaned files cleaned, $files_skipped files skipped"
    echo -e "Office cleanup completed: $files_cleaned files cleaned, $files_skipped files skipped"

    # Update last cleanup timestamp
    touch "$LAST_CLEANUP_FILE"
    dprint "UPDATED LAST CLEANUP TIMESTAMP: $LAST_CLEANUP_FILE"
}

# Name: 'waChildPids'
# Role: PIDs whose parent is $1. /proc/.../children is empty here: podman is
# multi-threaded and the child is recorded on a non-leader thread.
waChildPids() {
    local pid="$1"
    local d pp
    if command -v ps >/dev/null 2>&1; then
        ps -o pid= --ppid "$pid" 2>/dev/null
        return
    fi
    for d in /proc/[0-9]*; do
        pp="$(awk '/^PPid:/ {print $2; exit}' "$d/status" 2>/dev/null || true)"
        if [ "$pp" = "$pid" ]; then
            basename "$d"
        fi
    done
}

# Name: 'waFreeRdpPidTree'
# Role: Print a process and its descendants, children first.
waFreeRdpPidTree() {
    local pid="$1"
    local child
    for child in $(waChildPids "$pid"); do
        [[ "$child" =~ ^[0-9]+$ ]] || continue
        [ "$child" = "$pid" ] && continue
        waFreeRdpPidTree "$child"
    done
    printf '%s\n' "$pid"
}

# Name: 'waIsLinofficeRdpProc'
# Role: True when this PID is the podman unshare wrapper or the FreeRDP client.
waIsLinofficeRdpProc() {
    local cmd=""
    [ -r "/proc/$1/cmdline" ] || return 1
    cmd="$(tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null || true)"
    [[ "$cmd" == *xfreerdp* || "$cmd" == *Xfreerdp* || "$cmd" == *freerdp* || "$cmd" == *podman* ]]
}

# Name: 'waKillFreeRdpPid'
# Role: Stop one recorded FreeRDP session.
# Outside Flatpak the .cproc PID is `podman unshare`. Killing only that PID
# leaves xfreerdp running, and +auto-reconnect brings the old windows back
# after a VM reboot (#155). xfreerdp ignores SIGTERM, so survivors are SIGKILLed.
# Inside Flatpak the recorded PID is xfreerdp itself.
waKillFreeRdpPid() {
    local root="$1"
    local pid
    local -a pids=()

    [[ "$root" =~ ^[0-9]+$ ]] || return 0
    kill -0 "$root" 2>/dev/null || return 0
    waIsLinofficeRdpProc "$root" || return 0

    mapfile -t pids < <(waFreeRdpPidTree "$root")
    for pid in "${pids[@]}"; do
        waIsLinofficeRdpProc "$pid" || continue
        kill -TERM "$pid" 2>/dev/null || true
    done
    sleep 1
    for pid in "${pids[@]}"; do
        waIsLinofficeRdpProc "$pid" || continue
        kill -0 "$pid" 2>/dev/null || continue
        dprint "Force killing FreeRDP process $pid"
        kill -KILL "$pid" 2>/dev/null || true
    done
}

# Name: 'waKillRecordedFreeRdp'
# Role: Stop every FreeRDP session this app recorded, then drop the markers.
waKillRecordedFreeRdp() {
    local proc_file pid
    for proc_file in "${APPDATA_PATH}"/FreeRDP_Process_*.cproc; do
        [ -f "$proc_file" ] || continue
        pid="$(basename "$proc_file" | sed 's/FreeRDP_Process_\(.*\)\.cproc/\1/')"
        if [ -n "$pid" ]; then
            dprint "Terminating FreeRDP process $pid"
            waKillFreeRdpPid "$pid"
        fi
        rm -f "$proc_file" 2>/dev/null
    done
}

# Name: 'waWaitForAllProcesses'
# Role: Wait function with coordination between multiple Winoffice processes, used for Office lock file cleanup
waWaitForAllProcesses() {
    local max_wait_time=30
    local wait_elapsed=0
    local check_interval=2
    
    dprint "WAITING FOR ALL FREERDP PROCESSES TO CLOSE"
    
    # First, try to find and kill any remaining FreeRDP processes
    waKillRecordedFreeRdp
    
    # Then wait for any remaining processes to finish
    while ls "${APPDATA_PATH}"/FreeRDP_Process_*.cproc &>/dev/null; do
        if [ $wait_elapsed -ge $max_wait_time ]; then
            dprint "TIMEOUT WAITING FOR PROCESSES - FORCING CLEANUP"
            # Force remove any remaining process files
            rm -f "${APPDATA_PATH}"/FreeRDP_Process_*.cproc 2>/dev/null
            break
        fi
        
        sleep $check_interval
        wait_elapsed=$((wait_elapsed + check_interval))
        dprint "Still waiting for processes to close... ($wait_elapsed seconds elapsed)"
    done
    
    dprint "PROCESS CLEANUP COMPLETED"
    
    # Run cleanup after all processes are handled
    waCheckMasterCleanup "true"
}

# Name: 'waCleanupInstance'
# Role: Cleanup this script instance
waCleanupInstance() {
    dprint "CLEANUP INSTANCE: $INSTANCE_ID"

    waSplashClose
    
    # Unregister this instance
    waUnregisterInstance
    
    # Check if master cleanup should run
    waCheckMasterCleanup "false"
}

# Name: 'waPrepareSplashInfo'
# Role: Resolve splash title/icon from the requested app (if any).
waPrepareSplashInfo() {
    SPLASH_TITLE="Starting LinOffice"
    SPLASH_ICON=""

    case "$1" in
        word|excel|powerpoint|onenote|outlook)
            local info_file=""
            if [ -e "${LINOFFICE_PREFIX}/apps/${1}/info.txt" ]; then
                info_file="${LINOFFICE_PREFIX}/apps/${1}/info.txt"
                SPLASH_ICON="${LINOFFICE_PREFIX}/apps/${1}/icon.svg"
            elif [ -e "${APPDATA_PATH}/apps/${1}/info.txt" ]; then
                info_file="${APPDATA_PATH}/apps/${1}/info.txt"
                SPLASH_ICON="${APPDATA_PATH}/apps/${1}/icon.svg"
            fi
            if [ -n "$info_file" ]; then
                local app_full_name
                app_full_name=$(grep -m1 '^FULL_NAME=' "$info_file" | cut -d= -f2- | tr -d '"')
                if [ -n "$app_full_name" ]; then
                    SPLASH_TITLE="Starting ${app_full_name}"
                fi
            fi
            ;;
        windows)
            SPLASH_TITLE="Starting Windows"
            ;;
        manual)
            SPLASH_TITLE="Starting Windows app"
            ;;
        --startcontainer)
            SPLASH_TITLE="Starting Windows"
            ;;
    esac
}

# Name: 'waSplashShow'
# Role: Show a non-modal splash while Windows boots (no-op if GUI unavailable).
waSplashShow() {
    local message="${1:-Starting Windows...}"

    # Already showing — just refresh the status text.
    if [ -n "$SPLASH_PID" ]; then
        waSplashStatus "$message"
        return 0
    fi

    # No display available.
    [ -z "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ] && return 0

    local python_cmd=""
    if [ -n "$VENV_PATH" ] && [ -x "$VENV_PATH/bin/python3" ]; then
        python_cmd="$VENV_PATH/bin/python3"
    elif command -v python3 &>/dev/null; then
        python_cmd="python3"
    else
        return 1
    fi

    if ! "$python_cmd" -c "from PySide6.QtWidgets import QApplication" 2>/dev/null; then
        dprint "SPLASH SKIPPED: PySide6 not available"
        return 1
    fi

    local splash_script="${LINOFFICE_PREFIX}/gui/splash.py"
    if [ ! -f "$splash_script" ]; then
        return 1
    fi

    SPLASH_STATUS_FILE=$(mktemp "${TMPDIR:-/tmp}/linoffice-splash.XXXXXX") || return 1
    echo "$message" > "$SPLASH_STATUS_FILE"

    local -a splash_args=(--status-file "$SPLASH_STATUS_FILE" --title "$SPLASH_TITLE")
    if [ -n "$SPLASH_ICON" ] && [ -f "$SPLASH_ICON" ]; then
        splash_args+=(--icon "$SPLASH_ICON")
    fi

    "$python_cmd" "$splash_script" "${splash_args[@]}" &>/dev/null &
    SPLASH_PID=$!
    dprint "SPLASH STARTED PID=$SPLASH_PID"
}

# Name: 'waSplashStatus'
# Role: Update splash status text.
waSplashStatus() {
    [ -n "$SPLASH_STATUS_FILE" ] && [ -f "$SPLASH_STATUS_FILE" ] && echo "$1" > "$SPLASH_STATUS_FILE"
}

# Name: 'waSplashClose'
# Role: Close the splash window if it is open.
waSplashClose() {
    if [ -n "$SPLASH_STATUS_FILE" ] && [ -f "$SPLASH_STATUS_FILE" ]; then
        echo "CLOSE" > "$SPLASH_STATUS_FILE"
    fi
    if [ -n "$SPLASH_PID" ] && kill -0 "$SPLASH_PID" 2>/dev/null; then
        # Give it a moment to quit cleanly, then force if needed.
        local waited=0
        while kill -0 "$SPLASH_PID" 2>/dev/null && [ $waited -lt 10 ]; do
            sleep 0.1
            waited=$((waited + 1))
        done
        if kill -0 "$SPLASH_PID" 2>/dev/null; then
            kill "$SPLASH_PID" 2>/dev/null
        fi
        wait "$SPLASH_PID" 2>/dev/null || true
    fi
    SPLASH_PID=""
    if [ -n "$SPLASH_STATUS_FILE" ]; then
        rm -f "$SPLASH_STATUS_FILE"
        SPLASH_STATUS_FILE=""
    fi
}

# Name: 'waLastRun'
# Role: Determine the last time this script was run.
waLastRun() {
    # Declare variables.
    local LAST_RUN_UNIX_TIME=0
    local CURR_RUN_UNIX_TIME=0

    # Store the time this script was run last as a unix timestamp.
    if [ -f "$LASTRUN_PATH" ]; then
        LAST_RUN_UNIX_TIME=$(stat -t -c %Y "$LASTRUN_PATH")
        dprint "LAST_RUN: ${LAST_RUN_UNIX_TIME}"
    fi

    # Update the file modification time with the current time.
    touch "$LASTRUN_PATH"
    CURR_RUN_UNIX_TIME=$(stat -t -c %Y "$LASTRUN_PATH")
    dprint "THIS_RUN: ${CURR_RUN_UNIX_TIME}"
}

# Name: 'waResetSystem'
# Role: Reset the system by killing all FreeRDP processes, running cleanup, and rebooting the Windows VM
waResetSystem() {
    dprint "STARTING SYSTEM RESET"
    
    # 1. Kill all FreeRDP processes, including the client under podman unshare (#155).
    dprint "KILLING ALL FREERDP PROCESSES"
    waKillRecordedFreeRdp
    
    # 2. Run cleanup
    dprint "RUNNING FULL CLEANUP"
    waCheckMasterCleanup "true"
    
    # 3. Reboot Windows VM
    dprint "REBOOTING WINDOWS VM"
    echo -e "Rebooting Windows VM..."
    linoffice_compose restart &>/dev/null
    
    # Wait for container to restart
    local max_wait_time=300
    local wait_elapsed=0
    local check_interval=5
    
    dprint "WAITING FOR WINDOWS VM TO RESTART..."
    while (( wait_elapsed < max_wait_time )); do
        if [[ $("$WAFLAVOR" inspect --format='{{.State.Status}}' "$CONTAINER_NAME") == "running" ]]; then
            if waRdpReady; then
                dprint "WINDOWS VM RESTARTED SUCCESSFULLY"
                echo -e "Windows VM restarted successfully."
                break
            fi
        fi
        sleep $check_interval
        wait_elapsed=$((wait_elapsed + check_interval))
        if (( wait_elapsed % 30 == 0 )); then
            echo -e "Still waiting for Windows VM to restart... ($((wait_elapsed/60)) minutes elapsed)"
        fi
    done
    
    if (( wait_elapsed >= max_wait_time )); then
        dprint "TIMEOUT WAITING FOR WINDOWS VM TO RESTART"
        echo -e "Timeout waiting for Windows VM to restart. Please check the container status."
        waThrowExit $EC_FAIL_START
    fi
    
    dprint "SYSTEM RESET COMPLETED"
}

# Name: 'waFixScale'
# Role: Validate display scales and choose the nearest device scales.
# RDP_SCALE and RDP_DESKTOP_SCALE keep any integer from 100 to 500.
# The device scale, used by Microsoft Store apps, stays on 100, 140, or 180.
function waFixScale() {
    local SCALE_KEY=""
    local DEVICE_SCALE_KEY=""
    local ORIGINAL_SCALE=""
    local RAW_SCALE=""
    local SCALE_DIGITS=""
    local SCALE_VALUE=0
    local DEVICE_SCALE=0

    for SCALE_KEY in RDP_SCALE RDP_DESKTOP_SCALE; do
        ORIGINAL_SCALE="${!SCALE_KEY}"
        RAW_SCALE="$ORIGINAL_SCALE"
        RAW_SCALE="${RAW_SCALE#"${RAW_SCALE%%[![:space:]]*}"}"
        RAW_SCALE="${RAW_SCALE%"${RAW_SCALE##*[![:space:]]}"}"
        if [ "$SCALE_KEY" = "RDP_SCALE" ]; then
            DEVICE_SCALE_KEY="RDP_DEVICE_SCALE"
        else
            DEVICE_SCALE_KEY="RDP_DESKTOP_DEVICE_SCALE"
            if [ "$RAW_SCALE" = "inherit" ]; then
                RAW_SCALE="$RDP_SCALE"
            fi
        fi
        if [[ "$RAW_SCALE" == *% ]]; then
            RAW_SCALE="${RAW_SCALE%\%}"
            RAW_SCALE="${RAW_SCALE%"${RAW_SCALE##*[![:space:]]}"}"
        fi

        if [[ ! "$RAW_SCALE" =~ ^[+-]?[0-9]+$ ]]; then
            waThrowExit "$EC_INVALID_SCALE" "$SCALE_KEY" "$ORIGINAL_SCALE"
            return
        fi

        SCALE_DIGITS="${RAW_SCALE#[+-]}"
        while [[ "$SCALE_DIGITS" == 0* ]] && [ "$SCALE_DIGITS" != "0" ]; do
            SCALE_DIGITS="${SCALE_DIGITS#0}"
        done

        # Bound the value before arithmetic so a huge number cannot overflow.
        if [[ "$RAW_SCALE" == -* ]]; then
            SCALE_VALUE=0
        elif (( ${#SCALE_DIGITS} > 3 )); then
            SCALE_VALUE=501
        else
            SCALE_VALUE=$(( 10#$SCALE_DIGITS ))
        fi

        if (( SCALE_VALUE < 100 )); then
            SCALE_VALUE=100
            dprint "WARNING: ${SCALE_KEY} value '${ORIGINAL_SCALE}' is below 100. Clamping to '${SCALE_VALUE}'."
            echo -e "${SCALE_KEY} value '${ORIGINAL_SCALE}' is below 100.\nUsing '${SCALE_VALUE}'."
        elif (( SCALE_VALUE > 500 )); then
            SCALE_VALUE=500
            dprint "WARNING: ${SCALE_KEY} value '${ORIGINAL_SCALE}' is above 500. Clamping to '${SCALE_VALUE}'."
            echo -e "${SCALE_KEY} value '${ORIGINAL_SCALE}' is above 500.\nUsing '${SCALE_VALUE}'."
        fi

        DEVICE_SCALE=$(( SCALE_VALUE <= 120 ? 100 : SCALE_VALUE <= 160 ? 140 : 180 ))
        printf -v "$SCALE_KEY" '%s' "$SCALE_VALUE"
        printf -v "$DEVICE_SCALE_KEY" '%s' "$DEVICE_SCALE"
        if [ "$DEVICE_SCALE" != "$SCALE_VALUE" ]; then
            dprint "NOTICE: Approximating the device scale for ${SCALE_KEY} from '${SCALE_VALUE}' to '${DEVICE_SCALE}'. Desktop scale stays '${SCALE_VALUE}'."
        fi
    done
}

# Name: 'waLoadConfig'
# Role: Load the variables within the LinOffice configuration file.
function waLoadConfig() {
    # Load LinOffice configuration file.
    if [ -f "$CONFIG_PATH" ]; then
        source "$CONFIG_PATH"
        # Normalize FREERDP_COMMAND to an array
        if [ -n "$FREERDP_COMMAND" ]; then
            read -r -a FREERDP_COMMAND <<< "$FREERDP_COMMAND"
        else
            FREERDP_COMMAND=()
        fi
    else
        waThrowExit $EC_MISSING_CONFIG
    fi


    # Files created before separate desktop scaling have no RDP_DESKTOP_SCALE.
    # An empty value means the same thing: use RDP_SCALE.
    if [ -z "${RDP_DESKTOP_SCALE:-}" ]; then
        RDP_DESKTOP_SCALE="inherit"
    fi

    # An empty domain makes FreeRDP try Kerberos against the system default realm
    # (e.g. the stock ATHENA.MIT.EDU in /etc/krb5.conf), which can stall the
    # connection for minutes. '.' means the local Windows account and falls back
    # to NTLM immediately. See winapps-org/winapps#995.
    RDP_DOMAIN="${RDP_DOMAIN:-.}"

    # Resolve RemoteApp and full-desktop scale settings.
    waFixScale
    # Update when $REMOVABLE_MEDIA is null
    waFixRemovableMedia
    # Update $AUTOPAUSE_TIME.
    # RemoteApp RDP sessions take, at minimum, 20 seconds to be terminated by the Windows server.
    # Hence, subtract 20 from the timeout specified by the user, as a 'built in' timeout of 20 seconds will occur.
    # Source: https://techcommunity.microsoft.com/t5/security-compliance-and-identity/terminal-services-remoteapp-8482-session-termination-logic/ba-p/246566
    AUTOPAUSE_TIME=$((AUTOPAUSE_TIME - 20))
    AUTOPAUSE_TIME=$((AUTOPAUSE_TIME < 0 ? 0 : AUTOPAUSE_TIME))
    # Dedicated share for the data directory. The home share stays the real $HOME.
    LINOFFICE_DRIVE_ARGS=( "/drive:linoffice,${LINOFFICE_DATA_DIR}" )
    # Validate CLEANUP_TIME_WINDOW
    if [[ ! "$CLEANUP_TIME_WINDOW" =~ ^[0-9]+$ ]] && [ "$CLEANUP_TIME_WINDOW" != "unlimited" ]; then
        dprint "WARNING: Invalid CLEANUP_TIME_WINDOW '$CLEANUP_TIME_WINDOW'. Defaulting to 24 hours = 86400 seconds."
        CLEANUP_TIME_WINDOW=86400 # 24 hours
    fi
}

# Name: 'waGetFreeRDPCommand'
# Role: Determine the correct FreeRDP command to use.
function waGetFreeRDPCommand() {
    # Declare variables.
    local FREERDP_MAJOR_VERSION="" # Stores the major version of the installed copy of FreeRDP.

    # Check for 'xfreerdp3' command if the command variable is empty.
    if [ -z "$FREERDP_COMMAND" ]; then
        if command -v xfreerdp3 &>/dev/null; then
            # Check FreeRDP major version is 3 or greater.
            FREERDP_MAJOR_VERSION=$(xfreerdp3 --version | head -n 1 | grep -o -m 1 '\b[0-9]\S*' | head -n 1 | cut -d'.' -f1)
            if [[ $FREERDP_MAJOR_VERSION =~ ^[0-9]+$ ]] && ((FREERDP_MAJOR_VERSION >= 3)); then
                FREERDP_COMMAND=(xfreerdp3)
            fi
        fi
    fi

    # Check for 'xfreerdp' (fallback option)
    if [ -z "$FREERDP_COMMAND" ]; then
        # Check for 'xfreerdp'.
        if command -v xfreerdp &>/dev/null; then
            # Check FreeRDP major version is 3 or greater.
            FREERDP_MAJOR_VERSION=$(xfreerdp --version | head -n 1 | grep -o -m 1 '\b[0-9]\S*' | head -n 1 | cut -d'.' -f1)
            if [[ $FREERDP_MAJOR_VERSION =~ ^[0-9]+$ ]] && ((FREERDP_MAJOR_VERSION >= 3)); then
                FREERDP_COMMAND=(xfreerdp)
            fi
        fi

        # Check for FreeRDP Flatpak (fallback option).
        if [ -z "$FREERDP_COMMAND" ]; then
            if command -v flatpak &>/dev/null; then
                if flatpak list --columns=application | grep -q "^com.freerdp.FreeRDP$"; then
                    # Check FreeRDP major version is 3 or greater.
                    FREERDP_MAJOR_VERSION=$(flatpak list --columns=application,version | grep "^com.freerdp.FreeRDP" | awk '{print $2}' | cut -d'.' -f1)
                    if [[ $FREERDP_MAJOR_VERSION =~ ^[0-9]+$ ]] && ((FREERDP_MAJOR_VERSION >= 3)); then
                        FREERDP_COMMAND=(flatpak run --command=xfreerdp com.freerdp.FreeRDP)
                    fi
                fi
            fi
        fi

        # Use Xwayland if specific in config file
        if [ "$XWAYLAND" = "true" ] && [ -n "$WAYLAND_DISPLAY" ]; then
            FREERDP_COMMAND=(WAYLAND_DISPLAY= "${FREERDP_COMMAND[@]}")
        fi
    fi

    # Inside Flatpak, FreeRDP is the bundled binary and the sandbox shares the
    # host network namespace. rootlessport listens on 127.0.0.1 there, which is
    # the same path setup.sh already uses. Entering the Podman netns would
    # require FreeRDP to be installed on the host.
    if [[ -n "${FLATPAK_ID:-}" ]]; then
        LINOFFICE_FREERDP_WRAP=()
    else
        LINOFFICE_FREERDP_WRAP=(podman unshare --rootless-netns)
    fi

    if command -v "${FREERDP_COMMAND[0]}" &>/dev/null || \
    [ "${FREERDP_COMMAND[*]}" = "flatpak run --command=xfreerdp com.freerdp.FreeRDP" ]; then
        dprint "Using FreeRDP command '${FREERDP_COMMAND[*]}'."
    else
        waThrowExit "$EC_MISSING_FREERDP"
    fi

}

# Name: 'waRdpReady'
# Role: Return success only when the Windows RDP service itself answers.
#       A plain TCP connect to $RDP_IP:$RDP_PORT is not a readiness signal:
#       rootless podman's 'rootlessport' forwarder starts listening as soon as
#       the *container* starts, so the connect succeeds seconds before Windows
#       has even reached the boot loader. Launching a RemoteApp that early makes
#       the app start inside the VM while its window is never sent to the client
#       (Office running, nothing but a stray console window on screen).
#       This sends an X.224 Connection Request (TPKT + RDP negotiation request)
#       and requires a TPKT reply, which only the Windows RDP stack can produce.
function waRdpReady() {
    if ! command -v python3 &>/dev/null; then
        # Fallback: plain TCP probe (cannot tell the port forwarder apart).
        timeout 1 bash -c ">/dev/tcp/$RDP_IP/$RDP_PORT" 2>/dev/null
        return $?
    fi

    python3 -c '
import socket, sys
host, port = sys.argv[1], int(sys.argv[2])
# TPKT header + X.224 Connection Request + RDP_NEG_REQ (requestedProtocols = 3)
req = bytes.fromhex("03000013" "0ee00000000000" "0100080003000000")
try:
    sock = socket.create_connection((host, port), timeout=3)
    sock.settimeout(3)
    sock.sendall(req)
    data = sock.recv(4)
    sock.close()
except OSError:
    sys.exit(1)
sys.exit(0 if len(data) >= 4 and data[0] == 3 else 1)
' "$RDP_IP" "$RDP_PORT" &>/dev/null
}

# Name: 'waCheckContainerRunning'
# Role: Throw an error if the Docker container is not running.
function waCheckContainerRunning() {
    # Declare variables.
    local EXIT_STATUS=0
    local CONTAINER_STATE=""
    local TIME_ELAPSED=0
    local TIME_LIMIT=60
    local TIME_INTERVAL=5
    local MAX_WAIT_TIME=300  # Maximum time to wait for Windows RDP to answer

    # If the container does not exist at all, (re)create it
    if ! podman container exists "$CONTAINER_NAME" 2>/dev/null; then
        dprint "WINDOWS CONTAINER MISSING. RECREATING."
        echo -e "Creating Windows container."
        waSplashShow "Creating Windows container..."
        linoffice_compose up -d &>/dev/null
        NEEDED_BOOT=true
        # Give podman a moment to register the container before inspecting
        sleep 2
    fi

    # Determine the state of the container.
    CONTAINER_STATE=$("$WAFLAVOR" inspect --format='{{.State.Status}}' "$CONTAINER_NAME")

    # Check container state.
    # Note: Errors DO NOT result in non-zero exit statuses.
    # Docker: 'created', 'restarting', 'running', 'removing', 'paused', 'exited' or 'dead'.
    # Podman: 'created', 'running', 'paused', 'exited' or 'unknown'.
    case "$CONTAINER_STATE" in
        "created")
            dprint "WINDOWS CREATED. BOOTING WINDOWS."
            echo -e "Booting Windows."
            waSplashShow "Booting Windows..."
            linoffice_compose start &>/dev/null
            NEEDED_BOOT=true
            ;;
        "restarting")
            dprint "WINDOWS RESTARTING. WAITING."
            echo -e "Windows is currently restarting. Please wait."
            waSplashShow "Windows is restarting..."
            EXIT_STATUS=$EC_RESTART_TIMEOUT
            while (( TIME_ELAPSED < TIME_LIMIT )); do
                if [[ $("$WAFLAVOR" inspect --format='{{.State.Status}}' "$CONTAINER_NAME") == "running" ]]; then
                    EXIT_STATUS=0
                    dprint "WINDOWS RESTARTED."
                    echo -e "Restarted Windows."
                    NEEDED_BOOT=true
                    break
                fi
                sleep $TIME_INTERVAL
                TIME_ELAPSED=$((TIME_ELAPSED + TIME_INTERVAL))
            done
            ;;
        "paused")
            dprint "WINDOWS PAUSED. RESUMING WINDOWS."
            echo -e "Resuming Windows."
            linoffice_compose unpause &>/dev/null
            ;;
        "exited")
            dprint "WINDOWS SHUT OFF. BOOTING WINDOWS."
            echo -e "Booting Windows."
            waSplashShow "Booting Windows..."
            linoffice_compose start &>/dev/null
            NEEDED_BOOT=true
            ;;
        "dead")
            dprint "WINDOWS DEAD. RECREATING WINDOWS CONTAINER."
            echo -e "Re-creating and booting Windows."
            waSplashShow "Re-creating Windows container..."
            linoffice_compose down &>/dev/null && linoffice_compose up -d &>/dev/null
            NEEDED_BOOT=true
            ;;
        "unknown"|"")
            EXIT_STATUS=$EC_UNKNOWN
            ;;
    esac

    # Handle non-zero exit statuses.
    [ "$EXIT_STATUS" -ne 0 ] && waThrowExit "$EXIT_STATUS"

    # Wait for container to be fully ready after a boot (or when state requires it).
    if [[ "$NEEDED_BOOT" == "true" || "$CONTAINER_STATE" == "created" || "$CONTAINER_STATE" == "exited" || "$CONTAINER_STATE" == "dead" || "$CONTAINER_STATE" == "restarting" ]]; then
        dprint "WAITING FOR CONTAINER TO BE FULLY READY..."
        echo -e "Waiting for Windows to be ready..."
        waSplashShow "Waiting for Windows to be ready..."

        TIME_ELAPSED=0
        
        while (( TIME_ELAPSED < MAX_WAIT_TIME )); do
            # Check if container is running
            if [[ $("$WAFLAVOR" inspect --format='{{.State.Status}}' "$CONTAINER_NAME") == "running" ]]; then
                # Try to connect to RDP port to verify it's ready
                if waRdpReady; then
                    dprint "CONTAINER IS READY"
                    echo -e "Windows is ready."
                    # Add a delay after Windows is ready
                    if [ "$NEEDED_BOOT" = "true" ]; then
                        echo -e "Waiting for Windows services to initialize..."
                        waSplashStatus "Waiting for Windows services to initialize..."
                        sleep 20
                    fi
                    waSplashClose
                    break
                fi
            fi
            
            sleep 5
            TIME_ELAPSED=$((TIME_ELAPSED + 5))
            
            # Show progress every 30 seconds
            if (( TIME_ELAPSED % 30 == 0 )); then
                echo -e "Still waiting for Windows to be ready... ($TIME_ELAPSED seconds elapsed)"
                waSplashStatus "Still waiting for Windows... (${TIME_ELAPSED}s)"
            fi
        done
        
        # If we timed out waiting for the container
        if (( TIME_ELAPSED >= MAX_WAIT_TIME )); then
            dprint "TIMEOUT WAITING FOR CONTAINER TO BE READY"
            echo -e "Timeout waiting for Windows to be ready. Please try again."
            waSplashStatus "ERROR:Timed out waiting for Windows to be ready."
            sleep 2
            waSplashClose
            waThrowExit $EC_FAIL_START
        fi
    fi
}

# Name: 'waTimeSync'  
# Role: Detect if system went to sleep by comparing uptime progression, then sync time in Windows VM
function waTimeSync() {
    local CURRENT_TIME=$(date +%s)
    local CURRENT_UPTIME="$(awk '{print int($1)}' "/proc/uptime")"
    local STORED_TIME=0
    local STORED_UPTIME=0
    local EXPECTED_UPTIME=0
    local UPTIME_DIFF=0
    
    # Read stored values if file exists
    if [ -f "$SLEEP_DETECT_PATH" ]; then
        STORED_TIME=$(head -n1 "$SLEEP_DETECT_PATH" 2>/dev/null || echo 0)
        STORED_UPTIME=$(tail -n1 "$SLEEP_DETECT_PATH" 2>/dev/null || echo 0)
    fi
    
    if [ "$STORED_TIME" -gt 0 ] && [ "$STORED_UPTIME" -gt 0 ]; then
        # Calculate what uptime should be now
        EXPECTED_UPTIME=$((STORED_UPTIME + CURRENT_TIME - STORED_TIME))
        UPTIME_DIFF=$((EXPECTED_UPTIME - CURRENT_UPTIME))
        
        dprint "UPTIME_DIFF: ${UPTIME_DIFF} seconds"
        
        # If uptime is significantly less than expected, system likely slept
        if [[ "$UPTIME_DIFF" -gt 30 && ! -f "$SLEEP_MARKER" ]]; then
            dprint "DETECTED SLEEP/WAKE CYCLE (uptime gap: ${UPTIME_DIFF}s). CREATING SLEEP MARKER TO SYNC WINDOWS TIME."
            echo -e "Detected system sleep/wake cycle. Creating sleep marker to sync Windows time..."
            
            # Create sleep marker which will be monitored by Windows VM to trigger time sync
            linoffice_legacy_data_fallback_write "sleep_marker" --touch
            
            dprint "CREATED SLEEP MARKER"
        fi
    fi
    
    # Store current values
    {
        echo "$CURRENT_TIME"
        echo "$CURRENT_UPTIME"
    } > "$SLEEP_DETECT_PATH"
}

# Name: 'waRunCommand'
# Role: Run the requested LinOffice command.
function waRunCommand() {
    # Declare variables.
    local ICON=""
    local FILE_PATH=""
    local FILE_DIR="" # Store the directory of the opened file
    declare -a FILE_DIRS=() # Array to store multiple directories

    # Run option.
    if [ -z "$1" ]; then
        printf "Possible commands:\n"
        printf "\033[1m./linoffice.sh [excel|word|powerpoint|onenote|outlook]\033[0m -> runs one of the predefined Office applications\n"
        printf "\033[1m./linoffice.sh manual [msaccess.exe|mspub.exe]\033[0m -> run Microsoft Access or Microsoft Publisher, if installed (they are not part of the default Office version installed by LinOffice)\n"
        printf "\033[1m./linoffice.sh manual [explorer.exe|regedit.exe|powershell.exe|cmd.exe]\033[0m -> runs a specific Windows app in the Windows PATH\n"
        printf "\033[1m./linoffice.sh manual \"C:\\\\Program Files\\\\Microsoft Office\\\\root\\\\Office16\\\\SETLANG.EXE\"\033[0m -> like above, but for any application (here: Microsoft Office Language Preferences tool)\n"
        printf "\033[1m./linoffice.sh windows\033[0m -> shows the whole Windows desktop in an RDP session\n"
        printf "\033[1m./linoffice.sh update\033[0m -> runs an update script for Windows in Powershell\n"
        printf "\033[1m./linoffice.sh reset\033[0m -> kills all FreeRDP processes, cleans up Office lock files, and reboots the Windows VM\n"
        printf "\033[1m./linoffice.sh cleanup [--full|--reset]\033[0m -> cleans up Office lock files (such as ~\$file.xlsx) in the home folder and removable media; --full cleans all files regardless of creation date, --reset resets the last cleanup timestamp\n"
        printf "\033[1m./linoffice.sh --startcontainer\033[0m -> will start the Windows container if it is not running and not execute anything else\n"
        printf "\033[1m./linoffice.sh --stopcontainer\033[0m -> shuts down the Windows container completely\n"
        printf "\033[1m./linoffice.sh refresh-oem\033[0m -> copy current OEM scripts into an existing Windows VM (optional; does not reinstall Windows)\n"
        exit 0
    fi

    if [ "$1" = "cleanup" ]; then
        dprint "CLEANUP COMMAND"
        if [ "$2" = "--full" ]; then
            dprint "FULL CLEANUP REQUESTED"
            waCheckMasterCleanup "true"
        elif [ "$2" = "--reset" ]; then
            dprint "RESETTING LAST CLEANUP TIMESTAMP"
            rm -f "${APPDATA_PATH}/last_cleanup" 2>/dev/null
            touch "${APPDATA_PATH}/last_cleanup"
            dprint "CREATED NEW LAST CLEANUP TIMESTAMP: ${APPDATA_PATH}/last_cleanup"
            waCheckMasterCleanup "false"
        else
            dprint "STANDARD CLEANUP REQUESTED"
            waCheckMasterCleanup "false"
        fi
        exit 0

    elif [ "$1" = "reset" ]; then
        dprint "SYSTEM RESET REQUESTED"
        waResetSystem
        exit 0

    elif [ "$1" = "windows" ]; then
        # Update timeout (since there is no 'in-built' 20 second delay for full RDP sessions post-logout).
        AUTOPAUSE_TIME=$((AUTOPAUSE_TIME + 20))

        # Open Windows RDP session.
        dprint "WINDOWS"
        "${LINOFFICE_FREERDP_WRAP[@]}" "${FREERDP_COMMAND[@]}" \
            /u:$RDP_USER \
                /d:"$RDP_DOMAIN" \
            /p:$RDP_PASS \
            /scale-desktop:"$RDP_DESKTOP_SCALE" \
            /scale-device:"$RDP_DESKTOP_DEVICE_SCALE" \
            +dynamic-resolution \
            +auto-reconnect \
            +home-drive \
            "${LINOFFICE_DRIVE_ARGS[@]}" \
            +clipboard \
            -wallpaper \
            $RDP_KBD \
            /wm-class:"Microsoft Windows" \
            /t:"Windows RDP Session [$RDP_IP]" \
            $RDP_FLAGS \
            /v:"$RDP_IP:$RDP_PORT" &>/dev/null &

        # Capture the process ID.
        FREERDP_PID=$!

    elif [ "$1" = "manual" ]; then
        # Open specified application.
        dprint "MANUAL: ${2}"
        "${LINOFFICE_FREERDP_WRAP[@]}" "${FREERDP_COMMAND[@]}" \
            /u:$RDP_USER \
                /d:"$RDP_DOMAIN" \
            /p:$RDP_PASS \
            /scale-desktop:"$RDP_SCALE" \
            /scale-device:"$RDP_DEVICE_SCALE" \
            +auto-reconnect \
            +home-drive \
            "${LINOFFICE_DRIVE_ARGS[@]}" \
            +clipboard \
            -wallpaper \
            $RDP_KBD \
            $RDP_FLAGS \
            /app:program:"$2",hidef:"$HIDEF" \
            /v:"$RDP_IP:$RDP_PORT" &>/dev/null &

        # Capture the process ID.
        FREERDP_PID=$!   

    elif [ "$1" = "update" ]; then
        # Run the script
        dprint "UPDATE"
        "${LINOFFICE_FREERDP_WRAP[@]}" "${FREERDP_COMMAND[@]}" \
            /u:$RDP_USER \
                /d:"$RDP_DOMAIN" \
            /p:$RDP_PASS \
            /scale-desktop:"$RDP_SCALE" \
            /scale-device:"$RDP_DEVICE_SCALE" \
            +auto-reconnect \
            +home-drive \
            "${LINOFFICE_DRIVE_ARGS[@]}" \
            +clipboard \
            -wallpaper \
            $RDP_KBD \
            $RDP_FLAGS \
            /app:program:"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe",cmd:"-ExecutionPolicy Bypass -File C:\\OEM\\UpdateWindows.ps1" \
            /v:"$RDP_IP:$RDP_PORT" &>/dev/null &
    
        # Capture the process ID.
        FREERDP_PID=$!  

    # This function is not meant to be used by the user. It executes a script to update the registry for international settings if the settings have been changed in the LinOffice GUI
    elif [ "$1" = "registry_override" ]; then
        # Run the script
        dprint "UPDATE"
        "${LINOFFICE_FREERDP_WRAP[@]}" "${FREERDP_COMMAND[@]}" \
            /u:$RDP_USER \
                /d:"$RDP_DOMAIN" \
            /p:$RDP_PASS \
            /scale-desktop:"$RDP_SCALE" \
            /scale-device:"$RDP_DEVICE_SCALE" \
            +auto-reconnect \
            +home-drive \
            "${LINOFFICE_DRIVE_ARGS[@]}" \
            +clipboard \
            -wallpaper \
            $RDP_KBD \
            $RDP_FLAGS \
            /app:program:"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe",cmd:"-ExecutionPolicy Bypass -File C:\\OEM\\RegistryOverride.ps1" \
            /v:"$RDP_IP:$RDP_PORT" &>/dev/null &
    
        # Capture the process ID.
        FREERDP_PID=$!  

    # This function is not meant to be used by the user. It executes a script to turn of Internet in the VM (via invalid DNS) if the settings have been changed in the LinOffice GUI
    elif [ "$1" = "internet_off" ]; then
        # Run the script
        dprint "UPDATE"
        "${LINOFFICE_FREERDP_WRAP[@]}" "${FREERDP_COMMAND[@]}" \
            /u:$RDP_USER \
                /d:"$RDP_DOMAIN" \
            /p:$RDP_PASS \
            /scale-desktop:"$RDP_SCALE" \
            /scale-device:"$RDP_DEVICE_SCALE" \
            +auto-reconnect \
            +home-drive \
            "${LINOFFICE_DRIVE_ARGS[@]}" \
            +clipboard \
            -wallpaper \
            $RDP_KBD \
            $RDP_FLAGS \
            /app:program:"C:\Windows\System32\cmd.exe",cmd:"/c C:\\OEM\\dns_off.bat" \
            /v:"$RDP_IP:$RDP_PORT" &>/dev/null &
    
        # Capture the process ID.
        FREERDP_PID=$!  

    # This function is not meant to be used by the user. It executes a script to re-enable automatic DNS if the settings have been changed in the LinOffice GUI
    elif [ "$1" = "internet_on" ]; then
        # Run the script
        dprint "UPDATE"
        "${LINOFFICE_FREERDP_WRAP[@]}" "${FREERDP_COMMAND[@]}" \
            /u:$RDP_USER \
                /d:"$RDP_DOMAIN" \
            /p:$RDP_PASS \
            /scale-desktop:"$RDP_SCALE" \
            /scale-device:"$RDP_DEVICE_SCALE" \
            +auto-reconnect \
            +home-drive \
            "${LINOFFICE_DRIVE_ARGS[@]}" \
            +clipboard \
            -wallpaper \
            $RDP_KBD \
            $RDP_FLAGS \
            /app:program:"C:\Windows\System32\cmd.exe",cmd:"/c C:\\OEM\\dns_on.bat" \
            /v:"$RDP_IP:$RDP_PORT" &>/dev/null &
    
        # Capture the process ID.
        FREERDP_PID=$!  

    else
        # Script summoned from right-click menu or application icon (plus/minus a file path).
        if [ -e "${LINOFFICE_PREFIX}/apps/${1}/info.txt" ]; then
            source "${LINOFFICE_PREFIX}/apps/${1}/info.txt"
            ICON="${LINOFFICE_PREFIX}/apps/${1}/icon.svg"
        elif [ -e "${APPDATA_PATH}/apps/${1}/info.txt" ]; then
            source "${APPDATA_PATH}/apps/${1}/info.txt"
            ICON="${APPDATA_PATH}/apps/${1}/icon.svg"
        else
            waThrowExit "$EC_UNSUPPORTED_APP"
        fi

        # Check if the application is Excel, Word, or PowerPoint
        case "$1" in
            "excel"|"word"|"powerpoint")
                IS_OFFICE_WXP_APP=true
                waRegisterInstance "$@"
                ;;
        esac

        # Check if a file path was specified, and pass this to the application.
        if [ -z "$2" ]; then
            # No file path specified.
            dprint "LAUNCHING OFFICE APP: $FULL_NAME"
            "${LINOFFICE_FREERDP_WRAP[@]}" "${FREERDP_COMMAND[@]}" \
                /u:$RDP_USER \
                /d:"$RDP_DOMAIN" \
                /p:$RDP_PASS \
                /scale-desktop:"$RDP_SCALE" \
                /scale-device:"$RDP_DEVICE_SCALE" \
                +auto-reconnect \
                +home-drive \
                "${LINOFFICE_DRIVE_ARGS[@]}" \
                +clipboard \
                -wallpaper \
                $RDP_KBD \
                $RDP_FLAGS \
                /wm-class:"$FULL_NAME" \
                /app:program:"$EXE",hidef:"$HIDEF",icon:"$ICON",name:"$FULL_NAME" \
                /v:"$RDP_IP:$RDP_PORT" &>/dev/null &

            # Capture the process ID.
            FREERDP_PID=$!
        else
            # Get the directory of the file
            FILE_DIR=$(dirname "$2")
            dprint "FILE_DIR: ${FILE_DIR}"    
            FILE_DIRS+=("$FILE_DIR") # Add directory to array

            # Resolve relative file paths to absolute before Windows path conversion.
            # Relative paths fall through the sed substitution unconverted.
            # See winapps-org/winapps#968.
            [ "${2#/}" = "${2}" ] && set -- "${1}" "$(pwd)/${2}"

            # Convert path from UNIX to Windows style.
            FILE_PATH="$(echo "$2" | sed \
                -e 's|^'"${HOME}"'|\\\\tsclient\\home|' \
                -e 's|^'"${REMOVABLE_MEDIA}"'|\\\\tsclient\\media|' \
                -e 's|/|\\|g')"
            dprint "UNIX_FILE_PATH: ${2}"
            dprint "WINDOWS_FILE_PATH: ${FILE_PATH}"

            dprint "LAUNCHING OFFICE APP WITH FILE: $FULL_NAME"
            "${LINOFFICE_FREERDP_WRAP[@]}" "${FREERDP_COMMAND[@]}" \
                /u:$RDP_USER \
                /d:"$RDP_DOMAIN" \
                /p:$RDP_PASS \
                /scale-desktop:"$RDP_SCALE" \
                /scale-device:"$RDP_DEVICE_SCALE" \
                +auto-reconnect \
                +home-drive \
                "${LINOFFICE_DRIVE_ARGS[@]}" \
                +clipboard \
                /drive:media,"$REMOVABLE_MEDIA" \
                -wallpaper \
                $RDP_KBD \
                $RDP_FLAGS \
                /wm-class:"$FULL_NAME" \
                /app:program:"$EXE",hidef:"$HIDEF",icon:"$ICON",name:"$FULL_NAME",cmd:\""$FILE_PATH"\" \
                /v:"$RDP_IP:$RDP_PORT" &>/dev/null &

            # Capture the process ID.
            FREERDP_PID=$!
        fi
    fi

    # Handle process cleanup (unified for all commands)
    if [ "$FREERDP_PID" -ne -1 ]; then
        # Create a file with the process ID and update instance file
        touch "${APPDATA_PATH}/FreeRDP_Process_${FREERDP_PID}.cproc"
        sed -i "s/^FREERDP_PID=.*/FREERDP_PID=$FREERDP_PID/" "$INSTANCE_FILE" 2>/dev/null

        # Wait for the process to start
        local start_timeout=30
        local start_elapsed=0
        local start_interval=1

        dprint "WAITING FOR FREERDP PROCESS TO START..."
        while [ $start_elapsed -lt $start_timeout ]; do
            if kill -0 "$FREERDP_PID" 2>/dev/null; then
                dprint "FREERDP PROCESS STARTED SUCCESSFULLY"
                break
            fi
            sleep $start_interval
            start_elapsed=$((start_elapsed + start_interval))
        done

        if [ $start_elapsed -ge $start_timeout ]; then
            dprint "FREERDP PROCESS FAILED TO START"
            echo -e "Failed to start application. Please try again."
            rm -f "${APPDATA_PATH}/FreeRDP_Process_${FREERDP_PID}.cproc" &>/dev/null
            exit 1
        fi

        # Keep .cproc until FreeRDP exits. Removing it here makes waCheckIdle
        # pause a window that is still open, or never run after the app closes (#154).
        # Do not kill this PID: inside Flatpak it is xfreerdp itself (#152).
        # Outside Flatpak it is `podman unshare`, which exits with xfreerdp.
        wait "$FREERDP_PID"

        rm -f "${APPDATA_PATH}/FreeRDP_Process_${FREERDP_PID}.cproc" &>/dev/null
    fi
}

# Name: 'waCheckIdle'
# Role: Suspend Windows if idle.
function waCheckIdle() {
    # Declare variables
    local TIME_INTERVAL=10
    local TIME_ELAPSED=0
    local SUSPEND_WINDOWS=0

    # Check if there are no LinOffice-related FreeRDP processes running.
    if ! ls "$APPDATA_PATH"/FreeRDP_Process_*.cproc &>/dev/null; then
        SUSPEND_WINDOWS=1
        while (( TIME_ELAPSED < AUTOPAUSE_TIME )); do
            if ls "$APPDATA_PATH"/FreeRDP_Process_*.cproc &>/dev/null; then
                SUSPEND_WINDOWS=0
                break
            fi
            sleep $TIME_INTERVAL
            TIME_ELAPSED=$((TIME_ELAPSED + TIME_INTERVAL))
        done
    fi

    # Hibernate/Pause Windows.
    if [ "$SUSPEND_WINDOWS" -eq 1 ]; then
        dprint "IDLE FOR ${AUTOPAUSE_TIME} SECONDS. SUSPENDING WINDOWS."
        echo -e "Pausing Windows due to inactivity."
        linoffice_compose pause &>/dev/null
    fi
}

# Name: 'use_venv'
# Role: Activate virtual environment if available
use_venv() {
  local venv_dir="$LINOFFICE_VENV_DIR"
  local legacy_venv="$LINOFFICE_LEGACY_VENV_DIR"
  if [[ ! -f "$venv_dir/bin/activate" && -f "$legacy_venv/bin/activate" ]]; then
    venv_dir="$legacy_venv"
  fi
  local activate_script="$venv_dir/bin/activate"
  
  if [[ -f "$activate_script" ]]; then
    echo "Using virtual environment at $venv_dir"
    source "$activate_script"
    VENV_PATH="$venv_dir"
    USE_VENV=1

    # Only use venv podman-compose if system version is not available
    if [[ ! -x "/usr/bin/podman-compose" ]] && ! command -v podman-compose &>/dev/null; then
        PYTHON_PATH="$venv_dir/bin/python3"
        USER_SITE_PATH=$($PYTHON_PATH -m site | grep USER_SITE | awk -F"'" '{print $2}')
        PODMAN_BIN=$USER_SITE_PATH/podman_compose.py

        if [[ -f "$PODMAN_BIN" ]]; then
            echo "using podman-compose from venv (system version not available)"
            COMPOSE_COMMAND="$PYTHON_PATH $PODMAN_BIN"
        fi
    else
        echo "system podman-compose available (will be used instead of venv version)"
    fi
    return 0
  else
    echo "Virtual environment not found at $LINOFFICE_VENV_DIR or $legacy_venv"
    return 1
  fi
}

# Name: 'linoffice_refresh_oem'
# Role: Copy the working OEM scripts into an existing VM. Never creates or recreates the VM.
linoffice_refresh_oem() {
    local stage="$LINOFFICE_DATA_DIR/oem-refresh"
    local legacy_stage="$LEGACY_DATA_DIR/oem-refresh"
    local f log rc state

    mkdir -p "$stage" || return 1
    for f in "$LINOFFICE_OEM_DIR"/*.ps1 "$LINOFFICE_OEM_DIR"/*.bat; do
        [[ -f "$f" ]] || continue
        cp -f "$f" "$stage/" || return 1
    done
    cat > "$stage/ApplyOemRefresh.ps1" <<'EOF'
$ErrorActionPreference = "Stop"
$sources = @(
    "\\tsclient\linoffice\oem-refresh",
    "\\tsclient\home\.local\share\linoffice\oem-refresh"
)
$src = $null
foreach ($candidate in $sources) {
    if (Test-Path $candidate) { $src = $candidate; break }
}
if (-not $src) { Write-Output "oem-refresh folder not found"; exit 1 }
New-Item -ItemType Directory -Force -Path "C:\OEM" | Out-Null
Get-ChildItem -Path $src -File | Where-Object { $_.Name -ne "ApplyOemRefresh.ps1" } | ForEach-Object {
    Copy-Item -Path $_.FullName -Destination (Join-Path "C:\OEM" $_.Name) -Force
}
$timeSync = Join-Path $src "TimeSync.ps1"
if (Test-Path $timeSync) {
    Copy-Item -Path $timeSync -Destination (Join-Path $env:windir "TimeSync.ps1") -Force
}
# Same value as in registry\linoffice.reg. Takes effect after Windows restarts.
Set-ItemProperty -Path "HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services" -Name "fDisableAutoReconnect" -Type DWord -Value 1
Write-Output "oem refresh done"
exit 0
EOF
    if [[ "$(realpath -m "$stage")" != "$(realpath -m "$legacy_stage")" ]]; then
        mkdir -p "$legacy_stage"
        cp -a "$stage"/. "$legacy_stage/"
    fi

    if ! podman container exists "$CONTAINER_NAME" 2>/dev/null; then
        echo "LinOffice container is not installed. refresh-oem does not create a Windows VM."
        return 1
    fi
    state="$(podman inspect --format='{{.State.Status}}' "$CONTAINER_NAME" 2>/dev/null || true)"
    case "$state" in
        running) ;;
        paused)
            echo "Unpausing LinOffice..."
            linoffice_compose unpause || return 1
            ;;
        exited|created)
            echo "Starting LinOffice..."
            linoffice_compose start || return 1
            ;;
        *)
            echo "LinOffice container is '$state'. refresh-oem will not recreate it."
            return 1
            ;;
    esac

    if [[ -z "${FREERDP_COMMAND[*]:-}" ]]; then
        echo "FreeRDP is not available, so the guest copy was not started."
        echo "OEM scripts were staged at $stage"
        return 1
    fi

    echo "Copying OEM scripts into the Windows VM (C:\\OEM and %windir%\\TimeSync.ps1)."
    echo "This does not reinstall Windows."
    log="$LINOFFICE_DATA_DIR/oem-refresh.log"
    "${LINOFFICE_FREERDP_WRAP[@]}" "${FREERDP_COMMAND[@]}" \
        /u:"$RDP_USER" \
        /d:"$RDP_DOMAIN" \
        /p:"$RDP_PASS" \
        /cert:ignore \
        +home-drive \
        "/drive:linoffice,${LINOFFICE_DATA_DIR}" \
        $RDP_FLAGS \
        /app:program:"C:\Windows\System32\cmd.exe",cmd:"/c if exist \\\\tsclient\\linoffice\\oem-refresh\\ApplyOemRefresh.ps1 (C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe -ExecutionPolicy Bypass -File \\\\tsclient\\linoffice\\oem-refresh\\ApplyOemRefresh.ps1) else C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe -ExecutionPolicy Bypass -File \\\\tsclient\\home\\.local\\share\\linoffice\\oem-refresh\\ApplyOemRefresh.ps1" \
        /v:"$RDP_IP:$RDP_PORT" >"$log" 2>&1
    rc=$?
    if [[ "$rc" -eq 0 ]]; then
        echo "OEM scripts refreshed. Log: $log"
    else
        echo "OEM refresh failed (exit $rc). See $log"
        echo "The Windows VM was not recreated."
    fi
    return "$rc"
}

### MAIN LOGIC ###

# Handle --stopcontainer command first and exit
if [[ "$1" == "--stopcontainer" ]]; then
    dprint "SHUTTING DOWN CONTAINER"
    echo "Attempting graceful shutdown of LinOffice container..."

    # Check the current status of the container
    CONTAINER_STATUS=$(podman inspect --format='{{.State.Status}}' "$CONTAINER_NAME" 2>/dev/null)

    # If the container is paused, it must be un-paused first to shut down cleanly
    if [[ "$CONTAINER_STATUS" == "paused" ]]; then
        echo "Container is paused, unpausing to allow clean shutdown..."
        linoffice_compose unpause &>/dev/null
        sleep 2 # Give it a moment to wake up before stopping
    fi

    # Now, if the container is running (or was just un-paused), stop it
    if [[ "$CONTAINER_STATUS" == "running" || "$CONTAINER_STATUS" == "paused" ]]; then
        echo "Sending stop command... (this may take up to 2 minutes)"
        podman stop "$CONTAINER_NAME" &>/dev/null
    else
        echo "Container is not running."
    fi

    # Do not remove the container; keep it for faster next start

    echo "LinOffice has been shut down."
    exit 0
fi

dprint "START"
dprint "SCRIPT_DIR: ${SCRIPT_DIR_PATH}"
dprint "SCRIPT_ARGS: ${*}"
dprint "HOME_DIR: ${HOME}"
mkdir -p "$APPDATA_PATH"
SCRIPT_START_TIME=$(date +%s)
waLastRun
waLoadConfig
waGetFreeRDPCommand

# Ensure COMPOSE_COMMAND is set to a working value.
# Inside Flatpak, podman-compose is bundled. Elsewhere, prefer a system install.
if [[ -n "${FLATPAK_ID:-}" ]]; then
    if command -v podman-compose &>/dev/null; then
        COMPOSE_COMMAND="podman-compose"
    elif python3 -c "import podman_compose" >/dev/null 2>&1; then
        COMPOSE_COMMAND="python3 -m podman_compose"
    else
        echo "ERROR: This Flatpak is missing podman-compose. Reinstall LinOffice."
        exit 1
    fi
else
    echo "Checking for virtual environment..."
    use_venv || echo "Using system Python"
    if [[ -x "/usr/bin/podman-compose" ]]; then
        COMPOSE_COMMAND="/usr/bin/podman-compose"
        echo "Using system podman-compose from /usr/bin/"
    elif command -v podman-compose &>/dev/null; then
        COMPOSE_COMMAND="podman-compose"
        echo "Using podman-compose from PATH"
    else
        echo "ERROR: No working podman-compose found"
        exit 1
    fi
fi

# refresh-oem must not go through waCheckContainerRunning: that function creates
# a missing container. This command only updates scripts in a VM that already exists.
if [[ "${1:-}" == "refresh-oem" ]]; then
    linoffice_refresh_oem
    exit $?
fi

waPrepareSplashInfo "$@"
waCheckContainerRunning

# Check if --startcontainer flag is present
START_CONTAINER=false
for arg in "$@"; do
    if [[ "$arg" == "--startcontainer" ]]; then
        START_CONTAINER=true
        break
    fi
done

# Ensure splash is gone before FreeRDP (or idle wait) takes over
waSplashClose

# Skip waTimeSync and waRunCommand if --startcontainer is used
if [[ "$START_CONTAINER" != "true" ]]; then
    waTimeSync
    waRunCommand "$@"
fi

if [[ "$AUTOPAUSE" == "on" ]]; then
    waCheckIdle
fi

dprint "END"
