# Included through -DCMAKE_PROJECT_dolphin-emu_INCLUDE=...: adds libdolphin_oe.dylib to Dolphin's own
# build, once all Dolphin targets exist, so Dolphin's CMake files stay untouched.
set(OE_BRIDGE_DIR "${CMAKE_CURRENT_LIST_DIR}" CACHE INTERNAL "")
function(oe_define_bridge)
  add_library(dolphin_oe SHARED ${OE_BRIDGE_DIR}/oe_dolphin.cpp)
  target_include_directories(dolphin_oe PRIVATE ${CMAKE_SOURCE_DIR}/Source/Core)
  target_link_libraries(dolphin_oe PRIVATE core uicommon videocommon inputcommon audiocommon fmt::fmt)
  set_target_properties(dolphin_oe PROPERTIES PREFIX "lib" CXX_STANDARD 23)
  target_link_options(dolphin_oe PRIVATE -Wl,-dead_strip)
endfunction()
cmake_language(DEFER DIRECTORY "${CMAKE_SOURCE_DIR}" CALL oe_define_bridge)
