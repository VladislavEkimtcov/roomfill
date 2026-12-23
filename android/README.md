# Roomfill for Android

The dashboard's phone page as an app, with the one thing a browser refuses a plain `http://` page: the raw microphone for the room check. No certificate, no Chrome flags. The page still comes from the PC and still works in any browser.

- **Pair once:** press **P** in the dashboard, scan the code with the camera, tap *Open in the Roomfill app*. The app gets its own key (`POST /api/pair`) and from then on connects by itself while the dashboard is open; the dashboard then starts its web page by itself too (`companion=off` in `keeper.conf` stops that). **X** on the P screen forgets all phones.
- **Microphone:** 48 kHz mono float from Android's `UNPROCESSED` source, or `VOICE_RECOGNITION` with the effects switched off where a phone has none. Only while the room check uses it; leaving the app stops it.
- It connects to private IPv4 addresses only, asks before trusting a new one, and opens no other site. The connection is plain http, so anyone who can listen in on the network can read the key.
- `./build.sh` needs JDK 17 and the Android SDK (platform 25, build-tools 34), no Gradle; `DEBUG=1 ./build.sh` allows `chrome://inspect`. `./test.sh` checks the links it takes. Then `adb install -r build/roomfill.apk`. `release.keystore` is made on the first build and git-ignored: back it up.
