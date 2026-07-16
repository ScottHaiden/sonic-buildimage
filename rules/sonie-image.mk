# SONIE Installer Image (.bin) rule

# Define the target based on the configured platform
SONIE_IMAGE = sonie-$(CONFIGURED_PLATFORM).bin

# The .bin target depends on the .efi target and has an explicit recipe.
$(TARGET_PATH)/$(SONIE_IMAGE): $(TARGET_PATH)/$(SONIE_UKI)
	IMAGE_TYPE=sonie \
	PAYLOAD_UKI=$(TARGET_PATH)/$(SONIE_UKI) \
	FILESYSTEM_ROOT=fsroot-$(CONFIGURED_PLATFORM)-recovery \
	./build_image.sh $@
	chmod +x $@
