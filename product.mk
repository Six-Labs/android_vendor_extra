# Pixel
$(call inherit-product, vendor/pixel/clocks/products/clocks.mk)

# Overlay
ifeq ($(WITH_GMS), true)
$(call inherit-product, vendor/gapps/arm64/arm64-vendor.mk)

PRODUCT_PACKAGES += \
    ExtraUpdaterOverlay_GMS
endif

PRODUCT_PACKAGES += \
    ExtraSettingsResTarget \
    ExtraUpdaterOverlay

# Spoofify
PRODUCT_PACKAGES += \
    Spoofify
