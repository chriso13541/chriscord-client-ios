#include "opus.h"
#include "opus_tuning.h"

int chriscord_opus_tune(OpusEncoder *enc, int fec, int loss_percent) {
    if (!enc) return OPUS_BAD_ARG;
    int r = opus_encoder_ctl(enc, OPUS_SET_INBAND_FEC(fec));
    if (r != OPUS_OK) return r;
    return opus_encoder_ctl(enc, OPUS_SET_PACKET_LOSS_PERC(loss_percent));
}
