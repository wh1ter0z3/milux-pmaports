# SPDX-License-Identifier: Apache-2.0
# MiLux OrangeFox for the Xiaomi Mi Pad 1 (mocha) on the MiLux mainline kernel
$(call inherit-product, $(SRC_TARGET_DIR)/product/base.mk)
$(call inherit-product, vendor/twrp/config/common.mk)

PRODUCT_COPY_FILES += \
    system/timezone/output_data/iana/tzdata:recovery/root/system/usr/share/zoneinfo/tzdata

PRODUCT_DEVICE := mocha
PRODUCT_NAME := twrp_mocha
PRODUCT_BRAND := Xiaomi
PRODUCT_MODEL := MI PAD
PRODUCT_MANUFACTURER := Xiaomi
PRODUCT_RELEASE_NAME := Mi Pad 1 (MiLux)
