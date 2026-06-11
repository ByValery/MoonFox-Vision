# FFmpeg

MoonFox Vision requires `ffmpeg.exe` and `ffprobe.exe` for RTSP playback,
audio and recording.

Use either option:

1. Install FFmpeg and add its `bin` directory to the Windows `PATH`.
2. Extract a Windows FFmpeg build anywhere inside `tools/ffmpeg/`.

The application searches this directory recursively, so a layout such as
`tools/ffmpeg/bin/ffmpeg.exe` works without additional configuration.

FFmpeg binaries are intentionally excluded from Git because individual files
can exceed GitHub's regular file-size limit.

