#!/bin/bash
#
# borgbackupper.sh
# Copyright 2026 by Marko Punnar <marko[AT]aretaja.org>
# Version: 1.0
#
# Script to make incremental file, MariaDB, Postgres and LDAP (slapd) backups
# of your data to remote target. Requires borg 1.x on both ends and ssh key
# login without password to remote end. The Borg repository must be configured
# beforehand. The script must be executed as root.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#
# Changelog:
# 1.0 Initial release

# Show help if requested
if [ "${1:-}" = '-h' ] || [ "${1:-}" = '--help' ]
then
    echo "Make incremental backup using borg 1.x and maintain archive retention"
    echo "Optionally backup MariaDB, Postgres, OpenLDAP databases"
    echo "Reads config from /opt/borgbackupper/borgbackupper.conf."
    echo "Script must be executed by root."
    echo "Usage:"
    echo "       borgbackupper.sh"
    exit
fi

### Functions ###############################################################
# Output formatter. Takes severity (ERROR, WARNING, INFO) as first
# and output message as second arg.
write_log()
{
    printf '%s [%s] %s\n' "$(date -Is)" "$1" "$2"
}

do_backup()
{
    local attempt ret cmd_log
    printf -v cmd_log '%q ' "$@"
    write_log INFO "Command: ${cmd_log% }"
    for ((attempt = 1; attempt <= 10; attempt++))
    do
        if "$@" </dev/null 2>&1; then return 0; else ret=$?; fi
        if (( ret == 1 || (ret >= 100 && ret <= 127) ))
        then
            write_log WARNING "Borg completed with warnings (exit $ret)"
            return "$ret"
        fi
        if (( attempt == 10 || ret >= 128 )); then break; fi
        write_log WARNING "Borg exited $ret. Retrying in 60 seconds."
        sleep 60
    done
    write_log ERROR "Borg exited $ret. Giving up."
    return "$ret"
}

write_status()
{
    if ! printf '%s\n' "$1" >> "$status_f"
    then
        write_log ERROR "Could not write backup status to $status_f"
        run_errors=1
    fi
}

restore_galera()
{
    if ! mariadb --skip-column-names --silent --raw -e 'SET GLOBAL wsrep_desync = OFF'
    then
        write_log ERROR "Could not restore Galera wsrep_desync to OFF"
        return 1
    fi
    galera_restore=0
}

# Called by the EXIT trap.
# shellcheck disable=SC2329
finish()
{
    local ret=$?
    if (( galera_restore )); then restore_galera || run_errors=1; fi
    write_status "time_end=$(date +%s)"
    if (( ret == 0 )); then ret=$run_errors; fi
    exit "$ret"
}

# Convert each hex-encoded database name to a string without word splitting.
decode_db_list()
{
    sed 's/../\\x&/g'
}

# These characters cannot safely appear in the archive location used here.
valid_archive_db()
{
    if [[ $1 == *::* || $1 == *[/{}]* || $1 == *$'\n'* || $1 == *$'\r'* ]]
    then
        write_log ERROR "Unsupported database name for a Borg archive: $(printf '%q' "$1")"
        return 1
    fi
}
#############################################################################
errors=0
run_errors=0
galera_restore=0
# Make sure we are root
if [ "$EUID" -ne 0 ]
then
   write_log ERROR "borgbackupper.sh must be executed as root; Interrupting.."
   exit 1
fi

ahome="/opt/borgbackupper" # Application path
lock_f="${ahome}/lock" # Lockfile
status_f="${ahome}/last_data" # Status data file

# Check for running backup (the kernel releases the lock on exit)
if ! exec {lock_fd}>>"$lock_f" || ! flock -n "$lock_fd"
then
    write_log ERROR "Could not acquire the backup lock: $lock_f"
    exit 1
fi

src=()
exc=()
# Load config
if [ -r "${ahome}/borgbackupper.conf" ]
then
    # shellcheck source=borgbackupper.conf_example
    . "${ahome}/borgbackupper.conf" || exit 1
else
    write_log ERROR "Config file missing; Interrupting.."
    exit 1
fi

# Select Borg flags for simulation or a real run.
simulate=${simulate:-0}
case $simulate in
    0) borgcommon=(--stats) ;;
    1) borgcommon=(--dry-run --list) ;;
    *) write_log ERROR "simulate must be 0 or 1"; exit 1 ;;
esac

# Store repo in env variable
if [ -z "${repo:-}" ]
then
     write_log ERROR "Borg repo URL missing; Interrupting.."
     exit 1
else
    export BORG_REPO="$repo"
fi

# Store repo encryption password in env variable
if [ -z "${encpass:-}" ]
then
     write_log ERROR "Borg repo encryption password missing; Interrupting.."
     exit 1
else
    export BORG_PASSPHRASE="$encpass"
fi

# Store SSH key location in env variable
if [ -z "${sshkey:-}" ]
then
     write_log ERROR "Borg SSH key location missing; Interrupting.."
     exit 1
else
    sshkey_quoted=${sshkey//\'/\'\\\'\'}
    export BORG_RSH="ssh -o BatchMode=yes -i '$sshkey_quoted'"
fi

# Change working dir
cd "$ahome" || { echo "[ERROR] cd to $ahome failed"; exit 1; }
if [ "$PWD" != "$ahome" ]
then
    write_log ERROR "Wrong working dir - ${PWD}. Must be - ${ahome}; Interrupting.."
    exit 1
fi

# Save the previous status file and start a new one for a real backup.
if [[ $simulate == 1 ]]
then
    write_log INFO "Simulation mode"
    status_f=/dev/null
elif [ -r "$status_f" ]
then
    cp -- "$status_f" "${status_f}.prev" || exit 1
else
    write_log WARNING "No previous backup info file"
fi

printf 'time_start=%s\n' "$(date +%s)" > "$status_f" || exit 1
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# Connection check
# shellcheck disable=SC2029

if result=$(borg list --short 2>&1 >/dev/null)
then
    write_status "server_connection=ok"
else
    if [ -z "$result" ]
    then
        write_log ERROR "Borg repo is not reachable or missing; Interrupting.."
    else
        write_log ERROR "Target server returned \"${result}\"; Interrupting.."
    fi
    write_status "server_connection=errors"
    exit 1
fi

createcommon=(create "${borgcommon[@]}" --compression 'auto,zstd,7')
archive_time='{now:%Y-%m-%dT%H:%M:%S}'
archive_time_glob='????-??-??T??:??:??'
prune=()
### Incremental file backups ###
if [ ${#src[@]} -gt 0 ]
then
    for i in "${!src[@]}"
    do
        # Source check
        [[ -d "${src[i]}" ]] || unset 'src[i]'
    done

    # Complete command
    if (( ${#src[@]} > 0 ))
    then
        cmd=(borg "${createcommon[@]}" --exclude-caches --exclude-nodump)
        for pattern in "${exc[@]}"
        do
            cmd+=(--exclude "$pattern")
        done
        cmd+=(-- "::files_$archive_time" "${src[@]}")

        write_log INFO "Making backup. Borg log follows:"
        if do_backup "${cmd[@]}"
        then
            write_status "last_inc_status=ok"
            write_log INFO "Incremental backup done"
            prune+=('files_')
        else
            write_status "last_inc_status=errors"
            write_log WARNING "Incremental backup had errors"
            run_errors=1
        fi
    else
        write_log WARNING "No backup sources present"
        write_status "last_inc_status=skipped"
    fi
else
    write_log WARNING "No backup sources defined"
    write_status "last_inc_status=skipped"
fi
### End of incremental backups ###

### DB backup ###
# mysql/mariadb
if [[ ${mariadb:-0} == 1 ]]
then
    m_ignore_db=${m_ignore_db:-^$}

    write_log INFO "Making mariadb backup"
    if result=$(mariadb --batch --skip-column-names -e \
        'SELECT HEX(SCHEMA_NAME) FROM INFORMATION_SCHEMA.SCHEMATA ORDER BY SCHEMA_NAME') &&
        result=$(decode_db_list <<< "$result")
    then
        # Desync node from galera cluster if needed
        if [[ $simulate != 1 ]]
        then
            if galera=$(mariadb --batch --skip-column-names -e \
                "SHOW GLOBAL STATUS LIKE 'wsrep_local_state_comment'")
            then
                if [[ $galera == *$'\tSynced' ]]
                then
                    if desync=$(mariadb --batch --skip-column-names -e 'SELECT @@GLOBAL.wsrep_desync')
                    then
                        if [[ $desync == 0 ]]
                        then
                            galera_restore=1
                            mariadb --batch -e 'SET GLOBAL wsrep_desync = ON' || errors=1
                        fi
                    else
                        errors=1
                    fi
                fi
            else
                errors=1
            fi
        fi

        # Do backups
        if (( errors == 0 ))
        then
            dumpcommon=(mariadb-dump --single-transaction --quick --routines --events
                --triggers --add-drop-database --flush-logs --skip-dump-date)
            while IFS= read -r db_hex
            do
                [[ -n $db_hex ]] || continue
                printf -v d '%b' "$db_hex"
                if grep -Pq -- "$m_ignore_db" <<< "$d"; then continue; else grep_rc=$?; fi
                if (( grep_rc != 1 )); then errors=1; break; fi
                if ! valid_archive_db "$d"; then errors=1; continue; fi

                if [[ $simulate == 1 ]]
                then
                    write_log INFO "Simulation: skipping MariaDB dump for $d"
                else
                    write_log INFO "Transferring $d dump to borg repo"
                    cmd=(borg "${createcommon[@]}" --stdin-name dbin --content-from-command
                        "::mariadb_${d}_$archive_time" -- "${dumpcommon[@]}" -- "$d")
                    if ! do_backup "${cmd[@]}"
                    then
                        errors=1
                        write_log ERROR "Something went wrong with $d backup"
                        continue
                    fi
                    write_log INFO "$d backup done"
                fi
                prune+=("mariadb_${d}_")
            done <<< "$result"
        fi

        # Sync node back to galera cluster if needed
        if (( galera_restore )); then restore_galera || errors=1; fi
    else
        errors=1
        write_log ERROR "mariadb backup error - could not list databases"
    fi

    if [ "$errors" -eq 0 ]
    then
        write_status "last_mysql_status=ok"
        write_log INFO "mariadb backup done"
    else
        write_status "last_mysql_status=errors"
        write_log WARNING "mariadb backup had errors"
        run_errors=1
        errors=0
    fi
fi

# postgresql
if [[ ${postgresql:-0} == 1 ]]
then
    p_ignore_db=${p_ignore_db:-^$}

    write_log INFO "Making postgresql backup"
    if result=$(sudo -u postgres psql -X -w -At --dbname=postgres --set=ON_ERROR_STOP=on -c "
        SELECT encode(convert_to(datname::text, current_setting('client_encoding')), 'hex')
        FROM pg_database WHERE NOT datistemplate AND datallowconn ORDER BY datname") &&
        result=$(decode_db_list <<< "$result")
    then
        dumpcommon=(sudo -u postgres pg_dump --no-password --format=plain --compress=0)
        while IFS= read -r db_hex
        do
            [[ -n $db_hex ]] || continue
            printf -v d '%b' "$db_hex"
            if grep -Pq -- "$p_ignore_db" <<< "$d"; then continue; else grep_rc=$?; fi
            if (( grep_rc != 1 )); then errors=1; break; fi
            if ! valid_archive_db "$d"; then errors=1; continue; fi

            if [[ $simulate == 1 ]]
            then
                write_log INFO "Simulation: skipping PostgreSQL dump for $d"
            else
                write_log INFO "Transferring $d dump to borg repo"
                # Quote the literal database name for libpq.
                db_conn=${d//\\/\\\\}
                db_conn=${db_conn//\'/\\\'}
                cmd=(borg "${createcommon[@]}" --stdin-name dbin --content-from-command
                    "::postgresql_${d}_$archive_time" -- "${dumpcommon[@]}" --dbname="dbname='$db_conn'")
                if ! do_backup "${cmd[@]}"
                then
                    errors=1
                    write_log ERROR "Something went wrong with $d backup"
                    continue
                fi
                write_log INFO "$d backup done"
            fi
            prune+=("postgresql_${d}_")
        done <<< "$result"
    else
        errors=1
        write_log ERROR "postgresql backup error - could not list databases"
    fi

    if [ "$errors" -eq 0 ]
    then
        write_status "last_postgresql_status=ok"
        write_log INFO "postgresql backup done"
    else
        write_status "last_postgresql_status=errors"
        write_log WARNING "postgresql backup had errors"
        run_errors=1
        errors=0
    fi
fi
### End of DB backup ###

### OpenLDAP backup ###
if [[ ${ldap:-0} == 1 ]]
then
    write_log INFO "Making openldap backup"
    for d in 0 1
    do
        if [[ $simulate == 1 ]]
        then
            write_log INFO "Simulation: skipping OpenLDAP dump for database $d"
        else
            write_log INFO "Transferring slapd db $d LDIF to borg repo"
            dumpcommon=(/usr/sbin/slapcat -v -n)
            cmd=(borg "${createcommon[@]}" --stdin-name dbin --content-from-command
                "::slapd_${d}_$archive_time" -- "${dumpcommon[@]}" "$d")
            if ! do_backup "${cmd[@]}"
            then
                errors=1
                write_log ERROR "Something went wrong with db $d backup"
                continue
            fi
            write_log INFO "$d backup done"
        fi
        prune+=("slapd_${d}_")
    done

    if [ "$errors" -eq 0 ]
    then
        write_status "last_ldap_status=ok"
        write_log INFO "ldap backup done"
    else
        write_status "last_ldap_status=errors"
        write_log WARNING "ldap backup had errors"
        run_errors=1
        errors=0
    fi
fi
### End of OpenLDAP backup ###

### Prune backups in borg repo ###
acnt=()
if [ ${#prune[@]} -gt 0 ]
then
    if [ "${daily:-0}" -gt 0 ]
    then
        acnt+=(--keep-daily "$daily")
    fi
    if [ "${weekly:-0}" -gt 0 ]
    then
        acnt+=(--keep-weekly "$weekly")
    fi
    if [ "${monthly:-0}" -gt 0 ]
    then
        acnt+=(--keep-monthly "$monthly")
    fi
    if [ "${yearly:-0}" -gt 0 ]
    then
        acnt+=(--keep-yearly "$yearly")
    fi

    if [ ${#acnt[@]} -gt 0 ]
    then
        write_log INFO "Pruning repository"
        for prefix in "${prune[@]}"
        do
            # Match this series' timestamp suffix and escape literal glob characters.
            glob=${prefix//\[/[[]}
            glob=${glob//\*/[*]}
            glob=${glob//\?/[?]}
            cmd=(borg prune "${borgcommon[@]}" "${acnt[@]}" --glob-archives "$glob$archive_time_glob")
            if do_backup "${cmd[@]}"
            then
                write_log INFO "${prefix} prune done"
            else
                errors=1
                write_log ERROR "Something went wrong with ${prefix} prune"
            fi
        done

        if [ "$errors" -eq 0 ]
        then
            write_status "last_prune_status=ok"
            write_log INFO "prune done"
        else
            write_status "last_prune_status=errors"
            write_log WARNING "prune had errors"
            run_errors=1
        fi
    fi
    if [[ $simulate != 1 && $errors == 0 ]]
    then
        write_log INFO "Compacting repository"
        do_backup borg compact || run_errors=1
    fi
fi
### End of Prune backups in borg repo ###

exit "$run_errors"
