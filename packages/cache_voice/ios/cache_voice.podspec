#
# Native build for iPhone: espeak-ng and the Cache voice bridge, built by ios/build-native.sh into ios/native/libcache_voice_all.a
# (run it before `pod install`; the CI workflow does). The library is linked into the app and its C ABI is found with
# DynamicLibrary.process(). The Swift plugin plays the speech (CacheVoicePlugin.swift).
#
Pod::Spec.new do |s|
  s.name             = 'cache_voice'
  s.version          = '0.0.1'
  s.summary          = 'Cache navigation voice: espeak-ng phonemes and the player.'
  s.description      = <<-DESC
espeak-ng behind a small C ABI, called from Dart over FFI, and the audio player for the Piper navigation voice.
                       DESC
  s.homepage         = 'http://example.com'
  s.license          = { :file => '../LICENSE' }
  s.author           = 'Happy Little LLC'

  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*'
  s.dependency 'Flutter'
  s.platform = :ios, '16.3'

  s.vendored_libraries = 'native/libcache_voice_all.a'
  s.frameworks = 'AVFoundation'

  # -force_load keeps every cv_* function of the library (nothing in the app calls them directly; Dart looks them up).
  s.user_target_xcconfig = {
    'OTHER_LDFLAGS' => '$(inherited) -force_load "${PODS_ROOT}/../.symlinks/plugins/cache_voice/ios/native/libcache_voice_all.a"',
  }
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386' }
  s.swift_version = '5.0'
end
