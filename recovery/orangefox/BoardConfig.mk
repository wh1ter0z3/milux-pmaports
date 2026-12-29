# SPDX-License-Identifier: Apache-2.0
# MiLux OrangeFox for the Xiaomi Mi Pad 1 (mocha, Tegra K1, 32-bit): fox_12.1 userland on the MiLux mainline
# kernel (linux-postmarketos-grate + ../kernel/recovery.config). Boot image values as the stock bootloader
# takes them from SOS (Reference: Artem Bambalov (arttttt), OrangeFox R12.0 for mocha); the image itself is
# packed by repack.py (old NVIDIA layout with a separate device tree section, which AOSP mkbootimg can't make).
DEVICE_PATH := device/xiaomi/mocha
ALLOW_MISSING_DEPENDENCIES := true

TARGET_ARCH := arm
TARGET_ARCH_VARIANT := armv7-a-neon
TARGET_CPU_ABI := armeabi-v7a
TARGET_CPU_ABI2 := armeabi
TARGET_CPU_VARIANT := cortex-a15

# the mainline kernel only has the 64-bit binder protocol (CONFIG_ANDROID_BINDER_IPC_32BIT is long gone)
TARGET_USES_64_BIT_BINDER := true

TARGET_BOARD_PLATFORM := tegra
TARGET_BOOTLOADER_BOARD_NAME := mocha
TARGET_NO_BOOTLOADER := true
TARGET_NO_RECOVERY := false
BOARD_USES_RECOVERY_AS_BOOT := false
BOARD_BUILD_SYSTEM_ROOT_IMAGE := false

# the kernel: zImage of the MiLux recovery kernel build (build.sh puts it here); repack.py adds the DTB
TARGET_PREBUILT_KERNEL := $(DEVICE_PATH)/prebuilt/zImage
BOARD_KERNEL_IMAGE_NAME := zImage
BOARD_KERNEL_BASE := 0x10000000
BOARD_KERNEL_PAGESIZE := 2048
BOARD_RAMDISK_OFFSET := 0x02000000
BOARD_KERNEL_TAGS_OFFSET := 0x00000100
BOARD_KERNEL_CMDLINE := console=tty0 clk_ignore_unused androidboot.hardware=mocha androidboot.selinux=permissive \
    printk.devkmsg=on buildvariant=eng
BOARD_MKBOOTIMG_ARGS += --ramdisk_offset $(BOARD_RAMDISK_OFFSET) --tags_offset $(BOARD_KERNEL_TAGS_OFFSET)

# SOS (mmcblk0p24): 40960 sectors
BOARD_RECOVERYIMAGE_PARTITION_SIZE := 20971520
BOARD_FLASH_BLOCK_SIZE := 131072
BOARD_HAS_LARGE_FILESYSTEM := true
BOARD_SUPPRESS_SECURE_ERASE := true
TARGET_USERIMAGES_USE_EXT4 := true
TARGET_USERIMAGES_USE_F2FS := true
# a vendor location, so the ramdisk's /vendor is a directory: TWRP puts its vintf manifest and SELinux
# contexts there, and a /vendor -> /system/vendor symlink (no vendor image) made the ramdisk step fail
BOARD_VENDORIMAGE_FILE_SYSTEM_TYPE := ext4
TARGET_COPY_OUT_VENDOR := vendor

TARGET_RECOVERY_FSTAB := $(DEVICE_PATH)/recovery.fstab
TARGET_RECOVERY_DEVICE_DIRS += $(DEVICE_PATH)
# Tegra DC through DRM: XRGB8888
TARGET_RECOVERY_PIXEL_FORMAT := BGRA_8888
BOARD_HAS_NO_SELECT_BUTTON := true
RECOVERY_SDCARD_ON_DATA := true

# TWRP: the 1536x2048 panel, backlight and battery of mainline
TW_THEME := portrait_hdpi
TW_BRIGHTNESS_PATH := "/sys/class/backlight/lcd-backlight/brightness"
TW_MAX_BRIGHTNESS := 255
TW_DEFAULT_BRIGHTNESS := 128
TW_USE_LEGACY_BATTERY_SERVICES := true
TW_CUSTOM_BATTERY_PATH := "/sys/class/power_supply/bq27520g4-0"
TW_CUSTOM_CPU_TEMP_PATH := "/sys/class/thermal/thermal_zone3/temp"
TW_INPUT_BLACKLIST := "drv260x:haptics"
TW_USE_TOOLBOX := true
TW_EXCLUDE_DEFAULT_USB_INIT := true
TW_EXCLUDE_TWRPAPP := true
TW_EXCLUDE_APEX := true
TW_INCLUDE_FB2PNG := true
TW_INCLUDE_CRYPTO := false
TW_EXTRA_LANGUAGES := false

# LZMA ramdisk (gzip: 15.5 MB, too big for SOS with the mainline kernel); Android 12's own switch, the
# OrangeFox variable alone left it gzip
BOARD_RAMDISK_USE_LZMA := true

# OrangeFox
OF_USE_LZMA_COMPRESSION := 1
OF_MAINTAINER := psigod
FOX_VANILLA_BUILD := 1
OF_SCREEN_H := 2048
OF_USE_GREEN_LED := 0
