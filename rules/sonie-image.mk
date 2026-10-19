# SONIE Installer Image (.bin) rule

# Define the target based on the configured platform
SONIE_IMAGE = sonie-$(CONFIGURED_PLATFORM).bin
SONIE_IMAGE_MONOPART = sonie-$(CONFIGURED_PLATFORM)-monopart.bin
SONIE_IMAGE_MULTIPART = sonie-$(CONFIGURED_PLATFORM)-multipart.bin

# The .bin target depends on the .efi target and has an explicit recipe.
# SONIE_IMAGE will be a hard link to either MONO or MULTIPART variant
# depeding on the MULTIPART_SCHEME variable...

ifeq ($(MULTIPART_SCHEME),y)
$(TARGET_PATH)/$(SONIE_IMAGE): $(TARGET_PATH)/$(SONIE_IMAGE_MULTIPART)
	@echo "$(SONIE_IMAGE): Will use multi-partition scheme."
	ln $(TARGET_PATH)/$(SONIE_IMAGE_MULTIPART) $(TARGET_PATH)/$(SONIE_IMAGE)
else ifeq ($(MULTIPART_SCHEME),n)
$(TARGET_PATH)/$(SONIE_IMAGE): $(TARGET_PATH)/$(SONIE_IMAGE_MONOPART)
	@echo "$(SONIE_IMAGE): Will use mono-partition scheme ('$(MULTIPART_SCHEME)' == 'n')."
	ln $(TARGET_PATH)/$(SONIE_IMAGE_MONOPART) $(TARGET_PATH)/$(SONIE_IMAGE)
else
$(error "Invalid selection for MULTIPART_SCHEME: $(MULTIPART_SCHEME), expect only 'y' or 'n'")
endif


$(TARGET_PATH)/$(SONIE_IMAGE_MONOPART): $(TARGET_PATH)/$(SONIE_UKI)
	IMAGE_TYPE=sonie \
	PAYLOAD_UKI=$(TARGET_PATH)/$(SONIE_UKI) \
	FILESYSTEM_ROOT=fsroot-$(CONFIGURED_PLATFORM)-recovery \
	MULTIPART_SCHEME=n \
	./build_image.sh $@


$(TARGET_PATH)/$(SONIE_IMAGE_MULTIPART): $(TARGET_PATH)/$(SONIE_UKI)
	IMAGE_TYPE=sonie \
	PAYLOAD_UKI=$(TARGET_PATH)/$(SONIE_UKI) \
	FILESYSTEM_ROOT=fsroot-$(CONFIGURED_PLATFORM)-recovery \
	MULTIPART_SCHEME=y \
	./build_image.sh $@
	chmod +x $@
