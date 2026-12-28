#pragma once

#ifdef __cplusplus
extern "C" {
#endif

#define SPEAK_CHANNEL_NUM         2
#define MIC_CHANNEL_NUM           1
#define DEFAULT_SAMPLE_RATE       48000
#define SPK_INTERVAL_MS           10
#define MIC_INTERVAL_MS           10
#define UAC_BIT_RESOLUTION        16
#define UAC_BYTES_PER_SAMPLE      2

#define IN_CTRL_CH_VALUE U32_TO_U8S_LE(AUDIO_CTRL_RW << AUDIO_FEATURE_UNIT_CTRL_MUTE_POS | AUDIO_CTRL_RW << AUDIO_FEATURE_UNIT_CTRL_VOLUME_POS)

#define INPUT_CTRL      IN_CTRL_CH_VALUE, IN_CTRL_CH_VALUE, IN_CTRL_CH_VALUE
#define MIC_CTRL        IN_CTRL_CH_VALUE, IN_CTRL_CH_VALUE

#define TUD_AUDIO_DESC_SPK_FEATURE_UNIT_N_CHANNEL_LEN   (6 + (SPEAK_CHANNEL_NUM + 1) * 4)
#define TUD_AUDIO_DESC_MIC_FEATURE_UNIT_N_CHANNEL_LEN   (6 + (MIC_CHANNEL_NUM + 1) * 4)
#define TUD_AUDIO_DESC_FEATURE_UNIT_N_CHANNEL(_length, _unitid, _srcid, _stridx, ...) \
  _length, TUSB_DESC_CS_INTERFACE, AUDIO_CS_AC_INTERFACE_FEATURE_UNIT, _unitid, _srcid, __VA_ARGS__, _stridx

#ifdef __cplusplus
}
#endif
