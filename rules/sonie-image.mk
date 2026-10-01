# SONIE Installer Image (.bin) rule

# Define the target based on the configured platform
SONIE_IMAGE = sonie-$(CONFIGURED_PLATFORM).bin
SONIE_IMAGE_MONOPART = sonie-$(CONFIGURED_PLATFORM)-monopart.bin
SONIE_IMAGE_MULTIPART = sonie-$(CONFIGURED_PLATFORM)-multipart.bin

# The .bin target depends on the .efi target and has an explicit recipe.
# SONIE_IMAGE will be a hard link to either MONO or MULTIPART variant
# depeding on the MULTIPART_SCHEME variable...

ifeq ($(MULTIPART_SCHEME),yes)
$(TARGET_PATH)/$(SONIE_IMAGE): $(TARGET_PATH)/$(SONIE_IMAGE_MULTIPART)
	@echo "$(SONIE_IMAGE): Will use multi-partition scheme."
	ln $(TARGET_PATH)/$(SONIE_IMAGE_MULTIPART) $(TARGET_PATH)/$(SONIE_IMAGE)
else
$(TARGET_PATH)/$(SONIE_IMAGE): $(TARGET_PATH)/$(SONIE_IMAGE_MONOPART)
	@echo "$(SONIE_IMAGE): Will use mono-partition scheme ('$(MULTIPART_SCHEME)' != 'yes')."
	ln $(TARGET_PATH)/$(SONIE_IMAGE_MONOPART) $(TARGET_PATH)/$(SONIE_IMAGE)
endif


$(TARGET_PATH)/$(SONIE_IMAGE_MONOPART): $(TARGET_PATH)/$(SONIE_UKI)
	IMAGE_TYPE=sonie \
	PAYLOAD_UKI=$(TARGET_PATH)/$(SONIE_UKI) \
	FILESYSTEM_ROOT=fsroot-$(CONFIGURED_PLATFORM)-recovery \
	MULTIPART_SCHEME=no \
	./build_image.sh $@


$(TARGET_PATH)/$(SONIE_IMAGE_MULTIPART): $(TARGET_PATH)/$(SONIE_UKI)
	IMAGE_TYPE=sonie \
	PAYLOAD_UKI=$(TARGET_PATH)/$(SONIE_UKI) \
	FILESYSTEM_ROOT=fsroot-$(CONFIGURED_PLATFORM)-recovery \
	MULTIPART_SCHEME=yes \
	./build_image.sh $@
	chmod +x $@
