#ifdef __ANDROID__

#include <jni.h>
#include <stdint.h>

#include "tilawa_engine.h"

extern "C" {

// Zero-copy push from Android AudioRecord DirectByteBuffer into C++ SPSC ring buffer.
JNIEXPORT jint JNICALL
Java_com_wqar_quran_1mem_1helper_AudioCapture_nativePushPcm16(
    JNIEnv* env,
    jobject /* thiz */,
    jlong engine_handle,
    jobject direct_buffer,
    jint sample_count) {
  if (engine_handle == 0 || !direct_buffer || sample_count <= 0) {
    return 0;
  }
  auto* pcm = static_cast<const int16_t*>(env->GetDirectBufferAddress(direct_buffer));
  if (!pcm) return 0;
  auto* engine = reinterpret_cast<TilawaEngine*>(static_cast<intptr_t>(engine_handle));
  return static_cast<jint>(tilawa_engine_push_pcm16(engine, pcm, static_cast<int32_t>(sample_count)));
}

}  // extern "C"

#endif  // __ANDROID__
