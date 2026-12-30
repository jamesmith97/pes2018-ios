# What the iOS build of the runtime needs on top of the common one, as
# cmake/andcmake/ios.cmakeroid.cmake is for Android. Included when CMAKE_SYSTEM_NAME is iOS.
#
# The iOS build compiles the Android layer's seam with PES17_IOS beside
# PES17_ANDROID (runtime/ios/README.md): the shared runtime takes its mobile
# paths, and runtime/ios/ stands in for JNI, AAudio and the NDK.
#
#   cmake -S . -B build-ios -G Ninja -DCMAKE_SYSTEM_NAME=iOS \
#         -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=16.1 \
#         -DPES17_VULKAN_INCLUDE=<MoltenVK>/include -DPES17_DIAGNOSTICS=OFF

target_compile_definitions(pes17 PRIVATE PES17_ANDROID=1 PES17_IOS=1)

# Vulkan headers only: MoltenVK is opened at run time (runtime/ios/driver.cpp).
if(NOT PES17_VULKAN_INCLUDE)
    message(FATAL_ERROR "iOS: set PES17_VULKAN_INCLUDE to a folder holding vulkan/vulkan.h (MoltenVK's include/)")
endif()
target_include_directories(pes17 PRIVATE "${PES17_VULKAN_INCLUDE}")

# Live Activities require a separately signed WidgetKit extension. Keep them
# opt-in: the baseline IPA deliberately ships without PlugIns so it can be
# installed with a single app provisioning profile.
option(PES17_IOS_LIVE_ACTIVITY "Build with the optional Live Activity framework" OFF)
if(PES17_IOS_LIVE_ACTIVITY)
    set(PES_LIVE_ACTIVITY_FRAMEWORK_DIR "" CACHE PATH "Directory containing PESLiveActivity.framework")
    if(NOT EXISTS "${PES_LIVE_ACTIVITY_FRAMEWORK_DIR}/PESLiveActivity.framework/Headers/PESLiveActivity-Swift.h")
        message(FATAL_ERROR "iOS: PESLiveActivity.framework must be built before enabling Live Activities")
    endif()
    target_compile_definitions(pes17 PRIVATE PES17_IOS_LIVE_ACTIVITY=1)
    target_include_directories(pes17 PRIVATE
        "${PES_LIVE_ACTIVITY_FRAMEWORK_DIR}"
        "${PES_LIVE_ACTIVITY_FRAMEWORK_DIR}/PESLiveActivity.framework/Headers")
    target_link_options(pes17 PRIVATE "-F${PES_LIVE_ACTIVITY_FRAMEWORK_DIR}")
endif()

# The same function-pointer loader as on Android (runtime/gpu/vulkan/loader.h).
file(GLOB PES17_VULKAN_SOURCES CONFIGURE_DEPENDS "${CMAKE_SOURCE_DIR}/runtime/gpu/vulkan/*.cpp")
set_source_files_properties(${PES17_VULKAN_SOURCES} PROPERTIES
    COMPILE_OPTIONS "-include;${CMAKE_SOURCE_DIR}/runtime/gpu/vulkan/loader.h")
target_compile_definitions(pes17 PRIVATE PES17_VULKAN_DYNAMIC=1 VK_USE_PLATFORM_METAL_EXT=1)

# Objective-C++ with ARC for the app shell.
file(GLOB PES17_IOS_OBJC CONFIGURE_DEPENDS "${CMAKE_SOURCE_DIR}/runtime/ios/*.mm")
set_source_files_properties(${PES17_IOS_OBJC} PROPERTIES COMPILE_OPTIONS "-fobjc-arc")

target_link_libraries(pes17 PRIVATE
    "-framework UIKit" "-framework Foundation" "-framework QuartzCore" "-framework Metal"
    "-framework GameController" "-framework UserNotifications" "-framework WebKit"
    "-framework AVFoundation" "-framework AudioToolbox"
    "-framework CoreAudio" "-framework CoreGraphics" "-framework Security"
    # FFmpeg's decode.c (the XMA decoder's host, third_party/ffmpeg-xenia) calls
    # iconv for subtitle text; Android's libc has it built in, iOS has libiconv.
    iconv
    # zlib (in the SDK): install/patches.cpp uses it to unzip dropped .zip patches.
    z)

# MoltenVK.framework is copied into the app's Frameworks/ after the build
# (.github/workflows/ios.yml); dlopen finds it through this.
target_link_options(pes17 PRIVATE "-Wl,-rpath,@executable_path/Frameworks")

# The oldest chip that can hold the game and is in use is the A12 (iPhone XS/XR, iPad 8), and it
# has LSE atomics: the recompiled lwarx/stwcx. are std::atomic compare-exchanges, one instruction
# with them. Not apple-a13, as it was: that lets the compiler use the SHA-3 instructions (eor3,
# bcax) for any vector xor, and an A12 stops on them (SIGILL) before the title's first frame.
option(PES17_IOS_A12 "Tune for the Apple A12 and later (LSE atomics)" ON)
if(PES17_IOS_A12)
    target_compile_options(ppc_recomp PRIVATE -mcpu=apple-a12)
    target_compile_options(pes17 PRIVATE -mcpu=apple-a12)
endif()

set(PES17_IOS_BUNDLE_ID "com.pes2018.recomp" CACHE STRING "The app's bundle identifier")
set(PES17_IOS_VERSION "1.0.0" CACHE STRING "The app's marketing version (developer patch baseline)")
set(PES17_IOS_BUILD_NUMBER "1" CACHE STRING "The app's build number")
# Include the uploaded launcher poster in the iOS app bundle's Resources.
set(PES17_IOS_LAUNCHER_POSTER
    "${CMAKE_SOURCE_DIR}/runtime/ios/21923050-BFD1-418F-9D89-1C07A63062E0.png")
if(EXISTS "${PES17_IOS_LAUNCHER_POSTER}")
    set_source_files_properties("${PES17_IOS_LAUNCHER_POSTER}"
        PROPERTIES MACOSX_PACKAGE_LOCATION Resources)
    target_sources(pes17 PRIVATE "${PES17_IOS_LAUNCHER_POSTER}")
else()
    message(FATAL_ERROR "iOS launcher poster is missing: ${PES17_IOS_LAUNCHER_POSTER}")
endif()

# The default list of mod-pack entries to skip (cpk_watch.cpp), copied into
# Documents/Mods/skip.txt at launch when the player has none there.
set(PES17_IOS_SKIP_LIST "${CMAKE_SOURCE_DIR}/runtime/ios/skip.txt")
set_source_files_properties("${PES17_IOS_SKIP_LIST}" PROPERTIES MACOSX_PACKAGE_LOCATION Resources)
target_sources(pes17 PRIVATE "${PES17_IOS_SKIP_LIST}")

set_target_properties(pes17 PROPERTIES
    OUTPUT_NAME "PES2018"
    MACOSX_BUNDLE TRUE
    MACOSX_BUNDLE_INFO_PLIST "${CMAKE_SOURCE_DIR}/cmake/ios/Info.plist.in"
    MACOSX_BUNDLE_GUI_IDENTIFIER "${PES17_IOS_BUNDLE_ID}"
    MACOSX_BUNDLE_BUNDLE_NAME "PES 2018"
    MACOSX_BUNDLE_BUNDLE_VERSION "${PES17_IOS_BUILD_NUMBER}"
    MACOSX_BUNDLE_SHORT_VERSION_STRING "${PES17_IOS_VERSION}")
