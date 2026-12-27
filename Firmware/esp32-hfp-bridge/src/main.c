#include <stdint.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <errno.h>

#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "freertos/ringbuf.h"
#include "freertos/semphr.h"

#include "nvs.h"
#include "nvs_flash.h"
#include "esp_log.h"
#include "esp_event.h"
#include "esp_netif.h"
#include "esp_wifi.h"
#include "esp_coexist.h"
#include "mdns.h"

#include "lwip/sockets.h"
#include "lwip/netdb.h"

#include "esp_bt.h"
#include "esp_bt_main.h"
#include "esp_gap_bt_api.h"
#include "esp_hf_client_api.h"

#include "wifi_secrets.h"

static const char *TAG = "remote-voice";

#define BT_DEVICE_NAME        "remote-voice"
#define TCP_PORT              27189
#define UDP_PORT              27190
#define FRAME_MAGIC_0         0xAA
#define FRAME_MAGIC_1         0x55
#define FRAME_TYPE_DOWNLINK   0x01
#define FRAME_TYPE_UPLINK     0x02
#define FRAME_TYPE_STATUS     0x03
#define FRAME_TYPE_COMMAND    0x04
#define FRAME_TYPE_UDP_HELLO  0x05
#define FRAME_TYPE_DIAG_REQ   0x06
#define FRAME_TYPE_TONE_TEST  0x07

#define CMD_ANSWER_CALL       0x01
#define CMD_HANGUP_CALL       0x02
#define CMD_QUERY_STATUS      0x03
#define CMD_REPAIR_DISCOVER   0x04

#define MAX_PAYLOAD_LEN       2048
#define RINGBUF_SIZE          16384
#define UPLINK_BUF_SIZE       16384
#define MAX_UPLINK_QUEUE      9600  // ~300ms @ 16kHz
#define TRIM_UPLINK_TARGET    4800  // ~150ms @ 16kHz

// Standard IMA/DVI-ADPCM tables (shared identically with iOS VoiceBridgeClient.swift)
static const int8_t k_adpcm_index_table[16] = {
    -1, -1, -1, -1, 2, 4, 6, 8,
    -1, -1, -1, -1, 2, 4, 6, 8
};

static const int16_t k_adpcm_step_table[89] = {
        7,     8,     9,    10,    11,    12,    13,    14,    16,    17,
       19,    21,    23,    25,    28,    31,    34,    37,    41,    45,
       50,    55,    60,    66,    73,    80,    88,    97,   107,   118,
      130,   143,   157,   173,   190,   209,   230,   253,   279,   307,
      337,   371,   408,   449,   494,   544,   598,   658,   724,   796,
      876,   963,  1060,  1166,  1282,  1411,  1552,  1707,  1878,  2066,
     2272,  2499,  2749,  3024,  3327,  3660,  4026,  4428,  4871,  5358,
     5894,  6484,  7132,  7845,  8630,  9493, 10442, 11487, 12635, 13899,
    15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767
};

typedef struct {
    int32_t predictor;
    int32_t step_index;
} adpcm_state_t;

static adpcm_state_t s_enc_state = {0, 0};

// Encodes `sample_count` Int16 LE samples into `out`.
// Format: [sample0_lo, sample0_hi, step_index, odd_flag] + packed 4-bit nibbles (low first).
// Returns total encoded byte length (4 + (sample_count - 1 + 1) / 2).
static size_t adpcm_encode_block(const int16_t *samples, size_t sample_count, uint8_t *out, adpcm_state_t *state) {
    if (sample_count == 0) return 0;
    int32_t pred = samples[0];
    int32_t idx = state->step_index;
    if (idx < 0) idx = 0;
    if (idx > 88) idx = 88;

    size_t nibbles = sample_count - 1;
    out[0] = (uint8_t)(pred & 0xFF);
    out[1] = (uint8_t)((pred >> 8) & 0xFF);
    out[2] = (uint8_t)idx;
    out[3] = (uint8_t)(nibbles & 1);

    size_t out_pos = 4;
    uint8_t pending = 0;
    for (size_t i = 1; i < sample_count; i++) {
        int32_t diff = (int32_t)samples[i] - pred;
        uint8_t code = 0;
        if (diff < 0) {
            code = 8;
            diff = -diff;
        }
        int32_t step = k_adpcm_step_table[idx];
        int32_t vpdiff = step >> 3;
        if (diff >= step) {
            code |= 4;
            diff -= step;
            vpdiff += step;
        }
        step >>= 1;
        if (diff >= step) {
            code |= 2;
            diff -= step;
            vpdiff += step;
        }
        step >>= 1;
        if (diff >= step) {
            code |= 1;
            vpdiff += step;
        }
        if (code & 8) pred -= vpdiff;
        else pred += vpdiff;
        if (pred > 32767) pred = 32767;
        if (pred < -32768) pred = -32768;

        idx += k_adpcm_index_table[code];
        if (idx < 0) idx = 0;
        if (idx > 88) idx = 88;

        if (((i - 1) & 1) == 0) {
            pending = code & 0x0F;
        } else {
            out[out_pos++] = (uint8_t)(pending | ((code & 0x0F) << 4));
        }
    }
    if (nibbles & 1) {
        out[out_pos++] = pending;
    }

    state->predictor = pred;
    state->step_index = idx;
    return out_pos;
}

static size_t adpcm_decode_block(const uint8_t *in, size_t in_len, int16_t *out, size_t max_samples) {
    if (in_len < 4 || max_samples == 0) return 0;
    int32_t pred = (int16_t)((uint16_t)in[0] | ((uint16_t)in[1] << 8));
    int32_t idx = in[2];
    if (idx > 88) idx = 88;
    uint8_t odd_flag = in[3] & 1;

    size_t data_bytes = in_len - 4;
    size_t nibbles = (data_bytes * 2 > odd_flag) ? (data_bytes * 2 - odd_flag) : 0;
    size_t count = 1 + nibbles;
    if (count > max_samples) count = max_samples;

    out[0] = (int16_t)pred;
    for (size_t k = 0; k + 1 < count; k++) {
        uint8_t byte = in[4 + (k >> 1)];
        uint8_t code = (k & 1) ? ((byte >> 4) & 0x0F) : (byte & 0x0F);

        int32_t step = k_adpcm_step_table[idx];
        int32_t vpdiff = step >> 3;
        if (code & 4) vpdiff += step;
        if (code & 2) vpdiff += (step >> 1);
        if (code & 1) vpdiff += (step >> 2);

        if (code & 8) pred -= vpdiff;
        else pred += vpdiff;
        if (pred > 32767) pred = 32767;
        if (pred < -32768) pred = -32768;

        idx += k_adpcm_index_table[code];
        if (idx < 0) idx = 0;
        if (idx > 88) idx = 88;

        out[k + 1] = (int16_t)pred;
    }
    return count;
}

static RingbufHandle_t s_downlink_rb = NULL;
static uint8_t s_uplink_buf[UPLINK_BUF_SIZE];
static size_t s_uplink_rd = 0;
static size_t s_uplink_wr = 0;
static size_t s_uplink_cnt = 0;
static bool s_uplink_primed = false;
static volatile int s_outgoing_budget = 0;
static portMUX_TYPE s_uplink_mux = portMUX_INITIALIZER_UNLOCKED;

static volatile uint32_t s_stat_dl_in = 0;
static volatile uint32_t s_stat_udp_tx = 0;
static volatile uint32_t s_stat_ul_udp_rx = 0;
static volatile uint32_t s_stat_bt_out_ok = 0;
static volatile uint32_t s_stat_bt_out_empty = 0;
static volatile int32_t  s_stat_ul_peak = 0;
static volatile uint8_t  s_last_audio_state = 0;
static volatile uint32_t s_last_bt_out_len = 0;
static volatile int32_t  s_stat_ul_peak_max = 0;
static volatile uint16_t s_sync_conn_hdl = 0;
static volatile uint32_t s_pkt_tx_tot = 0;
static volatile uint32_t s_pkt_tx_disc = 0;
static volatile uint32_t s_pkt_rx_tot = 0;
static volatile int      s_tone_frames_left = 0;
static uint32_t          s_tone_phase = 0;

static const int16_t k_sine32[32] = {
         0,   3121,   6123,   8889,  11314,  13303,  14782,  15693,
     16000,  15693,  14782,  13303,  11314,   8889,   6123,   3121,
         0,  -3121,  -6123,  -8889, -11314, -13303, -14782, -15693,
    -16000, -15693, -14782, -13303, -11314,  -8889,  -6123,  -3121
};

static SemaphoreHandle_t s_sock_mutex = NULL;
static volatile int s_client_sock = -1;
static bool s_mdns_started = false;

static SemaphoreHandle_t s_udp_mutex = NULL;
static volatile int s_udp_sock = -1;
static struct sockaddr_in s_udp_peer = {0};
static volatile bool s_has_udp_peer = false;
static uint16_t s_udp_tx_seq = 0;

static volatile bool s_bt_connected = false;
static volatile uint8_t s_audio_state = 0; // 0=none, 1=8kHz CVSD, 2=16kHz mSBC
static volatile uint8_t s_call_state = 0;  // 0=idle, 1=active
static volatile uint8_t s_call_setup = 0;  // 0=none, 1=incoming, 2=outgoing, 3=alerting
static volatile bool s_status_dirty = true;
static char s_caller_number[32] = {0};
static esp_bd_addr_t s_peer_bda = {0};
static bool s_has_peer_bda = false;

static void save_peer_bda_nvs(const esp_bd_addr_t bda) {
    nvs_handle_t h;
    if (nvs_open("hfp_cfg", NVS_READWRITE, &h) == ESP_OK) {
        nvs_set_blob(h, "peer_bda", bda, ESP_BD_ADDR_LEN);
        nvs_commit(h);
        nvs_close(h);
    }
}

static bool load_peer_bda_nvs(esp_bd_addr_t out_bda) {
    nvs_handle_t h;
    size_t len = ESP_BD_ADDR_LEN;
    bool ok = false;
    if (nvs_open("hfp_cfg", NVS_READONLY, &h) == ESP_OK) {
        if (nvs_get_blob(h, "peer_bda", out_bda, &len) == ESP_OK && len == ESP_BD_ADDR_LEN) {
            ok = true;
        }
        nvs_close(h);
    }
    return ok;
}

static void flush_uplink_buf(void) {
    taskENTER_CRITICAL(&s_uplink_mux);
    s_uplink_rd = 0;
    s_uplink_wr = 0;
    s_uplink_cnt = 0;
    s_uplink_primed = false;
    s_outgoing_budget = 0;
    taskEXIT_CRITICAL(&s_uplink_mux);
}

static void reset_audio_stats(void) {
    s_stat_dl_in = 0;
    s_stat_udp_tx = 0;
    s_stat_ul_udp_rx = 0;
    s_stat_bt_out_ok = 0;
    s_stat_bt_out_empty = 0;
    s_stat_ul_peak = 0;
    s_stat_ul_peak_max = 0;
    s_last_bt_out_len = 0;
    s_pkt_tx_tot = 0;
    s_pkt_tx_disc = 0;
    s_pkt_rx_tot = 0;
}

static void flush_ringbuffer(RingbufHandle_t rb) {
    if (!rb) return;
    size_t len = 0;
    void *item = NULL;
    while ((item = xRingbufferReceiveUpTo(rb, &len, 0, 1024)) != NULL) {
        vRingbufferReturnItem(rb, item);
    }
}

static int send_all(int sock, const uint8_t *data, size_t len) {
    size_t sent = 0;
    while (sent < len) {
        int r = send(sock, data + sent, len - sent, 0);
        if (r <= 0) {
            return -1;
        }
        sent += (size_t)r;
    }
    return 0;
}

static void tcp_send_frame(uint8_t type, uint8_t flags, const uint8_t *payload, uint16_t len) {
    if (len > MAX_PAYLOAD_LEN) return;

    static uint8_t pkt[7 + MAX_PAYLOAD_LEN];
    pkt[0] = FRAME_MAGIC_0;
    pkt[1] = FRAME_MAGIC_1;
    pkt[2] = type;
    pkt[3] = flags;
    pkt[4] = (uint8_t)(len & 0xFF);
    pkt[5] = (uint8_t)((len >> 8) & 0xFF);

    uint8_t csum = type ^ flags ^ pkt[4] ^ pkt[5];
    for (uint16_t i = 0; i < len; i++) {
        pkt[6 + i] = payload[i];
        csum ^= payload[i];
    }
    pkt[6 + len] = csum;

    if (xSemaphoreTake(s_sock_mutex, pdMS_TO_TICKS(50)) == pdTRUE) {
        int sock = s_client_sock;
        if (sock >= 0) {
            if (send_all(sock, pkt, (size_t)(7 + len)) < 0) {
                close(sock);
                s_client_sock = -1;
            }
        }
        xSemaphoreGive(s_sock_mutex);
    }
}

static void send_status_frame(void) {
    char json[192];
    int n = snprintf(
        json, sizeof(json),
        "{\"bt\":%d,\"audio\":%u,\"call\":%u,\"setup\":%u,\"num\":\"%s\"}",
        s_bt_connected ? 1 : 0,
        (unsigned)s_audio_state,
        (unsigned)s_call_state,
        (unsigned)s_call_setup,
        s_caller_number
    );
    if (n > 0) {
        if (n >= (int)sizeof(json)) n = (int)sizeof(json) - 1;
        tcp_send_frame(FRAME_TYPE_STATUS, 0, (const uint8_t *)json, (uint16_t)n);
    }
}

static void push_uplink_pcm(const uint8_t *pcm, size_t len) {
    if (!pcm || len == 0) return;
    if (len > UPLINK_BUF_SIZE) {
        pcm += (len - UPLINK_BUF_SIZE);
        len = UPLINK_BUF_SIZE;
    }
    taskENTER_CRITICAL(&s_uplink_mux);
    if (s_uplink_cnt + len > MAX_UPLINK_QUEUE) {
        size_t target_keep = (len < TRIM_UPLINK_TARGET) ? (TRIM_UPLINK_TARGET - len) : 0;
        if (s_uplink_cnt > target_keep) {
            size_t drop = s_uplink_cnt - target_keep;
            s_uplink_rd = (s_uplink_rd + drop) % UPLINK_BUF_SIZE;
            s_uplink_cnt -= drop;
        }
    }
    size_t first = UPLINK_BUF_SIZE - s_uplink_wr;
    if (first > len) first = len;
    memcpy(s_uplink_buf + s_uplink_wr, pcm, first);
    if (len > first) {
        memcpy(s_uplink_buf, pcm + first, len - first);
    }
    s_uplink_wr = (s_uplink_wr + len) % UPLINK_BUF_SIZE;
    s_uplink_cnt += len;
    taskEXIT_CRITICAL(&s_uplink_mux);
}

// MARK: - Bluetooth HFP Callbacks (exact 1:1 SCO clock lock)

static void bt_hf_incoming_cb(const uint8_t *buf, uint32_t len) {
    if (!buf || len == 0 || !s_downlink_rb) return;
    s_stat_dl_in++;
    if (xRingbufferSend(s_downlink_rb, buf, len, 0) != pdTRUE) {
        size_t dropped = 0;
        void *old = xRingbufferReceiveUpTo(s_downlink_rb, &dropped, 0, len);
        if (old) {
            vRingbufferReturnItem(s_downlink_rb, old);
        }
        xRingbufferSend(s_downlink_rb, buf, len, 0);
    }
    // Strict 1:1 SCO clock pull (or 2 to smoothly catch up after a Wi-Fi burst); never flood zeros
    taskENTER_CRITICAL(&s_uplink_mux);
    s_outgoing_budget = (s_uplink_cnt > 4800) ? 2 : 1;
    taskEXIT_CRITICAL(&s_uplink_mux);
    esp_hf_client_outgoing_data_ready();
}

static uint32_t bt_hf_outgoing_cb(uint8_t *buf, uint32_t len) {
    if (!buf || len == 0) return 0;
    s_last_bt_out_len = len;
    size_t prebuf = (s_audio_state == 2) ? 3200 : 1600; // ~100ms pre-buffer for Wi-Fi+BT coexistence

    taskENTER_CRITICAL(&s_uplink_mux);
    if (s_outgoing_budget <= 0) {
        taskEXIT_CRITICAL(&s_uplink_mux);
        return 0;
    }
    if (s_tone_frames_left > 0) {
        s_tone_frames_left--;
        s_outgoing_budget--;
        s_stat_bt_out_ok++;
        taskEXIT_CRITICAL(&s_uplink_mux);

        int16_t *pcm = (int16_t *)buf;
        uint32_t samples = len / 2;
        uint32_t step = (s_audio_state == 2) ? 1 : 2; // 500 Hz tone
        for (uint32_t i = 0; i < samples; i++) {
            pcm[i] = k_sine32[s_tone_phase & 31];
            s_tone_phase += step;
        }
        return len;
    }
    if (!s_uplink_primed && s_uplink_cnt >= prebuf) {
        s_uplink_primed = true;
    }
    if (s_uplink_primed && s_uplink_cnt >= len) {
        size_t first = UPLINK_BUF_SIZE - s_uplink_rd;
        if (first > len) first = len;
        memcpy(buf, s_uplink_buf + s_uplink_rd, first);
        if (len > first) {
            memcpy(buf + first, s_uplink_buf, len - first);
        }
        s_uplink_rd = (s_uplink_rd + len) % UPLINK_BUF_SIZE;
        s_uplink_cnt -= len;
        s_outgoing_budget--;
        s_stat_bt_out_ok++;
        taskEXIT_CRITICAL(&s_uplink_mux);
        return len;
    }

    // Not primed or underrun: emit exactly ONE silent frame and zero the budget so
    // bta_hf_client_sco.c exits its while(true) loop immediately while keeping mSBC H2 TX locked 1:1.
    s_uplink_primed = false;
    s_outgoing_budget = 0;
    s_stat_bt_out_empty++;
    taskEXIT_CRITICAL(&s_uplink_mux);
    memset(buf, 0, len);
    return len;
}

static void bt_app_gap_cb(esp_bt_gap_cb_event_t event, esp_bt_gap_cb_param_t *param) {
    if (event == ESP_BT_GAP_CFM_REQ_EVT) {
        esp_bt_gap_ssp_confirm_reply(param->cfm_req.bda, true);
    }
}

static void bt_hf_client_cb(esp_hf_client_cb_event_t event, esp_hf_client_cb_param_t *param) {
    switch (event) {
        case ESP_HF_CLIENT_CONNECTION_STATE_EVT:
            if (param->conn_stat.state == ESP_HF_CLIENT_CONNECTION_STATE_SLC_CONNECTED) {
                s_bt_connected = true;
                memcpy(s_peer_bda, param->conn_stat.remote_bda, ESP_BD_ADDR_LEN);
                s_has_peer_bda = true;
                save_peer_bda_nvs(s_peer_bda);
                esp_bt_gap_set_scan_mode(ESP_BT_CONNECTABLE, ESP_BT_NON_DISCOVERABLE);
                esp_hf_client_volume_update(ESP_HF_VOLUME_CONTROL_TARGET_MIC, 15);
                esp_hf_client_volume_update(ESP_HF_VOLUME_CONTROL_TARGET_SPK, 15);
                s_status_dirty = true;
                ESP_LOGI(TAG, "BT HFP connected");
            } else if (param->conn_stat.state == ESP_HF_CLIENT_CONNECTION_STATE_DISCONNECTED) {
                s_bt_connected = false;
                s_audio_state = 0;
                s_call_state = 0;
                s_call_setup = 0;
                s_caller_number[0] = '\0';
                flush_ringbuffer(s_downlink_rb);
                flush_uplink_buf();
                s_enc_state.predictor = 0;
                s_enc_state.step_index = 0;
                esp_bt_gap_set_scan_mode(ESP_BT_CONNECTABLE, ESP_BT_GENERAL_DISCOVERABLE);
                esp_coex_preference_set(ESP_COEX_PREFER_BALANCE);
                s_status_dirty = true;
                ESP_LOGI(TAG, "BT HFP disconnected");
            }
            break;

        case ESP_HF_CLIENT_AUDIO_STATE_EVT:
            if (param->audio_stat.state == ESP_HF_CLIENT_AUDIO_STATE_CONNECTED_MSBC) {
                s_audio_state = 2;
                s_last_audio_state = 2;
                s_sync_conn_hdl = param->audio_stat.sync_conn_handle;
                reset_audio_stats();
                esp_coex_preference_set(ESP_COEX_PREFER_WIFI);
                esp_hf_client_volume_update(ESP_HF_VOLUME_CONTROL_TARGET_MIC, 15);
                esp_hf_client_volume_update(ESP_HF_VOLUME_CONTROL_TARGET_SPK, 15);
            } else if (param->audio_stat.state == ESP_HF_CLIENT_AUDIO_STATE_CONNECTED) {
                s_audio_state = 1;
                s_last_audio_state = 1;
                s_sync_conn_hdl = param->audio_stat.sync_conn_handle;
                reset_audio_stats();
                esp_coex_preference_set(ESP_COEX_PREFER_WIFI);
                esp_hf_client_volume_update(ESP_HF_VOLUME_CONTROL_TARGET_MIC, 15);
                esp_hf_client_volume_update(ESP_HF_VOLUME_CONTROL_TARGET_SPK, 15);
            } else {
                s_audio_state = 0;
                s_sync_conn_hdl = 0;
                s_tone_frames_left = 0;
                esp_coex_preference_set(ESP_COEX_PREFER_BALANCE);
            }
            flush_ringbuffer(s_downlink_rb);
            flush_uplink_buf();
            s_enc_state.predictor = 0;
            s_enc_state.step_index = 0;
            s_status_dirty = true;
            ESP_LOGI(TAG, "BT audio state=%u", (unsigned)s_audio_state);
            break;

        case ESP_HF_CLIENT_PKT_STAT_NUMS_GET_EVT:
            s_pkt_rx_tot  = param->pkt_nums.rx_total;
            s_pkt_tx_tot  = param->pkt_nums.tx_total;
            s_pkt_tx_disc = param->pkt_nums.tx_discarded;
            break;

        case ESP_HF_CLIENT_CIND_CALL_EVT:
            s_call_state = (param->call.status == ESP_HF_CALL_STATUS_CALL_IN_PROGRESS) ? 1 : 0;
            if (s_call_state == 0 && s_call_setup == 0) {
                s_caller_number[0] = '\0';
            }
            s_status_dirty = true;
            break;

        case ESP_HF_CLIENT_CIND_CALL_SETUP_EVT:
            switch (param->call_setup.status) {
                case ESP_HF_CALL_SETUP_STATUS_INCOMING: s_call_setup = 1; break;
                case ESP_HF_CALL_SETUP_STATUS_OUTGOING_DIALING: s_call_setup = 2; break;
                case ESP_HF_CALL_SETUP_STATUS_OUTGOING_ALERTING: s_call_setup = 3; break;
                default:
                    s_call_setup = 0;
                    if (s_call_state == 0) {
                        s_caller_number[0] = '\0';
                    }
                    break;
            }
            s_status_dirty = true;
            break;

        case ESP_HF_CLIENT_CLIP_EVT:
            if (param->clip.number) {
                size_t j = 0;
                for (size_t i = 0; param->clip.number[i] != '\0' && j < sizeof(s_caller_number) - 1; i++) {
                    char c = param->clip.number[i];
                    if ((c >= '0' && c <= '9') || c == '+' || c == '*' || c == '#' || c == '-') {
                        s_caller_number[j++] = c;
                    }
                }
                s_caller_number[j] = '\0';
                s_status_dirty = true;
            }
            break;

        default:
            break;
    }
}

static void handle_command(const uint8_t *payload, uint16_t len) {
    if (len < 1) return;
    switch (payload[0]) {
        case CMD_ANSWER_CALL:
            esp_hf_client_answer_call();
            break;
        case CMD_HANGUP_CALL:
            esp_hf_client_reject_call();
            break;
        case CMD_QUERY_STATUS:
            s_status_dirty = true;
            break;
        case CMD_REPAIR_DISCOVER:
            if (s_bt_connected && s_has_peer_bda) {
                esp_hf_client_disconnect(s_peer_bda);
            }
            esp_bt_gap_set_scan_mode(ESP_BT_CONNECTABLE, ESP_BT_GENERAL_DISCOVERABLE);
            break;
        default:
            break;
    }
}

// MARK: - Wi-Fi + mDNS

static void start_mdns_once(void) {
    if (s_mdns_started) return;
    if (mdns_init() == ESP_OK) {
        mdns_hostname_set("remote-voice");
        mdns_instance_name_set("remote-voice");
        mdns_service_add("remote-voice", "_droidcast-voice", "_tcp", TCP_PORT, NULL, 0);
        s_mdns_started = true;
        ESP_LOGI(TAG, "mDNS started: _droidcast-voice._tcp port %d", TCP_PORT);
    }
}

static void wifi_event_handler(void *arg, esp_event_base_t event_base, int32_t event_id, void *event_data) {
    if (event_base == WIFI_EVENT && event_id == WIFI_EVENT_STA_START) {
        esp_wifi_connect();
    } else if (event_base == WIFI_EVENT && event_id == WIFI_EVENT_STA_DISCONNECTED) {
        wifi_event_sta_disconnected_t *ev = (wifi_event_sta_disconnected_t *)event_data;
        ESP_LOGW(TAG, "Wi-Fi disconnected (reason=%d), reconnecting...", ev ? ev->reason : -1);
        esp_wifi_connect();
    } else if (event_base == IP_EVENT && event_id == IP_EVENT_STA_GOT_IP) {
        ip_event_got_ip_t *ev = (ip_event_got_ip_t *)event_data;
        ESP_LOGI(TAG, "GOT_IP: " IPSTR, IP2STR(&ev->ip_info.ip));
        start_mdns_once();
    }
}

static void init_wifi(void) {
    ESP_ERROR_CHECK(esp_netif_init());
    ESP_ERROR_CHECK(esp_event_loop_create_default());
    esp_netif_create_default_wifi_sta();

    wifi_init_config_t cfg = WIFI_INIT_CONFIG_DEFAULT();
    ESP_ERROR_CHECK(esp_wifi_init(&cfg));

    ESP_ERROR_CHECK(esp_event_handler_instance_register(WIFI_EVENT, ESP_EVENT_ANY_ID, &wifi_event_handler, NULL, NULL));
    ESP_ERROR_CHECK(esp_event_handler_instance_register(IP_EVENT, IP_EVENT_STA_GOT_IP, &wifi_event_handler, NULL, NULL));

    wifi_config_t wifi_config = {0};
    strncpy((char *)wifi_config.sta.ssid, WIFI_SSID, sizeof(wifi_config.sta.ssid) - 1);
    strncpy((char *)wifi_config.sta.password, WIFI_PASS, sizeof(wifi_config.sta.password) - 1);
    wifi_config.sta.threshold.authmode = WIFI_AUTH_WPA_WPA2_PSK;
    wifi_config.sta.listen_interval = 1;

    ESP_ERROR_CHECK(esp_wifi_set_mode(WIFI_MODE_STA));
    ESP_ERROR_CHECK(esp_wifi_set_config(WIFI_IF_STA, &wifi_config));
    ESP_ERROR_CHECK(esp_wifi_start());
    ESP_ERROR_CHECK(esp_wifi_set_ps(WIFI_PS_MIN_MODEM));
    esp_coex_preference_set(ESP_COEX_PREFER_BALANCE);
}

// MARK: - UDP Audio Server (port 27190, 4:1 IMA-ADPCM, 20ms packets)

static void udp_rx_task(void *arg) {
    int sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_IP);
    if (sock < 0) {
        ESP_LOGE(TAG, "UDP socket() failed: errno=%d", errno);
        vTaskDelete(NULL);
        return;
    }

    int opt = 1;
    setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));

    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    addr.sin_port = htons(UDP_PORT);

    if (bind(sock, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        ESP_LOGE(TAG, "UDP bind() failed: errno=%d", errno);
        close(sock);
        vTaskDelete(NULL);
        return;
    }

    if (xSemaphoreTake(s_udp_mutex, portMAX_DELAY) == pdTRUE) {
        s_udp_sock = sock;
        xSemaphoreGive(s_udp_mutex);
    }
    ESP_LOGI(TAG, "UDP audio listening on port %d", UDP_PORT);

    static uint8_t rx_pkt[512];
    static int16_t decoded_pcm[512];

    while (1) {
        struct sockaddr_in from = {0};
        socklen_t from_len = sizeof(from);
        int n = recvfrom(sock, rx_pkt, sizeof(rx_pkt), 0, (struct sockaddr *)&from, &from_len);
        if (n < 6) {
            continue;
        }
        if (rx_pkt[0] != FRAME_MAGIC_0 || rx_pkt[1] != FRAME_MAGIC_1) {
            continue;
        }
        uint8_t type = rx_pkt[2];

        if (type == FRAME_TYPE_TONE_TEST) {
            s_tone_frames_left = 330; // ~2.5s @ 7.5ms eSCO tick
            const char *ok_msg = "TONE_OK";
            sendto(sock, ok_msg, strlen(ok_msg), 0, (struct sockaddr *)&from, from_len);
            continue;
        }

        if (type == FRAME_TYPE_DIAG_REQ) {
            size_t ul_q = 0;
            taskENTER_CRITICAL(&s_uplink_mux);
            ul_q = s_uplink_cnt;
            taskEXIT_CRITICAL(&s_uplink_mux);
            char diag[320];
            int dn = snprintf(
                diag, sizeof(diag),
                "{\"bt\":%d,\"au\":%u,\"last_au\":%u,\"peer\":%d,\"dl\":%lu,\"tx\":%lu,\"ul\":%lu,\"pk\":%ld,\"bo\":%lu,\"be\":%lu,\"blen\":%lu,\"q\":%u,\"tx_tot\":%lu,\"tx_disc\":%lu,\"rx_tot\":%lu}",
                s_bt_connected ? 1 : 0,
                (unsigned)s_audio_state,
                (unsigned)s_last_audio_state,
                s_has_udp_peer ? 1 : 0,
                (unsigned long)s_stat_dl_in,
                (unsigned long)s_stat_udp_tx,
                (unsigned long)s_stat_ul_udp_rx,
                (long)s_stat_ul_peak_max,
                (unsigned long)s_stat_bt_out_ok,
                (unsigned long)s_stat_bt_out_empty,
                (unsigned long)s_last_bt_out_len,
                (unsigned)ul_q,
                (unsigned long)s_pkt_tx_tot,
                (unsigned long)s_pkt_tx_disc,
                (unsigned long)s_pkt_rx_tot
            );
            if (dn > 0) {
                if (dn >= (int)sizeof(diag)) dn = (int)sizeof(diag) - 1;
                sendto(sock, diag, (size_t)dn, 0, (struct sockaddr *)&from, from_len);
            }
            continue;
        }

        if (type == FRAME_TYPE_UDP_HELLO || type == FRAME_TYPE_UPLINK) {
            if (xSemaphoreTake(s_udp_mutex, pdMS_TO_TICKS(10)) == pdTRUE) {
                s_udp_peer = from;
                s_has_udp_peer = true;
                xSemaphoreGive(s_udp_mutex);
            }
        }

        if (type == FRAME_TYPE_UPLINK && n > 10) {
            size_t samples = adpcm_decode_block(rx_pkt + 6, (size_t)(n - 6), decoded_pcm, 512);
            if (samples > 0) {
                s_stat_ul_udp_rx++;
                int32_t peak = 0;
                for (size_t i = 0; i < samples; i++) {
                    int32_t a = abs((int)decoded_pcm[i]);
                    if (a > peak) peak = a;
                }
                if (peak > s_stat_ul_peak) {
                    s_stat_ul_peak = peak;
                }
                if (peak > s_stat_ul_peak_max) {
                    s_stat_ul_peak_max = peak;
                }
                push_uplink_pcm((const uint8_t *)decoded_pcm, samples * 2);
            }
        }
    }
}

static void udp_tx_task(void *arg) {
    static uint8_t batch[1280]; // max 40ms @ 16kHz = 640 samples * 2 bytes
    static uint8_t udp_pkt[6 + 4 + 640];
    size_t batch_len = 0;

    while (1) {
        if (s_downlink_rb && s_audio_state > 0 && s_has_udp_peer && s_udp_sock >= 0) {
            size_t target_bytes = (s_audio_state == 2) ? 1280 : 640; // 40ms frame (25 pkt/s)
            size_t want = (batch_len < target_bytes) ? (target_bytes - batch_len) : 0;
            if (want > 0) {
                size_t got = 0;
                void *item = xRingbufferReceiveUpTo(s_downlink_rb, &got, pdMS_TO_TICKS(10), want);
                if (item && got > 0) {
                    memcpy(batch + batch_len, item, got);
                    batch_len += got;
                    vRingbufferReturnItem(s_downlink_rb, item);
                }
            }

            if (batch_len >= target_bytes) {
                size_t sample_count = target_bytes / 2;
                uint16_t seq = s_udp_tx_seq++;
                udp_pkt[0] = FRAME_MAGIC_0;
                udp_pkt[1] = FRAME_MAGIC_1;
                udp_pkt[2] = FRAME_TYPE_DOWNLINK;
                udp_pkt[3] = (s_audio_state == 2) ? 0x01 : 0x00;
                udp_pkt[4] = (uint8_t)(seq & 0xFF);
                udp_pkt[5] = (uint8_t)((seq >> 8) & 0xFF);

                size_t enc_len = adpcm_encode_block((const int16_t *)batch, sample_count, udp_pkt + 6, &s_enc_state);

                struct sockaddr_in peer;
                int sock = -1;
                bool can_send = false;
                if (xSemaphoreTake(s_udp_mutex, pdMS_TO_TICKS(10)) == pdTRUE) {
                    if (s_has_udp_peer && s_udp_sock >= 0) {
                        peer = s_udp_peer;
                        sock = s_udp_sock;
                        can_send = true;
                    }
                    xSemaphoreGive(s_udp_mutex);
                }
                if (can_send) {
                    sendto(sock, udp_pkt, 6 + enc_len, 0, (struct sockaddr *)&peer, sizeof(peer));
                    s_stat_udp_tx++;
                }

                size_t rem = batch_len - target_bytes;
                if (rem > 0) {
                    memmove(batch, batch + target_bytes, rem);
                }
                batch_len = rem;
            }
        } else {
            batch_len = 0;
            vTaskDelay(pdMS_TO_TICKS(15));
        }
    }
}

// MARK: - TCP Control & Status Server (port 27189)

static void tcp_status_task(void *arg) {
    TickType_t last_status_tick = 0;
    TickType_t last_audio_log_tick = 0;
    while (1) {
        TickType_t now = xTaskGetTickCount();
        if (s_client_sock >= 0 && (s_status_dirty || (now - last_status_tick) >= pdMS_TO_TICKS(2000))) {
            s_status_dirty = false;
            last_status_tick = now;
            send_status_frame();
        }
        if (s_audio_state > 0 && (now - last_audio_log_tick) >= pdMS_TO_TICKS(2000)) {
            last_audio_log_tick = now;
            if (s_sync_conn_hdl != 0) {
                esp_hf_client_pkt_stat_nums_get(s_sync_conn_hdl);
            }
            size_t ul_q = 0;
            taskENTER_CRITICAL(&s_uplink_mux);
            ul_q = s_uplink_cnt;
            taskEXIT_CRITICAL(&s_uplink_mux);
            int32_t peak = s_stat_ul_peak;
            s_stat_ul_peak = 0;
            ESP_LOGI(TAG, "AUDIO dl_in=%lu udp_tx=%lu | ul_rx=%lu ul_peak=%ld bt_out=%lu bt_empty=%lu ul_q=%u",
                     (unsigned long)s_stat_dl_in,
                     (unsigned long)s_stat_udp_tx,
                     (unsigned long)s_stat_ul_udp_rx,
                     (long)peak,
                     (unsigned long)s_stat_bt_out_ok,
                     (unsigned long)s_stat_bt_out_empty,
                     (unsigned)ul_q);
        }
        vTaskDelay(pdMS_TO_TICKS(40));
    }
}

static void tcp_server_task(void *arg) {
    enum {
        ST_MAGIC_0,
        ST_MAGIC_1,
        ST_TYPE,
        ST_FLAGS,
        ST_LEN_LO,
        ST_LEN_HI,
        ST_PAYLOAD,
        ST_CSUM
    };

    int listen_sock = socket(AF_INET, SOCK_STREAM, IPPROTO_IP);
    if (listen_sock < 0) {
        ESP_LOGE(TAG, "socket() failed: errno=%d", errno);
        vTaskDelete(NULL);
        return;
    }

    int opt = 1;
    setsockopt(listen_sock, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));

    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    addr.sin_port = htons(TCP_PORT);

    if (bind(listen_sock, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        ESP_LOGE(TAG, "bind() failed: errno=%d", errno);
        close(listen_sock);
        vTaskDelete(NULL);
        return;
    }

    if (listen(listen_sock, 2) != 0) {
        ESP_LOGE(TAG, "listen() failed: errno=%d", errno);
        close(listen_sock);
        vTaskDelete(NULL);
        return;
    }
    ESP_LOGI(TAG, "TCP server listening on port %d", TCP_PORT);

    static uint8_t f_payload[MAX_PAYLOAD_LEN];
    static int16_t tcp_decoded_pcm[1024];
    uint8_t rx_buf[512];

    while (1) {
        struct sockaddr_in client_addr;
        socklen_t socklen = sizeof(client_addr);
        int client = accept(listen_sock, (struct sockaddr *)&client_addr, &socklen);
        if (client < 0) {
            vTaskDelay(pdMS_TO_TICKS(100));
            continue;
        }

        int nodelay = 1;
        setsockopt(client, IPPROTO_TCP, TCP_NODELAY, &nodelay, sizeof(nodelay));

        if (xSemaphoreTake(s_sock_mutex, portMAX_DELAY) == pdTRUE) {
            if (s_client_sock >= 0) {
                close(s_client_sock);
            }
            s_client_sock = client;
            s_status_dirty = true;
            xSemaphoreGive(s_sock_mutex);
        }
        ESP_LOGI(TAG, "iPhone client connected");

        int st = ST_MAGIC_0;
        uint8_t f_type = 0, f_flags = 0, f_csum = 0;
        uint16_t f_len = 0, f_idx = 0;

        while (1) {
            int n = recv(client, rx_buf, sizeof(rx_buf), 0);
            if (n <= 0) {
                break;
            }
            for (int i = 0; i < n; i++) {
                uint8_t b = rx_buf[i];
                switch (st) {
                    case ST_MAGIC_0:
                        if (b == FRAME_MAGIC_0) st = ST_MAGIC_1;
                        break;
                    case ST_MAGIC_1:
                        if (b == FRAME_MAGIC_1) st = ST_TYPE;
                        else if (b != FRAME_MAGIC_0) st = ST_MAGIC_0;
                        break;
                    case ST_TYPE:
                        f_type = b;
                        f_csum = b;
                        st = ST_FLAGS;
                        break;
                    case ST_FLAGS:
                        f_flags = b;
                        f_csum ^= b;
                        st = ST_LEN_LO;
                        break;
                    case ST_LEN_LO:
                        f_len = b;
                        f_csum ^= b;
                        st = ST_LEN_HI;
                        break;
                    case ST_LEN_HI:
                        f_len |= ((uint16_t)b << 8);
                        f_csum ^= b;
                        if (f_len > MAX_PAYLOAD_LEN) {
                            st = ST_MAGIC_0;
                        } else if (f_len == 0) {
                            st = ST_CSUM;
                        } else {
                            f_idx = 0;
                            st = ST_PAYLOAD;
                        }
                        break;
                    case ST_PAYLOAD:
                        f_payload[f_idx++] = b;
                        f_csum ^= b;
                        if (f_idx >= f_len) {
                            st = ST_CSUM;
                        }
                        break;
                    case ST_CSUM:
                        if (b == f_csum) {
                            if (f_type == FRAME_TYPE_UPLINK && f_len > 0) {
                                if (f_flags & 0x02) {
                                    size_t samples = adpcm_decode_block(f_payload, f_len, tcp_decoded_pcm, 1024);
                                    if (samples > 0) {
                                        s_stat_ul_udp_rx++;
                                        int32_t peak = 0;
                                        for (size_t k = 0; k < samples; k++) {
                                            int32_t a = abs((int)tcp_decoded_pcm[k]);
                                            if (a > peak) peak = a;
                                        }
                                        if (peak > s_stat_ul_peak) s_stat_ul_peak = peak;
                                        if (peak > s_stat_ul_peak_max) s_stat_ul_peak_max = peak;
                                        push_uplink_pcm((const uint8_t *)tcp_decoded_pcm, samples * 2);
                                    }
                                } else {
                                    s_stat_ul_udp_rx++;
                                    push_uplink_pcm(f_payload, f_len);
                                }
                            } else if (f_type == FRAME_TYPE_COMMAND) {
                                handle_command(f_payload, f_len);
                            }
                        }
                        st = ST_MAGIC_0;
                        break;
                }
            }
        }

        if (xSemaphoreTake(s_sock_mutex, portMAX_DELAY) == pdTRUE) {
            if (s_client_sock == client) {
                close(client);
                s_client_sock = -1;
            }
            xSemaphoreGive(s_sock_mutex);
        }
        ESP_LOGI(TAG, "iPhone client disconnected");
    }
}

void app_main(void) {
    esp_err_t ret = nvs_flash_init();
    if (ret == ESP_ERR_NVS_NO_FREE_PAGES || ret == ESP_ERR_NVS_NEW_VERSION_FOUND) {
        nvs_flash_erase();
        nvs_flash_init();
    }

    s_downlink_rb = xRingbufferCreate(RINGBUF_SIZE, RINGBUF_TYPE_BYTEBUF);
    s_sock_mutex  = xSemaphoreCreateMutex();
    s_udp_mutex   = xSemaphoreCreateMutex();

    init_wifi();

    esp_bt_controller_mem_release(ESP_BT_MODE_BLE);
    esp_bt_controller_config_t bt_cfg = BT_CONTROLLER_INIT_CONFIG_DEFAULT();
    esp_bt_controller_init(&bt_cfg);
    esp_bt_controller_enable(ESP_BT_MODE_CLASSIC_BT);

    esp_bluedroid_init();
    esp_bluedroid_enable();

    esp_bt_gap_set_device_name(BT_DEVICE_NAME);

    esp_bt_cod_t cod = {
        .major = ESP_BT_COD_MAJOR_DEV_AV,
        .minor = 0x02, // Hands-Free
        .service = ESP_BT_COD_SRVC_AUDIO | ESP_BT_COD_SRVC_RENDERING
    };
    esp_bt_gap_set_cod(cod, ESP_BT_SET_COD_ALL);

    esp_bt_sp_param_t param_type = ESP_BT_SP_IOCAP_MODE;
    esp_bt_io_cap_t iocap = ESP_BT_IO_CAP_NONE;
    esp_bt_gap_set_security_param(param_type, &iocap, sizeof(uint8_t));
    esp_bt_gap_register_callback(bt_app_gap_cb);

    esp_hf_client_register_callback(bt_hf_client_cb);
    esp_hf_client_init();
    esp_hf_client_register_data_callback(bt_hf_incoming_cb, bt_hf_outgoing_cb);

    esp_bt_gap_set_scan_mode(ESP_BT_CONNECTABLE, ESP_BT_GENERAL_DISCOVERABLE);

    xTaskCreate(tcp_status_task, "tcp_stat", 3072, NULL, 6, NULL);
    xTaskCreate(tcp_server_task, "tcp_srv", 6144, NULL, 12, NULL);
    xTaskCreate(udp_tx_task, "udp_tx", 4096, NULL, 12, NULL);
    xTaskCreate(udp_rx_task, "udp_rx", 4096, NULL, 12, NULL);

    if (load_peer_bda_nvs(s_peer_bda)) {
        s_has_peer_bda = true;
        vTaskDelay(pdMS_TO_TICKS(1500));
        if (!s_bt_connected) {
            esp_hf_client_connect(s_peer_bda);
        }
    }
}
