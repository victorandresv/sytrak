# libopenemu_rpcs3.dylib: the RPCS3 core without its window
# The few pieces of RPCS3's frontend the emulator itself calls
set(RPCS3_APP ${CMAKE_SOURCE_DIR}/rpcs3)
add_library(openemu_rpcs3 SHARED rp_embed.cpp rp_pad.cpp rp_layer.mm
    ${RPCS3_APP}/Input/ps_move_config.cpp
    ${RPCS3_APP}/Input/ps_move_tracker.cpp
    ${RPCS3_APP}/Input/product_info.cpp
    ${RPCS3_APP}/Input/blob_detector.cpp
    ${RPCS3_APP}/rpcs3_version.cpp)
target_include_directories(openemu_rpcs3 PRIVATE ${RPCS3_APP})

set_source_files_properties(rp_layer.mm PROPERTIES COMPILE_OPTIONS "-fobjc-arc")

target_link_libraries(openemu_rpcs3
    PRIVATE
        rpcs3_emu
        3rdparty::fusion
        "-framework AppKit"
        "-framework IOKit"
        "-framework IOSurface"
        "-framework Metal"
        "-framework QuartzCore"
        "-framework Foundation"
        iconv)

# Only the C API leaves the library. The host process carries its own glslang and friends, and dyld would
# otherwise mix both copies' C++ symbols (crash in glslang while compiling shaders).
target_link_options(openemu_rpcs3 PRIVATE "-Wl,-exported_symbols_list,${CMAKE_CURRENT_SOURCE_DIR}/exports.txt")
set_target_properties(openemu_rpcs3 PROPERTIES LINK_DEPENDS ${CMAKE_CURRENT_SOURCE_DIR}/exports.txt)
