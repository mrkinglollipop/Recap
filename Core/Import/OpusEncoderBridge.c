#include <opus/opus.h>
// Fixed-arity bridge: Swift cannot call C variadic ctl. Keep opuslog and project settings unchanged.
int recap_opus_configure(OpusEncoder *encoder) {
    int status;
    #define SET(request) if ((status = opus_encoder_ctl(encoder, request)) != OPUS_OK) return status
    SET(OPUS_SET_BITRATE(32000)); SET(OPUS_SET_VBR(1)); SET(OPUS_SET_VBR_CONSTRAINT(0));
    SET(OPUS_SET_COMPLEXITY(3)); SET(OPUS_SET_SIGNAL(OPUS_SIGNAL_VOICE));
    SET(OPUS_SET_DTX(0)); SET(OPUS_SET_INBAND_FEC(0)); SET(OPUS_RESET_STATE);
    return OPUS_OK;
}
// Read-back for tests: out[0..8] = bitrate, VBR, VBR constraint, complexity, signal, DTX, in-band FEC, application, lookahead.
int recap_opus_read_settings(OpusEncoder *encoder, opus_int32 *out) {
    int status; opus_int32 value = 0;
    #define GET(slot, request) if ((status = opus_encoder_ctl(encoder, request(&value))) != OPUS_OK) return status; out[slot] = value
    GET(0, OPUS_GET_BITRATE); GET(1, OPUS_GET_VBR); GET(2, OPUS_GET_VBR_CONSTRAINT);
    GET(3, OPUS_GET_COMPLEXITY); GET(4, OPUS_GET_SIGNAL); GET(5, OPUS_GET_DTX);
    GET(6, OPUS_GET_INBAND_FEC); GET(7, OPUS_GET_APPLICATION); GET(8, OPUS_GET_LOOKAHEAD);
    return OPUS_OK;
}
int recap_opus_reset(OpusEncoder *encoder) { return opus_encoder_ctl(encoder, OPUS_RESET_STATE); }
#if DEBUG
#include <mach/mach.h>
uint64_t recap_import_footprint(void) {
    task_vm_info_data_t info; mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    return task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS ? info.phys_footprint : 0;
}
#endif
