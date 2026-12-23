# MiLux: hardware video decoding (Tegra VDE) for VA-API and GStreamer clients.
# libva needs no settings: libva-v4l2-request installs tegra_drv_video.so and
# nouveau_drv_video.so, the names libva derives from the display and render
# devices.

# GStreamer's va plugin skips drivers it does not know unless told otherwise.
export GST_VA_ALL_DRIVERS=1
# playbin would pick v4l2slh264dec (rank primary+1), whose NB12 frames only
# nb12glconvert (vplay, milux-videos) can display: generic GStreamer apps
# (WebKitGTK, gst-play-1.0) then fail to play H.264 at all. vah264dec outputs
# linear NV12, so rank it just above. v4l2sl* is left alone: vplay raises it
# to MAX and milux-videos sets its rank at run time.
export GST_PLUGIN_FEATURE_RANK="vah264dec:258,vampeg2dec:258${GST_PLUGIN_FEATURE_RANK:+,$GST_PLUGIN_FEATURE_RANK}"

# Firefox: its RDD sandbox does not allow /dev/media* and the media request
# ioctls, so VA-API init fails there and Firefox decodes in software. Turning
# the sandbox off makes Firefox decode on the VDE (tested), at the cost of
# running the media decoders unsandboxed. Opt in per user, not by default:
#export MOZ_DISABLE_RDD_SANDBOX=1

# Badwolf (WebKitGTK): the app grid and xdg-open find /usr/share/milux-vaapi/applications/badwolf.desktop first,
# which starts it through milux-badwolf (JavaScript on, H.264 preferred).
export XDG_DATA_DIRS="/usr/share/milux-vaapi:${XDG_DATA_DIRS:-/usr/local/share:/usr/share}"
