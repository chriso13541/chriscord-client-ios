#ifndef CHRISCORD_OPUS_TUNING_H
#define CHRISCORD_OPUS_TUNING_H

// Declared here without opus.h, so Swift sees the encoder as the same
// OpaquePointer Copus gives it. (Skipped when opus.h came first.)
#ifndef OPUS_H
typedef struct OpusEncoder OpusEncoder;
#endif

/// Turns in-band forward error correction on or off (fec 1/0) and says how
/// much packet loss to expect (0–100 %), which decides how much of each
/// packet goes on the copy of the one before it. OPUS_OK (0) or an Opus error.
int chriscord_opus_tune(OpusEncoder *enc, int fec, int loss_percent);

#endif
