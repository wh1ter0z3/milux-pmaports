# milux-venc

Hardware H.264 encoding on the Tegra124 MSENC engine (`/dev/tegra-msenc`).

| File | What |
|---|---|
| `venc-core.c/.h` | the encoder as a library: engine setup, CPU tiler (I420/NV12, 180 degree flip, MB padding), SPS/PPS, rate control |
| `milux-venc.c` | CLI: raw I420 on stdin -> Annex B on stdout; `-d`: camera dma-bufs over a socket, GPU tiler (`venc-gpu.c`) |
| `gstmiluxh264enc.c` | GStreamer element `miluxh264enc` (plugin `miluxvenc`, subpackage `gst-plugin-milux-venc`) |

Stream: H.264 High, CABAC, 8x8 transform, IDR + P frames (no B frames, DTS = PTS), one slice per
picture, SPS/PPS in front of every IDR. Sizes: even width/height, 64x64 to 1920x1088; widths that are not a
multiple of 16 and heights that are not a multiple of 16 are padded and cropped in the SPS (1080 is coded as 1088).

## GStreamer

```sh
gst-inspect-1.0 miluxh264enc

# file
gst-launch-1.0 videotestsrc num-buffers=300 ! video/x-raw,format=I420,width=1920,height=1080,framerate=30/1 \
    ! miluxh264enc bitrate=12000 ! h264parse ! mp4mux ! filesink location=/var/tmp/t.mp4
# Matroska, constant QP, IDR every second
... ! miluxh264enc qp=26 key-int-max=30 ! h264parse ! matroskamux ! filesink location=t.mkv
# autoplugging: encodebin/camerabin choose miluxh264enc for video/x-h264
gst-launch-1.0 videotestsrc num-buffers=90 ! encodebin profile="video/quicktime,variant=iso:video/x-h264" ! filesink location=t.mp4
```

Properties: `bitrate` (kbit/s, 0 = 6000 up to 720p / 12000 above, can change while playing), `qp` (1-51 constant
QP, 0 = rate control), `key-int-max` (IDR interval, 0 = 2 x fps, at most 127: frame_num/POC are 8 bit),
`flip` (180 degrees). Force-key-unit events start a new GOP at the next frame. Latency: one frame (the CPU
tiles frame N while the engine encodes N-1).

Rank is primary + 1, above openh264enc/x264enc, so apps and encodebin use the hardware. The element is only
registered when `/dev/tegra-msenc` is readable and writable for the user (the plugin rescans when the node
changes), so on other machines autoplugging never sees it.

The device has one opener at a time. While the camera app records (or a `milux-venc` CLI runs), the element
fails the NULL->READY change with `RESOURCE/BUSY`: "The hardware H.264 encoder is in use (e.g. by a camera
recording)." It does not wait or hang. After a process is killed mid-frame the node may stay busy for well
under a second while the driver finishes the job.

Measured on the tablet (480 MHz engine, gstreamer 1.28): 1080p ~10 ms engine time per frame; 1080p30
`videotestsrc ! miluxh264enc ! h264parse ! matroskamux` in real time costs ~0.8 of one core on top of the
source (tiler + cache maintenance); ~50 fps flat out from videotestsrc (the source is the limit, it alone
does ~70). The element output is byte-identical to the CLI for the same frames.

## CLI

`milux-venc -s WxH [-r fps] [-b bits/s] [-q qp] [-g gop] [-f] [-d] [-v] < frames.i420 > out.h264`

## Limitations / next

- Input goes through the CPU tiler (system memory). Next: take dma-buf GstMemory and tile on the GPU like
  `-d` does (venc-gpu.c), which removes the CPU copy and the 3 MiB cache clean per 1080p frame.
- Only I420 and NV12; no 10-bit, no interlace, no B frames, no slices, profile always High.
- `key-int-max` above 127 is clamped.
- A V4L2 mem2mem encoder in the kernel would replace this element for apps that only speak V4L2.
