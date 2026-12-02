#include <jni.h>
#include <stdint.h>

extern int32_t phira_start_server(
    const char *data_dir,
    const char *ca_bundle,
    uint16_t preferred_port,
    uint32_t workers,
    uint32_t chunks
);

JNIEXPORT jint JNICALL
Java_com_phira_downloader_MainActivity_nativeStartServer(
    JNIEnv *env,
    jclass cls,
    jstring jDataDir,
    jstring jCaBundle,
    jint port,
    jint workers,
    jint chunks
) {
    (void)cls;
    if (jDataDir == NULL) return -2;

    const char *data_dir = (*env)->GetStringUTFChars(env, jDataDir, NULL);
    if (data_dir == NULL) return -3;

    const char *ca_bundle = NULL;
    if (jCaBundle != NULL) {
        ca_bundle = (*env)->GetStringUTFChars(env, jCaBundle, NULL);
    }

    int32_t bound_port = phira_start_server(
        data_dir,
        ca_bundle,
        (uint16_t)(port > 0 && port <= 65535 ? port : 0),
        (uint32_t)(workers > 0 ? workers : 4),
        (uint32_t)(chunks > 0 ? chunks : 4)
    );

    if (ca_bundle != NULL) {
        (*env)->ReleaseStringUTFChars(env, jCaBundle, ca_bundle);
    }
    (*env)->ReleaseStringUTFChars(env, jDataDir, data_dir);
    return (jint)bound_port;
}
