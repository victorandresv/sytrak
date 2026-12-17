# OpenEmuCC: Cemu without its GUI, built as a dylib. Pulled in through Cemu's src/CMakeLists.txt (CEMU_EMBED_DIR).
add_library(cemu_embed SHARED cemu_embed.cpp)
cemu_use_precompiled_header(cemu_embed)
target_include_directories(cemu_embed PRIVATE ${CMAKE_CURRENT_SOURCE_DIR})
target_link_libraries(cemu_embed PRIVATE
	CemuAudio
	CemuCafe
	CemuCommon
	CemuComponents
	CemuConfig
	CemuGui
	CemuInput
	CemuUtil
	CemuResource
	"-framework Foundation"
	"-framework AppKit"
	"-framework Metal"
	"-framework QuartzCore"
)
set_target_properties(cemu_embed PROPERTIES OUTPUT_NAME cemu_embed CXX_VISIBILITY_PRESET default)
