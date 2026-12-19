# OpenEmuCC: libxenia_embed.dylib, Xenia Edge without its GUI. Pulled in by the
# patched root CMakeLists.txt when XENIA_EMBED_DIR is set.
add_library(xenia_embed SHARED ${CMAKE_CURRENT_LIST_DIR}/xe_embed.cpp)

target_compile_definitions(xenia_embed PRIVATE
  XBYAK_NO_OP_NAMES
  XBYAK_ENABLE_OMITTED_OPERAND
)
target_link_libraries(xenia_embed PRIVATE
  xenia-apu
  xenia-apu-nop
  xenia-base
  xenia-core
  xenia-cpu
  xenia-cpu-backend-a64
  xenia-gpu
  xenia-gpu-metal
  xenia-gpu-null
  xenia-hid
  xenia-hid-nop
  xenia-kernel
  xenia-patcher
  xenia-ui
  xenia-ui-metal
  xenia-vfs
  capstone
  fmt
  discord-rpc
  imgui
  libavcodec
  libavutil
  mspack
  snappy
  xxhash
)
# Only the C API leaves the library; everything unused is stripped.
target_link_options(xenia_embed PRIVATE
  "-Wl,-exported_symbol,_xe_embed_*"
  "-Wl,-dead_strip"
)
xe_target_defaults(xenia_embed)
