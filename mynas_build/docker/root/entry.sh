#!/bin/bash
set -x
source /root/.bashrc
default=${1:-"init_cron"}

function init_cron() {
    if [ "${CRON,,}" = "true" ]; then
       crontab -u root /data/cron/*.cron
       cron
    fi
    tail -f /dev/null
}

function start_sshd() {
    mkdir -p /run/sshd
	/usr/sbin/sshd -D -e -f /etc/ssh/sshd_config -h /etc/ssh/ssh_host_ed25519_key
#	/usr/sbin/sshd -D &
}

start_sshd &
$default


