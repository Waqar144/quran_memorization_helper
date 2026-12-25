cmake_minimum_required(VERSION 3.18)
project(tilawa_engine LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_C_STANDARD 11)

set(TILAWA_SOURCES
  fbank.cpp
  vad.cpp
  manifest.cpp
  ort_runner.cpp
  word_verifier.cpp
  tilawa_engine.cpp
  third_party/dart/dart_api_dl.c
)

if(ANDROID)
  list(APPEND TILAWA_SOURCES jni_bridge.cpp)
endif()

add_library(tilawa_engine SHARED ${TILAWA_SOURCES})

target_include_directories(tilawa_engine PRIVATE
  ${CMAKE_CURRENT_SOURCE_DIR}
  ${CMAKE_CURRENT_SOURCE_DIR}/third_party/dart
  ${CMAKE_CURRENT_SOURCE_DIR}/third_party/ort
)

target_compile_options(tilawa_engine PRIVATE
  $<$<COMPILE_LANGUAGE:CXX>:-O3 -Wall -Wextra -Wno-unused-parameter -fvisibility=hidden>
  $<$<COMPILE_LANGUAGE:C>:-O3 -fvisibility=hidden>
)

if(ANDROID)
  target_link_libraries(tilawa_engine PRIVATE log dl)
  # 16 KB ELF page alignment for Android 15+ Play Store compliance
  target_link_options(tilawa_engine PRIVATE -Wl,-z,max-page-size=16384)
else()
  find_package(Threads REQUIRED)
  target_link_libraries(tilawa_engine PRIVATE Threads::Threads dl m)
endif()

option(TILAWA_BUILD_TESTS "Build Linux host C++ tests" OFF)
if(TILAWA_BUILD_TESTS AND NOT ANDROID)
  add_executable(tilawa_engine_test tests/tilawa_engine_test.cpp fbank.cpp)
  target_include_directories(tilawa_engine_test PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}
    ${CMAKE_CURRENT_SOURCE_DIR}/third_party/ort
  )
  target_link_libraries(tilawa_engine_test PRIVATE tilawa_engine Threads::Threads dl m)
  target_compile_options(tilawa_engine_test PRIVATE -O2 -Wall -Wextra)

  add_executable(word_verifier_test tests/word_verifier_test.cpp word_verifier.cpp)
  target_include_directories(word_verifier_test PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}
    ${CMAKE_CURRENT_SOURCE_DIR}/third_party/ort
  )
  target_link_libraries(word_verifier_test PRIVATE Threads::Threads dl m)
  target_compile_options(word_verifier_test PRIVATE -O2 -Wall -Wextra -Wno-unused-parameter)

  add_executable(word_verifier_corpus_test tests/word_verifier_corpus_test.cpp word_verifier.cpp)
  target_include_directories(word_verifier_corpus_test PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}
    ${CMAKE_CURRENT_SOURCE_DIR}/third_party/ort
  )
  target_link_libraries(word_verifier_corpus_test PRIVATE Threads::Threads dl m)
  target_compile_options(word_verifier_corpus_test PRIVATE -O2 -Wall -Wextra -Wno-unused-parameter)
endif()
