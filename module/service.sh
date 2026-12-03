#!/bin/sh
PATH=/data/adb/ap/bin:/data/adb/ksu/bin:/data/adb/magisk:$PATH
MODDIR="/data/adb/modules/bindhosts"
PERSISTENT_DIR="/data/adb/bindhosts"
. $MODDIR/utils.sh
. $MODDIR/mode.sh
SUSFS_BIN=/data/adb/ksu/bin/ksu_susfs
# SuSFS as an LKM (susfs4ksu-for-lkm) or built into the kernel. The LKM's /proc
# control nodes, unlike the ksu_susfs CLI, can remove rules, so on the LKM a
# rerun (soft reboot, hot install) replaces its rules instead of adding the same
# rule again; built-in SuSFS keeps the CLI alone.
SUSFS_LKM=false
[ -e /proc/susfs_path ] && SUSFS_LKM=true
LKM_REDIRECT=/proc/susfs_open_redirect
LKM_KSTAT=/proc/susfs_kstat

target_hostsfile="$MODDIR/system/etc/hosts"
helper_mode=""

# reusable functions
# bindhosts binds on /system/etc/hosts, as mountinfo root paths. The source
# is relative to the filesystem /data/adb lives on, so match on its tail:
# bindhosts/... for the module, bindhosts.<n>/... for a copy a hot install
# moved to /data/adb/ksu/hot_install_trash.
bindhosts_binds() {
	awk '$5 == "/system/etc/hosts" && $4 ~ /\/bindhosts(\.[0-9]+)?\/system\/etc\/hosts$/ { print $4 }' /proc/self/mountinfo
}

mount_bind() {
	# service.sh reruns on soft reboot and hot install. Keep exactly one bind,
	# of the current module's file: leave it if that is what's there, else
	# take off every bindhosts bind (stacked, or left over from a hot install)
	# and bind again. Only bindhosts binds are unmounted, top one first.
	binds=$(bindhosts_binds)
	if [ "$(echo "$binds" | grep -c .)" = 1 ] && echo "$binds" | grep -q "/modules/bindhosts/system/etc/hosts$"; then
		return 0
	fi
	i=0
	while [ -n "$(bindhosts_binds)" ] && [ $i -lt 100 ]; do
		awk '$5 == "/system/etc/hosts"' /proc/self/mountinfo | tail -n 1 | grep -q bindhosts || break
		umount /system/etc/hosts || break
		i=$((i + 1))
	done
	[ $i -gt 0 ] && echo "bindhosts: service.sh - removed $i old bind(s) of /system/etc/hosts" >> /dev/kmsg

	mount --bind "$MODDIR/system/etc/hosts" /system/etc/hosts
}

overlay_routine() {
	devicename=overlay
	[ "$KSU" = true ] && devicename=KSU
	[ "$APATCH" = true ] && devicename=APatch
	target_hostsfile="/system/etc/hosts"
	[ ! -d $MODDIR/workdir ] && mkdir $MODDIR/workdir
	mount -t overlay -o lowerdir=/system/etc,upperdir=$MODDIR/system/etc,workdir=$MODDIR/workdir $devicename /system/etc
}

# operating modes
normal_mount() {
	echo "bindhosts: service.sh - mode normal_mount" >> /dev/kmsg
}

ksu_susfs_bind() { 
	mount_bind
	${SUSFS_BIN} add_try_umount '/system/etc/hosts' 1
	echo "bindhosts: service.sh - mode ksu_susfs_bind" >> /dev/kmsg
}

bindhosts() { 
	mount_bind
	echo "bindhosts: service.sh - mode plain bindhosts" >> /dev/kmsg 
}

kernel_hostsredirect() {
	target_hostsfile="/data/adb/hosts"
	[ ! -f $target_hostsfile ] && {
		cat /system/etc/hosts > $target_hostsfile
		printf "127.0.0.1 localhost\n::1 localhost\n" >> $target_hostsfile
		hosts_set_perm "$target_hostsfile"
		}
	helper_mode="| hosts_file_redirect 💉"
	echo "bindhosts: service.sh - mode kernel_hostsredirect" >> /dev/kmsg
}

zn_hostsredirect() {
	target_hostsfile="/data/adb/hostsredirect/hosts"
	[ ! -f $target_hostsfile ] && {
		mkdir -p /data/adb/hostsredirect
		cat /system/etc/hosts > $target_hostsfile
		printf "127.0.0.1 localhost\n::1 localhost\n" >> $target_hostsfile
		hosts_set_perm "$target_hostsfile"
		}
	helper_mode="| ZN-hostsredirect 💉"
	echo "bindhosts: service.sh - mode zn_hostsredirect" >> /dev/kmsg
}

ksu_susfs_open_redirect() {
	# SuSFS LKM: drop the rule a previous run added (it also pins the inode of
	# the file it redirected to, which a hot install replaces)
	[ "$SUSFS_LKM" = true ] && echo "del /system/etc/hosts" > "$LKM_REDIRECT" 2> /dev/null
	# Newer susfs v2.1.0 uses uid_scheme as a third argument
	# 2 = Effective for non-su processes
	${SUSFS_BIN} add_open_redirect /system/etc/hosts "$MODDIR/system/etc/hosts" 2 || ${SUSFS_BIN} add_open_redirect /system/etc/hosts "$MODDIR/system/etc/hosts"
	echo "bindhosts: service.sh - mode ksu_susfs_open_redirect" >> /dev/kmsg
}

ksu_source_mod() { 
	mount_bind
	echo "bindhosts: service.sh - mode ksu_source_mod" >> /dev/kmsg
}

generic_overlay() {
	overlay_routine
	echo "bindhosts: service.sh - mode generic_overlay" >> /dev/kmsg
}

ksu_susfs_overlay() {
	overlay_routine
	${SUSFS_BIN} add_sus_mount /system/etc
	${SUSFS_BIN} add_try_umount /system/etc 1
	${SUSFS_BIN} add_try_umount /system/etc > /dev/null 2>&1 # ultra-legacy susfs
	echo "bindhosts: service.sh - mode ksu_susfs_overlay" >> /dev/kmsg
}

ksu_susfs_bind_kstat() { 
	# SuSFS LKM: drop the kstat rule of a previous run first. Its recorded stat
	# must be the original file's, so take the bind off before recording it.
	if [ "$SUSFS_LKM" = true ]; then
		echo "del /system/etc/hosts" > "$LKM_KSTAT" 2> /dev/null
		while [ -n "$(bindhosts_binds)" ] && awk '$5 == "/system/etc/hosts"' /proc/self/mountinfo | tail -n 1 | grep -q bindhosts; do
			umount /system/etc/hosts || break
		done
	fi
	${SUSFS_BIN} add_sus_kstat '/system/etc/hosts'
	mount_bind
	${SUSFS_BIN} update_sus_kstat '/system/etc/hosts'
	${SUSFS_BIN} add_try_umount '/system/etc/hosts' 1
	${SUSFS_BIN} add_try_umount '/system/etc/hosts' > /dev/null 2>&1 #legacy susfs
	echo "bindhosts: service.sh - mode ksu_susfs_bind_kstat" >> /dev/kmsg
}

ksud_kernel_umount() { 
	mount_bind
	/data/adb/ksud kernel umount add '/system/etc/hosts' --flags 2 > /dev/null 2>&1
	echo "bindhosts: service.sh - mode ksud_kernel_umount" >> /dev/kmsg
}

##
# check opmodes and then do something
case $operating_mode in
	0) normal_mount ;;
	1) ksu_susfs_bind ;;
	2) bindhosts ;;
	3) kernel_hostsredirect ;;
	4) zn_hostsredirect ;;
	5) ksu_susfs_open_redirect ;;
	6) ksu_source_mod ;;
	7) generic_overlay ;;
	8) ksu_susfs_overlay ;;
	9) ksu_susfs_bind_kstat ;;
	10) ksud_kernel_umount ;;
	*) bindhosts ;; # catch invalid modes
esac

if [ "$KSU" = true ]; then
	/data/adb/ksud kernel notify-module-mounted >/dev/null 2>&1
fi

##################

# cronjobs
# this is optional and opt-in
[ -d $PERSISTENT_DIR/crontabs ] && {
	# service can rerun on soft reboot so dont start another crond
	crond_run=false
	for i in $(busybox pidof busybox); do
		grep -q "bindhosts/crontabs" "/proc/$i/cmdline" > /dev/null 2>&1 && crond_run=true
    done
	[ "$crond_run" = false ] && {
		echo "bindhosts: service.sh - enabling crond" >> /dev/kmsg
		busybox crond -bc $PERSISTENT_DIR/crontabs -L /dev/null
	}
}

# symlink for magisk
# this way it can be used on termux
# nicely enough magisk adds /debug_ramdisk and /sbin 
# on $PATH, heres how we abuse it
if [ -z "$KSU" ] && [ -z "$APATCH" ]; then
	[ -w /sbin ] && magisktmp=/sbin
	[ -w /debug_ramdisk ] && magisktmp=/debug_ramdisk
	ln -sf $MODDIR/bindhosts.sh "$magisktmp/bindhosts"
fi

##################

# set description conditionally
apply_description() {
sleep 3
if [ -w $target_hostsfile ] ; then

	blocked_count=$(grep -c "0.0.0.0" $target_hostsfile )
	custom_count=$( grep -vEc "0.0.0.0| localhost|#" $target_hostsfile )

	grep -q "# bindhosts v" $target_hostsfile > /dev/null 2>&1 && bindhosts_enabled=true
	grep -q "generated by AdAway" $target_hostsfile > /dev/null 2>&1 && adaway_enabled=true

	echo "bindhosts: service.sh - active" >> /dev/kmsg
	# writable hosts file aye? 
	# tell the user we are ready
	string="description=status: ready 🚀"
	# readout if bindhosts.sh did something
	[ "$bindhosts_enabled" = true ] && string="description=status: active ✅ | blocked: $blocked_count 🚫 | custom: $custom_count 🤖 $helper_mode"
	# read out if Adaway did something 
	[ "$adaway_enabled" = true ] && string="description=status: active ✅ | 🛑 AdAway 🕊️"
else
	string="description=status: failed 😭 needs correction 💢"
	touch $MODDIR/disable
fi

# do not bother updating if generated string is the same
desc_current=$(grep "^description=" "$MODDIR/module.prop")
if [ "$desc_current" = "$string" ]; then
	# echo "bindhosts: same shit. skip update" >> /dev/kmsg
	return
fi

cat "$MODDIR/module.prop" > "$MODDIR/module.prop.tmp"
busybox sed -i "s/^description=.*/$string/g" "$MODDIR/module.prop.tmp"
busybox mv -f "$MODDIR/module.prop.tmp" "$MODDIR/module.prop"
} # apply_description

apply_description & #fork in background

if [ ! "$APATCH" = true ] && [ ! "$KSU" = true ]; then
	until [ "$(getprop sys.boot_completed)" = "1" ]; do
		sleep 1
	done
	sh "$MODDIR/boot-completed.sh" &
fi

# EOF
