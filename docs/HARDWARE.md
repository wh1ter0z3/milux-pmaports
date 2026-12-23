# Mi Pad 1 (mocha) on mainline: hardware map and order of work

> Provenance (2026-12-16): everything MiLux took from Artem Bambalov's (arttttt) work has been replaced by
> our own sources (TRM, NVIDIA/Xiaomi GPL code, our MIUI/LineageOS captures) or is flagged in the
> project's audit notes. Mentions of his work below are research history.

Rule: hardware work starts only after the GPU and CPU are signed off (robust, then fast, for daily use).
Fixes go upstream-shaped (DT + generic drivers), so they apply to every Mi Pad 1.

## Status (2026-12-12, kernel r108, Mesa r64, device r85, MiLux)

| Block | Part | State |
|---|---|---|
| GPU | GK20A (nouveau + Mesa) | at stock level or better; compression, big pages, thermal-safe |
| CPU | 4x Cortex-A15, DFLL | DVFS, 2.1 GHz top; thermal step-down; C7 off (I2C4 storm mitigation) |
| Power | bq24192, Palmas, INA231, bq27520 | charge to 4.352 V; input limit held by the kernel across charger restarts; battery power budget split by busy unit (mocha-powercap); OC1/OC4 hardware droop throttles |
| Thermal | soctherm, TMP451, skin | step-wise trips + hardware throttle at 90 C (fixed upstream bug) |
| Display | Sharp LQ079L1SX01 dual-DSI (IGZO), lp8556 backlight | works; U-Boot dual-DSI takeover fixed; "MIPI calibration failed -110" every boot; IGZO image retention after forced power cuts is normal |
| Touch | Atmel maXTouch (some units: Synaptics) | works, incl. the T15 navigation keys (Back/Home/Menu); no maxtouch.cfg |
| Wi-Fi | BCM4354 SDIO | works (power save off; LPO clock suspect, see Bluetooth) |
| Bluetooth | BCM4354 UART | works: 3 Mbaud, RTS driven on open, LPO clk32kgaudio, address from the BKB partition (mocha-btaddr); Bluetooth audio (A2DP headphones/speakers) confirmed working 2026-12-14 |
| Audio | Realtek ALC5671 codec (0x1c) + 2x NXP TFA9890 (0x34, 0x37) + MAX97220 HP amp | headphones, speakers (TFA9890 CoolFlux DSP with the stock tuning + factory calibration from MTP, bypass fallback without the files), internal mics (IN2/IN4) and headset mic, headset jack detection (codec JD1, IRQ on PW2); card fixed at 48 kHz |
| FM radio | BCM4354 FM, I2S into RT5671 AIF4 | works: speakers/headphones, hardware seek/scan, RDS name/text, recording, volume on codec DAC1; `mocha-fm` + the mocha-radio app; survives suspend |
| Motion | STM32 sensor hub (I2C 0x08): accel, gyro, magnetometer | works: app loaded into hub RAM at boot (xiaomi/mocha-sensorhub.bin), IIO devices, auto-rotate; magnetometer scale to verify |
| Light | ISL29035 | works (iio) |
| Haptics | TI DRV2604 | works (force feedback; key ticks, Sxmo vibrate) |
| LED | LP5521 RGB | red/green/blue:status; key backlight is a pwm-led (dead on the test unit) |
| USB | Tegra USB1 + Palmas VBUS/ID | device (NCM) and OTG host (ChipIdea dual role, Palmas ID, bq24192 boost 500 mA) with automatic switching |
| Suspend | | LP1 suspend to RAM through the TLK; wakes on power key and RTC; drain not yet measured; no LP0 |
| Video decode | VDE | **works (H.264)**: tegra-vde (kernel patches 0075-0085, r130) decodes Baseline/Main/High, CAVLC + CABAC, up to 32768 MBs (3840x2160, 4096x2048), bit-exact vs ffmpeg; VDE at 408 MHz: 1080p High ~105-125 fps, 1440p High ~64, 2160p High ~29. Output is NB12 (block-linear YUV420): GStreamer v4l2slh264dec + nb12glconvert (vplay); no pitch-linear mode, no FFmpeg path yet (Alpine FFmpeg has no v4l2request). MPEG-2/VP8 not yet (firmware paths mapped, notes/vde-codecs.md) |
| Video encode | MSENC | **works (H.264, userspace driver)**: `/dev/tegra-msenc` development driver + `milux-venc` (High profile, CABAC, IDR+P, frame-level rate control or constant QP, up to 1920x1088; ~10 ms/frame engine time at 1080p). Apps use it through GStreamer: the `gst-plugin-milux-venc` element `miluxh264enc` (I420/NV12 in, byte-stream H.264 out, rank primary+1 so encodebin/camerabin pick it over openh264enc), e.g. `... ! miluxh264enc bitrate=8000 ! h264parse ! mp4mux ! filesink`; 1080p30 real time at ~0.8 core. One opener at a time: while the camera app records, the element fails at READY with "hardware H.264 encoder is in use". See milux/milux-venc/README.md |
| Cameras | Sony IMX179 (rear), OmniVision OV5693 (front) | **missing**: no Tegra124 VI/CSI in mainline, grate host1x blocks tegra-video |
| Charging | off-mode charging, QC2 9 V | parked: charger wake hangs before Linux (U-Boot 0003 quiesce suspect); VBUS wake masked at shutdown |

Other ports (checked 2026-12-12): postmarketOS/Nura carry CEllenvia's initial mocha port (June 2025), untouched
since; MiPadLinux/linux-ml (v6.15 branch) adds LP5521 LED, charger IRQ, i2c0 at 100 kHz, USB2 lane "xusb" (host).
Pisces-Moze (mocha-moze-linux 6.12, mocha-moze-boot) has the Bluetooth fix and an out-of-tree single-shot camera
preview. Artem (arttttt) has the complete downstream stack: audio, FM, Bluetooth, V4L2 camera + Vulkan HAL.

## Remaining CPU/GPU work (before any hardware)

1. CPU: evaluate a 2.1 GHz ceiling now that thermal is safe (single-thread bursts; battery droop guard stays).
2. Idle power, screen on: 3.3 W vs Android 2.1 W. Suspects: vdd_core fixed at 1.15 V (no T124 core DVFS),
   no 30 Hz idle refresh (Artem's front-porch stretch), display path. Biggest daily-use gain left.
3. Long soak in the real Phosh session (compression on) with a GPU/CPU mix.

## Hardware order

1. **Audio** (daily use, nothing works today): RT5671 node + mainline rt5670-family codec driver, TFA9890 via
   tfa989x (needs the vendor tfa9890 patch/config/preset files), Tegra124 ahub/I2S machine card, headphone
   jack detect. Speakers, headphones, mic.
2. **Auto-rotate**: LSM6DB0 on I2C (driver support or a compatible ST driver), mount matrix, iio-sensor-proxy.
3. **Battery life**: suspend to RAM (LP1, then LP0 with the TLK vectors from 0024) with wake on power key, charger
   and RTC; plus the idle-power items above.
4. **Bluetooth**: BCM43540 firmware (.hcd), host/device wake GPIOs, LPO clock, baud rate.
5. **USB host / OTG**: Palmas VBUS + ID extcon, host mode on USB1.
6. **Display polish**: DSI MIPI pad calibration error, backlight curve, touch config file.
7. **Video decode**: VDE/VIC on the grate kernel (browser and media playback).
8. **Cameras**: IMX179 + OV5693 need Tegra124 VI/CSI support (largest effort, last).

## Research notes (2026-12-12, from Artem's SmokeR24.1 kernel and Android trees, Xiaomi's release, the P2B schematic)

### Audio
- ALC5671 (RT5671) at gen1 I2C 0x1c (schematic note "ADDR=1;0x1D": confirm with i2cdetect). No reset/enable line used;
  supplies always on. Downstream codec data: jd_mode 2, IRQ PW2, in2/in4 differential, bclk_32fs <0 1 1 1>.
- AIF1 <-> Tegra I2S0 (DAP1: PN0 FS, PN1 DIN, PN2 DOUT, PN3 SCLK), MCLK = DAP_MCLK1 PW4 extperiph1 = clk_out_1 <-
  extern1 <- pll_a_out0, 256fs; codec PLL1 from MCLK at 512fs. Stock: I2S 16-bit stereo 48 kHz, codec master.
- AIF2 -> 2x TFA9890 (0x34 U704, 0x37 U705), codec is clock master. Shared reset PA4 (active high, hold low),
  IRQs PA2/PA3. Left/right: schematic 0x34 = right, stock feeds Left to 0x34 -> listening test.
- Headphones: HPOL/HPOR -> MAX97220 (U702), shutdown PX1 (high = on), 3.3 V LDO enable PR2 (high). Jack detect:
  codec IRQ on PW2 (stock), LINE_IN_DET_N also on PK2. Jack can switch to a debug UART (ISL54062, PU4).
- Mics: main IN2 + aux IN4 (differential MEMS, MICBIAS2), headset IN1 (MICBIAS1). Codec DSP needs no firmware.
- AIF3 <-> BCM4354 PCM (BT voice, chip master, [00 04 00 01 01]); AIF4 <- BCM4354 FM I2S (chip master, 48 kHz).
- DT BUGS in ours: cdc-mclk1 uses function rsvd3 (must be extperiph1); dap1 pins tristated (must be driven);
  PA4/PR2/PX5 never driven (hogs / fixed regulator).
- Mainline: rt5670.c binds "rt5671" but only AIF1/AIF2, no IN3/IN4/MICBIAS2/AIF3/AIF4, and its IN2 boost writes
  0x0e (RT5671 IN2 is 0x0d) -> port Artem's rt5671.c or add an RT5671 variant. tfa989x (DSP bypass only, not
  enabled in our config). tegra_asoc_machine.c needs an rt5671 entry + a codec-to-codec link (AIF2 -> amps).
- Plan: DT fixes; phase A headphones/headset on rt5670; phase B proper RT5671; phase C speakers (codec-to-codec);
  UCM from Artem's mixer paths (playback via DAC2, DAC1 kept for FM).

### FM radio
- BCM4354 FM, antenna = headphone cable. Control = HCI vendor command 0xFC15 [reg, rw, data] over the BT UART;
  interrupts = vendor event 0xFF/0x08. Registers: 0x00 power (FM 0x01, RDS 0x02), 0x05 audio (I2S on 0x20),
  0x09 tune mode, 0x0a frequency (kHz - 64000, LE), 0xf8 volume, 0x12 flags. Never send 0xFC6D (moves I2S to BT voice).
- Works on Artem's LineageOS (V4L2 fm_drv + brcm line discipline). Mainline: no driver -> userspace HCI tool first.

### Bluetooth
- BCM4354 on UARTC (serial@70006200), 3 Mbaud, HW flow control. BT_REG_ON PR1 (high on), BT_DEV_WAKE PEE1,
  BT_HOST_WAKE PU6 (rising). LPO 32 kHz = Palmas GPIO5 clk32kgaudio (our DT uses clk32kg: wrong output).
- Our -110: the chip samples CTS_N (our RTS) at power-up and stays in ROM recovery if asserted (Pisces-Moze,
  BLUETOOTH-INPUT.md) -> hci_bcm bcm4354_device_data .drive_rts_on_open = true. Also max-speed 3000000 (4 Mbaud is
  1.9 % off on the Tegra divider), add btbcm invalid address 43:50:C0:00:00:00.
- Firmware brcm/BCM4354.xiaomi,mocha.hcd (libre-tegra firmware, = Artem's mocha_bcm4350.hcd). Address in eMMC
  partition BKB ("XIAOMIBT!" + 6 bytes LSB first).

### Cameras
- Rear IMX179 (0x10, 4 lanes CSI-A+B, reset PBB3 low, MCLK cam_mclk PCC0 24 MHz = csus) + AD5823 VCM (0x0c,
  enable PBB7); front OV5693 (0x36, 1 lane CSI-E, reset PCC1, powerdown PBB6, MCLK PBB0 = vim2_clk); both on
  I2C3 (7000c500). Supplies LDO4 2.7 V, LDO7 2.7 V (VCM), 1.8 V (Palmas GPIO1), 1.2 V (Palmas GPIO2). No flash.
  PBB5 is the SENSOR HUB 1.8 V enable, not a camera line (Artem toggles it; do not copy).
- Artem: NVIDIA L4T R24 V4L2 framework ported to T124 (t124_capture.c), own IMX179/OV5693/AD5823 drivers,
  Android HAL3 with a Vulkan software ISP (stock .isp tuning -> JSON). Hardware ISP not used.
- Mainline: tegra-video has no Tegra124; VIDEO_TEGRA needs upstream host1x, which excludes GRATE_HOST1X (blocker);
  ov5693.c wants 19.2 MHz / 2 lanes; no IMX179 or AD5823 driver; clk: csus under clk_m (should be vi_sensor),
  vim2_clk on gate bit 11 = i2s1's bit (downstream 171: check TRM, matters for audio too).
- libcamera: simple pipeline lacks "tegra-video"; CPU soft ISP takes unpacked 10-bit Bayer.

