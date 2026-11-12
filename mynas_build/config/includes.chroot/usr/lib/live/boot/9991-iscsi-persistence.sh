#!/bin/sh
# live-boot component: iSCSI persistence (opt-in)
#
# Purpose
#   Debian live-boot scans for persistence media inside the initramfs, during
#   setup_unionfs()/find_persistence_media(). An iPXE `sanhook` only writes an
#   iBFT/int13 description; Linux does NOT re-login by itself, so an iSCSI LUN
#   never shows up before that scan window closes.
#   This component logs into the target BEFORE the scan, so the LUN (ext4 with
#   LABEL=mynas + persistence.conf) can be consumed by the *unchanged*
#   live-boot persistence logic.
#
# Independent switch (the only thing that enables this code):
#   iscsi-persistence=on|auto|ibft|explicit|off
#     unset / off / no / none / 0  -> return immediately, zero side effects
#     on / auto                  -> try iBFT, fall back to explicit parameters
#     ibft                      -> iBFT only (iPXE sanhook path, zero config)
#     explicit                   -> explicit IQNs/portal only
#   Optional parameters (only used by explicit / auto fallback):
#     iscsi-persistence-target=<Target IQN>
#     iscsi-persistence-initiator=<Initiator IQN>
#     iscsi-persistence-portal=<ip>
#     iscsi-persistence-port=<port>       (default 3260)
#
# Isolation guarantees (do not affect any other boot switch):
#   - Only *defines* functions; no live-boot variable or function is overridden.
#   - Does not touch Cmdline_old(): parameters are read from /proc/cmdline here.
#   - Does not touch the native iscsi=/netboot=iscsi branch; that path treats
#     the LUN as root and is mutually exclusive with fetch= (9990-main.sh:36).
#   - Loads modules / opens sockets ONLY when iscsi-persistence= is present.
#   - Failures produce a warning, never a panic: the machine still boots,
#     just without persistence.
#
# Files that make this work (added by this change):
#   config/includes.chroot/usr/lib/live/boot/9991-iscsi-persistence.sh  (this)
#   config/hooks/live/0100-iscsi-persistence.hook.chroot                (injects one call)
#   config/includes.chroot/usr/share/initramfs-tools/hooks/iscsi-persistence (belt & braces)
#
# The call site is injected immediately BEFORE `Verify_checksums` in
# /usr/lib/live/boot/9990-main.sh. At that point do_netmount() has already
# fetched the squashfs (network/udev/blkid ready), while setup_unionfs() and
# find_persistence_media() have NOT run yet.

# live-boot defines these in the boot context; keep harmless fallbacks so this
# file is also syntax-checkable standalone.
if ! type log_begin_msg >/dev/null 2>&1; then
	log_begin_msg()   { echo "--> $1"; }
	log_end_msg()     { echo "<-- Finished"; }
	log_success_msg() { echo "OK: $1"; }
	log_warning_msg() { echo "WARNING: $1"; }
fi

Iscsi_persistence_cmdline ()
{
	ISCSI_PERSIST_MODE=""
	ISCSI_PERSIST_TARGET=""
	ISCSI_PERSIST_INITIATOR=""
	ISCSI_PERSIST_PORTAL=""
	ISCSI_PERSIST_PORT="3260"

	# /proc/cmdline is space separated; word splitting is intentional here.
	for _ip_param in $(cat /proc/cmdline)
	do
		case "${_ip_param}" in
			iscsi-persistence=*)
				ISCSI_PERSIST_MODE="${_ip_param#iscsi-persistence=}"
				;;
			iscsi-persistence-target=*)
				ISCSI_PERSIST_TARGET="${_ip_param#iscsi-persistence-target=}"
				;;
			iscsi-persistence-initiator=*)
				ISCSI_PERSIST_INITIATOR="${_ip_param#iscsi-persistence-initiator=}"
				;;
			iscsi-persistence-portal=*)
				ISCSI_PERSIST_PORTAL="${_ip_param#iscsi-persistence-portal=}"
				;;
			iscsi-persistence-port=*)
				ISCSI_PERSIST_PORT="${_ip_param#iscsi-persistence-port=}"
				;;
		esac
	done
}

Iscsi_persistence_login_ibft ()
{
	if ! modprobe iscsi_ibft 2>/dev/null; then
		return 1
	fi
	if [ ! -d /sys/firmware/ibft ]; then
		return 1
	fi
	iscsistart -b
}

Iscsi_persistence_login_explicit ()
{
	if [ -z "${ISCSI_PERSIST_TARGET}" ] || \
	   [ -z "${ISCSI_PERSIST_INITIATOR}" ] || \
	   [ -z "${ISCSI_PERSIST_PORTAL}" ]
	then
		log_warning_msg "iscsi-persistence: explicit mode requires -target, -initiator and -portal"
		return 1
	fi

	iscsistart -i "${ISCSI_PERSIST_INITIATOR}" \
		-t "${ISCSI_PERSIST_TARGET}" \
		-g 1 \
		-a "${ISCSI_PERSIST_PORTAL}" \
		-p "${ISCSI_PERSIST_PORT}"
}

Iscsi_persistence_attach ()
{
	Iscsi_persistence_cmdline

	# ---- independent switch: no marker => absolute no-op ----
	case "${ISCSI_PERSIST_MODE}" in
		""|off|no|none|0)
			return 0
			;;
		on|yes|1|auto)
			ISCSI_PERSIST_MODE="auto"
			;;
		ibft)
			ISCSI_PERSIST_MODE="ibft"
			;;
		explicit)
			ISCSI_PERSIST_MODE="explicit"
			;;
		*)
			log_warning_msg "iscsi-persistence: unknown mode '${ISCSI_PERSIST_MODE}', disabled"
			return 0
			;;
	esac

	log_begin_msg "iscsi-persistence: attaching LUN (mode=${ISCSI_PERSIST_MODE})"

	if ! modprobe iscsi_tcp 2>/dev/null; then
		log_warning_msg "iscsi-persistence: cannot load iscsi_tcp, continuing without persistence"
		log_end_msg
		return 0
	fi

	_ip_rc=1

	if [ "${ISCSI_PERSIST_MODE}" = "explicit" ]; then
		if Iscsi_persistence_login_explicit; then
			_ip_rc=0
		fi
	else
		if Iscsi_persistence_login_ibft; then
			_ip_rc=0
		elif [ "${ISCSI_PERSIST_MODE}" = "auto" ]; then
			log_warning_msg "iscsi-persistence: iBFT login failed, falling back to explicit"
			if Iscsi_persistence_login_explicit; then
				_ip_rc=0
			fi
		fi
	fi

	if [ "${_ip_rc}" -ne 0 ]; then
		log_warning_msg "iscsi-persistence: login failed; continuing without persistence"
		log_end_msg
		return 0
	fi

	# Give udev time to create /dev/sdX before live-boot's storage_devices()
	# walks /sys/block/*. The session itself is maintained by the kernel
	# (iscsi_tcp) and survives switch_root.
	udevadm settle 2>/dev/null || true
	_ip_i=0
	while [ "${_ip_i}" -lt 10 ]
	do
		if ls -d /sys/class/iscsi_session/session* >/dev/null 2>&1 && \
		   ls -d /sys/block/sd* >/dev/null 2>&1
		then
			break
		fi
		sleep 1
		_ip_i=$((_ip_i + 1))
	done

	log_success_msg "iscsi-persistence: iSCSI session established"
	log_end_msg
	return 0
}
