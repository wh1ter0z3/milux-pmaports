# SPDX-License-Identifier: Apache-2.0
# OrangeFox build settings for mocha (MiLux): no Magisk addon, no boot image patching (LNX is U-Boot), lean
# ramdisk (SOS is 20 MiB and the mainline kernel is bigger than the 3.10 one)
case "$FOX_BUILD_DEVICE" in
mocha)
	export FOX_DELETE_MAGISK_ADDON=1
	export OF_SKIP_ORANGEFOX_PROCESS=1
	export FOX_VANILLA_BUILD=1
	export OF_USE_LZMA_COMPRESSION=1
	export FOX_REMOVE_BASH=1
	export FOX_EXCLUDE_NANO_EDITOR=1
	export FOX_USE_TAR_BINARY=1
	export FOX_USE_SED_BINARY=1
	export OF_USE_GREEN_LED=0
	export OF_FLASHLIGHT_ENABLE=0
	export OF_DONT_PATCH_ENCRYPTED_DEVICE=1
	export OF_NO_TREBLE_COMPATIBILITY_CHECK=1
	export OF_DISABLE_MIUI_SPECIFIC_FEATURES=1
	export OF_MAINTAINER=psigod
	;;
esac
