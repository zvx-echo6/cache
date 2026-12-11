# Native layer of Cache voice: espeak-ng (static, English phonemes only) plus the small bridge in cache_voice.c, in ONE shared library (a static one on iPhone).
# Built by the Android Gradle Plugin for apps, or directly (scripts/build-linux.sh) for Linux tests.
#
# espeak-ng is compiled here from the submodule's sources instead of through its own CMake project (which also builds the
# command line tool and compiles the data with it, and the data compile cannot run when cross-compiling for Android).
# The source list and options are those of the espeak-ng build in Piper's libpiper (v1.9.0, libpiper/CMakeLists.txt):
# static, PIC, no async, no mbrola, no libsonic, no pcaudio, no klatt, no speechplayer, -D_FILE_OFFSET_BITS=64 -DN_PATH_HOME=4096.
# The data (assets/espeak-ng-data) is compiled separately, on a host, by scripts/build-espeak-data.sh.
cmake_minimum_required(VERSION 3.22)

project(cache_voice_library VERSION 0.0.1 LANGUAGES C)

set(CMAKE_C_STANDARD 11)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)
set(CMAKE_C_VISIBILITY_PRESET hidden)

set(ESPEAK_DIR ${CMAKE_CURRENT_SOURCE_DIR}/../third_party/espeak-ng)
if(NOT EXISTS ${ESPEAK_DIR}/CMakeLists.txt)
  message(FATAL_ERROR "espeak-ng submodule is not checked out (git submodule update --init packages/cache_voice/third_party/espeak-ng)")
endif()

# ucd-tools (case and character classes, static, PIC), the espeak-ng project's own CMake for it.
add_subdirectory(${ESPEAK_DIR}/src/ucd-tools ucd-tools EXCLUDE_FROM_ALL)

# config.h from espeak-ng's own template, with the libpiper options.
include(CheckSymbolExists)
check_symbol_exists(mkstemp "stdlib.h" HAVE_MKSTEMP)
function(cv_espeak_config)
  set(PROJECT_VERSION "1.52.0.1")
  set(USE_ASYNC 0)
  set(USE_KLATT 0)
  set(USE_LIBPCAUDIO 0)
  set(USE_LIBSONIC 0)
  set(USE_MBROLA 0)
  set(USE_SPEECHPLAYER 0)
  configure_file(${ESPEAK_DIR}/src/libespeak-ng/config.h.in ${CMAKE_CURRENT_BINARY_DIR}/espeak-config/config.h)
endfunction()
cv_espeak_config()

set(ES ${ESPEAK_DIR}/src/libespeak-ng)
# Shared library on Android and Linux; on Apple (iPhone) a static one that the app links in (ios/build-native.sh merges it with ucd)
# and that Dart finds with DynamicLibrary.process().
if(APPLE)
  set(CV_LIBRARY_TYPE STATIC)
else()
  set(CV_LIBRARY_TYPE SHARED)
endif()
add_library(cache_voice ${CV_LIBRARY_TYPE}
  cache_voice.c
  # espeak-ng's libespeak-ng/CMakeLists.txt list, with USE_ASYNC/MBROLA/KLATT/SPEECHPLAYER off
  ${ES}/common.c ${ES}/mnemonics.c ${ES}/error.c ${ES}/ieee80.c
  ${ES}/compiledata.c ${ES}/compiledict.c
  ${ES}/dictionary.c ${ES}/encoding.c ${ES}/intonation.c ${ES}/langopts.c ${ES}/numbers.c ${ES}/phoneme.c
  ${ES}/phonemelist.c ${ES}/readclause.c ${ES}/setlengths.c ${ES}/soundicon.c ${ES}/spect.c ${ES}/ssml.c
  ${ES}/synthdata.c ${ES}/synthesize.c ${ES}/tr_languages.c ${ES}/translate.c ${ES}/translateword.c
  ${ES}/voices.c ${ES}/wavegen.c ${ES}/speech.c ${ES}/espeak_api.c
)
target_include_directories(cache_voice PRIVATE
  ${CMAKE_CURRENT_BINARY_DIR}/espeak-config
  ${ESPEAK_DIR}/src/include
  ${ESPEAK_DIR}/src/include/compat
)
target_compile_definitions(cache_voice PRIVATE
  LIBESPEAK_NG_EXPORT=1
  # Only used when the data directory is not found; there is no installed copy to fall back to.
  "PATH_ESPEAK_DATA=\"/nonexistent/espeak-ng-data\""
  _FILE_OFFSET_BITS=64
  N_PATH_HOME=4096
)
target_compile_options(cache_voice PRIVATE -fwrapv)
target_link_libraries(cache_voice PRIVATE ucd m)
# Export only cv_* (cache_voice.map). Not for the static Apple library: it has no link step and the GNU option does not exist there.
if(APPLE)
  # The iOS SDK does not declare the endian.h helpers espeak-ng uses (le16toh and the like).
  target_compile_options(cache_voice PRIVATE -include ${CMAKE_CURRENT_SOURCE_DIR}/cv_apple_endian.h)
else()
  target_link_options(cache_voice PRIVATE "-Wl,--version-script=${CMAKE_CURRENT_SOURCE_DIR}/cache_voice.map")
  set_target_properties(cache_voice PROPERTIES LINK_DEPENDS ${CMAKE_CURRENT_SOURCE_DIR}/cache_voice.map)
endif()
