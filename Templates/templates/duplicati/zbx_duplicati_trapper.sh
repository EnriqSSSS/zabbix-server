#!/usr/bin/env bash
set -euo pipefail

# Requisitos:
# - zabbix_agent2
# - zabbix_sender
# - openssl
# - jq

##### CONFIGURAÇÕES #####

ZABBIX_SERVER="$1"
ZABBIX_HOST="$2"

JOB_ID="${DUPLICATI__backup_name:-${3:-unnamed}}"
EVENT_NAME="${DUPLICATI__EVENTNAME:-${4:-no_event_name}}"
RESULT_FILE=""

PSK_IDENTITY="${6:-$ZABBIX_HOST-psk}"
PSK_FILE="${7:-/etc/zabbix/zabbix_agent2.psk}"
CONFIG_FILE="${8:-/etc/zabbix/zabbix_agent2.conf}"
DISCOVERY_DATA="${9:-/tmp/duplicati-data}"

ZABBIX_TRAPPER="${10:-/usr/bin/zabbix_sender}"
OPENSSL="${11:-/usr/bin/openssl}"
JQ="${12:-/usr/bin/jq}"



##### CONFIGURAÇÕES #####

##### FUNÇÕES #####
duplicati_log() {
    local message="$1"
    local level="${2:-INFO}" # INFO WARN ERROR
    level="$(echo "$level" | tr a-z A-Z)"
    echo "LOG:$level $message"
    echo "LOG:$level $message" >> "/home/enrique/debug.log"
}

command_exist() {
    command="$1"
    set +e
    if command -v "$command" >/dev/null 2>&1; then
        echo "true"
    else
        echo "false"
    fi
    set -e
}

check_psk_config() {
    if ! [[ -f "$CONFIG_FILE" ]]; then
        duplicati_log "Config file $CONFIG_FILE not found" "ERROR"
        exit 1
    fi

    TLSConnect="$(grep -E "^[[:space:]]*TLSConnect[[:space:]]*=" "$CONFIG_FILE")"
    TLSAccept="$(grep -E "^[[:space:]]*TLSAccept[[:space:]]*=" "$CONFIG_FILE")"
    TLSPSKFile="$(grep -E "^[[:space:]]*TLSPSKFile[[:space:]]*=" "$CONFIG_FILE")"
    TLSPSKIdentity="$(grep -E "^[[:space:]]*TLSPSKIdentity[[:space:]]*=" "$CONFIG_FILE")"

    TLSConnect="$(echo "$TLSConnect" | awk -F= '{ print $2 }' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/[[:space:]]*#.*$//')"
    TLSAccept="$(echo "$TLSAccept" | awk -F= '{ print $2 }' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/[[:space:]]*#.*$//')"
    TLSPSKFile="$(echo "$TLSPSKFile" | awk -F= '{ print $2 }' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/[[:space:]]*#.*$//')"
    TLSPSKIdentity="$(echo "$TLSPSKIdentity" | awk -F= '{ print $2 }' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/[[:space:]]*#.*$//')"

    if [[ "$TLSConnect" != "psk" ]] || [[ "$TLSAccept" != "psk" ]] \
    || [[ "$TLSPSKFile" != "$PSK_FILE" ]] || [[ "$TLSPSKIdentity" != "$PSK_IDENTITY" ]]; then
        echo "false"
        return
    fi
    echo "true"
}

check_dependencies() {
    if [[ $(command_exist "$ZABBIX_TRAPPER") = "false" ]]; then
        duplicati_log "Zabbix trapper not installed in: $ZABBIX_TRAPPER" "ERROR"
        exit 1
    fi

    if [[ $(command_exist "$JQ") = "false" ]]; then
        duplicati_log "jq not installed in: $JQ" "ERROR"
        exit 1
    fi

    if [[ $(command_exist "$OPENSSL") = "false" ]]; then
        duplicati_log "OpenSSL not installed in: \""$OPENSSL"\"" "ERROR"
        exit 1
    fi

    if [[ "$(check_psk_config)" = "false" ]]; then
        send_report_insecure "psk.agent.status" "false"
        send_report_insecure "psk.agent.status" "false"
        duplicati_log "PSK not properly configurated on $CONFIG_FILE" "ERROR"
        exit 1
    fi
}

generate_psk() {
    if ! [[ -f "$PSK_FILE" ]]; then
        duplicati_log "PSK don't exist"
        duplicati_log "Generating PSK..."
        "$OPENSSL" rand -hex 64 > "$PSK_FILE"
        chmod 600 "$PSK_FILE"
        duplicati_log "PSK Generated!"
    fi
    duplicati_log "PSK already created"
}

to_unixtime() {
    local input="$1"
    # Handle durations (HH:MM:SS[.fraction])
    if [[ "$input" =~ ^[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?$ ]]; then
        IFS=: read -r h m s <<< "${input%.*}"
        echo "$(( 10#$h * 3600 + 10#$m * 60 + 10#$s ))"
        return 0
    fi

    # Handle datetimes (ISO 8601 variants)
    if [[ "$input" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2} ]]; then
        local normalized=$(sed -E 's/\.[0-9]+([Z+-])/\1/; s/ /T/' <<< "$input")

        if [[ ! "$normalized" =~ [Z+-] ]]; then
            normalized+="Z"
        fi

        if unixtime=$(date -d "$normalized" +%s 2>/dev/null); then
            echo "$unixtime"
            return 0
        fi
    fi

    echo "Unrecognized format: $input" >&2
    return 1
}

parse_result() {
    local log_file="$RESULT_FILE"
    local tmp_file=$(mktemp)

    # Main backup process
    grep -oP '\{.*\}' "$log_file" | "$JQ" -r '.Data | to_entries | map(select(.key | test("Results$") | not)) | map("backup_result[\(.key)]=\(.value | tostring)") | .[]' > "$tmp_file"
    grep -oP '\{.*\}' "$log_file" | "$JQ" -r '.Data.BackendStatistics | if . != null then to_entries | map("backup_result[Backend\(.key)]=\(.value | tostring)") | .[] else empty end' >> "$tmp_file"

    # Save data to arrays
    while IFS='=' read -r line; do
        if [[ $line =~ ^([a-z_]+_result)\[(.+)\]=(.*)$ ]]; then
            declare -gA "${BASH_REMATCH[1]}" 2>/dev/null
            local array_name="${BASH_REMATCH[1]}"
            local key="${BASH_REMATCH[2]}"
            local value="${BASH_REMATCH[3]}"
            eval "$array_name[\$key]=\$value"
        fi
    done < "$tmp_file"

    rm -f "$tmp_file"
}

send_report() {
    local key="duplicati.$1"
    local value="$2"
    duplicati_log "Reporting $key to Zabbix Server..."
    "$ZABBIX_TRAPPER" -vv -z "$ZABBIX_SERVER" -s "$ZABBIX_HOST" -k "$key" -o "$value" \
    --tls-connect="psk" --tls-psk-identity="${3:-$PSK_IDENTITY}" --tls-psk-file="${4:-$PSK_FILE}"
}

send_job_report() {
    local key="job.$1["$JOB_ID"]"
    local value="${2:-0}"  # Default to 0 if empty/null
    
    send_report "$key" "$value"
}

send_report_insecure() {
    local key="duplicati.$1"
    local value="$2"
    "$ZABBIX_TRAPPER" -vv -z "$ZABBIX_SERVER" -s "$ZABBIX_HOST" -k "$key" -o "$value"
}
##### FUNÇÕES #####

##### REPORTS #####
report_discovery() {
    touch $DISCOVERY_DATA

    if [[ ! -f "$DISCOVERY_DATA" ]] || ! cat "$DISCOVERY_DATA" | "$JQ" -e . > /dev/null 2>&1; then
        echo '{"data":[]}' > "$DISCOVERY_DATA"
    fi

    if [[ $(cat "$DISCOVERY_DATA" | "$JQ" -e --arg job_id "$JOB_ID" '.data[] | select(.["{#JOB_ID}"] == $job_id)' >/dev/null 2>&1 && echo "true" || echo "false") == "false" ]]; then
        cat "$DISCOVERY_DATA" | "$JQ" --arg job_id "$JOB_ID" '.data += [{"{#JOB_ID}": $job_id}]' > "$DISCOVERY_DATA.tmp"
        mv "$DISCOVERY_DATA.tmp" "$DISCOVERY_DATA"
    fi

    DISCOVERY_JSON="$(cat $DISCOVERY_DATA)"
    send_report "backup.discovery" "$DISCOVERY_JSON"
}

report_psk() {
    duplicati_log "Testing PSK..."

    set +e
    OUTPUT="$(send_report "psk.trapper.status" "true")" # psk working
    RESULT="$?"
    printf '%s' "$(printf '%s' "$OUTPUT" | sed -r 's/\x1B\[[0-9;]*[mK]//g' | tr -d '\r')" \
    | grep -Eqi 'handshake failure|TLS read fatal alert|cannot establish TLS|unable to connect to'
    HANDSHAKE=$?
    set -e

    if [[ "$RESULT" -ne 0 ]] && [ "$HANDSHAKE" -eq 1 ]; then
        send_report_insecure "psk.trapper.status" "false"
        exit 1
    fi
    send_report "psk.trapper.status" "true"
    send_report "psk.agent.status" "true"
    duplicati_log "PSK Ok!"
}

report_backup() {
    # count
    send_job_report "backup.files.added" "${backup_result[AddedFiles]}"
    send_job_report "backup.files.deleted" "${backup_result[DeletedFiles]}"
    send_job_report "backup.files.examined" "${backup_result[ExaminedFiles]}"
    send_job_report "backup.files.modified" "${backup_result[ModifiedFiles]}"
    send_job_report "backup.files.opened" "${backup_result[OpenedFiles]}"

    send_job_report "backup.files.not_processed" "${backup_result[NotProcessedFiles]}"
    send_job_report "backup.files.too_large" "${backup_result[TooLargeFiles]}"
    send_job_report "backup.files.with_error" "${backup_result[FilesWithError]}"

    send_job_report "backup.folders.added" "${backup_result[AddedFolders]}"
    send_job_report "backup.folders.deleted" "${backup_result[DeletedFolders]}"
    send_job_report "backup.folders.modified" "${backup_result[ModifiedFolders]}"

    send_job_report "backup.symlinks.added" "${backup_result[AddedSymlinks]}"
    send_job_report "backup.symlinks.deleted" "${backup_result[DeletedSymlinks]}"
    send_job_report "backup.symlinks.modified" "${backup_result[ModifiedSymlinks]}"

    send_job_report "backup.messages" "${backup_result[MessagesActualLength]}"
    send_job_report "backup.warnings" "${backup_result[WarningsActualLength]}"
    send_job_report "backup.errors" "${backup_result[ErrorsActualLength]}"

    send_job_report "backup.backend.files.deleted" "${backup_result[BackendFilesDeleted]}"
    send_job_report "backup.backend.files.downloaded" "${backup_result[BackendFilesDownloaded]}"
    send_job_report "backup.backend.files.uploaded" "${backup_result[BackendFilesUploaded]}"
    send_job_report "backup.backend.files.known" "${backup_result[BackendKnownFileCount]}"
    send_job_report "backup.backend.files.unknown" "${backup_result[BackendUnknownFileCount]}"

    send_job_report "backup.backend.folders.created" "${backup_result[BackendFoldersCreated]}"

    send_job_report "backup.backend.backup_count" "${backup_result[BackendBackupListCount]}"
    send_job_report "backup.backend.calls" "${backup_result[BackendRemoteCalls]}"
    send_job_report "backup.backend.retry" "${backup_result[BackendRetryAttempts]}"

    send_job_report "backup.backend.messages" "${backup_result[BackendMessagesActualLength]}"
    send_job_report "backup.backend.warnings" "${backup_result[BackendWarningsActualLength]}"
    send_job_report "backup.backend.errors" "${backup_result[BackendErrorsActualLength]}"


    # bytes
    send_job_report "backup.files.added_size" "${backup_result[SizeOfAddedFiles]}"
    send_job_report "backup.files.examined_size" "${backup_result[SizeOfExaminedFiles]}"
    send_job_report "backup.files.modified_size" "${backup_result[SizeOfModifiedFiles]}"
    send_job_report "backup.files.opened_size" "${backup_result[SizeOfOpenedFiles]}"

    send_job_report "backup.backend.files.known_size" "${backup_result[BackendKnownFileSize]}"
    send_job_report "backup.backend.files.unknown_size" "${backup_result[BackendUnknownFileSize]}"

    send_job_report "backup.backend.bytes.downloaded" "${backup_result[BackendBytesDownloaded]}"
    send_job_report "backup.backend.bytes.uploaded" "${backup_result[BackendBytesUploaded]}"

    send_job_report "backup.backend.quota.assigned" "${backup_result[BackendAssignedQuotaSpace]}"
    send_job_report "backup.backend.quota.free" "${backup_result[BackendFreeQuotaSpace]}"
    send_job_report "backup.backend.quota.total" "${backup_result[BackendTotalQuotaSpace]}"


    # text
    send_job_report "backup.raw" "$(cat $RESULT_FILE)"

    send_job_report "backup.interrupted" "${backup_result[Interrupted]}"
    send_job_report "backup.result" "${backup_result[ParsedResult]}"

    send_job_report "backup.backend.interrupted" "${backup_result[BackendInterrupted]}"
    send_job_report "backup.backend.result" "${backup_result[BackendParsedResult]}"

    send_job_report "backup.backend.quota.error" "${backup_result[BackendReportedQuotaError]}"
    send_job_report "backup.backend.quota.warning" "${backup_result[BackendReportedQuotaWarning]}"


    # time / date
    send_job_report "backup.time.begin" "$(to_unixtime ""${backup_result[BeginTime]}"")"
    send_job_report "backup.time.end" "$(to_unixtime ""${backup_result[EndTime]}"")"
    send_job_report "backup.time.duration" "$(to_unixtime ""${backup_result[Duration]}"")"

    send_job_report "backup.backend.time.begin" "$(to_unixtime ""${backup_result[BackendBeginTime]}"")"
    send_job_report "backup.backend.time.end" "$(to_unixtime ""${backup_result[BackendEndTime]}"")"
    send_job_report "backup.backend.time.duration" "$(to_unixtime ""${backup_result[BackendDuration]}"")"
    send_job_report "backup.backend.time.last_backup" "$(to_unixtime ""${backup_result[BackendLastBackupDate]}"")"
}
##### REPORTS #####

declare -gA backup_result=()

check_dependencies
generate_psk
report_psk

report_discovery

if [[ "$EVENT_NAME" == "BEFORE" ]]; then
    duplicati_log "Script before end OK!"
    exit 0
fi

if [[ "$EVENT_NAME" == "AFTER" ]]; then
    RESULT_FILE="${DUPLICATI__RESULTFILE:-$5}"
    parse_result
    report_backup
    duplicati_log "Script after end OK!"
    exit 0
fi

duplicati_log "Unknown Operation: $EVENT_NAME." "ERROR"
exit 1
