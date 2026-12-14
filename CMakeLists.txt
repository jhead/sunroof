cmake_minimum_required(VERSION 3.21)
project(Sunroof LANGUAGES C OBJC OBJCXX)
set(CMAKE_OBJCXX_STANDARD 17)

set(BUILD_SHARED_LIBS OFF CACHE BOOL "" FORCE)
set(OPENSSL_USE_STATIC_LIBS TRUE)
find_package(OpenSSL REQUIRED)
find_file(OPUS_ARCHIVE libopus.a HINTS "${OPUS_ROOT}/lib" REQUIRED)
find_path(OPUS_INCLUDE opus/opus_multistream.h HINTS "${OPUS_ROOT}/include" REQUIRED)
add_subdirectory(Vendor/moonlight-common-c)
set(icon "${CMAKE_CURRENT_BINARY_DIR}/Sunroof.icns")
set(iconset "${CMAKE_CURRENT_BINARY_DIR}/Sunroof.iconset")
add_custom_command(OUTPUT "${icon}"
    COMMAND xcrun swift -module-cache-path "${CMAKE_CURRENT_BINARY_DIR}/swift-module-cache"
        "${CMAKE_CURRENT_SOURCE_DIR}/scripts/render-icon.swift" "${CMAKE_CURRENT_SOURCE_DIR}/Resources/Sunroof.svg" "${iconset}"
    COMMAND iconutil -c icns "${iconset}" -o "${icon}"
    DEPENDS Resources/Sunroof.svg scripts/render-icon.swift
    VERBATIM)
set_source_files_properties("${icon}" PROPERTIES MACOSX_PACKAGE_LOCATION Resources)
add_executable(Sunroof MACOSX_BUNDLE
    Sources/App.mm Sources/DesktopView.mm Sources/Session.mm Sources/Host.mm Sources/Media.mm "${icon}")
set_target_properties(Sunroof PROPERTIES MACOSX_BUNDLE_INFO_PLIST "${CMAKE_CURRENT_SOURCE_DIR}/Info.plist")
target_compile_options(Sunroof PRIVATE -fobjc-arc -Wall -Wextra -Wno-unused-parameter)
target_include_directories(Sunroof PRIVATE "${OPUS_INCLUDE}")
target_link_libraries(Sunroof PRIVATE moonlight-common-c OpenSSL::Crypto "${OPUS_ARCHIVE}"
    "-framework AppKit" "-framework Foundation" "-framework CoreMedia" "-framework AVFoundation"
    "-framework CoreGraphics" "-framework QuartzCore" "-framework Security" "-framework AudioToolbox" "-framework ServiceManagement")
