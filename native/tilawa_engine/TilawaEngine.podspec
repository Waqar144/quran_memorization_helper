Pod::Spec.new do |s|
  s.name             = 'TilawaEngine'
  s.version          = '1.0.0'
  s.summary          = 'Native Tilawa recitation following engine and iOS audio capture.'
  s.homepage         = 'https://github.com/Waqar144/quran_rev_helper'
  s.license          = { :type => 'MIT' }
  s.author           = { 'Quran Revision Companion' => 'noreply@example.com' }
  s.source           = { :path => '.' }

  s.ios.deployment_target = '13.0'
  s.swift_version = '5.0'

  s.source_files = [
    'fbank.{h,cpp}',
    'vad.{h,cpp}',
    'manifest.{h,cpp}',
    'ort_runner.{h,cpp}',
    'word_verifier.{h,cpp}',
    'spsc_ring.h',
    'tilawa_engine.{h,cpp}',
    'third_party/dart/dart_api_dl.{h,c}',
    'third_party/dart/*.h',
    'third_party/dart/internal/*.h',
    'third_party/ort/*.h',
    'ios/TilawaAudio.swift',
  ]
  s.public_header_files = 'tilawa_engine.h'
  s.private_header_files = [
    'fbank.h',
    'vad.h',
    'manifest.h',
    'ort_runner.h',
    'word_verifier.h',
    'spsc_ring.h',
    'third_party/dart/*.h',
    'third_party/dart/internal/*.h',
    'third_party/ort/*.h',
  ]

  s.frameworks = 'AVFoundation'
  s.libraries = 'c++'

  s.dependency 'Flutter'
  s.dependency 'onnxruntime-c', '>= 1.18.0'

  s.pod_target_xcconfig = {
    'CLANG_CXX_LANGUAGE_STANDARD' => 'c++17',
    'CLANG_CXX_LIBRARY' => 'libc++',
    'OTHER_CPLUSPLUSFLAGS' => '-O3 -fvisibility=hidden',
    'OTHER_CFLAGS' => '-O3 -fvisibility=hidden',
    'HEADER_SEARCH_PATHS' => '"$(PODS_TARGET_SRCROOT)" "$(PODS_TARGET_SRCROOT)/third_party/dart" "$(PODS_TARGET_SRCROOT)/third_party/ort"',
    'DEFINES_MODULE' => 'YES',
  }
end
