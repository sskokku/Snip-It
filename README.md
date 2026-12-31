# Snip It

A Mac app that cuts clips out of long recordings, from a file or a link.

## Set up

    brew install yt-dlp ffmpeg
    ./scripts/build-app.sh
    open "dist/Snip It.app"

Needs macOS 14 or later. yt-dlp and ffmpeg are used from Homebrew and are not bundled. If a site stops working, try `brew upgrade yt-dlp` first.

## How it works

- Files are cut in one pass with ffmpeg.
- Links are downloaded in 15-minute parts that overlap by 30 seconds. A part that fails, stalls for 3 minutes or comes back the wrong length is tried up to 4 times. If the connection drops or the Mac sleeps, Snip It waits for the connection and starts that part again without using up a try, at most 20 times. The cut goes in the middle of each overlap, then the parts are joined.
- ffprobe measures every part and the final clip. The picture, the sound and the file must each be within half a second of the expected length, or the clip is marked failed and nothing is saved.
- If a clip fails, "Try Again" reuses the parts that already passed.
- Clips are re-encoded (H.264 and AAC) so they start and end where you asked. Link downloads are capped at 1080p when the site offers it.

## Tests

    swift test --parallel

The media tests run the real ffmpeg and yt-dlp against recordings made on the spot and a small local web server. They skip themselves if a tool is missing.

## License

MIT. See [LICENSE](LICENSE). yt-dlp and ffmpeg are separate programs with their own licenses.
