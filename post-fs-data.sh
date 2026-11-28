#!/system/bin/sh
# L AOSPA custom - llloooggg.ru

# sensor-notifier is exec'd by init; zip entries lose the exec bit
chmod 755 "$MODPATH/system/vendor/bin/sensor-notifier" 2>/dev/null
chmod 644 "$MODPATH/system/vendor/lib64/nt/l" "$MODPATH/system/vendor/lib64/nt/s" 2>/dev/null

# enable HW rounded corners: drop the disabling prop from odm
if command -v resetprop >/dev/null 2>&1; then
  resetprop --delete vendor.display.enable_rounded_corner 2>/dev/null
fi