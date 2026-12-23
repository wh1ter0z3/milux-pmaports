// MiLux: let Firefox use VA-API (libva-v4l2-request, Tegra VDE) for H.264.
// Its GPU blocklist does not know GK20A/nouveau + a V4L2 VA driver.
// Without MOZ_DISABLE_RDD_SANDBOX=1 (see /etc/profile.d/milux-vaapi.sh) VA-API
// init fails in the sandbox and Firefox falls back to software, as before.
pref("media.hardware-video-decoding.force-enabled", true);
pref("media.ffmpeg.vaapi.enabled", true);
