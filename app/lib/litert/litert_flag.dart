/// True only in a test build made with `--dart-define=CACHE_LITERT=true`: an Android test APK (built locally with
/// tools/android-test-apk.sh and CACHE_TEST_LITERT=1) or an iPhone TestFlight build (ios-testflight.yml, its litert input). With it
/// false nothing of the LiteRT-LM path runs: no .litertlm files are listed and no channel is called.
const bool kLiteRt = bool.fromEnvironment('CACHE_LITERT');
